//
//  WayFindrStep4CockpitUI.swift
//  WayFindr (Native iOS Replica)
//
//  Step 4: Landscape-First Cockpit HUD, GPX Importer & SwiftData Garage
//  - Dual viewport modes: Royal Enfield Himalayan 450 526x300 Round TFT Cockpit
//    & full-screen iPhone Liquid Glass navigation dashboard
//  - iOS 26/27 Liquid Glass (.wayFindrLiquidGlass / WayFindrGlassContainer) with
//    iOS 18+ .ultraThinMaterial fallback and thermal shader dimming
//  - Sherpa 450 Tachometer (amber 4,700-5,700 RPM buzz band, 8,000+ RPM redline)
//  - Live Bosch TPMS PSI/kPa cards, OBD-II telemetry strip, & motion-locked setup sheets
//  - GPX Route Importer (.gpx -> RouteOverlayModel with downsampling & hazard parsing)
//  - SwiftData MotorcycleProfile & RideExpenseEntry garage persistence
//
//  Swift 6 Strict Concurrency | iOS 18.0+ / iOS 26-27 Ready
//

import CoreLocation
import Foundation
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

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

// MARK: - 4. Sherpa 450 High-Contrast Tachometer View

public struct Sherpa450TachometerView: View {
    public let rpm: Double
    public let speedKmh: Double
    public let gear: Int?
    public let compact: Bool
    public let reduceShaders: Bool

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
        if isRedlining { return .red }
        if isInVibrationBand { return .orange }
        return .cyan
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("\(Int(speedKmh.rounded()))")
                        .font(.system(size: compact ? 30 : 42, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                    Text("km/h")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 6)

                VStack(alignment: .trailing, spacing: 2) {
                    Text(gearText)
                        .font(.system(size: compact ? 18 : 22, weight: .heavy, design: .rounded))
                        .foregroundStyle(gear == 0 ? .green : activeTint)
                        .frame(width: compact ? 28 : 34, height: compact ? 28 : 34)
                        .background(activeTint.opacity(0.16), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                    Text("\(Int(rpm.rounded())) RPM")
                        .font(.caption2.weight(.bold))
                        .monospacedDigit()
                        .foregroundStyle(activeTint)
                }
            }

            // Segmented Sherpa 450 RPM bar with explicit 4,700-5,700 amber band & 8,000+ redline
            HStack(spacing: 3) {
                ForEach(0..<segmentCount, id: \.self) { index in
                    let segRPM = (Double(index + 1) / Double(segmentCount)) * Sherpa450TachometerSpec.maxRPM
                    let isLit = rpm >= (Double(index) / Double(segmentCount)) * Sherpa450TachometerSpec.maxRPM && rpm > 200
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(segmentColor(for: segRPM, isLit: isLit))
                        .frame(height: compact ? 8 : 11)
                }
            }

            HStack(spacing: 6) {
                if isRedlining {
                    Label("SHIFT 8K+", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2.weight(.heavy))
                        .foregroundStyle(.red)
                } else if isInVibrationBand {
                    Label("4.7–5.7K Buzz Band", systemImage: "waveform.path.ecg")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.orange)
                } else {
                    Text("Sherpa 450")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("9K")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.red.opacity(0.85))
            }
        }
        .padding(compact ? 10 : 14)
        .wayFindrLiquidGlass(
            in: RoundedRectangle(cornerRadius: compact ? 16 : 20, style: .continuous),
            interactive: false,
            reduceShaders: reduceShaders
        )
        .overlay(
            RoundedRectangle(cornerRadius: compact ? 16 : 20, style: .continuous)
                .strokeBorder(isRedlining ? Color.red.opacity(0.85) : Color.clear, lineWidth: 2)
        )
    }

    private func segmentColor(for segmentRPM: Double, isLit: Bool) -> Color {
        let base: Color
        if segmentRPM >= Sherpa450TachometerSpec.redlineStartRPM {
            base = .red
        } else if Sherpa450TachometerSpec.vibrationBandRPM.contains(segmentRPM) {
            base = .orange
        } else {
            base = .cyan
        }
        return isLit ? base : base.opacity(0.18)
    }
}

// MARK: - 5. Live Bosch TPMS PSI / kPa Cards

public struct TPMSPressureCardsView: View {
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

    public var body: some View {
        HStack(spacing: compact ? 6 : 10) {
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

        VStack(alignment: .leading, spacing: compact ? 2 : 4) {
            HStack(spacing: 4) {
                Text(position.label.uppercased())
                    .font(.caption2.weight(.heavy))
                    .foregroundStyle(isAlert ? .red : .secondary)
                Spacer(minLength: 2)
                if isAlert {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.red)
                } else if isLowBattery {
                    Image(systemName: "battery.25")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                } else if isStale && reading != nil {
                    Image(systemName: "clock.badge.exclamationmark")
                        .font(.caption2)
                        .foregroundStyle(.yellow)
                }
            }

            if let reading {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(String(format: "%.1f", reading.pressurePSI))
                        .font(.system(size: compact ? 18 : 24, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(isAlert ? .red : .primary)
                    Text("PSI")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 6) {
                    Text("\(Int(reading.temperatureCelsius.rounded()))°C")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if !compact {
                        Text("• \(Int(reading.pressureKPa.rounded())) kPa")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                Text("--.-")
                    .font(.system(size: compact ? 18 : 24, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Text("Unpaired")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(compact ? 8 : 12)
        .frame(minWidth: compact ? 76 : 112, alignment: .leading)
        .wayFindrLiquidGlass(
            in: RoundedRectangle(cornerRadius: compact ? 14 : 18, style: .continuous),
            interactive: false,
            reduceShaders: reduceShaders
        )
        .overlay(
            RoundedRectangle(cornerRadius: compact ? 14 : 18, style: .continuous)
                .strokeBorder(isAlert ? Color.red.opacity(0.9) : Color.clear, lineWidth: 2)
        )
    }
}

// MARK: - 6. OBD-II Telemetry Strip & Turn-By-Turn Banner

public struct OBDTelemetryStripView: View {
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

    private var coolantColor: Color {
        if snapshot.coolantTempCelsius >= 108.0 { return .red }
        if snapshot.coolantTempCelsius >= 100.0 { return .orange }
        return .primary
    }

    private var voltageColor: Color {
        if snapshot.batteryVoltage < 12.2 { return .red }
        if snapshot.batteryVoltage < 12.5 { return .orange }
        return .green
    }

    public var body: some View {
        HStack(spacing: compact ? 8 : 14) {
            metricPill(
                icon: "thermometer.medium",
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
                tint: .primary
            )
            if !compact {
                metricPill(
                    icon: "sun.max.fill",
                    value: "\(Int(snapshot.ambientAirTempCelsius.rounded()))°C",
                    tint: .secondary
                )
            }
            connectionBadge
        }
        .padding(.horizontal, compact ? 10 : 14)
        .padding(.vertical, compact ? 6 : 9)
        .wayFindrLiquidGlass(
            in: Capsule(),
            interactive: false,
            reduceShaders: reduceShaders
        )
    }

    @ViewBuilder
    private func metricPill(icon: String, value: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2)
                .foregroundStyle(tint)
            Text(value)
                .font((compact ? Font.caption2 : Font.caption).weight(.bold))
                .monospacedDigit()
                .foregroundStyle(tint)
        }
    }

    @ViewBuilder
    private var connectionBadge: some View {
        let label: String
        let color: Color
        if isSimulator {
            label = "SIM"
            color = .cyan
        } else {
            switch connectionState {
            case .streaming:
                label = "OBD"
                color = .green
            case .connecting, .initializingAdapter:
                label = "SYNC"
                color = .orange
            case .failed:
                label = "ERR"
                color = .red
            case .disconnected:
                label = "OFF"
                color = .secondary
            }
        }
        return Text(label)
            .font(.caption2.weight(.heavy))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.16), in: Capsule())
    }
}

public struct TurnByTurnManeuverBanner: View {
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
        HStack(spacing: compact ? 8 : 12) {
            Image(systemName: maneuver.symbolName)
                .font(.system(size: compact ? 18 : 24, weight: .bold))
                .foregroundStyle(.cyan)
                .frame(width: compact ? 28 : 36, height: compact ? 28 : 36)
                .background(Color.cyan.opacity(0.16), in: Circle())

            VStack(alignment: .leading, spacing: 1) {
                Text(formattedDistance)
                    .font((compact ? Font.subheadline : Font.headline).weight(.heavy))
                    .monospacedDigit()
                Text(maneuver.instruction)
                    .font(compact ? .caption2 : .subheadline)
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
            }

            if maneuver.etaSeconds > 0 {
                Spacer(minLength: 6)
                Text(formattedETA)
                    .font(.caption.weight(.bold))
                    .monospacedDigit()
                    .foregroundStyle(.green)
            }
        }
        .padding(.horizontal, compact ? 12 : 16)
        .padding(.vertical, compact ? 7 : 10)
        .wayFindrLiquidGlass(
            in: Capsule(),
            interactive: false,
            reduceShaders: reduceShaders
        )
    }
}

// MARK: - 7. Motion-Locked Hardware, TPMS Learn & Map Setup Sheet

public struct WayFindrHardwareSetupSheet: View {
    @ObservedObject public var hardwareCoordinator: WayFindrHardwareCoordinator
    @ObservedObject public var mapCoordinator: MapCoordinator
    @Environment(\.dismiss) private var dismiss

    @State private var wifiHost: String = "192.168.0.10"
    @State private var wifiPortText: String = "35000"
    @State private var eLocInput: String = ""
    @State private var eLocValidationMessage: String?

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
                        .foregroundStyle(.orange)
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

                    HStack(spacing: 12) {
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
                            HStack(spacing: 8) {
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
                                                Text("VALVE TAP")
                                                    .font(.caption2.weight(.heavy))
                                                    .foregroundStyle(.green)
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
                            let port = UInt16(wifiPortText) ?? 35000
                            hardwareCoordinator.startOBD(
                                transport: kind,
                                wifiHost: wifiHost,
                                wifiPort: port
                            )
                        } label: {
                            HStack {
                                Text(kind.rawValue)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if hardwareCoordinator.activeTransportKind == kind && hardwareCoordinator.obdConnectionState != .disconnected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.green)
                                }
                            }
                        }
                        .disabled(isMotionLocked)
                    }

                    if hardwareCoordinator.activeTransportKind == .wifiTCP {
                        HStack {
                            TextField("Host IP", text: $wifiHost)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            TextField("Port", text: $wifiPortText)
                                .keyboardType(.numberPad)
                                .frame(width: 72)
                        }
                        .disabled(isMotionLocked)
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
                                .foregroundStyle(.orange)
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
                                    eLocValidationMessage = valid
                                        ? "Valid Mappls eLoc pin ready for routing."
                                        : "Enter a valid 6-character alphanumeric eLoc."
                                }
                            }
                            .buttonStyle(.bordered)
                        }
                        .disabled(isMotionLocked)

                        if let eLocValidationMessage {
                            Text(eLocValidationMessage)
                                .font(.caption)
                                .foregroundStyle(.secondary)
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
                        .foregroundStyle(.orange)
                    }
                }

                Section("Motorcycle Profile") {
                    if let bike = profiles.first {
                        VStack(alignment: .leading, spacing: 4) {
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
                            Text(
                                String(
                                    format: "Next Service in %.0f km",
                                    max(0, bike.kilometersUntilNextService)
                                )
                            )
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(bike.kilometersUntilNextService <= 500 ? .orange : .green)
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
                                .foregroundStyle(.green)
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

                    Button("Save Entry") {
                        saveExpenseEntry()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isMotionLocked || Double(amountText) == nil)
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
                                    .foregroundStyle(.cyan)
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
        guard let amount = Double(amountText) else { return }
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
    @ObservedObject public var mapCoordinator: MapCoordinator
    @ObservedObject public var hardwareCoordinator: WayFindrHardwareCoordinator

    @State private var layoutMode: WayFindrCockpitLayoutMode = .roundTFT526x300
    @State private var activeManeuver: NavigationManeuver
    @State private var isHardwareSheetPresented = false
    @State private var isGarageSheetPresented = false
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
        hardwareCoordinator.thermalMonitor.shouldReduceGlassShaders
    }

    private var isMotionLocked: Bool {
        hardwareCoordinator.motionLockPolicy.isInputLocked
    }

    public var body: some View {
        Group {
            switch layoutMode {
            case .roundTFT526x300:
                roundTFTStageView
            case .fullScreenPhone:
                fullScreenCockpitView
            }
        }
        .onAppear {
            mapCoordinator.updateFraming(layoutMode.mapFraming)
        }
        .onChange(of: layoutMode) { _, newMode in
            mapCoordinator.updateFraming(newMode.mapFraming)
        }
        .onChange(of: hardwareCoordinator.effectiveSpeedKmh) { _, newSpeed in
            mapCoordinator.currentVehicleSpeedKmh = newSpeed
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
            let horizontalScale = (proxy.size.width - 24) / targetSize.width
            let verticalScale = (proxy.size.height - 110) / targetSize.height
            let scale = min(1.0, max(0.5, min(horizontalScale, verticalScale)))

            ZStack {
                Color.black.ignoresSafeArea()

                VStack(spacing: 14) {
                    // 526x300 Round/Pill TFT Viewport Frame
                    ZStack {
                        WayFindrMapCanvas(coordinator: mapCoordinator)
                            .clipShape(RoundedRectangle(cornerRadius: 150, style: .continuous))

                        VStack(spacing: 6) {
                            HStack {
                                Spacer()
                                TurnByTurnManeuverBanner(
                                    maneuver: activeManeuver,
                                    compact: true,
                                    reduceShaders: reduceGlassShaders
                                )
                                Spacer()
                            }
                            .padding(.top, 10)

                            Spacer()

                            HStack(alignment: .bottom, spacing: 10) {
                                Sherpa450TachometerView(
                                    rpm: hardwareCoordinator.obdSnapshot.engineRPM,
                                    speedKmh: hardwareCoordinator.effectiveSpeedKmh,
                                    gear: hardwareCoordinator.simulatedGear,
                                    compact: true,
                                    reduceShaders: reduceGlassShaders
                                )
                                .frame(width: 170)

                                Spacer()

                                TPMSPressureCardsView(
                                    frontReading: hardwareCoordinator.frontTPMS,
                                    rearReading: hardwareCoordinator.rearTPMS,
                                    isFrontStale: hardwareCoordinator.tpmsManager.isFrontReadingStale,
                                    isRearStale: hardwareCoordinator.tpmsManager.isRearReadingStale,
                                    compact: true,
                                    reduceShaders: reduceGlassShaders
                                )
                            }
                            .padding(.horizontal, 26)

                            OBDTelemetryStripView(
                                snapshot: hardwareCoordinator.obdSnapshot,
                                connectionState: hardwareCoordinator.obdConnectionState,
                                isSimulator: hardwareCoordinator.isSimulatorModeEnabled,
                                compact: true,
                                reduceShaders: reduceGlassShaders
                            )
                            .padding(.bottom, 10)
                        }
                    }
                    .frame(width: targetSize.width, height: targetSize.height)
                    .clipShape(RoundedRectangle(cornerRadius: 150, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 150, style: .continuous)
                            .strokeBorder(
                                hardwareCoordinator.tpmsManager.hasActiveTireAlert
                                    ? Color.red
                                    : Color.white.opacity(0.28),
                                lineWidth: 3
                            )
                    )
                    .scaleEffect(scale)
                    .frame(width: targetSize.width * scale, height: targetSize.height * scale)

                    if let bannerMessage {
                        Text(bannerMessage)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .wayFindrLiquidGlass(in: Capsule(), interactive: false, reduceShaders: reduceGlassShaders)
                    }

                    cockpitActionDeck
                }
                .padding(.horizontal, 12)
            }
        }
    }

    // MARK: Full-Screen iPhone Liquid Glass Dashboard

    private var fullScreenCockpitView: some View {
        ZStack {
            WayFindrMapCanvas(coordinator: mapCoordinator)
                .ignoresSafeArea()

            VStack(spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    TurnByTurnManeuverBanner(
                        maneuver: activeManeuver,
                        compact: false,
                        reduceShaders: reduceGlassShaders
                    )

                    Spacer(minLength: 8)

                    WayFindrGlassContainer(spacing: 8) {
                        HStack(spacing: 8) {
                            if mapCoordinator.isOfflineFailoverActive {
                                Label("OSM Offline", systemImage: "wifi.slash")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.orange)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 8)
                                    .wayFindrLiquidGlass(in: Capsule(), interactive: false, reduceShaders: reduceGlassShaders)
                            }

                            if reduceGlassShaders {
                                Label("Thermal", systemImage: "thermometer.sun.fill")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.red)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 8)
                                    .wayFindrLiquidGlass(in: Capsule(), interactive: false, reduceShaders: true)
                            }
                        }
                    }
                }

                if let bannerMessage {
                    Text(bannerMessage)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .wayFindrLiquidGlass(in: Capsule(), interactive: false, reduceShaders: reduceGlassShaders)
                }

                Spacer()

                WayFindrGlassContainer(spacing: 12) {
                    VStack(spacing: 10) {
                        HStack(alignment: .bottom, spacing: 12) {
                            Sherpa450TachometerView(
                                rpm: hardwareCoordinator.obdSnapshot.engineRPM,
                                speedKmh: hardwareCoordinator.effectiveSpeedKmh,
                                gear: hardwareCoordinator.simulatedGear,
                                compact: false,
                                reduceShaders: reduceGlassShaders
                            )
                            .frame(maxWidth: 260)

                            Spacer()

                            VStack(alignment: .trailing, spacing: 8) {
                                TPMSPressureCardsView(
                                    frontReading: hardwareCoordinator.frontTPMS,
                                    rearReading: hardwareCoordinator.rearTPMS,
                                    isFrontStale: hardwareCoordinator.tpmsManager.isFrontReadingStale,
                                    isRearStale: hardwareCoordinator.tpmsManager.isRearReadingStale,
                                    compact: false,
                                    reduceShaders: reduceGlassShaders
                                )

                                OBDTelemetryStripView(
                                    snapshot: hardwareCoordinator.obdSnapshot,
                                    connectionState: hardwareCoordinator.obdConnectionState,
                                    isSimulator: hardwareCoordinator.isSimulatorModeEnabled,
                                    compact: false,
                                    reduceShaders: reduceGlassShaders
                                )
                            }
                        }

                        cockpitActionDeck
                    }
                }
            }
            .padding(14)
        }
    }

    // MARK: Glove-Safe Action Deck (>= 48pt hit targets)

    private var cockpitActionDeck: some View {
        WayFindrGlassContainer(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    gloveButton(
                        title: layoutMode == .roundTFT526x300 ? "Full Phone" : "526×300 TFT",
                        systemImage: layoutMode == .roundTFT526x300 ? "iphone.landscape" : "gauge.with.dots.needle.67percent"
                    ) {
                        layoutMode = (layoutMode == .roundTFT526x300) ? .fullScreenPhone : .roundTFT526x300
                    }

                    if !mapCoordinator.isFollowLocked {
                        gloveButton(title: "Recenter", systemImage: "location.north.fill") {
                            mapCoordinator.recenterOnRider()
                        }
                    }

                    if mapCoordinator.activeEngine == .mappls {
                        gloveButton(
                            title: mapCoordinator.mapplsProfile.displayName,
                            systemImage: mapCoordinator.mapplsProfile == .biking ? "bicycle" : "car.fill"
                        ) {
                            mapCoordinator.toggleMapplsRoutingProfile()
                        }
                    }

                    gloveButton(
                        title: hardwareCoordinator.isSimulatorModeEnabled ? "Stop Sim" : "Sherpa Sim",
                        systemImage: hardwareCoordinator.isSimulatorModeEnabled ? "stop.circle.fill" : "play.circle.fill"
                    ) {
                        if hardwareCoordinator.isSimulatorModeEnabled {
                            hardwareCoordinator.stopOBD()
                        } else {
                            hardwareCoordinator.startOBD(transport: .sherpa450Simulator)
                        }
                    }

                    gloveButton(
                        title: isMotionLocked ? "Locked" : "GPX",
                        systemImage: isMotionLocked ? "lock.fill" : "point.topleft.down.curvedto.point.bottomright.up"
                    ) {
                        guard !isMotionLocked else {
                            bannerMessage = "GPX import is locked above 5 km/h."
                            return
                        }
                        isGPXImporterPresented = true
                    }

                    gloveButton(
                        title: isMotionLocked ? "Locked" : "Hardware",
                        systemImage: isMotionLocked ? "lock.fill" : "antenna.radiowaves.left.and.right"
                    ) {
                        guard !isMotionLocked else {
                            bannerMessage = "Hardware setup is locked above 5 km/h."
                            return
                        }
                        isHardwareSheetPresented = true
                    }

                    gloveButton(
                        title: isMotionLocked ? "Locked" : "Garage",
                        systemImage: isMotionLocked ? "lock.fill" : "wrench.and.screwdriver.fill"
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
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.caption.weight(.bold))
                .padding(.horizontal, 14)
                .frame(minWidth: 48, minHeight: 48)
        }
        .buttonStyle(.plain)
        .wayFindrLiquidGlass(
            in: Capsule(),
            interactive: true,
            reduceShaders: reduceGlassShaders
        )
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
