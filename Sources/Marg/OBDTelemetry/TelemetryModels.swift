import Foundation

public enum RPMZone: String, Sendable {
    case idle      // < 1,600 RPM
    case normal    // 1,600 - 6,999 RPM
    case powerband // 7,000 - 7,999 RPM (peak torque/power)
    case shift     // 8,000 - 8,499 RPM (shift light)
    case redline   // >= 8,500 RPM
}

public struct TelemetryData: Equatable, Sendable {
    public static let maxScaleRPM: Double = 9000.0

    public var rpm: Int = 0
    public var peakRpm: Int = 0
    public var speedKmh: Int = 0
    public var coolantTempC: Int = 0
    public var throttlePct: Int = 0
    public var batteryVoltage: Double = 0.0
    public var gear: String = "N" // "N", "1"-"6", or "-" (clutch pulled / shifting)

    public init(
        rpm: Int = 0,
        peakRpm: Int = 0,
        speedKmh: Int = 0,
        coolantTempC: Int = 0,
        throttlePct: Int = 0,
        batteryVoltage: Double = 0.0,
        gear: String = "N"
    ) {
        self.rpm = rpm
        self.peakRpm = peakRpm
        self.speedKmh = speedKmh
        self.coolantTempC = coolantTempC
        self.throttlePct = throttlePct
        self.batteryVoltage = batteryVoltage
        self.gear = gear
    }

    /// Normalized 0.0...1.0 value for driving a SwiftUI tachometer arc or bar
    public var rpmProgress: Double {
        min(max(Double(rpm) / Self.maxScaleRPM, 0.0), 1.0)
    }

    /// Current engine zone for color-coding the gauge or flashing a shift light
    public var rpmZone: RPMZone {
        switch rpm {
        case ..<1600:     return .idle
        case 1600..<7000: return .normal
        case 7000..<8000: return .powerband
        case 8000..<8500: return .shift
        default:          return .redline
        }
    }

    public var isShiftAlert: Bool {
        rpm >= 8000
    }
}

public enum OBDError: Error, Sendable {
    case notReady
    case timeout
    case disconnected
    case encodingFailed
}

public struct Himalayan450GearEstimator: Sendable {
    // Factory Sherpa 450 ratios (Primary 2.028 x Final 3.133 x Gear)
    // Calibrated to RPM per km/h for stock 140/80 R17 rear tire (~2.02m loaded circumference)
    public static let gearRatios: [(gear: String, rpmPerKmh: Double)] = [
        ("1", 161.6),
        ("2", 107.9),
        ("3", 83.9),
        ("4", 67.4),
        ("5", 57.0),
        ("6", 50.2)
    ]

    public static func estimate(rpm: Int, speedKmh: Int, tolerance: Double = 0.10) -> String {
        guard speedKmh >= 4 else { return "N" }
        guard rpm >= 1100 else { return "-" }

        let currentRatio = Double(rpm) / Double(speedKmh)

        guard let bestMatch = gearRatios.min(by: {
            abs($0.rpmPerKmh - currentRatio) < abs($1.rpmPerKmh - currentRatio)
        }) else {
            return "-"
        }

        let deviation = abs(bestMatch.rpmPerKmh - currentRatio) / bestMatch.rpmPerKmh
        return deviation <= tolerance ? bestMatch.gear : "-"
    }
}
