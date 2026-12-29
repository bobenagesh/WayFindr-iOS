//
//  WayFindrStep5CarPlay.swift
//  WayFindr (Native iOS Replica)
//
//  Step 5: Apple CarPlay Navigation & Digital Instrument Cluster
//  - CPTemplateApplicationSceneDelegate hosting secondary MapEngineAdapterProtocol.makeCarPlayMapView()
//  - CPMapTemplate turn-by-turn navigation (CPNavigationSession / CPTrip / CPManeuver)
//  - Mirrored 8s offline MapLibre OSM failover, Mappls 2W/4W toggle, & glove-safe pan/recenter
//  - Proactive CarPlay CPNavigationAlert for Bosch TPMS low-PSI / puncture warnings
//  - Read-only CarPlay Telemetry CPInformationTemplate (zero keyboards / zero Mode 04 writes)
//  - CPInstrumentClusterController delegate for secondary digital cockpit cluster screens
//
//  Swift 6 Strict Concurrency | iOS 18.0+ / iOS 26-27 Ready
//  Entitlement: com.apple.developer.carplay-maps (wired in Step 6)
//

import Combine
import CoreLocation
import Foundation
import MapKit
import UIKit

#if canImport(CarPlay)
import CarPlay
#endif

// MARK: - 1. CarPlay Manifest & Entitlement Constants (Consumed by Step 6)

public enum WayFindrCarPlayConfiguration {
    /// Required Apple entitlement for navigation apps hosting a CPMapTemplate window.
    public static let mapsEntitlementKey = "com.apple.developer.carplay-maps"
    /// Info.plist UIApplicationSceneManifest role for primary CarPlay screen.
    public static let applicationSceneRole = "CPTemplateApplicationSceneSessionRoleApplication"
    /// Info.plist UIApplicationSceneManifest role for secondary CarPlay instrument cluster.
    public static let instrumentClusterSceneRole = "CPTemplateApplicationInstrumentClusterSceneSessionRoleApplication"
    /// Configuration name for primary CarPlay scene in Info.plist / project.yml.
    public static let primarySceneConfigName = "WayFindrCarPlayScene"
    /// Configuration name for instrument cluster scene in Info.plist / project.yml.
    public static let clusterSceneConfigName = "WayFindrCarPlayClusterScene"
}

// MARK: - 2. Shared iPhone <-> CarPlay Coordination Bridge

/// Single shared bridge linking the iPhone cockpit's `MapCoordinator` and `WayFindrHardwareCoordinator`
/// to both the primary CarPlay dashboard and secondary CarPlay instrument cluster without duplicating
/// BLE/OBD or map-engine instances.
@MainActor
public final class WayFindrCarPlaySharedBridge: ObservableObject {
    public static let shared = WayFindrCarPlaySharedBridge()

    @Published public private(set) var mapCoordinator: MapCoordinator
    @Published public private(set) var hardwareCoordinator: WayFindrHardwareCoordinator
    @Published public var activeManeuver: NavigationManeuver?
    @Published public var activeDestinationName: String = "Lonavala"
    @Published public private(set) var isCarPlayConnected: Bool = false
    @Published public private(set) var isInstrumentClusterConnected: Bool = false

    public init(
        mapCoordinator: MapCoordinator = MapCoordinator(),
        hardwareCoordinator: WayFindrHardwareCoordinator = WayFindrHardwareCoordinator()
    ) {
        self.mapCoordinator = mapCoordinator
        self.hardwareCoordinator = hardwareCoordinator
    }

    /// Call once from the iOS App entry point so CarPlay shares the exact live iPhone coordinators.
    public func attachLiveCoordinators(
        mapCoordinator: MapCoordinator,
        hardwareCoordinator: WayFindrHardwareCoordinator
    ) {
        self.mapCoordinator = mapCoordinator
        self.hardwareCoordinator = hardwareCoordinator
    }

    public func updateActiveManeuver(
        _ maneuver: NavigationManeuver?,
        destinationName: String? = nil
    ) {
        self.activeManeuver = maneuver
        if let destinationName, !destinationName.isEmpty {
            self.activeDestinationName = destinationName
        }
    }

    internal func setCarPlayConnected(_ connected: Bool) {
        isCarPlayConnected = connected
    }

    internal func setInstrumentClusterConnected(_ connected: Bool) {
        isInstrumentClusterConnected = connected
    }
}

#if canImport(CarPlay)

// MARK: - 3. Dedicated CarPlay Map Surface Host (Uses makeCarPlayMapView())

/// Hosts an independent secondary map surface from `MapEngineAdapterProtocol.makeCarPlayMapView()`
/// inside a CarPlay `CPWindow` or `CPInstrumentClusterController` window.
@MainActor
public final class CarPlayMapContainerViewController: UIViewController {
    private let mapCoordinator: MapCoordinator
    private let framing: MapViewportFraming

    private var hostedEngine: WayFindrMapEngine?
    private var hostedMapView: UIView?
    private var localCameraOverride: MapCameraState?
    private var cancellables: Set<AnyCancellable> = []

    public init(
        mapCoordinator: MapCoordinator,
        framing: MapViewportFraming = .carPlayCluster
    ) {
        self.mapCoordinator = mapCoordinator
        self.framing = framing
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        embedActiveEngineSurface()
        observeCoordinatorChanges()
    }

    /// Cleanly detaches the CarPlay map view without tearing down the iPhone's primary map surface.
    public func detachCarPlaySurface() {
        cancellables.removeAll()
        hostedMapView?.removeFromSuperview()
        hostedMapView = nil
        hostedEngine = nil
        localCameraOverride = nil
    }

    public func adjustZoom(delta: Double) {
        var next = localCameraOverride ?? mapCoordinator.cameraState
        next.canonicalZoom = min(max(next.canonicalZoom + delta, 2.0), 20.0)
        localCameraOverride = next
        mapCoordinator.currentAdapter.applyCamera(next, animated: true)
    }

    public func pan(by direction: CPMapTemplate.PanDirection) {
        var next = localCameraOverride ?? mapCoordinator.cameraState
        // Scale coordinate pan step inversely with zoom level for predictable glove-safe panning.
        let zoomFactor = pow(2.0, max(0.0, 15.0 - next.canonicalZoom))
        let stepDegrees = 0.0025 * zoomFactor

        if direction.contains(.up) { next.latitude += stepDegrees }
        if direction.contains(.down) { next.latitude -= stepDegrees }
        if direction.contains(.right) { next.longitude += stepDegrees }
        if direction.contains(.left) { next.longitude -= stepDegrees }

        next.latitude = min(max(next.latitude, -85.0), 85.0)
        next.longitude = min(max(next.longitude, -180.0), 180.0)
        localCameraOverride = next
        mapCoordinator.currentAdapter.applyCamera(next, animated: true)
    }

    public func recenterOnRider() {
        localCameraOverride = nil
        mapCoordinator.recenterOnRider()
        mapCoordinator.currentAdapter.applyCamera(mapCoordinator.cameraState, animated: true)
    }

    private func embedActiveEngineSurface() {
        let engine = mapCoordinator.activeEngine
        guard hostedEngine != engine || hostedMapView == nil else { return }

        hostedMapView?.removeFromSuperview()
        let adapter = mapCoordinator.currentAdapter
        let surface = adapter.makeCarPlayMapView()
        surface.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(surface)

        NSLayoutConstraint.activate([
            surface.topAnchor.constraint(equalTo: view.topAnchor),
            surface.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            surface.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        hostedMapView = surface
        hostedEngine = engine

        adapter.applyFraming(framing)
        adapter.applyThermalTier(mapCoordinator.thermalTier)
        adapter.applyCamera(localCameraOverride ?? mapCoordinator.cameraState, animated: false)
        adapter.renderRoute(mapCoordinator.activeRoute)

        SanitizedMapLogger.info("CarPlay map surface active using \(engine.rawValue).")
    }

    private func observeCoordinatorChanges() {
        mapCoordinator.$activeEngine
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.embedActiveEngineSurface()
                }
            }
            .store(in: &cancellables)

        mapCoordinator.$activeRoute
            .receive(on: RunLoop.main)
            .sink { [weak self] route in
                Task { @MainActor [weak self] in
                    self?.mapCoordinator.currentAdapter.renderRoute(route)
                }
            }
            .store(in: &cancellables)

        mapCoordinator.$thermalTier
            .receive(on: RunLoop.main)
            .sink { [weak self] tier in
                Task { @MainActor [weak self] in
                    self?.mapCoordinator.currentAdapter.applyThermalTier(tier)
                }
            }
            .store(in: &cancellables)
    }
}

// MARK: - 4. Primary Apple CarPlay Navigation Scene Delegate

@MainActor
public final class WayFindrCarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private let bridge: WayFindrCarPlaySharedBridge

    private var interfaceController: CPInterfaceController?
    private var carPlayWindow: CPWindow?
    private var mapViewController: CarPlayMapContainerViewController?
    private var mapTemplate: CPMapTemplate?
    private var activeNavigationSession: CPNavigationSession?
    private var lastAlertedTireTimestamp: Date?
    private var cancellables: Set<AnyCancellable> = []

    public override init() {
        self.bridge = .shared
        super.init()
    }

    public init(bridge: WayFindrCarPlaySharedBridge) {
        self.bridge = bridge
        super.init()
    }

    // MARK: CPTemplateApplicationSceneDelegate (Navigation App Lifecycle)

    public func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController,
        to window: CPWindow
    ) {
        self.interfaceController = interfaceController
        self.carPlayWindow = window
        bridge.setCarPlayConnected(true)

        let mapVC = CarPlayMapContainerViewController(
            mapCoordinator: bridge.mapCoordinator,
            framing: .carPlayCluster
        )
        self.mapViewController = mapVC
        window.rootViewController = mapVC

        let rootMapTemplate = buildRootMapTemplate()
        self.mapTemplate = rootMapTemplate
        interfaceController.setRootTemplate(rootMapTemplate, animated: false, completion: nil)

        observeBridgeAndHardware()
        refreshGuidanceIfNeeded()

        SanitizedMapLogger.info("Apple CarPlay navigation scene connected.")
    }

    public func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didDisconnect interfaceController: CPInterfaceController,
        from window: CPWindow
    ) {
        cancellables.removeAll()
        activeNavigationSession?.finishTrip()
        activeNavigationSession = nil
        mapViewController?.detachCarPlaySurface()
        mapViewController = nil
        window.rootViewController = nil
        carPlayWindow = nil
        mapTemplate = nil
        self.interfaceController = nil
        bridge.setCarPlayConnected(false)

        SanitizedMapLogger.info("Apple CarPlay navigation scene disconnected.")
    }

    // MARK: CPMapTemplate Construction & Glove-Safe Controls

    private func buildRootMapTemplate() -> CPMapTemplate {
        let template = CPMapTemplate()
        template.mapDelegate = self
        template.automaticallyHidesNavigationBar = false
        template.hidesButtonsWithNavigationBar = false
        configureNavigationBarButtons(for: template)
        configureMapButtons(for: template)
        return template
    }

    private func configureNavigationBarButtons(for template: CPMapTemplate) {
        let engineButton = CPBarButton(title: shortEngineLabel(bridge.mapCoordinator.activeEngine)) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.cycleMapEngine()
            }
        }

        var leadingButtons: [CPBarButton] = [engineButton]
        if bridge.mapCoordinator.activeEngine == .mappls {
            let profileTitle = bridge.mapCoordinator.mapplsProfile == .biking ? "2W" : "4W"
            let profileButton = CPBarButton(title: profileTitle) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.bridge.mapCoordinator.toggleMapplsRoutingProfile()
                    if let currentTemplate = self?.mapTemplate {
                        self?.configureNavigationBarButtons(for: currentTemplate)
                    }
                }
            }
            leadingButtons.append(profileButton)
        }
        template.leadingNavigationBarButtons = leadingButtons

        let telemetryButton = CPBarButton(title: "Telemetry") { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.presentReadOnlyTelemetryTemplate()
            }
        }
        template.trailingNavigationBarButtons = [telemetryButton]
    }

    private func configureMapButtons(for template: CPMapTemplate) {
        let recenterButton = CPMapButton { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.mapViewController?.recenterOnRider()
            }
        }
        recenterButton.image = UIImage(systemName: "location.north.fill")

        let panButton = CPMapButton { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let mapTemplate = self?.mapTemplate else { return }
                if mapTemplate.isPanningInterfaceVisible {
                    mapTemplate.dismissPanningInterface(animated: true)
                } else {
                    mapTemplate.showPanningInterface(animated: true)
                }
            }
        }
        panButton.image = UIImage(systemName: "hand.draw.fill")

        let zoomInButton = CPMapButton { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.mapViewController?.adjustZoom(delta: 1.0)
            }
        }
        zoomInButton.image = UIImage(systemName: "plus.magnifyingglass")

        let zoomOutButton = CPMapButton { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.mapViewController?.adjustZoom(delta: -1.0)
            }
        }
        zoomOutButton.image = UIImage(systemName: "minus.magnifyingglass")

        template.mapButtons = [recenterButton, panButton, zoomInButton, zoomOutButton]
    }

    private func cycleMapEngine() {
        let engines = WayFindrMapEngine.allCases
        guard let currentIndex = engines.firstIndex(of: bridge.mapCoordinator.preferredEngine) else {
            return
        }
        let nextEngine = engines[(currentIndex + 1) % engines.count]
        bridge.mapCoordinator.selectEngine(nextEngine)
        if let mapTemplate {
            configureNavigationBarButtons(for: mapTemplate)
        }
    }

    private func shortEngineLabel(_ engine: WayFindrMapEngine) -> String {
        if bridge.mapCoordinator.isOfflineFailoverActive {
            return "OSM Offline"
        }
        switch engine {
        case .mappls: return "Mappls"
        case .googleMaps: return "Google"
        case .mapLibreOSM: return "OSM"
        }
    }

    // MARK: Turn-by-Turn Navigation Session (CPNavigationSession)

    private func refreshGuidanceIfNeeded() {
        guard let mapTemplate else { return }
        guard let maneuver = bridge.activeManeuver else {
            activeNavigationSession?.finishTrip()
            activeNavigationSession = nil
            return
        }

        let estimates = CPTravelEstimates(
            distanceRemaining: Measurement(value: maneuver.distanceMeters, unit: UnitLength.meters),
            timeRemaining: maneuver.etaSeconds
        )

        let cpManeuver = CPManeuver()
        cpManeuver.instructionVariants = [maneuver.instruction]
        cpManeuver.initialTravelEstimates = estimates
        cpManeuver.symbolImage = UIImage(systemName: maneuver.symbolName)

        if activeNavigationSession == nil {
            let trip = buildActiveTrip(estimates: estimates)
            activeNavigationSession = mapTemplate.startNavigationSession(for: trip)
        }

        activeNavigationSession?.upcomingManeuvers = [cpManeuver]
        activeNavigationSession?.updateEstimates(estimates, for: cpManeuver)
        mapTemplate.updateEstimates(estimates, for: activeNavigationSession?.trip ?? buildActiveTrip(estimates: estimates))
    }

    private func buildActiveTrip(estimates: CPTravelEstimates) -> CPTrip {
        let currentCoord = bridge.mapCoordinator.cameraState.coordinate
        let destinationCoord = bridge.mapCoordinator.activeRoute?.coordinates.last?.clCoordinate ?? currentCoord

        let originItem = MKMapItem(placemark: MKPlacemark(coordinate: currentCoord))
        originItem.name = "Current Position"

        let destinationItem = MKMapItem(placemark: MKPlacemark(coordinate: destinationCoord))
        destinationItem.name = bridge.mapCoordinator.activeRoute?.name ?? bridge.activeDestinationName

        let routeLabel = bridge.mapCoordinator.activeRoute?.name ?? bridge.activeDestinationName
        let choice = CPRouteChoice(
            summaryVariants: [routeLabel],
            additionalInformationVariants: [shortEngineLabel(bridge.mapCoordinator.activeEngine)],
            selectionSummaryVariants: ["Ride via \(routeLabel)"]
        )

        return CPTrip(origin: originItem, destination: destinationItem, routeChoices: [choice])
    }

    // MARK: Read-Only CarPlay Telemetry Screen & Proactive TPMS Puncture Alert

    private func presentReadOnlyTelemetryTemplate() {
        guard let interfaceController else { return }
        let hw = bridge.hardwareCoordinator
        let obd = hw.obdSnapshot

        let frontDetail: String
        if let front = hw.frontTPMS {
            frontDetail = String(format: "%.1f PSI • %d°C", front.pressurePSI, Int(front.temperatureCelsius.rounded()))
        } else {
            frontDetail = "Unpaired"
        }

        let rearDetail: String
        if let rear = hw.rearTPMS {
            rearDetail = String(format: "%.1f PSI • %d°C", rear.pressurePSI, Int(rear.temperatureCelsius.rounded()))
        } else {
            rearDetail = "Unpaired"
        }

        let items: [CPInformationItem] = [
            CPInformationItem(title: "Front Tire", detail: frontDetail),
            CPInformationItem(title: "Rear Tire", detail: rearDetail),
            CPInformationItem(title: "Coolant Temp", detail: "\(Int(obd.coolantTempCelsius.rounded())) °C"),
            CPInformationItem(title: "Battery Voltage", detail: String(format: "%.1f V", obd.batteryVoltage)),
            CPInformationItem(
                title: "Map Engine",
                detail: bridge.mapCoordinator.isOfflineFailoverActive
                    ? "Offline MapLibre OSM (Failover)"
                    : bridge.mapCoordinator.activeEngine.rawValue
            )
        ]

        let dismissAction = CPTextButton(title: "Back to Map", textStyle: .normal) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.interfaceController?.popTemplate(animated: true, completion: nil)
            }
        }

        let infoTemplate = CPInformationTemplate(
            title: "WayFindr Telemetry",
            layout: .twoColumn,
            items: items,
            actions: [dismissAction]
        )
        interfaceController.pushTemplate(infoTemplate, animated: true, completion: nil)
    }

    private func evaluateTPMSCarPlayAlert() {
        guard let mapTemplate else { return }
        let hw = bridge.hardwareCoordinator

        let alertReading: TPMSSensorReading?
        if let rear = hw.rearTPMS, rear.isPressureAlertActive {
            alertReading = rear
        } else if let front = hw.frontTPMS, front.isPressureAlertActive {
            alertReading = front
        } else {
            alertReading = nil
        }

        guard let reading = alertReading else { return }
        if let last = lastAlertedTireTimestamp,
           Date().timeIntervalSince(last) < 60.0 {
            return
        }
        lastAlertedTireTimestamp = Date()

        let wheelLabel = reading.position?.label ?? "Tire"
        let title = "\(wheelLabel) Tire Pressure Alert"
        let subtitle = String(
            format: "%.1f PSI (%d°C) — Pull over safely to inspect",
            reading.pressurePSI,
            Int(reading.temperatureCelsius.rounded())
        )

        let acknowledge = CPAlertAction(title: "Dismiss", style: .default) { _ in }
        let alert = CPNavigationAlert(
            titleVariants: [title],
            subtitleVariants: [subtitle],
            image: UIImage(systemName: "exclamationmark.triangle.fill"),
            primaryAction: acknowledge,
            secondaryAction: nil,
            duration: 12.0
        )
        mapTemplate.present(navigationAlert: alert, animated: true)
        SanitizedHardwareLogger.warning("Presented CarPlay TPMS pressure alert for \(wheelLabel) tire.")
    }

    private func observeBridgeAndHardware() {
        bridge.$activeManeuver
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshGuidanceIfNeeded()
                }
            }
            .store(in: &cancellables)

        bridge.mapCoordinator.$activeEngine
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    if let template = self?.mapTemplate {
                        self?.configureNavigationBarButtons(for: template)
                    }
                }
            }
            .store(in: &cancellables)

        bridge.mapCoordinator.$isOfflineFailoverActive
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    if let template = self?.mapTemplate {
                        self?.configureNavigationBarButtons(for: template)
                    }
                }
            }
            .store(in: &cancellables)

        bridge.hardwareCoordinator.$frontTPMS
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.evaluateTPMSCarPlayAlert()
                }
            }
            .store(in: &cancellables)

        bridge.hardwareCoordinator.$rearTPMS
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.evaluateTPMSCarPlayAlert()
                }
            }
            .store(in: &cancellables)
    }
}

extension WayFindrCarPlaySceneDelegate: CPMapTemplateDelegate {
    public func mapTemplate(
        _ mapTemplate: CPMapTemplate,
        panWith direction: CPMapTemplate.PanDirection
    ) {
        mapViewController?.pan(by: direction)
    }

    public func mapTemplate(
        _ mapTemplate: CPMapTemplate,
        panEndedWith direction: CPMapTemplate.PanDirection
    ) {
        mapViewController?.pan(by: direction)
    }

    public func mapTemplate(
        _ mapTemplate: CPMapTemplate,
        selectedPreviewFor trip: CPTrip,
        using routeChoice: CPRouteChoice
    ) {
        SanitizedMapLogger.info("CarPlay route preview selected.")
    }

    public func mapTemplate(
        _ mapTemplate: CPMapTemplate,
        startedTrip trip: CPTrip,
        using routeChoice: CPRouteChoice
    ) {
        activeNavigationSession = mapTemplate.startNavigationSession(for: trip)
        refreshGuidanceIfNeeded()
    }
}

// MARK: - 5. Secondary Digital Cockpit Scene Delegate (CPInstrumentClusterController)

#if compiler(>=6.2)
@MainActor
public final class WayFindrCarPlayInstrumentClusterSceneDelegate: UIResponder,
    CPTemplateApplicationInstrumentClusterSceneDelegate,
    @MainActor CPInstrumentClusterControllerDelegate {
#else
@MainActor
public final class WayFindrCarPlayInstrumentClusterSceneDelegate: UIResponder,
    CPTemplateApplicationInstrumentClusterSceneDelegate,
    @preconcurrency CPInstrumentClusterControllerDelegate {
#endif

    private let bridge: WayFindrCarPlaySharedBridge
    private var instrumentClusterController: CPInstrumentClusterController?
    private var clusterMapViewController: CarPlayMapContainerViewController?

    public override init() {
        self.bridge = .shared
        super.init()
    }

    public init(bridge: WayFindrCarPlaySharedBridge) {
        self.bridge = bridge
        super.init()
    }

    public func templateApplicationInstrumentClusterScene(
        _ templateApplicationInstrumentClusterScene: CPTemplateApplicationInstrumentClusterScene,
        didConnect instrumentClusterController: CPInstrumentClusterController
    ) {
        self.instrumentClusterController = instrumentClusterController
        instrumentClusterController.delegate = self
        bridge.setInstrumentClusterConnected(true)

        if let clusterWindow = instrumentClusterController.instrumentClusterWindow {
            attachClusterMap(to: clusterWindow)
        }
        SanitizedMapLogger.info("Apple CarPlay instrument cluster scene connected.")
    }

    public func templateApplicationInstrumentClusterScene(
        _ templateApplicationInstrumentClusterScene: CPTemplateApplicationInstrumentClusterScene,
        didDisconnectInstrumentClusterController instrumentClusterController: CPInstrumentClusterController
    ) {
        clusterMapViewController?.detachCarPlaySurface()
        clusterMapViewController = nil
        instrumentClusterController.instrumentClusterWindow?.rootViewController = nil
        instrumentClusterController.delegate = nil
        self.instrumentClusterController = nil
        bridge.setInstrumentClusterConnected(false)

        SanitizedMapLogger.info("Apple CarPlay instrument cluster scene disconnected.")
    }

    // MARK: CPInstrumentClusterControllerDelegate

    #if compiler(>=6.2)
    public func instrumentClusterControllerDidConnect(_ instrumentClusterWindow: UIWindow) {
        attachClusterMap(to: instrumentClusterWindow)
    }
    #else
    public func instrumentClusterControllerDidConnectWindow(_ instrumentClusterWindow: UIWindow) {
        attachClusterMap(to: instrumentClusterWindow)
    }
    #endif

    public func instrumentClusterControllerDidDisconnectWindow(_ instrumentClusterWindow: UIWindow) {
        clusterMapViewController?.detachCarPlaySurface()
        clusterMapViewController = nil
        instrumentClusterWindow.rootViewController = nil
    }

    public func instrumentClusterControllerDidZoom(
        in instrumentClusterController: CPInstrumentClusterController
    ) {
        clusterMapViewController?.adjustZoom(delta: 1.0)
    }

    public func instrumentClusterControllerDidZoomOut(
        _ instrumentClusterController: CPInstrumentClusterController
    ) {
        clusterMapViewController?.adjustZoom(delta: -1.0)
    }

    public func instrumentClusterController(
        _ instrumentClusterController: CPInstrumentClusterController,
        didChangeCompassSetting compassSetting: CPInstrumentClusterSetting
    ) {
        SanitizedMapLogger.info("CarPlay cluster compass setting updated: \(compassSetting.rawValue)")
    }

    public func instrumentClusterController(
        _ instrumentClusterController: CPInstrumentClusterController,
        didChangeSpeedLimitSetting speedLimitSetting: CPInstrumentClusterSetting
    ) {
        SanitizedMapLogger.info("CarPlay cluster speed-limit setting updated: \(speedLimitSetting.rawValue)")
    }

    private func attachClusterMap(to window: UIWindow) {
        let vc = CarPlayMapContainerViewController(
            mapCoordinator: bridge.mapCoordinator,
            framing: .carPlayCluster
        )
        clusterMapViewController = vc
        window.rootViewController = vc
    }
}

#endif
