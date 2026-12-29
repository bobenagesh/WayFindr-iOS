//
//  NavigationCoordinator.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 6: Single Shared Navigation & Routing Engine driving BOTH
//  the Headless Tripper Dash TFT and Apple CarPlay (zero duplicated logic).
//  - CoreLocation GPS health & background tracking (screen-off ready)
//  - OSRM road route calculation & automatic off-route recalculation (>45m)
//  - Voice Guidance modes: Off, Chime, Full TTS
//  - Automatic ride recording into MargRideHistoryStore
//

import AudioToolbox
import AVFoundation
import Combine
import CoreLocation
import Foundation

@MainActor
public final class NavigationCoordinator: NSObject, ObservableObject {
    @Published public private(set) var isNavigating: Bool = false
    @Published public private(set) var activeRoute: MargRoutePlan?
    @Published public private(set) var activeStepIndex: Int = 0
    @Published public private(set) var currentLocation: CLLocation?
    @Published public private(set) var isOffRoute: Bool = false
    @Published public private(set) var navigationSnapshot = TFTNavigationSnapshot()

    public let mapProvider: any MargMapProviderProtocol

    public var onSnapshotUpdated: ((TFTNavigationSnapshot) -> Void)?
    public var onRouteChanged: ((MargRoutePlan?) -> Void)?
    public var onLocationUpdated: ((CLLocation) -> Void)?

    private let locationManager = CLLocationManager()
    private let speechSynthesizer = AVSpeechSynthesizer()

    private weak var dashboard: MargDashboardState?
    private weak var rideStore: MargRideHistoryStore?
    private weak var weatherProvider: MargWeatherProvider?
    private weak var osmEnricher: OSMTelemetryEnricher?
    private weak var logStore: MargDiagnosticsLogStore?

    private var activeDestination: MargSavedDestination?
    private var lastRerouteAt: Date = .distantPast
    private var lastSpokenStepIndex: Int = -1

    // Live ride recorder state
    private var rideStartedAt: Date?
    private var rideDistanceMeters: Double = 0
    private var rideMaxSpeedKmh: Double = 0
    private var rideTrackPoints: [MargCoordinate] = []
    private var lastRecordedLocation: CLLocation?

    public init(mapProvider: any MargMapProviderProtocol = OSRMAndOpenFreeMapProvider()) {
        self.mapProvider = mapProvider
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.activityType = .automotiveNavigation
        locationManager.distanceFilter = 4
    }

    public func attach(
        dashboard: MargDashboardState,
        rideStore: MargRideHistoryStore,
        weatherProvider: MargWeatherProvider,
        osmEnricher: OSMTelemetryEnricher,
        logStore: MargDiagnosticsLogStore
    ) {
        self.dashboard = dashboard
        self.rideStore = rideStore
        self.weatherProvider = weatherProvider
        self.osmEnricher = osmEnricher
        self.logStore = logStore

        dashboard.onToggleNavigationRequested = { [weak self] shouldStart in
            guard let self else { return }
            if shouldStart {
                let target = self.activeDestination ?? MargSavedDestination(
                    name: dashboard.activeDestinationName,
                    subtitle: "Saved Route",
                    coordinate: MargCoordinate(latitude: 18.7481, longitude: 73.4072)
                )
                self.startNavigation(to: target)
            } else {
                self.stopNavigation()
            }
        }
    }

    public func requestLocationPermissions() {
        locationManager.requestAlwaysAuthorization()
        locationManager.startUpdatingLocation()
    }

    /// Keeps iOS background location + voice-prompt audio session alive so H.264 RTP streaming
    /// and navigation continue uninterrupted when the rider locks the phone in their pocket.
    public func setBackgroundStreamingKeepAlive(_ active: Bool) {
        if active && (dashboard?.screenOffStreamingEnabled ?? true) {
            locationManager.allowsBackgroundLocationUpdates = true
            locationManager.pausesLocationUpdatesAutomatically = false
            locationManager.showsBackgroundLocationIndicator = true
            locationManager.startUpdatingLocation()
            configureBackgroundAudioSession(active: true)
        } else if !isNavigating {
            locationManager.allowsBackgroundLocationUpdates = false
            locationManager.showsBackgroundLocationIndicator = false
            configureBackgroundAudioSession(active: false)
        }
    }

    private func configureBackgroundAudioSession(active: Bool) {
        let session = AVAudioSession.sharedInstance()
        do {
            if active {
                try session.setCategory(.playback, mode: .voicePrompt, options: [.mixWithOthers, .duckOthers])
                try session.setActive(true, options: [])
            } else {
                try session.setActive(false, options: [.notifyOthersOnDeactivation])
            }
        } catch {
            // Non-fatal on simulator or when another audio session owns exclusivity
        }
    }

    public func startNavigation(to destination: MargSavedDestination) {
        activeDestination = destination
        dashboard?.activeDestinationName = destination.name
        dashboard?.isNavigating = true
        isNavigating = true
        isOffRoute = false
        lastSpokenStepIndex = -1

        // Begin live ride telemetry recording
        rideStartedAt = Date()
        rideDistanceMeters = 0
        rideMaxSpeedKmh = 0
        rideTrackPoints = []
        lastRecordedLocation = currentLocation

        if dashboard?.screenOffStreamingEnabled == true {
            locationManager.allowsBackgroundLocationUpdates = true
            locationManager.pausesLocationUpdatesAutomatically = false
        }
        locationManager.startUpdatingLocation()

        let origin: MargCoordinate
        if let loc = currentLocation {
            origin = MargCoordinate(latitude: loc.coordinate.latitude, longitude: loc.coordinate.longitude)
        } else {
            origin = MargCoordinate(latitude: 18.5204, longitude: 73.8567) // Default Pune fallback on simulator
        }

        Task { [weak self] in
            await self?.buildRoute(from: origin, to: destination, isReroute: false)
        }
    }

    public func stopNavigation() {
        guard isNavigating else { return }
        isNavigating = false
        dashboard?.isNavigating = false
        isOffRoute = false
        locationManager.allowsBackgroundLocationUpdates = false

        finalizeAndSaveRideRecord()

        activeRoute = nil
        activeStepIndex = 0
        var snap = navigationSnapshot
        snap.isNavigating = false
        snap.isOffRoute = false
        navigationSnapshot = snap
        onSnapshotUpdated?(snap)
        onRouteChanged?(nil)
        logStore?.record(category: "Nav", message: "Stopped navigation and saved ride summary.")
    }

    private func buildRoute(from origin: MargCoordinate, to destination: MargSavedDestination, isReroute: Bool) async {
        let route = (try? await mapProvider.calculateRoute(from: origin, to: destination))
            ?? MargRoutePlan(
                destinationName: destination.name,
                destinationCoordinate: destination.coordinate,
                totalDistanceMeters: 5000,
                totalDurationSeconds: 420,
                polyline: [origin, destination.coordinate],
                steps: [
                    MargRouteStep(
                        instruction: "Head toward \(destination.name)",
                        direction: .straight,
                        distanceMeters: 5000,
                        durationSeconds: 420,
                        coordinate: destination.coordinate
                    )
                ]
            )

        activeRoute = route
        activeStepIndex = 0
        isOffRoute = false
        lastSpokenStepIndex = -1
        onRouteChanged?(route)
        refreshNavigationSnapshot()
        speakCurrentStepIfNeeded()

        logStore?.record(
            category: "Nav",
            message: "\(isReroute ? "Recalculated" : "Built") OSRM route to \(destination.name) (\(String(format: "%.1f", route.totalDistanceMeters / 1000.0)) km)."
        )
    }

    private func processLocationUpdate(_ location: CLLocation) {
        currentLocation = location
        dashboard?.gpsAccuracyMeters = location.horizontalAccuracy >= 0 ? location.horizontalAccuracy : nil
        onLocationUpdated?(location)

        weatherProvider?.refresh(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude)
        osmEnricher?.refresh(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            altitudeMeters: location.altitude
        )

        guard isNavigating else { return }

        // Accumulate live ride distance & track
        if let prev = lastRecordedLocation {
            let delta = location.distance(from: prev)
            if delta >= 5 && delta < 500 {
                rideDistanceMeters += delta
                rideTrackPoints.append(MargCoordinate(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude))
                if rideTrackPoints.count > 240 {
                    rideTrackPoints = stride(from: 0, to: rideTrackPoints.count, by: 2).map { rideTrackPoints[$0] }
                }
            }
        }
        lastRecordedLocation = location
        if location.speed >= 0 {
            let kmh = location.speed * 3.6
            if kmh > rideMaxSpeedKmh { rideMaxSpeedKmh = kmh }
        }

        // Advance active step or trigger automatic off-route recalculation (>45m)
        if let route = activeRoute, !route.steps.isEmpty {
            let idx = min(activeStepIndex, route.steps.count - 1)
            let stepCoord = route.steps[idx].coordinate
            let stepLoc = CLLocation(latitude: stepCoord.latitude, longitude: stepCoord.longitude)
            if location.distance(from: stepLoc) < 30, idx + 1 < route.steps.count {
                activeStepIndex = idx + 1
                speakCurrentStepIfNeeded()
            }

            let minDistToPolyline = nearestDistanceMeters(from: location, polyline: route.polyline)
            if minDistToPolyline > 45.0,
               Date().timeIntervalSince(lastRerouteAt) >= 15.0,
               let dest = activeDestination {
                isOffRoute = true
                lastRerouteAt = Date()
                refreshNavigationSnapshot()
                let origin = MargCoordinate(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude)
                Task { [weak self] in
                    await self?.buildRoute(from: origin, to: dest, isReroute: true)
                }
                return
            }
        }

        refreshNavigationSnapshot()
    }

    private func refreshNavigationSnapshot() {
        var snap = TFTNavigationSnapshot()
        snap.isNavigating = isNavigating
        snap.isOffRoute = isOffRoute
        snap.gpsAccuracyMeters = dashboard?.gpsAccuracyMeters

        if let route = activeRoute {
            let idx = min(activeStepIndex, max(0, route.steps.count - 1))
            let step = route.steps.indices.contains(idx) ? route.steps[idx] : nil
            snap.destinationName = route.destinationName
            snap.maneuverDirection = step?.direction ?? .straight
            snap.instructionText = step?.instruction ?? "Proceed to \(route.destinationName)"

            if let loc = currentLocation, let step {
                let target = CLLocation(latitude: step.coordinate.latitude, longitude: step.coordinate.longitude)
                snap.maneuverDistanceMeters = Int(loc.distance(from: target).rounded())
            } else {
                snap.maneuverDistanceMeters = Int((step?.distanceMeters ?? 0).rounded())
            }

            let remainingSteps = route.steps.dropFirst(idx)
            let remDistM = remainingSteps.reduce(0.0) { $0 + $1.distanceMeters }
            let remDurS = remainingSteps.reduce(0.0) { $0 + $1.durationSeconds }
            snap.remainingDistanceKm = max(0.1, remDistM / 1000.0)
            snap.durationRemainingMin = max(1, Int((remDurS / 60.0).rounded()))

            let etaDate = Date().addingTimeInterval(remDurS)
            let fmt = DateFormatter()
            fmt.dateFormat = "HH:mm"
            snap.etaText = fmt.string(from: etaDate)
        } else {
            snap.destinationName = dashboard?.activeDestinationName ?? "Saarathi"
        }

        navigationSnapshot = snap
        onSnapshotUpdated?(snap)
    }

    private func speakCurrentStepIfNeeded() {
        guard let mode = dashboard?.voiceMode, mode != .off else { return }
        guard activeStepIndex != lastSpokenStepIndex,
              let route = activeRoute,
              route.steps.indices.contains(activeStepIndex) else { return }
        lastSpokenStepIndex = activeStepIndex

        switch mode {
        case .off:
            break
        case .chime:
            AudioServicesPlaySystemSound(1057)
        case .fullTTS:
            let step = route.steps[activeStepIndex]
            let dist = step.distanceMeters >= 1000
                ? String(format: "In %.1f kilometers, ", step.distanceMeters / 1000.0)
                : "In \(Int(step.distanceMeters.rounded())) meters, "
            let utterance = AVSpeechUtterance(string: dist + step.instruction)
            utterance.rate = AVSpeechUtteranceDefaultSpeechRate
            speechSynthesizer.stopSpeaking(at: .immediate)
            speechSynthesizer.speak(utterance)
        }
    }

    private func finalizeAndSaveRideRecord() {
        guard let start = rideStartedAt, rideDistanceMeters >= 100 else { return }
        let elapsed = max(1, Date().timeIntervalSince(start))
        let km = rideDistanceMeters / 1000.0
        let avgKmh = km / (elapsed / 3600.0)
        let title = activeDestination?.name ?? "Recorded Ride"
        let record = MargRideRecord(
            title: title,
            startedAt: start,
            durationSeconds: elapsed,
            distanceKm: km,
            averageSpeedKmh: avgKmh,
            maxSpeedKmh: max(avgKmh, rideMaxSpeedKmh),
            trackPoints: rideTrackPoints,
            isActiveRide: false
        )
        rideStore?.recordRide(record)
        rideStartedAt = nil
    }

    private func nearestDistanceMeters(from loc: CLLocation, polyline: [MargCoordinate]) -> Double {
        guard !polyline.isEmpty else { return 0 }
        var best = Double.greatestFiniteMagnitude
        for pt in polyline {
            let d = loc.distance(from: CLLocation(latitude: pt.latitude, longitude: pt.longitude))
            if d < best { best = d }
        }
        return best
    }
}

extension NavigationCoordinator: @preconcurrency CLLocationManagerDelegate {
    public nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let last = locations.last else { return }
        Task { @MainActor [weak self] in
            self?.processLocationUpdate(last)
        }
    }
}
