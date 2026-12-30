import Foundation

/// Automatically times 0-60 km/h and 0-100 km/h pulls from live OBD-II speed.
@MainActor
public final class AccelerationTimer {
    public init() {}
    private var runStartTime: Date?
    private var hit60 = false
    private var hit100 = false
    private var previousSpeed = 0

    public func process(speedKmh: Int, now: Date = Date(), metrics: inout PerformanceMetrics) {
        defer { previousSpeed = speedKmh }

        // Re-arm automatically whenever bike comes to a complete stop
        if speedKmh == 0 {
            if metrics.accelState != .armed {
                runStartTime = nil
                hit60 = false
                hit100 = false
                metrics.currentRunElapsedSec = 0.0
                metrics.accelState = .armed
            }
            return
        }

        // Launch detected: transitioned from 0 km/h -> moving
        if metrics.accelState == .armed && previousSpeed == 0 && speedKmh >= 1 {
            runStartTime = now
            hit60 = false
            hit100 = false
            metrics.currentRunElapsedSec = 0.0
            metrics.accelState = .running
        }

        guard metrics.accelState == .running, let start = runStartTime else {
            // If app opened while already moving, wait for a stop to arm
            if metrics.accelState == .armed && speedKmh > 0 {
                metrics.accelState = .waitingForStop
            }
            return
        }

        let elapsed = now.timeIntervalSince(start)
        metrics.currentRunElapsedSec = elapsed

        // Record 0-60 km/h split
        if !hit60 && speedKmh >= 60 {
            hit60 = true
            metrics.last0to60Sec = elapsed
            if let best = metrics.best0to60Sec {
                metrics.best0to60Sec = min(best, elapsed)
            } else {
                metrics.best0to60Sec = elapsed
            }
        }

        // Record 0-100 km/h split and complete run
        if !hit100 && speedKmh >= 100 {
            hit100 = true
            metrics.last0to100Sec = elapsed
            if let best = metrics.best0to100Sec {
                metrics.best0to100Sec = min(best, elapsed)
            } else {
                metrics.best0to100Sec = elapsed
            }
            metrics.accelState = .finished
            return
        }

        // Abort run if rider rolls off / times out past 25 seconds
        if elapsed > 25.0 {
            metrics.accelState = .waitingForStop
            runStartTime = nil
        }
    }

    public func resetBests(metrics: inout PerformanceMetrics) {
        metrics.last0to60Sec = nil
        metrics.best0to60Sec = nil
        metrics.last0to100Sec = nil
        metrics.best0to100Sec = nil
        metrics.currentRunElapsedSec = 0.0
        runStartTime = nil
        hit60 = false
        hit100 = false
        metrics.accelState = previousSpeed == 0 ? .armed : .waitingForStop
    }
}
