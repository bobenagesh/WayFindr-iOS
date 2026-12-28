//
//  WayFindrStep3Hardware.swift
//  WayFindr (Native iOS Replica)
//
//  Step 3: Hardware Telemetry & Passive Sensor Layer
//  - Passive CoreBluetooth Bosch TPMS advertisement scanner (0xFF Manufacturer Data)
//    integrated with TPMSSensorRegistry Learn Mode (no hardcoded IDs, no GATT connect)
//  - Read-only wireless OBD-II ELM327 / STN2120 streamer:
//      * Primary: BLE 4.0/5.0 GATT (FFF0 / FFE0 / 18F0) keeping Wi-Fi free for CarPlay
//      * Fallback: Wi-Fi TCP via Network.NWConnection (default 192.168.0.10:35000)
//      * 100% of outbound commands validated through OBDCommandFirewall
//  - Royal Enfield Himalayan 450 (Sherpa 450) offline telemetry & TPMS simulator
//  - Thermal-aware polling governor, MotionLockPolicy (> 5 km/h), & sanitized logging
//
//  Swift 6 Strict Concurrency | iOS 18.0+ / iOS 26-27 Ready
//

import Combine
import CoreBluetooth
import Foundation
import Network
import OSLog

// MARK: - 1. Sanitized Hardware Diagnostics Logger

public enum SanitizedHardwareLogger {
    private static let logger = Logger(subsystem: "com.wayfindr.hardware", category: "Telemetry")

    /// Masks BLE sensor hex IDs or peripheral identifiers down to the last 4 hex characters.
    public static func redactIdentifier(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        guard cleaned.count > 4 else { return "****" }
        return "****\(cleaned.suffix(4))"
    }

    public static func info(_ message: String) {
        logger.info("\(message, privacy: .public)")
    }

    public static func warning(_ message: String) {
        logger.warning("\(message, privacy: .public)")
    }

    public static func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
    }
}

// MARK: - 2. Bosch TPMS Passive BLE Frame Decoder (0xFF Manufacturer Data)

public enum BoschTPMSPayloadFormat: String, CaseIterable, Codable, Sendable {
    case autoDetect
    case extended18Byte
    case compact10Byte
}

public struct TPMSCalibrationOffsets: Equatable, Codable, Sendable {
    public var frontPSIOffset: Double
    public var rearPSIOffset: Double

    public init(frontPSIOffset: Double = 0.0, rearPSIOffset: Double = 0.0) {
        self.frontPSIOffset = frontPSIOffset
        self.rearPSIOffset = rearPSIOffset
    }

    public func offset(for position: TirePosition?) -> Double {
        switch position {
        case .front: return frontPSIOffset
        case .rear: return rearPSIOffset
        case .none: return 0.0
        }
    }
}

/// Pure, Sendable decoder for passive BLE Manufacturer Specific Data (0xFF) TPMS advertisements.
public struct BoschTPMSBroadcastDecoder: TPMSBroadcastDecoderProtocol, Sendable {
    public let payloadFormat: BoschTPMSPayloadFormat
    public let calibrationOffsets: TPMSCalibrationOffsets

    /// Common consumer-electronics BLE Company IDs (little-endian) ignored during auto-detect
    /// so nearby phones, earbuds, or laptops never pollute TPMS Learn Mode.
    private static let ignoredCompanyIDs: Set<UInt16> = [
        0x004C, // Apple Continuity / AirPods / Find My
        0x0006, // Microsoft
        0x00E0, // Google Fast Pair
        0x0075, // Samsung
        0x0087, // Garmin
        0x0157  // Huami / Amazfit
    ]

    private static let pascalsPerPSI: Double = 6894.757
    private static let kPaPerPSI: Double = 6.89476
    private static let plausiblePSIRange: ClosedRange<Double> = 0.0...120.0
    private static let plausibleTempCRange: ClosedRange<Double> = -40.0...125.0

    public init(
        payloadFormat: BoschTPMSPayloadFormat = .autoDetect,
        calibrationOffsets: TPMSCalibrationOffsets = TPMSCalibrationOffsets()
    ) {
        self.payloadFormat = payloadFormat
        self.calibrationOffsets = calibrationOffsets
    }

    public func decodeManufacturerData(_ data: Data, rssi: Int) -> TPMSSensorReading? {
        decodeManufacturerData(data, rssi: rssi, assignedPosition: nil, timestamp: Date())
    }

    public func decodeManufacturerData(
        _ data: Data,
        rssi: Int,
        assignedPosition: TirePosition?,
        timestamp: Date = Date()
    ) -> TPMSSensorReading? {
        guard data.count >= 8 else { return nil }

        let bytes = [UInt8](data)
        let companyID = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
        if payloadFormat == .autoDetect && Self.ignoredCompanyIDs.contains(companyID) {
            return nil
        }

        let decoded: TPMSSensorReading?
        switch payloadFormat {
        case .extended18Byte:
            decoded = decodeExtendedFrame(bytes: bytes, rssi: rssi, position: assignedPosition, timestamp: timestamp)
        case .compact10Byte:
            decoded = decodeCompactFrame(bytes: bytes, rssi: rssi, position: assignedPosition, timestamp: timestamp)
        case .autoDetect:
            if bytes.count >= 16,
               let extended = decodeExtendedFrame(bytes: bytes, rssi: rssi, position: assignedPosition, timestamp: timestamp) {
                decoded = extended
            } else {
                decoded = decodeCompactFrame(bytes: bytes, rssi: rssi, position: assignedPosition, timestamp: timestamp)
            }
        }

        guard let reading = decoded else { return nil }
        let adjustedPSI = max(0.0, reading.pressurePSI + calibrationOffsets.offset(for: assignedPosition))
        return TPMSSensorReading(
            sensorHexID: reading.sensorHexID,
            position: assignedPosition ?? reading.position,
            pressurePSI: adjustedPSI,
            temperatureCelsius: reading.temperatureCelsius,
            batteryLow: reading.batteryLow,
            rssi: rssi,
            timestamp: timestamp
        )
    }

    /// Decodes standard 16-to-18-byte motorcycle external BLE TPMS frames:
    /// [0..1 Company/Header][2..7 6-byte Sensor ID][8..11 Pressure Pa (LE)][12..15 Temp 0.01C (LE)][16 Battery %][17 Alarm]
    /// (Also handles 16-byte frames without the 2-byte company prefix.)
    private func decodeExtendedFrame(
        bytes: [UInt8],
        rssi: Int,
        position: TirePosition?,
        timestamp: Date
    ) -> TPMSSensorReading? {
        let offset = bytes.count >= 18 ? 2 : 0
        guard bytes.count >= offset + 16 else { return nil }

        let idSlice = bytes[offset..<(offset + 6)]
        let hexID = idSlice.map { String(format: "%02X", $0) }.joined()
        guard hexID != "000000000000", hexID != "FFFFFFFFFFFF" else { return nil }

        let rawPressure = readInt32LE(bytes, at: offset + 6)
        let rawTemp = readInt32LE(bytes, at: offset + 10)
        let batteryByte = bytes[offset + 14]
        let alarmByte = bytes[offset + 15]

        let pressurePSI: Double
        if rawPressure > 10_000 {
            // Encoded in Pascals (e.g. 220_632 Pa ~= 32.0 PSI)
            pressurePSI = Double(rawPressure) / Self.pascalsPerPSI
        } else {
            // Encoded in tenths of kPa (e.g. 2206 = 220.6 kPa ~= 32.0 PSI)
            pressurePSI = (Double(rawPressure) / 10.0) / Self.kPaPerPSI
        }

        let tempC: Double
        if abs(rawTemp) > 200 {
            tempC = Double(rawTemp) / 100.0
        } else {
            tempC = Double(rawTemp)
        }

        guard Self.plausiblePSIRange.contains(pressurePSI),
              Self.plausibleTempCRange.contains(tempC) else {
            return nil
        }

        let batteryLow = (batteryByte <= 20) || ((alarmByte & 0x02) != 0)
        return TPMSSensorReading(
            sensorHexID: hexID,
            position: position,
            pressurePSI: pressurePSI,
            temperatureCelsius: tempC,
            batteryLow: batteryLow,
            rssi: rssi,
            timestamp: timestamp
        )
    }

    /// Decodes compact 8-to-14-byte Bosch / motorcycle BLE TPMS frames:
    /// [0..1 Company ID][2..5 4-byte Sensor ID][6..7 Pressure (0.1 kPa BE)][8 Temp (C + 40)][9 Status/Battery]
    private func decodeCompactFrame(
        bytes: [UInt8],
        rssi: Int,
        position: TirePosition?,
        timestamp: Date
    ) -> TPMSSensorReading? {
        guard bytes.count >= 9 else { return nil }

        let idSlice = bytes[2..<6]
        let hexID = idSlice.map { String(format: "%02X", $0) }.joined()
        guard hexID != "00000000", hexID != "FFFFFFFF" else { return nil }

        let rawPressureBE = (UInt16(bytes[6]) << 8) | UInt16(bytes[7])
        let pressureKPa = Double(rawPressureBE) / 10.0
        let pressurePSI = pressureKPa / Self.kPaPerPSI
        let tempC = Double(bytes[8]) - 40.0
        let statusByte = bytes.count >= 10 ? bytes[9] : 0

        guard Self.plausiblePSIRange.contains(pressurePSI),
              Self.plausibleTempCRange.contains(tempC) else {
            return nil
        }

        let batteryLow = (statusByte & 0x01) != 0 || (statusByte & 0x80) != 0
        return TPMSSensorReading(
            sensorHexID: hexID,
            position: position,
            pressurePSI: pressurePSI,
            temperatureCelsius: tempC,
            batteryLow: batteryLow,
            rssi: rssi,
            timestamp: timestamp
        )
    }

    private func readInt32LE(_ bytes: [UInt8], at start: Int) -> Int32 {
        let b0 = UInt32(bytes[start])
        let b1 = UInt32(bytes[start + 1]) << 8
        let b2 = UInt32(bytes[start + 2]) << 16
        let b3 = UInt32(bytes[start + 3]) << 24
        return Int32(bitPattern: b0 | b1 | b2 | b3)
    }
}

// MARK: - 3. Passive CoreBluetooth Bosch TPMS Scanner

public enum TPMSBluetoothAuthorizationState: String, Equatable, Sendable {
    case unknown
    case poweredOff
    case unauthorized
    case unsupported
    case scanning
    case readyIdle
}

/// Candidate metadata tracked during Learn Mode so valve-tap pressure drops highlight instantly.
public struct TPMSLearnCandidateInsight: Identifiable, Equatable, Sendable {
    public var id: String { reading.sensorHexID }
    public let reading: TPMSSensorReading
    public let pressureDeltaLast10sPSI: Double
    public let isValveTapDetected: Bool

    public init(reading: TPMSSensorReading, pressureDeltaLast10sPSI: Double) {
        self.reading = reading
        self.pressureDeltaLast10sPSI = pressureDeltaLast10sPSI
        self.isValveTapDetected = abs(pressureDeltaLast10sPSI) >= 0.5
    }
}

/// Dedicated queue-isolated CoreBluetooth passive scanner delegate.
/// Never connects to TPMS peripherals — only listens to passive advertisements with duplicates enabled.
private final class PassiveTPMSBLEScannerBridge: NSObject, CBCentralManagerDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.wayfindr.hardware.tpms.ble", qos: .userInitiated)
    private var centralManager: CBCentralManager?
    private var shouldScanWhenPoweredOn = false

    private let onStateChanged: @Sendable (CBManagerState) -> Void
    private let onManufacturerData: @Sendable (Data, Int) -> Void

    init(
        onStateChanged: @escaping @Sendable (CBManagerState) -> Void,
        onManufacturerData: @escaping @Sendable (Data, Int) -> Void
    ) {
        self.onStateChanged = onStateChanged
        self.onManufacturerData = onManufacturerData
        super.init()
    }

    deinit {
        centralManager?.stopScan()
        centralManager?.delegate = nil
    }

    func startPassiveScanning() {
        queue.async { [weak self] in
            guard let self else { return }
            self.shouldScanWhenPoweredOn = true
            if self.centralManager == nil {
                self.centralManager = CBCentralManager(
                    delegate: self,
                    queue: self.queue,
                    options: [CBCentralManagerOptionShowPowerAlertKey: true]
                )
            } else if self.centralManager?.state == .poweredOn {
                self.beginScanLocked()
            }
        }
    }

    func stopPassiveScanning() {
        queue.async { [weak self] in
            guard let self else { return }
            self.shouldScanWhenPoweredOn = false
            self.centralManager?.stopScan()
        }
    }

    private func beginScanLocked() {
        guard let centralManager, centralManager.state == .poweredOn else { return }
        centralManager.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let state = central.state
        if state == .poweredOn && shouldScanWhenPoweredOn {
            beginScanLocked()
        } else if state != .poweredOn {
            central.stopScan()
        }
        onStateChanged(state)
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        guard let manufacturerData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
              !manufacturerData.isEmpty else {
            return
        }
        let rssiValue = RSSI.intValue
        // CoreBluetooth reports 127 when RSSI is unavailable; normalize to -95 dBm fallback.
        let sanitizedRSSI = (rssiValue == 127) ? -95 : rssiValue
        onManufacturerData(manufacturerData, sanitizedRSSI)
    }
}

/// Manages passive Bosch TPMS advertisement scanning, Learn Mode candidate ranking, and live tire state.
@MainActor
public final class BoschTPMSCentralManager: ObservableObject {
    @Published public private(set) var bluetoothState: TPMSBluetoothAuthorizationState = .unknown
    @Published public private(set) var frontReading: TPMSSensorReading?
    @Published public private(set) var rearReading: TPMSSensorReading?
    @Published public private(set) var learnInsights: [TPMSLearnCandidateInsight] = []
    @Published public private(set) var isScanning: Bool = false

    public let registry: TPMSSensorRegistry
    public var decoder: BoschTPMSBroadcastDecoder

    /// Readings older than 120 seconds are flagged stale so the cockpit never trusts frozen PSI.
    public let staleThresholdSeconds: TimeInterval = 120.0

    private var scannerBridge: PassiveTPMSBLEScannerBridge?
    private var baselineHistory: [String: (pressurePSI: Double, timestamp: Date)] = [:]

    public init(
        registry: TPMSSensorRegistry,
        decoder: BoschTPMSBroadcastDecoder = BoschTPMSBroadcastDecoder()
    ) {
        self.registry = registry
        self.decoder = decoder
        self.scannerBridge = PassiveTPMSBLEScannerBridge(
            onStateChanged: { [weak self] cbState in
                Task { @MainActor [weak self] in
                    self?.handleBluetoothState(cbState)
                }
            },
            onManufacturerData: { [weak self] data, rssi in
                Task { @MainActor [weak self] in
                    self?.handleManufacturerAdvertisement(data: data, rssi: rssi)
                }
            }
        )
    }

    public var isFrontReadingStale: Bool {
        guard let frontReading else { return true }
        return Date().timeIntervalSince(frontReading.timestamp) > staleThresholdSeconds
    }

    public var isRearReadingStale: Bool {
        guard let rearReading else { return true }
        return Date().timeIntervalSince(rearReading.timestamp) > staleThresholdSeconds
    }

    public var hasActiveTireAlert: Bool {
        let frontAlert = frontReading?.isPressureAlertActive == true || frontReading?.batteryLow == true
        let rearAlert = rearReading?.isPressureAlertActive == true || rearReading?.batteryLow == true
        return frontAlert || rearAlert
    }

    public func startPassiveScanning() {
        isScanning = true
        scannerBridge?.startPassiveScanning()
        SanitizedHardwareLogger.info("Started passive CoreBluetooth TPMS advertisement scan.")
    }

    public func stopPassiveScanning() {
        isScanning = false
        scannerBridge?.stopPassiveScanning()
        if bluetoothState == .scanning {
            bluetoothState = .readyIdle
        }
        SanitizedHardwareLogger.info("Stopped passive CoreBluetooth TPMS scan.")
    }

    /// Starts interactive Learn Sensor mode only when motorcycle speed is within MotionLockPolicy (<= 5 km/h).
    @discardableResult
    public func beginLearnMode(for position: TirePosition, currentSpeedKmh: Double) -> Bool {
        let policy = MotionLockPolicy(currentSpeedKmh: currentSpeedKmh)
        guard !policy.isInputLocked else {
            SanitizedHardwareLogger.warning("Blocked TPMS Learn Mode while riding above 5 km/h.")
            return false
        }
        baselineHistory.removeAll()
        learnInsights.removeAll()
        registry.beginLearnMode(for: position)
        if !isScanning {
            startPassiveScanning()
        }
        SanitizedHardwareLogger.info("Entered TPMS Learn Mode for \(position.label) tire.")
        return true
    }

    public func stopLearnMode() {
        registry.stopLearnMode()
        learnInsights.removeAll()
        baselineHistory.removeAll()
    }

    public func confirmLearnAssignment(sensorHexID: String, for position: TirePosition) {
        registry.assignSensor(hexID: sensorHexID, to: position)
        SanitizedHardwareLogger.info(
            "Paired TPMS sensor \(SanitizedHardwareLogger.redactIdentifier(sensorHexID)) to \(position.label) wheel."
        )
        learnInsights.removeAll()
        baselineHistory.removeAll()
    }

    /// Allows the Sherpa 450 simulator (or unit tests) to inject decoded readings through the exact same pipeline.
    public func ingestReading(_ reading: TPMSSensorReading) {
        let pairedPosition = registry.position(forSensorHexID: reading.sensorHexID) ?? reading.position
        let resolvedReading = TPMSSensorReading(
            sensorHexID: reading.sensorHexID,
            position: pairedPosition,
            pressurePSI: reading.pressurePSI,
            temperatureCelsius: reading.temperatureCelsius,
            batteryLow: reading.batteryLow,
            rssi: reading.rssi,
            timestamp: reading.timestamp
        )

        if case .scanningForUnpairedSensors = registry.discoveryState {
            registry.registerDiscoveredBroadcast(resolvedReading)
            updateLearnInsights(with: resolvedReading)
        }

        switch pairedPosition {
        case .front:
            frontReading = resolvedReading
        case .rear:
            rearReading = resolvedReading
        case .none:
            break
        }
    }

    private func handleBluetoothState(_ cbState: CBManagerState) {
        switch cbState {
        case .poweredOn:
            bluetoothState = isScanning ? .scanning : .readyIdle
        case .poweredOff:
            bluetoothState = .poweredOff
        case .unauthorized:
            bluetoothState = .unauthorized
        case .unsupported:
            bluetoothState = .unsupported
        case .resetting, .unknown:
            bluetoothState = .unknown
        @unknown default:
            bluetoothState = .unknown
        }
    }

    private func handleManufacturerAdvertisement(data: Data, rssi: Int) {
        guard let initial = decoder.decodeManufacturerData(data, rssi: rssi) else { return }
        let pairedPosition = registry.position(forSensorHexID: initial.sensorHexID)
        let calibrated = decoder.decodeManufacturerData(
            data,
            rssi: rssi,
            assignedPosition: pairedPosition,
            timestamp: initial.timestamp
        ) ?? initial
        ingestReading(calibrated)
    }

    private func updateLearnInsights(with reading: TPMSSensorReading) {
        let now = reading.timestamp
        let baseline: (pressurePSI: Double, timestamp: Date)
        if let existing = baselineHistory[reading.sensorHexID],
           now.timeIntervalSince(existing.timestamp) <= 10.0 {
            baseline = existing
        } else {
            baseline = (reading.pressurePSI, now)
            baselineHistory[reading.sensorHexID] = baseline
        }

        let deltaPSI = reading.pressurePSI - baseline.pressurePSI
        let insight = TPMSLearnCandidateInsight(reading: reading, pressureDeltaLast10sPSI: deltaPSI)

        if let idx = learnInsights.firstIndex(where: { $0.id == insight.id }) {
            learnInsights[idx] = insight
        } else {
            learnInsights.append(insight)
        }

        // Prioritize sensors showing an active valve-tap pressure drop, then strongest RSSI.
        learnInsights.sort { lhs, rhs in
            if lhs.isValveTapDetected != rhs.isValveTapDetected {
                return lhs.isValveTapDetected && !rhs.isValveTapDetected
            }
            return lhs.reading.rssi > rhs.reading.rssi
        }
    }
}

// MARK: - 4. OBD-II Models, Transport Contract & ISO 15765-4 PID Parser

public enum OBDTransportKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case bleGATT = "BLE 4.0/5.0 (CarPlay Safe)"
    case wifiTCP = "Wi-Fi ELM327 (Fallback)"
    case sherpa450Simulator = "Sherpa 450 Simulator"

    public var id: String { rawValue }
}

public enum OBDConnectionState: Equatable, Sendable {
    case disconnected
    case connecting
    case initializingAdapter
    case streaming
    case failed(String)
}

public enum OBDTransportError: Error, LocalizedError, Sendable {
    case bluetoothUnavailable
    case adapterNotFound
    case characteristicNotFound
    case notConnected
    case invalidEndpoint
    case commandTimeout(command: String)
    case transportClosed
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .bluetoothUnavailable:
            return "Bluetooth is powered off or unauthorized."
        case .adapterNotFound:
            return "No compatible BLE OBD-II ELM327/STN2120 adapter found."
        case .characteristicNotFound:
            return "Connected BLE adapter is missing ELM327 serial GATT characteristics."
        case .notConnected:
            return "OBD-II adapter is not connected."
        case .invalidEndpoint:
            return "Invalid Wi-Fi ELM327 host or TCP port."
        case .commandTimeout(let cmd):
            return "OBD-II command timed out: \(cmd)"
        case .transportClosed:
            return "OBD-II transport connection closed."
        case .invalidResponse:
            return "OBD-II adapter returned an unreadable response."
        }
    }
}

public struct OBDDiagnosticTroubleCode: Identifiable, Equatable, Codable, Sendable {
    public var id: String { code }
    public let code: String
    public let systemPrefix: String
    public let detectedAt: Date

    public init(code: String, detectedAt: Date = Date()) {
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        self.code = normalized
        self.systemPrefix = String(normalized.prefix(1))
        self.detectedAt = detectedAt
    }
}

public protocol OBDTransportProtocol: Sendable {
    var transportKind: OBDTransportKind { get }
    func connect() async throws
    func disconnect() async
    func sendRawValidatedCommand(_ command: String, timeoutSeconds: TimeInterval) async throws -> String
}

/// Pure ELM327 / ISO 15765-4 CAN response parser for standard Mode 01 PIDs, AT RV, and Mode 03 DTCs.
public enum OBDPIDParser {
    private static let noiseTokens: [String] = [
        "SEARCHING...",
        "BUS INIT...",
        "BUS INIT: OK",
        "NO DATA",
        "UNABLE TO CONNECT",
        "CAN ERROR",
        "STOPPED",
        "OK",
        "?",
        ">"
    ]

    public static func cleanHexString(from rawResponse: String) -> String {
        var working = rawResponse.uppercased()
        for token in noiseTokens {
            working = working.replacingOccurrences(of: token, with: " ")
        }
        let hexChars = working.unicodeScalars.filter { scalar in
            (scalar >= "0" && scalar <= "9") || (scalar >= "A" && scalar <= "F")
        }
        return String(String.UnicodeScalarView(hexChars))
    }

    public static func parseEngineRPM(from rawResponse: String) -> Double? {
        guard let bytes = payloadBytes(forHeader: "410C", expectedCount: 2, from: rawResponse) else {
            return nil
        }
        let raw = (Int(bytes[0]) << 8) | Int(bytes[1])
        return Double(raw) / 4.0
    }

    public static func parseVehicleSpeedKmh(from rawResponse: String) -> Double? {
        guard let bytes = payloadBytes(forHeader: "410D", expectedCount: 1, from: rawResponse) else {
            return nil
        }
        return Double(bytes[0])
    }

    public static func parseCoolantTempCelsius(from rawResponse: String) -> Double? {
        guard let bytes = payloadBytes(forHeader: "4105", expectedCount: 1, from: rawResponse) else {
            return nil
        }
        return Double(bytes[0]) - 40.0
    }

    public static func parseThrottlePercent(from rawResponse: String) -> Double? {
        guard let bytes = payloadBytes(forHeader: "4111", expectedCount: 1, from: rawResponse) else {
            return nil
        }
        return (Double(bytes[0]) * 100.0) / 255.0
    }

    public static func parseControlModuleVoltage(from rawResponse: String) -> Double? {
        guard let bytes = payloadBytes(forHeader: "4142", expectedCount: 2, from: rawResponse) else {
            return nil
        }
        let millivolts = (Int(bytes[0]) << 8) | Int(bytes[1])
        return Double(millivolts) / 1000.0
    }

    /// Fallback parser for ELM327 `AT RV` responses such as `"14.2V\r>"` when an ECU omits PID `01 42`.
    public static func parseAdapterVoltage(from rawResponse: String) -> Double? {
        let upper = rawResponse.uppercased()
        guard let range = upper.range(of: #"\d{1,2}\.\d{1,2}"#, options: .regularExpression),
              let value = Double(upper[range]),
              (6.0...18.5).contains(value) else {
            return nil
        }
        return value
    }

    public static func parseAmbientAirTempCelsius(from rawResponse: String) -> Double? {
        guard let bytes = payloadBytes(forHeader: "4146", expectedCount: 1, from: rawResponse) else {
            return nil
        }
        return Double(bytes[0]) - 40.0
    }

    /// Parses Mode 03 (`43 ...`) stored Diagnostic Trouble Codes into 5-character SAE J2012 strings.
    public static func parseStoredDTCs(from rawResponse: String, now: Date = Date()) -> [OBDDiagnosticTroubleCode] {
        let hex = cleanHexString(from: rawResponse)
        guard let headerRange = hex.range(of: "43") else { return [] }
        var body = String(hex[headerRange.upperBound...])

        // ISO 15765-4 CAN Mode 03 responses often include a leading 1-byte DTC count before 2-byte pairs.
        if body.count >= 6 && (body.count % 4 == 2) {
            body = String(body.dropFirst(2))
        }

        let bytes = hexToBytes(body)
        var results: [OBDDiagnosticTroubleCode] = []
        var idx = 0
        while idx + 1 < bytes.count {
            let b1 = bytes[idx]
            let b2 = bytes[idx + 1]
            idx += 2
            if b1 == 0x00 && b2 == 0x00 { continue }

            let systemBits = (b1 & 0xC0) >> 6
            let prefix: String
            switch systemBits {
            case 0: prefix = "P"
            case 1: prefix = "C"
            case 2: prefix = "B"
            default: prefix = "U"
            }
            let secondDigit = (b1 & 0x30) >> 4
            let thirdDigit = b1 & 0x0F
            let code = String(format: "%@%X%X%02X", prefix, secondDigit, thirdDigit, b2)
            results.append(OBDDiagnosticTroubleCode(code: code, detectedAt: now))
        }
        return results
    }

    private static func payloadBytes(
        forHeader header: String,
        expectedCount: Int,
        from rawResponse: String
    ) -> [UInt8]? {
        let hex = cleanHexString(from: rawResponse)
        guard let range = hex.range(of: header) else { return nil }
        let suffix = String(hex[range.upperBound...])
        let neededChars = expectedCount * 2
        guard suffix.count >= neededChars else { return nil }
        let slice = String(suffix.prefix(neededChars))
        let bytes = hexToBytes(slice)
        return bytes.count == expectedCount ? bytes : nil
    }

    private static func hexToBytes(_ hex: String) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex) {
            if let byte = UInt8(hex[index..<next], radix: 16) {
                bytes.append(byte)
            }
            index = next
        }
        return bytes
    }
}

// MARK: - 5. Primary BLE GATT OBD-II Transport (CarPlay Wi-Fi Safe)

private final class BLEOBDGATTBridge: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {
    nonisolated(unsafe) private static let supportedServiceUUIDs: [CBUUID] = [
        CBUUID(string: "FFF0"), // Standard ELM327 BLE (Veepeak, Vgate, generic)
        CBUUID(string: "FFE0"), // HM-10 / ELM327 BLE serial bridge
        CBUUID(string: "18F0")  // Vgate iCar Pro / STN2120 BLE 4.0
    ]

    nonisolated(unsafe) private static let preferredWriteUUIDs: Set<CBUUID> = [
        CBUUID(string: "FFF2"),
        CBUUID(string: "FFE1"),
        CBUUID(string: "2AF1")
    ]

    nonisolated(unsafe) private static let preferredNotifyUUIDs: Set<CBUUID> = [
        CBUUID(string: "FFF1"),
        CBUUID(string: "FFE1"),
        CBUUID(string: "2AF0")
    ]

    private let queue = DispatchQueue(label: "com.wayfindr.hardware.obd.ble", qos: .userInitiated)
    private var centralManager: CBCentralManager?
    private var connectedPeripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?

    private var connectContinuation: CheckedContinuation<Void, Error>?
    private var connectTimeoutWorkItem: DispatchWorkItem?

    private var commandContinuation: CheckedContinuation<String, Error>?
    private var commandTimeoutWorkItem: DispatchWorkItem?
    private var rxBuffer = Data()

    deinit {
        centralManager?.stopScan()
        if let peripheral = connectedPeripheral {
            centralManager?.cancelPeripheralConnection(peripheral)
        }
        centralManager?.delegate = nil
    }

    func connect(timeoutSeconds: TimeInterval = 12.0) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: OBDTransportError.transportClosed)
                    return
                }
                if self.writeCharacteristic != nil && self.connectedPeripheral?.state == .connected {
                    continuation.resume()
                    return
                }

                self.failPendingConnect(with: OBDTransportError.transportClosed)
                self.connectContinuation = continuation

                let timeout = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.centralManager?.stopScan()
                    self.failPendingConnect(with: OBDTransportError.adapterNotFound)
                }
                self.connectTimeoutWorkItem = timeout
                self.queue.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeout)

                if self.centralManager == nil {
                    self.centralManager = CBCentralManager(delegate: self, queue: self.queue)
                } else {
                    self.handleCentralStateLocked()
                }
            }
        }
    }

    func disconnect() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                self.centralManager?.stopScan()
                if let peripheral = self.connectedPeripheral {
                    self.centralManager?.cancelPeripheralConnection(peripheral)
                }
                self.connectedPeripheral = nil
                self.writeCharacteristic = nil
                self.notifyCharacteristic = nil
                self.rxBuffer.removeAll()
                self.failPendingConnect(with: OBDTransportError.transportClosed)
                self.failPendingCommand(with: OBDTransportError.transportClosed)
                continuation.resume()
            }
        }
    }

    func sendCommand(_ command: String, timeoutSeconds: TimeInterval) async throws -> String {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: OBDTransportError.transportClosed)
                    return
                }
                guard let peripheral = self.connectedPeripheral,
                      peripheral.state == .connected,
                      let txChar = self.writeCharacteristic else {
                    continuation.resume(throwing: OBDTransportError.notConnected)
                    return
                }

                self.failPendingCommand(with: OBDTransportError.transportClosed)
                self.rxBuffer.removeAll()
                self.commandContinuation = continuation

                let timeout = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.failPendingCommand(with: OBDTransportError.commandTimeout(command: command))
                }
                self.commandTimeoutWorkItem = timeout
                self.queue.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeout)

                let wirePayload = Data("\(command)\r".utf8)
                let writeType: CBCharacteristicWriteType = txChar.properties.contains(.writeWithoutResponse)
                    ? .withoutResponse
                    : .withResponse
                peripheral.writeValue(wirePayload, for: txChar, type: writeType)
            }
        }
    }

    private func handleCentralStateLocked() {
        guard let central = centralManager else { return }
        switch central.state {
        case .poweredOn:
            central.scanForPeripherals(
                withServices: Self.supportedServiceUUIDs,
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
            )
        case .poweredOff, .unauthorized, .unsupported:
            failPendingConnect(with: OBDTransportError.bluetoothUnavailable)
        default:
            break
        }
    }

    private func completePendingConnect() {
        connectTimeoutWorkItem?.cancel()
        connectTimeoutWorkItem = nil
        if let cont = connectContinuation {
            connectContinuation = nil
            cont.resume()
        }
    }

    private func failPendingConnect(with error: Error) {
        connectTimeoutWorkItem?.cancel()
        connectTimeoutWorkItem = nil
        if let cont = connectContinuation {
            connectContinuation = nil
            cont.resume(throwing: error)
        }
    }

    private func completePendingCommand(with response: String) {
        commandTimeoutWorkItem?.cancel()
        commandTimeoutWorkItem = nil
        if let cont = commandContinuation {
            commandContinuation = nil
            cont.resume(returning: response)
        }
    }

    private func failPendingCommand(with error: Error) {
        commandTimeoutWorkItem?.cancel()
        commandTimeoutWorkItem = nil
        if let cont = commandContinuation {
            commandContinuation = nil
            cont.resume(throwing: error)
        }
    }

    // MARK: CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        handleCentralStateLocked()
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        guard connectedPeripheral == nil else { return }
        central.stopScan()
        connectedPeripheral = peripheral
        peripheral.delegate = self
        SanitizedHardwareLogger.info(
            "Discovered BLE OBD-II adapter \(SanitizedHardwareLogger.redactIdentifier(peripheral.identifier.uuidString))."
        )
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices(Self.supportedServiceUUIDs)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        connectedPeripheral = nil
        failPendingConnect(with: error ?? OBDTransportError.adapterNotFound)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        connectedPeripheral = nil
        writeCharacteristic = nil
        notifyCharacteristic = nil
        failPendingCommand(with: error ?? OBDTransportError.transportClosed)
        failPendingConnect(with: error ?? OBDTransportError.transportClosed)
    }

    // MARK: CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            failPendingConnect(with: error)
            return
        }
        guard let services = peripheral.services, !services.isEmpty else {
            failPendingConnect(with: OBDTransportError.characteristicNotFound)
            return
        }
        for service in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            failPendingConnect(with: error)
            return
        }
        guard let chars = service.characteristics else { return }

        for char in chars {
            if Self.preferredWriteUUIDs.contains(char.uuid)
                || (writeCharacteristic == nil && (char.properties.contains(.write) || char.properties.contains(.writeWithoutResponse))) {
                writeCharacteristic = char
            }
            if Self.preferredNotifyUUIDs.contains(char.uuid)
                || (notifyCharacteristic == nil && (char.properties.contains(.notify) || char.properties.contains(.indicate))) {
                notifyCharacteristic = char
                peripheral.setNotifyValue(true, for: char)
            }
        }

        if writeCharacteristic != nil, let notify = notifyCharacteristic, notify.isNotifying {
            completePendingConnect()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            failPendingConnect(with: error)
            return
        }
        if characteristic.uuid == notifyCharacteristic?.uuid,
           characteristic.isNotifying,
           writeCharacteristic != nil {
            completePendingConnect()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            failPendingCommand(with: error)
            return
        }
        guard let chunk = characteristic.value, !chunk.isEmpty else { return }
        rxBuffer.append(chunk)

        // ELM327 terminates every completed response with ASCII '>' (0x3E).
        if rxBuffer.contains(0x3E) {
            let text = String(decoding: rxBuffer, as: UTF8.self)
            rxBuffer.removeAll()
            completePendingCommand(with: text)
        }
    }
}

/// Primary BLE 4.0/5.0 GATT OBD-II transport so Wi-Fi stays free for Wireless Apple CarPlay.
public actor BLEOBDTransport: OBDTransportProtocol {
    public let transportKind: OBDTransportKind = .bleGATT
    private let bridge = BLEOBDGATTBridge()

    public init() {}

    public func connect() async throws {
        try await bridge.connect()
    }

    public func disconnect() async {
        await bridge.disconnect()
    }

    public func sendRawValidatedCommand(_ command: String, timeoutSeconds: TimeInterval = 2.5) async throws -> String {
        try await bridge.sendCommand(command, timeoutSeconds: timeoutSeconds)
    }
}

// MARK: - 6. Fallback Wi-Fi TCP OBD-II Transport (NWConnection)

private final class WiFiOBDSocketBridge: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.wayfindr.hardware.obd.wifi", qos: .userInitiated)
    private let host: String
    private let port: UInt16

    private var connection: NWConnection?
    private var connectContinuation: CheckedContinuation<Void, Error>?
    private var connectTimeoutWorkItem: DispatchWorkItem?

    private var commandContinuation: CheckedContinuation<String, Error>?
    private var commandTimeoutWorkItem: DispatchWorkItem?
    private var rxBuffer = Data()

    init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    deinit {
        connection?.cancel()
    }

    func connect(timeoutSeconds: TimeInterval = 8.0) async throws {
        guard NWEndpoint.Port(rawValue: port) != nil else {
            throw OBDTransportError.invalidEndpoint
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: OBDTransportError.transportClosed)
                    return
                }
                guard let nwPort = NWEndpoint.Port(rawValue: self.port) else {
                    continuation.resume(throwing: OBDTransportError.invalidEndpoint)
                    return
                }
                let nwHost = NWEndpoint.Host(self.host)
                self.connection?.cancel()
                self.failPendingConnect(with: OBDTransportError.transportClosed)

                let conn = NWConnection(host: nwHost, port: nwPort, using: .tcp)
                self.connection = conn
                self.connectContinuation = continuation

                let timeout = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.connection?.cancel()
                    self.failPendingConnect(with: OBDTransportError.commandTimeout(command: "TCP CONNECT"))
                }
                self.connectTimeoutWorkItem = timeout
                self.queue.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeout)

                conn.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.completePendingConnect()
                        self.startReceiveLoopLocked()
                    case .failed(let error):
                        self.failPendingConnect(with: error)
                        self.failPendingCommand(with: error)
                    case .cancelled:
                        self.failPendingConnect(with: OBDTransportError.transportClosed)
                        self.failPendingCommand(with: OBDTransportError.transportClosed)
                    default:
                        break
                    }
                }
                conn.start(queue: self.queue)
            }
        }
    }

    func disconnect() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                self.connection?.cancel()
                self.connection = nil
                self.rxBuffer.removeAll()
                self.failPendingConnect(with: OBDTransportError.transportClosed)
                self.failPendingCommand(with: OBDTransportError.transportClosed)
                continuation.resume()
            }
        }
    }

    func sendCommand(_ command: String, timeoutSeconds: TimeInterval) async throws -> String {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: OBDTransportError.transportClosed)
                    return
                }
                guard let conn = self.connection, conn.state == .ready else {
                    continuation.resume(throwing: OBDTransportError.notConnected)
                    return
                }

                self.failPendingCommand(with: OBDTransportError.transportClosed)
                self.rxBuffer.removeAll()
                self.commandContinuation = continuation

                let timeout = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.failPendingCommand(with: OBDTransportError.commandTimeout(command: command))
                }
                self.commandTimeoutWorkItem = timeout
                self.queue.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeout)

                let payload = Data("\(command)\r".utf8)
                conn.send(content: payload, completion: .contentProcessed { [weak self] error in
                    if let error {
                        self?.failPendingCommand(with: error)
                    }
                })
            }
        }
    }

    private func startReceiveLoopLocked() {
        guard let conn = connection else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.rxBuffer.append(data)
                if self.rxBuffer.contains(0x3E) {
                    let response = String(decoding: self.rxBuffer, as: UTF8.self)
                    self.rxBuffer.removeAll()
                    self.completePendingCommand(with: response)
                }
            }
            if let error {
                self.failPendingCommand(with: error)
                return
            }
            if isComplete {
                self.failPendingCommand(with: OBDTransportError.transportClosed)
                return
            }
            self.startReceiveLoopLocked()
        }
    }

    private func completePendingConnect() {
        connectTimeoutWorkItem?.cancel()
        connectTimeoutWorkItem = nil
        if let cont = connectContinuation {
            connectContinuation = nil
            cont.resume()
        }
    }

    private func failPendingConnect(with error: Error) {
        connectTimeoutWorkItem?.cancel()
        connectTimeoutWorkItem = nil
        if let cont = connectContinuation {
            connectContinuation = nil
            cont.resume(throwing: error)
        }
    }

    private func completePendingCommand(with response: String) {
        commandTimeoutWorkItem?.cancel()
        commandTimeoutWorkItem = nil
        if let cont = commandContinuation {
            commandContinuation = nil
            cont.resume(returning: response)
        }
    }

    private func failPendingCommand(with error: Error) {
        commandTimeoutWorkItem?.cancel()
        commandTimeoutWorkItem = nil
        if let cont = commandContinuation {
            commandContinuation = nil
            cont.resume(throwing: error)
        }
    }
}

/// Fallback Wi-Fi TCP ELM327 transport (default 192.168.0.10:35000).
public actor WiFiOBDTransport: OBDTransportProtocol {
    public let transportKind: OBDTransportKind = .wifiTCP
    private let bridge: WiFiOBDSocketBridge

    public init(host: String = "192.168.0.10", port: UInt16 = 35000) {
        self.bridge = WiFiOBDSocketBridge(host: host, port: port)
    }

    public func connect() async throws {
        try await bridge.connect()
    }

    public func disconnect() async {
        await bridge.disconnect()
    }

    public func sendRawValidatedCommand(_ command: String, timeoutSeconds: TimeInterval = 2.5) async throws -> String {
        try await bridge.sendCommand(command, timeoutSeconds: timeoutSeconds)
    }
}

// MARK: - 7. Firewall-Protected Read-Only OBD-II Telemetry Streamer

public enum OBDThermalPollingInterval {
    public static func milliseconds(for state: ProcessInfo.ThermalState) -> UInt64 {
        switch state {
        case .nominal: return 120
        case .fair: return 220
        case .serious: return 400
        case .critical: return 700
        @unknown default: return 250
        }
    }
}

/// Streams live ISO 15765-4 CAN telemetry strictly through `OBDCommandFirewall`.
public actor OBDTelemetryStreamer {
    private let transport: any OBDTransportProtocol
    private let firewall: OBDCommandFirewall

    private var lastSnapshot = OBDTelemetrySnapshot()
    private var externalSpeedKmh: Double = 0.0
    private var pollingIntervalMs: UInt64 = 120
    private var isStreamingActive = false
    private var pollingTask: Task<Void, Never>?

    private static let initSequence: [OBDCommand] = [
        .resetAdapter,                                             // AT Z
        .echoOff,                                                  // AT E0
        OBDCommand(rawCommand: "AT L0", category: .adapterInit),   // Linefeeds off
        OBDCommand(rawCommand: "AT S0", category: .adapterInit),   // Spaces off
        OBDCommand(rawCommand: "AT H0", category: .adapterInit),   // Headers off
        .selectCAN500k                                             // AT SP 6 (ISO 15765-4 11-bit 500 kbps)
    ]

    private static let adapterVoltageFallbackCommand = OBDCommand(
        rawCommand: "AT RV",
        category: .adapterInit
    )

    public init(
        transport: any OBDTransportProtocol,
        firewall: OBDCommandFirewall = OBDCommandFirewall()
    ) {
        self.transport = transport
        self.firewall = firewall
    }

    /// Updates GPS-sourced speed so stationary DTC guards remain enforced even if OBD speed lags.
    public func updateExternalSpeed(kmh: Double) {
        externalSpeedKmh = max(0.0, kmh)
    }

    public func updateThermalState(_ thermalState: ProcessInfo.ThermalState) {
        pollingIntervalMs = OBDThermalPollingInterval.milliseconds(for: thermalState)
    }

    private var conservativeCurrentSpeedKmh: Double {
        max(lastSnapshot.vehicleSpeedKmh, externalSpeedKmh)
    }

    /// Starts connecting, initializing the ELM327 adapter, and emitting live snapshots.
    public func startStreaming(
        onStateChange: @escaping @Sendable (OBDConnectionState) -> Void
    ) -> AsyncStream<OBDTelemetrySnapshot> {
        pollingTask?.cancel()
        isStreamingActive = true

        let (stream, continuation) = AsyncStream.makeStream(of: OBDTelemetrySnapshot.self)
        let task = Task { [weak self] in
            guard let self else {
                continuation.finish()
                return
            }
            await self.runSessionLoop(
                continuation: continuation,
                onStateChange: onStateChange
            )
        }
        self.pollingTask = task
        continuation.onTermination = { _ in
            task.cancel()
        }
        return stream
    }

    public func stopStreaming() async {
        isStreamingActive = false
        pollingTask?.cancel()
        pollingTask = nil
        await transport.disconnect()
    }

    /// Stationary-only Mode 03 DTC read. Double-enforced by `OBDCommandFirewall` (<= 0.5 km/h).
    public func readStoredDTCs() async throws -> [OBDDiagnosticTroubleCode] {
        let response = try await executeProtectedCommand(.readStoredDTCs, timeoutSeconds: 4.0)
        return OBDPIDParser.parseStoredDTCs(from: response)
    }

    /// Every single outbound byte passes through `OBDCommandFirewall.validate(_:currentVehicleSpeedKmh:)`.
    public func executeProtectedCommand(
        _ command: OBDCommand,
        timeoutSeconds: TimeInterval = 2.5
    ) async throws -> String {
        let validated = try await firewall.validate(
            command,
            currentVehicleSpeedKmh: conservativeCurrentSpeedKmh
        )
        return try await transport.sendRawValidatedCommand(validated, timeoutSeconds: timeoutSeconds)
    }

    private func runSessionLoop(
        continuation: AsyncStream<OBDTelemetrySnapshot>.Continuation,
        onStateChange: @escaping @Sendable (OBDConnectionState) -> Void
    ) async {
        var backoffSeconds: UInt64 = 2

        while !Task.isCancelled && isStreamingActive {
            do {
                onStateChange(.connecting)
                try await transport.connect()

                onStateChange(.initializingAdapter)
                for initCmd in Self.initSequence {
                    let timeout: TimeInterval = (initCmd == .resetAdapter) ? 4.0 : 2.0
                    _ = try await executeProtectedCommand(initCmd, timeoutSeconds: timeout)
                }

                backoffSeconds = 2
                onStateChange(.streaming)
                SanitizedHardwareLogger.info("OBD-II streamer active via \(transport.transportKind.rawValue).")

                var cycleIndex: UInt64 = 0
                while !Task.isCancelled && isStreamingActive {
                    let updated = try await pollSingleCycle(cycleIndex: cycleIndex)
                    lastSnapshot = updated
                    continuation.yield(updated)
                    cycleIndex &+= 1

                    try await Task.sleep(nanoseconds: pollingIntervalMs * 1_000_000)
                }
            } catch is CancellationError {
                break
            } catch {
                SanitizedHardwareLogger.warning("OBD-II session interrupted: \(error.localizedDescription)")
                onStateChange(.failed(error.localizedDescription))
                await transport.disconnect()

                guard !Task.isCancelled && isStreamingActive else { break }
                try? await Task.sleep(nanoseconds: backoffSeconds * 1_000_000_000)
                backoffSeconds = min(backoffSeconds * 2, 16)
            }
        }

        await transport.disconnect()
        onStateChange(.disconnected)
        continuation.finish()
    }

    /// Two-tier scheduler:
    /// - Fast tier (every cycle): RPM (01 0C), Speed (01 0D), Throttle (01 11)
    /// - Slow tier (every 5th cycle): Coolant (01 05), Voltage (01 42 / AT RV fallback), Ambient (01 46)
    private func pollSingleCycle(cycleIndex: UInt64) async throws -> OBDTelemetrySnapshot {
        var snapshot = lastSnapshot

        if let rpmRaw = try? await executeProtectedCommand(.engineRPM),
           let rpm = OBDPIDParser.parseEngineRPM(from: rpmRaw) {
            snapshot.engineRPM = rpm
        }

        if let speedRaw = try? await executeProtectedCommand(.vehicleSpeed),
           let speed = OBDPIDParser.parseVehicleSpeedKmh(from: speedRaw) {
            snapshot.vehicleSpeedKmh = speed
        }

        if let throttleRaw = try? await executeProtectedCommand(.throttlePosition),
           let throttle = OBDPIDParser.parseThrottlePercent(from: throttleRaw) {
            snapshot.throttlePercent = throttle
        }

        if cycleIndex % 5 == 0 {
            if let coolantRaw = try? await executeProtectedCommand(.coolantTemp),
               let coolant = OBDPIDParser.parseCoolantTempCelsius(from: coolantRaw) {
                snapshot.coolantTempCelsius = coolant
            }

            if let voltRaw = try? await executeProtectedCommand(.controlModuleVoltage),
               let volts = OBDPIDParser.parseControlModuleVoltage(from: voltRaw) {
                snapshot.batteryVoltage = volts
            } else if let rvRaw = try? await executeProtectedCommand(Self.adapterVoltageFallbackCommand),
                      let volts = OBDPIDParser.parseAdapterVoltage(from: rvRaw) {
                snapshot.batteryVoltage = volts
            }

            if let ambientRaw = try? await executeProtectedCommand(.ambientAirTemp),
               let ambient = OBDPIDParser.parseAmbientAirTempCelsius(from: ambientRaw) {
                snapshot.ambientAirTempCelsius = ambient
            }
        }

        snapshot.updatedAt = Date()
        return snapshot
    }
}

// MARK: - 8. Royal Enfield Himalayan 450 (Sherpa 450) Telemetry & TPMS Simulator

public struct Sherpa450SimulatorFrame: Equatable, Sendable {
    public let obd: OBDTelemetrySnapshot
    public let frontTPMS: TPMSSensorReading
    public let rearTPMS: TPMSSensorReading
    public let simulatedGear: Int

    public init(
        obd: OBDTelemetrySnapshot,
        frontTPMS: TPMSSensorReading,
        rearTPMS: TPMSSensorReading,
        simulatedGear: Int
    ) {
        self.obd = obd
        self.frontTPMS = frontTPMS
        self.rearTPMS = rearTPMS
        self.simulatedGear = simulatedGear
    }
}

/// Offline motorcycle telemetry simulator modeling the Himalayan 450 Sherpa 450 engine
/// (1,350 RPM idle, 4,700-5,700 RPM vibration band, 8,000+ RPM redline, liquid cooling & TPMS).
public actor Sherpa450TelemetrySimulator {
    public static let simulatedFrontSensorID = "54504D530001"
    public static let simulatedRearSensorID = "54504D530002"

    private var elapsedSeconds: Double = 0.0
    private var simulateRearPuncture: Bool = false
    private var isStationaryDemo: Bool = false
    private var tickIntervalMs: UInt64 = 120
    private var task: Task<Void, Never>?

    public init() {}

    public func setSimulateRearPuncture(_ enabled: Bool) {
        simulateRearPuncture = enabled
    }

    public func setStationaryDemo(_ stationary: Bool) {
        isStationaryDemo = stationary
    }

    public func updateThermalState(_ thermalState: ProcessInfo.ThermalState) {
        tickIntervalMs = OBDThermalPollingInterval.milliseconds(for: thermalState)
    }

    public func start() -> AsyncStream<Sherpa450SimulatorFrame> {
        task?.cancel()
        elapsedSeconds = 0.0

        let (stream, continuation) = AsyncStream.makeStream(of: Sherpa450SimulatorFrame.self)
        let runner = Task { [weak self] in
            guard let self else {
                continuation.finish()
                return
            }
            while !Task.isCancelled {
                let frame = await self.generateNextFrame()
                continuation.yield(frame)
                let sleepNs = await self.currentTickIntervalNs()
                try? await Task.sleep(nanoseconds: sleepNs)
            }
            continuation.finish()
        }
        self.task = runner
        continuation.onTermination = { _ in
            runner.cancel()
        }
        return stream
    }

    public func stop() {
        task?.cancel()
        task = nil
    }

    private func currentTickIntervalNs() -> UInt64 {
        tickIntervalMs * 1_000_000
    }

    private func generateNextFrame() -> Sherpa450SimulatorFrame {
        let dt = Double(tickIntervalMs) / 1000.0
        elapsedSeconds += dt
        let now = Date()

        let rpm: Double
        let speedKmh: Double
        let throttle: Double
        let gear: Int

        if isStationaryDemo {
            rpm = 1350.0 + sin(elapsedSeconds * 3.0) * 45.0
            speedKmh = 0.0
            throttle = 3.0
            gear = 0
        } else {
            // 24-second repeatable ride cycle: launch -> mid-range vibration band -> brisk pull -> engine brake
            let phase = elapsedSeconds.truncatingRemainder(dividingBy: 24.0)
            switch phase {
            case 0..<4:
                let t = phase / 4.0
                rpm = 1400.0 + t * 3600.0
                speedKmh = t * 48.0
                throttle = 28.0 + t * 24.0
                gear = t < 0.45 ? 1 : 2
            case 4..<12:
                // Cruise across the 4,700-5,700 RPM Sherpa 450 buzz band in 4th/5th gear
                let wave = sin((phase - 4.0) * 0.9)
                rpm = 5200.0 + wave * 650.0
                speedKmh = 78.0 + wave * 12.0
                throttle = 42.0 + wave * 10.0
                gear = 4
            case 12..<18:
                // Highway overtake pulling past 8,000 RPM redline in 5th/6th gear
                let t = (phase - 12.0) / 6.0
                rpm = 5400.0 + t * 2900.0
                speedKmh = 88.0 + t * 38.0
                throttle = 68.0 + t * 26.0
                gear = t < 0.55 ? 5 : 6
            default:
                // Deceleration back toward urban speed
                let t = (phase - 18.0) / 6.0
                rpm = 7200.0 - t * 5200.0
                speedKmh = max(0.0, 118.0 - t * 98.0)
                throttle = 5.0
                gear = t < 0.5 ? 4 : 2
            }
        }

        let coolantWarmup = min(89.0, 36.0 + elapsedSeconds * 0.85) + sin(elapsedSeconds * 0.4) * 1.2
        let voltage = rpm > 1200 ? 14.2 + sin(elapsedSeconds * 0.7) * 0.1 : 12.6
        let ambient = 29.0 + sin(elapsedSeconds * 0.1) * 0.4

        let obd = OBDTelemetrySnapshot(
            engineRPM: max(0.0, rpm),
            vehicleSpeedKmh: max(0.0, speedKmh),
            coolantTempCelsius: coolantWarmup,
            throttlePercent: min(max(throttle, 0.0), 100.0),
            batteryVoltage: voltage,
            ambientAirTempCelsius: ambient,
            updatedAt: now
        )

        let frontPSI = 32.2 + sin(elapsedSeconds * 0.25) * 0.2
        let rearPSI = simulateRearPuncture
            ? 22.4 + sin(elapsedSeconds * 0.5) * 0.15
            : 36.0 + sin(elapsedSeconds * 0.2) * 0.2

        let frontTPMS = TPMSSensorReading(
            sensorHexID: Self.simulatedFrontSensorID,
            position: .front,
            pressurePSI: frontPSI,
            temperatureCelsius: 34.5 + min(6.0, elapsedSeconds * 0.05),
            batteryLow: false,
            rssi: -58,
            timestamp: now
        )
        let rearTPMS = TPMSSensorReading(
            sensorHexID: Self.simulatedRearSensorID,
            position: .rear,
            pressurePSI: rearPSI,
            temperatureCelsius: 38.0 + min(8.0, elapsedSeconds * 0.06),
            batteryLow: false,
            rssi: -62,
            timestamp: now
        )

        return Sherpa450SimulatorFrame(
            obd: obd,
            frontTPMS: frontTPMS,
            rearTPMS: rearTPMS,
            simulatedGear: gear
        )
    }
}

// MARK: - 9. Unified Hardware Telemetry Coordinator (@MainActor)

@MainActor
public final class WayFindrHardwareCoordinator: ObservableObject {
    @Published public private(set) var obdSnapshot: OBDTelemetrySnapshot = OBDTelemetrySnapshot()
    @Published public private(set) var obdConnectionState: OBDConnectionState = .disconnected
    @Published public private(set) var activeTransportKind: OBDTransportKind = .bleGATT
    @Published public private(set) var storedDTCs: [OBDDiagnosticTroubleCode] = []
    @Published public private(set) var frontTPMS: TPMSSensorReading?
    @Published public private(set) var rearTPMS: TPMSSensorReading?
    @Published public private(set) var simulatedGear: Int?
    @Published public private(set) var isSimulatorModeEnabled: Bool = false
    @Published public private(set) var isRearPunctureSimulated: Bool = false
    @Published public private(set) var lastHardwareNotice: String?

    public let tpmsRegistry: TPMSSensorRegistry
    public let tpmsManager: BoschTPMSCentralManager
    public let firewall: OBDCommandFirewall
    public let thermalMonitor: WayFindrThermalMonitor

    private var activeStreamer: OBDTelemetryStreamer?
    private let simulator = Sherpa450TelemetrySimulator()
    private var streamConsumerTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []
    private var externalGPSSpeedKmh: Double = 0.0

    public init(
        tpmsRegistry: TPMSSensorRegistry = TPMSSensorRegistry(),
        firewall: OBDCommandFirewall = OBDCommandFirewall(),
        thermalMonitor: WayFindrThermalMonitor = WayFindrThermalMonitor()
    ) {
        self.tpmsRegistry = tpmsRegistry
        self.tpmsManager = BoschTPMSCentralManager(registry: tpmsRegistry)
        self.firewall = firewall
        self.thermalMonitor = thermalMonitor

        bindTPMSOutputs()
        bindThermalGovernor()
    }

    public var effectiveSpeedKmh: Double {
        max(obdSnapshot.vehicleSpeedKmh, externalGPSSpeedKmh)
    }

    public var motionLockPolicy: MotionLockPolicy {
        MotionLockPolicy(currentSpeedKmh: effectiveSpeedKmh)
    }

    public func updateExternalGPSSpeed(_ speedKmh: Double) {
        externalGPSSpeedKmh = max(0.0, speedKmh)
        if let streamer = activeStreamer {
            let speed = externalGPSSpeedKmh
            Task {
                await streamer.updateExternalSpeed(kmh: speed)
            }
        }
    }

    public func startTPMSMonitoring() {
        tpmsManager.startPassiveScanning()
    }

    public func stopTPMSMonitoring() {
        tpmsManager.stopPassiveScanning()
    }

    @discardableResult
    public func beginTPMSLearnMode(for position: TirePosition) -> Bool {
        if motionLockPolicy.isInputLocked {
            lastHardwareNotice = "Stop motorcycle (<= 5 km/h) before pairing TPMS sensors."
            return false
        }
        lastHardwareNotice = nil
        return tpmsManager.beginLearnMode(for: position, currentSpeedKmh: effectiveSpeedKmh)
    }

    public func assignLearnedTPMSSensor(hexID: String, to position: TirePosition) {
        tpmsManager.confirmLearnAssignment(sensorHexID: hexID, for: position)
        lastHardwareNotice = "\(position.label) TPMS sensor paired."
    }

    public func stopTPMSLearnMode() {
        tpmsManager.stopLearnMode()
    }

    /// Connects the requested OBD-II transport (or Sherpa 450 simulator).
    /// Switching transports is locked while moving above 5 km/h for rider safety.
    public func startOBD(
        transport kind: OBDTransportKind,
        wifiHost: String = "192.168.0.10",
        wifiPort: UInt16 = 35000
    ) {
        if motionLockPolicy.isInputLocked && kind != activeTransportKind {
            lastHardwareNotice = "Transport switching is locked above 5 km/h."
            return
        }

        lastHardwareNotice = nil
        activeTransportKind = kind
        streamConsumerTask?.cancel()
        streamConsumerTask = nil

        if let previous = activeStreamer {
            activeStreamer = nil
            Task { await previous.stopStreaming() }
        }

        if kind == .sherpa450Simulator {
            isSimulatorModeEnabled = true
            startSimulatorStream()
            return
        }

        isSimulatorModeEnabled = false
        simulatedGear = nil
        Task { await simulator.stop() }

        let transport: any OBDTransportProtocol
        switch kind {
        case .bleGATT:
            transport = BLEOBDTransport()
        case .wifiTCP:
            transport = WiFiOBDTransport(host: wifiHost, port: wifiPort)
        case .sherpa450Simulator:
            return
        }

        let streamer = OBDTelemetryStreamer(transport: transport, firewall: firewall)
        activeStreamer = streamer

        let currentThermal = thermalMonitor.thermalState
        let currentSpeed = externalGPSSpeedKmh

        let onStateChange: @Sendable (OBDConnectionState) -> Void = { [weak self] state in
            guard let coordinator = self else { return }
            Task { @MainActor in
                coordinator.obdConnectionState = state
            }
        }

        streamConsumerTask = Task { [weak self] in
            await streamer.updateThermalState(currentThermal)
            await streamer.updateExternalSpeed(kmh: currentSpeed)
            let stream = await streamer.startStreaming(onStateChange: onStateChange)
            for await snapshot in stream {
                guard !Task.isCancelled, let self else { break }
                self.obdSnapshot = snapshot
            }
        }
    }

    public func stopOBD() {
        streamConsumerTask?.cancel()
        streamConsumerTask = nil
        isSimulatorModeEnabled = false
        simulatedGear = nil
        obdConnectionState = .disconnected

        if let streamer = activeStreamer {
            activeStreamer = nil
            Task { await streamer.stopStreaming() }
        }
        Task { await simulator.stop() }
    }

    /// Stationary-only Mode 03 DTC diagnostic scan (<= 0.5 km/h).
    public func scanStoredDTCs() async {
        guard effectiveSpeedKmh <= 0.5 else {
            lastHardwareNotice = "DTC scan blocked while motorcycle is moving."
            SanitizedHardwareLogger.warning("Blocked stationary DTC scan request while speed > 0.5 km/h.")
            return
        }

        if isSimulatorModeEnabled {
            storedDTCs = []
            lastHardwareNotice = "Simulator ECU scan complete: 0 stored fault codes."
            return
        }

        guard let streamer = activeStreamer else {
            lastHardwareNotice = "Connect an OBD-II adapter before scanning fault codes."
            return
        }

        do {
            let codes = try await streamer.readStoredDTCs()
            storedDTCs = codes
            lastHardwareNotice = codes.isEmpty
                ? "ECU scan complete: 0 stored fault codes."
                : "ECU scan found \(codes.count) stored fault code(s)."
        } catch {
            lastHardwareNotice = error.localizedDescription
            SanitizedHardwareLogger.warning("DTC scan failed: \(error.localizedDescription)")
        }
    }

    public func setSimulatedRearPuncture(_ enabled: Bool) {
        isRearPunctureSimulated = enabled
        Task { await simulator.setSimulateRearPuncture(enabled) }
    }

    public func setSimulatorStationary(_ stationary: Bool) {
        Task { await simulator.setStationaryDemo(stationary) }
    }

    private func startSimulatorStream() {
        obdConnectionState = .streaming
        let currentThermal = thermalMonitor.thermalState
        let sim = simulator

        streamConsumerTask = Task { [weak self] in
            await sim.updateThermalState(currentThermal)
            let stream = await sim.start()
            for await frame in stream {
                guard !Task.isCancelled, let self else { break }
                self.obdSnapshot = frame.obd
                self.simulatedGear = frame.simulatedGear
                self.tpmsManager.ingestReading(frame.frontTPMS)
                self.tpmsManager.ingestReading(frame.rearTPMS)
            }
        }
    }

    private func bindTPMSOutputs() {
        tpmsManager.$frontReading
            .receive(on: RunLoop.main)
            .assign(to: &$frontTPMS)

        tpmsManager.$rearReading
            .receive(on: RunLoop.main)
            .assign(to: &$rearTPMS)
    }

    private func bindThermalGovernor() {
        thermalMonitor.$thermalState
            .receive(on: RunLoop.main)
            .sink { [weak self] newState in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let streamer = self.activeStreamer
                    let sim = self.simulator
                    await streamer?.updateThermalState(newState)
                    await sim.updateThermalState(newState)
                }
            }
            .store(in: &cancellables)
    }
}
