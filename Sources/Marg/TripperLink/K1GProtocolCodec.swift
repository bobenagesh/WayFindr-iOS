//
//  K1GProtocolCodec.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 3: Royal Enfield K1G Wire Protocol Codec & RSA-1024 / AES-256 Handshake
//  - Exact 9-packet InitialBurst (binary HH:MM:SS clock in p3, verbatim 10-TLV 0044 in p9)
//  - Inbound offset-8 TLV parser + outbound seg_count = count + 1 encoder
//  - Pre-stream decoder allocation (4x Route Card 0x007E -> START_NAV / NAV_CTX / EMPTY_LISTS -> 0.45s warmup)
//  - 1 Hz Heartbeat (0044 + 0030), Active Nav HUD, Now-Playing (album/title/artist), Call State & 06 80 ACKs
//  - Zero-regex 7-bit ICU Latin-ASCII dash font sanitizer
//
//  Protocol & Research Attributions (Personal / Noncommercial Use):
//  - 1857rebels/WayFindr (MIT License)
//  - kolaCZek/better-dash (Apache License 2.0)
//  - Required Notice: Copyright 2026 Martin Kolaci (@kolaCZek), TripperDashPlusPlus
//    (PolyForm Noncommercial License 1.0.0 — https://polyformproject.org/licenses/noncommercial/1.0.0)
//

import Foundation
import Security

// MARK: - 1. 7-Bit Dash Font Sanitizer (Zero-Regex Hot Path)

public extension String {
    var k1gDashASCII: String {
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

// MARK: - 2. K1G Constants & Wire Segment

public enum K1GConstants {
    public static let dashIPv4: String = "192.168.1.1"
    public static let defaultWiFiPassphrase: String = "12345678"
    public static let defaultSSIDPrefix: String = "RE_MCM5_"
    public static let fallbackSSIDPrefix: String = "RE_"

    public static let txPort: UInt16 = 2000
    public static let rxPort: UInt16 = 2002
    public static let rtpPort: UInt16 = 5000
    public static let videoPort: UInt16 = rtpPort

    public static let frameWidth: Int = 526
    public static let frameHeight: Int = 300
    public static let videoWidth: Int = frameWidth
    public static let videoHeight: Int = frameHeight
    public static let activeFPS: Int = 4
    public static let staticFPS: Int = 2
    public static let defaultBitrateBps: Int = 384_000
    public static let rtpPayloadType: UInt8 = 96
    public static let rtpClockRateHz: UInt32 = 90_000
    public static let maxRTPPayloadBytes: Int = 1200

    public static let icHeaderMarker: [UInt8] = [0x02, 0x01, 0x00, 0x05]
    public static let magic: [UInt8] = [0x4B, 0x31, 0x47, 0x20] // "K1G "

    public static let aesKeyLength: Int = 32
    public static let rsaCiphertextLength: Int = 128

    public static let burstInterPacketDelayNs: UInt64 = 20_000_000
    public static let handshakeStepTimeoutSec: TimeInterval = 5.0
    public static let bootRaceMaxAttempts: Int = 8
    public static let bootRaceRetryDelaySec: TimeInterval = 2.0
    public static let routeCardBurstCount: Int = 4
    public static let routeCardBurstGapSec: TimeInterval = 0.35
    public static let postZ2WarmupSec: TimeInterval = 0.45
    public static let heartbeatIntervalSec: TimeInterval = 1.0
    public static let rxSilenceTimeoutSec: TimeInterval = 20.0
    public static let buttonDebounceSec: TimeInterval = 0.30

    public enum SegType: UInt8, Sendable {
        case navInfo   = 0x05
        case status    = 0x06
        case auth      = 0x07
        case session   = 0x08
        case button    = 0x09
        case telemetry = 0x0B // Inbound vehicle telemetry sub-tags when emitted by dash firmware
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

// MARK: - 3. K1G Packet Codec

public enum K1GPacketCodec {
    private static let outboundHeaderPrefix = Data(K1GConstants.icHeaderMarker + K1GConstants.magic)

    public static func encode(segments: [K1GSegment], seq: UInt8) -> Data {
        let capacity = 17 + segments.reduce(0) { $0 + 4 + $1.payload.count }
        var body = Data(capacity: capacity)

        body.append(contentsOf: [0x00, 0x00])
        body.append(contentsOf: u16BE(UInt16(segments.count + 1)))
        body.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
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

    /// Decodes inbound Tripper Dash packets on UDP `:2002` (segments start at offset `8`;
    /// falls back to offset `17` if outbound marker + `"K1G "` magic is present).
    public static func decode(_ data: Data) -> [K1GSegment] {
        guard data.count >= 8 else { return [] }
        let outerLen = Int(readU16BE(data, at: 0))
        let segCount = Int(readU16BE(data, at: 2))
        let limit = (outerLen > 0 && outerLen <= data.count) ? outerLen : data.count

        var offset = 8
        if limit >= 17 {
            let start = data.index(data.startIndex, offsetBy: 8)
            let end = data.index(data.startIndex, offsetBy: 16)
            if data[start..<end] == outboundHeaderPrefix {
                offset = 17
            }
        }

        var out: [K1GSegment] = []
        let maxSegs = max(segCount, 64)
        while offset + 4 <= limit && out.count < maxSegs {
            let type = data[data.index(data.startIndex, offsetBy: offset)]
            let sub = data[data.index(data.startIndex, offsetBy: offset + 1)]
            let len = Int(readU16BE(data, at: offset + 2))
            offset += 4
            let end = min(offset + len, limit)
            let sIdx = data.index(data.startIndex, offsetBy: offset)
            let eIdx = data.index(data.startIndex, offsetBy: end)
            out.append(K1GSegment(type: type, sub: sub, payload: Data(data[sIdx..<eIdx])))
            offset = end
        }
        return out
    }

    public static func makeRequestPubkey(seq: UInt8) -> Data {
        encode(
            segments: [K1GSegment(type: .session, sub: K1GConstants.SessionSub.requestPubkey.rawValue, payload: Data([0x01]))],
            seq: seq
        )
    }

    public static func makeSessionKey(ciphertext: Data, seq: UInt8) -> Data {
        precondition(ciphertext.count == K1GConstants.rsaCiphertextLength)
        return encode(
            segments: [K1GSegment(type: .session, sub: K1GConstants.SessionSub.sessionKey.rawValue, payload: ciphertext)],
            seq: seq
        )
    }

    public static func makeHostnameAnnounce(hostname: String) -> Data {
        let safe = hostname.k1gDashASCII
        let raw = Array((safe.isEmpty ? "Saarathi-iPhone" : safe).utf8.prefix(120))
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

    public static func makeSetClockPacket3(now: Date = Date(), calendar: Calendar = .current) -> Data {
        let h = UInt8(calendar.component(.hour, from: now) & 0xFF)
        let m = UInt8(calendar.component(.minute, from: now) & 0xFF)
        let s = UInt8(calendar.component(.second, from: now) & 0xFF)
        var body = Data(capacity: 24)
        body.append(contentsOf: [0x00, 0x18, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00])
        body.append(contentsOf: K1GConstants.icHeaderMarker)
        body.append(contentsOf: K1GConstants.magic)
        body.append(0x02)
        body.append(contentsOf: [0x06, 0x06, 0x00, 0x03, h, m, s])
        return body
    }

    public static func buildInitialGreetingBurst(hostname: String, seq: K1GRollingSequence) -> [Data] {
        [
            makeRequestPubkey(seq: seq.next()),
            makeHostnameAnnounce(hostname: hostname),
            makeSetClockPacket3(now: Date()),
            hexToData("0016000200000000020100054b314720030557000155"),
            hexToData("0016000200000000020100054b3147200405560001aa"),
            hexToData("0016000200000000020100054b3147200506050001aa"),
            hexToData("0016000200000000020100054b3147200605170001aa"),
            hexToData("001d000200000000020100054b314720080a020008aa55000000000000"),
            hexToData(
                "0044000a00000000020100054b3147200906080001ff060300015506040001a2" +
                "060f0001aa0601000101054c000113052d00020000051b0001190521000132054d000132"
            )
        ]
    }

    public static func makeRouteCard(
        title: String,
        projectionOn: Bool,
        seq: UInt8,
        includeHudFields: Bool = true,
        includeManeuverPlaceholders: Bool = true
    ) -> Data {
        var body = Data()
        body.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
        body.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
        body.append(contentsOf: K1GConstants.icHeaderMarker)
        body.append(contentsOf: K1GConstants.magic)
        body.append(seq)

        var segsCount = 0
        if includeHudFields {
            var titleBytes = Array(title.k1gDashASCII.utf8.prefix(60))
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

        let wireCount = UInt16(segsCount + 1)
        body[2] = UInt8((wireCount >> 8) & 0xFF)
        body[3] = UInt8(wireCount & 0xFF)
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

    public static func makeHeartbeat0044(
        seq: UInt8,
        ambientTempC: Int = 24,
        cellSignal0to255: Int = 180,
        batteryPercent: Int = 85,
        gpsOn: Bool = true,
        isCharging: Bool = false,
        signalPresent: Bool = true,
        navDistanceMeters: Int = 0
    ) -> Data {
        var body = Data(capacity: 64)
        body.append(contentsOf: [0x00, 0x00, 0x00, 0x0A, 0x00, 0x00, 0x00, 0x00])
        body.append(contentsOf: K1GConstants.icHeaderMarker)
        body.append(contentsOf: K1GConstants.magic)
        body.append(seq)

        let batt = max(0, min(100, batteryPercent))
        let temp = max(-40, min(215, ambientTempC))
        let dist = max(0, min(65_535, navDistanceMeters))

        body.append(contentsOf: [0x06, 0x08, 0x00, 0x01, UInt8(max(0, min(255, cellSignal0to255)))])
        body.append(contentsOf: [0x06, 0x10, 0x00, 0x01, UInt8((temp + 40) & 0xFF)])
        body.append(contentsOf: [0x06, 0x03, 0x00, 0x01, gpsOn ? 0x55 : 0xAA])
        body.append(contentsOf: [0x06, 0x04, 0x00, 0x01, UInt8((batt + 100) & 0xFF)])
        body.append(contentsOf: [0x06, 0x0F, 0x00, 0x01, isCharging ? 0x55 : 0xAA])
        body.append(contentsOf: [0x06, 0x01, 0x00, 0x01, signalPresent ? 0x01 : 0x00])
        body.append(contentsOf: [0x05, 0x4C, 0x00, 0x01, 0x14])
        body.append(contentsOf: [0x05, 0x2D, 0x00, 0x02, UInt8((dist >> 8) & 0xFF), UInt8(dist & 0xFF)])
        body.append(contentsOf: [0x05, 0x1B, 0x00, 0x01, 0x14])

        patchOuterLength(&body)
        return body
    }

    public static func makeMetadata0030(seq: UInt8, cellSignal0to255: Int = 180, navDistanceMeters: Int = 0) -> Data {
        var body = Data(capacity: 48)
        // 4 segments + 1 wire count offset = 0x0005
        body.append(contentsOf: [0x00, 0x00, 0x00, 0x05, 0x00, 0x00, 0x00, 0x00])
        body.append(contentsOf: K1GConstants.icHeaderMarker)
        body.append(contentsOf: K1GConstants.magic)
        body.append(seq)

        let dist = max(0, min(65_535, navDistanceMeters))
        body.append(contentsOf: [0x06, 0x08, 0x00, 0x01, UInt8(max(0, min(255, cellSignal0to255)))])
        body.append(contentsOf: [0x05, 0x4C, 0x00, 0x01, 0x14])
        body.append(contentsOf: [0x05, 0x2D, 0x00, 0x02, UInt8((dist >> 8) & 0xFF), UInt8(dist & 0xFF)])
        body.append(contentsOf: [0x05, 0x1B, 0x00, 0x01, 0x14])

        patchOuterLength(&body)
        return body
    }

    /// Forwards active song title, album, and artist (`05 17`, `05 0D`, `05 58`, `05 19`).
    public static func makeNowPlayingPackets(
        title: String,
        album: String,
        artist: String,
        isPlaying: Bool,
        seq: K1GRollingSequence
    ) -> [Data] {
        let safeTitle = String(title.k1gDashASCII.prefix(19))
        let safeAlbum = String(album.k1gDashASCII.prefix(19))
        let safeArtist = String(artist.k1gDashASCII.prefix(19))
        guard !safeTitle.isEmpty else {
            return [encode(segments: [K1GSegment(type: .navInfo, sub: 0x17, payload: Data([0xAA]))], seq: seq.next())]
        }
        var payload = Data(safeAlbum.utf8)
        payload.append(0x00)
        payload.append(contentsOf: safeTitle.utf8)
        payload.append(0x00)
        payload.append(contentsOf: safeArtist.utf8)
        return [
            encode(segments: [K1GSegment(type: .navInfo, sub: 0x17, payload: Data([0x55]))], seq: seq.next()),
            encode(segments: [K1GSegment(type: .navInfo, sub: 0x0D, payload: payload)], seq: seq.next()),
            encode(segments: [K1GSegment(type: .navInfo, sub: 0x58, payload: Data([0xAA]))], seq: seq.next()),
            encode(segments: [K1GSegment(type: .navInfo, sub: 0x19, payload: Data([isPlaying ? 0x55 : 0xAA]))], seq: seq.next())
        ]
    }

    public static func makeCallStatePackets(code: K1GConstants.CallStateCode, seq: K1GRollingSequence) -> [Data] {
        [
            encode(segments: [K1GSegment(type: .navInfo, sub: 0x21, payload: Data([code.rawValue]))], seq: seq.next()),
            encode(segments: [K1GSegment(type: .navInfo, sub: 0x4D, payload: Data([0x32]))], seq: seq.next())
        ]
    }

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
            if let b = UInt8(hex[idx..<next], radix: 16) { out.append(b) }
            idx = next
        }
        return out
    }
}

// MARK: - 4. RSA-1024 + AES-256 Handshake Crypto

public enum K1GHandshakeError: Error, LocalizedError, Sendable {
    case invalidModulusLength(Int)
    case secKeyCreationFailed
    case randomGenerationFailed(OSStatus)
    case encryptionFailed
    case socketBindFailed(Int32)
    case noReplyFromDash

    public var errorDescription: String? {
        switch self {
        case .invalidModulusLength(let n): return "Tripper Dash RSA modulus length \(n) B (expected 128 B)."
        case .secKeyCreationFailed: return "Failed to construct Tripper Dash RSA-1024 public key."
        case .randomGenerationFailed(let s): return "SecRandomCopyBytes failed (status \(s))."
        case .encryptionFailed: return "RSA PKCS#1 v1.5 encryption of session key failed."
        case .socketBindFailed(let e): return "Unable to bind local UDP port 2002 (errno \(e))."
        case .noReplyFromDash: return "No K1G reply from 192.168.1.1:2002 (check RE_MCM5_* Wi-Fi & ignition)."
        }
    }
}

public enum K1GRSAHandshake {
    public static func makePublicKey(modulus: Data, exponent: Data) throws -> SecKey {
        guard modulus.count == K1GConstants.rsaCiphertextLength else {
            throw K1GHandshakeError.invalidModulusLength(modulus.count)
        }
        let der = encodePKCS1RSAPublicKey(modulus: modulus, exponent: exponent)
        let attrs: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits: 1024
        ]
        var cfError: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(der as CFData, attrs as CFDictionary, &cfError) else {
            throw K1GHandshakeError.secKeyCreationFailed
        }
        return key
    }

    public static func generateAES256Key() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: K1GConstants.aesKeyLength)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else { throw K1GHandshakeError.randomGenerationFailed(status) }
        return Data(bytes)
    }

    public static func encryptSessionKey(ssid: String, aesKey: Data, bikePublicKey: SecKey) throws -> Data {
        var plaintext = Data()
        plaintext.append(contentsOf: ssid.utf8)
        plaintext.append(aesKey)

        var cfError: Unmanaged<CFError>?
        guard let ct = SecKeyCreateEncryptedData(bikePublicKey, .rsaEncryptionPKCS1, plaintext as CFData, &cfError) else {
            throw K1GHandshakeError.encryptionFailed
        }
        return ct as Data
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
        if length < 0x80 { return Data([UInt8(length)]) }
        var octets: [UInt8] = []
        var n = length
        while n > 0 {
            octets.insert(UInt8(n & 0xFF), at: 0)
            n >>= 8
        }
        var out = Data([UInt8(0x80 | octets.count)])
        out.append(contentsOf: octets)
        return out
    }
}
