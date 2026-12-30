@preconcurrency import CoreBluetooth
import Foundation

@MainActor
public final class OBDManager: NSObject, ObservableObject {
    @Published public var telemetry = TelemetryData()
    @Published public var isConnected = false
    @Published public var isSimulating = false
    @Published public var isRecording = false
    @Published public var lastExportURL: URL?

    /// Read-only CAN firewall enforcing AT init + Mode 01 live PIDs (hard-blocks Mode 04 & CAN writes).
    public let firewall = OBDCommandFirewall()

    /// Snapshot bridge for the headless Tripper Dash TFT engine (Navigation RPM ring + OBD-II screen).
    public var snapshot: OBDLiveSnapshot {
        var s = OBDLiveSnapshot()
        s.rpm = Double(telemetry.rpm)
        s.speedKmh = Double(telemetry.speedKmh)
        s.coolantTempC = Double(telemetry.coolantTempC)
        s.throttlePercent = Double(telemetry.throttlePct)
        s.batteryVoltage = telemetry.batteryVoltage
        s.isConnected = isConnected
        s.updatedAt = isConnected ? Date() : .distantPast
        return s
    }

    // Vgate iCar Pro 2S BLE GATT UUIDs (advertises as "IOS-Vlink")
    public nonisolated let serviceUUID = CBUUID(string: "18F0")
    private nonisolated let notifyUUID = CBUUID(string: "2AF0")
    private nonisolated let writeUUID  = CBUUID(string: "2AF1")

    var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?

    private var rxBuffer = ""
    private var pendingContinuation: CheckedContinuation<String, Error>?
    private var timeoutTask: Task<Void, Never>?
    private var pollingTask: Task<Void, Never>?

    // Extension state
    var simulationTask: Task<Void, Never>?
    var csvLogger: TelemetryCSVLogger?
    var loggingTask: Task<Void, Never>?

    // Gear smoothing state (requires 2 identical frames to commit a gear change)
    private var candidateGear: String = "N"
    private var candidateGearCount: Int = 0

    public override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    // MARK: - Sequential Command Queue (Strictly Routed Through Read-Only OBDCommandFirewall)

    public func sendCommand(_ command: String, timeout: TimeInterval = 1.0) async throws -> String {
        let safeCommand = try await firewall.validate(rawCommand: command, vehicleSpeedKmh: Double(telemetry.speedKmh))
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

    // MARK: - Init & Tiered Polling Loop

    private func startSession() {
        pollingTask?.cancel()
        pollingTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.runInitSequence()
                await self.runPollingLoop()
            } catch {
                print("OBD session error: \(error)")
            }
        }
    }

    private func runInitSequence() async throws {
        _ = try await sendCommand("ATZ", timeout: 2.5)
        try await Task.sleep(nanoseconds: 300_000_000)

        // Change ATSP6 -> ATSP0 if auto-protocol detection is needed
        let initCommands = ["ATE0", "ATL0", "ATS0", "ATH0", "ATSP6"]
        for cmd in initCommands {
            _ = try await sendCommand(cmd, timeout: 1.0)
        }
    }

    private func runPollingLoop() async {
        var cycle = 0

        while !Task.isCancelled && isConnected && !isSimulating {
            // Fast-changing PIDs every cycle ('1' = expect 1 CAN frame for fast return)
            await pollPID("010C1") // RPM
            await pollPID("010D1") // Speed
            await pollPID("01111") // Throttle Position

            // Slow-changing metrics every 10th cycle
            if cycle % 10 == 0 {
                await pollPID("01051")     // Coolant Temp
                await pollBatteryVoltage() // Battery Voltage (ATRV)
            }

            cycle &+= 1
            try? await Task.sleep(nanoseconds: 20_000_000) // 20ms BLE breather
        }
    }

    private func pollPID(_ command: String) async {
        do {
            let response = try await sendCommand(command, timeout: 0.8)
            parsePIDResponse(response)
        } catch {
            // Ignore single dropped frame and continue polling
        }
    }

    private func pollBatteryVoltage() async {
        do {
            let response = try await sendCommand("ATRV", timeout: 0.8)
            let filtered = response.filter { $0.isNumber || $0 == "." }
            if let volts = Double(filtered) {
                telemetry.batteryVoltage = volts
            }
        } catch {
            // Ignore single dropped frame
        }
    }

    // MARK: - Parsing & Gear Smoothing

    private func parsePIDResponse(_ raw: String) {
        let hex = raw.replacingOccurrences(of: " ", with: "")
        guard let range = hex.range(of: "41") else { return }
        let frame = String(hex[range.lowerBound...])
        guard frame.count >= 6 else { return }

        let pid = String(frame.dropFirst(2).prefix(2))
        let payload = String(frame.dropFirst(4))

        switch pid {
        case "0C" where payload.count >= 4:
            if let a = Int(payload.prefix(2), radix: 16),
               let b = Int(payload.dropFirst(2).prefix(2), radix: 16) {
                let currentRpm = ((a * 256) + b) / 4
                telemetry.rpm = currentRpm
                if currentRpm > telemetry.peakRpm {
                    telemetry.peakRpm = currentRpm
                }
                updateGear()
            }
        case "0D" where payload.count >= 2:
            if let speed = Int(payload.prefix(2), radix: 16) {
                telemetry.speedKmh = speed
                updateGear()
            }
        case "05" where payload.count >= 2:
            if let a = Int(payload.prefix(2), radix: 16) {
                telemetry.coolantTempC = a - 40
            }
        case "11" where payload.count >= 2:
            if let a = Int(payload.prefix(2), radix: 16) {
                telemetry.throttlePct = (a * 100) / 255
            }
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
