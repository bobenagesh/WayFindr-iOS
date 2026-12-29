//
//  WayFindrStep4CockpitUI.swift
//  WayFindr (Native iOS Replica)
//
//  Step 4: Landscape-First Cockpit HUD, GPX Importer & SwiftData Garage
//  Enhanced with ui-ux-pro-max-skill design intelligence:
//  - Token-driven OLED Cockpit / High-Contrast Daylight theme (WayFindrDesignTokens)
//  - 4/8pt spacing rhythm, measured map-overlay scrims (>= 4.5:1 legibility), safe-area compliance
//  - Precision radial + segmented Sherpa 450 Tachometer (4,700-5,700 amber buzz band, 8,000+ redline)
//  - Glove-safe >= 48pt tactile buttons (WayFindrGloveButtonStyle, zero layout-shift press states)
//  - Equatable high-frequency telemetry views, @Environment(\.accessibilityReduceMotion),
//    non-color-only alerts, inline form validation, and complete VoiceOver accessibility
//  - GPX Route Importer (.gpx -> RouteOverlayModel with downsampling & hazard parsing)
//  - SwiftData MotorcycleProfile & RideExpenseEntry garage persistence
//
//  Swift 6 Strict Concurrency | iOS 18.0+ / iOS 26-27 Liquid Glass Ready
//

import Combine
import CoreLocation
import Foundation
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 0. UI/UX Pro Max Semantic Design Tokens & Tactile Button Style

public enum WayFindrDesignTokens {
    public enum Spacing {
        public static let xxs: CGFloat = 4
        public static let xs: CGFloat = 8
        public static let sm: CGFloat = 12
        public static let md: CGFloat = 16
        public static let lg: CGFloat = 24
        public static let gloveTargetMin: CGFloat = 48
    }

    public enum Radius {
        public static let chip: CGFloat = 10
        public static let compactCard: CGFloat = 16
        public static let card: CGFloat = 20
        public static let roundTFT: CGFloat = 150
    }

    public enum Colors {
        /// High-contrast cyan accent calibrated for dark OLED & bright daylight cockpit legibility.
        public static let telemetryAccent = Color(red: 0.16, green: 0.84, blue: 0.98)
        /// Amber warning token for Sherpa 450 4,700-5,700 RPM vibration band & warm engine alerts.
        public static let warningAmber = Color(red: 1.0, green: 0.68, blue: 0.12)
        /// High-visibility crimson for 8,000+ RPM redline, low-PSI puncture alerts, & overheat.
        public static let dangerCrimson = Color(red: 1.0, green: 0.24, blue: 0.28)
        /// Emerald status token for nominal battery charging, connected OBD, & optimal service state.
        public static let nominalGreen = Color(red: 0.20, green: 0.85, blue: 0.48)
        /// Deep cockpit backdrop behind the 526x300 Himalayan 450 Round TFT bezel.
        public static let cockpitBackdrop = Color(red: 0.04, green: 0.05, blue: 0.07)
        /// Measured dark scrim over bright map tiles to preserve >= 4.5:1 foreground contrast.
        public static let mapOverlayScrim = Color.black.opacity(0.58)
        /// Subtle rim stroke ensuring card separation over both light and dark map surfaces.
        public static let surfaceHairline = Color.white.opacity(0.20)
        /// Secondary readable label color on dark glass surfaces.
        public static let subtleText = Color.white.opacity(0.76)
    }

    public enum Motion {
        public static let gaugeUpdate: Animation = .easeOut(duration: 0.14)
        public static let uiTransition: Animation = .spring(response: 0.28, dampingFraction: 0.84)
        public static let pressFeedback: Animation = .easeOut(duration: 0.10)
    }
}

/// Tactile, glove-friendly button style with pressed feedback that never shifts layout bounds.
public struct WayFindrGloveButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    private let reduceShaders: Bool
    private let accentColor: Color?

    public init(reduceShaders: Bool = false, accentColor: Color? = nil) {
        self.reduceShaders = reduceShaders
        self.accentColor = accentColor
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isEnabled ? (accentColor ?? .white) : Color.white.opacity(0.45))
            .frame(minWidth: WayFindrDesignTokens.Spacing.gloveTargetMin, minHeight: WayFindrDesignTokens.Spacing.gloveTargetMin)
            .wayFindrLiquidGlass(
                in: Capsule(),
                interactive: true,
                reduceShaders: reduceShaders
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        configuration.isPressed
                            ? (accentColor ?? WayFindrDesignTokens.Colors.telemetryAccent).opacity(0.9)
                            : WayFindrDesignTokens.Colors.surfaceHairline,
                        lineWidth: configuration.isPressed ? 1.5 : 1
                    )
            )
            .opacity(configuration.isPressed ? 0.82 : (isEnabled ? 1.0 : 0.65))
            .scaleEffect((configuration.isPressed && !reduceMotion) ? 0.96 : 1.0)
            .animation(reduceMotion ? nil : WayFindrDesignTokens.Motion.pressFeedback, value: configuration.isPressed)
    }
}

// MARK: - 1. GPX Route Importer & UTType Support

public extension UTType {
    /// Safe GPX UTType fallback that works before Info.plist declares com.topografix.gpx.
    static var wayFindrGPX: UTType {
        UTType(filenameExtension: "gpx") ?? .xml
    }
}

public enum WayFindrGPXImportError: Error, LocalizedError, Sendable {
    case unreadableFile
    case invalidXML
    case noCoordinatesFound

    public var errorDescription: String? {
        switch self {
        case .unreadableFile:
            return "Could not access the selected GPX file."
        case .invalidXML:
            return "The selected GPX file contains invalid XML."
        case .noCoordinatesFound:
            return "No track or route coordinates were found in the GPX file."
        }
    }
}

/// Pure GPX 1.1 parser converting `.gpx` tracks/routes/waypoints into Step 2's `RouteOverlayModel`.
public enum WayFindrGPXParser {
    /// Maximum route vertices retained so long multi-day Himalayan tracks keep 60 FPS map rendering.
    public static let defaultMaxVertices: Int = 2000

    public static func parse(
        fileURL: URL,
        maxVertices: Int = defaultMaxVertices
    ) throws -> RouteOverlayModel {
        let didAccess = fileURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                fileURL.stopAccessingSecurityScopedResource()
            }
        }

        guard let data = try? Data(contentsOf: fileURL) else {
            throw WayFindrGPXImportError.unreadableFile
        }
        let fallbackName = fileURL.deletingPathExtension().lastPathComponent
        return try parse(data: data, fallbackName: fallbackName, maxVertices: maxVertices)
    }

    public static func parse(
        data: Data,
        fallbackName: String = "Imported GPX Route",
        maxVertices: Int = defaultMaxVertices
    ) throws -> RouteOverlayModel {
        let delegate = GPXSAXDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate

        guard parser.parse() else {
            throw WayFindrGPXImportError.invalidXML
        }

        let rawPoints = !delegate.trackPoints.isEmpty ? delegate.trackPoints : delegate.routePoints
        guard !rawPoints.isEmpty else {
            throw WayFindrGPXImportError.noCoordinatesFound
        }

        let simplified = downsample(rawPoints, maxCount: max(2, maxVertices))
        let routeName = delegate.routeName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = (routeName?.isEmpty == false) ? routeName! : fallbackName

        SanitizedMapLogger.info(
            "Imported GPX route '\(resolvedName)' (\(simplified.count) vertices, \(delegate.hazards.count) waypoints)."
        )

        return RouteOverlayModel(
            name: resolvedName,
            coordinates: simplified,
            hazards: delegate.hazards
        )
    }

    private static func downsample(_ points: [RouteCoordinate], maxCount: Int) -> [RouteCoordinate] {
        guard points.count > maxCount else { return points }
        let strideStep = Double(points.count - 1) / Double(maxCount - 1)
        var result: [RouteCoordinate] = []
        result.reserveCapacity(maxCount)
        for index in 0..<(maxCount - 1) {
            let sourceIndex = Int((Double(index) * strideStep).rounded())
            result.append(points[min(sourceIndex, points.count - 1)])
        }
        if let last = points.last {
            result.append(last)
        }
        return result
    }

    private final class GPXSAXDelegate: NSObject, XMLParserDelegate {
        var routeName: String?
        var trackPoints: [RouteCoordinate] = []
        var routePoints: [RouteCoordinate] = []
        var hazards: [RouteHazardMarker] = []

        private var elementStack: [String] = []
        private var currentText = ""
        private var pendingWaypointCoordinate: RouteCoordinate?
        private var pendingWaypointName: String = ""

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let lower = elementName.lowercased()
            elementStack.append(lower)
            currentText = ""

            guard let latString = attributeDict["lat"],
                  let lonString = attributeDict["lon"],
                  let lat = Double(latString),
                  let lon = Double(lonString),
                  (-90.0...90.0).contains(lat),
                  (-180.0...180.0).contains(lon) else {
                return
            }

            let coord = RouteCoordinate(latitude: lat, longitude: lon)
            switch lower {
            case "trkpt":
                trackPoints.append(coord)
            case "rtept":
                routePoints.append(coord)
            case "wpt":
                pendingWaypointCoordinate = coord
                pendingWaypointName = ""
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            currentText += string
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let lower = elementName.lowercased()
            let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

            if lower == "name" && !trimmed.isEmpty {
                if elementStack.contains("wpt") {
                    pendingWaypointName = trimmed
                } else if routeName == nil && (elementStack.contains("trk") || elementStack.contains("rte") || elementStack.contains("metadata")) {
                    routeName = trimmed
                }
            } else if lower == "wpt", let coord = pendingWaypointCoordinate {
                let label = pendingWaypointName.isEmpty ? "Waypoint" : pendingWaypointName
                hazards.append(
                    RouteHazardMarker(
                        coordinate: coord,
                        type: classifyHazard(from: label),
                        label: label
                    )
                )
                pendingWaypointCoordinate = nil
                pendingWaypointName = ""
            }

            if !elementStack.isEmpty {
                elementStack.removeLast()
            }
            currentText = ""
        }

        private func classifyHazard(from label: String) -> RouteHazardType {
            let lower = label.lowercased()
            if lower.contains("fuel") || lower.contains("petrol") || lower.contains("pump") {
                return .fuelStop
            }
            if lower.contains("toll") || lower.contains("plaza") {
                return .tollPlaza
            }
            if lower.contains("breaker") || lower.contains("bump") || lower.contains("rumble") {
                return .speedBreaker
            }
            if lower.contains("pothole") || lower.contains("rough") || lower.contains("bad road") {
                return .pothole
            }
            return .sharpCurve
        }
    }
}

// MARK: - 2. SwiftData Garage & Ride Expense Persistence

public enum RideExpenseCategory: String, CaseIterable, Codable, Sendable, Identifiable {
    case fuel = "Fuel"
    case service = "Service"
    case toll = "Toll"
    case parts = "Parts"
    case gear = "Gear"

    public var id: String { rawValue }

    public var symbolName: String {
        switch self {
        case .fuel: return "fuelpump.fill"
        case .service: return "wrench.and.screwdriver.fill"
        case .toll: return "road.lanes"
        case .parts: return "gearshape.2.fill"
        case .gear: return "backpack.fill"
        }
    }
}

@Model
public final class MotorcycleProfile {
    public var id: UUID
    public var bikeName: String
    public var odometerKm: Double
    public var targetFrontPSI: Double
    public var targetRearPSI: Double
    public var lastServiceOdometerKm: Double
    public var serviceIntervalKm: Double
    public var notes: String
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        bikeName: String = "Royal Enfield Himalayan 450",
        odometerKm: Double = 0.0,
        targetFrontPSI: Double = 32.0,
        targetRearPSI: Double = 36.0,
        lastServiceOdometerKm: Double = 0.0,
        serviceIntervalKm: Double = 5000.0,
        notes: String = "",
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.bikeName = bikeName
        self.odometerKm = max(0.0, odometerKm)
        self.targetFrontPSI = targetFrontPSI
        self.targetRearPSI = targetRearPSI
        self.lastServiceOdometerKm = max(0.0, lastServiceOdometerKm)
        self.serviceIntervalKm = max(500.0, serviceIntervalKm)
        self.notes = notes
        self.updatedAt = updatedAt
    }

    public var kilometersUntilNextService: Double {
        (lastServiceOdometerKm + serviceIntervalKm) - odometerKm
    }
}

@Model
public final class RideExpenseEntry {
    public var id: UUID
    public var date: Date
    public var categoryRawValue: String
    public var amount: Double
    public var currencyCode: String
    public var odometerKm: Double
    public var fuelLiters: Double?
    public var notes: String

    public init(
        id: UUID = UUID(),
        date: Date = Date(),
        category: RideExpenseCategory,
        amount: Double,
        currencyCode: String = "INR",
        odometerKm: Double,
        fuelLiters: Double? = nil,
        notes: String = ""
    ) {
        self.id = id
        self.date = date
        self.categoryRawValue = category.rawValue
        self.amount = max(0.0, amount)
        self.currencyCode = currencyCode
        self.odometerKm = max(0.0, odometerKm)
        self.fuelLiters = fuelLiters
        self.notes = notes
    }

    public var category: RideExpenseCategory {
        get { RideExpenseCategory(rawValue: categoryRawValue) ?? .fuel }
        set { categoryRawValue = newValue.rawValue }
    }
}

public enum WayFindrModelContainerFactory {
    public static func makeContainer(inMemory: Bool = false) throws -> ModelContainer {
        let schema = Schema([MotorcycleProfile.self, RideExpenseEntry.self])
        let configuration = ModelConfiguration(isStoredInMemoryOnly: inMemory)
        return try ModelContainer(for: schema, configurations: [configuration])
    }
}

// MARK: - 3. Cockpit Layout Mode & Sherpa 450 Tachometer Constants

public enum WayFindrCockpitLayoutMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case roundTFT526x300 = "526×300 TFT"
    case fullScreenPhone = "Full Phone"

    public var id: String { rawValue }

    public var symbolName: String {
        switch self {
        case .roundTFT526x300: return "gauge.with.dots.needle.67percent"
        case .fullScreenPhone: return "iphone.landscape"
        }
    }

    public var mapFraming: MapViewportFraming {
        switch self {
        case .roundTFT526x300: return .roundTFTCockpit526x300
        case .fullScreenPhone: return .standardPhone
        }
    }
}

public enum Sherpa450TachometerSpec {
    public static let maxRPM: Double = 9000.0
    /// Royal Enfield Sherpa 450 noticeable single-cylinder buzz zone (amber highlight).
    public static let vibrationBandRPM: ClosedRange<Double> = 4700.0...5700.0
    /// Sherpa 450 redline / shift warning threshold (crimson highlight).
    public static let redlineStartRPM: Double = 8000.0
}

// MARK: - 4. Precision Radial + Segmented Sherpa 450 Tachometer View

public struct Sherpa450TachometerView: View, Equatable {
    public let rpm: Double
    public let speedKmh: Double
    public let gear: Int?
    public let compact: Bool
    public let reduceShaders: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let segmentCount: Int = 18

    public init(
        rpm: Double,
        speedKmh: Double,
        gear: Int? = nil,
        compact: Bool = false,
        reduceShaders: Bool = false
    ) {
        self.rpm = max(0.0, rpm)
        self.speedKmh = max(0.0, speedKmh)
        self.gear = gear
        self.compact = compact
        self.reduceShaders = reduceShaders
    }

    nonisolated public static func == (lhs: Self, rhs: Self) -> Bool {
        Int(lhs.rpm.rounded()) == Int(rhs.rpm.rounded())
            && Int(lhs.speedKmh.rounded()) == Int(rhs.speedKmh.rounded())
            && lhs.gear == rhs.gear
            && lhs.compact == rhs.compact
            && lhs.reduceShaders == rhs.reduceShaders
    }

    private var normalizedRPM: Double {
        min(max(rpm / Sherpa450TachometerSpec.maxRPM, 0.0), 1.0)
    }

    private var isInVibrationBand: Bool {
        Sherpa450TachometerSpec.vibrationBandRPM.contains(rpm)
    }

    private var isRedlining: Bool {
        rpm >= Sherpa450TachometerSpec.redlineStartRPM
    }

    private var gearText: String {
        guard let gear else { return "—" }
        return gear <= 0 ? "N" : "\(gear)"
    }

    private var activeTint: Color {
        if isRedlining { return WayFindrDesignTokens.Colors.dangerCrimson }
        if isInVibrationBand { return WayFindrDesignTokens.Colors.warningAmber }
        return WayFindrDesignTokens.Colors.telemetryAccent
    }

    private var bandAccessibilityDescription: String {
        if isRedlining { return "Redline shift warning" }
        if isInVibrationBand { return "Vibration band" }
        return "Normal range"
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: compact ? WayFindrDesignTokens.Spacing.xxs + 2 : WayFindrDesignTokens.Spacing.xs + 2) {
            HStack(alignment: .center, spacing: WayFindrDesignTokens.Spacing.xs) {
                // Precision 240-degree sweep arc framing the digital speedometer
                ZStack {
                    // Base dial track
                    Circle()
                        .trim(from: 0.0, to: 0.66)
                        .stroke(
                            Color.white.opacity(0.14),
                            style: StrokeStyle(lineWidth: compact ? 5 : 7, lineCap: .round)
                        )
                        .rotationEffect(.degrees(150))

                    // Highlighted 4,700-5,700 RPM vibration band cue on the dial
                    Circle()
                        .trim(
                            from: (4700.0 / Sherpa450TachometerSpec.maxRPM) * 0.66,
                            to: (5700.0 / Sherpa450TachometerSpec.maxRPM) * 0.66
                        )
                        .stroke(
                            WayFindrDesignTokens.Colors.warningAmber.opacity(0.45),
                            style: StrokeStyle(lineWidth: compact ? 5 : 7, lineCap: .butt)
                        )
                        .rotationEffect(.degrees(150))

                    // Highlighted 8,000-9,000 RPM redline cue on the dial
                    Circle()
                        .trim(
                            from: (8000.0 / Sherpa450TachometerSpec.maxRPM) * 0.66,
                            to: 0.66
                        )
                        .stroke(
                            WayFindrDesignTokens.Colors.dangerCrimson.opacity(0.55),
                            style: StrokeStyle(lineWidth: compact ? 5 : 7, lineCap: .round)
                        )
                        .rotationEffect(.degrees(150))

                    // Live RPM sweep
                    Circle()
                        .trim(from: 0.0, to: normalizedRPM * 0.66)
                        .stroke(
                            activeTint,
                            style: StrokeStyle(lineWidth: compact ? 5 : 7, lineCap: .round)
                        )
                        .rotationEffect(.degrees(150))
                        .animation(
                            (reduceMotion || reduceShaders) ? nil : WayFindrDesignTokens.Motion.gaugeUpdate,
                            value: normalizedRPM
                        )

                    VStack(spacing: 0) {
                        Text("\(Int(speedKmh.rounded()))")
                            .font(.system(size: compact ? 24 : 34, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                        Text("km/h")
                            .font(.system(size: compact ? 9 : 11, weight: .semibold, design: .rounded))
                            .foregroundStyle(WayFindrDesignTokens.Colors.subtleText)
                    }
                    .offset(y: compact ? 2 : 3)
                }
                .frame(width: compact ? 74 : 102, height: compact ? 70 : 96)

                Spacer(minLength: 4)

                VStack(alignment: .trailing, spacing: WayFindrDesignTokens.Spacing.xxs) {
                    Text(gearText)
                        .font(.system(size: compact ? 18 : 22, weight: .heavy, design: .rounded))
                        .foregroundStyle(gear == 0 ? WayFindrDesignTokens.Colors.nominalGreen : activeTint)
                        .frame(width: compact ? 30 : 38, height: compact ? 30 : 38)
                        .background(
                            (gear == 0 ? WayFindrDesignTokens.Colors.nominalGreen : activeTint).opacity(0.18),
                            in: RoundedRectangle(cornerRadius: WayFindrDesignTokens.Radius.chip, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: WayFindrDesignTokens.Radius.chip, style: .continuous)
                                .strokeBorder(
                                    (gear == 0 ? WayFindrDesignTokens.Colors.nominalGreen : activeTint).opacity(0.55),
                                    lineWidth: 1
                                )
                        )

                    Text("\(Int(rpm.rounded()))")
                        .font(.system(size: compact ? 13 : 16, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(activeTint)

                    Text("RPM")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .foregroundStyle(WayFindrDesignTokens.Colors.subtleText)
                }
            }

            // Segmented Sherpa 450 bar (redundant linear readout for rapid peripheral glance)
            HStack(spacing: 3) {
                ForEach(0..<segmentCount, id: \.self) { index in
                    let segRPM = (Double(index + 1) / Double(segmentCount)) * Sherpa450TachometerSpec.maxRPM
                    let isLit = rpm >= (Double(index) / Double(segmentCount)) * Sherpa450TachometerSpec.maxRPM && rpm > 200
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(segmentColor(for: segRPM, isLit: isLit))
                        .frame(height: compact ? 6 : 8)
                }
            }
            .accessibilityHidden(true)

            // Non-color-only zone status strip
            HStack(spacing: WayFindrDesignTokens.Spacing.xxs + 2) {
                if isRedlining {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(WayFindrDesignTokens.Colors.dangerCrimson)
                        .accessibilityHidden(true)
                    Text("SHIFT 8K+")
                        .font(.caption2.weight(.heavy))
                        .foregroundStyle(WayFindrDesignTokens.Colors.dangerCrimson)
                } else if isInVibrationBand {
                    Image(systemName: "waveform.path.ecg")
                        .font(.caption2)
                        .foregroundStyle(WayFindrDesignTokens.Colors.warningAmber)
                        .accessibilityHidden(true)
                    Text("4.7–5.7K BUZZ")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(WayFindrDesignTokens.Colors.warningAmber)
                } else {
                    Text("SHERPA 450")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(WayFindrDesignTokens.Colors.subtleText)
                }
                Spacer(minLength: 4)
                Text("9K")
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .foregroundStyle(WayFindrDesignTokens.Colors.dangerCrimson.opacity(0.85))
            }
        }
        .padding(compact ? WayFindrDesignTokens.Spacing.xs + 2 : WayFindrDesignTokens.Spacing.sm + 2)
        .background(Color.black.opacity(0.32), in: RoundedRectangle(cornerRadius: compact ? WayFindrDesignTokens.Radius.compactCard : WayFindrDesignTokens.Radius.card, style: .continuous))
        .wayFindrLiquidGlass(
            in: RoundedRectangle(cornerRadius: compact ? WayFindrDesignTokens.Radius.compactCard : WayFindrDesignTokens.Radius.card, style: .continuous),
            interactive: false,
            reduceShaders: reduceShaders
        )
        .overlay(
            RoundedRectangle(cornerRadius: compact ? WayFindrDesignTokens.Radius.compactCard : WayFindrDesignTokens.Radius.card, style: .continuous)
                .strokeBorder(
                    isRedlining
                        ? WayFindrDesignTokens.Colors.dangerCrimson.opacity(0.95)
                        : WayFindrDesignTokens.Colors.surfaceHairline,
                    lineWidth: isRedlining ? 2 : 1
                )
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Speed and Tachometer")
        .accessibilityValue(
            "\(Int(speedKmh.rounded())) kilometers per hour, gear \(gearText), \(Int(rpm.rounded())) RPM, \(bandAccessibilityDescription)"
        )
    }

    private func segmentColor(for segmentRPM: Double, isLit: Bool) -> Color {
        let base: Color
        if segmentRPM >= Sherpa450TachometerSpec.redlineStartRPM {
            base = WayFindrDesignTokens.Colors.dangerCrimson
        } else if Sherpa450TachometerSpec.vibrationBandRPM.contains(segmentRPM) {
            base = WayFindrDesignTokens.Colors.warningAmber
        } else {
            base = WayFindrDesignTokens.Colors.telemetryAccent
        }
        return isLit ? base : base.opacity(0.18)
    }
}

// MARK: - 5. Live Bosch TPMS PSI / kPa Cards

public struct TPMSPressureCardsView: View, Equatable {
    public let frontReading: TPMSSensorReading?
    public let rearReading: TPMSSensorReading?
    public let isFrontStale: Bool
    public let isRearStale: Bool
    public let compact: Bool
    public let reduceShaders: Bool

    public init(
        frontReading: TPMSSensorReading?,
        rearReading: TPMSSensorReading?,
        isFrontStale: Bool,
        isRearStale: Bool,
        compact: Bool = false,
        reduceShaders: Bool = false
    ) {
        self.frontReading = frontReading
        self.rearReading = rearReading
        self.isFrontStale = isFrontStale
        self.isRearStale = isRearStale
        self.compact = compact
        self.reduceShaders = reduceShaders
    }

    nonisolated public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.frontReading == rhs.frontReading
            && lhs.rearReading == rhs.rearReading
            && lhs.isFrontStale == rhs.isFrontStale
            && lhs.isRearStale == rhs.isRearStale
            && lhs.compact == rhs.compact
            && lhs.reduceShaders == rhs.reduceShaders
    }

    public var body: some View {
        HStack(spacing: compact ? WayFindrDesignTokens.Spacing.xxs + 2 : WayFindrDesignTokens.Spacing.xs + 2) {
            tireCard(position: .front, reading: frontReading, isStale: isFrontStale)
            tireCard(position: .rear, reading: rearReading, isStale: isRearStale)
        }
    }

    @ViewBuilder
    private func tireCard(
        position: TirePosition,
        reading: TPMSSensorReading?,
        isStale: Bool
    ) -> some View {
        let isAlert = reading?.isPressureAlertActive == true
        let isLowBattery = reading?.batteryLow == true
        let shape = RoundedRectangle(
            cornerRadius: compact ? WayFindrDesignTokens.Radius.compactCard : WayFindrDesignTokens.Radius.card,
            style: .continuous
        )

        VStack(alignment: .leading, spacing: compact ? 2 : WayFindrDesignTokens.Spacing.xxs) {
            HStack(spacing: 4) {
                Text(position.label.uppercased())
                    .font(.caption2.weight(.heavy))
                    .foregroundStyle(isAlert ? WayFindrDesignTokens.Colors.dangerCrimson : WayFindrDesignTokens.Colors.subtleText)
                Spacer(minLength: 2)
                if isAlert {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(WayFindrDesignTokens.Colors.dangerCrimson)
                        .accessibilityHidden(true)
                } else if isLowBattery {
                    Image(systemName: "battery.25")
                        .font(.caption2)
                        .foregroundStyle(WayFindrDesignTokens.Colors.warningAmber)
                        .accessibilityHidden(true)
                } else if isStale && reading != nil {
                    Image(systemName: "clock.badge.exclamationmark")
                        .font(.caption2)
                        .foregroundStyle(WayFindrDesignTokens.Colors.warningAmber)
                        .accessibilityHidden(true)
                } else if reading != nil {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(WayFindrDesignTokens.Colors.nominalGreen)
                        .accessibilityHidden(true)
                }
            }

            if let reading {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(String(format: "%.1f", reading.pressurePSI))
                        .font(.system(size: compact ? 18 : 24, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(isAlert ? WayFindrDesignTokens.Colors.dangerCrimson : .white)
                    Text("PSI")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(WayFindrDesignTokens.Colors.subtleText)
                }

                HStack(spacing: 4) {
                    if isAlert {
                        Text("LOW PSI")
                            .font(.system(size: 9, weight: .heavy, design: .rounded))
                            .foregroundStyle(WayFindrDesignTokens.Colors.dangerCrimson)
                    } else {
                        Text("\(Int(reading.temperatureCelsius.rounded()))°C")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(WayFindrDesignTokens.Colors.subtleText)
                        if !compact {
                            Text("• \(Int(reading.pressureKPa.rounded())) kPa")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(WayFindrDesignTokens.Colors.subtleText)
                        }
                    }
                }
            } else {
                Text("--.-")
                    .font(.system(size: compact ? 18 : 24, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(WayFindrDesignTokens.Colors.subtleText)
                Text("Unpaired")
                    .font(.caption2)
                    .foregroundStyle(WayFindrDesignTokens.Colors.subtleText)
            }
        }
        .padding(compact ? WayFindrDesignTokens.Spacing.xs : WayFindrDesignTokens.Spacing.sm)
        .frame(minWidth: compact ? 78 : 118, alignment: .leading)
        .background(Color.black.opacity(0.32), in: shape)
        .wayFindrLiquidGlass(
            in: shape,
            interactive: false,
            reduceShaders: reduceShaders
        )
        .overlay(
            shape.strokeBorder(
                isAlert
                    ? WayFindrDesignTokens.Colors.dangerCrimson.opacity(0.95)
                    : WayFindrDesignTokens.Colors.surfaceHairline,
                lineWidth: isAlert ? 2 : 1
            )
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(position.label) Tire Pressure")
        .accessibilityValue(
            reading.map {
                let alertText = $0.isPressureAlertActive ? ", pressure alert active" : ", normal"
                let staleText = isStale ? ", reading stale" : ""
                return String(
                    format: "%.1f PSI, %d degrees Celsius%@%@",
                    $0.pressurePSI,
                    Int($0.temperatureCelsius.rounded()),
                    alertText,
                    staleText
                )
            } ?? "Unpaired"
        )
    }
}

// MARK: - 6. OBD-II Telemetry Strip & Turn-By-Turn Banner

public struct OBDTelemetryStripView: View, Equatable {
    public let snapshot: OBDTelemetrySnapshot
    public let connectionState: OBDConnectionState
    public let isSimulator: Bool
    public let compact: Bool
    public let reduceShaders: Bool

    public init(
        snapshot: OBDTelemetrySnapshot,
        connectionState: OBDConnectionState,
        isSimulator: Bool,
        compact: Bool = false,
        reduceShaders: Bool = false
    ) {
        self.snapshot = snapshot
        self.connectionState = connectionState
        self.isSimulator = isSimulator
        self.compact = compact
        self.reduceShaders = reduceShaders
    }

    nonisolated public static func == (lhs: Self, rhs: Self) -> Bool {
        Int(lhs.snapshot.coolantTempCelsius.rounded()) == Int(rhs.snapshot.coolantTempCelsius.rounded())
            && Int((lhs.snapshot.batteryVoltage * 10).rounded()) == Int((rhs.snapshot.batteryVoltage * 10).rounded())
            && Int(lhs.snapshot.throttlePercent.rounded()) == Int(rhs.snapshot.throttlePercent.rounded())
            && Int(lhs.snapshot.ambientAirTempCelsius.rounded()) == Int(rhs.snapshot.ambientAirTempCelsius.rounded())
            && lhs.connectionState == rhs.connectionState
            && lhs.isSimulator == rhs.isSimulator
            && lhs.compact == rhs.compact
            && lhs.reduceShaders == rhs.reduceShaders
    }

    private var coolantColor: Color {
        if snapshot.coolantTempCelsius >= 108.0 { return WayFindrDesignTokens.Colors.dangerCrimson }
        if snapshot.coolantTempCelsius >= 100.0 { return WayFindrDesignTokens.Colors.warningAmber }
        return .white
    }

    private var voltageColor: Color {
        if snapshot.batteryVoltage < 12.2 { return WayFindrDesignTokens.Colors.dangerCrimson }
        if snapshot.batteryVoltage < 12.5 { return WayFindrDesignTokens.Colors.warningAmber }
        return WayFindrDesignTokens.Colors.nominalGreen
    }

    public var body: some View {
        HStack(spacing: compact ? WayFindrDesignTokens.Spacing.xs : WayFindrDesignTokens.Spacing.sm + 2) {
            metricPill(
                icon: snapshot.coolantTempCelsius >= 108.0 ? "thermometer.high" : "thermometer.medium",
                value: "\(Int(snapshot.coolantTempCelsius.rounded()))°C",
                tint: coolantColor
            )
            metricPill(
                icon: "bolt.batteryblock.fill",
                value: String(format: "%.1fV", snapshot.batteryVoltage),
                tint: voltageColor
            )
            metricPill(
                icon: "dial.high.fill",
                value: "\(Int(snapshot.throttlePercent.rounded()))%",
                tint: .white
            )
            if !compact {
                metricPill(
                    icon: "sun.max.fill",
                    value: "\(Int(snapshot.ambientAirTempCelsius.rounded()))°C",
                    tint: WayFindrDesignTokens.Colors.subtleText
                )
            }
            connectionBadge
        }
        .padding(.horizontal, compact ? WayFindrDesignTokens.Spacing.sm - 2 : WayFindrDesignTokens.Spacing.md)
        .padding(.vertical, compact ? 6 : WayFindrDesignTokens.Spacing.xs)
        .background(Color.black.opacity(0.32), in: Capsule())
        .wayFindrLiquidGlass(
            in: Capsule(),
            interactive: false,
            reduceShaders: reduceShaders
        )
        .overlay(Capsule().strokeBorder(WayFindrDesignTokens.Colors.surfaceHairline, lineWidth: 1))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Engine Telemetry")
        .accessibilityValue(
            String(
                format: "Coolant %d degrees Celsius, battery %.1f volts, throttle %d percent",
                Int(snapshot.coolantTempCelsius.rounded()),
                snapshot.batteryVoltage,
                Int(snapshot.throttlePercent.rounded())
            )
        )
    }

    @ViewBuilder
    private func metricPill(icon: String, value: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(value)
                .font((compact ? Font.caption2 : Font.caption).weight(.bold))
                .monospacedDigit()
                .foregroundStyle(tint)
        }
    }

    private var connectionBadgeInfo: (label: String, color: Color) {
        if isSimulator {
            return ("SIM", WayFindrDesignTokens.Colors.telemetryAccent)
        }
        switch connectionState {
        case .streaming:
            return ("OBD", WayFindrDesignTokens.Colors.nominalGreen)
        case .connecting, .initializingAdapter:
            return ("SYNC", WayFindrDesignTokens.Colors.warningAmber)
        case .failed:
            return ("ERR", WayFindrDesignTokens.Colors.dangerCrimson)
        case .disconnected:
            return ("OFF", WayFindrDesignTokens.Colors.subtleText)
        }
    }

    private var connectionBadge: some View {
        let info = connectionBadgeInfo
        return Text(info.label)
            .font(.caption2.weight(.heavy))
            .foregroundStyle(info.color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(info.color.opacity(0.18), in: Capsule())
    }
}

public struct TurnByTurnManeuverBanner: View, Equatable {
    public let maneuver: NavigationManeuver
    public let compact: Bool
    public let reduceShaders: Bool

    public init(
        maneuver: NavigationManeuver,
        compact: Bool = false,
        reduceShaders: Bool = false
    ) {
        self.maneuver = maneuver
        self.compact = compact
        self.reduceShaders = reduceShaders
    }

    nonisolated public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.maneuver == rhs.maneuver
            && lhs.compact == rhs.compact
            && lhs.reduceShaders == rhs.reduceShaders
    }

    private var formattedDistance: String {
        if maneuver.distanceMeters >= 1000.0 {
            return String(format: "%.1f km", maneuver.distanceMeters / 1000.0)
        }
        return "\(Int(maneuver.distanceMeters.rounded())) m"
    }

    private var formattedETA: String {
        let mins = max(1, Int((maneuver.etaSeconds / 60.0).rounded()))
        return "\(mins) min"
    }

    public var body: some View {
        HStack(spacing: compact ? WayFindrDesignTokens.Spacing.xs : WayFindrDesignTokens.Spacing.sm) {
            Image(systemName: maneuver.symbolName)
                .font(.system(size: compact ? 16 : 22, weight: .bold))
                .foregroundStyle(WayFindrDesignTokens.Colors.telemetryAccent)
                .frame(width: compact ? 28 : 36, height: compact ? 28 : 36)
                .background(WayFindrDesignTokens.Colors.telemetryAccent.opacity(0.18), in: Circle())
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(formattedDistance)
                    .font((compact ? Font.subheadline : Font.headline).weight(.heavy))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                Text(maneuver.instruction)
                    .font(compact ? .caption2.weight(.medium) : .subheadline)
                    .lineLimit(1)
                    .foregroundStyle(WayFindrDesignTokens.Colors.subtleText)
            }

            if maneuver.etaSeconds > 0 {
                Spacer(minLength: 6)
                Text(formattedETA)
                    .font(.caption.weight(.bold))
                    .monospacedDigit()
                    .foregroundStyle(WayFindrDesignTokens.Colors.nominalGreen)
            }
        }
        .padding(.horizontal, compact ? WayFindrDesignTokens.Spacing.sm : WayFindrDesignTokens.Spacing.md)
        .padding(.vertical, compact ? 6 : WayFindrDesignTokens.Spacing.xs + 2)
        .background(Color.black.opacity(0.36), in: Capsule())
        .wayFindrLiquidGlass(
            in: Capsule(),
            interactive: false,
            reduceShaders: reduceShaders
        )
        .overlay(Capsule().strokeBorder(WayFindrDesignTokens.Colors.surfaceHairline, lineWidth: 1))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Next Turn")
        .accessibilityValue("In \(formattedDistance), \(maneuver.instruction)")
    }
}

// MARK: - 7. Motion-Locked Hardware, TPMS Learn & Map Setup Sheet

public struct WayFindrHardwareSetupSheet: View {
    @ObservedObject public var hardwareCoordinator: WayFindrHardwareCoordinator
    @ObservedObject public var mapCoordinator: MapCoordinator
    @Environment(\.dismiss) private var dismiss

    @State private var wifiHost: String = "192.168.0.10"
    @State private var wifiPortText: String = "35000"
    @State private var wifiValidationError: String?
    @State private var eLocInput: String = ""
    @State private var eLocValidationMessage: String?
    @State private var isELocValid: Bool = false

    public init(
        hardwareCoordinator: WayFindrHardwareCoordinator,
        mapCoordinator: MapCoordinator
    ) {
        self.hardwareCoordinator = hardwareCoordinator
        self.mapCoordinator = mapCoordinator
    }

    private var isMotionLocked: Bool {
        hardwareCoordinator.motionLockPolicy.isInputLocked
    }

    public var body: some View {
        NavigationStack {
            List {
                if isMotionLocked {
                    Section {
                        Label(
                            "Setup controls are locked while speed exceeds 5 km/h.",
                            systemImage: "lock.shield.fill"
                        )
                        .foregroundStyle(WayFindrDesignTokens.Colors.warningAmber)
                        .font(.subheadline.weight(.semibold))
                    }
                }

                Section("Bosch TPMS (Passive BLE Learn Mode)") {
                    HStack {
                        Text("Bluetooth")
                        Spacer()
                        Text(hardwareCoordinator.tpmsManager.bluetoothState.rawValue.capitalized)
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: WayFindrDesignTokens.Spacing.sm) {
                        Button("Learn Front") {
                            hardwareCoordinator.beginTPMSLearnMode(for: .front)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isMotionLocked)

                        Button("Learn Rear") {
                            hardwareCoordinator.beginTPMSLearnMode(for: .rear)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isMotionLocked)

                        if case .scanningForUnpairedSensors = hardwareCoordinator.tpmsRegistry.discoveryState {
                            Button("Stop") {
                                hardwareCoordinator.stopTPMSLearnMode()
                            }
                            .buttonStyle(.bordered)
                        }
                    }

                    if case .scanningForUnpairedSensors(let targetPosition) = hardwareCoordinator.tpmsRegistry.discoveryState {
                        Text("Tip: Press the \(targetPosition.label.lowercased()) tire valve briefly (~1 PSI drop) to highlight its sensor below.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        if hardwareCoordinator.tpmsManager.learnInsights.isEmpty {
                            HStack(spacing: WayFindrDesignTokens.Spacing.xs) {
                                ProgressView()
                                Text("Listening passively for 0xFF BLE TPMS broadcasts…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            ForEach(hardwareCoordinator.tpmsManager.learnInsights) { insight in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(SanitizedHardwareLogger.redactIdentifier(insight.reading.sensorHexID))
                                                .font(.subheadline.monospaced().bold())
                                            if insight.isValveTapDetected {
                                                Label("VALVE TAP", systemImage: "checkmark.seal.fill")
                                                    .font(.caption2.weight(.heavy))
                                                    .foregroundStyle(WayFindrDesignTokens.Colors.nominalGreen)
                                            }
                                        }
                                        Text(
                                            String(
                                                format: "%.1f PSI • %d°C • RSSI %d dBm",
                                                insight.reading.pressurePSI,
                                                Int(insight.reading.temperatureCelsius.rounded()),
                                                insight.reading.rssi
                                            )
                                        )
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button("Assign \(targetPosition.label)") {
                                        hardwareCoordinator.assignLearnedTPMSSensor(
                                            hexID: insight.reading.sensorHexID,
                                            to: targetPosition
                                        )
                                    }
                                    .buttonStyle(.bordered)
                                    .disabled(isMotionLocked)
                                }
                            }
                        }
                    }
                }

                Section("OBD-II Read-Only Streamer (CAN Firewall Active)") {
                    ForEach(OBDTransportKind.allCases) { kind in
                        Button {
                            connectSelectedOBD(kind)
                        } label: {
                            HStack {
                                Text(kind.rawValue)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if hardwareCoordinator.activeTransportKind == kind && hardwareCoordinator.obdConnectionState != .disconnected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(WayFindrDesignTokens.Colors.nominalGreen)
                                        .accessibilityLabel("Active")
                                }
                            }
                        }
                        .disabled(isMotionLocked)
                    }

                    if hardwareCoordinator.activeTransportKind == .wifiTCP {
                        HStack {
                            TextField("Host IP (e.g. 192.168.0.10)", text: $wifiHost)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            TextField("Port", text: $wifiPortText)
                                .keyboardType(.numberPad)
                                .frame(width: 72)
                        }
                        .disabled(isMotionLocked)

                        if let wifiValidationError {
                            Label(wifiValidationError, systemImage: "exclamationmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(WayFindrDesignTokens.Colors.dangerCrimson)
                        }
                    }

                    if hardwareCoordinator.isSimulatorModeEnabled {
                        Toggle(
                            "Simulate Rear Tire Puncture (22.4 PSI Alert)",
                            isOn: Binding(
                                get: { hardwareCoordinator.isRearPunctureSimulated },
                                set: { hardwareCoordinator.setSimulatedRearPuncture($0) }
                            )
                        )
                    }

                    Button {
                        Task { await hardwareCoordinator.scanStoredDTCs() }
                    } label: {
                        Label("Scan Stored ECU Fault Codes (Mode 03 • Stationary Only)", systemImage: "stethoscope")
                    }
                    .disabled(hardwareCoordinator.effectiveSpeedKmh > 0.5)

                    if !hardwareCoordinator.storedDTCs.isEmpty {
                        ForEach(hardwareCoordinator.storedDTCs) { dtc in
                            Label(dtc.code, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(WayFindrDesignTokens.Colors.warningAmber)
                        }
                    }

                    if let notice = hardwareCoordinator.lastHardwareNotice {
                        Text(notice)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Navigation Map Engine") {
                    Picker(
                        "Map Engine",
                        selection: Binding(
                            get: { mapCoordinator.preferredEngine },
                            set: { mapCoordinator.selectEngine($0) }
                        )
                    ) {
                        ForEach(WayFindrMapEngine.allCases) { engine in
                            Text(engine.rawValue).tag(engine)
                        }
                    }
                    .disabled(isMotionLocked)

                    if mapCoordinator.preferredEngine == .mappls || mapCoordinator.activeEngine == .mappls {
                        HStack {
                            Text("Mappls Routing")
                            Spacer()
                            Button(mapCoordinator.mapplsProfile.displayName) {
                                mapCoordinator.toggleMapplsRoutingProfile()
                            }
                            .buttonStyle(.bordered)
                        }

                        HStack {
                            TextField("6-char Mappls eLoc Pin", text: $eLocInput)
                                .textInputAutocapitalization(.characters)
                                .autocorrectionDisabled()
                            Button("Validate") {
                                if let mappls = mapCoordinator.adapter(for: .mappls) as? MapplsAdapter {
                                    let valid = mappls.isValidELoc(eLocInput)
                                    isELocValid = valid
                                    eLocValidationMessage = valid
                                        ? "Valid Mappls eLoc pin ready for routing."
                                        : "Enter a valid 6-character alphanumeric eLoc pin."
                                }
                            }
                            .buttonStyle(.bordered)
                        }
                        .disabled(isMotionLocked)

                        if let eLocValidationMessage {
                            Label(
                                eLocValidationMessage,
                                systemImage: isELocValid ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
                            )
                            .font(.caption)
                            .foregroundStyle(isELocValid ? WayFindrDesignTokens.Colors.nominalGreen : WayFindrDesignTokens.Colors.dangerCrimson)
                        }
                    }
                }
            }
            .navigationTitle("Hardware & Navigation")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func connectSelectedOBD(_ kind: OBDTransportKind) {
        wifiValidationError = nil
        if kind == .wifiTCP {
            let trimmedHost = wifiHost.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedHost.isEmpty else {
                wifiValidationError = "Enter a valid Wi-Fi ELM327 IP address."
                return
            }
            guard let port = UInt16(wifiPortText), port > 0 else {
                wifiValidationError = "Port must be between 1 and 65535 (default 35000)."
                return
            }
            hardwareCoordinator.startOBD(transport: .wifiTCP, wifiHost: trimmedHost, wifiPort: port)
        } else {
            hardwareCoordinator.startOBD(transport: kind)
        }
    }
}

// MARK: - 8. SwiftData Garage & Ride Expense Sheet (Motion-Locked)

public struct WayFindrGarageSheet: View {
    public let isMotionLocked: Bool
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss

    @Query(sort: \MotorcycleProfile.updatedAt, order: .reverse)
    private var profiles: [MotorcycleProfile]

    @Query(sort: \RideExpenseEntry.date, order: .reverse)
    private var expenses: [RideExpenseEntry]

    @State private var selectedCategory: RideExpenseCategory = .fuel
    @State private var amountText: String = ""
    @State private var odometerText: String = ""
    @State private var fuelLitersText: String = ""
    @State private var notesText: String = ""
    @State private var formValidationError: String?

    public init(isMotionLocked: Bool) {
        self.isMotionLocked = isMotionLocked
    }

    private var totalSpend: Double {
        expenses.reduce(0.0) { $0 + $1.amount }
    }

    private var estimatedFuelEconomyKmPerLiter: Double? {
        let fuelLogs = expenses
            .filter { $0.category == .fuel && ($0.fuelLiters ?? 0) > 0 }
            .sorted { $0.odometerKm < $1.odometerKm }
        guard fuelLogs.count >= 2,
              let first = fuelLogs.first,
              let last = fuelLogs.last else {
            return nil
        }
        let distance = last.odometerKm - first.odometerKm
        let totalLiters = fuelLogs.dropFirst().compactMap(\.fuelLiters).reduce(0.0, +)
        guard distance > 0, totalLiters > 0 else { return nil }
        return distance / totalLiters
    }

    public var body: some View {
        NavigationStack {
            List {
                if isMotionLocked {
                    Section {
                        Label(
                            "Garage editing is locked while riding (> 5 km/h).",
                            systemImage: "lock.fill"
                        )
                        .foregroundStyle(WayFindrDesignTokens.Colors.warningAmber)
                    }
                }

                Section("Motorcycle Profile") {
                    if let bike = profiles.first {
                        VStack(alignment: .leading, spacing: WayFindrDesignTokens.Spacing.xxs) {
                            Text(bike.bikeName)
                                .font(.headline)
                            Text(
                                String(
                                    format: "Odometer: %.0f km • Cold PSI: %.0fF / %.0fR",
                                    bike.odometerKm,
                                    bike.targetFrontPSI,
                                    bike.targetRearPSI
                                )
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            Label(
                                String(
                                    format: "Next Service in %.0f km",
                                    max(0, bike.kilometersUntilNextService)
                                ),
                                systemImage: bike.kilometersUntilNextService <= 500 ? "wrench.and.screwdriver.fill" : "checkmark.circle.fill"
                            )
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(bike.kilometersUntilNextService <= 500 ? WayFindrDesignTokens.Colors.warningAmber : WayFindrDesignTokens.Colors.nominalGreen)
                        }
                    } else {
                        Button("Create Default Himalayan 450 Profile") {
                            let profile = MotorcycleProfile()
                            modelContext.insert(profile)
                        }
                        .disabled(isMotionLocked)
                    }
                }

                Section("Summary") {
                    HStack {
                        Text("Total Logged Spend")
                        Spacer()
                        Text(String(format: "₹%.0f", totalSpend))
                            .font(.headline.monospacedDigit())
                    }
                    if let kmpl = estimatedFuelEconomyKmPerLiter {
                        HStack {
                            Text("Avg. Fuel Economy")
                            Spacer()
                            Text(String(format: "%.1f km/L", kmpl))
                                .font(.headline.monospacedDigit())
                                .foregroundStyle(WayFindrDesignTokens.Colors.nominalGreen)
                        }
                    }
                }

                Section("Log Ride Expense") {
                    Picker("Category", selection: $selectedCategory) {
                        ForEach(RideExpenseCategory.allCases) { cat in
                            Label(cat.rawValue, systemImage: cat.symbolName).tag(cat)
                        }
                    }
                    TextField("Amount (INR)", text: $amountText)
                        .keyboardType(.decimalPad)
                    TextField("Odometer (km)", text: $odometerText)
                        .keyboardType(.decimalPad)
                    if selectedCategory == .fuel {
                        TextField("Fuel Liters (optional)", text: $fuelLitersText)
                            .keyboardType(.decimalPad)
                    }
                    TextField("Notes", text: $notesText)

                    if let formValidationError {
                        Label(formValidationError, systemImage: "exclamationmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(WayFindrDesignTokens.Colors.dangerCrimson)
                    }

                    Button("Save Entry") {
                        saveExpenseEntry()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isMotionLocked)
                }
                .disabled(isMotionLocked)

                Section("History") {
                    if expenses.isEmpty {
                        Text("No ride expenses logged yet.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(expenses) { entry in
                            HStack {
                                Image(systemName: entry.category.symbolName)
                                    .foregroundStyle(WayFindrDesignTokens.Colors.telemetryAccent)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.category.rawValue)
                                        .font(.subheadline.weight(.semibold))
                                    Text(
                                        "\(Int(entry.odometerKm)) km • \(entry.date.formatted(date: .abbreviated, time: .omitted))"
                                    )
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(String(format: "₹%.0f", entry.amount))
                                    .font(.subheadline.weight(.bold).monospacedDigit())
                            }
                        }
                        .onDelete(perform: deleteExpenses)
                    }
                }
            }
            .navigationTitle("WayFindr Garage")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func saveExpenseEntry() {
        formValidationError = nil
        guard let amount = Double(amountText), amount > 0 else {
            formValidationError = "Enter a valid positive amount in INR."
            return
        }
        if !odometerText.isEmpty, Double(odometerText) == nil {
            formValidationError = "Odometer must be a numeric kilometer value."
            return
        }
        if selectedCategory == .fuel && !fuelLitersText.isEmpty,
           (Double(fuelLitersText) ?? -1) <= 0 {
            formValidationError = "Fuel liters must be a positive number."
            return
        }

        let odometer = Double(odometerText) ?? profiles.first?.odometerKm ?? 0.0
        let liters = Double(fuelLitersText)

        let entry = RideExpenseEntry(
            category: selectedCategory,
            amount: amount,
            odometerKm: odometer,
            fuelLiters: liters,
            notes: notesText.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        modelContext.insert(entry)

        if let bike = profiles.first, odometer > bike.odometerKm {
            bike.odometerKm = odometer
            bike.updatedAt = Date()
        }

        amountText = ""
        odometerText = ""
        fuelLitersText = ""
        notesText = ""
    }

    private func deleteExpenses(at offsets: IndexSet) {
        guard !isMotionLocked else { return }
        for index in offsets {
            modelContext.delete(expenses[index])
        }
    }
}

// MARK: - 9. Landscape-First Dual-Viewport Cockpit Root View

public struct WayFindrCockpitRootView: View {
    /// Deliberately NOT `@ObservedObject`: high-frequency GPS `cameraState` and ~120 ms
    /// OBD/simulator/TPMS ticks used to re-evaluate this entire ~700-line cockpit root view.
    /// High-frequency updates are isolated in `WayFindrLive*` leaf views and `WayFindrMapCanvas`;
    /// the root tracks only low-frequency UI flags via de-duplicated `onReceive` subscriptions.
    public let mapCoordinator: MapCoordinator
    public let hardwareCoordinator: WayFindrHardwareCoordinator

    @State private var liveMotionLocked = false
    @State private var liveTireAlert = false
    @State private var liveSimulatorMode = false
    @State private var liveReduceShaders = false
    @State private var liveTripperProjecting = false
    @State private var liveOfflineFailover = false
    @State private var liveFollowLocked = true
    @State private var liveActiveEngine: WayFindrMapEngine = .mapLibreOSM
    @State private var liveMapplsProfile: MapplsRoutingProfile = .biking
    /// Stored as `@State` (not `@StateObject`) so 1 Hz H.264/RTP metric ticks do not re-render
    /// the entire cockpit root; `WayFindrLiveTripperChip` & `WayFindrTripperDashSheet` observe it directly.
    @State private var tripperDash = TripperDashSessionCoordinator()

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @StateObject private var osmManager = WayFindrOSMManager()
    @StateObject private var localizer = WayFindrLocalizer()
    @StateObject private var infoRing = WayFindrInfoRingController()
    @StateObject private var mediaCall = WayFindrMediaCallController()
    @StateObject private var joystick = WayFindrJoystickController()
    @StateObject private var voiceAssistant = WayFindrVoiceAssistantBridge()
    @StateObject private var wallpaperStore = WayFindrWallpaperStore()

    @State private var layoutMode: WayFindrCockpitLayoutMode = .roundTFT526x300
    @State private var activeManeuver: NavigationManeuver
    @State private var isHardwareSheetPresented = false
    @State private var isGarageSheetPresented = false
    @State private var isOSMSheetPresented = false
    @State private var isDashSettingsPresented = false
    @State private var isHelpSheetPresented = false
    @State private var isTripperSheetPresented = false
    @State private var isPocketLockActive = false
    @State private var isGPXImporterPresented = false
    @State private var bannerMessage: String?

    public init(
        mapCoordinator: MapCoordinator,
        hardwareCoordinator: WayFindrHardwareCoordinator,
        initialManeuver: NavigationManeuver = NavigationManeuver(
            instruction: "Continue on NH 48 toward Lonavala",
            distanceMeters: 650,
            symbolName: "arrow.up",
            etaSeconds: 1620
        )
    ) {
        self.mapCoordinator = mapCoordinator
        self.hardwareCoordinator = hardwareCoordinator
        _activeManeuver = State(initialValue: initialManeuver)
    }

    private var reduceGlassShaders: Bool {
        liveReduceShaders
    }

    private var isMotionLocked: Bool {
        liveMotionLocked
    }

    public var body: some View {
        ZStack {
            Group {
                switch layoutMode {
                case .roundTFT526x300:
                    roundTFTStageView
                case .fullScreenPhone:
                    fullScreenCockpitView
                }
            }

            if isPocketLockActive {
                WayFindrLivePocketLockOverlay(
                    hardware: hardwareCoordinator,
                    localizer: localizer
                ) {
                    isPocketLockActive = false
                }
                .transition(.opacity)
                .zIndex(100)
            }
        }
        .focusable()
        .onKeyPress { press in
            joystick.handleKeyPress(press.key) ? .handled : .ignored
        }
        .onAppear {
            mapCoordinator.updateFraming(layoutMode.mapFraming)
            joystick.onCommand = { command in
                handleJoystickCommand(command)
            }
            infoRing.refreshEnvironment(
                latitude: mapCoordinator.cameraState.latitude,
                longitude: mapCoordinator.cameraState.longitude,
                force: false
            )
            configureTripperDashBridge()
        }
        .onChange(of: layoutMode) { _, newMode in
            mapCoordinator.updateFraming(newMode.mapFraming)
        }
        // `@Published` emits on willSet, so hop one run-loop turn to read the committed values.
        .onReceive(hardwareCoordinator.$obdSnapshot.receive(on: RunLoop.main)) { _ in
            mapCoordinator.currentVehicleSpeedKmh = hardwareCoordinator.effectiveSpeedKmh
            let locked = hardwareCoordinator.motionLockPolicy.isInputLocked
            if locked != liveMotionLocked { liveMotionLocked = locked }
        }
        .onReceive(
            hardwareCoordinator.$frontTPMS.map { _ in () }
                .merge(with: hardwareCoordinator.$rearTPMS.map { _ in () })
                .receive(on: RunLoop.main)
        ) { _ in
            let alert = hardwareCoordinator.tpmsManager.hasActiveTireAlert
            if alert != liveTireAlert { liveTireAlert = alert }
        }
        .onReceive(hardwareCoordinator.$isSimulatorModeEnabled.removeDuplicates()) { enabled in
            liveSimulatorMode = enabled
        }
        .onReceive(hardwareCoordinator.thermalMonitor.$thermalState.removeDuplicates()) { state in
            // Previously read without observing the thermal monitor, so it only refreshed by accident.
            liveReduceShaders = (state == .serious || state == .critical)
            tripperDash.applyThermalState(state)
        }
        .onReceive(tripperDash.$phase.map(\.isProjecting).removeDuplicates()) { projecting in
            liveTripperProjecting = projecting
        }
        .onReceive(mapCoordinator.$isOfflineFailoverActive.removeDuplicates()) { offline in
            liveOfflineFailover = offline
        }
        .onReceive(mapCoordinator.$isFollowLocked.removeDuplicates()) { locked in
            liveFollowLocked = locked
        }
        .onReceive(mapCoordinator.$activeEngine.removeDuplicates()) { engine in
            liveActiveEngine = engine
        }
        .onReceive(mapCoordinator.$mapplsProfile.removeDuplicates()) { profile in
            liveMapplsProfile = profile
        }
        .sheet(isPresented: $isHardwareSheetPresented) {
            WayFindrHardwareSetupSheet(
                hardwareCoordinator: hardwareCoordinator,
                mapCoordinator: mapCoordinator
            )
        }
        .sheet(isPresented: $isGarageSheetPresented) {
            WayFindrGarageSheet(isMotionLocked: isMotionLocked)
        }
        .sheet(isPresented: $isOSMSheetPresented) {
            WayFindrOSMSearchSheet(
                osmManager: osmManager,
                mapCoordinator: mapCoordinator,
                isMotionLocked: isMotionLocked
            ) { maneuver in
                activeManeuver = maneuver
                bannerMessage = osmManager.statusMessage ?? "OpenStreetMap route active."
            }
        }
        .sheet(isPresented: $isDashSettingsPresented) {
            WayFindrDashCustomizationSheet(
                localizer: localizer,
                wallpaperStore: wallpaperStore,
                joystick: joystick,
                voiceAssistant: voiceAssistant,
                mediaCall: mediaCall,
                infoRing: infoRing,
                mapCoordinate: RouteCoordinate(
                    latitude: mapCoordinator.cameraState.latitude,
                    longitude: mapCoordinator.cameraState.longitude
                ),
                isMotionLocked: isMotionLocked
            )
        }
        .sheet(isPresented: $isHelpSheetPresented) {
            WayFindrHelpSheet(localizer: localizer)
        }
        .sheet(isPresented: $isTripperSheetPresented) {
            WayFindrTripperDashSheet(
                tripperDash: tripperDash,
                obdTransportKind: hardwareCoordinator.activeTransportKind,
                isMotionLocked: isMotionLocked
            )
        }
        .fileImporter(
            isPresented: $isGPXImporterPresented,
            allowedContentTypes: [.wayFindrGPX, .xml],
            allowsMultipleSelection: false
        ) { result in
            handleGPXImportResult(result)
        }
    }

    // MARK: 526x300 Royal Enfield Himalayan 450 Round TFT Cockpit Stage

    private var roundTFTStageView: some View {
        GeometryReader { proxy in
            let targetSize = WayFindrSafetyConstants.roundTFTViewportSize
            let horizontalScale = (proxy.size.width - WayFindrDesignTokens.Spacing.lg) / targetSize.width
            let verticalScale = (proxy.size.height - 116) / targetSize.height
            let scale = min(1.0, max(0.5, min(horizontalScale, verticalScale)))
            let tftShape = RoundedRectangle(cornerRadius: WayFindrDesignTokens.Radius.roundTFT, style: .continuous)

            ZStack {
                WayFindrDesignTokens.Colors.cockpitBackdrop
                    .ignoresSafeArea()

                VStack(spacing: WayFindrDesignTokens.Spacing.sm + 2) {
                    // 526x300 Round/Pill TFT Viewport Frame
                    ZStack {
                        if wallpaperStore.mode == .mapOnly {
                            WayFindrMapCanvas(coordinator: mapCoordinator)
                                .clipShape(tftShape)
                        } else {
                            WayFindrDynamicWallpaperView(
                                wallpaperStore: wallpaperStore,
                                weatherCondition: infoRing.snapshot.weatherCondition,
                                reduceShaders: reduceGlassShaders
                            )
                            .clipShape(tftShape)
                        }

                        // Measured edge contrast scrims for legibility over daytime maps
                        VStack(spacing: 0) {
                            LinearGradient(
                                colors: [WayFindrDesignTokens.Colors.mapOverlayScrim, .clear],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .frame(height: 68)
                            Spacer()
                            LinearGradient(
                                colors: [.clear, WayFindrDesignTokens.Colors.mapOverlayScrim],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .frame(height: 98)
                        }
                        .allowsHitTesting(false)
                        .clipShape(tftShape)

                        VStack(spacing: WayFindrDesignTokens.Spacing.xxs) {
                            WayFindrInfoRingView(
                                snapshot: infoRing.snapshot,
                                compact: true,
                                reduceShaders: reduceGlassShaders
                            )
                            .padding(.horizontal, 48)
                            .padding(.top, 8)

                            WayFindrDashNavigationCard(
                                maneuver: activeManeuver,
                                etaLabel: localizer.t(.arrival),
                                timeLeftLabel: localizer.t(.timeLeft),
                                compact: true,
                                reduceShaders: reduceGlassShaders
                            )
                            .padding(.horizontal, 36)

                            Spacer(minLength: 2)

                            HStack(alignment: .bottom, spacing: WayFindrDesignTokens.Spacing.xs) {
                                WayFindrLiveTachometer(
                                    hardware: hardwareCoordinator,
                                    compact: true,
                                    reduceShaders: reduceGlassShaders
                                )
                                .frame(width: 170)

                                Spacer(minLength: 4)

                                VStack(alignment: .trailing, spacing: 4) {
                                    WayFindrDashMediaCallCard(
                                        mediaCall: mediaCall,
                                        localizer: localizer,
                                        compact: true,
                                        reduceShaders: reduceGlassShaders
                                    )

                                    WayFindrLiveTPMSCards(
                                        hardware: hardwareCoordinator,
                                        compact: true,
                                        reduceShaders: reduceGlassShaders
                                    )
                                }
                            }
                            .padding(.horizontal, WayFindrDesignTokens.Spacing.lg)

                            WayFindrLiveOBDStrip(
                                hardware: hardwareCoordinator,
                                compact: true,
                                reduceShaders: reduceGlassShaders
                            )
                            .padding(.bottom, 8)
                        }
                        .dynamicTypeSize(.small ... .large)
                    }
                    .frame(width: targetSize.width, height: targetSize.height)
                    .clipShape(tftShape)
                    .overlay(
                        tftShape
                            .strokeBorder(
                                liveTireAlert
                                    ? WayFindrDesignTokens.Colors.dangerCrimson
                                    : Color.white.opacity(0.32),
                                lineWidth: 3
                            )
                    )
                    .shadow(color: Color.black.opacity(0.65), radius: 18, y: 8)
                    .scaleEffect(scale)
                    .frame(width: targetSize.width * scale, height: targetSize.height * scale)

                    if let bannerMessage {
                        statusToast(bannerMessage)
                    }

                    cockpitActionDeck
                }
                .padding(.horizontal, WayFindrDesignTokens.Spacing.md)
                .padding(.vertical, WayFindrDesignTokens.Spacing.xs)
            }
        }
    }

    // MARK: Full-Screen iPhone Liquid Glass Dashboard

    private var fullScreenCockpitView: some View {
        ZStack {
            if wallpaperStore.mode == .mapOnly {
                WayFindrMapCanvas(coordinator: mapCoordinator)
                    .ignoresSafeArea()
            } else {
                WayFindrDynamicWallpaperView(
                    wallpaperStore: wallpaperStore,
                    weatherCondition: infoRing.snapshot.weatherCondition,
                    reduceShaders: reduceGlassShaders
                )
                .ignoresSafeArea()
            }

            // Edge contrast scrims (non-interactive) keeping map gestures untouched
            VStack(spacing: 0) {
                LinearGradient(
                    colors: [WayFindrDesignTokens.Colors.mapOverlayScrim, .clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 124)
                Spacer()
                LinearGradient(
                    colors: [.clear, WayFindrDesignTokens.Colors.mapOverlayScrim],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 184)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)

            VStack(spacing: WayFindrDesignTokens.Spacing.xs) {
                WayFindrInfoRingView(
                    snapshot: infoRing.snapshot,
                    compact: false,
                    reduceShaders: reduceGlassShaders
                )

                HStack(alignment: .top, spacing: WayFindrDesignTokens.Spacing.xs + 2) {
                    WayFindrDashNavigationCard(
                        maneuver: activeManeuver,
                        etaLabel: localizer.t(.arrival),
                        timeLeftLabel: localizer.t(.timeLeft),
                        compact: false,
                        reduceShaders: reduceGlassShaders
                    )

                    Spacer(minLength: WayFindrDesignTokens.Spacing.xs)

                    WayFindrGlassContainer(spacing: WayFindrDesignTokens.Spacing.xs) {
                        HStack(spacing: WayFindrDesignTokens.Spacing.xs) {
                            WayFindrLiveTripperChip(
                                tripperDash: tripperDash,
                                reduceShaders: reduceGlassShaders
                            )

                            if liveOfflineFailover {
                                statusChip(
                                    title: "OSM Offline",
                                    systemImage: "wifi.slash",
                                    tint: WayFindrDesignTokens.Colors.warningAmber
                                )
                            }

                            if reduceGlassShaders {
                                statusChip(
                                    title: "Thermal",
                                    systemImage: "thermometer.sun.fill",
                                    tint: WayFindrDesignTokens.Colors.dangerCrimson
                                )
                            }

                            Button {
                                guard !isMotionLocked else {
                                    bannerMessage = localizer.t(.lockedWhileRiding)
                                    return
                                }
                                isHelpSheetPresented = true
                            } label: {
                                Image(systemName: "questionmark")
                                    .font(.subheadline.weight(.heavy))
                                    .frame(width: 48, height: 48)
                            }
                            .buttonStyle(WayFindrGloveButtonStyle(reduceShaders: reduceGlassShaders))
                            .accessibilityLabel(localizer.t(.helpTitle))
                        }
                    }
                }

                if let bannerMessage {
                    statusToast(bannerMessage)
                }

                Spacer()

                WayFindrGlassContainer(spacing: WayFindrDesignTokens.Spacing.sm) {
                    VStack(spacing: WayFindrDesignTokens.Spacing.xs + 2) {
                        HStack(alignment: .bottom, spacing: WayFindrDesignTokens.Spacing.sm) {
                            WayFindrLiveTachometer(
                                hardware: hardwareCoordinator,
                                compact: false,
                                reduceShaders: reduceGlassShaders
                            )
                            .frame(maxWidth: 268)

                            Spacer()

                            VStack(alignment: .trailing, spacing: WayFindrDesignTokens.Spacing.xs) {
                                WayFindrDashMediaCallCard(
                                    mediaCall: mediaCall,
                                    localizer: localizer,
                                    compact: false,
                                    reduceShaders: reduceGlassShaders
                                )

                                WayFindrLiveTPMSCards(
                                    hardware: hardwareCoordinator,
                                    compact: false,
                                    reduceShaders: reduceGlassShaders
                                )

                                WayFindrLiveOBDStrip(
                                    hardware: hardwareCoordinator,
                                    compact: false,
                                    reduceShaders: reduceGlassShaders
                                )
                            }
                        }

                        cockpitActionDeck
                    }
                }
            }
            .padding(.horizontal, WayFindrDesignTokens.Spacing.md)
            .padding(.vertical, WayFindrDesignTokens.Spacing.sm)
        }
    }

    // MARK: Status Chips, Dismissible Toast & Glove-Safe Action Deck

    @ViewBuilder
    private func statusChip(title: String, systemImage: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.caption.weight(.bold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(title)
                .font(.caption.weight(.bold))
                .foregroundStyle(tint)
        }
        .padding(.horizontal, WayFindrDesignTokens.Spacing.sm)
        .padding(.vertical, WayFindrDesignTokens.Spacing.xs)
        .background(Color.black.opacity(0.36), in: Capsule())
        .wayFindrLiquidGlass(in: Capsule(), interactive: false, reduceShaders: reduceGlassShaders)
        .overlay(Capsule().strokeBorder(tint.opacity(0.65), lineWidth: 1))
    }

    @ViewBuilder
    private func statusToast(_ message: String) -> some View {
        HStack(spacing: WayFindrDesignTokens.Spacing.xs) {
            Image(systemName: "info.circle.fill")
                .font(.caption)
                .foregroundStyle(WayFindrDesignTokens.Colors.telemetryAccent)
                .accessibilityHidden(true)
            Text(message)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(2)
            Button {
                bannerMessage = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(WayFindrDesignTokens.Colors.subtleText)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss notification")
        }
        .padding(.horizontal, WayFindrDesignTokens.Spacing.sm)
        .padding(.vertical, WayFindrDesignTokens.Spacing.xs)
        .background(Color.black.opacity(0.48), in: Capsule())
        .wayFindrLiquidGlass(in: Capsule(), interactive: false, reduceShaders: reduceGlassShaders)
        .overlay(Capsule().strokeBorder(WayFindrDesignTokens.Colors.surfaceHairline, lineWidth: 1))
    }

    private var cockpitActionDeck: some View {
        WayFindrGlassContainer(spacing: WayFindrDesignTokens.Spacing.xs) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: WayFindrDesignTokens.Spacing.xs) {
                    gloveButton(
                        title: layoutMode == .roundTFT526x300 ? "Full Phone" : "526×300 TFT",
                        systemImage: layoutMode == .roundTFT526x300 ? "iphone.landscape" : "gauge.with.dots.needle.67percent",
                        accessibilityHint: "Switches between 526 by 300 round TFT framing and full-screen phone cockpit"
                    ) {
                        if reduceMotion {
                            layoutMode = (layoutMode == .roundTFT526x300) ? .fullScreenPhone : .roundTFT526x300
                        } else {
                            withAnimation(WayFindrDesignTokens.Motion.uiTransition) {
                                layoutMode = (layoutMode == .roundTFT526x300) ? .fullScreenPhone : .roundTFT526x300
                            }
                        }
                    }

                    if !liveFollowLocked {
                        gloveButton(
                            title: "Recenter",
                            systemImage: "location.north.fill",
                            accentColor: WayFindrDesignTokens.Colors.telemetryAccent,
                            accessibilityHint: "Recenters map on rider location"
                        ) {
                            mapCoordinator.recenterOnRider()
                        }
                    }

                    if liveActiveEngine == .mappls {
                        gloveButton(
                            title: liveMapplsProfile.displayName,
                            systemImage: liveMapplsProfile == .biking ? "bicycle" : "car.fill",
                            accessibilityHint: "Toggles Mappls two-wheeler and four-wheeler routing"
                        ) {
                            mapCoordinator.toggleMapplsRoutingProfile()
                        }
                    }

                    gloveButton(
                        title: liveTripperProjecting ? "TFT Live" : "Tripper TFT",
                        systemImage: liveTripperProjecting ? "dot.radiowaves.left.and.right" : "display",
                        accentColor: liveTripperProjecting ? WayFindrDesignTokens.Colors.nominalGreen : WayFindrDesignTokens.Colors.telemetryAccent,
                        accessibilityHint: "Connects to Royal Enfield K1G Tripper Dash over Wi-Fi or runs 526 by 300 H.264 RTP loopback demo"
                    ) {
                        isTripperSheetPresented = true
                    }

                    gloveButton(
                        title: liveSimulatorMode ? "Stop Sim" : "Sherpa Sim",
                        systemImage: liveSimulatorMode ? "stop.circle.fill" : "play.circle.fill",
                        accentColor: liveSimulatorMode ? WayFindrDesignTokens.Colors.warningAmber : WayFindrDesignTokens.Colors.nominalGreen,
                        accessibilityHint: "Toggles offline Royal Enfield Sherpa 450 telemetry simulator"
                    ) {
                        if hardwareCoordinator.isSimulatorModeEnabled {
                            hardwareCoordinator.stopOBD()
                        } else {
                            hardwareCoordinator.startOBD(transport: .sherpa450Simulator)
                        }
                    }

                    gloveButton(
                        title: isMotionLocked ? "OSM Locked" : "OSM",
                        systemImage: isMotionLocked ? "lock.fill" : "globe.asia.australia.fill",
                        accentColor: isMotionLocked ? WayFindrDesignTokens.Colors.warningAmber : WayFindrDesignTokens.Colors.telemetryAccent,
                        accessibilityHint: isMotionLocked ? "Locked while riding above 5 km/h" : "Opens OpenStreetMap styles, destination search, nearby rider POIs, and offline downloads"
                    ) {
                        guard !isMotionLocked else {
                            bannerMessage = "OpenStreetMap search is locked above 5 km/h."
                            return
                        }
                        isOSMSheetPresented = true
                    }

                    gloveButton(
                        title: isMotionLocked ? "GPX Locked" : "GPX",
                        systemImage: isMotionLocked ? "lock.fill" : "point.topleft.down.curvedto.point.bottomright.up",
                        accentColor: isMotionLocked ? WayFindrDesignTokens.Colors.warningAmber : nil,
                        accessibilityHint: isMotionLocked ? "Locked while riding above 5 km/h" : "Imports a GPX route file"
                    ) {
                        guard !isMotionLocked else {
                            bannerMessage = "GPX import is locked above 5 km/h."
                            return
                        }
                        isGPXImporterPresented = true
                    }

                    gloveButton(
                        title: isMotionLocked ? "Setup Locked" : "Hardware",
                        systemImage: isMotionLocked ? "lock.fill" : "antenna.radiowaves.left.and.right",
                        accentColor: isMotionLocked ? WayFindrDesignTokens.Colors.warningAmber : nil,
                        accessibilityHint: isMotionLocked ? "Locked while riding above 5 km/h" : "Opens TPMS Learn Mode, OBD-II, and map settings"
                    ) {
                        guard !isMotionLocked else {
                            bannerMessage = "Hardware setup is locked above 5 km/h."
                            return
                        }
                        isHardwareSheetPresented = true
                    }

                    gloveButton(
                        title: localizer.t(.voiceAssistant),
                        systemImage: "waveform.circle.fill",
                        accentColor: WayFindrDesignTokens.Colors.telemetryAccent,
                        accessibilityHint: "Triggers Siri or Google Gemini voice assistant"
                    ) {
                        voiceAssistant.triggerVoiceAssistant(currentSpeedKmh: hardwareCoordinator.effectiveSpeedKmh)
                        bannerMessage = voiceAssistant.lastVoiceStatus
                    }

                    gloveButton(
                        title: localizer.t(.pocketLock),
                        systemImage: "lock.iphone",
                        accessibilityHint: "Enables true-black OLED Pocket Lock mode"
                    ) {
                        isPocketLockActive = true
                    }

                    gloveButton(
                        title: isMotionLocked ? "Dash Locked" : localizer.t(.dashSettings),
                        systemImage: isMotionLocked ? "lock.fill" : "slider.horizontal.3",
                        accentColor: isMotionLocked ? WayFindrDesignTokens.Colors.warningAmber : nil,
                        accessibilityHint: "Opens wallpaper editor, handlebar joystick profiles, and 10-language selector"
                    ) {
                        guard !isMotionLocked else {
                            bannerMessage = localizer.t(.lockedWhileRiding)
                            return
                        }
                        isDashSettingsPresented = true
                    }

                    gloveButton(
                        title: "?",
                        systemImage: "questionmark.circle.fill",
                        accessibilityHint: "Opens contextual help guide"
                    ) {
                        guard !isMotionLocked else {
                            bannerMessage = localizer.t(.lockedWhileRiding)
                            return
                        }
                        isHelpSheetPresented = true
                    }

                    gloveButton(
                        title: isMotionLocked ? "Garage Locked" : "Garage",
                        systemImage: isMotionLocked ? "lock.fill" : "wrench.and.screwdriver.fill",
                        accentColor: isMotionLocked ? WayFindrDesignTokens.Colors.warningAmber : nil,
                        accessibilityHint: isMotionLocked ? "Locked while riding above 5 km/h" : "Opens motorcycle profile and expense tracker"
                    ) {
                        guard !isMotionLocked else {
                            bannerMessage = "Garage editing is locked above 5 km/h."
                            return
                        }
                        isGarageSheetPresented = true
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func gloveButton(
        title: String,
        systemImage: String,
        accentColor: Color? = nil,
        accessibilityHint: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.caption.weight(.bold))
                    .accessibilityHidden(true)
                Text(title)
                    .font(.caption.weight(.bold))
                    .lineLimit(1)
            }
            .padding(.horizontal, WayFindrDesignTokens.Spacing.sm + 2)
        }
        .buttonStyle(WayFindrGloveButtonStyle(reduceShaders: reduceGlassShaders, accentColor: accentColor))
        .accessibilityLabel(title)
        .accessibilityHint(accessibilityHint)
    }

    private func handleJoystickCommand(_ command: JoystickCommand) {
        if isPocketLockActive {
            if command == .voiceAssistant {
                voiceAssistant.triggerVoiceAssistant(currentSpeedKmh: hardwareCoordinator.effectiveSpeedKmh)
            }
            return
        }

        if mediaCall.callState.isCallVisible {
            switch command {
            case .confirm:
                mediaCall.answerIncomingCall()
                return
            case .back:
                mediaCall.hangUpCurrentCall()
                return
            default:
                break
            }
        }

        switch command {
        case .voiceAssistant:
            voiceAssistant.triggerVoiceAssistant(currentSpeedKmh: hardwareCoordinator.effectiveSpeedKmh)
            bannerMessage = voiceAssistant.lastVoiceStatus
        case .zoomIn:
            var cam = mapCoordinator.cameraState
            cam.canonicalZoom = min(20.0, cam.canonicalZoom + 1.0)
            mapCoordinator.currentAdapter.applyCamera(cam, animated: true)
        case .zoomOut:
            var cam = mapCoordinator.cameraState
            cam.canonicalZoom = max(2.0, cam.canonicalZoom - 1.0)
            mapCoordinator.currentAdapter.applyCamera(cam, animated: true)
        case .confirm:
            if joystick.activeContext == .music {
                mediaCall.togglePlayPause()
            } else if !mapCoordinator.isFollowLocked {
                mapCoordinator.recenterOnRider()
            } else {
                mediaCall.togglePlayPause()
            }
        case .left:
            if joystick.activeContext == .music || joystick.selectedProfile == .compactMediaNav {
                mediaCall.previousTrack()
            } else {
                var cam = mapCoordinator.cameraState
                cam.longitude = max(-180.0, cam.longitude - 0.004)
                mapCoordinator.currentAdapter.applyCamera(cam, animated: true)
            }
        case .right:
            if joystick.activeContext == .music || joystick.selectedProfile == .compactMediaNav {
                mediaCall.nextTrack()
            } else {
                var cam = mapCoordinator.cameraState
                cam.longitude = min(180.0, cam.longitude + 0.004)
                mapCoordinator.currentAdapter.applyCamera(cam, animated: true)
            }
        case .up:
            var cam = mapCoordinator.cameraState
            cam.latitude = min(85.0, cam.latitude + 0.004)
            mapCoordinator.currentAdapter.applyCamera(cam, animated: true)
        case .down:
            var cam = mapCoordinator.cameraState
            cam.latitude = max(-85.0, cam.latitude - 0.004)
            mapCoordinator.currentAdapter.applyCamera(cam, animated: true)
        case .back:
            isHardwareSheetPresented = false
            isGarageSheetPresented = false
            isOSMSheetPresented = false
            isDashSettingsPresented = false
            isHelpSheetPresented = false
            isTripperSheetPresented = false
        case .nextContext:
            bannerMessage = "Joystick mode: \(joystick.activeContext.rawValue)"
        }
    }

    private func configureTripperDashBridge() {
        tripperDash.frameDataProvider = {
            let routeCoords = mapCoordinator.activeRoute?.coordinates.map { ($0.latitude, $0.longitude) } ?? []
            return TripperCockpitFrameData(
                speedKmh: hardwareCoordinator.effectiveSpeedKmh,
                rpm: hardwareCoordinator.obdSnapshot.engineRPM,
                gear: hardwareCoordinator.simulatedGear,
                coolantC: hardwareCoordinator.obdSnapshot.coolantTempCelsius,
                voltageV: hardwareCoordinator.obdSnapshot.batteryVoltage,
                frontPSI: hardwareCoordinator.frontTPMS?.pressurePSI,
                rearPSI: hardwareCoordinator.rearTPMS?.pressurePSI,
                hasTireAlert: hardwareCoordinator.tpmsManager.hasActiveTireAlert,
                maneuverInstruction: activeManeuver.instruction,
                maneuverDistanceMeters: activeManeuver.distanceMeters,
                etaSeconds: activeManeuver.etaSeconds,
                bearingDegrees: mapCoordinator.cameraState.bearing,
                routePoints: routeCoords,
                riderLat: mapCoordinator.cameraState.latitude,
                riderLon: mapCoordinator.cameraState.longitude,
                nowPlayingTitle: mediaCall.media.title,
                batteryPercent: infoRing.snapshot.batteryPercent,
                isDemoMode: tripperDash.phase == .demoLoopback
            )
        }
        tripperDash.maneuverProvider = { activeManeuver }
        tripperDash.mediaProvider = { mediaCall.media }
        tripperDash.callStateProvider = { mediaCall.callState }
        tripperDash.infoRingProvider = { infoRing.snapshot }
        tripperDash.onBikeButtonCommand = { command in
            joystick.dispatch(command)
        }
        tripperDash.onBikeMediaButton = { button in
            switch button {
            case .playPause:
                mediaCall.togglePlayPause()
            case .nextTrack:
                mediaCall.nextTrack()
            case .prevTrack:
                mediaCall.previousTrack()
            case .removeWaypoint:
                bannerMessage = "Bike switchgear requested waypoint skip."
            case .volumeUp, .volumeDown:
                bannerMessage = "Bike switchgear: \(button.label)"
            default:
                break
            }
        }
    }

    private func handleGPXImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let firstURL = urls.first else { return }
            do {
                let route = try WayFindrGPXParser.parse(fileURL: firstURL)
                mapCoordinator.setRoute(route)
                bannerMessage = "Loaded GPX '\(route.name)' (\(route.coordinates.count) pts)."
            } catch {
                bannerMessage = error.localizedDescription
            }
        case .failure(let error):
            bannerMessage = error.localizedDescription
        }
    }
}


// MARK: - 10. Isolated High-Frequency Telemetry Leaf Views (Render-Cost Isolation)
//
// Only these small views observe `WayFindrHardwareCoordinator`, so a ~8 Hz OBD/simulator tick
// re-renders a tachometer / TPMS card / OBD strip instead of the whole cockpit root.
// `.equatable()` additionally skips body work when the rendered values did not change.

private struct WayFindrLiveTachometer: View {
    @ObservedObject var hardware: WayFindrHardwareCoordinator
    let compact: Bool
    let reduceShaders: Bool

    var body: some View {
        Sherpa450TachometerView(
            rpm: hardware.obdSnapshot.engineRPM,
            speedKmh: hardware.effectiveSpeedKmh,
            gear: hardware.simulatedGear,
            compact: compact,
            reduceShaders: reduceShaders
        )
        .equatable()
    }
}

private struct WayFindrLiveTPMSCards: View {
    @ObservedObject var hardware: WayFindrHardwareCoordinator
    let compact: Bool
    let reduceShaders: Bool

    var body: some View {
        TPMSPressureCardsView(
            frontReading: hardware.frontTPMS,
            rearReading: hardware.rearTPMS,
            isFrontStale: hardware.tpmsManager.isFrontReadingStale,
            isRearStale: hardware.tpmsManager.isRearReadingStale,
            compact: compact,
            reduceShaders: reduceShaders
        )
        .equatable()
    }
}

private struct WayFindrLiveOBDStrip: View {
    @ObservedObject var hardware: WayFindrHardwareCoordinator
    let compact: Bool
    let reduceShaders: Bool

    var body: some View {
        OBDTelemetryStripView(
            snapshot: hardware.obdSnapshot,
            connectionState: hardware.obdConnectionState,
            isSimulator: hardware.isSimulatorModeEnabled,
            compact: compact,
            reduceShaders: reduceShaders
        )
        .equatable()
    }
}

private struct WayFindrLivePocketLockOverlay: View {
    @ObservedObject var hardware: WayFindrHardwareCoordinator
    let localizer: WayFindrLocalizer
    let onUnlock: () -> Void

    var body: some View {
        WayFindrPocketLockOverlay(
            localizer: localizer,
            speedKmh: hardware.effectiveSpeedKmh,
            hasTireAlert: hardware.tpmsManager.hasActiveTireAlert,
            onUnlock: onUnlock
        )
    }
}
