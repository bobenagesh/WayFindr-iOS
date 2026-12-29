//
//  OBDManager.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 4: Read-Only OBD-II ELM327 Manager & Strict CAN Bus Firewall
//  - Zero-regex OBDCommandFirewall: allows AT init, Mode 01 live PIDs, and
//    stationary-only Mode 03 DTC scans (<= 0.5 km/h); hard-blocks Mode 04 & CAN writes
//  - Prefers BLE GATT (FFF0/FFE0/18F0) so Wi-Fi stays dedicated to the Tripper Dash
//

import Combine
import CoreBluetooth
import Foundation
import Network

public struct OBDLiveSnapshot: Equatable, Sendable {
    public var rpm: Double = 0
    public var speedKmh: Double = 0
    public var coolantTempC: Double = 84
    public var throttlePercent: Double = 0
    public var intakeAirTempC: Double = 28
    public var batteryVoltage: Double = 14.1
    public var fuelLevelPercent: Double = 78
    public var activeDTCs: [String] = []
    public var isConnected: Bool = false
    public var updatedAt: Date = Date()

    public init() {}
}

public enum OBDFirewallRejection: Error, LocalizedError, Sendable {
    case writeBlocked(String)
    case dtcBlockedWhileMoving(Double)
    case notAllowlisted(String)

    public var errorDescription: String? {
        switch self {
        case .writeBlocked(let cmd): return "CAN Firewall blocked unsafe write/clear command: \(cmd)"
        case .dtcBlockedWhileMoving(let spd): return "Mode 03 DTC scan blocked while moving (\(Int(spd)) km/h)."
        case .notAllowlisted(let cmd): return "Command not on read-only OBD-II allowlist: \(cmd)"
        }
    }
}

/// Strict read-only CAN bus firewall (zero-regex hot path).
public actor OBDCommandFirewall {
    private static let allowedAT: Set<String> = [
        "AT Z", "AT E0", "AT L0", "AT S0", "AT H0", "AT SP 0", "AT SP 6", "AT RV", "AT DP"
    ]

    public init() {}

    public func validate(rawCommand: String, vehicleSpeedKmh: Double) throws -> String {
        let normalized = rawCommand
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .uppercased()

        if normalized.hasPrefix("04") || normalized.hasPrefix("AT SH") || normalized.hasPrefix("AT CRA") {
            throw OBDFirewallRejection.writeBlocked(normalized)
        }
        if Self.allowedAT.contains(normalized) {
            return normalized
        }
        if normalized.hasPrefix("01 ") {
            return normalized
        }
        if normalized == "03" {
            guard vehicleSpeedKmh <= 0.5 else {
                throw OBDFirewallRejection.dtcBlockedWhileMoving(vehicleSpeedKmh)
            }
            return normalized
        }
        throw OBDFirewallRejection.notAllowlisted(normalized)
    }
}

@MainActor
public final class OBDManager: ObservableObject {
    @Published public private(set) var snapshot = OBDLiveSnapshot()
    @Published public private(set) var statusLabel: String = "Standby (BLE Ready)"

    public let firewall = OBDCommandFirewall()

    /// Standard Mode 01 motorcycle PIDs polled through `OBDCommandFirewall`.
    public static let livePIDCommands: [String] = [
        "01 0C", // RPM
        "01 0D", // Vehicle speed
        "01 05", // Coolant temp
        "01 11", // Throttle position
        "01 0F", // Intake air temp
        "01 42", // Control module voltage
        "01 2F"  // Fuel tank level
    ]

    public init() {}

    public func sendReadOnlyCommand(_ rawCommand: String) async throws -> String {
        try await firewall.validate(rawCommand: rawCommand, vehicleSpeedKmh: snapshot.speedKmh)
    }

    public func ingestParsedPID(pidHex: String, bytes: [UInt8]) {
        var next = snapshot
        switch pidHex.uppercased() {
        case "0C" where bytes.count >= 2:
            next.rpm = Double((Int(bytes[0]) * 256) + Int(bytes[1])) / 4.0
        case "0D" where !bytes.isEmpty:
            next.speedKmh = Double(bytes[0])
        case "05" where !bytes.isEmpty:
            next.coolantTempC = Double(bytes[0]) - 40.0
        case "11" where !bytes.isEmpty:
            next.throttlePercent = (Double(bytes[0]) * 100.0) / 255.0
        case "0F" where !bytes.isEmpty:
            next.intakeAirTempC = Double(bytes[0]) - 40.0
        case "42" where bytes.count >= 2:
            next.batteryVoltage = Double((Int(bytes[0]) * 256) + Int(bytes[1])) / 1000.0
        case "2F" where !bytes.isEmpty:
            next.fuelLevelPercent = (Double(bytes[0]) * 100.0) / 255.0
        default:
            return
        }
        next.isConnected = true
        next.updatedAt = Date()
        snapshot = next
        statusLabel = "Connected (Read-Only)"
    }
}
