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

    public var mapProvider: any MargMapProviderProtocol

    public var onSnapshotUpdated: ((TFTNavigationSnapshot) -> Void)?
    public var onRouteChanged: ((MargRoutePlan?) -> Void)?
    public var onLocationUpdated: ((CLLocation) -> Void)?
    public var onExitNavigationRequested: (() -> Void)?
    /// Returns whether the cluster uses 12-hour clock (`03 08 = AA`) so ETA matches the OEM clock.
    public var use12HourClockProvider: (() -> Bool)?

    private let locationManager = CLLocationManager()
    private let speechSynthesizer = AVSpeechSynthesizer()

    // Bulletproof iOS lock-screen / minimized keep-alive:
    // Uses AVAudioPlayer (managed by mediaserverd) instead of AVAudioEngine so Bluetooth HFP/A2DP
    // audio route changes NEVER throw AVAudioEngine graph/sample-rate NSExceptions.
    private var keepAliveAudioPlayer: AVAudioPlayer?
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
    private var consecutiveOffRouteFixes: Int = 0
    private var rerouteRequestID: UInt64 = 0
    private var rerouteTask: Task<Void, Never>?
    private var lastSpokenStepIndex: Int = -1
    private var smoothedHeadingDegrees: Double = 0.0
    private var hasValidHeading: Bool = false
    private var lastHeadingLogAt: Date = .distantPast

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
        let routeObs = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.shouldMaintainBackgroundKeepAlive else { return }
                if self.keepAliveAudioPlayer?.isPlaying != true {
                    self.ensureSilentAudioLoopRunning()
                }
            }
        }
        lifecycleObservers = [bgObs, fgObs, intObs, resetObs, routeObs]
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
                if let onExit = self.onExitNavigationRequested {
                    onExit()
                } else {
                    self.stopNavigation()
                }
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
        if let player = keepAliveAudioPlayer, player.isPlaying {
            return
        }
        stopSilentAudioLoop()

        do {
            let wav = Self.makeSilentWAVData()
            let player = try AVAudioPlayer(data: wav)
            player.numberOfLoops = -1
            player.volume = 0.0
            player.prepareToPlay()
            player.play()
            keepAliveAudioPlayer = player
        } catch {
            // Non-fatal on simulator without audio hardware
        }
    }

    private func stopSilentAudioLoop() {
        keepAliveAudioPlayer?.stop()
        keepAliveAudioPlayer = nil
    }

    /// Generates a 1-second 8 kHz 16-bit mono pure-silence WAV buffer in memory (16,044 bytes).
    private static func makeSilentWAVData() -> Data {
        let sampleRate: UInt32 = 8_000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let dataSize: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let chunkSize: UInt32 = 36 + dataSize
        let byteRate: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)

        var data = Data(capacity: Int(44 + dataSize))
        func appendLE<T: FixedWidthInteger>(_ val: T) {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLE(chunkSize)
        data.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        data.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLE(UInt32(16))
        appendLE(UInt16(1)) // PCM
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLE(dataSize)
        data.append(Data(count: Int(dataSize))) // All zeros = pure silence
        return data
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

        rerouteTask?.cancel()
        rerouteTask = nil
        rerouteRequestID &+= 1
        consecutiveOffRouteFixes = 0

        let reqID = rerouteRequestID
        rerouteTask = Task { [weak self] in
            await self?.buildRoute(from: origin, to: destination, isReroute: false, requestID: reqID, offRouteDistM: 0)
        }
    }

    public func stopNavigation() {
        guard isNavigating else { return }
        rerouteTask?.cancel()
        rerouteTask = nil
        consecutiveOffRouteFixes = 0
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

    public nonisolated static func shouldAcceptReroute(requestID: UInt64, latestRequestID: UInt64) -> Bool {
        requestID == latestRequestID
    }

    /// Accuracy-aware off-route threshold: clamped to 40–65 m so divided highways don't thrash reroutes.
    public nonisolated static func offRouteThresholdMeters(horizontalAccuracy: Double) -> Double {
        let acc = max(0.0, horizontalAccuracy)
        return max(40.0, min(65.0, acc * 2.5))
    }

    /// Applies a completed route/reroute only if `requestID` matches the latest monotonic request.
    /// Never overwrites an existing valid route with a hardcoded 5 km straight line on reroute error.
    @discardableResult
    public func applyRerouteResult(_ route: MargRoutePlan?, requestID: UInt64) -> Bool {
        guard Self.shouldAcceptReroute(requestID: requestID, latestRequestID: rerouteRequestID) else {
            return false
        }
        guard let route else {
            // Preserve last valid activeRoute and keep off-route indicator visible.
            refreshNavigationSnapshot()
            return false
        }
        activeRoute = route
        activeStepIndex = 0
        isOffRoute = false
        consecutiveOffRouteFixes = 0
        lastSpokenStepIndex = -1
        onRouteChanged?(route)
        refreshNavigationSnapshot()
        speakCurrentStepIfNeeded()
        return true
    }

    private func buildRoute(
        from origin: MargCoordinate,
        to destination: MargSavedDestination,
        isReroute: Bool,
        requestID: UInt64,
        offRouteDistM: Double
    ) async {
        let startedAt = Date()
        let reason = isReroute ? "off_route" : "initial"

        do {
            let route = try await mapProvider.calculateRoute(from: origin, to: destination)
            guard !Task.isCancelled, isNavigating else { return }
            let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000.0)
            let applied = applyRerouteResult(route, requestID: requestID)
            DashAuditLogger.shared.log(
                "REROUTE",
                "reason=\(reason) offRouteDistM=\(Int(offRouteDistM)) reqId=\(requestID) finishedInMs=\(elapsedMs) result=\(applied ? "applied(\(route.polyline.count)pts)" : "stale_discarded")"
            )
            if applied {
                logStore?.record(
                    category: "Nav",
                    message: "\(isReroute ? "Recalculated" : "Built") route to \(destination.name) (\(String(format: "%.1f", route.totalDistanceMeters / 1000.0)) km)."
                )
            }
        } catch {
            let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000.0)
            DashAuditLogger.shared.log(
                "REROUTE",
                "reason=\(reason) offRouteDistM=\(Int(offRouteDistM)) reqId=\(requestID) finishedInMs=\(elapsedMs) result=error(\(error.localizedDescription)) preservedLastRoute=\(activeRoute != nil)"
            )
            _ = applyRerouteResult(nil, requestID: requestID)
        }
    }

    private func processLocationUpdate(_ location: CLLocation) {
        currentLocation = location
        dashboard?.gpsAccuracyMeters = location.horizontalAccuracy >= 0 ? location.horizontalAccuracy : nil

        // Prefer GPS course only when genuinely moving (>= 2.0 m/s ≈ 7.2 km/h); hold last valid heading when slow/stopped.
        if location.course >= 0 && location.speed >= 2.0 {
            if hasValidHeading {
                smoothedHeadingDegrees = Self.shortestArcHeading(
                    current: smoothedHeadingDegrees,
                    target: location.course,
                    alpha: 0.35
                )
            } else {
                smoothedHeadingDegrees = location.course.truncatingRemainder(dividingBy: 360.0)
                hasValidHeading = true
            }
        }

        if Date().timeIntervalSince(lastHeadingLogAt) >= 1.0 {
            lastHeadingLogAt = Date()
            let coordTag = MargSanitizedLogger.redactCoordinate(
                lat: location.coordinate.latitude,
                lon: location.coordinate.longitude
            )
            DashAuditLogger.shared.log(
                "HDG",
                "loc=\(coordTag) accM=\(Int(location.horizontalAccuracy)) spdMs=\(String(format: "%.1f", max(0, location.speed))) course=\(String(format: "%.1f", location.course)) hdg=\(String(format: "%.1f", smoothedHeadingDegrees))"
            )
        }

        onLocationUpdated?(location)

        weatherProvider?.refresh(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude)
        osmEnricher?.refresh(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            altitudeMeters: location.altitude
        )

        guard isNavigating else {
            refreshNavigationSnapshot()
            return
        }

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

        // Advance active step or trigger automatic off-route recalculation (> 28 m)
        if let route = activeRoute, !route.steps.isEmpty {
            let idx = min(activeStepIndex, route.steps.count - 1)
            let stepCoord = route.steps[idx].coordinate
            let stepLoc = CLLocation(latitude: stepCoord.latitude, longitude: stepCoord.longitude)
            if location.distance(from: stepLoc) < 30, idx + 1 < route.steps.count {
                activeStepIndex = idx + 1
                speakCurrentStepIfNeeded()
            }

            // Accuracy-aware reroute hysteresis: > max(40, min(65, acc * 2.5)) m for 3 consecutive valid moving fixes (acc < 25 m, speed > 1.5 m/s), 12 s cooldown.
            let minDistToPolyline = nearestDistanceMeters(from: location, polyline: route.polyline)
            let thresholdM = Self.offRouteThresholdMeters(horizontalAccuracy: location.horizontalAccuracy)
            let validFix = (location.horizontalAccuracy >= 0 && location.horizontalAccuracy < 25.0 && location.speed > 1.5)
            if validFix && minDistToPolyline > thresholdM {
                consecutiveOffRouteFixes += 1
            } else if minDistToPolyline <= thresholdM {
                consecutiveOffRouteFixes = 0
            }

            if consecutiveOffRouteFixes >= 3,
               Date().timeIntervalSince(lastRerouteAt) >= 12.0,
               let dest = activeDestination {
                isOffRoute = true
                lastRerouteAt = Date()
                consecutiveOffRouteFixes = 0
                refreshNavigationSnapshot()
                let origin = MargCoordinate(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude)
                rerouteTask?.cancel()
                rerouteRequestID &+= 1
                let reqID = rerouteRequestID
                rerouteTask = Task { [weak self] in
                    await self?.buildRoute(from: origin, to: dest, isReroute: true, requestID: reqID, offRouteDistM: minDistToPolyline)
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
        if let loc = currentLocation {
            snap.riderCoordinate = MargCoordinate(latitude: loc.coordinate.latitude, longitude: loc.coordinate.longitude)
        }
        snap.headingDegrees = smoothedHeadingDegrees
        snap.routePolyline = activeRoute?.polyline ?? []

        if let route = activeRoute, isNavigating {
            let idx = min(activeStepIndex, max(0, route.steps.count - 1))
            let step = route.steps.indices.contains(idx) ? route.steps[idx] : nil
            snap.destinationName = route.destinationName
            snap.maneuverDirection = step?.direction ?? .straight
            snap.instructionText = step?.instruction ?? "Proceed to \(route.destinationName)"

            let liveStepDistM: Double
            if let loc = currentLocation, let step {
                let target = CLLocation(latitude: step.coordinate.latitude, longitude: step.coordinate.longitude)
                liveStepDistM = loc.distance(from: target)
                snap.maneuverDistanceMeters = Int(liveStepDistM.rounded())
            } else {
                liveStepDistM = step?.distanceMeters ?? 0
                snap.maneuverDistanceMeters = Int(liveStepDistM.rounded())
            }

            // Subtract progress already made along the active step so ETA & remaining km count down smoothly.
            let futureSteps = route.steps.dropFirst(idx + 1)
            let futureDistM = futureSteps.reduce(0.0) { $0 + $1.distanceMeters }
            let futureDurS = futureSteps.reduce(0.0) { $0 + $1.durationSeconds }
            let activeStepTotalM = max(1.0, step?.distanceMeters ?? 1.0)
            let activeStepFrac = min(1.0, max(0.0, liveStepDistM / activeStepTotalM))
            let remDistM = futureDistM + min(liveStepDistM, activeStepTotalM)
            let remDurS = futureDurS + (step?.durationSeconds ?? 0.0) * activeStepFrac

            snap.remainingDistanceKm = max(0.1, remDistM / 1000.0)
            snap.durationRemainingMin = max(1, Int((remDurS / 60.0).rounded()))
            let use12h = use12HourClockProvider?() ?? true
            snap.etaText = Self.formatETA(from: Date(), remainingSeconds: remDurS, use12Hour: use12h)
        } else {
            snap.destinationName = dashboard?.activeDestinationName ?? ""
            snap.instructionText = (currentLocation != nil) ? "Free Ride • GPS Lock" : "Free Ride • Acquiring GPS"
        }

        navigationSnapshot = snap
        onSnapshotUpdated?(snap)
    }

    /// Shortest-arc angular interpolation across the 359° <-> 0° boundary (never spins backward).
    public nonisolated static func shortestArcHeading(current: Double, target: Double, alpha: Double = 0.35) -> Double {
        let normCurrent = (current.truncatingRemainder(dividingBy: 360.0) + 360.0).truncatingRemainder(dividingBy: 360.0)
        let normTarget = (target.truncatingRemainder(dividingBy: 360.0) + 360.0).truncatingRemainder(dividingBy: 360.0)
        let delta = ((normTarget - normCurrent + 540.0).truncatingRemainder(dividingBy: 360.0)) - 180.0
        let next = normCurrent + delta * alpha
        return (next.truncatingRemainder(dividingBy: 360.0) + 360.0).truncatingRemainder(dividingBy: 360.0)
    }

    /// Formats live ETA cleanly in 12-hour or 24-hour clock matching the Himalayan 450 cluster (`03 08`).
    public nonisolated static func formatETA(
        from now: Date,
        remainingSeconds: TimeInterval,
        use12Hour: Bool,
        calendar: Calendar = .current
    ) -> String {
        let etaDate = now.addingTimeInterval(max(0, remainingSeconds))
        let comps = calendar.dateComponents([.hour, .minute], from: etaDate)
        let rawH = comps.hour ?? 0
        let displayH: Int
        if use12Hour {
            let h12 = rawH % 12
            displayH = (h12 == 0) ? 12 : h12
        } else {
            displayH = rawH
        }
        return String(format: "%02d:%02d", displayH, comps.minute ?? 0)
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

    /// Zero-allocation equirectangular approximation (accurate within <0.2% at off-route scales).
    private func nearestDistanceMeters(from loc: CLLocation, polyline: [MargCoordinate]) -> Double {
        guard !polyline.isEmpty else { return 0 }
        let lat1 = loc.coordinate.latitude
        let lon1 = loc.coordinate.longitude
        let cosLat = cos(lat1 * .pi / 180.0)
        let metersPerDegLat = 111_132.92
        let metersPerDegLon = 111_412.84 * cosLat

        var bestSq = Double.greatestFiniteMagnitude
        for pt in polyline {
            let dy = (pt.latitude - lat1) * metersPerDegLat
            let dx = (pt.longitude - lon1) * metersPerDegLon
            let distSq = dx * dx + dy * dy
            if distSq < bestSq { bestSq = distSq }
        }
        return bestSq.squareRoot()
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
