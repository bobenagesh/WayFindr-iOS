import Foundation

public extension OBDManager {
    func startRecording(sampleIntervalMs: UInt64 = 100) {
        guard !isRecording else { return }

        do {
            csvLogger = try TelemetryCSVLogger()
            lastExportURL = nil
            isRecording = true

            loggingTask?.cancel()
            loggingTask = Task { [weak self] in
                guard let self else { return }
                while !Task.isCancelled && self.isRecording {
                    self.csvLogger?.append(self.telemetry, performance: self.performance)
                    try? await Task.sleep(nanoseconds: sampleIntervalMs * 1_000_000)
                }
            }
        } catch {
            print("Failed to start CSV logger: \(error)")
        }
    }

    func stopRecording() {
        guard isRecording else { return }

        loggingTask?.cancel()
        loggingTask = nil
        isRecording = false

        if let url = csvLogger?.finish() {
            lastExportURL = url
        }
        csvLogger = nil
    }
}
