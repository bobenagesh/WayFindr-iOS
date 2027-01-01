//
//  AppContainer.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 6: Central Dependency Container wiring Phone UI, TripperConnectionManager,
//  5-Way JoystickRouter, PhoneMediaBridge, OBDManager, BoschBLETPMSProvider,
//  MargWeatherProvider, OSMTelemetryEnricher, Headless TFTDisplayEngine,
//  H264RTPStreamer, Shared NavigationCoordinator & Apple CarPlay Scene.
//

import Combine
import CoreLocation
import Foundation
import UIKit

@MainActor
public final class MargDiagnosticsLogStore: ObservableObject {
    @Published public private(set) var entries: [MargLogEntry] = []
    private let maxEntries: Int = 200

    public init() {
        record(category: "App", message: "Marg (Saarathi) core container initialized.")
    }

    public func record(category: String, message: String) {
        entries.insert(MargLogEntry(category: category, message: message), at: 0)
        if entries.count > maxEntries {
            entries.removeLast(entries.count - maxEntries)
        }
        MargSanitizedLogger.info("[\(category)] \(message)")
    }

    public func clear() {
        entries.removeAll()
    }
}

@MainActor
public final class AppContainer {
    public static let shared = AppContainer()

    public let appearance = MargAppearanceSettings()
    public let thermalMonitor = MargThermalMonitor()
    public let vehicleStore = MargVehicleStore()
    public let diagnosticsLog = MargDiagnosticsLogStore()
    public let dashboard = MargDashboardState()
    public let destinationStore = MargDestinationStore()
    public let rideStore = MargRideHistoryStore()
    public let wallpaperStore = MargIdleWallpaperStore()
    public let tripperConnection = TripperConnectionManager()

    // Stage 4 Hardware, Media & Telemetry Bridges
    public let joystickRouter = JoystickRouter()
    public let phoneMedia = PhoneMediaBridge()
    public let obdManager = OBDManager()
    public let tpmsProvider = BoschBLETPMSProvider()
    public let weatherProvider = MargWeatherProvider()
    public let osmEnricher = OSMTelemetryEnricher()

    // Stage 5 Headless Off-Screen TFT Renderer & VideoToolbox H.264 RTP Streamer
    public let tftEngine = TFTDisplayEngine()
    public let h264Streamer = H264RTPStreamer()

    // Stage 6 Shared NavigationCoordinator (Synced across Tripper Dash TFT & CarPlay)
    public let navigationCoordinator = NavigationCoordinator()

    public var onCarPlayLocationUpdated: ((CLLocation) -> Void)?
    public var onCarPlayRouteChanged: ((MargRoutePlan?) -> Void)?
    public var onCarPlaySnapshotUpdated: ((TFTNavigationSnapshot) -> Void)?
    public var onCarPlaySafetyAlert: ((String) -> Void)?
    public var onCarPlayMapThemeChanged: ((Bool) -> Void)?

    private var snapshotSyncTask: Task<Void, Never>?
    private var cachedWallpaperCGImage: CGImage?
    private var cachedWallpaperBytesCount: Int = -1

    /// Latest navigation snapshot populated by NavigationCoordinator.
    public var currentNavigationSnapshot = TFTNavigationSnapshot()

    public init() {
        // Always-on, non-overwriting ride audit logger (Debug + Release).
        DashAuditLogger.shared.startSession()
        tripperConnection.attach(
            dashboard: dashboard,
            vehicleStore: vehicleStore,
            logStore: diagnosticsLog
        )
        wireStage4Sensors()
        wireStage5TFTPipeline()
        wireStage6NavigationAndCarPlay()

        if let active = vehicleStore.activeVehicle {
            tpmsProvider.recommendedPSI = active.recommendedFrontPSI
            if let fHex = active.frontTPMSSensorHexID { tpmsProvider.pairSensor(hexID: fHex, to: .front) }
            if let rHex = active.rearTPMSSensorHexID { tpmsProvider.pairSensor(hexID: rHex, to: .rear) }
            diagnosticsLog.record(
                category: "Vehicles",
                message: "Active saved vehicle: \(active.name) (\(active.confirmedSSID), rec \(Int(active.recommendedFrontPSI)) PSI)."
            )
        }
    }

    /// Starts Bluetooth / Location hardware services cleanly AFTER the UIWindowScene & SplashView are active.
    /// Note: TPMS BLE scanning stays OFF unless Front/Rear sensors are paired (or Settings Scanner is opened),
    /// protecting the shared 2.4 GHz radio during Tripper Dash H.264 Wi-Fi streaming.
    public func startPostLaunchServices() {
        navigationCoordinator.requestLocationPermissions()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard let self else { return }
            self.obdManager.startBluetoothScanning()
            self.tpmsProvider.startDutyCycledMonitoringIfPaired()
        }
    }

    public func pairTPMSSensor(hexID: String, to wheel: TireWheel) {
        tpmsProvider.pairSensor(hexID: hexID, to: wheel)
        if let activeID = vehicleStore.activeVehicle?.id {
            vehicleStore.updateTPMSSensor(for: activeID, wheelIsFront: wheel == .front, hexID: hexID)
        }
        diagnosticsLog.record(category: "TPMS", message: "Paired BLE TPMS sensor \(hexID) to \(wheel.rawValue) wheel.")
        pushTFTSnapshot()
    }

    public func unpairTPMSSensor(wheel: TireWheel) {
        tpmsProvider.unpairSensor(wheel: wheel)
        if let activeID = vehicleStore.activeVehicle?.id {
            vehicleStore.updateTPMSSensor(for: activeID, wheelIsFront: wheel == .front, hexID: nil)
        }
        diagnosticsLog.record(category: "TPMS", message: "Unlinked BLE TPMS sensor from \(wheel.rawValue) wheel.")
        pushTFTSnapshot()
    }

    private func wireStage4Sensors() {
        // 1. 5-Way Handlebar Joystick -> JoystickRouter -> Phone/Media/Screens
        tripperConnection.telemetryStore.onRawButtonEvent = { [weak self] event in
            guard let self else { return }
            let wasMenuOpen = self.joystickRouter.isMenuDrawerOpen
            self.joystickRouter.handleRawButtonEvent(event)
            if !wasMenuOpen && self.joystickRouter.isMenuDrawerOpen {
                self.tftEngine.exitNavigationToMenu()
            }
        }

        joystickRouter.onRequestImmediateFrame = { [weak self] in
            self?.pushTFTSnapshot()
            self?.tftEngine.requestImmediateFrame()
        }

        joystickRouter.phoneListCountProvider = { [weak self] tab in
            guard let self else { return 0 }
            switch tab {
            case .incoming: return 0
            case .recent: return self.phoneMedia.recentCalls.count
            case .missed: return self.phoneMedia.missedCalls.count
            }
        }

        joystickRouter.isCallVisibleProvider = { [weak self] in
            self?.phoneMedia.callStatus.isVisible ?? false
        }
        joystickRouter.isNavigatingProvider = { [weak self] in
            self?.dashboard.isNavigating ?? false
        }
        joystickRouter.isMovingFastProvider = { [weak self] in
            guard let self else { return false }
            let gpsSpeedKmh = max(0, (self.navigationCoordinator.currentLocation?.speed ?? 0) * 3.6)
            let bikeSpeedKmh = max(self.tripperConnection.telemetryStore.telemetry.speedKmh, Double(self.obdManager.telemetry.speedKmh))
            return max(gpsSpeedKmh, bikeSpeedKmh) > 2.0
        }
        joystickRouter.onExitNavigationToMenu = { [weak self] in
            self?.exitNavigationToMenu()
        }
        joystickRouter.onIdleStateChanged = { [weak self] isIdle in
            self?.diagnosticsLog.record(category: "Dash", message: isIdle ? "Dash entered Idle Clock." : "Dash woke from Idle Clock.")
            self?.pushTFTSnapshot()
        }
        joystickRouter.onAnswerCall = { [weak self] in
            self?.phoneMedia.answerIncomingCall()
            self?.diagnosticsLog.record(category: "Call", message: "Joystick UP: Answer incoming call.")
        }
        joystickRouter.onRejectOrEndCall = { [weak self] in
            self?.phoneMedia.rejectOrEndCall()
            self?.diagnosticsLog.record(category: "Call", message: "Joystick DOWN: Reject / end call.")
        }
        joystickRouter.onPhoneCallBack = { [weak self] tab, cursor in
            guard let self else { return }
            let list = (tab == .missed) ? self.phoneMedia.missedCalls : self.phoneMedia.recentCalls
            guard !list.isEmpty else { return }
            let idx = min(max(0, cursor), list.count - 1)
            let item = list[idx]
            self.phoneMedia.callBack(item: item)
            self.diagnosticsLog.record(category: "Call", message: "Joystick CENTER: Calling back \(item.callerName).")
        }
        joystickRouter.onNextTrack = { [weak self] in
            self?.phoneMedia.nextTrack()
        }
        joystickRouter.onPrevTrack = { [weak self] in
            self?.phoneMedia.previousTrack()
        }
        joystickRouter.onTogglePlayPause = { [weak self] in
            self?.phoneMedia.togglePlayPause()
        }
        joystickRouter.onVolumeUp = { [weak self] in
            self?.phoneMedia.volumeUp()
            self?.pushTFTSnapshot()
        }
        joystickRouter.onVolumeDown = { [weak self] in
            self?.phoneMedia.volumeDown()
            self?.pushTFTSnapshot()
        }
        joystickRouter.onCycleVoiceMode = { [weak self] in
            guard let self else { return }
            let modes = VoiceGuidanceMode.allCases
            if let idx = modes.firstIndex(of: self.dashboard.voiceMode) {
                self.dashboard.voiceMode = modes[(idx + 1) % modes.count]
                self.diagnosticsLog.record(category: "Voice", message: "Voice guidance -> \(self.dashboard.voiceMode.rawValue).")
            }
        }
        joystickRouter.onZoomIn = { [weak self] in
            self?.tftEngine.adjustMapZoom(delta: 1)
            self?.diagnosticsLog.record(category: "Nav", message: "Joystick UP: Map zoom in.")
        }
        joystickRouter.onZoomOut = { [weak self] in
            self?.tftEngine.adjustMapZoom(delta: -1)
            self?.diagnosticsLog.record(category: "Nav", message: "Joystick DOWN: Map zoom out.")
        }
        joystickRouter.onRecenterMap = { [weak self] in
            self?.tftEngine.recenterMap()
            self?.diagnosticsLog.record(category: "Nav", message: "Joystick: Recenter map.")
        }
        joystickRouter.onScreenChanged = { [weak self] screen in
            guard let self else { return }
            self.diagnosticsLog.record(category: "Dash", message: "5-way joystick switched screen to \(screen.rawValue).")
            if screen == .music && self.joystickRouter.rootScreen == .music {
                let track = self.phoneMedia.currentTrack
                if !track.title.isEmpty {
                    self.tripperConnection.sendNowPlaying(
                        title: track.title,
                        album: track.album,
                        artist: track.artist,
                        isPlaying: track.isPlaying
                    )
                }
            }
            if screen != .navigation {
                self.tftEngine.exitNavigationToMenu()
            }
            self.pushTFTSnapshot()
        }
        joystickRouter.onLeavingMusic = { [weak self] in
            // Release OEM yellow media strip strictly on music -> non-music or music -> idle transitions.
            self?.tripperConnection.releaseOEMMediaBar()
        }

        // 2. Phone Media & CallKit -> K1G Tripper Dash metadata packets
        phoneMedia.onTrackChanged = { [weak self] track in
            guard let self else { return }
            // Only send 05 17 55 (OEM media bar) when Music screen is actively displayed (not on .menu(1) or idle).
            if self.joystickRouter.rootScreen == .music && !self.joystickRouter.isIdleOverlayVisible {
                self.tripperConnection.sendNowPlaying(
                    title: track.title,
                    album: track.album,
                    artist: track.artist,
                    isPlaying: track.isPlaying
                )
            }
            self.pushTFTSnapshot()
        }
        phoneMedia.onCallStatusChanged = { [weak self] status in
            self?.tripperConnection.sendCallState(status.k1gCode)
            self?.pushTFTSnapshot()
        }

        // 3. TPMS 32 PSI Symmetric Alert Logging & CarPlay CPAlertTemplate Forwarding
        tpmsProvider.onAlertChanged = { [weak self] wheel, reading, level in
            let msg = "\(wheel.rawValue) \(level.alertTitle): \(String(format: "%.1f", reading.pressurePSI)) PSI (rec \(Int(self?.tpmsProvider.recommendedPSI ?? 32)) PSI)"
            self?.diagnosticsLog.record(category: "TPMS", message: msg)
            if level.isCriticalRed {
                self?.onCarPlaySafetyAlert?(msg)
            }
            self?.pushTFTSnapshot()
        }
    }

    private func wireStage6NavigationAndCarPlay() {
        appearance.onTFTThemeChanged = { [weak self] mode in
            guard let self else { return }
            let isLight = mode.resolvedIsLight()
            self.onCarPlayMapThemeChanged?(isLight)
            self.pushTFTSnapshot()
            self.diagnosticsLog.record(category: "Theme", message: "TFT & Map theme set to \(mode.rawValue) (\(isLight ? "Light" : "Dark")).")
        }
        appearance.onNavigationMarkerChanged = { [weak self] style in
            self?.pushTFTSnapshot()
            self?.diagnosticsLog.record(category: "Nav", message: "Navigation rider marker switched to \(style.rawValue).")
        }
        applyMapProviderSelection(appearance.mapProvider)
        appearance.onMapProviderChanged = { [weak self] provider in
            self?.applyMapProviderSelection(provider)
            self?.pushTFTSnapshot()
            self?.diagnosticsLog.record(category: "Map", message: "Map provider switched to \(provider.displayTitle) (Phone & TFT).")
        }
        appearance.onDashBasemapChanged = { [weak self] basemap in
            self?.tftEngine.exitNavigationToMenu()
            self?.pushTFTSnapshot()
            self?.diagnosticsLog.record(category: "Map", message: "TFT Dash basemap switched to \(basemap.displayTitle).")
        }

        navigationCoordinator.use12HourClockProvider = { [weak self] in
            self?.tripperConnection.telemetryStore.telemetry.use12HourClock ?? true
        }
        navigationCoordinator.attach(
            dashboard: dashboard,
            rideStore: rideStore,
            weatherProvider: weatherProvider,
            osmEnricher: osmEnricher,
            logStore: diagnosticsLog
        )
        navigationCoordinator.onSnapshotUpdated = { [weak self] snap in
            self?.currentNavigationSnapshot = snap
            self?.pushTFTSnapshot()
            self?.onCarPlaySnapshotUpdated?(snap)
        }
        navigationCoordinator.onRouteChanged = { [weak self] route in
            guard let self else { return }
            if route != nil && self.joystickRouter.rootScreen != .navigation {
                self.joystickRouter.recordUserInteraction()
                self.joystickRouter.selectScreen(.navigation)
            }
            self.onCarPlayRouteChanged?(route)
        }
        navigationCoordinator.onExitNavigationRequested = { [weak self] in
            self?.exitNavigationToMenu()
        }
        navigationCoordinator.onLocationUpdated = { [weak self] loc in
            self?.joystickRouter.handleMovementSample(
                speedMps: loc.speed,
                horizontalAccuracy: loc.horizontalAccuracy
            )
            self?.onCarPlayLocationUpdated?(loc)
        }
    }

    private func applyMapProviderSelection(_ provider: MargMapProviderOption) {
        switch provider {
        case .appleMaps:
            navigationCoordinator.mapProvider = AppleMapsProvider()
        case .osm, .googleMaps:
            navigationCoordinator.mapProvider = OSRMAndOpenFreeMapProvider()
        }
    }

    private func wireStage5TFTPipeline() {
        tripperConnection.ambientTempProvider = { [weak self] in
            Int((self?.weatherProvider.weather.temperatureC ?? 26.0).rounded())
        }

        // Off-main direct handoff from CoreGraphics renderQueue -> VideoToolbox encodeQueue
        let streamer = h264Streamer
        tftEngine.onFrameReady = { sendablePB, targetFPS in
            streamer.encode(pixelBuffer: sendablePB.buffer, targetFPS: targetFPS, frameHash: sendablePB.frameHash)
        }

        tftEngine.onProjectionLatchTick = { [weak self] in
            Task { @MainActor [weak self] in
                self?.tripperConnection.sendProjectionFrameLatch()
            }
        }

        h264Streamer.onStatsUpdated = { [weak self] stats in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.dashboard.streamFPS = stats.fps
                self.dashboard.streamBitrateKbps = stats.bitrateKbps
            }
        }

        tripperConnection.onReadyForH264Stream = { [weak self] ssid in
            guard let self else { return }
            self.navigationCoordinator.setBackgroundStreamingKeepAlive(true)
            self.joystickRouter.resetInactivityTimer()
            if self.joystickRouter.activeScreen != .music {
                self.tripperConnection.releaseOEMMediaBar()
            }
            self.tftEngine.updateThermalState(self.thermalMonitor.thermalState)
            self.pushTFTSnapshot()
            self.h264Streamer.start(dashIPv4: K1GConstants.dashIPv4, videoPort: K1GConstants.videoPort)
            self.tftEngine.start()
            self.startSnapshotSyncLoop()
            self.diagnosticsLog.record(
                category: "Stream",
                message: "Started 526x300 H.264 RTP stream to \(ssid) (\(K1GConstants.dashIPv4):\(K1GConstants.videoPort)) with screen-off keep-alive."
            )
        }

        tripperConnection.onStreamMustStop = { [weak self] in
            guard let self else { return }
            self.snapshotSyncTask?.cancel()
            self.snapshotSyncTask = nil
            self.joystickRouter.stopInactivityTimer()
            self.tftEngine.exitNavigationToMenu()
            self.tftEngine.stop()
            self.h264Streamer.stop()
            self.navigationCoordinator.setBackgroundStreamingKeepAlive(false)
            self.dashboard.streamFPS = 0
            self.dashboard.streamBitrateKbps = 0
        }
    }

    private func startSnapshotSyncLoop() {
        snapshotSyncTask?.cancel()
        snapshotSyncTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled, let self else { break }
                self.tftEngine.updateThermalState(self.thermalMonitor.thermalState)
                self.pushTFTSnapshot()
            }
        }
    }

    /// Single centralized exit path for ALL route terminations (iPhone Stop Route, handlebar Back/Home,
    /// arrival, cancel, or error): tears down route guidance, cancels active basemap/reroute tasks,
    /// returns root state cleanly to `.menu`, and releases OEM media bar.
    public func exitNavigationToMenu() {
        joystickRouter.recordUserInteraction()
        if navigationCoordinator.isNavigating {
            navigationCoordinator.stopNavigation()
        }
        tftEngine.exitNavigationToMenu()
        joystickRouter.returnToMenu(selecting: .navigation)
        tripperConnection.releaseOEMMediaBar()
        diagnosticsLog.record(category: "Nav", message: "Exited Navigation cleanly to root .menu.")
        pushTFTSnapshot()
    }

    public func pushTFTSnapshot() {
        if let data = wallpaperStore.customPhotoData {
            if data.count != cachedWallpaperBytesCount {
                cachedWallpaperCGImage = UIImage(data: data)?.cgImage
                cachedWallpaperBytesCount = data.count
            }
        } else {
            cachedWallpaperCGImage = nil
            cachedWallpaperBytesCount = -1
        }

        var nav = currentNavigationSnapshot
        nav.isNavigating = dashboard.isNavigating
        nav.destinationName = dashboard.activeDestinationName
        nav.gpsAccuracyMeters = dashboard.gpsAccuracyMeters
        nav.activeRoadAlert = osmEnricher.roadTelemetry.activeHazardAlert

        let snap = TFTRenderSnapshot(
            activeScreen: joystickRouter.activeScreen,
            navigation: nav,
            media: phoneMedia.currentTrack,
            albumArtCGImage: phoneMedia.albumArtwork?.cgImage,
            callStatus: phoneMedia.callStatus,
            missedCallsCount: phoneMedia.missedCallsCount,
            recentCalls: phoneMedia.recentCalls,
            missedCalls: phoneMedia.missedCalls,
            phoneSubTab: joystickRouter.phoneSubTab,
            phoneListCursor: joystickRouter.phoneListCursor,
            weather: weatherProvider.weather,
            obd: obdManager.snapshot,
            bike: tripperConnection.telemetryStore.telemetry,
            osmRoad: osmEnricher.roadTelemetry,
            frontTPMS: tpmsProvider.frontReading,
            rearTPMS: tpmsProvider.rearReading,
            frontAlert: tpmsProvider.frontAlert,
            rearAlert: tpmsProvider.rearAlert,
            recommendedPSI: tpmsProvider.recommendedPSI,
            idleWallpaperMode: wallpaperStore.mode,
            idleWallpaperCGImage: cachedWallpaperCGImage,
            wallpaperZoom: wallpaperStore.zoom,
            wallpaperOffsetX: wallpaperStore.offsetX,
            wallpaperOffsetY: wallpaperStore.offsetY,
            wallpaperDimOpacity: wallpaperStore.dimOpacity,
            isLightTheme: appearance.tftMapTheme.resolvedIsLight(),
            navigationMarker: appearance.navigationMarker,
            mapProvider: appearance.mapProvider,
            dashBasemap: appearance.dashBasemap,
            showMapKitLegalNotice: appearance.showMapKitLegalNotice,
            isMenuDrawerOpen: joystickRouter.isMenuDrawerOpen,
            isIdle: joystickRouter.isIdle,
            menuCursorIndex: joystickRouter.menuCursorIndex,
            showTPMSInBar: joystickRouter.showTPMSInBar,
            volumePercent: phoneMedia.volumePercent,
            flashPhaseOn: false,
            timestamp: Date()
        )
        tftEngine.updateSnapshot(snap)
    }
}
