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
import UIKit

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

    // Bulletproof iOS lock-screen / minimized keep-alive:
    // Calling AVAudioSession.setActive(true) alone does NOT activate iOS `audio` background mode;
    // a silent zero-amplitude PCM loop on AVAudioEngine keeps the process alive indefinitely
    // alongside continuous CoreLocation updates without interrupting or ducking rider music.
    private var keepAliveAudioEngine: AVAudioEngine?
    private var keepAlivePlayerNode: AVAudioPlayerNode?
    private var isStreamingKeepAliveActive: Bool = false
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    nonisolated(unsafe) private var lifecycleObservers: [NSObjectProtocol] = []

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
        locationManager.distanceFilter = kCLDistanceFilterNone
        installBackgroundLifecycleObservers()
    }

    deinit {
        for obs in lifecycleObservers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    private func installBackgroundLifecycleObservers() {
        let bgObs = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleEnteredBackground()
            }
        }
        let fgObs = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.endBackgroundGraceTask()
                if self?.shouldMaintainBackgroundKeepAlive == true {
                    self?.ensureSilentAudioLoopRunning()
                }
            }
        }
        let intObs = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let typeVal = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self, self.shouldMaintainBackgroundKeepAlive else { return }
                if typeVal == AVAudioSession.InterruptionType.ended.rawValue {
                    self.configureBackgroundAudioSession(active: true)
                    self.ensureSilentAudioLoopRunning()
                }
            }
        }
        let resetObs = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.shouldMaintainBackgroundKeepAlive else { return }
                self.stopSilentAudioLoop()
                self.configureBackgroundAudioSession(active: true)
                self.ensureSilentAudioLoopRunning()
            }
        }
        lifecycleObservers = [bgObs, fgObs, intObs, resetObs]
    }

    private var shouldMaintainBackgroundKeepAlive: Bool {
        (isStreamingKeepAliveActive || isNavigating) && (dashboard?.screenOffStreamingEnabled ?? true)
    }

    private func handleEnteredBackground() {
        guard shouldMaintainBackgroundKeepAlive else { return }
        endBackgroundGraceTask()
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "com.marg.tripper.keepalive") { [weak self] in
            Task { @MainActor [weak self] in
                self?.endBackgroundGraceTask()
            }
        }
        applyLocationBackgroundPolicy()
        configureBackgroundAudioSession(active: true)
        ensureSilentAudioLoopRunning()
    }

    private func endBackgroundGraceTask() {
        if backgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskID)
            backgroundTaskID = .invalid
        }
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
        let status = locationManager.authorizationStatus
        if status == .notDetermined {
            locationManager.requestAlwaysAuthorization()
        } else if status == .authorizedWhenInUse {
            locationManager.requestAlwaysAuthorization()
        }
        locationManager.startUpdatingLocation()
        applyLocationBackgroundPolicy()
    }

    /// Keeps iOS background location + silent zero-amplitude audio engine alive so H.264 RTP streaming
    /// and K1G heartbeats continue indefinitely when the rider locks the phone or switches apps.
    public func setBackgroundStreamingKeepAlive(_ active: Bool) {
        isStreamingKeepAliveActive = active
        applyLocationBackgroundPolicy()
        if shouldMaintainBackgroundKeepAlive {
            requestLocationPermissions()
            configureBackgroundAudioSession(active: true)
            ensureSilentAudioLoopRunning()
        } else {
            stopSilentAudioLoop()
            configureBackgroundAudioSession(active: false)
            endBackgroundGraceTask()
        }
    }

    private func applyLocationBackgroundPolicy() {
        let status = locationManager.authorizationStatus
        let authorized = (status == .authorizedAlways || status == .authorizedWhenInUse)
        if shouldMaintainBackgroundKeepAlive && authorized {
            locationManager.allowsBackgroundLocationUpdates = true
            locationManager.pausesLocationUpdatesAutomatically = false
            locationManager.showsBackgroundLocationIndicator = true
            locationManager.distanceFilter = kCLDistanceFilterNone
            locationManager.startUpdatingLocation()
        } else if !shouldMaintainBackgroundKeepAlive {
            locationManager.allowsBackgroundLocationUpdates = false
            locationManager.showsBackgroundLocationIndicator = false
        }
    }

    private func configureBackgroundAudioSession(active: Bool) {
        let session = AVAudioSession.sharedInstance()
        do {
            if active {
                // `.mixWithOthers` without `.duckOthers` keeps Spotify / Apple Music / intercom at full volume.
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                try session.setActive(true, options: [])
            } else {
                try session.setActive(false, options: [.notifyOthersOnDeactivation])
            }
        } catch {
            // Non-fatal on simulator or when another audio session owns exclusivity
        }
    }

    private func ensureSilentAudioLoopRunning() {
        if let engine = keepAliveAudioEngine, engine.isRunning, keepAlivePlayerNode?.isPlaying == true {
            return
        }
        stopSilentAudioLoop()

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000) else {
            return
        }
        buffer.frameLength = 16_000
        if let channelData = buffer.floatChannelData?[0] {
            // Pure silence (0.0) so rider hears zero noise while iOS keeps the `audio` background assertion active.
            memset(channelData, 0, Int(buffer.frameLength) * MemoryLayout<Float>.size)
        }

        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0.0
        do {
            try engine.start()
            player.scheduleBuffer(buffer, at: nil, options: .loops, completionHandler: nil)
            player.play()
            keepAliveAudioEngine = engine
            keepAlivePlayerNode = player
        } catch {
            // Non-fatal on simulator without audio hardware
        }
    }

    private func stopSilentAudioLoop() {
        keepAlivePlayerNode?.stop()
        keepAliveAudioEngine?.stop()
        keepAlivePlayerNode = nil
        keepAliveAudioEngine = nil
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
            applyLocationBackgroundPolicy()
            configureBackgroundAudioSession(active: true)
            ensureSilentAudioLoopRunning()
        }
        requestLocationPermissions()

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
        // Preserve background keep-alive if Tripper Dash is still streaming!
        applyLocationBackgroundPolicy()
        if !shouldMaintainBackgroundKeepAlive {
            stopSilentAudioLoop()
            configureBackgroundAudioSession(active: false)
        }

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

    public nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in
            self?.applyLocationBackgroundPolicy()
        }
    }
}
