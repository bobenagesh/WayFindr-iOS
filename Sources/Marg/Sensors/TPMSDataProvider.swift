//
//  TPMSDataProvider.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 4: Modular TPMSDataProvider Protocol & Passive BLE 0xFF Bosch TPMS Scanner
//  - Zero GATT connections, zero hardcoded sensor IDs (interactive Learn Mode)
//  - Evaluates symmetric under-pressure & over-pressure alerts around 32 PSI baseline:
//    * Normal (Green): 30.0...34.0 PSI
//    * Warning Flash (Orange): -2 to -4 PSI or +2 to +4 PSI
//    * Critical Flash (Red): <= -4 PSI or >= +4 PSI
//

import Combine
import CoreBluetooth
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

public struct RawBLEAdvertisementFrame: Identifiable, Equatable, Sendable {
    public let id: String
    public let localName: String
    public let rssi: Int
    public let manufacturerHex: String
    public let serviceDataHex: String
    public let updatedAt: Date

    public init(
        id: String,
        localName: String,
        rssi: Int,
        manufacturerHex: String,
        serviceDataHex: String,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.localName = localName
        self.rssi = rssi
        self.manufacturerHex = manufacturerHex
        self.serviceDataHex = serviceDataHex
        self.updatedAt = updatedAt
    }

    public func matchesTagID(_ rawTag: String?) -> Bool {
        guard let rawTag else { return false }
        let clean = rawTag.uppercased().filter { $0.isHexDigit || $0.isLetter || $0.isNumber }
        guard clean.count >= 4 else { return false }
        let hay = (manufacturerHex + serviceDataHex + localName.uppercased()).filter { $0.isHexDigit || $0.isLetter || $0.isNumber }
        return hay.contains(clean)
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
    @Published public var recommendedPSI: Double = 32.0

    public var onAlertChanged: ((TireWheel, TPMSReading, TPMSAlertLevel) -> Void)?

    private var centralManager: CBCentralManager?
    private let bleQueue = DispatchQueue(label: "com.marg.tpms.ble", qos: .utility)
    private var pairedHexByWheel: [TireWheel: String] = [:]
    nonisolated(unsafe) private var lastDispatchByID: [String: CFAbsoluteTime] = [:]
    nonisolated(unsafe) private var lastRawDispatchByID: [String: CFAbsoluteTime] = [:]
    private let maxDiscoveredCandidates: Int = 15
    private let maxRawFrames: Int = 12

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
        let cleaned = hexID
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
            .uppercased()
        guard !cleaned.isEmpty else { return }
        pairedHexByWheel[wheel] = cleaned
    }

    public func clearRawFrames() {
        rawFrames.removeAll()
    }

    fileprivate func ingestRawFrame(_ frame: RawBLEAdvertisementFrame) {
        if let idx = rawFrames.firstIndex(where: { $0.id == frame.id }) {
            rawFrames[idx] = frame
        } else {
            if rawFrames.count >= maxRawFrames {
                rawFrames.removeLast()
            }
            rawFrames.insert(frame, at: 0)
        }
        // Keep Tag-ID matches pinned at the top of the inspector list
        rawFrames.sort { a, b in
            let aMatch = a.matchesTagID(pairedFrontTagID) || a.matchesTagID(pairedRearTagID)
            let bMatch = b.matchesTagID(pairedFrontTagID) || b.matchesTagID(pairedRearTagID)
            if aMatch != bMatch { return aMatch }
            return a.rssi > b.rssi
        }
    }

    public func startPassiveScanning() {
        if centralManager == nil {
            centralManager = CBCentralManager(delegate: self, queue: bleQueue)
        } else if centralManager?.state == .poweredOn {
            centralManager?.scanForPeripherals(
                withServices: nil,
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
            )
        }
    }

    public func stopScanning() {
        centralManager?.stopScan()
    }

    public func ingestReading(_ reading: TPMSReading) {
        let assigned = reading.wheel ?? pairedHexByWheel.first(where: { $0.value == reading.sensorHexID })?.key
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

    /// Multi-format passive BLE 0xFF TPMS decoder supporting:
    /// 1. SensAiry Open Protocol (19-byte non-connectable BLE PTV broadcast)
    /// 2. Standard 16+ byte 32-bit kPa/1000 BLE valve sensors (Bosch SMP290 / generic moto TPMS)
    /// 3. Compact 9–15 byte 16-bit tenths-of-kPa BLE valve sensors
    private nonisolated static func decodeManufacturerData(_ data: Data, rssi: Int) -> TPMSReading? {
        guard data.count >= 9 else { return nil }
        let bytes = [UInt8](data)
        let companyID = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
        // Ignore common consumer non-TPMS BLE advertisers (Apple, Microsoft, Google, Samsung, Garmin, Bose, Sony)
        let ignored: Set<UInt16> = [0x004C, 0x0006, 0x00E0, 0x0075, 0x0087, 0x009E, 0x012D, 0x0059]
        guard !ignored.contains(companyID) else { return nil }

        // Format A: 16+ byte 32-bit little-endian kPa*1000 (standard BLE TPMS / Bosch SMP290 style)
        if bytes.count >= 16 {
            let idHex = bytes[2..<8].map { String(format: "%02X", $0) }.joined()
            guard idHex != "000000000000", idHex != "FFFFFFFFFFFF" else { return nil }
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
            if (5.0...90.0).contains(psi), (-20.0...110.0).contains(tempC) {
                let battLow = bytes.count >= 17 ? (bytes[16] < 20) : false
                return TPMSReading(sensorHexID: idHex, wheel: nil, pressurePSI: psi, temperatureC: tempC, batteryLow: battLow, rssi: rssi)
            }
        }

        // Format B: Compact 9–15 byte 16-bit tenths-of-kPa BLE TPMS
        let idHex = bytes[2..<6].map { String(format: "%02X", $0) }.joined()
        guard idHex != "00000000", idHex != "FFFFFFFF" else { return nil }
        let rawKPaTenths = (Int(bytes[6]) << 8) | Int(bytes[7])
        let psi = (Double(rawKPaTenths) / 10.0) / 6.89476
        let tempC = Double(bytes[8]) - 40.0
        guard (5.0...90.0).contains(psi), (-20.0...110.0).contains(tempC) else { return nil }
        let battLow = bytes.count >= 10 ? (bytes[9] & 0x02) != 0 : false
        return TPMSReading(sensorHexID: idHex, wheel: nil, pressurePSI: psi, temperatureC: tempC, batteryLow: battLow, rssi: rssi)
    }
}

extension BoschBLETPMSProvider: @preconcurrency CBCentralManagerDelegate {
    public nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            central.scanForPeripherals(
                withServices: nil,
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
            )
        }
    }

    public nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        let mfg = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        let svcDict = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data]
        let localName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""

        // 1. Capture raw 0xFF / 0x16 hex frames for the Settings Raw BLE Hex Inspector (throttled 2.0s/device)
        if mfg != nil || (svcDict?.isEmpty == false) {
            let ignoredCompany: Bool = {
                guard let mfg, mfg.count >= 2 else { return false }
                let bytes = [UInt8](mfg)
                let cid = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
                return [0x004C, 0x0006, 0x00E0, 0x0075].contains(cid)
            }()
            if !ignoredCompany {
                let periphKey = peripheral.identifier.uuidString
                if lastRawDispatchByID[periphKey].map({ now - $0 >= 2.0 }) ?? true {
                    if lastRawDispatchByID.count > 64 {
                        lastRawDispatchByID.removeAll(keepingCapacity: true)
                    }
                    lastRawDispatchByID[periphKey] = now
                    let mfgHex = mfg.map { $0.map { String(format: "%02X", $0) }.joined(separator: " ") } ?? ""
                    let svcHex: String = svcDict?.map { key, val in
                        "\(key.uuidString): " + val.map { String(format: "%02X", $0) }.joined(separator: " ")
                    }.joined(separator: " | ") ?? ""
                    let frame = RawBLEAdvertisementFrame(
                        id: periphKey,
                        localName: localName.isEmpty ? "BLE \(periphKey.prefix(8))" : localName,
                        rssi: RSSI.intValue,
                        manufacturerHex: mfgHex,
                        serviceDataHex: svcHex
                    )
                    Task { @MainActor [weak self] in
                        self?.ingestRawFrame(frame)
                    }
                }
            }
        }

        // 2. Decode standard passive BLE TPMS telemetry if frame matches known layouts
        guard let mfg,
              let decoded = Self.decodeManufacturerData(mfg, rssi: RSSI.intValue) else { return }

        // Rate-limit per sensor on bleQueue (max 1 UI dispatch every 2.0s) to prevent @MainActor flooding.
        if let last = lastDispatchByID[decoded.sensorHexID], now - last < 2.0 {
            return
        }
        if lastDispatchByID.count > 64 {
            lastDispatchByID.removeAll(keepingCapacity: true)
        }
        lastDispatchByID[decoded.sensorHexID] = now

        Task { @MainActor [weak self] in
            self?.ingestReading(decoded)
        }
    }
}
