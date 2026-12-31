//
//  MargModels.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 1: Shared Sendable Domain Models, Multi-Vehicle Store,
//  32 PSI Symmetric TPMS Alert Rules, 5-Way Joystick & Sanitized Logger.
//

import CoreLocation
import Foundation
import OSLog

// MARK: - 1. Sanitized Diagnostics Logger (2-Decimal Coordinate Redaction)

public enum MargSanitizedLogger {
    private static let logger = Logger(subsystem: "com.marg.ios", category: "Marg")

    public static func redactCoordinate(lat: Double, lon: Double) -> String {
        let rLat = (lat * 100.0).rounded() / 100.0
        let rLon = (lon * 100.0).rounded() / 100.0
        return String(format: "%.2f,%.2f", rLat, rLon)
    }

    public static func info(_ message: String) {
        logger.info("\(message, privacy: .public)")
    }

    public static func warning(_ message: String) {
        logger.warning("\(message, privacy: .public)")
    }

    public static func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
    }
}

public struct MargLogEntry: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let category: String
    public let message: String

    public init(id: UUID = UUID(), timestamp: Date = Date(), category: String, message: String) {
        self.id = id
        self.timestamp = timestamp
        self.category = category
        self.message = message
    }
}

// MARK: - 2. Tripper Dash Connection & 6 Clean Dash Screens (Zero "TFT Menu" Prefix)

public enum TripperConnectionPhase: Equatable, Sendable {
    case idle
    case discovering
    case awaitingSSIDConfirmation(discoveredSSID: String)
    case joiningWiFi(ssid: String)
    case handshaking(attempt: Int, maxAttempts: Int)
    case connected(ssid: String)
    case streaming(ssid: String)
    case error(String)

    public var title: String {
        switch self {
        case .idle: return "Disconnected"
        case .discovering: return "Discovering..."
        case .awaitingSSIDConfirmation: return "Dash Found"
        case .joiningWiFi: return "Joining Wi-Fi..."
        case .handshaking: return "Handshaking..."
        case .connected: return "Connected"
        case .streaming: return "Streaming"
        case .error: return "Connection Error"
        }
    }

    public var isConnectedOrStreaming: Bool {
        switch self {
        case .connected, .streaming: return true
        default: return false
        }
    }
}

/// All 6 switchable Tripper Dash circular TFT screens (clean titles, zero "TFT Menu" text).
public enum TripperDashScreen: String, CaseIterable, Codable, Sendable, Identifiable {
    case navigation = "Navigation"
    case music = "Music"
    case phone = "Phone"
    case weather = "Weather"
    case obd = "OBD-II"
    case tpms = "TPMS"

    public var id: String { rawValue }
}

/// Single authoritative top-level TFT dash state machine: `.menu(selectedIndex: 0...5)` + 6 sibling screens.
public enum DashRootScreen: Equatable, Sendable {
    case menu(selectedIndex: Int)
    case navigation
    case music
    case phone
    case weather
    case obd
    case tpms

    public var logLabel: String {
        switch self {
        case .menu(let idx): return "menu(\(idx))"
        case .navigation: return "navigation"
        case .music: return "music"
        case .phone: return "phone"
        case .weather: return "weather"
        case .obd: return "obd"
        case .tpms: return "tpms"
        }
    }

    public init(screen: TripperDashScreen) {
        switch screen {
        case .navigation: self = .navigation
        case .music: self = .music
        case .phone: self = .phone
        case .weather: self = .weather
        case .obd: self = .obd
        case .tpms: self = .tpms
        }
    }
}

/// Physical Royal Enfield 5-Way Handlebar Joystick (4 Directional + 1 Center Select) + LHS Home Button.
public enum FiveWayJoystickKey: String, CaseIterable, Sendable {
    case up
    case down
    case left
    case right
    case centerTap
    case centerLongPress
    case homeButton
}

public enum VoiceGuidanceMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case off = "Off"
    case chime = "Chime"
    case fullTTS = "Full TTS"

    public var id: String { rawValue }
}

// MARK: - 3. Symmetric 32 PSI TPMS Alert Classification (Under & Over Pressure)

public enum TPMSAlertLevel: Equatable, Sendable {
    case normalGreen
    case lowOrange(deltaPSI: Double)
    case criticalLowRed(deltaPSI: Double)
    case overOrange(deltaPSI: Double)
    case criticalOverRed(deltaPSI: Double)

    public var isFlashingAlert: Bool {
        switch self {
        case .normalGreen: return false
        default: return true
        }
    }

    public var isCriticalRed: Bool {
        switch self {
        case .criticalLowRed, .criticalOverRed: return true
        default: return false
        }
    }

    public var alertTitle: String {
        switch self {
        case .normalGreen: return "Normal"
        case .lowOrange: return "Low Pressure"
        case .criticalLowRed: return "Critical Low Pressure"
        case .overOrange: return "Over-Pressure"
        case .criticalOverRed: return "Critical Over-Pressure"
        }
    }

    /// Evaluates pressure against the recommended cold baseline (default `32.0 PSI`):
    /// - Within ±2 PSI (`30.0...34.0`): Normal (Green)
    /// - 2–4 PSI off (`28.0..<30.0` or `34.0..<36.0`): Warning Flash (Orange)
    /// - >= 4 PSI off (`< 28.0` or `>= 36.0`): Critical Flash (Red)
    public static func evaluate(pressurePSI: Double, recommendedPSI: Double = 32.0) -> TPMSAlertLevel {
        let delta = pressurePSI - recommendedPSI
        if delta <= -4.0 {
            return .criticalLowRed(deltaPSI: delta)
        } else if delta < -2.0 {
            return .lowOrange(deltaPSI: delta)
        } else if delta >= 4.0 {
            return .criticalOverRed(deltaPSI: delta)
        } else if delta > 2.0 {
            return .overOrange(deltaPSI: delta)
        }
        return .normalGreen
    }
}

// MARK: - 4. Saved Vehicles / Devices Store (Direct 1-Tap Connect from Home)

public struct SavedVehicleProfile: Identifiable, Equatable, Codable, Sendable {
    public let id: UUID
    public var name: String
    public var confirmedSSID: String
    public var recommendedFrontPSI: Double
    public var recommendedRearPSI: Double
    public var frontTPMSSensorHexID: String?
    public var rearTPMSSensorHexID: String?

    public init(
        id: UUID = UUID(),
        name: String,
        confirmedSSID: String,
        recommendedFrontPSI: Double = 32.0,
        recommendedRearPSI: Double = 32.0,
        frontTPMSSensorHexID: String? = nil,
        rearTPMSSensorHexID: String? = nil
    ) {
        self.id = id
        self.name = name
        self.confirmedSSID = confirmedSSID
        self.recommendedFrontPSI = recommendedFrontPSI
        self.recommendedRearPSI = recommendedRearPSI
        self.frontTPMSSensorHexID = frontTPMSSensorHexID
        self.rearTPMSSensorHexID = rearTPMSSensorHexID
    }
}

@MainActor
public final class MargVehicleStore: ObservableObject {
    @Published public private(set) var vehicles: [SavedVehicleProfile] = []
    @Published public var activeVehicleID: UUID? {
        didSet {
            if let id = activeVehicleID {
                UserDefaults.standard.set(id.uuidString, forKey: activeKey)
            }
        }
    }

    private let vehiclesKey = "com.marg.vehicles.saved"
    private let activeKey = "com.marg.vehicles.activeID"

    public init() {
        load()
        if vehicles.isEmpty {
            let defaultBike = SavedVehicleProfile(
                name: "Himalayan 450",
                confirmedSSID: "RE_MCM5_260225",
                recommendedFrontPSI: 32.0,
                recommendedRearPSI: 32.0
            )
            vehicles = [defaultBike]
            activeVehicleID = defaultBike.id
            save()
        }
    }

    public var activeVehicle: SavedVehicleProfile? {
        vehicles.first(where: { $0.id == activeVehicleID }) ?? vehicles.first
    }

    public func addOrConfirmVehicle(name: String, ssid: String, recommendedPSI: Double = 32.0) {
        let cleanSSID = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSSID.isEmpty else { return }
        if let idx = vehicles.firstIndex(where: { $0.confirmedSSID.caseInsensitiveCompare(cleanSSID) == .orderedSame }) {
            vehicles[idx].name = name.isEmpty ? vehicles[idx].name : name
            vehicles[idx].recommendedFrontPSI = recommendedPSI
            vehicles[idx].recommendedRearPSI = recommendedPSI
            activeVehicleID = vehicles[idx].id
        } else {
            let newBike = SavedVehicleProfile(
                name: name.isEmpty ? cleanSSID : name,
                confirmedSSID: cleanSSID,
                recommendedFrontPSI: recommendedPSI,
                recommendedRearPSI: recommendedPSI
            )
            vehicles.append(newBike)
            activeVehicleID = newBike.id
        }
        save()
    }

    public func selectActiveVehicle(_ id: UUID) {
        guard vehicles.contains(where: { $0.id == id }) else { return }
        activeVehicleID = id
    }

    public func removeVehicle(_ id: UUID) {
        vehicles.removeAll { $0.id == id }
        if activeVehicleID == id {
            activeVehicleID = vehicles.first?.id
        }
        save()
    }

    public func updateTPMSSensor(for vehicleID: UUID, wheelIsFront: Bool, hexID: String?) {
        guard let idx = vehicles.firstIndex(where: { $0.id == vehicleID }) else { return }
        let normalized = hexID?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let stored = (normalized?.isEmpty == true) ? nil : normalized
        if wheelIsFront {
            vehicles[idx].frontTPMSSensorHexID = stored
        } else {
            vehicles[idx].rearTPMSSensorHexID = stored
        }
        save()
    }

    private func save() {
        if let encoded = try? JSONEncoder().encode(vehicles) {
            UserDefaults.standard.set(encoded, forKey: vehiclesKey)
        }
    }

    private func load() {
        if let data = UserDefaults.standard.data(forKey: vehiclesKey),
           let decoded = try? JSONDecoder().decode([SavedVehicleProfile].self, from: data) {
            vehicles = decoded
        }
        if let rawID = UserDefaults.standard.string(forKey: activeKey),
           let parsed = UUID(uuidString: rawID) {
            activeVehicleID = parsed
        }
    }
}

// MARK: - 5. Destinations & Historical Rides Models

public struct MargCoordinate: Equatable, Codable, Sendable {
    public let latitude: Double
    public let longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }
}

public enum MargDestinationPreset: String, CaseIterable, Codable, Sendable, Identifiable {
    case home = "Home"
    case work = "Work"
    case favourite = "Favourite"
    case other = "Saved"

    public var id: String { rawValue }

    public var sfSymbol: String {
        switch self {
        case .home: return "house.fill"
        case .work: return "briefcase.fill"
        case .favourite: return "star.fill"
        case .other: return "mappin.circle.fill"
        }
    }
}

public struct MargSavedDestination: Identifiable, Equatable, Codable, Sendable {
    public let id: UUID
    public var name: String
    public var subtitle: String
    public var coordinate: MargCoordinate
    public var preset: MargDestinationPreset
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        subtitle: String = "",
        coordinate: MargCoordinate,
        preset: MargDestinationPreset = .other,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
        self.coordinate = coordinate
        self.preset = preset
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, subtitle, coordinate, preset, createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        subtitle = try c.decode(String.self, forKey: .subtitle)
        coordinate = try c.decode(MargCoordinate.self, forKey: .coordinate)
        preset = try c.decodeIfPresent(MargDestinationPreset.self, forKey: .preset) ?? .other
        createdAt = try c.decode(Date.self, forKey: .createdAt)
    }
}

public struct MargRideRecord: Identifiable, Equatable, Codable, Sendable {
    public let id: UUID
    public var title: String
    public var startedAt: Date
    public var durationSeconds: TimeInterval
    public var distanceKm: Double
    public var averageSpeedKmh: Double
    public var maxSpeedKmh: Double
    public var trackPoints: [MargCoordinate]
    public var isActiveRide: Bool

    public init(
        id: UUID = UUID(),
        title: String,
        startedAt: Date = Date(),
        durationSeconds: TimeInterval,
        distanceKm: Double,
        averageSpeedKmh: Double,
        maxSpeedKmh: Double,
        trackPoints: [MargCoordinate] = [],
        isActiveRide: Bool = false
    ) {
        self.id = id
        self.title = title
        self.startedAt = startedAt
        self.durationSeconds = max(0, durationSeconds)
        self.distanceKm = max(0, distanceKm)
        self.averageSpeedKmh = max(0, averageSpeedKmh)
        self.maxSpeedKmh = max(0, maxSpeedKmh)
        self.trackPoints = trackPoints
        self.isActiveRide = isActiveRide
    }
}
