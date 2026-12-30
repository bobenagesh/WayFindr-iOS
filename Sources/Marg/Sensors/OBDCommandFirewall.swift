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
    public var coolantTempC: Double = 0
    public var throttlePercent: Double = 0
    public var intakeAirTempC: Double = 0
    public var batteryVoltage: Double = 0
    public var fuelLevelPercent: Double = 0
    public var activeDTCs: [String] = []
    public var isConnected: Bool = false
    public var updatedAt: Date = .distantPast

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
/// Allows standard + compact AT init commands, Mode 01 live PIDs (including single-frame `010C1`),
/// and stationary-only Mode 03 DTC scans (<= 0.5 km/h); hard-blocks Mode 04 & CAN writes.
public actor OBDCommandFirewall {
    private static let allowedAT: Set<String> = [
        "AT Z", "AT E0", "AT L0", "AT S0", "AT H0", "AT SP 0", "AT SP 6", "AT RV", "AT DP",
        "ATZ", "ATE0", "ATL0", "ATS0", "ATH0", "ATSP0", "ATSP6", "ATRV", "ATDP"
    ]

    public init() {}

    public func validate(rawCommand: String, vehicleSpeedKmh: Double) throws -> String {
        let normalized = rawCommand
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .uppercased()
        let compact = normalized.replacingOccurrences(of: " ", with: "")

        if compact.hasPrefix("04") || compact.hasPrefix("ATSH") || compact.hasPrefix("ATCRA") {
            throw OBDFirewallRejection.writeBlocked(normalized)
        }
        if Self.allowedAT.contains(normalized) || Self.allowedAT.contains(compact) {
            return rawCommand.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        }
        if normalized.hasPrefix("01 ") || (compact.hasPrefix("01") && compact.count >= 4 && compact.count <= 6 && compact.allSatisfy(\.isHexDigit)) {
            return rawCommand.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        }
        if compact == "03" || compact == "07" {
            guard vehicleSpeedKmh <= 0.5 else {
                throw OBDFirewallRejection.dtcBlockedWhileMoving(vehicleSpeedKmh)
            }
            return compact
        }
        throw OBDFirewallRejection.notAllowlisted(normalized)
    }
}
