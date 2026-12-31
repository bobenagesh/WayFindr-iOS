@preconcurrency import CoreBluetooth
import Foundation

@MainActor
public final class OBDManager: NSObject, ObservableObject {
    @Published public var telemetry = TelemetryData()
    @Published public var performance = PerformanceMetrics()
    @Published public var isConnected = false
    @Published public var isSimulating = false
    @Published public var isRecording = false
    @Published public var lastExportURL: URL?

    // Auto-discovered Mode 01 PIDs (e.g. "0C", "0D", "0E", "14", "49")
    @Published public var supportedPIDs: Set<String> = []

    // Mode 03 / 07 Diagnostics State
    @Published public var activeDTCs: [DTCItem] = []
    @Published public var pendingDTCs: [DTCItem] = []
    @Published public var isScanningDTCs = false
    @Published public var dtcStatusMessage: String?

    /// Strict read-only CAN firewall (allows AT init, Mode 01 live PIDs, stationary Mode 03/07; hard-blocks Mode 04 & CAN writes).
    public let firewall = OBDCommandFirewall()

    /// Snapshot bridge for the headless Tripper Dash TFT engine (Navigation RPM ring + OBD-II screen).
    public var snapshot: OBDLiveSnapshot {
        var s = OBDLiveSnapshot()
        s.rpm = Double(telemetry.rpm)
        s.speedKmh = Double(telemetry.speedKmh)
        s.coolantTempC = Double(telemetry.coolantTempC)
        s.throttlePercent = Double(telemetry.throttlePct)
        s.intakeAirTempC = Double(telemetry.intakeAirTempC)
        s.batteryVoltage = telemetry.batteryVoltage
        s.fuelLevelPercent = Double(telemetry.fuelLevelPct ?? 0)
        s.activeDTCs = activeDTCs.map(\.code)
        s.isConnected = isConnected
        s.updatedAt = isConnected ? Date() : .distantPast
        return s
    }

    // Vgate iCar Pro 2S BLE GATT UUIDs (advertises as "IOS-Vlink")
    public nonisolated let serviceUUID = CBUUID(string: "18F0")
    private nonisolated let notifyUUID = CBUUID(string: "2AF0")
    private nonisolated let writeUUID  = CBUUID(string: "2AF1")

    var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?

    private var rxBuffer = ""
    private var pendingContinuation: CheckedContinuation<String, Error>?
    private var timeoutTask: Task<Void, Never>?
    private var pollingTask: Task<Void, Never>?
    private var isPausedForDiagnostics = false
    private var isCommandInFlight = false
    private var commandWaiters: [CheckedContinuation<Void, Never>] = []

    // Performance trackers
    public let leanTracker = MotionLeanTracker()
    public let accelTimer = AccelerationTimer()

    // Extension state
    var simulationTask: Task<Void, Never>?
    var csvLogger: TelemetryCSVLogger?
    var loggingTask: Task<Void, Never>?

    // Gear smoothing state (requires 2 identical frames to commit a gear change)
    private var candidateGear: String = "N"
    private var candidateGearCount: Int = 0

    public override init() {
        super.init()
        // Hardware managers (CoreBluetooth & CoreMotion) are started lazily after the app scene
        // finishes launching so cold launch / SplashView is never blocked or crashed by TCC/BLE init.
    }

    public func startBluetoothScanning() {
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main)
        } else if central?.state == .poweredOn && !isSimulating && !isConnected {
            central?.scanForPeripherals(withServices: [serviceUUID])
        }
    }

    public func startLeanTracking() {
        leanTracker.onUpdate = { [weak self] leanDeg, lateralG in
            guard let self, !self.isSimulating else { return }
            self.applyLeanSample(leanDeg: leanDeg, lateralG: lateralG)
        }
        leanTracker.start()
    }

    public func stopLeanTracking() {
        leanTracker.stop()
    }

    public func applyLeanSample(leanDeg: Double, lateralG: Double) {
        performance.leanAngleDeg = leanDeg
        performance.lateralG = lateralG
        if leanDeg < 0 {
            performance.maxLeftLeanDeg = max(performance.maxLeftLeanDeg, abs(leanDeg))
        } else if leanDeg > 0 {
            performance.maxRightLeanDeg = max(performance.maxRightLeanDeg, leanDeg)
        }
    }

    public func calibrateLeanUpright() {
        leanTracker.calibrateUpright()
        performance.leanAngleDeg = 0.0
    }

    public func resetLeanPeaks() {
        performance.maxLeftLeanDeg = 0.0
        performance.maxRightLeanDeg = 0.0
    }

    public func resetAccelTimers() {
        accelTimer.resetBests(metrics: &performance)
    }

    public func handleSpeedUpdate(_ speedKmh: Int) {
        telemetry.speedKmh = speedKmh
        updateGear()
        accelTimer.process(speedKmh: speedKmh, metrics: &performance)
    }

    // MARK: - Sequential Command Queue (Strictly Routed Through Read-Only OBDCommandFirewall)

    /// Serializes ELM327 request/response pairs so concurrent callers (polling vs. DTC scan)
    /// can never overwrite `pendingContinuation` or interleave bytes in `rxBuffer`.
    private func acquireCommandLock() async {
        if !isCommandInFlight {
            isCommandInFlight = true
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            commandWaiters.append(continuation)
        }
    }

    private func releaseCommandLock() {
        if let next = commandWaiters.first {
            commandWaiters.removeFirst()
            next.resume()
        } else {
            isCommandInFlight = false
        }
    }

    public func sendCommand(_ command: String, timeout: TimeInterval = 1.0) async throws -> String {
        let safeCommand = try await firewall.validate(rawCommand: command, vehicleSpeedKmh: Double(telemetry.speedKmh))
        await acquireCommandLock()
        defer { releaseCommandLock() }

        guard let peripheral, let writeChar else { throw OBDError.notReady }
        guard let data = "\(safeCommand)\r".data(using: .ascii) else { throw OBDError.encodingFailed }

        rxBuffer = ""

        return try await withCheckedThrowingContinuation { continuation in
            self.pendingContinuation = continuation

            self.timeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.finishPending(with: .failure(OBDError.timeout))
            }

            peripheral.writeValue(data, for: writeChar, type: .withResponse)
        }
    }

    private func finishPending(with result: Result<String, Error>) {
        timeoutTask?.cancel()
        timeoutTask = nil

        guard let continuation = pendingContinuation else { return }
        pendingContinuation = nil
        continuation.resume(with: result)
    }

    // MARK: - Session Init, Auto-PID Discovery & 3-Tier Polling

    private func startSession() {
        pollingTask?.cancel()
        pollingTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.runInitSequence()
                await self.discoverSupportedPIDs()
                await self.runPollingLoop()
            } catch {
                print("OBD session error: \(error)")
            }
        }
    }

    private func runInitSequence() async throws {
        _ = try await sendCommand("ATZ", timeout: 2.5)
        try await Task.sleep(nanoseconds: 300_000_000)

        let initCommands = ["ATE0", "ATL0", "ATS0", "ATH0", "ATSP6"]
        for cmd in initCommands {
            _ = try await sendCommand(cmd, timeout: 1.0)
        }
    }

    /// Queries 0100, 0120, and 0140 bitmasks to discover all Mode 01 PIDs supported by the ECU.
    private func discoverSupportedPIDs() async {
        var discovered = Set<String>()

        let blocks: [(cmd: String, base: Int, nextKey: String)] = [
            ("0100", 0x00, "20"),
            ("0120", 0x20, "40"),
            ("0140", 0x40, "60")
        ]

        for block in blocks {
            do {
                let raw = try await sendCommand(block.cmd, timeout: 1.2)
                let decoded = decodeBitmask(raw: raw, expectedPID: String(block.cmd.dropFirst(2)), baseOffset: block.base)
                discovered.formUnion(decoded)
                if !decoded.contains(block.nextKey) { break }
            } catch {
                break
            }
        }

        if discovered.isEmpty {
            discovered = ["05", "0C", "0D", "0E", "0F", "11"]
        }
        supportedPIDs = discovered
    }

    private func decodeBitmask(raw: String, expectedPID: String, baseOffset: Int) -> Set<String> {
        let hex = raw.uppercased().replacingOccurrences(of: " ", with: "")
        let marker = "41" + expectedPID
        guard let range = hex.range(of: marker) else { return [] }
        let maskHex = String(hex[range.upperBound...].prefix(8))
        guard maskHex.count == 8, let mask = UInt32(maskHex, radix: 16) else { return [] }

        var result = Set<String>()
        for bit in 0..<32 {
            if (mask & (1 << (31 - bit))) != 0 {
                let pidNum = baseOffset + bit + 1
                result.insert(String(format: "%02X", pidNum))
            }
        }
        return result
    }

    private func runPollingLoop() async {
        var cycle = 0

        let fastCandidates   = ["0C", "0D", "11", "49", "0E"]
        let mediumCandidates = ["04", "0B", "06", "14", "15", "24", "44", "03"]
        let slowCandidates   = ["05", "0F", "33", "07", "42", "2F", "1F", "45"]

        while !Task.isCancelled && isConnected && !isSimulating {
            if isPausedForDiagnostics {
                try? await Task.sleep(nanoseconds: 100_000_000)
                continue
            }

            // Tier 1: Fast (~10-15 Hz)
            for pid in fastCandidates where supportedPIDs.contains(pid) {
                if isPausedForDiagnostics || Task.isCancelled { break }
                await pollPID("01\(pid)1")
            }

            // Tier 2: Medium (every 6th cycle)
            if cycle % 6 == 0 && !isPausedForDiagnostics {
                for pid in mediumCandidates where supportedPIDs.contains(pid) {
                    if isPausedForDiagnostics || Task.isCancelled { break }
                    await pollPID("01\(pid)1")
                }
            }

            // Tier 3: Slow (every 24th cycle)
            if cycle % 24 == 0 && !isPausedForDiagnostics {
                for pid in slowCandidates where supportedPIDs.contains(pid) {
                    if isPausedForDiagnostics || Task.isCancelled { break }
                    await pollPID("01\(pid)1")
                }
                if !isPausedForDiagnostics && !supportedPIDs.contains("42") {
                    await pollBatteryVoltageATRV()
                }
            }

            cycle &+= 1
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func pollPID(_ command: String) async {
        do {
            let response = try await sendCommand(command, timeout: 0.8)
            parsePIDResponse(response)
        } catch {}
    }

    private func pollBatteryVoltageATRV() async {
        do {
            let response = try await sendCommand("ATRV", timeout: 0.8)
            let filtered = response.filter { $0.isNumber || $0 == "." }
            if let volts = Double(filtered) {
                telemetry.batteryVoltage = volts
            }
        } catch {}
    }

    // MARK: - Mode 03 / 07 / 04 Diagnostics

    public func scanDTCs() async {
        isScanningDTCs = true
        dtcStatusMessage = nil

        if isSimulating {
            try? await Task.sleep(nanoseconds: 600_000_000)
            activeDTCs = [
                DTCItem(code: "P0118", isPending: false, description: "Engine Coolant Temperature Sensor High")
            ]
            pendingDTCs = [
                DTCItem(code: "P0132", isPending: true, description: "O2 Sensor Circuit High Voltage (Bank 1 Sensor 1)")
            ]
            dtcStatusMessage = "Simulated scan complete."
            isScanningDTCs = false
            return
        }

        isPausedForDiagnostics = true
        defer {
            isPausedForDiagnostics = false
            isScanningDTCs = false
        }

        do {
            let activeRaw = try await sendCommand("03", timeout: 2.0)
            activeDTCs = DTCDecoder.parse(raw: activeRaw, expectedPrefix: "43", isPending: false)

            let pendingRaw = try await sendCommand("07", timeout: 2.0)
            pendingDTCs = DTCDecoder.parse(raw: pendingRaw, expectedPrefix: "47", isPending: true)

            let total = activeDTCs.count + pendingDTCs.count
            dtcStatusMessage = total == 0 ? "No fault codes found." : "Found \(total) code(s)."
        } catch {
            dtcStatusMessage = "DTC scan failed: \(error.localizedDescription)"
        }
    }

    public func clearDTCs() async {
        isScanningDTCs = true
        dtcStatusMessage = nil
        defer { isScanningDTCs = false }

        if isSimulating {
            try? await Task.sleep(nanoseconds: 400_000_000)
            activeDTCs = []
            pendingDTCs = []
            dtcStatusMessage = "Simulated DTCs cleared."
            return
        }

        // Fail loudly: Mode 04 ECU writes are intentionally hard-blocked by OBDCommandFirewall.
        do {
            _ = try await sendCommand("04", timeout: 2.0)
        } catch {
            dtcStatusMessage = error.localizedDescription
        }
    }

    // MARK: - Exhaustive Mode 01 Hex Parser

    private func parsePIDResponse(_ raw: String) {
        let hex = raw.uppercased().replacingOccurrences(of: " ", with: "")
        guard let range = hex.range(of: "41") else { return }
        let frame = String(hex[range.lowerBound...])
        guard frame.count >= 6 else { return }

        let pid = String(frame.dropFirst(2).prefix(2))
        let payload = String(frame.dropFirst(4))

        func byte(_ index: Int) -> Int? {
            let start = index * 2
            guard payload.count >= start + 2 else { return nil }
            let s = payload.index(payload.startIndex, offsetBy: start)
            let e = payload.index(s, offsetBy: 2)
            return Int(payload[s..<e], radix: 16)
        }

        switch pid {
        case "03":
            if let a = byte(0) { telemetry.fuelSystemStatus = FuelSystemStatus.from(byte: a) }
        case "04":
            if let a = byte(0) { telemetry.engineLoadPct = (a * 100) / 255 }
        case "05":
            if let a = byte(0) { telemetry.coolantTempC = a - 40 }
        case "06":
            if let a = byte(0) { telemetry.stftPct = Double(a - 128) * 100.0 / 128.0 }
        case "07":
            if let a = byte(0) { telemetry.ltftPct = Double(a - 128) * 100.0 / 128.0 }
        case "0B":
            if let a = byte(0) { telemetry.mapKpa = a }
        case "0C":
            if let a = byte(0), let b = byte(1) {
                let currentRpm = ((a * 256) + b) / 4
                telemetry.rpm = currentRpm
                if currentRpm > telemetry.peakRpm { telemetry.peakRpm = currentRpm }
                updateGear()
            }
        case "0D":
            if let a = byte(0) {
                handleSpeedUpdate(a)
            }
        case "0E":
            if let a = byte(0) { telemetry.ignitionAdvanceDeg = (Double(a) / 2.0) - 64.0 }
        case "0F":
            if let a = byte(0) { telemetry.intakeAirTempC = a - 40 }
        case "11":
            if let a = byte(0) { telemetry.throttlePct = (a * 100) / 255 }
        case "14":
            if let a = byte(0) { telemetry.o2Sensor1V = Double(a) / 200.0 }
        case "15":
            if let a = byte(0) { telemetry.o2Sensor2V = Double(a) / 200.0 }
        case "1F":
            if let a = byte(0), let b = byte(1) { telemetry.engineRuntimeSec = (a * 256) + b }
        case "24":
            if let a = byte(0), let b = byte(1) {
                telemetry.widebandLambda = Double((a * 256) + b) * 2.0 / 65536.0
            }
        case "2F":
            if let a = byte(0) { telemetry.fuelLevelPct = (a * 100) / 255 }
        case "33":
            if let a = byte(0) { telemetry.baroKpa = a }
        case "42":
            if let a = byte(0), let b = byte(1) {
                telemetry.batteryVoltage = Double((a * 256) + b) / 1000.0
            }
        case "44":
            if let a = byte(0), let b = byte(1) {
                telemetry.commandedLambda = Double((a * 256) + b) * 2.0 / 65536.0
            }
        case "45":
            if let a = byte(0) { telemetry.relativeThrottlePct = (a * 100) / 255 }
        case "49":
            if let a = byte(0) { telemetry.gripPositionPct = (a * 100) / 255 }
        default:
            break
        }
    }

    public func updateGear() {
        let estimated = Himalayan450GearEstimator.estimate(
            rpm: telemetry.rpm,
            speedKmh: telemetry.speedKmh
        )

        if estimated == "N" {
            telemetry.gear = "N"
            candidateGear = "N"
            candidateGearCount = 0
            return
        }

        if estimated == candidateGear {
            candidateGearCount += 1
            if candidateGearCount >= 2 {
                telemetry.gear = estimated
            }
        } else {
            candidateGear = estimated
            candidateGearCount = 1
        }
    }

    public func resetPeakRPM() {
        telemetry.peakRpm = 0
    }

    public func stop() {
        pollingTask?.cancel()
        pollingTask = nil
        finishPending(with: .failure(OBDError.disconnected))
        if isRecording {
            stopRecording()
        }
    }
}

// MARK: - CoreBluetooth Delegates

extension OBDManager: @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    public nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let svc = serviceUUID
        Task { @MainActor in
            if central.state == .poweredOn && !self.isSimulating {
                central.scanForPeripherals(withServices: [svc])
            }
        }
    }

    public nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                           advertisementData: [String: Any], rssi RSSI: NSNumber) {
        Task { @MainActor in
            guard !self.isSimulating else { return }
            self.peripheral = peripheral
            self.peripheral?.delegate = self
            central.stopScan()
            central.connect(peripheral)
        }
    }

    public nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let svc = serviceUUID
        Task { @MainActor in
            self.isConnected = true
            peripheral.discoverServices([svc])
        }
    }

    public nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let svc = serviceUUID
        Task { @MainActor in
            guard !self.isSimulating else { return }
            self.isConnected = false
            self.peripheral = nil
            self.writeChar = nil
            self.telemetry.rpm = 0
            self.telemetry.speedKmh = 0
            self.telemetry.gear = "N"
            self.telemetry.throttlePct = 0
            self.stop()
            central.scanForPeripherals(withServices: [svc])
        }
    }

    public nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let svcUUID = serviceUUID
        let nUUID = notifyUUID
        let wUUID = writeUUID
        Task { @MainActor in
            guard let service = peripheral.services?.first(where: { $0.uuid == svcUUID }) else { return }
            peripheral.discoverCharacteristics([nUUID, wUUID], for: service)
        }
    }

    public nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let nUUID = notifyUUID
        let wUUID = writeUUID
        Task { @MainActor in
            var notifyEnabled = false
            for char in service.characteristics ?? [] {
                if char.uuid == nUUID {
                    peripheral.setNotifyValue(true, for: char)
                    notifyEnabled = true
                } else if char.uuid == wUUID {
                    self.writeChar = char
                }
            }
            if notifyEnabled && self.writeChar != nil {
                self.startSession()
            }
        }
    }

    public nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value, let chunk = String(data: data, encoding: .ascii) else { return }
        Task { @MainActor in
            self.rxBuffer.append(chunk)
            if self.rxBuffer.contains(">") {
                let response = self.rxBuffer
                    .replacingOccurrences(of: ">", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                self.rxBuffer = ""
                self.finishPending(with: .success(response))
            }
        }
    }
}
