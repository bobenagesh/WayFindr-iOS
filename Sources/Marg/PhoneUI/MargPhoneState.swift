//
//  MargPhoneState.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 2: Observable Phone UI State Stores
//  - MargDashboardState (Connection, Nav, Voice Guidance, Live Diagnostics Mirror)
//  - MargDestinationStore (Saved Destinations + Google Maps Share URL Parser)
//  - MargRideHistoryStore (Totals + 3 Latest Rides with Vector Route Tracks)
//  - MargIdleWallpaperStore (Idle Dash Wallpapers: Photo / Dynamic Road)
//

import Combine
import Foundation
import SwiftUI

// MARK: - 1. Dashboard & Diagnostics Mirror State

@MainActor
public final class MargDashboardState: ObservableObject {
    @Published public var connectionPhase: TripperConnectionPhase = .idle
    @Published public var isNavigating: Bool = false
    @Published public var activeDestinationName: String = "Lonavala Tiger Point"
    @Published public var voiceMode: VoiceGuidanceMode {
        didSet { UserDefaults.standard.set(voiceMode.rawValue, forKey: voiceKey) }
    }
    @Published public var screenOffStreamingEnabled: Bool {
        didSet { UserDefaults.standard.set(screenOffStreamingEnabled, forKey: screenOffKey) }
    }

    // Stream & inbound bike telemetry mirrored into DiagnosticsView
    @Published public var streamFPS: Double = 0.0
    @Published public var streamBitrateKbps: Int = 0
    @Published public var udpRxPackets: Int = 0
    @Published public var latencyMs: Int = 0
    @Published public var gpsAccuracyMeters: Double? = 4.0
    @Published public var bikeSpeedKmh: Double = 0.0
    @Published public var bikeRPM: Int = 0
    @Published public var bikeGear: Int = 0
    @Published public var bikeFuelPercent: Int = 78
    @Published public var bikeBatteryVolts: Double = 14.1
    @Published public var bikeOdometerKm: Double = 4218.0
    @Published public var lastJoystickLabel: String = "Ready"

    /// Hooks attached in Stage 3 (TripperConnectionManager) & Stage 6 (NavigationCoordinator).
    public var onConnectRequested: ((String) -> Void)?
    public var onDisconnectRequested: (() -> Void)?
    public var onConfirmDiscoveredSSID: ((String, String) -> Void)?
    public var onToggleNavigationRequested: ((Bool) -> Void)?

    private let voiceKey = "com.marg.nav.voiceMode"
    private let screenOffKey = "com.marg.stream.screenOff"

    public init() {
        if let raw = UserDefaults.standard.string(forKey: "com.marg.nav.voiceMode"),
           let parsed = VoiceGuidanceMode(rawValue: raw) {
            self.voiceMode = parsed
        } else {
            self.voiceMode = .fullTTS
        }
        if UserDefaults.standard.object(forKey: "com.marg.stream.screenOff") != nil {
            self.screenOffStreamingEnabled = UserDefaults.standard.bool(forKey: "com.marg.stream.screenOff")
        } else {
            self.screenOffStreamingEnabled = true
        }
    }

    /// Direct 1-tap connect to the active saved vehicle's confirmed SSID.
    public func tapPrimaryConnect(activeVehicle: SavedVehicleProfile?, log: MargDiagnosticsLogStore) {
        if connectionPhase.isConnectedOrStreaming {
            onDisconnectRequested?()
            connectionPhase = .idle
            streamFPS = 0
            streamBitrateKbps = 0
            log.record(category: "WiFi", message: "Disconnected from Tripper Dash.")
            return
        }

        let targetSSID = activeVehicle?.confirmedSSID ?? "RE_MCM5_260225"
        log.record(category: "WiFi", message: "Direct connect requested for saved SSID \(targetSSID).")
        if let onConnectRequested {
            onConnectRequested(targetSSID)
        } else {
            // Stage 2 UI preview transition before Stage 3 TripperConnectionManager is attached.
            connectionPhase = .joiningWiFi(ssid: targetSSID)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 700_000_000)
                guard let self else { return }
                self.connectionPhase = .streaming(ssid: targetSSID)
                self.streamFPS = 4.0
                self.streamBitrateKbps = 384
                self.latencyMs = 14
                log.record(category: "K1G", message: "Streaming 526x300 H.264 RTP to \(targetSSID).")
            }
        }
    }

    public func toggleNavigation(log: MargDiagnosticsLogStore) {
        let next = !isNavigating
        isNavigating = next
        onToggleNavigationRequested?(next)
        log.record(category: "Nav", message: next ? "Started OSRM navigation to \(activeDestinationName)." : "Stopped active navigation.")
    }
}

// MARK: - 2. Saved Destinations & Google Maps Share Parser

@MainActor
public final class MargDestinationStore: ObservableObject {
    @Published public private(set) var saved: [MargSavedDestination] = []
    @Published public var lastImportNotice: String?

    private let storageKey = "com.marg.destinations.saved"

    public init() {
        load()
        if saved.isEmpty {
            saved = [
                MargSavedDestination(
                    name: "Home Garage",
                    subtitle: "Saved Base",
                    coordinate: MargCoordinate(latitude: 18.9902, longitude: 73.1277),
                    preset: .home
                ),
                MargSavedDestination(
                    name: "Lonavala Tiger Point",
                    subtitle: "64.2 km • Western Ghats",
                    coordinate: MargCoordinate(latitude: 18.7186, longitude: 73.3849),
                    preset: .favourite
                ),
                MargSavedDestination(
                    name: "Tamhini Ghat Viewpoint",
                    subtitle: "58.0 km • Scenic Loop",
                    coordinate: MargCoordinate(latitude: 18.4508, longitude: 73.4281),
                    preset: .other
                )
            ]
            save()
        }
    }

    public func destination(for preset: MargDestinationPreset) -> MargSavedDestination? {
        saved.first { $0.preset == preset }
    }

    public func addDestination(
        name: String,
        subtitle: String,
        latitude: Double,
        longitude: Double,
        preset: MargDestinationPreset = .other
    ) {
        if preset != .other {
            saved = saved.map { existing in
                guard existing.preset == preset else { return existing }
                return MargSavedDestination(
                    id: existing.id,
                    name: existing.name,
                    subtitle: existing.subtitle,
                    coordinate: existing.coordinate,
                    preset: .other,
                    createdAt: existing.createdAt
                )
            }
        }
        let dest = MargSavedDestination(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            subtitle: subtitle.trimmingCharacters(in: .whitespacesAndNewlines),
            coordinate: MargCoordinate(latitude: latitude, longitude: longitude),
            preset: preset
        )
        saved.insert(dest, at: 0)
        save()
    }

    public func removeDestination(_ id: UUID) {
        saved.removeAll { $0.id == id }
        save()
    }

    /// Parses coordinates from shared Google Maps URLs (`@lat,lon`, `q=lat,lon`, `ll=lat,lon`, or `marg://`).
    @discardableResult
    public func importFromSharedURL(_ rawString: String) -> MargSavedDestination? {
        let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let coords = Self.extractCoordinates(from: trimmed) {
            let label = Self.extractPlaceName(from: trimmed) ?? "Shared Google Maps Pin"
            let dest = MargSavedDestination(
                name: label,
                subtitle: "Imported from Google Maps (\(MargSanitizedLogger.redactCoordinate(lat: coords.latitude, lon: coords.longitude)))",
                coordinate: coords
            )
            saved.insert(dest, at: 0)
            save()
            lastImportNotice = "Imported '\(label)' — ready to route via OSRM."
            return dest
        }

        lastImportNotice = "Paste a full Google Maps URL containing coordinates (e.g. @18.7186,73.3849)."
        return nil
    }

    private static func extractCoordinates(from text: String) -> MargCoordinate? {
        let patterns = [
            #"@(-?\d{1,2}\.\d+),(-?\d{1,3}\.\d+)"#,
            #"[?&](?:q|ll|destination)=(-?\d{1,2}\.\d+),(-?\d{1,3}\.\d+)"#,
            #"(-?\d{1,2}\.\d{3,}),\s*(-?\d{1,3}\.\d{3,})"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               match.numberOfRanges >= 3,
               let r1 = Range(match.range(at: 1), in: text),
               let r2 = Range(match.range(at: 2), in: text),
               let lat = Double(text[r1]),
               let lon = Double(text[r2]),
               (-90.0...90.0).contains(lat),
               (-180.0...180.0).contains(lon) {
                return MargCoordinate(latitude: lat, longitude: lon)
            }
        }
        return nil
    }

    private static func extractPlaceName(from urlString: String) -> String? {
        guard let url = URL(string: urlString),
              let placeIndex = url.pathComponents.firstIndex(of: "place"),
              url.pathComponents.indices.contains(placeIndex + 1) else {
            return nil
        }
        let raw = url.pathComponents[placeIndex + 1]
            .replacingOccurrences(of: "+", with: " ")
            .removingPercentEncoding ?? ""
        return raw.isEmpty ? nil : raw
    }

    private func save() {
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    private func load() {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([MargSavedDestination].self, from: data) {
            saved = decoded
        }
    }
}

// MARK: - 3. Historical & Current Ride History Store

@MainActor
public final class MargRideHistoryStore: ObservableObject {
    @Published public private(set) var rides: [MargRideRecord] = []

    private let storageKey = "com.marg.rides.history"

    public init() {
        load()
        if rides.isEmpty {
            rides = [
                MargRideRecord(
                    title: "Current Ride (Active)",
                    startedAt: Date().addingTimeInterval(-2880),
                    durationSeconds: 2880,
                    distanceKm: 42.6,
                    averageSpeedKmh: 53.2,
                    maxSpeedKmh: 94.0,
                    trackPoints: [
                        MargCoordinate(latitude: 18.990, longitude: 73.128),
                        MargCoordinate(latitude: 18.940, longitude: 73.185),
                        MargCoordinate(latitude: 18.880, longitude: 73.240),
                        MargCoordinate(latitude: 18.810, longitude: 73.310),
                        MargCoordinate(latitude: 18.755, longitude: 73.370)
                    ],
                    isActiveRide: true
                ),
                MargRideRecord(
                    title: "Tamhini Ghat Loop",
                    startedAt: Date().addingTimeInterval(-86_400 * 2),
                    durationSeconds: 8100,
                    distanceKm: 118.4,
                    averageSpeedKmh: 52.6,
                    maxSpeedKmh: 102.0,
                    trackPoints: [
                        MargCoordinate(latitude: 18.520, longitude: 73.856),
                        MargCoordinate(latitude: 18.490, longitude: 73.650),
                        MargCoordinate(latitude: 18.450, longitude: 73.428),
                        MargCoordinate(latitude: 18.540, longitude: 73.510),
                        MargCoordinate(latitude: 18.525, longitude: 73.840)
                    ]
                ),
                MargRideRecord(
                    title: "Lavasa Dawn Run",
                    startedAt: Date().addingTimeInterval(-86_400 * 6),
                    durationSeconds: 6120,
                    distanceKm: 86.1,
                    averageSpeedKmh: 50.6,
                    maxSpeedKmh: 88.0,
                    trackPoints: [
                        MargCoordinate(latitude: 18.510, longitude: 73.780),
                        MargCoordinate(latitude: 18.460, longitude: 73.660),
                        MargCoordinate(latitude: 18.405, longitude: 73.506),
                        MargCoordinate(latitude: 18.440, longitude: 73.620)
                    ]
                )
            ]
            save()
        }
    }

    public var totalDistanceKm: Double {
        rides.reduce(0.0) { $0 + $1.distanceKm }
    }

    public var rideCount: Int {
        rides.count
    }

    public var totalRecordedSeconds: TimeInterval {
        rides.reduce(0.0) { $0 + $1.durationSeconds }
    }

    public var latestThreeRides: [MargRideRecord] {
        Array(rides.prefix(3))
    }

    public func recordRide(_ ride: MargRideRecord) {
        rides.insert(ride, at: 0)
        save()
    }

    public func removeRide(_ id: UUID) {
        rides.removeAll { $0.id == id }
        save()
    }

    public func exportRideAsGPX(_ ride: MargRideRecord) -> URL? {
        let safeTitle = ride.title
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let iso = ISO8601DateFormatter()
        let startStamp = iso.string(from: ride.startedAt)

        var lines: [String] = [
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
            "<gpx version=\"1.1\" creator=\"Saarathi (Marg)\" xmlns=\"http://www.topografix.com/GPX/1/1\">",
            "  <metadata><name>\(safeTitle)</name><time>\(startStamp)</time></metadata>",
            "  <trk>",
            "    <name>\(safeTitle)</name>",
            "    <trkseg>"
        ]
        for pt in ride.trackPoints {
            lines.append(String(format: "      <trkpt lat=\"%.6f\" lon=\"%.6f\"/>", pt.latitude, pt.longitude))
        }
        lines.append("    </trkseg>")
        lines.append("  </trk>")
        lines.append("</gpx>")

        let slug = ride.title
            .lowercased()
            .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let token = slug.isEmpty ? String(ride.id.uuidString.prefix(8)) : slug
        let filename = "saarathi-ride-\(token).gpx"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        do {
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }

    public func exportAllRidesAsCSV() -> URL? {
        guard !rides.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        var rows: [String] = ["Title,StartedAt,DistanceKm,DurationSec,AverageSpeedKmh,MaxSpeedKmh,Active"]
        for ride in rides {
            let cleanTitle = ride.title.replacingOccurrences(of: "\"", with: "\"\"")
            let escapedTitle = "\"\(cleanTitle)\""
            rows.append(
                String(
                    format: "%@,%@,%.2f,%.0f,%.1f,%.1f,%@",
                    escapedTitle,
                    iso.string(from: ride.startedAt),
                    ride.distanceKm,
                    ride.durationSeconds,
                    ride.averageSpeedKmh,
                    ride.maxSpeedKmh,
                    ride.isActiveRide ? "true" : "false"
                )
            )
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("saarathi-rides-export.csv")
        do {
            try rows.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(rides) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    private func load() {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([MargRideRecord].self, from: data) {
            rides = decoded
        }
    }
}

// MARK: - 4. Idle Dash Wallpapers Store

public enum IdleWallpaperMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case dynamicRoad = "Dynamic Road (Time & Weather)"
    case customPhoto = "Custom Photo"

    public var id: String { rawValue }
}

@MainActor
public final class MargIdleWallpaperStore: ObservableObject {
    @Published public var mode: IdleWallpaperMode {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: modeKey) }
    }
    @Published public var customPhotoData: Data? {
        didSet { persistPhotoData() }
    }
    @Published public var zoom: Double {
        didSet { UserDefaults.standard.set(zoom, forKey: zoomKey) }
    }
    @Published public var offsetX: Double {
        didSet { UserDefaults.standard.set(offsetX, forKey: offsetXKey) }
    }
    @Published public var offsetY: Double {
        didSet { UserDefaults.standard.set(offsetY, forKey: offsetYKey) }
    }
    @Published public var dimOpacity: Double {
        didSet { UserDefaults.standard.set(dimOpacity, forKey: dimOpacityKey) }
    }

    private let modeKey = "com.marg.idleWallpaper.mode"
    private let zoomKey = "com.marg.idleWallpaper.zoom"
    private let offsetXKey = "com.marg.idleWallpaper.offsetX"
    private let offsetYKey = "com.marg.idleWallpaper.offsetY"
    private let dimOpacityKey = "com.marg.idleWallpaper.dimOpacity"
    private let photoFilename = "marg_idle_wallpaper.jpg"

    public init() {
        let defaults = UserDefaults.standard
        if let raw = defaults.string(forKey: "com.marg.idleWallpaper.mode"),
           let parsed = IdleWallpaperMode(rawValue: raw) {
            self.mode = parsed
        } else {
            self.mode = .dynamicRoad
        }
        let savedZoom = defaults.double(forKey: "com.marg.idleWallpaper.zoom")
        self.zoom = savedZoom >= 1.0 ? savedZoom : 1.0
        self.offsetX = defaults.double(forKey: "com.marg.idleWallpaper.offsetX")
        self.offsetY = defaults.double(forKey: "com.marg.idleWallpaper.offsetY")
        if defaults.object(forKey: "com.marg.idleWallpaper.dimOpacity") != nil {
            self.dimOpacity = defaults.double(forKey: "com.marg.idleWallpaper.dimOpacity")
        } else {
            self.dimOpacity = 0.30
        }
        self.customPhotoData = loadPhotoData()
    }

    public func resetFraming() {
        zoom = 1.0
        offsetX = 0.0
        offsetY = 0.0
        dimOpacity = 0.30
    }

    private var photoURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(photoFilename)
    }

    private func persistPhotoData() {
        if let customPhotoData {
            try? customPhotoData.write(to: photoURL, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: photoURL)
        }
    }

    private func loadPhotoData() -> Data? {
        try? Data(contentsOf: photoURL)
    }
}
