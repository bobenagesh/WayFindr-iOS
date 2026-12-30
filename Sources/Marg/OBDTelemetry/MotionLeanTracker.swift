@preconcurrency import CoreMotion
import Foundation

/// Tracks motorcycle lean angle (degrees) and lateral G using iPhone CoreMotion.
/// Mount the iPhone upright (portrait) on the handlebar; call `calibrateUpright()` while bike is vertical.
@MainActor
public final class MotionLeanTracker {
    private let motionManager = CMMotionManager()
    private let queue = OperationQueue()

    private var zeroOffsetDeg: Double = 0.0
    private var lastRawRollDeg: Double = 0.0
    private var smoothedLeanDeg: Double = 0.0
    private let smoothingAlpha: Double = 0.22 // Smooths handlebar engine vibrations

    public var onUpdate: ((Double, Double) -> Void)? // (leanDeg, lateralG)

    public init() {
        queue.name = "com.obdtelemetry.coremotion"
        queue.maxConcurrentOperationCount = 1
    }

    public var isAvailable: Bool {
        motionManager.isDeviceMotionAvailable
    }

    public func start() {
        guard motionManager.isDeviceMotionAvailable, !motionManager.isDeviceMotionActive else { return }

        motionManager.deviceMotionUpdateInterval = 1.0 / 30.0 // 30 Hz
        motionManager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: queue) { [weak self] motion, _ in
            guard let motion else { return }

            // Gravity vector gives reliable bank/lean angle for a portrait-mounted phone
            // atan2(gravity.x, -gravity.y) -> 0 deg upright, negative = left lean, positive = right lean
            let rawRad = atan2(motion.gravity.x, -motion.gravity.y)
            let rawDeg = rawRad * (180.0 / .pi)
            let lateralG = motion.userAcceleration.x

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lastRawRollDeg = rawDeg
                let calibrated = max(-65.0, min(65.0, rawDeg - self.zeroOffsetDeg))
                self.smoothedLeanDeg = (self.smoothingAlpha * calibrated) + ((1.0 - self.smoothingAlpha) * self.smoothedLeanDeg)
                self.onUpdate?(self.smoothedLeanDeg, lateralG)
            }
        }
    }

    public func stop() {
        if motionManager.isDeviceMotionActive {
            motionManager.stopDeviceMotionUpdates()
        }
    }

    /// Captures the current phone mounting angle as 0 degrees (bike upright).
    public func calibrateUpright() {
        zeroOffsetDeg = lastRawRollDeg
        smoothedLeanDeg = 0.0
    }
}
