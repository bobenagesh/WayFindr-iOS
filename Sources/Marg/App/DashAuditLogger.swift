//
//  DashAuditLogger.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Integral, always-on, non-overwriting per-ride audit logger under Documents/RideLogs/.
//  - Unique timestamped filename with shortID + collision suffixes (-01, -02, ...).
//  - FileProtectionType.completeUntilFirstUserAuthentication, 5s periodic flush,
//    background/terminate flush, ~200 MB free-space pause guard (never auto-deletes).
//  - Automatic secret redaction for key=, api_key=, apikey=, access_token=.
//

import Foundation
import UIKit

public struct RideLogFile: Identifiable, Hashable, Sendable {
    public let url: URL
    public let name: String
    public let modifiedAt: Date
    public let byteSize: Int64
    public var id: URL { url }

    public init(url: URL, name: String, modifiedAt: Date, byteSize: Int64) {
        self.url = url
        self.name = name
        self.modifiedAt = modifiedAt
        self.byteSize = byteSize
    }
}

public final class DashAuditLogger: @unchecked Sendable {
    public static let shared = DashAuditLogger()

    public static let minFreeBytes: Int64 = 200 * 1024 * 1024 // ~200 MB guard
    private static let flushIntervalSeconds: TimeInterval = 5.0

    private let queue = DispatchQueue(label: "com.saarathi.audit.logger", qos: .utility)
    private let stateLock = NSLock()

    private let logsDirectory: URL
    private let fileDateFormatter: DateFormatter
    private let querySecretRegex: NSRegularExpression?
    private let bareSecretRegex: NSRegularExpression?

    // Queue-isolated I/O state
    private var activeFileURL: URL?
    private var fileHandle: FileHandle?
    private var flushTimer: DispatchSourceTimer?
    private var didWarnLowStorage = false
    private var isStarted = false
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    // Thread-safe observable status
    private var _isPausedLowStorage = false
    public var isPausedLowStorage: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isPausedLowStorage
    }

    private var _activeLogName: String = ""
    public var activeLogName: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _activeLogName
    }

    private init() {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        self.logsDirectory = docs.appendingPathComponent("RideLogs", isDirectory: true)

        let ff = DateFormatter()
        ff.locale = Locale(identifier: "en_US_POSIX")
        ff.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        self.fileDateFormatter = ff

        self.querySecretRegex = try? NSRegularExpression(
            pattern: "(?i)([?&])(key|api_key|apikey|access_token)=[^&\\s\"']+",
            options: []
        )
        self.bareSecretRegex = try? NSRegularExpression(
            pattern: "(?i)\\b(api_key|apikey|access_token)=[^&\\s\"']+",
            options: []
        )

        registerLifecycleObservers()
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    /// Always-on session startup. Creates a brand-new timestamped file; never overwrites existing logs.
    public func startSession() {
        queue.async { [weak self] in
            guard let self, !self.isStarted else { return }
            self.isStarted = true
            self.openNewLogFileLocked()
            self.startFlushTimerLocked()
        }
    }

    public func log(_ tag: String, _ message: String) {
        let clean = redactSecrets(in: message)
        let timestamp = Self.timestampString()
        let line = "[DASH-AUDIT] \(timestamp) [\(tag)] \(clean)\n"
        #if DEBUG
        print(line, terminator: "")
        #endif

        queue.async { [weak self] in
            guard let self else { return }
            if !self.isStarted {
                self.isStarted = true
                self.openNewLogFileLocked()
                self.startFlushTimerLocked()
            }
            self.writeLineLocked(line)
        }
    }

    public func flush() {
        queue.async { [weak self] in
            try? self?.fileHandle?.synchronize()
        }
    }

    public func redactSecrets(in text: String) -> String {
        var result = text
        if let queryRegex = querySecretRegex {
            let range = NSRange(result.startIndex..., in: result)
            result = queryRegex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "$1$2=REDACTED")
        }
        if let bareRegex = bareSecretRegex {
            let range = NSRange(result.startIndex..., in: result)
            result = bareRegex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "$1=REDACTED")
        }
        return result
    }

    public static func fullHex(_ data: Data) -> String {
        guard !data.isEmpty else { return "<empty>" }
        return data.map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    public static func hex(_ data: Data) -> String {
        fullHex(data)
    }

    /// Pure filename generator tested for collision safety (no overwriting).
    public static func uniqueFileURL(
        in directory: URL,
        prefix: String = "saarathi-ride",
        ext: String = "txt",
        timestamp: String,
        shortID: String,
        exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> URL {
        let baseName = "\(prefix)-\(timestamp)-\(shortID)"
        var candidate = directory.appendingPathComponent("\(baseName).\(ext)")
        var suffix = 1
        while exists(candidate) {
            let suffixText = String(format: "%02d", suffix)
            candidate = directory.appendingPathComponent("\(baseName)-\(suffixText).\(ext)")
            suffix += 1
        }
        return candidate
    }

    public func listRideLogs() -> [RideLogFile] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let urls = try? fm.contentsOfDirectory(
            at: logsDirectory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else {
                return nil
            }
            return RideLogFile(
                url: url,
                name: url.lastPathComponent,
                modifiedAt: values.contentModificationDate ?? Date.distantPast,
                byteSize: Int64(values.fileSize ?? 0)
            )
        }
        .sorted { $0.modifiedAt > $1.modifiedAt }
    }

    /// Manual user-confirmed delete only. Refuses to delete the actively open log file.
    public func deleteRideLog(at url: URL) -> Bool {
        var deleted = false
        queue.sync {
            guard url != activeFileURL else { return }
            if (try? FileManager.default.removeItem(at: url)) != nil {
                deleted = true
            }
        }
        return deleted
    }

    /// Copies a ride log to a temporary snapshot URL safe for UIActivityViewController sharing.
    public func makeShareSnapshotURL(for url: URL) -> URL? {
        flush()
        let fm = FileManager.default
        let copyURL = fm.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
        try? fm.removeItem(at: copyURL)
        return (try? fm.copyItem(at: url, to: copyURL)) != nil ? copyURL : url
    }

    // MARK: - Private (queue-isolated)

    private func openNewLogFileLocked() {
        let fm = FileManager.default
        try? fm.createDirectory(
            at: logsDirectory,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )

        guard hasSufficientDiskSpace() else {
            setPausedLowStorage(true)
            return
        }

        let stamp = fileDateFormatter.string(from: Date())
        let shortID = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let fileURL = Self.uniqueFileURL(in: logsDirectory, timestamp: stamp, shortID: shortID)

        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        let header = "[DASH-AUDIT] === Saarathi Ride Log Start | app=\(version) (\(build)) | file=\(fileURL.lastPathComponent) ===\n"
        let headerData = Data(header.utf8)

        let created = fm.createFile(
            atPath: fileURL.path,
            contents: headerData,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        guard created, let handle = try? FileHandle(forWritingTo: fileURL) else {
            return
        }
        _ = try? handle.seekToEnd()

        activeFileURL = fileURL
        fileHandle = handle
        setPausedLowStorage(false)
        stateLock.lock()
        _activeLogName = fileURL.lastPathComponent
        stateLock.unlock()
    }

    private func writeLineLocked(_ line: String) {
        guard hasSufficientDiskSpace() else {
            if !didWarnLowStorage {
                didWarnLowStorage = true
                setPausedLowStorage(true)
            }
            return
        }

        if fileHandle == nil {
            openNewLogFileLocked()
        }
        guard let handle = fileHandle, let data = line.data(using: .utf8) else { return }
        _ = try? handle.write(contentsOf: data)
    }

    private func startFlushTimerLocked() {
        flushTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.flushIntervalSeconds, repeating: Self.flushIntervalSeconds)
        timer.setEventHandler { [weak self] in
            try? self?.fileHandle?.synchronize()
        }
        timer.resume()
        flushTimer = timer
    }

    private func registerLifecycleObservers() {
        let names: [Notification.Name] = [
            UIApplication.willResignActiveNotification,
            UIApplication.didEnterBackgroundNotification,
            UIApplication.willTerminateNotification
        ]
        for name in names {
            let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.flush()
            }
            observers.append(token)
        }
    }

    private func hasSufficientDiskSpace() -> Bool {
        if let values = try? logsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let available = values.volumeAvailableCapacityForImportantUsage {
            return available >= Self.minFreeBytes
        }
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory()),
           let free = attrs[.systemFreeSize] as? NSNumber {
            return free.int64Value >= Self.minFreeBytes
        }
        return true
    }

    private func setPausedLowStorage(_ value: Bool) {
        stateLock.lock()
        _isPausedLowStorage = value
        stateLock.unlock()
    }

    private static func timestampString(now: Date = Date()) -> String {
        let c = Calendar.current.dateComponents([.hour, .minute, .second, .nanosecond], from: now)
        let ms = (c.nanosecond ?? 0) / 1_000_000
        return String(format: "%02d:%02d:%02d.%03d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0, ms)
    }
}
