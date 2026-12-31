//
//  TPMSDataProvider.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 4: Modular TPMSDataProvider Protocol & Native nRF-Style BLE TPMS Scanner
//  - Zero external SPM dependencies, zero background-queue Swift 6 @MainActor traps (queue: .main)
//  - Embedded Bluetooth SIG Company & Service Registry (derived from nordicsemi/bluetooth-numbers-database:
//    0x02A6 Robert Bosch GmbH, 0xFDE9 Bosch Sensortec, 0x0059 Nordic / SensAiry Open TPMS, TI, Dialog, Silabs)
//  - Smart 2.4 GHz Wi-Fi Coexistence Duty-Cycle:
//    * High-rate interactive scan runs ONLY while Settings -> BLE TPMS Scanner is open.
//    * When closed: OFF if no sensors paired (0% interference with Tripper Dash Wi-Fi);
//      4s scan / 22s rest duty-cycle when Front or Rear TPMS sensors are paired.
//

import Combine
@preconcurrency import CoreBluetooth
import Foundation

public enum TireWheel: String, CaseIterable, Codable, Sendable, Identifiable {
    case front = "Front"
    case rear = "Rear"
    public var id: String { rawValue }
}

public struct TPMSReading: Equatable, Sendable {
    public let sensorHexID: String
    public let wheel: TireWheel?
    public let pressurePSI: Double
    public let temperatureC: Double
    public let batteryLow: Bool
    public let rssi: Int
    public let timestamp: Date

    public var pressureBar: Double { pressurePSI * 0.0689476 }

    public init(
        sensorHexID: String,
        wheel: TireWheel?,
        pressurePSI: Double,
        temperatureC: Double,
        batteryLow: Bool = false,
        rssi: Int = -65,
        timestamp: Date = Date()
    ) {
        self.sensorHexID = sensorHexID.uppercased()
        self.wheel = wheel
        self.pressurePSI = pressurePSI
        self.temperatureC = temperatureC
        self.batteryLow = batteryLow
        self.rssi = rssi
        self.timestamp = timestamp
    }
}

// MARK: - Bluetooth SIG Vendor & TPMS Classification Registry (nordicsemi/bluetooth-numbers-database)

public enum BLESIGVendorRegistry {
    public struct VendorInfo: Sendable {
        public let label: String
        public let isConsumerNonTPMS: Bool
        public let isKnownTPMSVendor: Bool
    }

    private static let companyNames: [UInt16: (name: String, consumerNoise: Bool, tpmsVendor: Bool)] = [
        0x02A6: ("Robert Bosch GmbH", false, true),
        0x0059: ("Nordic Semi / SensAiry", false, true),
        0x000D: ("Texas Instruments", false, true),
        0x00D2: ("Dialog Semi / Renesas", false, true),
        0x02FF: ("Silicon Labs", false, true),
        0x0100: ("TomTom / Moto Telemetry", false, true),
        0x004C: ("Apple Inc.", true, false),
        0x0006: ("Microsoft", true, false),
        0x00E0: ("Google", true, false),
        0x0075: ("Samsung Electronics", true, false),
        0x0087: ("Garmin International", true, false),
        0x009E: ("Bose Corporation", true, false),
        0x012D: ("Sony Corporation", true, false),
        0x000A: ("Qualcomm / Audio", true, false)
    ]

    public static func resolve(companyID: UInt16?, serviceUUIDs: [String], localName: String) -> VendorInfo {
        let upperName = localName.uppercased()
        let hasBoschService = serviceUUIDs.contains { $0.uppercased().contains("FDE9") }
        let nameLooksLikeTPMS = upperName.contains("TPMS")
            || upperName.contains("BOSCH")
            || upperName.contains("SENSAIRY")
            || upperName.contains("TIRE")
            || upperName.contains("TYRE")
            || upperName.contains("BLE_TPMS")

        if hasBoschService {
            return VendorInfo(label: "Robert Bosch GmbH (0xFDE9)", isConsumerNonTPMS: false, isKnownTPMSVendor: true)
        }
        if let cid = companyID {
            let hex = String(format: "0x%04X", cid)
            if let entry = companyNames[cid] {
                return VendorInfo(
                    label: "\(entry.name) (\(hex))",
                    isConsumerNonTPMS: entry.consumerNoise && !nameLooksLikeTPMS,
                    isKnownTPMSVendor: entry.tpmsVendor || nameLooksLikeTPMS
                )
            }
            return VendorInfo(
                label: "BLE Mfg (\(hex))",
                isConsumerNonTPMS: false,
                isKnownTPMSVendor: nameLooksLikeTPMS
            )
        }
        return VendorInfo(
            label: nameLooksLikeTPMS ? "BLE TPMS Sensor" : "Generic BLE Peripheral",
            isConsumerNonTPMS: false,
            isKnownTPMSVendor: nameLooksLikeTPMS
        )
    }
}

public struct RawBLEAdvertisementFrame: Identifiable, Equatable, Sendable {
    public let id: String
    public let suggestedTagID: String
    public let localName: String
    public let vendorLabel: String
    public let isLikelyTPMS: Bool
    public let isConsumerNoise: Bool
    public let isConnectable: Bool
    public let rssi: Int
    public let manufacturerHex: String
    public let serviceDataHex: String
    public let decodedPSI: Double?
    public let decodedTempC: Double?
    public let updatedAt: Date

    public init(
        id: String,
        suggestedTagID: String,
        localName: String,
        vendorLabel: String,
        isLikelyTPMS: Bool,
        isConsumerNoise: Bool,
        isConnectable: Bool,
        rssi: Int,
        manufacturerHex: String,
        serviceDataHex: String,
        decodedPSI: Double? = nil,
        decodedTempC: Double? = nil,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.suggestedTagID = suggestedTagID.uppercased()
        self.localName = localName
        self.vendorLabel = vendorLabel
        self.isLikelyTPMS = isLikelyTPMS
        self.isConsumerNoise = isConsumerNoise
        self.isConnectable = isConnectable
        self.rssi = rssi
        self.manufacturerHex = manufacturerHex
        self.serviceDataHex = serviceDataHex
        self.decodedPSI = decodedPSI
        self.decodedTempC = decodedTempC
        self.updatedAt = updatedAt
    }

    public func matchesTagID(_ rawTag: String?) -> Bool {
        guard let rawTag else { return false }
        let clean = Self.normalizeTag(rawTag)
        guard clean.count >= 4 else { return false }
        if Self.normalizeTag(suggestedTagID) == clean { return true }
        let hay = Self.normalizeTag(manufacturerHex + serviceDataHex + localName + id)
        return hay.contains(clean)
    }

    public func matchesSearchQuery(_ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !q.isEmpty else { return true }
        let hay = "\(localName) \(vendorLabel) \(suggestedTagID) \(manufacturerHex) \(serviceDataHex)".uppercased()
        return hay.contains(q)
    }

    public static func normalizeTag(_ raw: String) -> String {
        raw.uppercased().filter { $0.isHexDigit || $0.isLetter || $0.isNumber }
    }
}

@MainActor
public protocol TPMSDataProvider: AnyObject {
    var frontReading: TPMSReading? { get }
    var rearReading: TPMSReading? { get }
    var frontAlert: TPMSAlertLevel { get }
    var rearAlert: TPMSAlertLevel { get }
    var recommendedPSI: Double { get set }

    func startPassiveScanning()
    func stopScanning()
}

@MainActor
public final class BoschBLETPMSProvider: NSObject, ObservableObject, TPMSDataProvider {
    @Published public private(set) var frontReading: TPMSReading?
    @Published public private(set) var rearReading: TPMSReading?
    @Published public private(set) var discoveredCandidates: [TPMSReading] = []
    @Published public private(set) var rawFrames: [RawBLEAdvertisementFrame] = []
    @Published public private(set) var isActivelyScanning: Bool = false
    @Published public var recommendedPSI: Double = 32.0

    public var onAlertChanged: ((TireWheel, TPMSReading, TPMSAlertLevel) -> Void)?

    private var centralManager: CBCentralManager?
    private var pairedHexByWheel: [TireWheel: String] = [:]
    private var lastDispatchByID: [String: CFAbsoluteTime] = [:]
    private var lastRawDispatchByID: [String: CFAbsoluteTime] = [:]
    private var isInteractiveScannerOpen: Bool = false
    private var dutyCycleTask: Task<Void, Never>?

    private let maxDiscoveredCandidates: Int = 18
    private let maxRawFrames: Int = 24

    public var pairedFrontTagID: String? { pairedHexByWheel[.front] }
    public var pairedRearTagID: String? { pairedHexByWheel[.rear] }

    public var frontAlert: TPMSAlertLevel {
        guard let f = frontReading else { return .normalGreen }
        return TPMSAlertLevel.evaluate(pressurePSI: f.pressurePSI, recommendedPSI: recommendedPSI)
    }

    public var rearAlert: TPMSAlertLevel {
        guard let r = rearReading else { return .normalGreen }
        return TPMSAlertLevel.evaluate(pressurePSI: r.pressurePSI, recommendedPSI: recommendedPSI)
    }

    public var activeCriticalOrWarningAlert: (wheel: TireWheel, reading: TPMSReading, level: TPMSAlertLevel)? {
        if let f = frontReading, frontAlert.isCriticalRed { return (.front, f, frontAlert) }
        if let r = rearReading, rearAlert.isCriticalRed { return (.rear, r, rearAlert) }
        if let f = frontReading, frontAlert.isFlashingAlert { return (.front, f, frontAlert) }
        if let r = rearReading, rearAlert.isFlashingAlert { return (.rear, r, rearAlert) }
        return nil
    }

    public override init() {
        super.init()
    }

    public func pairSensor(hexID: String, to wheel: TireWheel) {
        let cleaned = RawBLEAdvertisementFrame.normalizeTag(hexID)
        guard !cleaned.isEmpty else { return }
        // Ensure the same sensor isn't bound to both wheels simultaneously
        for (otherWheel, existing) in pairedHexByWheel where otherWheel != wheel && existing == cleaned {
            pairedHexByWheel.removeValue(forKey: otherWheel)
            if otherWheel == .front { frontReading = nil } else { rearReading = nil }
        }
        pairedHexByWheel[wheel] = cleaned

        // Immediately hydrate live reading if that sensor was already seen in rawFrames / discoveredCandidates
        if let match = discoveredCandidates.first(where: { RawBLEAdvertisementFrame.normalizeTag($0.sensorHexID) == cleaned }) {
            ingestReading(match)
        } else if let rawMatch = rawFrames.first(where: { $0.matchesTagID(cleaned) }),
                  let psi = rawMatch.decodedPSI {
            let hydrated = TPMSReading(
                sensorHexID: cleaned,
                wheel: wheel,
                pressurePSI: psi,
                temperatureC: rawMatch.decodedTempC ?? 30.0,
                rssi: rawMatch.rssi
            )
            ingestReading(hydrated)
        }

        if !isInteractiveScannerOpen {
            startDutyCycledMonitoringIfPaired()
        }
    }

    public func unpairSensor(wheel: TireWheel) {
        pairedHexByWheel.removeValue(forKey: wheel)
        switch wheel {
        case .front: frontReading = nil
        case .rear: rearReading = nil
        }
        if pairedHexByWheel.isEmpty && !isInteractiveScannerOpen {
            stopScanning()
        }
    }

    public func clearRawFrames() {
        rawFrames.removeAll()
        lastRawDispatchByID.removeAll()
    }

    /// Toggles full nRF interactive discovery mode (used ONLY while Settings -> BLE TPMS Scanner is visible).
    public func setInteractiveScannerOpen(_ open: Bool) {
        isInteractiveScannerOpen = open
        dutyCycleTask?.cancel()
        dutyCycleTask = nil

        if open {
            startPassiveScanning()
        } else {
            startDutyCycledMonitoringIfPaired()
        }
    }

    /// Runs a gentle 4s-on / 22s-off passive scan ONLY when at least one TPMS sensor is paired,
    /// keeping the shared 2.4 GHz radio free for Tripper Dash H.264 Wi-Fi streaming and OBD-II BLE.
    public func startDutyCycledMonitoringIfPaired() {
        dutyCycleTask?.cancel()
        dutyCycleTask = nil

        guard !isInteractiveScannerOpen else {
            startPassiveScanning()
            return
        }

        guard !pairedHexByWheel.isEmpty else {
            stopScanning()
            return
        }

        ensureCentralInitialized()
        dutyCycleTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, !self.isInteractiveScannerOpen, !self.pairedHexByWheel.isEmpty else { break }
                if self.centralManager?.state == .poweredOn {
                    self.centralManager?.scanForPeripherals(
                        withServices: nil,
                        options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
                    )
                    self.isActivelyScanning = true
                }
                try? await Task.sleep(nanoseconds: 4_000_000_000) // 4s burst
                guard !Task.isCancelled, let self, !self.isInteractiveScannerOpen else { break }
                self.centralManager?.stopScan()
                self.isActivelyScanning = false
                try? await Task.sleep(nanoseconds: 22_000_000_000) // 22s 2.4 GHz Wi-Fi coexistence rest
            }
        }
    }

    public func startPassiveScanning() {
        ensureCentralInitialized()
        if centralManager?.state == .poweredOn {
            centralManager?.scanForPeripherals(
                withServices: nil,
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: isInteractiveScannerOpen]
            )
            isActivelyScanning = true
        }
    }

    public func stopScanning() {
        dutyCycleTask?.cancel()
        dutyCycleTask = nil
        centralManager?.stopScan()
        isActivelyScanning = false
    }

    private func ensureCentralInitialized() {
        if centralManager == nil {
            // Queue = `.main` guarantees zero background-queue @MainActor traps under Swift 6.
            centralManager = CBCentralManager(delegate: self, queue: .main)
        }
    }

    private func handleDiscoveredAdvertisement(
        periphID: String,
        localName: String,
        rssi: Int,
        isConnectable: Bool,
        mfg: Data?,
        svcPairs: [(uuid: String, data: Data)],
        advServiceUUIDs: [String]
    ) {
        guard rssi < 0, rssi >= -105 else { return }
        let now = CFAbsoluteTimeGetCurrent()

        let companyID: UInt16? = {
            guard let mfg, mfg.count >= 2 else { return nil }
            let b = [UInt8](mfg)
            return UInt16(b[0]) | (UInt16(b[1]) << 8)
        }()

        let allServiceUUIDs = advServiceUUIDs + svcPairs.map(\.uuid)
        let vendor = BLESIGVendorRegistry.resolve(companyID: companyID, serviceUUIDs: allServiceUUIDs, localName: localName)
        let decoded = mfg.flatMap { Self.decodeManufacturerData($0, rssi: rssi) }
            ?? Self.decodeServiceData(svcPairs, rssi: rssi)

        // 1. Update nRF Inspector list (throttled 1.5s per peripheral on @MainActor)
        if mfg != nil || !svcPairs.isEmpty || !localName.isEmpty {
            if lastRawDispatchByID[periphID].map({ now - $0 >= 1.5 }) ?? true {
                if lastRawDispatchByID.count > 80 {
                    lastRawDispatchByID.removeAll(keepingCapacity: true)
                }
                lastRawDispatchByID[periphID] = now

                let mfgHex = mfg.map { $0.map { String(format: "%02X", $0) }.joined(separator: " ") } ?? ""
                let svcHex = svcPairs.map { pair in
                    "\(pair.uuid): " + pair.data.map { String(format: "%02X", $0) }.joined(separator: " ")
                }.joined(separator: " | ")

                let suggestedTag = decoded?.sensorHexID
                    ?? Self.extractCandidateTagID(mfg: mfg, svcPairs: svcPairs, fallbackUUID: periphID)

                let frame = RawBLEAdvertisementFrame(
                    id: periphID,
                    suggestedTagID: suggestedTag,
                    localName: localName.isEmpty ? (vendor.isKnownTPMSVendor ? "BLE Valve Sensor" : "BLE \(suggestedTag)") : localName,
                    vendorLabel: vendor.label,
                    isLikelyTPMS: vendor.isKnownTPMSVendor || decoded != nil,
                    isConsumerNoise: vendor.isConsumerNonTPMS && decoded == nil,
                    isConnectable: isConnectable,
                    rssi: rssi,
                    manufacturerHex: mfgHex,
                    serviceDataHex: svcHex,
                    decodedPSI: decoded?.pressurePSI,
                    decodedTempC: decoded?.temperatureC
                )
                ingestRawFrame(frame)
            }
        }

        // 2. Ingest decoded TPMS telemetry reading (throttled 2.0s per sensor)
        if let decoded {
            if let last = lastDispatchByID[decoded.sensorHexID], now - last < 2.0 {
                return
            }
            if lastDispatchByID.count > 64 {
                lastDispatchByID.removeAll(keepingCapacity: true)
            }
            lastDispatchByID[decoded.sensorHexID] = now
            ingestReading(decoded)
        }
    }

    private func ingestRawFrame(_ frame: RawBLEAdvertisementFrame) {
        if let idx = rawFrames.firstIndex(where: { $0.id == frame.id }) {
            rawFrames[idx] = frame
        } else {
            if rawFrames.count >= maxRawFrames {
                rawFrames.removeLast()
            }
            rawFrames.insert(frame, at: 0)
        }
        rawFrames.sort { a, b in
            let aPaired = a.matchesTagID(pairedFrontTagID) || a.matchesTagID(pairedRearTagID)
            let bPaired = b.matchesTagID(pairedFrontTagID) || b.matchesTagID(pairedRearTagID)
            if aPaired != bPaired { return aPaired }
            if a.isLikelyTPMS != b.isLikelyTPMS { return a.isLikelyTPMS }
            return a.rssi > b.rssi
        }
    }

    public func ingestReading(_ reading: TPMSReading) {
        let normID = RawBLEAdvertisementFrame.normalizeTag(reading.sensorHexID)
        let assigned = reading.wheel ?? pairedHexByWheel.first(where: {
            normID.contains($0.value) || $0.value.contains(normID)
        })?.key

        let resolved = TPMSReading(
            sensorHexID: reading.sensorHexID,
            wheel: assigned,
            pressurePSI: reading.pressurePSI,
            temperatureC: reading.temperatureC,
            batteryLow: reading.batteryLow,
            rssi: reading.rssi,
            timestamp: reading.timestamp
        )

        if let wheel = assigned {
            switch wheel {
            case .front: frontReading = resolved
            case .rear: rearReading = resolved
            }
            let level = TPMSAlertLevel.evaluate(pressurePSI: resolved.pressurePSI, recommendedPSI: recommendedPSI)
            if level.isFlashingAlert {
                onAlertChanged?(wheel, resolved, level)
            }
        } else {
            if let idx = discoveredCandidates.firstIndex(where: { $0.sensorHexID == resolved.sensorHexID }) {
                discoveredCandidates[idx] = resolved
            } else {
                if discoveredCandidates.count >= maxDiscoveredCandidates {
                    discoveredCandidates.removeLast()
                }
                discoveredCandidates.insert(resolved, at: 0)
            }
        }
    }

    private nonisolated static func extractCandidateTagID(mfg: Data?, svcPairs: [(uuid: String, data: Data)], fallbackUUID: String) -> String {
        if let mfg, mfg.count >= 6 {
            let b = [UInt8](mfg)
            let slice = b[2..<min(8, b.count)]
            let hex = slice.map { String(format: "%02X", $0) }.joined()
            if !hex.allSatisfy({ $0 == "0" || $0 == "F" }) {
                return hex
            }
        }
        if let firstSvc = svcPairs.first, firstSvc.data.count >= 4 {
            let b = [UInt8](firstSvc.data)
            return b.prefix(6).map { String(format: "%02X", $0) }.joined()
        }
        return String(fallbackUUID.replacingOccurrences(of: "-", with: "").prefix(8)).uppercased()
    }

    /// Multi-format passive BLE 0xFF TPMS decoder supporting:
    /// 1. SensAiry Open Protocol (19-byte non-connectable BLE PTV broadcast, Company 0x0059 / Tymtix)
    /// 2. Bosch SMP290 / Standard 16+ byte 32-bit kPa*1000 BLE valve sensors (Company 0x02A6 / generic)
    /// 3. Compact 9–15 byte 16-bit tenths-of-kPa BLE valve sensors
    private nonisolated static func decodeManufacturerData(_ data: Data, rssi: Int) -> TPMSReading? {
        guard data.count >= 9 else { return nil }
        let bytes = [UInt8](data)
        let companyID = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
        let consumerNoise: Set<UInt16> = [0x004C, 0x0006, 0x00E0, 0x0075, 0x0087, 0x009E, 0x012D, 0x000A]
        guard !consumerNoise.contains(companyID) else { return nil }

        // Format 1: SensAiry Open Protocol (17–19 byte Manufacturer Data where trailing bytes carry kPa & temp)
        if bytes.count >= 17 && (companyID == 0x0059 || bytes.count == 19) {
            let idHex = bytes[2..<8].map { String(format: "%02X", $0) }.joined()
            let pIdx = bytes.count - 2
            let rawKPa = (Int(bytes[pIdx - 1]) << 8) | Int(bytes[pIdx])
            let psi = Double(rawKPa) / 6.89476
            let tempC = Double(Int8(bitPattern: bytes[bytes.count - 1]))
            if (6.0...85.0).contains(psi), (-20.0...105.0).contains(tempC),
               idHex != "000000000000", idHex != "FFFFFFFFFFFF" {
                return TPMSReading(sensorHexID: idHex, wheel: nil, pressurePSI: psi, temperatureC: tempC, batteryLow: false, rssi: rssi)
            }
        }

        // Format 2: 16+ byte 32-bit little-endian kPa*1000 (Bosch SMP290 / generic BLE TPMS)
        if bytes.count >= 16 {
            let idHex = bytes[2..<8].map { String(format: "%02X", $0) }.joined()
            if idHex != "000000000000", idHex != "FFFFFFFFFFFF" {
                let rawKPaMilli = UInt32(bytes[8])
                    | (UInt32(bytes[9]) << 8)
                    | (UInt32(bytes[10]) << 16)
                    | (UInt32(bytes[11]) << 24)
                let psi = (Double(rawKPaMilli) / 1000.0) / 6.89476
                let rawTempCenti = Int32(bitPattern:
                    UInt32(bytes[12])
                    | (UInt32(bytes[13]) << 8)
                    | (UInt32(bytes[14]) << 16)
                    | (UInt32(bytes[15]) << 24)
                )
                let tempC = Double(rawTempCenti) / 100.0
                if (6.0...85.0).contains(psi), (-20.0...110.0).contains(tempC) {
                    let battLow = bytes.count >= 17 ? (bytes[16] < 20) : false
                    return TPMSReading(sensorHexID: idHex, wheel: nil, pressurePSI: psi, temperatureC: tempC, batteryLow: battLow, rssi: rssi)
                }
            }
        }

        // Format 3: Compact 9–15 byte 16-bit tenths-of-kPa BLE TPMS
        let idHex = bytes[2..<6].map { String(format: "%02X", $0) }.joined()
        guard idHex != "00000000", idHex != "FFFFFFFF" else { return nil }
        let rawKPaTenths = (Int(bytes[6]) << 8) | Int(bytes[7])
        let psi = (Double(rawKPaTenths) / 10.0) / 6.89476
        let tempC = Double(bytes[8]) - 40.0
        guard (6.0...85.0).contains(psi), (-20.0...110.0).contains(tempC) else { return nil }
        let battLow = bytes.count >= 10 ? (bytes[9] & 0x02) != 0 : false
        return TPMSReading(sensorHexID: idHex, wheel: nil, pressurePSI: psi, temperatureC: tempC, batteryLow: battLow, rssi: rssi)
    }

    private nonisolated static func decodeServiceData(_ svcPairs: [(uuid: String, data: Data)], rssi: Int) -> TPMSReading? {
        for pair in svcPairs where pair.data.count >= 7 {
            let b = [UInt8](pair.data)
            let idHex = b[0..<4].map { String(format: "%02X", $0) }.joined()
            let rawKPaTenths = (Int(b[4]) << 8) | Int(b[5])
            let psi = (Double(rawKPaTenths) / 10.0) / 6.89476
            let tempC = Double(b[6]) - 40.0
            if (6.0...85.0).contains(psi), (-20.0...110.0).contains(tempC),
               idHex != "00000000", idHex != "FFFFFFFF" {
                return TPMSReading(sensorHexID: idHex, wheel: nil, pressurePSI: psi, temperatureC: tempC, batteryLow: false, rssi: rssi)
            }
        }
        return nil
    }
}

extension BoschBLETPMSProvider: @preconcurrency CBCentralManagerDelegate {
    public nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let poweredOn = (central.state == .poweredOn)
        Task { @MainActor [weak self] in
            guard let self else { return }
            if poweredOn {
                if self.isInteractiveScannerOpen {
                    self.startPassiveScanning()
                } else if !self.pairedHexByWheel.isEmpty {
                    self.startDutyCycledMonitoringIfPaired()
                }
            } else {
                self.isActivelyScanning = false
            }
        }
    }

    public nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let periphID = peripheral.identifier.uuidString
        let localName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        let rssiVal = RSSI.intValue
        let isConnectable = ((advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue) ?? false
        let mfg = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        let svcDict = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data]
        let svcPairs: [(uuid: String, data: Data)] = svcDict?.map { ($0.key.uuidString, $0.value) } ?? []
        let advUUIDs: [String] = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?.map(\.uuidString) ?? []

        Task { @MainActor [weak self] in
            self?.handleDiscoveredAdvertisement(
                periphID: periphID,
                localName: localName,
                rssi: rssiVal,
                isConnectable: isConnectable,
                mfg: mfg,
                svcPairs: svcPairs,
                advServiceUUIDs: advUUIDs
            )
        }
    }
}
