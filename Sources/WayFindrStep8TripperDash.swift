//
//  WayFindrStep8TripperDash.swift
//  WayFindr (Native iOS Replica)
//
//  Step 8: Royal Enfield K1G Tripper Dash Connection & 526x300 H.264 RTP Projection Engine
//  - POSIX BSD Unicast UDP Control Socket (0.0.0.0:2002 <-> 192.168.1.1:2000)
//    * Works on stock iOS & free iloader sideloads (zero multicast entitlement required)
//    * Unconditional fd close in DispatchSource cancel handler + strict 192.168.1.1 source-IP filter
//  - Exact 9-Packet K1G Greeting Burst (binary HH:MM:SS clock sync in p3, verbatim 10-TLV 0044 in p9)
//  - RSA-1024 PKCS#1 v1.5 + 32-byte AES-256 Handshake (07 00 / 07 03 -> 08 00 -> 07 01 == 01)
//    with automatic boot-race retry (~56s window)
//  - Pre-Stream Decoder Allocation (4x Route Card 0x007E -> START_NAV / NAV_CTX / EMPTY_LISTS -> 0.45s warmup)
//  - Pooled 526x300 BGRA CVPixelBuffer Offscreen Renderer (works in Pocket Lock)
//  - Hardware VideoToolbox H.264 Baseline Encoder (4 FPS / 2 FPS static, 1s IDR GOP, hard DataRateLimits,
//    automatic EncoderRecovery on kVTInvalidSessionErr)
//  - RFC 6184 H.264 RTP Packetizer (PT=96, 90 kHz, separate SPS/PPS single-NAL, FU-A <= 1200 B -> :5000)
//  - 1 Hz Heartbeat (0044 + 0030), Active Nav HUD TLVs, Now-Playing (05 17/19/0D), Call State (05 21/4D)
//  - Physical Motorcycle 09 00 Switchgear Decoder + 06 80 ACK + 300ms Debounce -> WayFindrJoystickController
//  - 7-Bit ICU Latin-ASCII Font Transliterator across all 10 WayFindr languages
//  - Built-in Indoor / Appetize.io H.264 RTP Loopback Demo Mode
//
//  Protocol & Research Attributions (Personal / Noncommercial Use):
//  - 1857rebels/WayFindr (MIT License)
//  - kolaCZek/better-dash (Apache License 2.0)
//  - Required Notice: Copyright 2026 Martin Kolaci (@kolaCZek), TripperDashPlusPlus
//    (PolyForm Noncommercial License 1.0.0 — https://polyformproject.org/licenses/noncommercial/1.0.0)
//
//  Swift 6 Strict Concurrency | iOS 18.0+ / iOS 26-27 Ready
//

import Combine
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import Network
import OSLog
import Security
import SwiftUI
import UIKit
import VideoToolbox

#if canImport(NetworkExtension)
import NetworkExtension
#endif

// MARK: - 1. Sanitized Tripper Logger

public enum SanitizedTripperLogger {
    private static let logger = Logger(subsystem: "com.wayfindr.tripper", category: "K1GDash")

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

// MARK: - 2. 7-Bit ASCII Dash Font Transliterator (10 Languages -> Tripper Font Safe)

public extension String {
    /// Converts arbitrary Unicode (Hindi Devanagari, Thai, Korean Hangul, accented Latin) into
    /// clean 7-bit printable ASCII (`0x20...0x7E`) so the Tripper Dash firmware font renders
    /// road names and track titles legibly without `?` boxes or dropped fields.
    var tripperDashASCII: String {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let transliterated = trimmed.applyingTransform(
            StringTransform(rawValue: "Any-Latin; [:Lm:] Remove; Latin-ASCII"),
            reverse: false
        ) ?? trimmed
        let folded = transliterated.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil)

        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(folded.unicodeScalars.count)
        for scalar in folded.unicodeScalars {
            if scalar.value >= 0x20 && scalar.value <= 0x7E {
                scalars.append(scalar)
            } else if scalar == "\t" || scalar == "\n" || scalar == "\r" {
                scalars.append(" ")
            }
        }
        return String(scalars)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}

// MARK: - 3. K1G Wire Constants & Types

public enum K1GConstants {
    /// Default IPv4 gateway address of the Royal Enfield Tripper Dash Wi-Fi AP (`RE_*`).
    public static let dashIPv4: String = "192.168.1.1"
    /// UDP destination port the Tripper Dash listens on for K1G control frames (phone -> dash).
    public static let txPort: UInt16 = 2000
    /// Local UDP port the phone binds to receive K1G auth, ACK, and 09 00 joystick frames (dash -> phone).
    public static let rxPort: UInt16 = 2002
    /// UDP destination port the Tripper Dash listens on for RFC 6184 H.264 RTP video frames.
    public static let rtpPort: UInt16 = 5000

    /// Exact 4-inch round TFT projection canvas dimensions.
    public static let frameWidth: Int = 526
    public static let frameHeight: Int = 300
    public static let activeFPS: Int = 4
    public static let staticFPS: Int = 2
    public static let defaultBitrateBps: Int = 384_000
    public static let thermalBitrateBps: Int = 250_000
    public static let rtpPayloadType: UInt8 = 96
    public static let rtpClockRateHz: UInt32 = 90_000
    public static let maxRTPPayloadBytes: Int = 1200

    /// Fixed 4-byte IC header marker and `"K1G "` magic.
    public static let icHeaderMarker: [UInt8] = [0x02, 0x01, 0x00, 0x05]
    public static let magic: [UInt8] = [0x4B, 0x31, 0x47, 0x20] // "K1G "

    /// Handshake crypto sizes.
    public static let aesKeyLength: Int = 32
    public static let rsaCiphertextLength: Int = 128

    /// Field-verified protocol timings.
    public static let burstInterPacketDelayNs: UInt64 = 20_000_000       // 20 ms
    public static let handshakeStepTimeoutSec: TimeInterval = 5.0
    public static let bootRaceMaxAttempts: Int = 8                       // ~56s boot-race window
    public static let bootRaceRetryDelaySec: TimeInterval = 2.0
    public static let routeCardBurstCount: Int = 4
    public static let routeCardBurstGapSec: TimeInterval = 0.35
    public static let postZ2WarmupSec: TimeInterval = 0.45
    public static let heartbeatIntervalSec: TimeInterval = 1.0
    public static let rxSilenceTimeoutSec: TimeInterval = 10.0
    public static let buttonDebounceSec: TimeInterval = 0.30

    public enum SegType: UInt8, Sendable {
        case navInfo = 0x05  // Phone -> Dash navigation, media, call-state, PROJ_FRAME
        case status  = 0x06  // Phone -> Dash status, clock, START_NAV, PROJ_ON/OFF, button ACKs
        case auth    = 0x07  // Dash -> Phone RSA modulus/exponent/auth-OK replies ONLY
        case session = 0x08  // Phone -> Dash REQUEST_PUBKEY (04) & SESSION_KEY (00)
        case button  = 0x09  // Dash -> Phone handlebar joystick events (00)
    }

    public enum AuthSub: UInt8, Sendable {
        case modulus  = 0x00
        case status   = 0x01
        case exponent = 0x03
    }

    public enum SessionSub: UInt8, Sendable {
        case sessionKey    = 0x00
        case requestPubkey = 0x04
    }

    /// Context-dependent left-switchgear button codes emitted by Tripper Dash in `09 00 0001 XX`.
    public enum DashButtonCode: UInt8, CaseIterable, Sendable, Identifiable {
        case playPause      = 0x05
        case volumeUp       = 0x06
        case volumeDown     = 0x07
        case nextTrack      = 0x09
        case prevTrack      = 0x0A
        case exitNav        = 0x12
        case right          = 0x13
        case left           = 0x14
        case down           = 0x15
        case click          = 0x18
        case removeWaypoint = 0x20

        public var id: UInt8 { rawValue }

        public var label: String {
            switch self {
            case .playPause: return "Play/Pause"
            case .volumeUp: return "Vol +"
            case .volumeDown: return "Vol -"
            case .nextTrack: return "Next Track"
            case .prevTrack: return "Prev Track"
            case .exitNav: return "Exit Nav"
            case .right: return "Right / Zoom +"
            case .left: return "Left / Zoom -"
            case .down: return "Down / Recenter"
            case .click: return "Center Click"
            case .removeWaypoint: return "Skip Waypoint"
            }
        }
    }

    public enum CallStateCode: UInt8, Sendable {
        case incoming = 0x0A
        case active   = 0x14
        case outgoing = 0x1E
        case none     = 0x32
    }
}

public struct K1GSegment: Equatable, Sendable {
    public let type: UInt8
    public let sub: UInt8
    public let payload: Data

    public init(type: UInt8, sub: UInt8, payload: Data) {
        self.type = type
        self.sub = sub
        self.payload = payload
    }

    public init(type: K1GConstants.SegType, sub: UInt8, payload: Data) {
        self.init(type: type.rawValue, sub: sub, payload: payload)
    }
}

/// Thread-safe monotonic 0...255 rolling sequence counter reset on each new connection episode.
public final class K1GRollingSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var current: UInt8

    public init(start: UInt8 = 0) {
        self.current = start
    }

    public func next() -> UInt8 {
        lock.lock()
        defer { lock.unlock() }
        let value = current
        current = current &+ 1
        return value
    }

    public func reset(to start: UInt8 = 0) {
        lock.lock()
        defer { lock.unlock() }
        current = start
    }
}

// MARK: - 4. K1G Wire Packet Codec

public enum K1GPacketCodec {

    /// Encodes one or more TLV segments into a standard outbound K1G frame.
    /// Per verified hardware behavior, `seg_count` is emitted as `segments.count + 1`.
    public static func encode(segments: [K1GSegment], seq: UInt8) -> Data {
        let estimatedSize = 17 + segments.reduce(0) { $0 + 4 + $1.payload.count }
        var body = Data(capacity: estimatedSize)

        body.append(contentsOf: [0x00, 0x00]) // outer_len placeholder
        body.append(contentsOf: u16BE(UInt16(segments.count + 1)))
        body.append(contentsOf: [0x00, 0x00, 0x00, 0x00]) // 4-byte pad
        body.append(contentsOf: K1GConstants.icHeaderMarker)
        body.append(contentsOf: K1GConstants.magic)
        body.append(seq)

        for seg in segments {
            body.append(seg.type)
            body.append(seg.sub)
            body.append(contentsOf: u16BE(UInt16(seg.payload.count)))
            body.append(seg.payload)
        }

        patchOuterLength(&body)
        return body
    }

    /// Decodes inbound K1G TLV segments from the bike (UDP `:2002`).
    /// Real Tripper Dash replies omit the `icHeaderMarker + "K1G " + seq` block and begin TLVs
    /// directly at byte offset `8`. If an envelope DOES carry the outbound marker + magic at
    /// `8..<16` (e.g. loopback tests), parsing starts cleanly at offset `17`.
    public static func decode(_ data: Data) -> [K1GSegment] {
        guard data.count >= 8 else { return [] }

        let outerLen = Int(readU16BE(data, at: 0))
        let segCount = Int(readU16BE(data, at: 2))
        let limit = (outerLen > 0 && outerLen <= data.count) ? outerLen : data.count

        var offset = 8
        if limit >= 17 {
            let markerStart = data.index(data.startIndex, offsetBy: 8)
            let magicEnd = data.index(data.startIndex, offsetBy: 16)
            let expectedHeader = Data(K1GConstants.icHeaderMarker + K1GConstants.magic)
            if data[markerStart..<magicEnd] == expectedHeader {
                offset = 17
            }
        }

        var segments: [K1GSegment] = []
        let maxSegments = max(segCount, 64)

        while offset + 4 <= limit && segments.count < maxSegments {
            let type = data[data.index(data.startIndex, offsetBy: offset)]
            let sub = data[data.index(data.startIndex, offsetBy: offset + 1)]
            let segLen = Int(readU16BE(data, at: offset + 2))
            offset += 4
            let end = min(offset + segLen, limit)
            let payloadStart = data.index(data.startIndex, offsetBy: offset)
            let payloadEnd = data.index(data.startIndex, offsetBy: end)
            segments.append(K1GSegment(type: type, sub: sub, payload: Data(data[payloadStart..<payloadEnd])))
            offset = end
        }
        return segments
    }

    // MARK: Auth & Greeting Burst

    public static func makeRequestPubkey(seq: UInt8) -> Data {
        encode(
            segments: [K1GSegment(type: .session, sub: K1GConstants.SessionSub.requestPubkey.rawValue, payload: Data([0x01]))],
            seq: seq
        )
    }

    public static func makeSessionKey(ciphertext: Data, seq: UInt8) -> Data {
        precondition(ciphertext.count == K1GConstants.rsaCiphertextLength, "RSA-1024 ciphertext must be 128 bytes")
        return encode(
            segments: [K1GSegment(type: .session, sub: K1GConstants.SessionSub.sessionKey.rawValue, payload: ciphertext)],
            seq: seq
        )
    }

    public static func makeHostnameAnnounce(hostname: String) -> Data {
        let safe = hostname.tripperDashASCII
        let raw = Array((safe.isEmpty ? "WayFindr-iPhone" : safe).utf8.prefix(120))
        var body = Data(capacity: 24 + raw.count)
        body.append(contentsOf: [0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00])
        body.append(contentsOf: K1GConstants.icHeaderMarker)
        body.append(contentsOf: K1GConstants.magic)
        body.append(contentsOf: [0x01, 0x06, 0x0B, 0x00, UInt8(raw.count + 1)])
        body.append(contentsOf: raw)
        body.append(0x00)
        patchOuterLength(&body)
        return body
    }

    /// Packet 3: Wall-clock RTC sync (`06 06 00 03 HH MM SS` — plain binary bytes, NOT ASCII).
    public static func makeSetClockPacket3(now: Date = Date(), calendar: Calendar = .current) -> Data {
        let h = UInt8(calendar.component(.hour, from: now) & 0xFF)
        let m = UInt8(calendar.component(.minute, from: now) & 0xFF)
        let s = UInt8(calendar.component(.second, from: now) & 0xFF)
        var body = Data(capacity: 24)
        body.append(contentsOf: [0x00, 0x18, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00])
        body.append(contentsOf: K1GConstants.icHeaderMarker)
        body.append(contentsOf: K1GConstants.magic)
        body.append(0x02) // fixed greeting slot 3 seq
        body.append(contentsOf: [0x06, 0x06, 0x00, 0x03, h, m, s])
        return body
    }

    /// Exact 9-packet initial greeting burst required to transition the Tripper Dash out of pairing
    /// idle and elicit its `07 00` / `07 03` RSA public key.
    public static func buildInitialGreetingBurst(hostname: String, seq: K1GRollingSequence) -> [Data] {
        let p1 = makeRequestPubkey(seq: seq.next())
        let p2 = makeHostnameAnnounce(hostname: hostname)
        let p3 = makeSetClockPacket3(now: Date())
        let p4 = hexToData("0016000200000000020100054b314720030557000155")
        let p5 = hexToData("0016000200000000020100054b3147200405560001aa")
        let p6 = hexToData("0016000200000000020100054b3147200506050001aa")
        let p7 = hexToData("0016000200000000020100054b3147200605170001aa")
        let p8 = hexToData("001d000200000000020100054b314720080a020008aa55000000000000")
        // Verbatim 10-TLV 0044 frame (without 06 10 temp TLV) so real dashes never drop REQUEST_PUBKEY.
        let p9 = hexToData(
            "0044000a00000000020100054b3147200906080001ff060300015506040001a2" +
            "060f0001aa0601000101054c000113052d00020000051b0001190521000132054d000132"
        )
        return [p1, p2, p3, p4, p5, p6, p7, p8, p9]
    }

    // MARK: Pre-Stream Activation & Projection Frame Latch

    public static func makeRouteCard(
        title: String,
        projectionOn: Bool,
        seq: UInt8,
        includeHudFields: Bool = true,
        includeManeuverPlaceholders: Bool = true
    ) -> Data {
        var body = Data()
        body.append(contentsOf: [0x00, 0x00, 0x00, 0x00]) // outer_len + seg_count patched below
        body.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
        body.append(contentsOf: K1GConstants.icHeaderMarker)
        body.append(contentsOf: K1GConstants.magic)
        body.append(seq)

        var segsCount = 0
        if includeHudFields {
            var titleBytes = Array(title.tripperDashASCII.utf8.prefix(60))
            titleBytes.append(0x00)
            body.append(contentsOf: [0x05, 0x01])
            body.append(contentsOf: u16BE(UInt16(titleBytes.count)))
            body.append(contentsOf: titleBytes)
            segsCount += 1

            if includeManeuverPlaceholders {
                body.append(contentsOf: [
                    0x05, 0x02, 0x00, 0x01, 0x3C,
                    0x05, 0x06, 0x00, 0x01, 0x30,
                    0x05, 0x09, 0x00, 0x02, 0x00, 0x4F,
                    0x05, 0x46, 0x00, 0x01, 0x10,
                    0x05, 0x0A, 0x00, 0x01, 0x55
                ])
                segsCount += 5
            }
        }

        body.append(contentsOf: [
            0x06, 0x05, 0x00, 0x01, projectionOn ? 0x55 : 0xAA,
            0x06, 0x0D, 0x00, 0x01, 0xAA
        ])
        segsCount += 2

        let wireSegCount = UInt16(segsCount + 1)
        body[2] = UInt8((wireSegCount >> 8) & 0xFF)
        body[3] = UInt8(wireSegCount & 0xFF)
        patchOuterLength(&body)
        return body
    }

    public static func makeStartNav(seq: UInt8) -> Data {
        encode(segments: [K1GSegment(type: .status, sub: 0x80, payload: Data([0x0B]))], seq: seq)
    }

    public static func makeNavContext(seq: UInt8) -> Data {
        encode(segments: [K1GSegment(type: .navInfo, sub: 0x2E, payload: Data([0x1E]))], seq: seq)
    }

    public static func makeEmptyLists(seq: UInt8) -> Data {
        let segs = (UInt8(0x2F)...UInt8(0x33)).map {
            K1GSegment(type: .navInfo, sub: $0, payload: Data([0x00]))
        }
        return encode(segments: segs, seq: seq)
    }

    public static func makeProjectionOn(seq: UInt8) -> Data {
        encode(segments: [K1GSegment(type: .status, sub: 0x05, payload: Data([0x55]))], seq: seq)
    }

    public static func makeProjectionFrame(seq: UInt8) -> Data {
        encode(segments: [K1GSegment(type: .navInfo, sub: 0x56, payload: Data([0x55]))], seq: seq)
    }

    public static func makeProjectionStop(seq: UInt8) -> Data {
        encode(segments: [K1GSegment(type: .navInfo, sub: 0x56, payload: Data([0xAA]))], seq: seq)
    }

    public static func makeProjectionOff(seq: UInt8) -> Data {
        encode(segments: [K1GSegment(type: .status, sub: 0x05, payload: Data([0xAA]))], seq: seq)
    }

    public static func makeButtonAck(code: UInt8, seq: UInt8) -> Data {
        encode(segments: [K1GSegment(type: .status, sub: 0x80, payload: Data([code]))], seq: seq)
    }

    // MARK: 1 Hz Heartbeat (0044 + 0030)

    public static func makeHeartbeat0044(
        seq: UInt8,
        ambientTempC: Int,
        cellSignal0to255: Int,
        batteryPercent: Int,
        gpsOn: Bool,
        isCharging: Bool,
        signalPresent: Bool,
        navDistanceMeters: Int
    ) -> Data {
        var body = Data(capacity: 64)
        body.append(contentsOf: [0x00, 0x00, 0x00, 0x0A, 0x00, 0x00, 0x00, 0x00])
        body.append(contentsOf: K1GConstants.icHeaderMarker)
        body.append(contentsOf: K1GConstants.magic)
        body.append(seq)

        let clampedBatt = max(0, min(100, batteryPercent))
        let clampedTemp = max(-40, min(215, ambientTempC))
        let clampedDist = max(0, min(65_535, navDistanceMeters))

        body.append(contentsOf: [0x06, 0x08, 0x00, 0x01, UInt8(max(0, min(255, cellSignal0to255)))])
        body.append(contentsOf: [0x06, 0x10, 0x00, 0x01, UInt8((clampedTemp + 40) & 0xFF)])
        body.append(contentsOf: [0x06, 0x03, 0x00, 0x01, gpsOn ? 0x55 : 0xAA])
        body.append(contentsOf: [0x06, 0x04, 0x00, 0x01, UInt8((clampedBatt + 100) & 0xFF)])
        body.append(contentsOf: [0x06, 0x0F, 0x00, 0x01, isCharging ? 0x55 : 0xAA])
        body.append(contentsOf: [0x06, 0x01, 0x00, 0x01, signalPresent ? 0x01 : 0x00])
        body.append(contentsOf: [0x05, 0x4C, 0x00, 0x01, 0x14]) // nominal music volume bucket
        body.append(contentsOf: [0x05, 0x2D, 0x00, 0x02, UInt8((clampedDist >> 8) & 0xFF), UInt8(clampedDist & 0xFF)])
        body.append(contentsOf: [0x05, 0x1B, 0x00, 0x01, 0x14]) // nominal alarm volume bucket

        patchOuterLength(&body)
        return body
    }

    public static func makeMetadata0030(
        seq: UInt8,
        cellSignal0to255: Int,
        navDistanceMeters: Int
    ) -> Data {
        var body = Data(capacity: 48)
        body.append(contentsOf: [0x00, 0x00, 0x00, 0x06, 0x00, 0x00, 0x00, 0x00])
        body.append(contentsOf: K1GConstants.icHeaderMarker)
        body.append(contentsOf: K1GConstants.magic)
        body.append(seq)

        let clampedDist = max(0, min(65_535, navDistanceMeters))
        body.append(contentsOf: [0x06, 0x08, 0x00, 0x01, UInt8(max(0, min(255, cellSignal0to255)))])
        body.append(contentsOf: [0x05, 0x4C, 0x00, 0x01, 0x14])
        body.append(contentsOf: [0x05, 0x2D, 0x00, 0x02, UInt8((clampedDist >> 8) & 0xFF), UInt8(clampedDist & 0xFF)])
        body.append(contentsOf: [0x05, 0x1B, 0x00, 0x01, 0x14])

        patchOuterLength(&body)
        return body
    }

    // MARK: Active Navigation HUD, Now-Playing & Call State

    public static func maneuverWireByte(for symbolName: String) -> UInt8 {
        switch symbolName {
        case "flag.checkered": return 0x00
        case "arrow.triangle.2.circlepath": return 0x0A
        case "arrow.turn.up.left": return 0x14
        case "arrow.up.left": return 0x18
        case "arrow.turn.up.right": return 0x15
        case "arrow.up.right": return 0x19
        case "arrow.uturn.down": return 0x3D
        default: return 0x09 // straight
        }
    }

    public static func makeActiveNav(
        maneuver: NavigationManeuver,
        seq: UInt8,
        projectionOn: Bool = true
    ) -> Data {
        var segs: [K1GSegment] = []

        var roadBytes = Array(maneuver.instruction.tripperDashASCII.utf8.prefix(60))
        if !roadBytes.isEmpty {
            roadBytes.append(0x00)
            segs.append(K1GSegment(type: .navInfo, sub: 0x01, payload: Data(roadBytes)))
        }

        let primaryGlyph = maneuverWireByte(for: maneuver.symbolName)
        let primaryDistVal: UInt16
        let primaryUnit: UInt8
        if maneuver.distanceMeters >= 1000.0 {
            primaryDistVal = UInt16(min(65_535, Int((maneuver.distanceMeters / 100.0).rounded())))
            primaryUnit = 0x10 // tenths of km
        } else {
            primaryDistVal = UInt16(min(65_535, Int(maneuver.distanceMeters.rounded())))
            primaryUnit = 0x30 // meters
        }

        segs.append(K1GSegment(type: .navInfo, sub: 0x02, payload: Data([primaryGlyph])))
        segs.append(K1GSegment(type: .navInfo, sub: 0x03, payload: Data([0xFF]))) // hide secondary
        segs.append(K1GSegment(type: .navInfo, sub: 0x04, payload: Data(u16BE(primaryDistVal))))
        segs.append(K1GSegment(type: .navInfo, sub: 0x05, payload: Data([0x00, 0x00])))
        segs.append(K1GSegment(type: .navInfo, sub: 0x06, payload: Data([primaryUnit])))
        segs.append(K1GSegment(type: .navInfo, sub: 0x07, payload: Data([primaryUnit])))

        if maneuver.etaSeconds > 0 {
            let etaDate = Date().addingTimeInterval(maneuver.etaSeconds)
            let comps = Calendar.current.dateComponents([.hour, .minute], from: etaDate)
            let hhmm = String(format: "%02d%02d", comps.hour ?? 0, comps.minute ?? 0)
            segs.append(K1GSegment(type: .navInfo, sub: 0x08, payload: Data(hhmm.utf8)))
            segs.append(K1GSegment(type: .navInfo, sub: 0x54, payload: Data([0x30])))
        }

        segs.append(K1GSegment(type: .navInfo, sub: 0x09, payload: Data(u16BE(primaryDistVal))))
        segs.append(K1GSegment(type: .navInfo, sub: 0x46, payload: Data([primaryUnit])))
        segs.append(K1GSegment(type: .navInfo, sub: 0x0A, payload: Data([0x55]))) // '.' decimal

        if maneuver.etaSeconds > 0 {
            let totalSec = max(0, Int(maneuver.etaSeconds.rounded()))
            let days = (totalSec / 86_400) % 100
            let hours = (totalSec % 86_400) / 3_600
            let mins = (totalSec % 3_600) / 60
            let ddhhmm = String(format: "%02d%02d%02d", days, hours, mins)
            segs.append(K1GSegment(type: .navInfo, sub: 0x0B, payload: Data(ddhhmm.utf8)))
            segs.append(K1GSegment(type: .navInfo, sub: 0x55, payload: Data([0x20])))
        }

        segs.append(K1GSegment(type: .status, sub: 0x05, payload: Data([projectionOn ? 0x55 : 0xAA])))
        segs.append(K1GSegment(type: .status, sub: 0x0D, payload: Data([0xAA])))
        return encode(segments: segs, seq: seq)
    }

    public static func makeNowPlayingPackets(media: DashMediaSnapshot, seq: K1GRollingSequence) -> [Data] {
        let title = String(media.title.tripperDashASCII.prefix(19))
        let artist = String(media.artist.tripperDashASCII.prefix(19))
        guard !title.isEmpty else {
            return [encode(segments: [K1GSegment(type: .navInfo, sub: 0x17, payload: Data([0xAA]))], seq: seq.next())]
        }
        var textPayload = Data([0x00]) // empty album + NUL
        textPayload.append(contentsOf: title.utf8)
        textPayload.append(0x00)
        textPayload.append(contentsOf: artist.utf8)
        return [
            encode(segments: [K1GSegment(type: .navInfo, sub: 0x17, payload: Data([0x55]))], seq: seq.next()),
            encode(segments: [K1GSegment(type: .navInfo, sub: 0x0D, payload: textPayload)], seq: seq.next()),
            encode(segments: [K1GSegment(type: .navInfo, sub: 0x58, payload: Data([0xAA]))], seq: seq.next()),
            encode(segments: [K1GSegment(type: .navInfo, sub: 0x19, payload: Data([media.isPlaying ? 0x55 : 0xAA]))], seq: seq.next())
        ]
    }

    public static func makeCallStatePackets(callState: DashCallState, seq: K1GRollingSequence) -> [Data] {
        let code: K1GConstants.CallStateCode
        switch callState {
        case .idle: code = .none
        case .incoming: code = .incoming
        case .active: code = .active
        }
        return [
            encode(segments: [K1GSegment(type: .navInfo, sub: 0x21, payload: Data([code.rawValue]))], seq: seq.next()),
            encode(segments: [K1GSegment(type: .navInfo, sub: 0x4D, payload: Data([0x32]))], seq: seq.next())
        ]
    }

    // MARK: Binary Helpers

    private static func patchOuterLength(_ data: inout Data) {
        let total = UInt16(data.count)
        data[0] = UInt8((total >> 8) & 0xFF)
        data[1] = UInt8(total & 0xFF)
    }

    private static func u16BE(_ v: UInt16) -> [UInt8] {
        [UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }

    private static func readU16BE(_ data: Data, at offset: Int) -> UInt16 {
        let hi = UInt16(data[data.index(data.startIndex, offsetBy: offset)])
        let lo = UInt16(data[data.index(data.startIndex, offsetBy: offset + 1)])
        return (hi << 8) | lo
    }

    private static func hexToData(_ hex: String) -> Data {
        var out = Data(capacity: hex.count / 2)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            if let byte = UInt8(hex[idx..<next], radix: 16) {
                out.append(byte)
            }
            idx = next
        }
        return out
    }
}

// MARK: - 5. RSA-1024 + AES-256 Handshake Crypto

public enum TripperHandshakeError: Error, LocalizedError, Sendable {
    case invalidModulusLength(Int)
    case secKeyCreationFailed
    case randomGenerationFailed(OSStatus)
    case encryptionFailed
    case noReplyAtAll
    case authNotReady
    case socketBindFailed(Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidModulusLength(let len):
            return "Tripper Dash RSA modulus was \(len) bytes (expected 128)."
        case .secKeyCreationFailed:
            return "Failed to construct Tripper Dash RSA-1024 public key."
        case .randomGenerationFailed(let st):
            return "SecRandomCopyBytes failed (status \(st))."
        case .encryptionFailed:
            return "RSA PKCS#1 v1.5 encryption of session key failed."
        case .noReplyAtAll:
            return "No reply from Tripper Dash on 192.168.1.1:2002 (dash may still be booting)."
        case .authNotReady:
            return "Tripper Dash responded on K1G but did not confirm 07 01 auth OK yet."
        case .socketBindFailed(let err):
            return "Could not bind local UDP port 2002 (errno \(err))."
        }
    }
}

public enum TripperDashRSAAuth {

    public static func makePublicKey(modulus: Data, exponent: Data) throws -> SecKey {
        guard modulus.count == K1GConstants.rsaCiphertextLength else {
            throw TripperHandshakeError.invalidModulusLength(modulus.count)
        }
        let der = encodePKCS1RSAPublicKey(modulus: modulus, exponent: exponent)
        let attrs: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits: 1024
        ]
        var cfError: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(der as CFData, attrs as CFDictionary, &cfError) else {
            throw TripperHandshakeError.secKeyCreationFailed
        }
        return key
    }

    public static func generateAES256Key() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: K1GConstants.aesKeyLength)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw TripperHandshakeError.randomGenerationFailed(status)
        }
        return Data(bytes)
    }

    /// Encrypts `UTF8(ssid) + aesKey32` under the bike's RSA-1024 public key (PKCS#1 v1.5 -> 128 B).
    public static func encryptSessionKey(ssid: String, aesKey: Data, bikePublicKey: SecKey) throws -> Data {
        var plaintext = Data()
        plaintext.append(contentsOf: ssid.utf8)
        plaintext.append(aesKey)

        var cfError: Unmanaged<CFError>?
        guard let ciphertext = SecKeyCreateEncryptedData(
            bikePublicKey,
            .rsaEncryptionPKCS1,
            plaintext as CFData,
            &cfError
        ) else {
            throw TripperHandshakeError.encryptionFailed
        }
        return ciphertext as Data
    }

    public static func isAuthOK(_ segments: [K1GSegment]) -> Bool {
        segments.contains {
            $0.type == K1GConstants.SegType.auth.rawValue
                && $0.sub == K1GConstants.AuthSub.status.rawValue
                && $0.payload == Data([0x01])
        }
    }

    private static func encodePKCS1RSAPublicKey(modulus: Data, exponent: Data) -> Data {
        var inner = Data()
        inner.append(encodeASN1Integer(modulus))
        inner.append(encodeASN1Integer(exponent))
        var seq = Data([0x30])
        seq.append(encodeDERLength(inner.count))
        seq.append(inner)
        return seq
    }

    private static func encodeASN1Integer(_ raw: Data) -> Data {
        var body = raw
        while body.count > 1, let first = body.first, first == 0x00 {
            body = Data(body.dropFirst())
        }
        if let first = body.first, (first & 0x80) != 0 {
            var padded = Data([0x00])
            padded.append(body)
            body = padded
        }
        var out = Data([0x02])
        out.append(encodeDERLength(body.count))
        out.append(body)
        return out
    }

    private static func encodeDERLength(_ length: Int) -> Data {
        if length < 0x80 {
            return Data([UInt8(length)])
        }
        var octets: [UInt8] = []
        var remaining = length
        while remaining > 0 {
            octets.insert(UInt8(remaining & 0xFF), at: 0)
            remaining >>= 8
        }
        var out = Data([UInt8(0x80 | octets.count)])
        out.append(contentsOf: octets)
        return out
    }
}

// MARK: - 6. Hardened POSIX BSD Unicast UDP Control Socket (0.0.0.0:2002 <-> 192.168.1.1:2000)

/// POSIX BSD UDP socket for K1G control traffic.
/// Uses direct unicast to `192.168.1.1:2000` while bound locally to `0.0.0.0:2002`, avoiding
/// `NWConnection`'s remote-port filter and requiring ZERO restricted multicast entitlements.
public final class TripperDashUDPSocket: @unchecked Sendable {
    private let ioQueue = DispatchQueue(label: "com.wayfindr.tripper.k1g.udp", qos: .userInitiated)
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var destAddr = sockaddr_in()
    private var expectedSourceIP: in_addr_t = 0
    private var packetHandler: (@Sendable (Data) -> Void)?

    public init() {}

    deinit {
        close()
    }

    public func open(
        dashIPv4: String = K1GConstants.dashIPv4,
        txPort: UInt16 = K1GConstants.txPort,
        rxPort: UInt16 = K1GConstants.rxPort,
        onPacket: @escaping @Sendable (Data) -> Void
    ) throws {
        var openError: Error?
        ioQueue.sync {
            closeLocked()

            let sock = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard sock >= 0 else {
                openError = TripperHandshakeError.socketBindFailed(errno)
                return
            }

            var yes: Int32 = 1
            _ = setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

            let flags = fcntl(sock, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
            }

            var local = sockaddr_in()
            local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            local.sin_family = sa_family_t(AF_INET)
            local.sin_port = rxPort.bigEndian
            local.sin_addr = in_addr(s_addr: INADDR_ANY)

            let bindResult = withUnsafePointer(to: &local) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.bind(sock, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindResult == 0 else {
                let err = errno
                Darwin.close(sock)
                openError = TripperHandshakeError.socketBindFailed(err)
                return
            }

            var dest = sockaddr_in()
            dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dest.sin_family = sa_family_t(AF_INET)
            dest.sin_port = txPort.bigEndian
            _ = dashIPv4.withCString { inet_pton(AF_INET, $0, &dest.sin_addr) }

            self.fd = sock
            self.destAddr = dest
            self.expectedSourceIP = dest.sin_addr.s_addr
            self.packetHandler = onPacket

            let source = DispatchSource.makeReadSource(fileDescriptor: sock, queue: ioQueue)
            let capturedFD = sock
            source.setEventHandler { [weak self] in
                self?.drainReadableLocked()
            }
            // Unconditionally close capturedFD even if `self` has already deallocated, preventing
            // orphaned `:2002` descriptors from stealing inbound packets on reconnect.
            source.setCancelHandler {
                Darwin.close(capturedFD)
            }
            self.readSource = source
            source.resume()
        }

        if let openError {
            throw openError
        }
    }

    public func send(_ data: Data) {
        ioQueue.async { [weak self] in
            guard let self, self.fd >= 0 else { return }
            var dest = self.destAddr
            let destLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return -1 }
                return withUnsafePointer(to: &dest) { destPtr in
                    destPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                        Darwin.sendto(self.fd, base, data.count, 0, saPtr, destLen)
                    }
                }
            }
        }
    }

    public func close() {
        ioQueue.sync {
            closeLocked()
        }
    }

    private func closeLocked() {
        packetHandler = nil
        if let source = readSource {
            readSource = nil
            fd = -1
            source.cancel()
        } else if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    private func drainReadableLocked() {
        guard fd >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 2048)

        while true {
            var fromAddr = sockaddr_in()
            var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &fromAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.recvfrom(fd, &buffer, buffer.count, 0, saPtr, &fromLen)
                }
            }
            if n <= 0 {
                break
            }
            // Anti-spoofing guard: only accept K1G replies originating from 192.168.1.1.
            guard fromAddr.sin_addr.s_addr == expectedSourceIP else {
                continue
            }
            let packet = Data(buffer[0..<n])
            packetHandler?(packet)
        }
    }
}

// MARK: - 7. RFC 6184 H.264 RTP Packetizer & UDP :5000 Transport

public struct TripperRTPDatagram: Sendable {
    public let bytes: Data
    public let marker: Bool
    public let sequence: UInt16
}

/// RFC 6184 H.264 RTP packetizer (`PT=96`, single-NAL for SPS/PPS/small slices, FU-A for >1200B).
/// Never bundles STAP-A (`type 24`) because the Tripper Dash H.264 decoder expects discrete NALs.
public final class TripperRTPPacketizer: @unchecked Sendable {
    public let maxPayloadBytes: Int
    public let ssrc: UInt32
    private var sequence: UInt16

    public init(
        maxPayloadBytes: Int = K1GConstants.maxRTPPayloadBytes,
        ssrc: UInt32 = UInt32.random(in: 1..<UInt32.max)
    ) {
        self.maxPayloadBytes = max(256, maxPayloadBytes)
        self.ssrc = ssrc
        self.sequence = UInt16.random(in: 0...UInt16.max)
    }

    public func packetize(nal: Data, timestamp90kHz: UInt32, markerOnLast: Bool) -> [TripperRTPDatagram] {
        guard !nal.isEmpty else { return [] }
        let bodyBudget = maxPayloadBytes - 12

        if nal.count <= bodyBudget {
            let seq = nextSequence()
            var d = makeRTPHeader(marker: markerOnLast, sequence: seq, timestamp: timestamp90kHz)
            d.append(nal)
            return [TripperRTPDatagram(bytes: d, marker: markerOnLast, sequence: seq)]
        }

        // RFC 6184 §5.8 FU-A Fragmentation
        let nalHeader = nal[nal.startIndex]
        let fuIndicator: UInt8 = (nalHeader & 0xE0) | 28
        let nalType: UInt8 = nalHeader & 0x1F
        let body = nal.dropFirst()
        let chunkBudget = maxPayloadBytes - 14 // 12B RTP + 2B FU indicator/header

        var out: [TripperRTPDatagram] = []
        var offset = 0
        let total = body.count

        while offset < total {
            let size = min(chunkBudget, total - offset)
            let isFirst = (offset == 0)
            let isLast = (offset + size == total)

            var fuHeader: UInt8 = nalType
            if isFirst { fuHeader |= 0x80 }
            if isLast { fuHeader |= 0x40 }

            let seq = nextSequence()
            var d = makeRTPHeader(marker: isLast && markerOnLast, sequence: seq, timestamp: timestamp90kHz)
            d.append(fuIndicator)
            d.append(fuHeader)
            let startIdx = body.index(body.startIndex, offsetBy: offset)
            let endIdx = body.index(startIdx, offsetBy: size)
            d.append(body[startIdx..<endIdx])
            out.append(TripperRTPDatagram(bytes: d, marker: isLast && markerOnLast, sequence: seq))
            offset += size
        }
        return out
    }

    private func makeRTPHeader(marker: Bool, sequence: UInt16, timestamp: UInt32) -> Data {
        var h = Data(count: 12)
        h[0] = 0x80 // V=2, P=0, X=0, CC=0
        h[1] = (marker ? 0x80 : 0x00) | (K1GConstants.rtpPayloadType & 0x7F)
        h[2] = UInt8((sequence >> 8) & 0xFF)
        h[3] = UInt8(sequence & 0xFF)
        h[4] = UInt8((timestamp >> 24) & 0xFF)
        h[5] = UInt8((timestamp >> 16) & 0xFF)
        h[6] = UInt8((timestamp >> 8) & 0xFF)
        h[7] = UInt8(timestamp & 0xFF)
        h[8] = UInt8((ssrc >> 24) & 0xFF)
        h[9] = UInt8((ssrc >> 16) & 0xFF)
        h[10] = UInt8((ssrc >> 8) & 0xFF)
        h[11] = UInt8(ssrc & 0xFF)
        return h
    }

    private func nextSequence() -> UInt16 {
        let s = sequence
        sequence = sequence &+ 1
        return s
    }
}

/// Dedicated off-main-thread UDP `:5000` RTP sender.
public final class TripperRTPUDPTransport: @unchecked Sendable {
    private let sendQueue = DispatchQueue(label: "com.wayfindr.tripper.rtp.udp", qos: .userInitiated)
    private var fd: Int32 = -1
    private var destAddr = sockaddr_in()

    public init() {}

    deinit {
        close()
    }

    public func open(dashIPv4: String = K1GConstants.dashIPv4, port: UInt16 = K1GConstants.rtpPort) {
        sendQueue.sync {
            closeLocked()
            let sock = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard sock >= 0 else { return }
            var yes: Int32 = 1
            _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

            var dest = sockaddr_in()
            dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dest.sin_family = sa_family_t(AF_INET)
            dest.sin_port = port.bigEndian
            _ = dashIPv4.withCString { inet_pton(AF_INET, $0, &dest.sin_addr) }

            self.fd = sock
            self.destAddr = dest
        }
    }

    public func sendBatch(_ datagrams: [TripperRTPDatagram]) {
        guard !datagrams.isEmpty else { return }
        sendQueue.async { [weak self] in
            guard let self, self.fd >= 0 else { return }
            var dest = self.destAddr
            let destLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            for dg in datagrams {
                _ = dg.bytes.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.baseAddress else { return -1 }
                    return withUnsafePointer(to: &dest) { destPtr in
                        destPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                            Darwin.sendto(self.fd, base, dg.bytes.count, 0, saPtr, destLen)
                        }
                    }
                }
            }
        }
    }

    public func close() {
        sendQueue.sync {
            closeLocked()
        }
    }

    private func closeLocked() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }
}

// MARK: - 8. Hardware VideoToolbox H.264 Baseline Encoder (526x300 + Pocket-Lock Recovery)

public struct TripperEncodedFrameResult: Sendable {
    public let nals: [Data]
    public let isKeyframe: Bool
    public let totalBytes: Int
    public let pts90kHz: UInt32
}

public final class TripperH264Encoder: @unchecked Sendable {
    private let encodeQueue = DispatchQueue(label: "com.wayfindr.tripper.h264", qos: .userInitiated)
    private var session: VTCompressionSession?
    private var width: Int32 = Int32(K1GConstants.frameWidth)
    private var height: Int32 = Int32(K1GConstants.frameHeight)
    private var targetFPS: Int = K1GConstants.activeFPS
    private var targetBitrateBps: Int = K1GConstants.defaultBitrateBps
    private var lastRebuildAt: TimeInterval = 0
    private let rtpBaseTimestamp: UInt32 = UInt32.random(in: 0..<UInt32.max)
    private var frameCounter: UInt64 = 0

    public var onEncodedFrame: (@Sendable (TripperEncodedFrameResult) -> Void)?

    public init() {}

    deinit {
        stop()
    }

    public func start(fps: Int = K1GConstants.activeFPS, bitrateBps: Int = K1GConstants.defaultBitrateBps) {
        encodeQueue.sync {
            self.targetFPS = max(1, fps)
            self.targetBitrateBps = max(150_000, bitrateBps)
            self.frameCounter = 0
            rebuildSessionLocked()
        }
    }

    public func updateBitrate(_ bitrateBps: Int, fps: Int) {
        encodeQueue.async { [weak self] in
            guard let self else { return }
            let clampedRate = max(150_000, bitrateBps)
            let clampedFPS = max(1, fps)
            guard clampedRate != self.targetBitrateBps || clampedFPS != self.targetFPS else { return }
            self.targetBitrateBps = clampedRate
            self.targetFPS = clampedFPS
            guard let session = self.session else { return }
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: clampedFPS as CFNumber)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: clampedFPS as CFNumber)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: clampedRate as CFNumber)
            let limits = [clampedRate / 8, 1] as CFArray
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits)
        }
    }

    public func encode(pixelBuffer: CVPixelBuffer, forceKeyframe: Bool = false) {
        let bufferBox = UncheckedPixelBufferBox(buffer: pixelBuffer)
        encodeQueue.async { [weak self] in
            guard let self else { return }
            if self.session == nil {
                self.rebuildSessionLocked()
            }
            guard let session = self.session else { return }

            let fps = max(1, self.targetFPS)
            let ticksPerFrame = K1GConstants.rtpClockRateHz / UInt32(fps)
            let currentIdx = self.frameCounter
            self.frameCounter &+= 1

            let pts = CMTime(value: CMTimeValue(currentIdx), timescale: CMTimeScale(fps))
            let duration = CMTime(value: 1, timescale: CMTimeScale(fps))
            let pts90k = self.rtpBaseTimestamp &+ UInt32(truncatingIfNeeded: currentIdx) &* ticksPerFrame

            var frameProps: CFDictionary?
            if forceKeyframe || (currentIdx % UInt64(fps) == 0) {
                frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue as Any] as CFDictionary
            }

            var infoFlags = VTEncodeInfoFlags()
            let status = VTCompressionSessionEncodeFrame(
                session,
                imageBuffer: bufferBox.buffer,
                presentationTimeStamp: pts,
                duration: duration,
                frameProperties: frameProps,
                infoFlagsOut: &infoFlags
            ) { [weak self] encodeStatus, flags, sampleBuffer in
                guard let self else { return }
                self.handleEncodedCallback(
                    status: encodeStatus,
                    flags: flags,
                    sampleBuffer: sampleBuffer,
                    pts90kHz: pts90k
                )
            }

            if status == kVTInvalidSessionErr || status == kVTVideoEncoderMalfunctionErr {
                self.recoverSessionIfDueLocked()
            }
        }
    }

    public func stop() {
        encodeQueue.sync {
            if let session {
                VTCompressionSessionInvalidate(session)
                self.session = nil
            }
        }
    }

    private func recoverSessionIfDueLocked() {
        let now = Date().timeIntervalSinceReferenceDate
        guard now - lastRebuildAt >= 1.0 else { return }
        lastRebuildAt = now
        SanitizedTripperLogger.warning("VideoToolbox session invalidated (Pocket Lock / thermal); rebuilding H.264 encoder.")
        rebuildSessionLocked()
    }

    private func rebuildSessionLocked() {
        if let existing = session {
            VTCompressionSessionInvalidate(existing)
            session = nil
        }

        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created
        )
        guard status == noErr, let created else {
            SanitizedTripperLogger.error("VTCompressionSessionCreate failed with OSStatus \(status).")
            return
        }

        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanFalse)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: targetFPS as CFNumber)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: targetFPS as CFNumber)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 1.0 as CFNumber)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AverageBitRate, value: targetBitrateBps as CFNumber)
        // Strict 1-second byte cap prevents keyframe bursts from stalling the Tripper Dash jitter buffer.
        let limits = [targetBitrateBps / 8, 1] as CFArray
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_DataRateLimits, value: limits)

        VTCompressionSessionPrepareToEncodeFrames(created)
        self.session = created
    }

    private func handleEncodedCallback(
        status: OSStatus,
        flags: VTEncodeInfoFlags,
        sampleBuffer: CMSampleBuffer?,
        pts90kHz: UInt32
    ) {
        if status == noErr, flags.contains(.frameDropped) {
            return
        }
        guard status == noErr, let sampleBuffer, CMSampleBufferDataIsReady(sampleBuffer) else {
            if status == kVTInvalidSessionErr || status == kVTVideoEncoderMalfunctionErr {
                encodeQueue.async { [weak self] in self?.recoverSessionIfDueLocked() }
            }
            return
        }

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let isKey: Bool
        if let first = attachments?.first, let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKey = !notSync
        } else {
            isKey = true
        }

        var nals: [Data] = []
        var totalBytes = 0

        // Emit discrete SPS and PPS NALs ahead of every IDR keyframe (never STAP-A).
        if isKey, let fmt = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var paramCount = 0
            _ = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                fmt,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &paramCount,
                nalUnitHeaderLengthOut: nil
            )
            for idx in 0..<paramCount {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                let psStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    fmt,
                    parameterSetIndex: idx,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                )
                if psStatus == noErr, let ptr, size > 0 {
                    nals.append(Data(bytes: ptr, count: size))
                    totalBytes += size
                }
            }
        }

        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var totalLen = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let bbStatus = CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLen,
            dataPointerOut: &dataPointer
        )
        guard bbStatus == kCMBlockBufferNoErr, let dataPointer else { return }

        let base = UnsafeRawPointer(dataPointer).assumingMemoryBound(to: UInt8.self)
        var offset = 0
        while offset + 4 <= totalLen {
            let nalLen = Int(
                (UInt32(base[offset]) << 24)
                    | (UInt32(base[offset + 1]) << 16)
                    | (UInt32(base[offset + 2]) << 8)
                    | UInt32(base[offset + 3])
            )
            offset += 4
            guard nalLen > 0, offset + nalLen <= totalLen else { break }
            nals.append(Data(bytes: base.advanced(by: offset), count: nalLen))
            totalBytes += nalLen
            offset += nalLen
        }

        guard !nals.isEmpty else { return }
        onEncodedFrame?(TripperEncodedFrameResult(nals: nals, isKeyframe: isKey, totalBytes: totalBytes, pts90kHz: pts90kHz))
    }
}

private struct UncheckedPixelBufferBox: @unchecked Sendable {
    let buffer: CVPixelBuffer
}

// MARK: - 9. Pooled 526x300 Offscreen Cockpit Frame Producer (Zero-Churn CoreGraphics -> CVPixelBuffer)

public struct TripperCockpitFrameData: Sendable {
    public let speedKmh: Double
    public let rpm: Double
    public let gear: Int?
    public let coolantC: Double
    public let voltageV: Double
    public let frontPSI: Double?
    public let rearPSI: Double?
    public let hasTireAlert: Bool
    public let maneuverInstruction: String
    public let maneuverDistanceMeters: Double
    public let etaSeconds: TimeInterval
    public let bearingDegrees: Double
    public let routePoints: [(Double, Double)]
    public let riderLat: Double
    public let riderLon: Double
    public let nowPlayingTitle: String
    public let batteryPercent: Int
    public let isDemoMode: Bool
}

/// Renders crisp `526x300` BGRA frames directly into a recycled `CVPixelBufferPool` offscreen.
/// Runs cleanly even when Pocket Lock dims the iPhone screen, with zero UIImage allocation churn.
public final class TripperCockpitFrameProducer: @unchecked Sendable {
    private var pool: CVPixelBufferPool?
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    public init() {
        createPool()
    }

    private func createPool() {
        let poolAttrs: [CFString: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey: 3
        ]
        let bufAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: K1GConstants.frameWidth,
            kCVPixelBufferHeightKey: K1GConstants.frameHeight,
            kCVPixelBufferCGImageCompatibilityKey: kCFBooleanTrue as Any,
            kCVPixelBufferCGBitmapContextCompatibilityKey: kCFBooleanTrue as Any,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        CVPixelBufferPoolCreate(
            kCFAllocatorDefault,
            poolAttrs as CFDictionary,
            bufAttrs as CFDictionary,
            &pool
        )
    }

    public func renderFrame(_ data: TripperCockpitFrameData) -> CVPixelBuffer? {
        guard let pool else { return nil }
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
        guard status == kCVReturnSuccess, let buffer = pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let width = K1GConstants.frameWidth
        let height = K1GConstants.frameHeight

        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        // Flip to top-left UIKit coordinates for crisp text & HUD drawing
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)

        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }

        let canvasRect = CGRect(x: 0, y: 0, width: width, height: height)

        // 1. Deep OLED cockpit background
        UIColor(red: 0.04, green: 0.06, blue: 0.09, alpha: 1.0).setFill()
        ctx.fill(canvasRect)

        // 2. Subtle cockpit radar/road horizon grid
        ctx.setStrokeColor(UIColor(red: 0.14, green: 0.24, blue: 0.34, alpha: 0.45).cgColor)
        ctx.setLineWidth(1.0)
        for x in stride(from: 44, to: width, by: 48) {
            ctx.move(to: CGPoint(x: x, y: 0))
            ctx.addLine(to: CGPoint(x: x, y: height))
        }
        for y in stride(from: 36, to: height, by: 44) {
            ctx.move(to: CGPoint(x: 0, y: y))
            ctx.addLine(to: CGPoint(x: width, y: y))
        }
        ctx.strokePath()

        // 3. Vector route polyline or forward touring road ribbon
        drawRouteProjection(in: ctx, data: data, rect: canvasRect)

        // 4. Rider chevron in lower-third focal clear zone
        let chevronCenter = CGPoint(x: CGFloat(width) * 0.5, y: CGFloat(height) * 0.64)
        ctx.saveGState()
        ctx.translateBy(x: chevronCenter.x, y: chevronCenter.y)
        let chevronPath = UIBezierPath()
        chevronPath.move(to: CGPoint(x: 0, y: -15))
        chevronPath.addLine(to: CGPoint(x: 12, y: 12))
        chevronPath.addLine(to: CGPoint(x: 0, y: 5))
        chevronPath.addLine(to: CGPoint(x: -12, y: 12))
        chevronPath.close()
        UIColor(red: 0.16, green: 0.84, blue: 0.98, alpha: 1.0).setFill()
        chevronPath.fill()
        UIColor.white.setStroke()
        chevronPath.lineWidth = 2.0
        chevronPath.stroke()
        ctx.restoreGState()

        // 5. Top Navigation Maneuver Pill
        let navPill = UIBezierPath(roundedRect: CGRect(x: 68, y: 12, width: width - 136, height: 50), cornerRadius: 16)
        UIColor.black.withAlphaComponent(0.74).setFill()
        navPill.fill()
        UIColor(red: 0.16, green: 0.84, blue: 0.98, alpha: 0.7).setStroke()
        navPill.lineWidth = 1.5
        navPill.stroke()

        let distString = data.maneuverDistanceMeters >= 1000
            ? String(format: "%.1f km", data.maneuverDistanceMeters / 1000.0)
            : "\(Int(data.maneuverDistanceMeters.rounded())) m"
        let roadSafe = String(data.maneuverInstruction.tripperDashASCII.prefix(34))
        drawText(distString, in: CGRect(x: 84, y: 16, width: 120, height: 22), font: .monospacedDigitSystemFont(ofSize: 17, weight: .heavy), color: UIColor(red: 0.16, green: 0.84, blue: 0.98, alpha: 1))
        drawText(roadSafe.isEmpty ? "WayFindr Free Ride" : roadSafe, in: CGRect(x: 84, y: 38, width: width - 170, height: 20), font: .systemFont(ofSize: 13, weight: .semibold), color: .white)

        if data.etaSeconds > 0 {
            let mins = max(1, Int((data.etaSeconds / 60.0).rounded()))
            drawText("\(mins)m", in: CGRect(x: width - 148, y: 18, width: 64, height: 20), font: .monospacedDigitSystemFont(ofSize: 14, weight: .bold), color: UIColor.white.withAlphaComponent(0.85), alignment: .right)
        }

        // 6. Left Sherpa 450 Speed + RPM Card
        let rpmCard = UIBezierPath(roundedRect: CGRect(x: 24, y: 168, width: 158, height: 108), cornerRadius: 18)
        UIColor.black.withAlphaComponent(0.76).setFill()
        rpmCard.fill()
        let rpmColor: UIColor
        if data.rpm >= 8000 {
            rpmColor = UIColor(red: 1.0, green: 0.24, blue: 0.28, alpha: 1)
        } else if data.rpm >= 4700 && data.rpm <= 5700 {
            rpmColor = UIColor(red: 1.0, green: 0.68, blue: 0.12, alpha: 1)
        } else {
            rpmColor = UIColor(red: 0.16, green: 0.84, blue: 0.98, alpha: 1)
        }
        rpmColor.withAlphaComponent(0.75).setStroke()
        rpmCard.lineWidth = 1.5
        rpmCard.stroke()

        drawText("\(Int(data.speedKmh.rounded()))", in: CGRect(x: 34, y: 174, width: 96, height: 48), font: .monospacedDigitSystemFont(ofSize: 40, weight: .heavy), color: .white)
        drawText("KM/H", in: CGRect(x: 126, y: 196, width: 46, height: 16), font: .systemFont(ofSize: 10, weight: .bold), color: UIColor.white.withAlphaComponent(0.7))
        if let gear = data.gear {
            drawText("G\(gear)", in: CGRect(x: 132, y: 174, width: 38, height: 22), font: .monospacedDigitSystemFont(ofSize: 16, weight: .heavy), color: rpmColor, alignment: .right)
        }

        // Segmented RPM bar (0...9500)
        let rpmFraction = max(0.0, min(1.0, data.rpm / 9500.0))
        let barTrack = UIBezierPath(roundedRect: CGRect(x: 36, y: 230, width: 134, height: 10), cornerRadius: 5)
        UIColor.white.withAlphaComponent(0.18).setFill()
        barTrack.fill()
        let barFill = UIBezierPath(roundedRect: CGRect(x: 36, y: 230, width: 134 * rpmFraction, height: 10), cornerRadius: 5)
        rpmColor.setFill()
        barFill.fill()
        drawText("\(Int(data.rpm.rounded())) RPM", in: CGRect(x: 36, y: 246, width: 134, height: 18), font: .monospacedDigitSystemFont(ofSize: 12, weight: .bold), color: rpmColor)

        // 7. Right TPMS & OBD Card
        let tpmsCard = UIBezierPath(roundedRect: CGRect(x: width - 178, y: 168, width: 154, height: 108), cornerRadius: 18)
        UIColor.black.withAlphaComponent(0.76).setFill()
        tpmsCard.fill()
        (data.hasTireAlert ? UIColor(red: 1.0, green: 0.24, blue: 0.28, alpha: 0.95) : UIColor.white.withAlphaComponent(0.28)).setStroke()
        tpmsCard.lineWidth = data.hasTireAlert ? 2.5 : 1.5
        tpmsCard.stroke()

        let fText = data.frontPSI.map { String(format: "F %.1f PSI", $0) } ?? "F --.- PSI"
        let rText = data.rearPSI.map { String(format: "R %.1f PSI", $0) } ?? "R --.- PSI"
        drawText(fText, in: CGRect(x: width - 166, y: 178, width: 130, height: 22), font: .monospacedDigitSystemFont(ofSize: 15, weight: .bold), color: .white)
        drawText(rText, in: CGRect(x: width - 166, y: 204, width: 130, height: 22), font: .monospacedDigitSystemFont(ofSize: 15, weight: .bold), color: data.hasTireAlert ? UIColor(red: 1.0, green: 0.32, blue: 0.32, alpha: 1) : .white)
        drawText(
            String(format: "%d°C • %.1fV", Int(data.coolantC.rounded()), data.voltageV),
            in: CGRect(x: width - 166, y: 234, width: 130, height: 18),
            font: .monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
            color: UIColor(red: 0.20, green: 0.85, blue: 0.48, alpha: 1)
        )
        let badge = data.isDemoMode ? "DEMO • \(data.batteryPercent)%" : "K1G • \(data.batteryPercent)%"
        drawText(badge, in: CGRect(x: width - 166, y: 254, width: 130, height: 16), font: .monospacedDigitSystemFont(ofSize: 10, weight: .bold), color: UIColor.white.withAlphaComponent(0.65))

        // 8. Round 4-inch TFT Rim Ring
        let bezel = UIBezierPath(roundedRect: canvasRect.insetBy(dx: 2, dy: 2), cornerRadius: 148)
        (data.hasTireAlert ? UIColor(red: 1.0, green: 0.24, blue: 0.28, alpha: 0.9) : UIColor.white.withAlphaComponent(0.28)).setStroke()
        bezel.lineWidth = 3.0
        bezel.stroke()

        return buffer
    }

    private func drawRouteProjection(in ctx: CGContext, data: TripperCockpitFrameData, rect: CGRect) {
        ctx.saveGState()
        defer { ctx.restoreGState() }

        let centerX = rect.width * 0.5
        let centerY = rect.height * 0.64

        if data.routePoints.count >= 2 {
            // Project local lat/lon deltas rotated by rider heading so route is always heading-up
            let rad = -data.bearingDegrees * .pi / 180.0
            let cosR = cos(rad)
            let sinR = sin(rad)
            let metersPerDegLat = 111_132.0
            let metersPerDegLon = max(10_000.0, 111_320.0 * cos(data.riderLat * .pi / 180.0))
            let pxPerMeter = 0.28

            ctx.setStrokeColor(UIColor(red: 0.16, green: 0.84, blue: 0.98, alpha: 0.92).cgColor)
            ctx.setLineWidth(6.0)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            var started = false
            for (lat, lon) in data.routePoints.prefix(120) {
                let dxM = (lon - data.riderLon) * metersPerDegLon
                let dyM = (lat - data.riderLat) * metersPerDegLat
                let rx = dxM * cosR - dyM * sinR
                let ry = dxM * sinR + dyM * cosR
                let pt = CGPoint(x: centerX + rx * pxPerMeter, y: centerY - ry * pxPerMeter)
                if !started {
                    ctx.move(to: pt)
                    started = true
                } else {
                    ctx.addLine(to: pt)
                }
            }
            ctx.strokePath()
        } else {
            // Free-ride perspective road corridor
            let roadPath = UIBezierPath()
            roadPath.move(to: CGPoint(x: centerX - 10, y: 70))
            roadPath.addLine(to: CGPoint(x: centerX + 10, y: 70))
            roadPath.addLine(to: CGPoint(x: centerX + 54, y: rect.height))
            roadPath.addLine(to: CGPoint(x: centerX - 54, y: rect.height))
            roadPath.close()
            UIColor(red: 0.11, green: 0.20, blue: 0.28, alpha: 0.85).setFill()
            roadPath.fill()

            ctx.setStrokeColor(UIColor(red: 0.16, green: 0.84, blue: 0.98, alpha: 0.85).cgColor)
            ctx.setLineWidth(3.0)
            ctx.setLineDash(phase: 0, lengths: [10, 10])
            ctx.move(to: CGPoint(x: centerX, y: 76))
            ctx.addLine(to: CGPoint(x: centerX, y: rect.height - 12))
            ctx.strokePath()
        }
    }

    private func drawText(
        _ text: String,
        in rect: CGRect,
        font: UIFont,
        color: UIColor,
        alignment: NSTextAlignment = .left
    ) {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: style
        ]
        (text as NSString).draw(in: rect, withAttributes: attrs)
    }
}

// MARK: - 10. Tripper Wi-Fi Subnet Detector & Optional NEHotspot Joiner

@MainActor
public final class TripperWiFiJoiner: ObservableObject {
    @Published public private(set) var isOnTripperSubnet: Bool = false
    @Published public private(set) var localWiFiIPv4: String?
    @Published public private(set) var lastJoinNotice: String?

    nonisolated(unsafe) private let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private let monitorQueue = DispatchQueue(label: "com.wayfindr.tripper.wifi", qos: .utility)

    public init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = (path.status == .satisfied)
            let ip = Self.currentWiFiIPv4()
            let onSubnet = satisfied && (ip?.hasPrefix("192.168.1.") == true)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.localWiFiIPv4 = ip
                self.isOnTripperSubnet = onSubnet
            }
        }
        monitor.start(queue: monitorQueue)
        refreshNow()
    }

    deinit {
        monitor.cancel()
    }

    public func refreshNow() {
        let ip = Self.currentWiFiIPv4()
        localWiFiIPv4 = ip
        isOnTripperSubnet = (ip?.hasPrefix("192.168.1.") == true)
    }

    /// Attempts programmatic Wi-Fi join when signed with a paid `HotspotConfiguration` entitlement;
    /// gracefully guides the rider to iOS Settings -> Wi-Fi (`RE_*`, password `12345678`) on free `iloader` sideloads.
    public func requestJoin(ssidPrefix: String, passphrase: String) async {
        #if canImport(NetworkExtension) && !targetEnvironment(simulator)
        let config: NEHotspotConfiguration
        if ssidPrefix.hasSuffix("*") || ssidPrefix == "RE_" {
            let cleanPrefix = ssidPrefix.replacingOccurrences(of: "*", with: "")
            config = NEHotspotConfiguration(ssidPrefix: cleanPrefix, passphrase: passphrase, isWEP: false)
        } else {
            config = NEHotspotConfiguration(ssid: ssidPrefix, passphrase: passphrase, isWEP: false)
        }
        config.joinOnce = true

        do {
            try await NEHotspotConfigurationManager.shared.apply(config)
            refreshNow()
            lastJoinNotice = "Requested iOS Wi-Fi join for \(ssidPrefix)."
        } catch {
            lastJoinNotice = "Auto-join requires paid Hotspot entitlement. Join \(ssidPrefix) (pass 12345678) in iOS Settings → Wi-Fi."
        }
        #else
        lastJoinNotice = "Join your bike's RE_* Wi-Fi (password 12345678) in iOS Settings → Wi-Fi, or use Demo Loopback indoors."
        #endif
    }

    private nonisolated static func currentWiFiIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = cursor {
            let iface = current.pointee
            let family = iface.ifa_addr.pointee.sa_family
            if family == UInt8(AF_INET), let namePtr = iface.ifa_name {
                let name = String(cString: namePtr)
                if name == "en0" {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    let res = getnameinfo(
                        iface.ifa_addr,
                        socklen_t(iface.ifa_addr.pointee.sa_len),
                        &hostname,
                        socklen_t(hostname.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    )
                    if res == 0 {
                        let utf8Bytes = hostname.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                        return String(decoding: utf8Bytes, as: UTF8.self)
                    }
                }
            }
            cursor = iface.ifa_next
        }
        return nil
    }
}

// MARK: - 11. Tripper Dash Session Coordinator (@MainActor)

public enum TripperDashConnectionPhase: Equatable, Sendable {
    case disconnected
    case waitingForBikeWiFi
    case probingBootRace(attempt: Int, maxAttempts: Int)
    case authenticatingRSA
    case allocatingDecoder
    case streaming
    case demoLoopback
    case failed(String)

    public var isProjecting: Bool {
        self == .streaming || self == .demoLoopback
    }

    public var badgeTitle: String {
        switch self {
        case .disconnected: return "TFT Off"
        case .waitingForBikeWiFi: return "Wait RE_*"
        case .probingBootRace(let a, let max): return "Boot \(a)/\(max)"
        case .authenticatingRSA: return "RSA Auth"
        case .allocatingDecoder: return "Warmup"
        case .streaming: return "TFT LIVE"
        case .demoLoopback: return "TFT DEMO"
        case .failed: return "TFT Error"
        }
    }

    public var statusDescription: String {
        switch self {
        case .disconnected: return "Disconnected from Royal Enfield Tripper Dash."
        case .waitingForBikeWiFi: return "Join your motorcycle's RE_* Wi-Fi (192.168.1.1) in iOS Settings."
        case .probingBootRace(let a, let max): return "Waiting for Tripper K1G daemon (boot-race attempt \(a)/\(max))…"
        case .authenticatingRSA: return "Exchanging RSA-1024 + AES-256 session key…"
        case .allocatingDecoder: return "Sending 4× Route Card & 0.45s decoder warmup…"
        case .streaming: return "Projecting live 526×300 H.264 RTP to 192.168.1.1:5000."
        case .demoLoopback: return "Running live 526×300 VideoToolbox H.264 + RTP loopback indoors."
        case .failed(let msg): return msg
        }
    }
}

public struct TripperStreamMetrics: Equatable, Sendable {
    public var encodedFrames: Int = 0
    public var rtpPacketsSent: Int = 0
    public var keyframesSent: Int = 0
    public var estimatedKbps: Int = 0
    public var activeFPS: Int = K1GConstants.activeFPS
    public var rxPacketsFromDash: Int = 0
    public var lastButtonLabel: String?
}

@MainActor
public final class TripperDashSessionCoordinator: ObservableObject {
    @Published public private(set) var phase: TripperDashConnectionPhase = .disconnected
    @Published public private(set) var metrics: TripperStreamMetrics = TripperStreamMetrics()
    @Published public var configuredSSID: String {
        didSet { UserDefaults.standard.set(configuredSSID, forKey: ssidStorageKey) }
    }
    @Published public var autoReconnectEnabled: Bool = true

    public let wifiJoiner = TripperWiFiJoiner()

    /// Closures supplied by the Cockpit root so Step 8 stays decoupled from SwiftUI view internals.
    public var frameDataProvider: (() -> TripperCockpitFrameData)?
    public var maneuverProvider: (() -> NavigationManeuver)?
    public var mediaProvider: (() -> DashMediaSnapshot)?
    public var callStateProvider: (() -> DashCallState)?
    public var infoRingProvider: (() -> WayFindrInfoRingSnapshot)?
    public var onBikeButtonCommand: ((JoystickCommand) -> Void)?
    public var onBikeMediaButton: ((K1GConstants.DashButtonCode) -> Void)?

    private let ssidStorageKey = "com.wayfindr.tripper.ssid"
    private let k1gSocket = TripperDashUDPSocket()
    private let rtpTransport = TripperRTPUDPTransport()
    private let rtpPacketizer = TripperRTPPacketizer()
    private let h264Encoder = TripperH264Encoder()
    private let frameProducer = TripperCockpitFrameProducer()
    private let renderQueue = DispatchQueue(label: "com.wayfindr.tripper.render", qos: .userInitiated)
    private let rollingSeq = K1GRollingSequence(start: 0)

    private var sessionTask: Task<Void, Never>?
    private var renderLoopTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?

    private var pendingModulus: Data?
    private var pendingExponent: Data?
    private var receivedAuthOK: Bool = false
    private var lastDashRxAt: Date = .distantPast
    private var lastButtonTimeByCode: [UInt8: Date] = [:]
    private var lastSentMedia: DashMediaSnapshot?
    private var lastSentCallState: DashCallState?

    // Atomic-ish counters accumulated off-main and published to SwiftUI at 1 Hz so the UI stays fast.
    private let metricsLock = NSLock()
    nonisolated(unsafe) private var rawEncodedFrames: Int = 0
    nonisolated(unsafe) private var rawRTPPackets: Int = 0
    nonisolated(unsafe) private var rawKeyframes: Int = 0
    nonisolated(unsafe) private var rawBytesThisWindow: Int = 0
    nonisolated(unsafe) private var rawRxCount: Int = 0

    public init() {
        self.configuredSSID = UserDefaults.standard.string(forKey: "com.wayfindr.tripper.ssid") ?? "RE_HIMALAYAN"
        configureEncoderCallback()
    }

    public func connectToPhysicalDash() {
        disconnect()
        wifiJoiner.refreshNow()
        rollingSeq.reset(to: 0)
        resetCounters()

        sessionTask = Task { [weak self] in
            await self?.runPhysicalConnectFlow()
        }
    }

    public func startDemoLoopback() {
        disconnect()
        rollingSeq.reset(to: 0)
        resetCounters()
        phase = .demoLoopback
        SanitizedTripperLogger.info("Starting Tripper Dash 526x300 H.264 + RFC 6184 RTP indoor loopback demo.")

        h264Encoder.start(fps: K1GConstants.activeFPS, bitrateBps: K1GConstants.defaultBitrateBps)
        startRenderAndMetricsLoops(isDemo: true)
    }

    public func disconnect() {
        let wasLive = (phase == .streaming)
        sessionTask?.cancel()
        sessionTask = nil
        renderLoopTask?.cancel()
        renderLoopTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil

        if wasLive {
            k1gSocket.send(K1GPacketCodec.makeProjectionStop(seq: rollingSeq.next()))
            k1gSocket.send(K1GPacketCodec.makeProjectionOff(seq: rollingSeq.next()))
        }

        h264Encoder.stop()
        rtpTransport.close()
        k1gSocket.close()

        pendingModulus = nil
        pendingExponent = nil
        receivedAuthOK = false
        lastSentMedia = nil
        lastSentCallState = nil
        phase = .disconnected
    }

    public func applyThermalState(_ state: ProcessInfo.ThermalState) {
        let throttled = (state == .serious || state == .critical)
        let targetFPS = throttled ? K1GConstants.staticFPS : K1GConstants.activeFPS
        let targetBitrate = throttled ? K1GConstants.thermalBitrateBps : K1GConstants.defaultBitrateBps
        h264Encoder.updateBitrate(targetBitrate, fps: targetFPS)
        metrics.activeFPS = targetFPS
    }

    /// Simulates a physical motorcycle `09 00` switchgear button event for indoor/Appetize testing.
    public func simulatePhysicalButton(_ button: K1GConstants.DashButtonCode) {
        handleIncomingButtonCode(button.rawValue, sendWireAck: false)
    }

    // MARK: Physical K1G Handshake & Activation Flow

    private func runPhysicalConnectFlow() async {
        do {
            try k1gSocket.open(
                dashIPv4: K1GConstants.dashIPv4,
                txPort: K1GConstants.txPort,
                rxPort: K1GConstants.rxPort
            ) { [weak self] data in
                Task { @MainActor [weak self] in
                    self?.handleIncomingK1GDatagram(data)
                }
            }
        } catch {
            phase = .failed(error.localizedDescription)
            return
        }

        if !wifiJoiner.isOnTripperSubnet {
            phase = .waitingForBikeWiFi
            SanitizedTripperLogger.info("Not yet on 192.168.1.0/24; probing K1G anyway in case bike AP is ready.")
        }

        var handshakeSucceeded = false

        for attempt in 1...K1GConstants.bootRaceMaxAttempts {
            if Task.isCancelled { return }
            phase = .probingBootRace(attempt: attempt, maxAttempts: K1GConstants.bootRaceMaxAttempts)
            rollingSeq.reset(to: 0)
            pendingModulus = nil
            pendingExponent = nil
            receivedAuthOK = false

            let hostname = UIDevice.current.name
            let burst = K1GPacketCodec.buildInitialGreetingBurst(hostname: hostname, seq: rollingSeq)
            for packet in burst {
                if Task.isCancelled { return }
                k1gSocket.send(packet)
                try? await Task.sleep(nanoseconds: K1GConstants.burstInterPacketDelayNs)
            }

            // Wait up to 5s for 07 00 (modulus) + 07 03 (exponent)
            let pubkeyReady = await waitUntil(timeout: K1GConstants.handshakeStepTimeoutSec) { [weak self] in
                self?.pendingModulus != nil && self?.pendingExponent != nil
            }

            guard pubkeyReady, let modulus = pendingModulus, let exponent = pendingExponent else {
                SanitizedTripperLogger.warning("K1G attempt \(attempt): no RSA pubkey yet; retrying boot race.")
                try? await Task.sleep(nanoseconds: UInt64(K1GConstants.bootRaceRetryDelaySec * 1_000_000_000))
                continue
            }

            phase = .authenticatingRSA
            do {
                let bikeKey = try TripperDashRSAAuth.makePublicKey(modulus: modulus, exponent: exponent)
                let aesKey = try TripperDashRSAAuth.generateAES256Key()
                let ciphertext = try TripperDashRSAAuth.encryptSessionKey(
                    ssid: configuredSSID,
                    aesKey: aesKey,
                    bikePublicKey: bikeKey
                )
                k1gSocket.send(K1GPacketCodec.makeSessionKey(ciphertext: ciphertext, seq: rollingSeq.next()))
            } catch {
                phase = .failed(error.localizedDescription)
                return
            }

            let authOK = await waitUntil(timeout: K1GConstants.handshakeStepTimeoutSec) { [weak self] in
                self?.receivedAuthOK == true
            }
            if authOK {
                handshakeSucceeded = true
                break
            }

            SanitizedTripperLogger.warning("K1G attempt \(attempt): auth 07 01 not confirmed yet; retrying.")
            try? await Task.sleep(nanoseconds: UInt64(K1GConstants.bootRaceRetryDelaySec * 1_000_000_000))
        }

        guard handshakeSucceeded else {
            k1gSocket.close()
            phase = .failed(TripperHandshakeError.noReplyAtAll.localizedDescription)
            return
        }

        // Pre-Stream Decoder Surface Allocation Sequence (field-verified on Himalayan 450)
        phase = .allocatingDecoder
        let routeTitle = maneuverProvider?().instruction ?? "WayFindr Navigation"
        for idx in 0..<K1GConstants.routeCardBurstCount {
            if Task.isCancelled { return }
            k1gSocket.send(
                K1GPacketCodec.makeRouteCard(
                    title: routeTitle,
                    projectionOn: false,
                    seq: rollingSeq.next(),
                    includeHudFields: true,
                    includeManeuverPlaceholders: true
                )
            )
            if idx + 1 < K1GConstants.routeCardBurstCount {
                try? await Task.sleep(nanoseconds: UInt64(K1GConstants.routeCardBurstGapSec * 1_000_000_000))
            }
        }

        k1gSocket.send(K1GPacketCodec.makeStartNav(seq: rollingSeq.next()))
        k1gSocket.send(K1GPacketCodec.makeNavContext(seq: rollingSeq.next()))
        k1gSocket.send(K1GPacketCodec.makeEmptyLists(seq: rollingSeq.next()))
        k1gSocket.send(
            K1GPacketCodec.makeRouteCard(
                title: routeTitle,
                projectionOn: true,
                seq: rollingSeq.next(),
                includeHudFields: true,
                includeManeuverPlaceholders: false
            )
        )

        // Mandatory 0.45s warmup so the Tripper Dash firmware binds UDP :5000 decoder surface
        try? await Task.sleep(nanoseconds: UInt64(K1GConstants.postZ2WarmupSec * 1_000_000_000))
        if Task.isCancelled { return }

        rtpTransport.open(dashIPv4: K1GConstants.dashIPv4, port: K1GConstants.rtpPort)
        h264Encoder.start(fps: K1GConstants.activeFPS, bitrateBps: K1GConstants.defaultBitrateBps)
        k1gSocket.send(K1GPacketCodec.makeProjectionOn(seq: rollingSeq.next()))
        lastDashRxAt = Date()
        phase = .streaming
        SanitizedTripperLogger.info("K1G RSA handshake & decoder warmup complete; streaming 526x300 H.264 RTP.")

        startRenderAndMetricsLoops(isDemo: false)
    }

    // MARK: Render, Heartbeat & 1 Hz Metrics Loops

    private func startRenderAndMetricsLoops(isDemo: Bool) {
        renderLoopTask?.cancel()
        heartbeatTask?.cancel()

        renderLoopTask = Task { [weak self] in
            var frameIdx = 0
            while !Task.isCancelled {
                guard let self else { break }
                let data = self.frameDataProvider?() ?? Self.fallbackFrameData(isDemo: isDemo)
                let targetFPS: Int
                if ProcessInfo.processInfo.thermalState == .serious || ProcessInfo.processInfo.thermalState == .critical {
                    targetFPS = K1GConstants.staticFPS
                } else {
                    targetFPS = data.speedKmh > 2.0 ? K1GConstants.activeFPS : K1GConstants.staticFPS
                }
                let forceIDR = (frameIdx == 0)
                let producer = self.frameProducer
                let encoder = self.h264Encoder
                self.renderQueue.async {
                    if let buffer = producer.renderFrame(data) {
                        encoder.encode(pixelBuffer: buffer, forceKeyframe: forceIDR)
                    }
                }
                frameIdx &+= 1
                let sleepNs = UInt64(1_000_000_000 / max(1, targetFPS))
                try? await Task.sleep(nanoseconds: sleepNs)
            }
        }

        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(K1GConstants.heartbeatIntervalSec * 1_000_000_000))
                guard !Task.isCancelled, let self else { break }

                self.publishMetricsSnapshot()

                guard !isDemo, self.phase == .streaming else { continue }

                // Watchdog: detect silent/wedged dash K1G task after 10s of zero RX
                if Date().timeIntervalSince(self.lastDashRxAt) > K1GConstants.rxSilenceTimeoutSec {
                    SanitizedTripperLogger.warning("Tripper Dash silent for >10s; marking link unresponsive.")
                    if self.autoReconnectEnabled {
                        self.connectToPhysicalDash()
                    } else {
                        self.disconnect()
                        self.phase = .failed("Tripper Dash stopped responding on UDP :2002.")
                    }
                    break
                }

                let info = self.infoRingProvider?() ?? WayFindrInfoRingSnapshot()
                let maneuver = self.maneuverProvider?()
                let distMeters = Int((maneuver?.distanceMeters ?? 0).rounded())

                self.k1gSocket.send(
                    K1GPacketCodec.makeHeartbeat0044(
                        seq: self.rollingSeq.next(),
                        ambientTempC: Int(info.temperatureCelsius.rounded()),
                        cellSignal0to255: info.networkSignal == .offline ? 0 : 180,
                        batteryPercent: info.batteryPercent,
                        gpsOn: info.gpsAccuracyMeters != nil,
                        isCharging: info.isBatteryCharging,
                        signalPresent: info.networkSignal != .offline,
                        navDistanceMeters: distMeters
                    )
                )
                self.k1gSocket.send(
                    K1GPacketCodec.makeMetadata0030(
                        seq: self.rollingSeq.next(),
                        cellSignal0to255: info.networkSignal == .offline ? 0 : 180,
                        navDistanceMeters: distMeters
                    )
                )

                if let maneuver {
                    self.k1gSocket.send(K1GPacketCodec.makeActiveNav(maneuver: maneuver, seq: self.rollingSeq.next(), projectionOn: true))
                } else {
                    self.k1gSocket.send(
                        K1GPacketCodec.makeRouteCard(
                            title: "",
                            projectionOn: true,
                            seq: self.rollingSeq.next(),
                            includeHudFields: false,
                            includeManeuverPlaceholders: false
                        )
                    )
                }

                if let media = self.mediaProvider?(), media != self.lastSentMedia {
                    self.lastSentMedia = media
                    for pkt in K1GPacketCodec.makeNowPlayingPackets(media: media, seq: self.rollingSeq) {
                        self.k1gSocket.send(pkt)
                    }
                }

                if let call = self.callStateProvider?(), call != self.lastSentCallState {
                    self.lastSentCallState = call
                    for pkt in K1GPacketCodec.makeCallStatePackets(callState: call, seq: self.rollingSeq) {
                        self.k1gSocket.send(pkt)
                    }
                }
            }
        }
    }

    // MARK: Encoder -> RFC 6184 RTP -> PROJ_FRAME Pipeline

    private func configureEncoderCallback() {
        let packetizer = rtpPacketizer
        let transport = rtpTransport
        let socket = k1gSocket
        let seqGen = rollingSeq
        let lock = metricsLock

        h264Encoder.onEncodedFrame = { [weak self] result in
            var datagrams: [TripperRTPDatagram] = []
            datagrams.reserveCapacity(result.nals.count * 2)

            for (index, nal) in result.nals.enumerated() {
                let isLastNAL = (index == result.nals.count - 1)
                let packets = packetizer.packetize(
                    nal: nal,
                    timestamp90kHz: result.pts90kHz,
                    markerOnLast: isLastNAL
                )
                datagrams.append(contentsOf: packets)
            }

            transport.sendBatch(datagrams)
            // Notify Tripper Dash that a new rendered bitmap landed on UDP :5000.
            socket.send(K1GPacketCodec.makeProjectionFrame(seq: seqGen.next()))

            guard let self else { return }
            lock.lock()
            self.rawEncodedFrames += 1
            self.rawRTPPackets += datagrams.count
            if result.isKeyframe { self.rawKeyframes += 1 }
            self.rawBytesThisWindow += result.totalBytes
            lock.unlock()
        }
    }

    // MARK: Inbound K1G Packet Handling (Auth + 09 00 Switchgear Buttons)

    private func handleIncomingK1GDatagram(_ data: Data) {
        lastDashRxAt = Date()
        metricsLock.lock()
        rawRxCount += 1
        metricsLock.unlock()

        let segments = K1GPacketCodec.decode(data)
        guard !segments.isEmpty else { return }

        for seg in segments {
            if seg.type == K1GConstants.SegType.auth.rawValue {
                switch seg.sub {
                case K1GConstants.AuthSub.modulus.rawValue where seg.payload.count == K1GConstants.rsaCiphertextLength:
                    pendingModulus = seg.payload
                case K1GConstants.AuthSub.exponent.rawValue where !seg.payload.isEmpty:
                    pendingExponent = seg.payload
                case K1GConstants.AuthSub.status.rawValue where seg.payload == Data([0x01]):
                    receivedAuthOK = true
                default:
                    break
                }
            } else if seg.type == K1GConstants.SegType.button.rawValue && seg.sub == 0x00,
                      let code = seg.payload.last {
                handleIncomingButtonCode(code, sendWireAck: true)
            }
        }
    }

    private func handleIncomingButtonCode(_ code: UInt8, sendWireAck: Bool) {
        if sendWireAck {
            // Always ACK every 09 00 trailing byte immediately so firmware keeps emitting events.
            k1gSocket.send(K1GPacketCodec.makeButtonAck(code: code, seq: rollingSeq.next()))
        }

        let now = Date()
        if let lastTime = lastButtonTimeByCode[code], now.timeIntervalSince(lastTime) < K1GConstants.buttonDebounceSec {
            return
        }
        lastButtonTimeByCode[code] = now

        guard let button = K1GConstants.DashButtonCode(rawValue: code) else { return }
        metrics.lastButtonLabel = button.label

        switch button {
        case .right:
            onBikeButtonCommand?(.zoomIn)
        case .left:
            onBikeButtonCommand?(.zoomOut)
        case .down:
            onBikeButtonCommand?(.down)
        case .click:
            onBikeButtonCommand?(.confirm)
        case .exitNav:
            onBikeButtonCommand?(.back)
        case .playPause, .nextTrack, .prevTrack, .volumeUp, .volumeDown, .removeWaypoint:
            onBikeMediaButton?(button)
        }
    }

    private func publishMetricsSnapshot() {
        metricsLock.lock()
        let frames = rawEncodedFrames
        let packets = rawRTPPackets
        let keys = rawKeyframes
        let bytesPerSec = rawBytesThisWindow
        rawBytesThisWindow = 0
        let rx = rawRxCount
        metricsLock.unlock()

        metrics.encodedFrames = frames
        metrics.rtpPacketsSent = packets
        metrics.keyframesSent = keys
        metrics.estimatedKbps = (bytesPerSec * 8) / 1000
        metrics.rxPacketsFromDash = rx
    }

    private func resetCounters() {
        metricsLock.lock()
        rawEncodedFrames = 0
        rawRTPPackets = 0
        rawKeyframes = 0
        rawBytesThisWindow = 0
        rawRxCount = 0
        metricsLock.unlock()
        metrics = TripperStreamMetrics()
    }

    private func waitUntil(timeout: TimeInterval, condition: @escaping @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !Task.isCancelled && Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 80_000_000)
        }
        return condition()
    }

    private static func fallbackFrameData(isDemo: Bool) -> TripperCockpitFrameData {
        TripperCockpitFrameData(
            speedKmh: 0,
            rpm: 1250,
            gear: 0,
            coolantC: 84,
            voltageV: 14.1,
            frontPSI: 32.0,
            rearPSI: 36.0,
            hasTireAlert: false,
            maneuverInstruction: "WayFindr Ready",
            maneuverDistanceMeters: 0,
            etaSeconds: 0,
            bearingDegrees: 0,
            routePoints: [],
            riderLat: 18.9902,
            riderLon: 73.1277,
            nowPlayingTitle: "",
            batteryPercent: 85,
            isDemoMode: isDemo
        )
    }
}

// MARK: - 12. Isolated Live Tripper Status Chip & Setup Sheet

/// Lightweight leaf chip so `WayFindrCockpitRootView` never re-renders on 1 Hz Tripper telemetry updates.
public struct WayFindrLiveTripperChip: View {
    @ObservedObject public var tripperDash: TripperDashSessionCoordinator
    public let reduceShaders: Bool

    public init(tripperDash: TripperDashSessionCoordinator, reduceShaders: Bool = false) {
        self.tripperDash = tripperDash
        self.reduceShaders = reduceShaders
    }

    public var body: some View {
        if tripperDash.phase.isProjecting {
            HStack(spacing: 4) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(WayFindrDesignTokens.Colors.nominalGreen)
                Text("\(tripperDash.phase.badgeTitle) • \(tripperDash.metrics.activeFPS) FPS")
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(WayFindrDesignTokens.Colors.nominalGreen)
            }
            .padding(.horizontal, WayFindrDesignTokens.Spacing.sm)
            .padding(.vertical, WayFindrDesignTokens.Spacing.xs)
            .background(Color.black.opacity(0.42), in: Capsule())
            .wayFindrLiquidGlass(in: Capsule(), interactive: false, reduceShaders: reduceShaders)
            .overlay(Capsule().strokeBorder(WayFindrDesignTokens.Colors.nominalGreen.opacity(0.75), lineWidth: 1))
        }
    }
}

public struct WayFindrTripperDashSheet: View {
    @ObservedObject public var tripperDash: TripperDashSessionCoordinator
    @ObservedObject public var wifiJoiner: TripperWiFiJoiner
    public let obdTransportKind: OBDTransportKind
    public let isMotionLocked: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var wifiPassphrase: String = "12345678"

    public init(
        tripperDash: TripperDashSessionCoordinator,
        obdTransportKind: OBDTransportKind,
        isMotionLocked: Bool
    ) {
        self.tripperDash = tripperDash
        self.wifiJoiner = tripperDash.wifiJoiner
        self.obdTransportKind = obdTransportKind
        self.isMotionLocked = isMotionLocked
    }

    public var body: some View {
        NavigationStack {
            List {
                if isMotionLocked {
                    Section {
                        Label(
                            "Tripper Dash setup is locked while riding (> 5 km/h). Physical handlebar buttons remain active.",
                            systemImage: "lock.fill"
                        )
                        .foregroundStyle(WayFindrDesignTokens.Colors.warningAmber)
                    }
                }

                if obdTransportKind == .wifiTCP {
                    Section {
                        Label(
                            "OBD-II is set to Wi-Fi TCP. Switch OBD-II to BLE 4.0/5.0 GATT so iPhone Wi-Fi stays free for the motorcycle's RE_* Tripper Dash AP.",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(WayFindrDesignTokens.Colors.warningAmber)
                    }
                }

                Section("K1G Tripper Dash Connection (192.168.1.1)") {
                    HStack {
                        Label(tripperDash.phase.badgeTitle, systemImage: tripperDash.phase.isProjecting ? "checkmark.circle.fill" : "antenna.radiowaves.left.and.right")
                            .font(.headline)
                            .foregroundStyle(tripperDash.phase.isProjecting ? WayFindrDesignTokens.Colors.nominalGreen : WayFindrDesignTokens.Colors.telemetryAccent)
                        Spacer()
                        Text(wifiJoiner.isOnTripperSubnet ? "192.168.1.x Ready" : "Join RE_* Wi-Fi")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(wifiJoiner.isOnTripperSubnet ? WayFindrDesignTokens.Colors.nominalGreen : .secondary)
                    }

                    Text(tripperDash.phase.statusDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack {
                        Text("Bike SSID")
                        Spacer()
                        TextField("RE_HIMALAYAN", text: $tripperDash.configuredSSID)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    .disabled(isMotionLocked)

                    HStack {
                        Text("Wi-Fi Pass")
                        Spacer()
                        SecureField("12345678", text: $wifiPassphrase)
                            .multilineTextAlignment(.trailing)
                    }
                    .disabled(isMotionLocked)

                    Toggle("Auto-Reconnect on Silent Link", isOn: $tripperDash.autoReconnectEnabled)
                        .disabled(isMotionLocked)

                    HStack(spacing: 12) {
                        Button {
                            if tripperDash.phase == .streaming {
                                tripperDash.disconnect()
                            } else {
                                tripperDash.connectToPhysicalDash()
                            }
                        } label: {
                            Label(
                                tripperDash.phase == .streaming ? "Disconnect TFT" : "Connect Tripper Dash",
                                systemImage: tripperDash.phase == .streaming ? "stop.circle.fill" : "play.circle.fill"
                            )
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isMotionLocked && tripperDash.phase != .streaming)

                        Button("Join RE_*") {
                            Task {
                                await wifiJoiner.requestJoin(ssidPrefix: tripperDash.configuredSSID, passphrase: wifiPassphrase)
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(isMotionLocked)
                    }

                    if let notice = wifiJoiner.lastJoinNotice {
                        Text(notice)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("526×300 VideoToolbox H.264 + RFC 6184 RTP") {
                    Button {
                        if tripperDash.phase == .demoLoopback {
                            tripperDash.disconnect()
                        } else {
                            tripperDash.startDemoLoopback()
                        }
                    } label: {
                        Label(
                            tripperDash.phase == .demoLoopback ? "Stop H.264 Loopback Demo" : "Test 526×300 H.264 RTP Loopback (Indoors / Appetize)",
                            systemImage: tripperDash.phase == .demoLoopback ? "stop.fill" : "film.stack"
                        )
                    }

                    LabeledContent("Encoded Frames", value: "\(tripperDash.metrics.encodedFrames)")
                    LabeledContent("RTP Packets (PT 96)", value: "\(tripperDash.metrics.rtpPacketsSent)")
                    LabeledContent("IDR Keyframes (1s GOP)", value: "\(tripperDash.metrics.keyframesSent)")
                    LabeledContent("Live Bitrate", value: "\(tripperDash.metrics.estimatedKbps) kbps @ \(tripperDash.metrics.activeFPS) FPS")
                    LabeledContent("K1G RX Packets (:2002)", value: "\(tripperDash.metrics.rxPacketsFromDash)")
                    if let lastBtn = tripperDash.metrics.lastButtonLabel {
                        LabeledContent("Last Bike Switchgear", value: lastBtn)
                    }
                }

                Section("Simulate Physical Motorcycle Joystick (09 00)") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach([
                                K1GConstants.DashButtonCode.left,
                                .right,
                                .down,
                                .click,
                                .playPause,
                                .nextTrack,
                                .exitNav
                            ]) { btn in
                                Button(btn.label) {
                                    tripperDash.simulatePhysicalButton(btn)
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                }

                Section("Protocol & Sideloading Notes") {
                    Text("• Unicast POSIX UDP (:2002 ↔ 192.168.1.1:2000) works on free iloader sideloads with zero multicast entitlement.\n• Join RE_* (password 12345678) in iOS Settings → Wi-Fi, then tap Connect Tripper Dash.\n• Credits: 1857rebels/WayFindr (MIT), kolaCZek/better-dash (Apache-2.0), Martin Kolaci @kolaCZek / TripperDashPlusPlus (PolyForm Noncommercial 1.0.0).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Royal Enfield Tripper TFT")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
