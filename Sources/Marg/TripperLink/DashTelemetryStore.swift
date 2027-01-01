//
//  DashTelemetryStore.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 3: Two-Way Inbound Telemetry & 5-Way Joystick Packet Parser
//  - Parses incoming K1G segments from the Tripper Dash unit on UDP :2002:
//    speed, RPM, gear position, fuel level, battery voltage, trip/odometer,
//    warning indicators, and 09 00 5-way handlebar joystick codes.
//  - Publishes values into an observable store feeding the headless TFT UI & DiagnosticsView.
//

import Combine
import Foundation

public struct JoystickRawButtonEvent: Equatable, Sendable {
    public let seq: UInt64
    public let rxDate: Date
    public let dtPrevMs: Int
    public let tlvHex: String
    public let payloadHex: String
    public let fullPktHex: String
    public let rawCode: UInt8
    public let mappedKey: FiveWayJoystickKey?
    public let isDebouncedDuplicate: Bool

    public init(
        seq: UInt64,
        rxDate: Date,
        dtPrevMs: Int,
        tlvHex: String,
        payloadHex: String,
        fullPktHex: String,
        rawCode: UInt8,
        mappedKey: FiveWayJoystickKey?,
        isDebouncedDuplicate: Bool
    ) {
        self.seq = seq
        self.rxDate = rxDate
        self.dtPrevMs = dtPrevMs
        self.tlvHex = tlvHex
        self.payloadHex = payloadHex
        self.fullPktHex = fullPktHex
        self.rawCode = rawCode
        self.mappedKey = mappedKey
        self.isDebouncedDuplicate = isDebouncedDuplicate
    }
}

public struct BikeInboundTelemetry: Equatable, Sendable {
    public var speedKmh: Double = 0.0
    public var rpm: Int = 0
    public var gear: Int = 0
    public var fuelPercent: Int = 0
    public var batteryVolts: Double = 0.0
    public var tripKm: Double = 0.0
    public var odometerKm: Double = 0.0
    public var lowFuelWarning: Bool = false
    public var highTempWarning: Bool = false
    public var absWarning: Bool = false
    public var use12HourClock: Bool = true
    public var useMetricUnits: Bool = true
    public var hasLiveTelemetry: Bool = false
    public var updatedAt: Date = .distantPast

    public init() {}
}

@MainActor
public final class DashTelemetryStore: ObservableObject {
    @Published public private(set) var telemetry = BikeInboundTelemetry()
    @Published public private(set) var rxPacketCount: Int = 0
    @Published public private(set) var lastRxTimestamp: Date = .distantPast
    @Published public private(set) var lastJoystickLabel: String = "Ready"

    /// Fired on every valid debounced 5-way joystick press (raw code + mapped key).
    public var onJoystickKey: ((FiveWayJoystickKey, UInt8) -> Void)?
    /// Fired unconditionally on EVERY `09 00` button TLV (including debounced/unmapped presses) for audit logging & routing.
    public var onRawButtonEvent: ((JoystickRawButtonEvent) -> Void)?
    /// Fired immediately on EVERY `09 00` byte so the socket echoes `06 80 <code>` ACK.
    public var onRequireButtonAck: ((UInt8) -> Void)?

    /// Per-same-key hardware bounce debounce (45 ms). Different keys pressed immediately after are never dropped.
    public static let sameKeyDebounceSec: TimeInterval = 0.045

    private var inputSeq: UInt64 = 0
    private var lastAnyButtonTime: Date = .distantPast
    private var lastButtonTimeByCode: [UInt8: Date] = [:]

    public init() {}

    public func resetSessionCounters() {
        rxPacketCount = 0
        lastRxTimestamp = .distantPast
        inputSeq = 0
        lastAnyButtonTime = .distantPast
        lastButtonTimeByCode.removeAll()
    }

    public func ingestSegments(_ segments: [K1GSegment], rawDatagram: Data = Data(), now: Date = Date()) {
        rxPacketCount += 1
        lastRxTimestamp = now

        var updated = telemetry
        var telemetryChanged = false

        for seg in segments {
            // 1. Handlebar 5-Way Joystick events (`09 00 0001 XX`) — handles coalesced multi-TLV packets cleanly
            if seg.type == K1GConstants.SegType.button.rawValue && seg.sub == 0x00,
               let code = seg.payload.last {
                onRequireButtonAck?(code)
                handleButtonSegment(seg, code: code, rawDatagram: rawDatagram, now: now)
                continue
            }

            // 2. Dash Cluster Preference frames (`03 03` Metric/Imperial, `03 08` 12h/24h Clock)
            // Verified on live Himalayan 450 DashAudit.log: 03 03 = 55 (Metric), 03 08 = AA (12h Clock).
            if seg.type == 0x03, let val = seg.payload.first {
                if seg.sub == 0x03 {
                    let metric = (val == 0x55)
                    if updated.useMetricUnits != metric {
                        updated.useMetricUnits = metric
                        telemetryChanged = true
                    }
                    DashAuditLogger.shared.log("PREF", "Cluster unit pref 03 03=\(String(format: "%02X", val)) -> metric=\(metric)")
                    continue
                }
                if seg.sub == 0x08 {
                    let is12h = (val == 0xAA)
                    if updated.use12HourClock != is12h {
                        updated.use12HourClock = is12h
                        telemetryChanged = true
                    }
                    DashAuditLogger.shared.log("PREF", "Cluster clock pref 03 08=\(String(format: "%02X", val)) -> 12h=\(is12h)")
                    continue
                }
            }

            // 3. Inbound Vehicle Telemetry frames (`0B <sub-tag>`) when emitted by dash firmware
            if seg.type == K1GConstants.SegType.telemetry.rawValue {
                switch seg.sub {
                case 0x01 where seg.payload.count >= 2: // Speed (0.1 km/h BE)
                    let raw = (UInt16(seg.payload[0]) << 8) | UInt16(seg.payload[1])
                    updated.speedKmh = Double(raw) / 10.0
                    telemetryChanged = true
                case 0x02 where seg.payload.count >= 2: // RPM (UInt16 BE, clamped to realistic 0...12000)
                    let raw = (UInt16(seg.payload[0]) << 8) | UInt16(seg.payload[1])
                    updated.rpm = min(12_000, Int(raw))
                    updated.hasLiveTelemetry = true
                    telemetryChanged = true
                case 0x03 where !seg.payload.isEmpty: // Gear (0=N, 1..6)
                    updated.gear = Int(seg.payload[0])
                    telemetryChanged = true
                case 0x04 where !seg.payload.isEmpty: // Fuel % (0..100)
                    updated.fuelPercent = min(100, Int(seg.payload[0]))
                    updated.lowFuelWarning = updated.fuelPercent <= 15
                    telemetryChanged = true
                case 0x05 where seg.payload.count >= 2: // Battery voltage (0.01 V BE)
                    let raw = (UInt16(seg.payload[0]) << 8) | UInt16(seg.payload[1])
                    updated.batteryVolts = Double(raw) / 100.0
                    telemetryChanged = true
                case 0x06 where seg.payload.count >= 4: // Odometer (0.1 km UInt32 BE)
                    let raw = (UInt32(seg.payload[0]) << 24)
                        | (UInt32(seg.payload[1]) << 16)
                        | (UInt32(seg.payload[2]) << 8)
                        | UInt32(seg.payload[3])
                    updated.odometerKm = Double(raw) / 10.0
                    telemetryChanged = true
                case 0x07 where !seg.payload.isEmpty: // Warning bitmask (bit0=fuel, bit1=temp, bit2=ABS)
                    let mask = seg.payload[0]
                    updated.lowFuelWarning = (mask & 0x01) != 0
                    updated.highTempWarning = (mask & 0x02) != 0
                    updated.absWarning = (mask & 0x04) != 0
                    telemetryChanged = true
                default:
                    break
                }
            }
        }

        if telemetryChanged {
            updated.updatedAt = Date()
            telemetry = updated
        }
    }

    private func handleButtonSegment(_ seg: K1GSegment, code: UInt8, rawDatagram: Data, now: Date) {
        inputSeq &+= 1
        let dtPrevMs = (lastAnyButtonTime == .distantPast)
            ? -1
            : max(0, Int((now.timeIntervalSince(lastAnyButtonTime) * 1000.0).rounded()))
        lastAnyButtonTime = now

        let isDup: Bool
        if let prev = lastButtonTimeByCode[code], now.timeIntervalSince(prev) < Self.sameKeyDebounceSec {
            isDup = true
        } else {
            isDup = false
            lastButtonTimeByCode[code] = now
        }

        let mapped: (FiveWayJoystickKey, String)?
        switch code {
        case 0x06, 0x16: mapped = (.up, "09 00 \(String(format: "%02X", code)) (UP)")
        case 0x07, 0x15: mapped = (.down, "09 00 \(String(format: "%02X", code)) (DOWN)")
        case 0x0A, 0x14: mapped = (.left, "09 00 \(String(format: "%02X", code)) (LEFT)")
        case 0x09, 0x13: mapped = (.right, "09 00 \(String(format: "%02X", code)) (RIGHT)")
        case 0x05, 0x18: mapped = (.centerTap, "09 00 \(String(format: "%02X", code)) (CENTER/BACK)")
        case 0x08, 0x12, 0x20: mapped = (.homeButton, "09 00 \(String(format: "%02X", code)) (LHS HOME)")
        default:
            mapped = nil
        }

        let tlvHex = String(format: "%02X%02X", seg.type, seg.sub)
        let payloadHex = DashAuditLogger.fullHex(seg.payload)
        let fullPktHex = rawDatagram.isEmpty ? payloadHex : DashAuditLogger.fullHex(rawDatagram)

        let event = JoystickRawButtonEvent(
            seq: inputSeq,
            rxDate: now,
            dtPrevMs: dtPrevMs,
            tlvHex: tlvHex,
            payloadHex: payloadHex,
            fullPktHex: fullPktHex,
            rawCode: code,
            mappedKey: mapped?.0,
            isDebouncedDuplicate: isDup
        )

        if let mapped {
            if !isDup {
                lastJoystickLabel = mapped.1
            }
        } else {
            let rawLabel = String(format: "09 00 %02X (UNMAPPED)", code)
            lastJoystickLabel = rawLabel
            MargSanitizedLogger.warning("[Joystick] \(rawLabel)")
        }

        if let onRawButtonEvent {
            onRawButtonEvent(event)
        } else if !isDup, let mapped {
            onJoystickKey?(mapped.0, code)
        }
    }
}
