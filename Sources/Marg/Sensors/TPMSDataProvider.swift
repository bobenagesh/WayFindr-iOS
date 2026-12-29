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
    @Published public var recommendedPSI: Double = 32.0

    public var onAlertChanged: ((TireWheel, TPMSReading, TPMSAlertLevel) -> Void)?

    private var centralManager: CBCentralManager?
    private let bleQueue = DispatchQueue(label: "com.marg.tpms.ble", qos: .utility)
    private var pairedHexByWheel: [TireWheel: String] = [:]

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
        pairedHexByWheel[wheel] = hexID.uppercased()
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
                discoveredCandidates.append(resolved)
            }
        }
    }

    private nonisolated static func decodeManufacturerData(_ data: Data, rssi: Int) -> TPMSReading? {
        guard data.count >= 9 else { return nil }
        let bytes = [UInt8](data)
        let companyID = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
        let ignored: Set<UInt16> = [0x004C, 0x0006, 0x00E0, 0x0075, 0x0087]
        guard !ignored.contains(companyID) else { return nil }

        let idHex = bytes[2..<6].map { String(format: "%02X", $0) }.joined()
        guard idHex != "00000000", idHex != "FFFFFFFF" else { return nil }
        let rawKPaTenths = (Int(bytes[6]) << 8) | Int(bytes[7])
        let psi = (Double(rawKPaTenths) / 10.0) / 6.89476
        let tempC = Double(bytes[8]) - 40.0
        guard (0.0...100.0).contains(psi), (-40.0...125.0).contains(tempC) else { return nil }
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
        guard let mfg = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
              let decoded = Self.decodeManufacturerData(mfg, rssi: RSSI.intValue) else { return }
        Task { @MainActor [weak self] in
            self?.ingestReading(decoded)
        }
    }
}
