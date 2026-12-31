import Foundation

public final class TelemetryCSVLogger {
    private let fileURL: URL
    private let fileHandle: FileHandle
    private let startTime: Date
    private let isoFormatter: ISO8601DateFormatter

    private var buffer: [String] = []
    private let flushThreshold = 20 // Flush every ~2 seconds at 10 Hz
    private var isClosed = false

    public init() throws {
        let docsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

        let nameFormatter = DateFormatter()
        nameFormatter.locale = Locale(identifier: "en_US_POSIX")
        nameFormatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let shortID = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(6)).lowercased()
        self.fileURL = DashAuditLogger.uniqueFileURL(
            in: docsDir,
            prefix: "Himalayan450_Ride",
            ext: "csv",
            timestamp: nameFormatter.string(from: Date()),
            shortID: shortID
        )

        let header = [
            "timestamp_iso", "elapsed_sec", "rpm", "speed_kmh", "gear",
            "throttle_pct", "grip_pct", "ignition_deg", "load_pct", "map_kpa",
            "stft_pct", "ltft_pct", "o2_s1_v", "lambda", "afr",
            "coolant_c", "iat_c", "baro_kpa", "battery_v", "lean_deg", "lateral_g"
        ].joined(separator: ",") + "\n"

        try header.write(to: fileURL, atomically: true, encoding: .utf8)

        self.fileHandle = try FileHandle(forWritingTo: fileURL)
        try self.fileHandle.seekToEnd()

        self.startTime = Date()
        self.isoFormatter = ISO8601DateFormatter()
        self.isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }

    public func append(_ d: TelemetryData, performance p: PerformanceMetrics) {
        let now = Date()
        let row = [
            isoFormatter.string(from: now),
            String(format: "%.2f", now.timeIntervalSince(startTime)),
            "\(d.rpm)",
            "\(d.speedKmh)",
            d.gear,
            "\(d.throttlePct)",
            "\(d.gripPositionPct)",
            String(format: "%.1f", d.ignitionAdvanceDeg),
            "\(d.engineLoadPct)",
            "\(d.mapKpa)",
            String(format: "%.1f", d.stftPct),
            String(format: "%.1f", d.ltftPct),
            String(format: "%.3f", d.o2Sensor1V),
            String(format: "%.3f", d.widebandLambda),
            String(format: "%.2f", d.liveAFR),
            "\(d.coolantTempC)",
            "\(d.intakeAirTempC)",
            "\(d.baroKpa)",
            String(format: "%.2f", d.batteryVoltage),
            String(format: "%.1f", p.leanAngleDeg),
            String(format: "%.2f", p.lateralG)
        ].joined(separator: ",") + "\n"

        buffer.append(row)
        if buffer.count >= flushThreshold {
            flush()
        }
    }

    deinit {
        if !isClosed {
            flush()
            try? fileHandle.close()
        }
    }

    public func flush() {
        guard !isClosed, !buffer.isEmpty else { return }
        let chunk = buffer.joined()
        buffer.removeAll(keepingCapacity: true)
        if let bytes = chunk.data(using: .utf8) {
            try? fileHandle.write(contentsOf: bytes)
        }
    }

    public func finish() -> URL {
        if !isClosed {
            flush()
            try? fileHandle.close()
            isClosed = true
        }
        return fileURL
    }
}
