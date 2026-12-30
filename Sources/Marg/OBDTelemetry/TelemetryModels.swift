import Foundation

public enum RPMZone: String, Sendable {
    case idle      // < 1,600 RPM
    case normal    // 1,600 - 6,999 RPM
    case powerband // 7,000 - 7,999 RPM (peak torque/power)
    case shift     // 8,000 - 8,499 RPM (shift light)
    case redline   // >= 8,500 RPM
}

public enum FuelSystemStatus: String, Sendable {
    case unknown = "Unknown"
    case openLoopCold = "Open Loop (Cold)"
    case closedLoop = "Closed Loop (O2)"
    case openLoopLoad = "Open Loop (Load)"
    case openLoopFault = "Open Loop (Fault)"
    case closedLoopFault = "Closed Loop (Fault)"

    public static func from(byte: Int) -> FuelSystemStatus {
        switch byte {
        case 1: return .openLoopCold
        case 2: return .closedLoop
        case 4: return .openLoopLoad
        case 8: return .openLoopFault
        case 16: return .closedLoopFault
        default: return .unknown
        }
    }
}

public struct DTCItem: Identifiable, Hashable, Sendable {
    public let id = UUID()
    public let code: String
    public let isPending: Bool
    public let description: String

    public init(code: String, isPending: Bool, description: String) {
        self.code = code
        self.isPending = isPending
        self.description = description
    }
}

public enum AccelTimerState: String, Sendable {
    case waitingForStop = "STOP TO ARM"
    case armed = "ARMED (0 KM/H)"
    case running = "TIMING..."
    case finished = "RUN COMPLETE"
}

public struct PerformanceMetrics: Sendable {
    // Lean Angle (degrees: negative = Left, positive = Right)
    public var leanAngleDeg: Double = 0.0
    public var maxLeftLeanDeg: Double = 0.0   // Stored as positive magnitude (e.g. 38.5)
    public var maxRightLeanDeg: Double = 0.0  // Stored as positive magnitude (e.g. 41.2)
    public var lateralG: Double = 0.0

    // Automatic 0-60 & 0-100 km/h Acceleration Timers
    public var accelState: AccelTimerState = .armed
    public var currentRunElapsedSec: Double = 0.0
    public var last0to60Sec: Double? = nil
    public var best0to60Sec: Double? = nil
    public var last0to100Sec: Double? = nil
    public var best0to100Sec: Double? = nil

    public init() {}
}

public struct TelemetryData: Sendable {
    public static let maxScaleRPM: Double = 9000.0

    // Core Fast Tier
    public var rpm: Int = 0
    public var peakRpm: Int = 0
    public var speedKmh: Int = 0
    public var throttlePct: Int = 0
    public var gripPositionPct: Int = 0       // PID 0149 (Ride-by-Wire grip)
    public var relativeThrottlePct: Int = 0   // PID 0145
    public var ignitionAdvanceDeg: Double = 0 // PID 010E
    public var gear: String = "N"             // "N", "1"-"6", or "-"

    // Medium Tier (Combustion / Air-Fuel / Load)
    public var engineLoadPct: Int = 0         // PID 0104
    public var mapKpa: Int = 0                // PID 010B
    public var stftPct: Double = 0.0          // PID 0106
    public var o2Sensor1V: Double = 0.0       // PID 0114
    public var o2Sensor2V: Double = 0.0       // PID 0115
    public var widebandLambda: Double = 1.0   // PID 0124
    public var commandedLambda: Double = 1.0  // PID 0144
    public var fuelSystemStatus: FuelSystemStatus = .unknown // PID 0103

    // Slow Tier (Thermal / Environment / Electrical / Counters)
    public var coolantTempC: Int = 0          // PID 0105
    public var intakeAirTempC: Int = 0        // PID 010F
    public var baroKpa: Int = 101             // PID 0133
    public var ltftPct: Double = 0.0          // PID 0107
    public var batteryVoltage: Double = 0.0   // ATRV or PID 0142
    public var fuelLevelPct: Int? = nil       // PID 012F
    public var engineRuntimeSec: Int = 0      // PID 011F

    public init(
        coolantTempC: Int = 0,
        intakeAirTempC: Int = 0,
        baroKpa: Int = 101,
        ltftPct: Double = 0.0,
        batteryVoltage: Double = 0.0,
        fuelLevelPct: Int? = nil
    ) {
        self.coolantTempC = coolantTempC
        self.intakeAirTempC = intakeAirTempC
        self.baroKpa = baroKpa
        self.ltftPct = ltftPct
        self.batteryVoltage = batteryVoltage
        self.fuelLevelPct = fuelLevelPct
    }

    // Derived Helpers
    public var rpmProgress: Double {
        min(max(Double(rpm) / Self.maxScaleRPM, 0.0), 1.0)
    }

    public var rpmZone: RPMZone {
        switch rpm {
        case ..<1600:     return .idle
        case 1600..<7000: return .normal
        case 7000..<8000: return .powerband
        case 8000..<8500: return .shift
        default:          return .redline
        }
    }

    public var isShiftAlert: Bool { rpm >= 8000 }

    /// Stoichiometric gasoline AFR = 14.7 * Lambda
    public var liveAFR: Double { widebandLambda * 14.7 }
    public var targetAFR: Double { commandedLambda * 14.7 }

    /// Estimated altitude in meters from barometric pressure (ISA approximation)
    public var estimatedAltitudeM: Int {
        guard baroKpa > 30 else { return 0 }
        let ratio = Double(baroKpa) / 101.325
        let meters = 44330.0 * (1.0 - pow(ratio, 0.1903))
        return max(0, Int(meters.rounded()))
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

public enum DTCDecoder: Sendable {
    private static let commonDescriptions: [String: String] = [
        "P0105": "MAP / Barometric Pressure Circuit Malfunction",
        "P0107": "MAP Sensor Circuit Low Input",
        "P0108": "MAP Sensor Circuit High Input",
        "P0112": "Intake Air Temperature (IAT) Sensor Low",
        "P0113": "Intake Air Temperature (IAT) Sensor High",
        "P0117": "Engine Coolant Temperature Sensor Low",
        "P0118": "Engine Coolant Temperature Sensor High",
        "P0122": "Throttle Position Sensor (TPS) Low",
        "P0123": "Throttle Position Sensor (TPS) High",
        "P0130": "O2 Sensor Circuit Malfunction (Bank 1 Sensor 1)",
        "P0131": "O2 Sensor Circuit Low Voltage (Bank 1 Sensor 1)",
        "P0132": "O2 Sensor Circuit High Voltage (Bank 1 Sensor 1)",
        "P0135": "O2 Sensor Heater Circuit Malfunction",
        "P0171": "System Too Lean (Bank 1)",
        "P0172": "System Too Rich (Bank 1)",
        "P0201": "Fuel Injector Circuit Malfunction - Cylinder 1",
        "P0300": "Random / Multiple Cylinder Misfire Detected",
        "P0301": "Cylinder 1 Misfire Detected",
        "P0335": "Crankshaft Position Sensor Circuit Malfunction",
        "P0351": "Ignition Coil A Primary/Secondary Circuit",
        "P0500": "Vehicle Speed Sensor (VSS) Malfunction",
        "P0505": "Idle Air Control System Malfunction",
        "P0562": "System Voltage Low",
        "P0563": "System Voltage High",
        "P2101": "Throttle Actuator Control Motor Range/Performance",
        "P2122": "Throttle/Pedal Position Sensor D Low",
        "P2123": "Throttle/Pedal Position Sensor D High"
    ]

    /// Parses Mode 03 ("43...") or Mode 07 ("47...") ELM327 responses into DTCItems.
    public static func parse(raw: String, expectedPrefix: String, isPending: Bool) -> [DTCItem] {
        let hex = raw.uppercased().replacingOccurrences(of: " ", with: "")
        guard let range = hex.range(of: expectedPrefix) else { return [] }
        var payload = String(hex[range.upperBound...])

        payload = payload.filter { "0123456789ABCDEF".contains($0) }
        guard payload.count >= 4 else { return [] }

        if payload.count >= 6,
           let count = Int(payload.prefix(2), radix: 16),
           payload.count == 2 + (count * 4) {
            payload = String(payload.dropFirst(2))
        }

        var items: [DTCItem] = []
        var idx = payload.startIndex
        while payload.distance(from: idx, to: payload.endIndex) >= 4 {
            let nextIdx = payload.index(idx, offsetBy: 4)
            let chunk = String(payload[idx..<nextIdx])
            idx = nextIdx

            if chunk == "0000" { continue }
            if let code = decodeTwoBytes(chunk) {
                let desc = commonDescriptions[code] ?? "Standard OBD-II Diagnostic Trouble Code"
                items.append(DTCItem(code: code, isPending: isPending, description: desc))
            }
        }
        return items
    }

    private static func decodeTwoBytes(_ hex4: String) -> String? {
        guard let firstNibble = Int(hex4.prefix(1), radix: 16) else { return nil }
        let prefixes = ["P", "C", "B", "U"]
        let letter = prefixes[(firstNibble >> 2) & 0x03]
        let secondDigit = firstNibble & 0x03
        return "\(letter)\(secondDigit)\(hex4.dropFirst(1))"
    }
}
