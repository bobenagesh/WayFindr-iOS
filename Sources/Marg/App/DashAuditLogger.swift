//
//  DashAuditLogger.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Thread-safe "[DASH-AUDIT] HH:mm:ss.SSS [TAG] message" diagnostic logger.
//  Writes to both Xcode console (OSLog) and Documents/DashAudit.log (10 MB cap,
//  FileProtectionType.completeUntilFirstUserAuthentication, automatic flush on
//  backgrounding, and full non-truncated uppercase hex formatting).
//

import Foundation
import OSLog
import UIKit

public final class DashAuditLogger: @unchecked Sendable {
    public static let shared = DashAuditLogger()

    private let lock = NSLock()
    private let osLogger = Logger(subsystem: "com.marg.ios", category: "DashAudit")
    private let maxFileBytes: UInt64 = 10 * 1024 * 1024 // 10 MB cap
    private let logURL: URL
    private let prevLogURL: URL
    private var fileHandle: FileHandle?
    private var pendingLines: [String] = []
    private let flushThreshold = 16
    nonisolated(unsafe) private var lifecycleObservers: [NSObjectProtocol] = []

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.logURL = docs.appendingPathComponent("DashAudit.log")
        self.prevLogURL = docs.appendingPathComponent("DashAudit.prev.log")

        let resignObs = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.flush()
        }
        let bgObs = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.flush()
        }
        self.lifecycleObservers = [resignObs, bgObs]
    }

    deinit {
        for obs in lifecycleObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        flush()
        lock.lock()
        try? fileHandle?.close()
        fileHandle = nil
        lock.unlock()
    }

    /// Formats the full Data buffer as non-truncated uppercase space-separated hex bytes.
    public static func hex(_ data: Data) -> String {
        guard !data.isEmpty else { return "<empty>" }
        let hexDigits: [UInt8] = Array("0123456789ABCDEF".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(data.count * 3)
        for (i, byte) in data.enumerated() {
            if i > 0 { out.append(0x20) } // space
            out.append(hexDigits[Int(byte >> 4)])
            out.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    public func log(_ tag: String, _ message: String) {
        let ts = Self.timestampString()
        let line = "[DASH-AUDIT] \(ts) [\(tag)] \(message)"
        osLogger.info("\(line, privacy: .public)")

        lock.lock()
        pendingLines.append(line + "\n")
        if pendingLines.count >= flushThreshold {
            flushLocked()
        }
        lock.unlock()
    }

    public func flush() {
        lock.lock()
        flushLocked()
        lock.unlock()
    }

    /// Creates a shareable snapshot copy in `tmp/` so Files/AirDrop never races the live handle.
    public func createShareableSnapshotCopy() -> URL? {
        flush()
        let tmpCopy = FileManager.default.temporaryDirectory
            .appendingPathComponent("DashAudit-snapshot.log")
        lock.lock()
        defer { lock.unlock() }
        do {
            if FileManager.default.fileExists(atPath: tmpCopy.path) {
                try FileManager.default.removeItem(at: tmpCopy)
            }
            guard FileManager.default.fileExists(atPath: logURL.path) else { return nil }
            try FileManager.default.copyItem(at: logURL, to: tmpCopy)
            return tmpCopy
        } catch {
            return nil
        }
    }

    private func flushLocked() {
        guard !pendingLines.isEmpty else { return }
        let chunk = pendingLines.joined()
        pendingLines.removeAll(keepingCapacity: true)
        guard let bytes = chunk.data(using: .utf8) else { return }

        ensureFileHandleLocked()
        if let fh = fileHandle {
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: bytes)
            rotateIfNeededLocked()
        }
    }

    private func ensureFileHandleLocked() {
        if fileHandle != nil { return }
        let fm = FileManager.default
        if !fm.fileExists(atPath: logURL.path) {
            fm.createFile(
                atPath: logURL.path,
                contents: nil,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
            )
        } else {
            try? fm.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: logURL.path
            )
        }
        fileHandle = try? FileHandle(forWritingTo: logURL)
        _ = try? fileHandle?.seekToEnd()
    }

    private func rotateIfNeededLocked() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: logURL.path),
              let size = attrs[.size] as? UInt64,
              size >= maxFileBytes else {
            return
        }
        try? fileHandle?.close()
        fileHandle = nil
        let fm = FileManager.default
        try? fm.removeItem(at: prevLogURL)
        try? fm.moveItem(at: logURL, to: prevLogURL)
    }

    private static func timestampString(now: Date = Date()) -> String {
        let cal = Calendar.current
        let c = cal.dateComponents([.hour, .minute, .second, .nanosecond], from: now)
        let ms = (c.nanosecond ?? 0) / 1_000_000
        return String(format: "%02d:%02d:%02d.%03d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0, ms)
    }
}
