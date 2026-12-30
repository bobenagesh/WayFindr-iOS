import Foundation

public final class TelemetryCSVLogger {
    private let fileURL: URL
    private let fileHandle: FileHandle
    private let startTime: Date
    private let isoFormatter: ISO8601DateFormatter

    private var buffer: [String] = []
    private let flushThreshold = 20 // Flush to disk every ~2 seconds at 10 Hz

    public init() throws {
        let docsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

        let nameFormatter = DateFormatter()
        nameFormatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let fileName = "Himalayan450_Ride_\(nameFormatter.string(from: Date())).csv"
        self.fileURL = docsDir.appendingPathComponent(fileName)

        let header = "timestamp_iso,elapsed_sec,rpm,speed_kmh,gear,throttle_pct,coolant_c,battery_v\n"
        try header.write(to: fileURL, atomically: true, encoding: .utf8)

        self.fileHandle = try FileHandle(forWritingTo: fileURL)
        try self.fileHandle.seekToEnd()

        self.startTime = Date()
        self.isoFormatter = ISO8601DateFormatter()
        self.isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }

    public func append(_ data: TelemetryData) {
        let now = Date()
        let timestamp = isoFormatter.string(from: now)
        let elapsed = String(format: "%.2f", now.timeIntervalSince(startTime))
        let voltage = String(format: "%.2f", data.batteryVoltage)

        let row = "\(timestamp),\(elapsed),\(data.rpm),\(data.speedKmh),\(data.gear),\(data.throttlePct),\(data.coolantTempC),\(voltage)\n"
        buffer.append(row)

        if buffer.count >= flushThreshold {
            flush()
        }
    }

    public func flush() {
        guard !buffer.isEmpty else { return }
        let chunk = buffer.joined()
        buffer.removeAll(keepingCapacity: true)
        if let bytes = chunk.data(using: .utf8) {
            try? fileHandle.write(contentsOf: bytes)
        }
    }

    public func finish() -> URL {
        flush()
        try? fileHandle.close()
        return fileURL
    }
}
