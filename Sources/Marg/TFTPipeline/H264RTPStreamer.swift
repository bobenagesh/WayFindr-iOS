//
//  H264RTPStreamer.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 5: Hardware VideoToolbox H.264 Baseline Encoder (526x300)
//  + RFC 6184 RTP Packetizer over Unicast UDP :5000.
//
//  Real-Bike K1G Guardrails:
//  - Separate Single-NAL RTP packets for SPS and PPS before every IDR (NEVER STAP-A).
//  - DataRateLimits = [averageBitRate / 8, 1] so VideoToolbox stays inside K1G decoder buffer.
//  - Screen-off EncoderRecovery: transparently rebuilds VTCompressionSession if iOS
//    returns kVTInvalidSessionErr (-12903) or kVTVideoEncoderMalfunctionErr (-12911).
//  - Unicast POSIX BSD UDP socket to 192.168.1.1:5000 (free-sideload safe, no multicast entitlement).
//

import CoreMedia
import CoreVideo
import Darwin
import Foundation
import UIKit
import VideoToolbox

public struct H264StreamStats: Equatable, Sendable {
    public var fps: Double
    public var bitrateKbps: Int
    public var framesEncoded: Int
    public var keyframesEncoded: Int
    public var rtpPacketsSent: Int
    public var udpSendErrors: Int
    public var encoderRecoveries: Int

    public init(
        fps: Double = 0.0,
        bitrateKbps: Int = 0,
        framesEncoded: Int = 0,
        keyframesEncoded: Int = 0,
        rtpPacketsSent: Int = 0,
        udpSendErrors: Int = 0,
        encoderRecoveries: Int = 0
    ) {
        self.fps = fps
        self.bitrateKbps = bitrateKbps
        self.framesEncoded = framesEncoded
        self.keyframesEncoded = keyframesEncoded
        self.rtpPacketsSent = rtpPacketsSent
        self.udpSendErrors = udpSendErrors
        self.encoderRecoveries = encoderRecoveries
    }
}

public final class H264RTPStreamer: @unchecked Sendable {
    public var onStatsUpdated: (@Sendable (H264StreamStats) -> Void)?

    private let encodeQueue = DispatchQueue(label: "com.marg.tft.h264.encode", qos: .userInteractive)
    private var compressionSession: VTCompressionSession?
    private var udpFD: Int32 = -1
    private var destAddr = sockaddr_in()
    private var lastDashIPv4: String = K1GConstants.dashIPv4
    private var lastVideoPort: UInt16 = K1GConstants.videoPort

    private let width: Int32 = Int32(K1GConstants.videoWidth)
    private let height: Int32 = Int32(K1GConstants.videoHeight)
    private let averageBitRate: Int = K1GConstants.defaultBitrateBps // 384 kbps K1G decoder envelope
    private let rtpMTU: Int = 1200
    private let rtpPayloadType: UInt8 = 96
    private let rtpSSRC: UInt32 = 0x53415241 // "SARA"

    private var isRunning: Bool = false
    private var rtpSeq: UInt16 = 0
    private var frameIndex: Int64 = 0
    private var framesEncoded: Int = 0
    private var keyframesEncoded: Int = 0
    private var rtpPacketsSent: Int = 0
    private var udpSendErrors: Int = 0
    private var encoderRecoveries: Int = 0
    private var lastFrameHash: UInt64 = 0

    private var windowStart: CFAbsoluteTime = 0
    private var windowFrames: Int = 0
    private var windowBytes: Int = 0
    private var pendingForceKeyframe: Bool = false
    /// Reusable RTP packet scratch buffer owned exclusively by `encodeQueue` (zero per-packet heap allocations).
    private var rtpPacketBuffer: [UInt8] = [UInt8](repeating: 0, count: 14 + 1200)
    nonisolated(unsafe) private var lifecycleObservers: [NSObjectProtocol] = []

    public init() {
        let bgObs = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.requestImmediateKeyframe()
        }
        let fgObs = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.requestImmediateKeyframe()
        }
        lifecycleObservers = [bgObs, fgObs]
    }

    deinit {
        for obs in lifecycleObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        stop()
    }

    public func requestImmediateKeyframe() {
        encodeQueue.async { [weak self] in
            self?.pendingForceKeyframe = true
        }
    }

    public func start(dashIPv4: String = K1GConstants.dashIPv4, videoPort: UInt16 = K1GConstants.videoPort) {
        encodeQueue.async { [weak self] in
            guard let self else { return }
            self.teardownInternal()
            self.lastDashIPv4 = dashIPv4
            self.lastVideoPort = videoPort
            guard self.openUDPSocket(ip: dashIPv4, port: videoPort) else { return }
            guard self.createCompressionSession() else {
                self.closeUDPSocket()
                return
            }
            self.isRunning = true
            self.windowStart = CFAbsoluteTimeGetCurrent()
            self.windowFrames = 0
            self.windowBytes = 0
            self.frameIndex = 0
        }
    }

    public func stop() {
        encodeQueue.sync { [weak self] in
            self?.teardownInternal()
        }
    }

    public func encode(pixelBuffer: CVPixelBuffer, targetFPS: Int, forceKeyframe: Bool = false) {
        encode(pixelBuffer: pixelBuffer, targetFPS: targetFPS, forceKeyframe: forceKeyframe, frameHash: 0)
    }

    public func encode(pixelBuffer: CVPixelBuffer, targetFPS: Int, forceKeyframe: Bool = false, frameHash: UInt64) {
        encodeQueue.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.lastFrameHash = frameHash
            if self.compressionSession == nil {
                guard self.createCompressionSession() else { return }
            }
            guard let session = self.compressionSession else { return }

            let fps = max(1, targetFPS)
            let pts = CMTime(value: self.frameIndex * Int64(90_000 / fps), timescale: 90_000)
            let duration = CMTime(value: Int64(90_000 / fps), timescale: 90_000)
            self.frameIndex += 1

            var props: [CFString: Any]?
            if forceKeyframe || self.pendingForceKeyframe || (self.frameIndex % 30 == 1) {
                props = [kVTEncodeFrameOptionKey_ForceKeyFrame: true]
                self.pendingForceKeyframe = false
            }

            let status = VTCompressionSessionEncodeFrame(
                session,
                imageBuffer: pixelBuffer,
                presentationTimeStamp: pts,
                duration: duration,
                frameProperties: props as CFDictionary?,
                sourceFrameRefcon: nil,
                infoFlagsOut: nil
            )

            if status != noErr {
                self.encoderRecoveries += 1
                self.destroyCompressionSession()
                if self.createCompressionSession(), let recovered = self.compressionSession {
                    self.pendingForceKeyframe = false
                    let keyProps: [CFString: Any] = [kVTEncodeFrameOptionKey_ForceKeyFrame: true]
                    _ = VTCompressionSessionEncodeFrame(
                        recovered,
                        imageBuffer: pixelBuffer,
                        presentationTimeStamp: pts,
                        duration: duration,
                        frameProperties: keyProps as CFDictionary?,
                        sourceFrameRefcon: nil,
                        infoFlagsOut: nil
                    )
                }
            }
        }
    }

    // MARK: - VideoToolbox Lifecycle

    private func createCompressionSession() -> Bool {
        var session: VTCompressionSession?
        let callback: VTCompressionOutputCallback = { refcon, _, status, _, sampleBuffer in
            guard status == noErr, let refcon, let sampleBuffer else { return }
            let streamer = Unmanaged<H264RTPStreamer>.fromOpaque(refcon).takeUnretainedValue()
            streamer.handleEncodedSampleBuffer(sampleBuffer)
        }

        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: callback,
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &session
        )

        guard status == noErr, let session else { return false }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 30 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: averageBitRate as CFNumber)
        let rateLimits: [Int] = [averageBitRate / 8, 1]
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: rateLimits as CFArray)
        VTCompressionSessionPrepareToEncodeFrames(session)

        compressionSession = session
        return true
    }

    private func destroyCompressionSession() {
        if let session = compressionSession {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
            compressionSession = nil
        }
    }

    private func teardownInternal() {
        isRunning = false
        destroyCompressionSession()
        closeUDPSocket()
    }

    // MARK: - RFC 6184 H.264 RTP Packetizer (Separate SPS / PPS — Never STAP-A)

    private func handleEncodedSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard isRunning, udpFD >= 0 else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let rtpTimestamp: UInt32
        if pts.isValid && pts.timescale > 0 {
            let scaled = CMTimeConvertScale(pts, timescale: 90_000, method: .default)
            rtpTimestamp = UInt32(truncatingIfNeeded: scaled.value)
        } else {
            rtpTimestamp = UInt32(truncatingIfNeeded: frameIndex * 6000)
        }

        // Check if this access unit is a keyframe; if so, emit separate SPS & PPS Single-NAL RTP packets first.
        let isKeyframe = isSampleKeyframe(sampleBuffer)
        if isKeyframe {
            keyframesEncoded += 1
            if let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
                emitParameterSetsSeparately(formatDesc: formatDesc, rtpTimestamp: rtpTimestamp)
            }
        }

        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var totalLen: Int = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLen,
            dataPointerOut: &dataPtr
        ) == kCMBlockBufferNoErr, let basePtr = dataPtr else { return }

        var nalSlices: [UnsafeBufferPointer<UInt8>] = []
        let rawBase = UnsafeRawPointer(basePtr).assumingMemoryBound(to: UInt8.self)
        var offset = 0
        while offset + 4 <= totalLen {
            let nalLen = (Int(rawBase[offset]) << 24)
                | (Int(rawBase[offset + 1]) << 16)
                | (Int(rawBase[offset + 2]) << 8)
                | Int(rawBase[offset + 3])
            offset += 4
            guard nalLen > 0, offset + nalLen <= totalLen else { break }
            nalSlices.append(UnsafeBufferPointer(start: rawBase + offset, count: nalLen))
            offset += nalLen
        }

        for (idx, nal) in nalSlices.enumerated() {
            let isLastNAL = (idx == nalSlices.count - 1)
            sendNALAsRTP(nal, rtpTimestamp: rtpTimestamp, markLastPacket: isLastNAL)
        }

        framesEncoded += 1
        windowFrames += 1
        windowBytes += totalLen
        publishStatsIfNeeded()
    }

    private func isSampleKeyframe(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else {
            return true
        }
        let notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        return !notSync
    }

    private func emitParameterSetsSeparately(formatDesc: CMFormatDescription, rtpTimestamp: UInt32) {
        var paramCount: Int = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            formatDesc,
            parameterSetIndex: 0,
            parameterSetPointerOut: nil,
            parameterSetSizeOut: nil,
            parameterSetCountOut: &paramCount,
            nalUnitHeaderLengthOut: nil
        ) == noErr else { return }

        for i in 0..<paramCount {
            var ptr: UnsafePointer<UInt8>?
            var size: Int = 0
            if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: i,
                parameterSetPointerOut: &ptr,
                parameterSetSizeOut: &size,
                parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: nil
            ) == noErr, let ptr, size > 0 {
                let buf = UnsafeBufferPointer(start: ptr, count: size)
                sendSingleNALPacket(buf, rtpTimestamp: rtpTimestamp, marker: false)
            }
        }
    }

    private func sendNALAsRTP(_ nal: UnsafeBufferPointer<UInt8>, rtpTimestamp: UInt32, markLastPacket: Bool) {
        guard let base = nal.baseAddress, !nal.isEmpty else { return }
        if nal.count <= rtpMTU {
            sendSingleNALPacket(nal, rtpTimestamp: rtpTimestamp, marker: markLastPacket)
            return
        }

        // FU-A Fragmentation (RFC 6184 Section 5.8)
        let nalHeader = base[0]
        let fNri = nalHeader & 0xE0
        let nalType = nalHeader & 0x1F
        let fuIndicator = fNri | 28 // FU-A type = 28

        let payloadMax = rtpMTU - 2
        var offset = 1
        while offset < nal.count {
            let chunkLen = min(payloadMax, nal.count - offset)
            let isFirst = (offset == 1)
            let isLast = (offset + chunkLen >= nal.count)
            var fuHeader = nalType
            if isFirst { fuHeader |= 0x80 }
            if isLast { fuHeader |= 0x40 }

            let packetLen = 14 + chunkLen
            if rtpPacketBuffer.count < packetLen {
                rtpPacketBuffer = [UInt8](repeating: 0, count: packetLen)
            }
            writeRTPHeader(into: &rtpPacketBuffer, marker: isLast && markLastPacket, timestamp: rtpTimestamp)
            rtpPacketBuffer[12] = fuIndicator
            rtpPacketBuffer[13] = fuHeader
            rtpPacketBuffer.withUnsafeMutableBytes { dst in
                if let dstBase = dst.baseAddress {
                    memcpy(dstBase + 14, base + offset, chunkLen)
                }
            }
            sendUDPScratchBuffer(count: packetLen)
            offset += chunkLen
        }
    }

    private func sendSingleNALPacket(_ nal: UnsafeBufferPointer<UInt8>, rtpTimestamp: UInt32, marker: Bool) {
        guard let base = nal.baseAddress, !nal.isEmpty else { return }
        let packetLen = 12 + nal.count
        if rtpPacketBuffer.count < packetLen {
            rtpPacketBuffer = [UInt8](repeating: 0, count: packetLen)
        }
        writeRTPHeader(into: &rtpPacketBuffer, marker: marker, timestamp: rtpTimestamp)
        rtpPacketBuffer.withUnsafeMutableBytes { dst in
            if let dstBase = dst.baseAddress {
                memcpy(dstBase + 12, base, nal.count)
            }
        }
        sendUDPScratchBuffer(count: packetLen)
    }

    private func writeRTPHeader(into buf: inout [UInt8], marker: Bool, timestamp: UInt32) {
        let seq = rtpSeq
        rtpSeq = rtpSeq &+ 1
        buf[0] = 0x80 // Version 2
        buf[1] = (marker ? 0x80 : 0x00) | (rtpPayloadType & 0x7F)
        buf[2] = UInt8((seq >> 8) & 0xFF)
        buf[3] = UInt8(seq & 0xFF)
        buf[4] = UInt8((timestamp >> 24) & 0xFF)
        buf[5] = UInt8((timestamp >> 16) & 0xFF)
        buf[6] = UInt8((timestamp >> 8) & 0xFF)
        buf[7] = UInt8(timestamp & 0xFF)
        buf[8] = UInt8((rtpSSRC >> 24) & 0xFF)
        buf[9] = UInt8((rtpSSRC >> 16) & 0xFF)
        buf[10] = UInt8((rtpSSRC >> 8) & 0xFF)
        buf[11] = UInt8(rtpSSRC & 0xFF)
    }

    private func publishStatsIfNeeded() {
        let now = CFAbsoluteTimeGetCurrent()
        let elapsed = now - windowStart
        guard elapsed >= 1.0 else { return }

        let fps = Double(windowFrames) / elapsed
        let kbps = Int((Double(windowBytes) * 8.0 / elapsed) / 1000.0)
        windowStart = now
        windowFrames = 0
        windowBytes = 0

        let stats = H264StreamStats(
            fps: fps,
            bitrateKbps: kbps,
            framesEncoded: framesEncoded,
            keyframesEncoded: keyframesEncoded,
            rtpPacketsSent: rtpPacketsSent,
            udpSendErrors: udpSendErrors,
            encoderRecoveries: encoderRecoveries
        )
        DashAuditLogger.shared.log(
            "RTP",
            String(
                format: "frames=%d kf=%d fps=%.1f kbps=%d pkts=%d err=%d rec=%d pbHash=0x%016llX",
                framesEncoded, keyframesEncoded, fps, kbps, rtpPacketsSent, udpSendErrors, encoderRecoveries, lastFrameHash
            )
        )
        onStatsUpdated?(stats)
    }

    // MARK: - Unicast POSIX BSD UDP Socket (:5000)

    private func openUDPSocket(ip: String, port: UInt16) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return false }

        var nosig: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))

        // Pin RTP video socket to Wi-Fi (en0) so iOS never routes 192.168.1.1:5000 over Cellular.
        var ifIndex = if_nametoindex("en0")
        if ifIndex > 0 {
            _ = setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &ifIndex, socklen_t(MemoryLayout<UInt32>.size))
        }
        DashAuditLogger.shared.log("UDP", "RTP -> \(ip):\(port) bound=\(ifIndex > 0 ? "en0(\(ifIndex))" : "UNBOUND")")

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else {
            Darwin.close(fd)
            return false
        }

        udpFD = fd
        destAddr = addr
        return true
    }

    private func sendUDPScratchBuffer(count: Int) {
        guard count > 0, count <= rtpPacketBuffer.count else { return }
        if udpFD < 0 {
            guard openUDPSocket(ip: lastDashIPv4, port: lastVideoPort) else { return }
        }
        var addr = destAddr
        let sent: ssize_t = rtpPacketBuffer.withUnsafeBytes { rawBuf in
            withUnsafePointer(to: &addr) { addrPtr in
                addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.sendto(udpFD, rawBuf.baseAddress, count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        if sent < 0 {
            udpSendErrors += 1
            let err = errno
            // Recover transparently if iOS reclaimed the BSD UDP FD across lock/minimize transitions.
            if err == EBADF || err == EPIPE || err == ENOTCONN || err == ENETRESET {
                closeUDPSocket()
                if openUDPSocket(ip: lastDashIPv4, port: lastVideoPort) {
                    pendingForceKeyframe = true
                    var retryAddr = destAddr
                    _ = rtpPacketBuffer.withUnsafeBytes { rawBuf in
                        withUnsafePointer(to: &retryAddr) { addrPtr in
                            addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                                Darwin.sendto(udpFD, rawBuf.baseAddress, count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                    }
                }
            }
            return
        }
        rtpPacketsSent += 1
    }

    private func closeUDPSocket() {
        if udpFD >= 0 {
            Darwin.close(udpFD)
            udpFD = -1
        }
    }
}
