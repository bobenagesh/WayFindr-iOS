//
//  WayFindrStep2Mapping.swift
//  WayFindr (Native iOS Replica)
//
//  Step 2: Multi-Engine Mapping Module
//  - Unified MapCoordinator (@MainActor) with single-source camera & route sync
//  - GoogleMapsAdapter (GMSMapView), MapLibreOSMAdapter (MLNMapView + Offline),
//    and MapplsAdapter (MapplsMapView + Two-Wheeler default + eLoc)
//  - CameraProjectionNormalizer (cross-engine zoom delta + 526x300 Round TFT framing)
//  - 8s Offline Failover / 30s Recovery Hysteresis via NWPathMonitor
//  - Thermal-Linked Map FPS Governor (60 / 30 / 15 FPS)
//  - Glove-Safe 10s Auto-Recenter Lock (> 5 km/h) & Sanitized Coordinate Logging
//
//  Swift 6 Strict Concurrency | iOS 18+ (.ultraThinMaterial) & iOS 26/27 Liquid Glass
//

import CoreLocation
import Foundation
import Network
import OSLog
import SwiftUI
import UIKit

#if canImport(GoogleMaps)
import GoogleMaps
#endif

#if canImport(MapLibre)
import MapLibre
#endif

#if canImport(MapplsMap)
import MapplsAPICore
import MapplsMap
#endif

// MARK: - 1. Core Mapping Models & Configuration

public enum WayFindrMapEngine: String, CaseIterable, Codable, Sendable, Identifiable {
    case googleMaps = "Google Maps"
    case mapLibreOSM = "OpenStreetMap (Offline)"
    case mappls = "MapMyIndia (Mappls)"

    public var id: String { rawValue }

    public var requiresCellularNetwork: Bool {
        switch self {
        case .googleMaps, .mappls:
            return true
        case .mapLibreOSM:
            return false
        }
    }
}

public enum MapplsRoutingProfile: String, CaseIterable, Codable, Sendable {
    case biking = "biking"   // Default: Indian Two-Wheeler / Motorcycle routing
    case driving = "driving" // Quick toggle: Four-Wheeler / Expressway routing

    public var displayName: String {
        switch self {
        case .biking: return "2-Wheeler"
        case .driving: return "4-Wheeler"
        }
    }
}

public enum MapViewportFraming: Equatable, Sendable {
    case standardPhone
    case roundTFTCockpit526x300
    case carPlayCluster

    /// Asymmetric edge insets so the rider chevron sits in the lower-third clear zone
    /// beneath the top Liquid Glass turn-by-turn banner.
    public var cameraPaddingInsets: UIEdgeInsets {
        switch self {
        case .standardPhone:
            return UIEdgeInsets(top: 120, left: 24, bottom: 140, right: 24)
        case .roundTFTCockpit526x300:
            // Calibrated for 526x300 round/pill cockpit viewport: pushes focal chevron down
            return UIEdgeInsets(top: 112, left: 48, bottom: 42, right: 48)
        case .carPlayCluster:
            return UIEdgeInsets(top: 64, left: 32, bottom: 48, right: 32)
        }
    }
}

public struct MapCameraState: Equatable, Sendable {
    public var latitude: Double
    public var longitude: Double
    /// Canonical zoom level normalized to 256px tile scale (MapLibre/OSM baseline).
    public var canonicalZoom: Double
    /// Heading in degrees clockwise from true north (0...360).
    public var bearing: CLLocationDirection
    /// 3D camera viewing angle in degrees (0 = top-down 2D, up to 60 = cockpit 3D).
    public var pitch: Double

    public var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    public init(
        latitude: Double = 18.9902,
        longitude: Double = 73.1277,
        canonicalZoom: Double = 15.0,
        bearing: CLLocationDirection = 0.0,
        pitch: Double = 45.0
    ) {
        self.latitude = latitude
        self.longitude = longitude
        self.canonicalZoom = min(max(canonicalZoom, 2.0), 20.0)
        self.bearing = bearing.truncatingRemainder(dividingBy: 360.0)
        self.pitch = min(max(pitch, 0.0), 60.0)
    }
}

public struct RouteCoordinate: Equatable, Codable, Sendable {
    public let latitude: Double
    public let longitude: Double

    public var clCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }
}

public enum RouteHazardType: String, Codable, Sendable {
    case speedBreaker
    case pothole
    case tollPlaza
    case sharpCurve
    case fuelStop
}

public struct RouteHazardMarker: Identifiable, Equatable, Codable, Sendable {
    public let id: UUID
    public let coordinate: RouteCoordinate
    public let type: RouteHazardType
    public let label: String

    public init(
        id: UUID = UUID(),
        coordinate: RouteCoordinate,
        type: RouteHazardType,
        label: String
    ) {
        self.id = id
        self.coordinate = coordinate
        self.type = type
        self.label = label
    }
}

public struct RouteOverlayModel: Equatable, Sendable {
    public let routeID: UUID
    public let name: String
    public let coordinates: [RouteCoordinate]
    public let hazards: [RouteHazardMarker]
    public let strokeWidth: CGFloat

    public init(
        routeID: UUID = UUID(),
        name: String,
        coordinates: [RouteCoordinate],
        hazards: [RouteHazardMarker] = [],
        strokeWidth: CGFloat = 6.0
    ) {
        self.routeID = routeID
        self.name = name
        self.coordinates = coordinates
        self.hazards = hazards
        self.strokeWidth = strokeWidth
    }
}

public struct OfflineTilePackRegion: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let southWest: RouteCoordinate
    public let northEast: RouteCoordinate
    public let minZoom: Double
    public let maxZoom: Double

    public init(
        id: String = UUID().uuidString,
        name: String,
        southWest: RouteCoordinate,
        northEast: RouteCoordinate,
        minZoom: Double = 13.0,
        maxZoom: Double = 15.0
    ) {
        self.id = id
        self.name = name
        self.southWest = southWest
        self.northEast = northEast
        self.minZoom = minZoom
        self.maxZoom = maxZoom
    }
}

// MARK: - 2. Cross-Engine Camera Projection Normalizer

public enum CameraProjectionNormalizer {
    /// Google Maps uses 512px logical zoom scaling relative to MapLibre/Mappls 256px tiles (~1.0 zoom offset).
    private static let googleZoomOffset: Double = 1.0

    public static func toGoogleZoom(fromCanonical zoom: Double) -> Float {
        Float(min(max(zoom + googleZoomOffset, 2.0), 21.0))
    }

    public static func fromGoogleZoom(_ googleZoom: Float) -> Double {
        min(max(Double(googleZoom) - googleZoomOffset, 2.0), 20.0)
    }

    public static func clampedPitch(_ pitch: Double, thermalTier: MapThermalTier) -> Double {
        let maxAllowed: Double = thermalTier.flattensTo2D ? 0.0 : 60.0
        return min(max(pitch, 0.0), maxAllowed)
    }
}

// MARK: - 3. Thermal Frame-Rate Governor

public enum MapThermalTier: String, Equatable, Sendable {
    case nominal
    case fair
    case serious
    case critical

    public var targetFPS: Int {
        switch self {
        case .nominal: return 60
        case .fair: return 30
        case .serious, .critical: return 15
        }
    }

    public var flattensTo2D: Bool {
        self == .serious || self == .critical
    }

    public init(processState: ProcessInfo.ThermalState) {
        switch processState {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .fair
        }
    }
}

// MARK: - 4. Keychain Credential Provider & Sanitized Logger

public protocol MapKeychainCredentialProviding: Sendable {
    func secret(forKey key: String) -> String?
}

public enum MapCredentialKey {
    public static let googleMapsAPIKey = "com.wayfindr.keychain.googleMapsAPIKey"
    public static let mapplsMapSDKKey = "com.wayfindr.keychain.mapplsMapSDKKey"
    public static let mapplsRestAPIKey = "com.wayfindr.keychain.mapplsRestAPIKey"
    public static let mapplsAtlasClientID = "com.wayfindr.keychain.mapplsAtlasClientID"
    public static let mapplsAtlasClientSecret = "com.wayfindr.keychain.mapplsAtlasClientSecret"
}

public struct DefaultMapKeychainProvider: MapKeychainCredentialProviding {
    public init() {}

    public func secret(forKey key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty else {
            return nil
        }
        return value
    }
}

public enum SanitizedMapLogger {
    private static let logger = Logger(subsystem: "com.wayfindr.mapping", category: "MapEngine")

    /// Truncates coordinates to 2 decimal places (~1.1 km) to protect rider location privacy in logs.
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
}

// MARK: - 5. Hysteresis-Protected Connectivity Monitor (8s Failover / 30s Recovery)

@MainActor
public final class MapConnectivityMonitor: ObservableObject {
    @Published public private(set) var isNetworkReachable: Bool = true
    @Published public private(set) var isOfflineFailoverActive: Bool = false

    private let monitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "com.wayfindr.mapping.nwpath", qos: .utility)

    private var failoverTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?

    public let failoverDelaySeconds: TimeInterval
    public let recoveryHysteresisSeconds: TimeInterval

    public var onFailoverStateChanged: ((Bool) -> Void)?

    public init(
        failoverDelaySeconds: TimeInterval = 8.0,
        recoveryHysteresisSeconds: TimeInterval = 30.0
    ) {
        self.failoverDelaySeconds = failoverDelaySeconds
        self.recoveryHysteresisSeconds = recoveryHysteresisSeconds
    }

    public func start() {
        monitor.pathUpdateHandler = { [weak self] path in
            let reachable = (path.status == .satisfied)
            Task { @MainActor [weak self] in
                self?.handleReachabilityChange(reachable)
            }
        }
        monitor.start(queue: monitorQueue)
    }

    public func stop() {
        failoverTask?.cancel()
        recoveryTask?.cancel()
        monitor.cancel()
    }

    private func handleReachabilityChange(_ reachable: Bool) {
        isNetworkReachable = reachable

        if !reachable {
            recoveryTask?.cancel()
            recoveryTask = nil
            guard !isOfflineFailoverActive, failoverTask == nil else { return }

            let delayNS = UInt64(failoverDelaySeconds * 1_000_000_000)
            failoverTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: delayNS)
                guard !Task.isCancelled, let self, !self.isNetworkReachable else { return }
                self.isOfflineFailoverActive = true
                self.failoverTask = nil
                SanitizedMapLogger.warning("Connectivity lost for \(Int(self.failoverDelaySeconds))s; activating offline OSM failover.")
                self.onFailoverStateChanged?(true)
            }
        } else {
            failoverTask?.cancel()
            failoverTask = nil
            guard isOfflineFailoverActive, recoveryTask == nil else { return }

            let delayNS = UInt64(recoveryHysteresisSeconds * 1_000_000_000)
            recoveryTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: delayNS)
                guard !Task.isCancelled, let self, self.isNetworkReachable else { return }
                self.isOfflineFailoverActive = false
                self.recoveryTask = nil
                SanitizedMapLogger.info("Connectivity stable for \(Int(self.recoveryHysteresisSeconds))s; restoring online map engine.")
                self.onFailoverStateChanged?(false)
            }
        }
    }
}

// MARK: - 6. Unified Map Adapter Contract

@MainActor
public protocol MapEngineAdapterProtocol: AnyObject {
    var engineType: WayFindrMapEngine { get }
    var onUserGestureInteraction: (() -> Void)? { get set }
    var onCameraDidIdle: ((MapCameraState) -> Void)? { get set }

    /// Primary cockpit UIView hosted inside SwiftUI.
    func makeMapView() -> UIView
    /// Secondary UIView factory reserved for Step 5 Apple CarPlay CPMapTemplate window.
    func makeCarPlayMapView() -> UIView

    func applyCamera(_ state: MapCameraState, animated: Bool)
    func renderRoute(_ route: RouteOverlayModel?)
    func applyFraming(_ framing: MapViewportFraming)
    func applyThermalTier(_ tier: MapThermalTier)
    func teardown()
}

// MARK: - 7. Fallback Simulator Canvas (Compile-Safe when SDK Binaries Are Unlinked)

@MainActor
final class FallbackMapPreviewView: UIView {
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let routeShapeLayer = CAShapeLayer()

    init(engineTitle: String) {
        super.init(frame: .zero)
        backgroundColor = UIColor.systemBackground

        routeShapeLayer.strokeColor = UIColor.systemBlue.cgColor
        routeShapeLayer.fillColor = UIColor.clear.cgColor
        routeShapeLayer.lineWidth = 4.0
        routeShapeLayer.lineCap = .round
        layer.addSublayer(routeShapeLayer)

        titleLabel.text = engineTitle
        titleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        titleLabel.textColor = .label
        titleLabel.textAlignment = .center

        detailLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        detailLabel.textColor = .secondaryLabel
        detailLabel.textAlignment = .center
        detailLabel.numberOfLines = 0

        let stack = UIStackView(arrangedSubviews: [titleLabel, detailLabel])
        stack.axis = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    func updateReadout(camera: MapCameraState, routeCount: Int, fps: Int) {
        let coord = SanitizedMapLogger.redactCoordinate(lat: camera.latitude, lon: camera.longitude)
        detailLabel.text = "Cam: \(coord) | Z:\(String(format: "%.1f", camera.canonicalZoom)) | Pitch:\(Int(camera.pitch))°\nRoute pts: \(routeCount) | Governor: \(fps) FPS"
    }
}

// MARK: - 8. GoogleMapsAdapter (GMSMapView)

@MainActor
public final class GoogleMapsAdapter: NSObject, MapEngineAdapterProtocol {
    public let engineType: WayFindrMapEngine = .googleMaps
    public var onUserGestureInteraction: (() -> Void)?
    public var onCameraDidIdle: ((MapCameraState) -> Void)?

    private let credentials: MapKeychainCredentialProviding
    private var thermalTier: MapThermalTier = .nominal
    private var currentRouteCount: Int = 0

    #if canImport(GoogleMaps)
    private var mapView: GMSMapView?
    private var activePolyline: GMSPolyline?
    #else
    private var fallbackView: FallbackMapPreviewView?
    #endif

    public init(credentials: MapKeychainCredentialProviding = DefaultMapKeychainProvider()) {
        self.credentials = credentials
        super.init()
        bootstrapSDKIfNeeded()
    }

    private func bootstrapSDKIfNeeded() {
        #if canImport(GoogleMaps)
        if let apiKey = credentials.secret(forKey: MapCredentialKey.googleMapsAPIKey) {
            GMSServices.provideAPIKey(apiKey)
        } else {
            SanitizedMapLogger.warning("Google Maps API key missing in Keychain.")
        }
        #endif
    }

    public func makeMapView() -> UIView {
        #if canImport(GoogleMaps)
        let options = GMSMapViewOptions()
        options.camera = GMSCameraPosition(latitude: 18.9902, longitude: 73.1277, zoom: 16.0)
        let view = GMSMapView(options: options)
        view.isMyLocationEnabled = true
        view.isTrafficEnabled = true
        view.settings.compassButton = true
        view.settings.myLocationButton = false
        view.delegate = self
        self.mapView = view
        return view
        #else
        let view = FallbackMapPreviewView(engineTitle: "GoogleMapsAdapter (Link GoogleMaps SDK)")
        self.fallbackView = view
        return view
        #endif
    }

    public func makeCarPlayMapView() -> UIView {
        makeMapView()
    }

    public func applyCamera(_ state: MapCameraState, animated: Bool) {
        let clampedPitch = CameraProjectionNormalizer.clampedPitch(state.pitch, thermalTier: thermalTier)
        #if canImport(GoogleMaps)
        let googleZoom = CameraProjectionNormalizer.toGoogleZoom(fromCanonical: state.canonicalZoom)
        let camera = GMSCameraPosition(
            target: state.coordinate,
            zoom: googleZoom,
            bearing: state.bearing,
            viewingAngle: clampedPitch
        )
        if animated {
            mapView?.animate(to: camera)
        } else {
            mapView?.camera = camera
        }
        #else
        fallbackView?.updateReadout(camera: state, routeCount: currentRouteCount, fps: thermalTier.targetFPS)
        #endif
    }

    public func renderRoute(_ route: RouteOverlayModel?) {
        currentRouteCount = route?.coordinates.count ?? 0
        #if canImport(GoogleMaps)
        activePolyline?.map = nil
        activePolyline = nil
        guard let route, !route.coordinates.isEmpty else { return }

        let path = GMSMutablePath()
        for pt in route.coordinates {
            path.add(pt.clCoordinate)
        }
        let polyline = GMSPolyline(path: path)
        polyline.strokeWidth = route.strokeWidth
        polyline.spans = [GMSStyleSpan(style: .solidColor(.systemBlue))]
        polyline.map = mapView
        activePolyline = polyline
        #endif
    }

    public func applyFraming(_ framing: MapViewportFraming) {
        #if canImport(GoogleMaps)
        mapView?.padding = framing.cameraPaddingInsets
        #endif
    }

    public func applyThermalTier(_ tier: MapThermalTier) {
        thermalTier = tier
        #if canImport(GoogleMaps)
        switch tier {
        case .nominal:
            mapView?.preferredFrameRate = .maximum
        case .fair:
            mapView?.preferredFrameRate = .conservative
        case .serious, .critical:
            mapView?.preferredFrameRate = .powerSave
        }
        #endif
    }

    public func teardown() {
        #if canImport(GoogleMaps)
        activePolyline?.map = nil
        mapView?.delegate = nil
        mapView = nil
        #else
        fallbackView = nil
        #endif
    }
}

#if canImport(GoogleMaps)
extension GoogleMapsAdapter: GMSMapViewDelegate {
    public func mapView(_ mapView: GMSMapView, willMove gesture: Bool) {
        if gesture {
            onUserGestureInteraction?()
        }
    }

    public func mapView(_ mapView: GMSMapView, idleAt position: GMSCameraPosition) {
        let state = MapCameraState(
            latitude: position.target.latitude,
            longitude: position.target.longitude,
            canonicalZoom: CameraProjectionNormalizer.fromGoogleZoom(position.zoom),
            bearing: position.bearing,
            pitch: position.viewingAngle
        )
        onCameraDidIdle?(state)
    }
}
#endif

// MARK: - 9. MapLibreOSMAdapter (MLNMapView + Offline Corridor Caching)

@MainActor
public final class MapLibreOSMAdapter: NSObject, MapEngineAdapterProtocol {
    public let engineType: WayFindrMapEngine = .mapLibreOSM
    public var onUserGestureInteraction: (() -> Void)?
    public var onCameraDidIdle: ((MapCameraState) -> Void)?

    private var styleURL: URL
    private var customStyleJSON: String?
    private var thermalTier: MapThermalTier = .nominal
    private var currentRouteCount: Int = 0
    private var pendingRoute: RouteOverlayModel?

    private static let routeSourceIdentifier = "wayfindr-osm-route-source"
    private static let routeLayerIdentifier = "wayfindr-osm-route-layer"

    #if canImport(MapLibre)
    private var mapView: MLNMapView?
    #else
    private var fallbackView: FallbackMapPreviewView?
    #endif

    public init(styleURL: URL = URL(string: "https://tiles.openfreemap.org/styles/liberty")!) {
        self.styleURL = styleURL
        super.init()
    }

    public func makeMapView() -> UIView {
        #if canImport(MapLibre)
        let view: MLNMapView
        if let customStyleJSON {
            view = MLNMapView(frame: .zero)
            view.styleJSON = customStyleJSON
        } else {
            view = MLNMapView(frame: .zero, styleURL: styleURL)
        }
        if Bundle.main.object(forInfoDictionaryKey: "NSLocationWhenInUseUsageDescription") != nil {
            view.showsUserLocation = true
            view.userTrackingMode = .followWithCourse
        }
        view.delegate = self
        self.mapView = view
        return view
        #else
        let view = FallbackMapPreviewView(engineTitle: "MapLibreOSMAdapter (Link MapLibre SDK)")
        self.fallbackView = view
        return view
        #endif
    }

    /// Switches the active MapLibre style to a remote OpenStreetMap vector/style URL.
    public func applyStyleURL(_ url: URL) {
        styleURL = url
        customStyleJSON = nil
        #if canImport(MapLibre)
        mapView?.styleURL = url
        #endif
        SanitizedMapLogger.info("MapLibre OSM style switched to URL: \(url.lastPathComponent)")
    }

    /// Switches the active MapLibre style to an inline GL Style JSON (e.g. Classic OSM or OpenTopoMap raster).
    public func applyStyleJSON(_ json: String) {
        customStyleJSON = json
        #if canImport(MapLibre)
        mapView?.styleJSON = json
        #endif
        SanitizedMapLogger.info("MapLibre OSM style switched to inline raster/topo JSON.")
    }

    public func makeCarPlayMapView() -> UIView {
        makeMapView()
    }

    public func applyCamera(_ state: MapCameraState, animated: Bool) {
        let clampedPitch = CameraProjectionNormalizer.clampedPitch(state.pitch, thermalTier: thermalTier)
        #if canImport(MapLibre)
        guard let mapView else { return }
        mapView.setCenter(
            state.coordinate,
            zoomLevel: state.canonicalZoom,
            direction: state.bearing,
            animated: animated
        )
        let camera = mapView.camera
        camera.pitch = CGFloat(clampedPitch)
        mapView.setCamera(camera, animated: animated)
        #else
        fallbackView?.updateReadout(camera: state, routeCount: currentRouteCount, fps: thermalTier.targetFPS)
        #endif
    }

    public func renderRoute(_ route: RouteOverlayModel?) {
        pendingRoute = route
        currentRouteCount = route?.coordinates.count ?? 0
        #if canImport(MapLibre)
        guard let style = mapView?.style else { return }
        applyStyleBackedRoute(route, to: style)
        #endif
    }

    public func applyFraming(_ framing: MapViewportFraming) {
        #if canImport(MapLibre)
        mapView?.contentInset = framing.cameraPaddingInsets
        #endif
    }

    public func applyThermalTier(_ tier: MapThermalTier) {
        thermalTier = tier
        #if canImport(MapLibre)
        mapView?.preferredFramesPerSecond = MLNMapViewPreferredFramesPerSecond(tier.targetFPS)
        #endif
    }

    /// Pre-caches offline vector/raster corridor tiles (Zoom 13-15) for mountain passes without cellular signal.
    public func downloadOfflineCorridor(_ region: OfflineTilePackRegion) {
        #if canImport(MapLibre)
        let bounds = MLNCoordinateBounds(
            sw: region.southWest.clCoordinate,
            ne: region.northEast.clCoordinate
        )
        let tileRegion = MLNTilePyramidOfflineRegion(
            styleURL: styleURL,
            bounds: bounds,
            fromZoomLevel: region.minZoom,
            toZoomLevel: region.maxZoom
        )
        let context = try? JSONEncoder().encode(["name": region.name, "id": region.id])
        MLNOfflineStorage.shared.addPack(for: tileRegion, withContext: context ?? Data()) { pack, error in
            if let error {
                SanitizedMapLogger.warning("Offline OSM pack error: \(error.localizedDescription)")
                return
            }
            pack?.resume()
            SanitizedMapLogger.info("Started offline OSM tile pack download: \(region.name)")
        }
        #else
        SanitizedMapLogger.info("Simulated offline OSM tile pack queued: \(region.name) (Z\(Int(region.minZoom))-\(Int(region.maxZoom)))")
        #endif
    }

    public func teardown() {
        #if canImport(MapLibre)
        mapView?.delegate = nil
        mapView = nil
        #else
        fallbackView = nil
        #endif
    }

    #if canImport(MapLibre)
    /// Uses MLNShapeSource + MLNLineStyleLayer instead of legacy annotations to avoid iOS frame drops.
    private func applyStyleBackedRoute(_ route: RouteOverlayModel?, to style: MLNStyle) {
        if let existingLayer = style.layer(withIdentifier: Self.routeLayerIdentifier) {
            style.removeLayer(existingLayer)
        }
        if let existingSource = style.source(withIdentifier: Self.routeSourceIdentifier) {
            style.removeSource(existingSource)
        }
        guard let route, !route.coordinates.isEmpty else { return }

        var coords = route.coordinates.map(\.clCoordinate)
        let polyline = MLNPolylineFeature(coordinates: &coords, count: UInt(coords.count))
        let source = MLNShapeSource(identifier: Self.routeSourceIdentifier, shape: polyline, options: nil)
        let layer = MLNLineStyleLayer(identifier: Self.routeLayerIdentifier, source: source)
        layer.lineColor = NSExpression(forConstantValue: UIColor.systemCyan)
        layer.lineWidth = NSExpression(forConstantValue: route.strokeWidth)
        layer.lineJoin = NSExpression(forConstantValue: "round")
        layer.lineCap = NSExpression(forConstantValue: "round")

        style.addSource(source)
        style.addLayer(layer)
    }
    #endif
}

#if canImport(MapLibre)
#if compiler(>=6.2)
extension MapLibreOSMAdapter: @MainActor MLNMapViewDelegate {
#else
extension MapLibreOSMAdapter: @preconcurrency MLNMapViewDelegate {
#endif
    public func mapView(_ mapView: MLNMapView, didFinishLoading style: MLNStyle) {
        if let pendingRoute {
            applyStyleBackedRoute(pendingRoute, to: style)
        }
    }

    public func mapView(_ mapView: MLNMapView, regionWillChangeWith reason: MLNCameraChangeReason, animated: Bool) {
        if reason.contains(.gesturePan) || reason.contains(.gesturePinch) || reason.contains(.gestureRotate) {
            onUserGestureInteraction?()
        }
    }

    public func mapView(_ mapView: MLNMapView, regionDidChangeAnimated animated: Bool) {
        let state = MapCameraState(
            latitude: mapView.centerCoordinate.latitude,
            longitude: mapView.centerCoordinate.longitude,
            canonicalZoom: mapView.zoomLevel,
            bearing: mapView.direction,
            pitch: Double(mapView.camera.pitch)
        )
        onCameraDidIdle?(state)
    }
}
#endif

// MARK: - 10. MapplsAdapter (MapMyIndia + 2-Wheeler Default + eLoc)

@MainActor
public final class MapplsAdapter: NSObject, MapEngineAdapterProtocol {
    public let engineType: WayFindrMapEngine = .mappls
    public var onUserGestureInteraction: (() -> Void)?
    public var onCameraDidIdle: ((MapCameraState) -> Void)?

    public private(set) var routingProfile: MapplsRoutingProfile
    private let credentials: MapKeychainCredentialProviding
    private var thermalTier: MapThermalTier = .nominal
    private var currentRouteCount: Int = 0

    #if canImport(MapplsMap)
    private var mapView: MapplsMapView?
    #else
    private var fallbackView: FallbackMapPreviewView?
    #endif

    public init(
        defaultProfile: MapplsRoutingProfile = .biking,
        credentials: MapKeychainCredentialProviding = DefaultMapKeychainProvider()
    ) {
        self.routingProfile = defaultProfile
        self.credentials = credentials
        super.init()
        bootstrapSDKCredentials()
    }

    private func bootstrapSDKCredentials() {
        #if canImport(MapplsMap)
        if let mapKey = credentials.secret(forKey: MapCredentialKey.mapplsMapSDKKey),
           let restKey = credentials.secret(forKey: MapCredentialKey.mapplsRestAPIKey),
           let clientID = credentials.secret(forKey: MapCredentialKey.mapplsAtlasClientID),
           let clientSecret = credentials.secret(forKey: MapCredentialKey.mapplsAtlasClientSecret) {
            MapplsAccountManager.shared().setMapSDKKey(mapKey)
            MapplsAccountManager.shared().setRestAPIKey(restKey)
            MapplsAccountManager.shared().setAtlasClientId(clientID)
            MapplsAccountManager.shared().setAtlasClientSecret(clientSecret)
        } else {
            SanitizedMapLogger.warning("Mappls credentials missing in Keychain.")
        }
        #endif
    }

    public func setRoutingProfile(_ profile: MapplsRoutingProfile) {
        routingProfile = profile
        SanitizedMapLogger.info("Mappls routing profile switched to \(profile.displayName) (\(profile.rawValue)).")
    }

    public func makeMapView() -> UIView {
        #if canImport(MapplsMap)
        let view = MapplsMapView(frame: .zero)
        view.showsUserLocation = true
        view.delegate = self
        self.mapView = view
        return view
        #else
        let view = FallbackMapPreviewView(engineTitle: "MapplsAdapter [\(routingProfile.displayName)] (Link MapplsMap SDK)")
        self.fallbackView = view
        return view
        #endif
    }

    public func makeCarPlayMapView() -> UIView {
        makeMapView()
    }

    public func applyCamera(_ state: MapCameraState, animated: Bool) {
        let clampedPitch = CameraProjectionNormalizer.clampedPitch(state.pitch, thermalTier: thermalTier)
        #if canImport(MapplsMap)
        guard let mapView else { return }
        mapView.setCenter(
            state.coordinate,
            zoomLevel: state.canonicalZoom,
            direction: state.bearing,
            animated: animated
        )
        let camera = mapView.camera
        camera.pitch = CGFloat(clampedPitch)
        mapView.setCamera(camera, animated: animated)
        #else
        fallbackView?.updateReadout(camera: state, routeCount: currentRouteCount, fps: thermalTier.targetFPS)
        #endif
    }

    public func renderRoute(_ route: RouteOverlayModel?) {
        currentRouteCount = route?.coordinates.count ?? 0
        #if canImport(MapplsMap)
        guard let mapView else { return }
        if let existing = mapView.annotations {
            mapView.removeAnnotations(existing)
        }
        guard let route, !route.coordinates.isEmpty else { return }
        var coords = route.coordinates.map(\.clCoordinate)
        let polyline = MGLPolyline(coordinates: &coords, count: UInt(coords.count))
        mapView.addAnnotation(polyline)
        #endif
    }

    public func applyFraming(_ framing: MapViewportFraming) {
        #if canImport(MapplsMap)
        mapView?.contentInset = framing.cameraPaddingInsets
        #endif
    }

    public func applyThermalTier(_ tier: MapThermalTier) {
        thermalTier = tier
        #if canImport(MapplsMap)
        mapView?.preferredFramesPerSecond = MGLMapViewPreferredFramesPerSecond(tier.targetFPS)
        #endif
    }

    /// Validates a 6-character alphanumeric Indian Mappls eLoc / Mappls Pin.
    public func isValidELoc(_ code: String) -> Bool {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 6 else { return false }
        return trimmed.allSatisfy { $0.isLetter || $0.isNumber }
    }

    public func teardown() {
        #if canImport(MapplsMap)
        mapView?.delegate = nil
        mapView = nil
        #else
        fallbackView = nil
        #endif
    }
}

#if canImport(MapplsMap)
extension MapplsAdapter: MapplsMapViewDelegate {
    public func mapView(_ mapView: MGLMapView, regionWillChangeWith reason: MGLCameraChangeReason, animated: Bool) {
        if reason.contains(.gesturePan) || reason.contains(.gesturePinch) {
            onUserGestureInteraction?()
        }
    }

    public func mapView(_ mapView: MGLMapView, regionDidChangeAnimated animated: Bool) {
        let state = MapCameraState(
            latitude: mapView.centerCoordinate.latitude,
            longitude: mapView.centerCoordinate.longitude,
            canonicalZoom: mapView.zoomLevel,
            bearing: mapView.direction,
            pitch: Double(mapView.camera.pitch)
        )
        onCameraDidIdle?(state)
    }
}
#endif

// MARK: - 11. MapCoordinator (Single Source of Truth + Auto-Recenter + Failover)

@MainActor
public final class MapCoordinator: ObservableObject {
    @Published public private(set) var preferredEngine: WayFindrMapEngine
    @Published public private(set) var activeEngine: WayFindrMapEngine
    @Published public private(set) var cameraState: MapCameraState
    @Published public private(set) var activeRoute: RouteOverlayModel?
    @Published public private(set) var framing: MapViewportFraming
    @Published public private(set) var thermalTier: MapThermalTier
    @Published public private(set) var isFollowLocked: Bool = true
    @Published public private(set) var isOfflineFailoverActive: Bool = false
    @Published public private(set) var mapplsProfile: MapplsRoutingProfile = .biking

    public var currentVehicleSpeedKmh: Double = 0.0

    private let googleAdapter: GoogleMapsAdapter
    private let osmAdapter: MapLibreOSMAdapter
    private let mapplsAdapter: MapplsAdapter
    private let connectivityMonitor: MapConnectivityMonitor

    nonisolated(unsafe) private var autoRecenterTask: Task<Void, Never>?
    nonisolated(unsafe) private var thermalObserver: NSObjectProtocol?

    public init(
        initialEngine: WayFindrMapEngine = .mappls,
        initialCamera: MapCameraState = MapCameraState(),
        framing: MapViewportFraming = .roundTFTCockpit526x300,
        credentials: MapKeychainCredentialProviding = DefaultMapKeychainProvider()
    ) {
        self.preferredEngine = initialEngine
        self.activeEngine = initialEngine
        self.cameraState = initialCamera
        self.framing = framing
        self.thermalTier = MapThermalTier(processState: ProcessInfo.processInfo.thermalState)

        self.googleAdapter = GoogleMapsAdapter(credentials: credentials)
        self.osmAdapter = MapLibreOSMAdapter()
        self.mapplsAdapter = MapplsAdapter(defaultProfile: .biking, credentials: credentials)
        self.connectivityMonitor = MapConnectivityMonitor(
            failoverDelaySeconds: 8.0,
            recoveryHysteresisSeconds: 30.0
        )

        bindAdapters()
        bindConnectivityFailover()
        startThermalMonitoring()
    }

    deinit {
        autoRecenterTask?.cancel()
        if let thermalObserver {
            NotificationCenter.default.removeObserver(thermalObserver)
        }
    }

    public var currentAdapter: MapEngineAdapterProtocol {
        adapter(for: activeEngine)
    }

    public func adapter(for engine: WayFindrMapEngine) -> MapEngineAdapterProtocol {
        switch engine {
        case .googleMaps: return googleAdapter
        case .mapLibreOSM: return osmAdapter
        case .mappls: return mapplsAdapter
        }
    }

    public func selectEngine(_ engine: WayFindrMapEngine) {
        preferredEngine = engine
        if isOfflineFailoverActive && engine.requiresCellularNetwork {
            SanitizedMapLogger.info("Saved preferred engine \(engine.rawValue); keeping offline OSM active until signal recovers.")
            return
        }
        activateEngine(engine)
    }

    public func toggleMapplsRoutingProfile() {
        let next: MapplsRoutingProfile = (mapplsProfile == .biking) ? .driving : .biking
        mapplsProfile = next
        mapplsAdapter.setRoutingProfile(next)
    }

    public func updateFraming(_ newFraming: MapViewportFraming) {
        framing = newFraming
        currentAdapter.applyFraming(newFraming)
    }

    public func updateRiderLocation(
        coordinate: CLLocationCoordinate2D,
        heading: CLLocationDirection,
        speedKmh: Double
    ) {
        currentVehicleSpeedKmh = max(0.0, speedKmh)
        guard isFollowLocked else { return }

        cameraState.latitude = coordinate.latitude
        cameraState.longitude = coordinate.longitude
        if heading >= 0 {
            cameraState.bearing = heading
        }
        currentAdapter.applyCamera(cameraState, animated: true)
    }

    public func setRoute(_ route: RouteOverlayModel?) {
        activeRoute = route
        currentAdapter.renderRoute(route)
    }

    public func recenterOnRider() {
        autoRecenterTask?.cancel()
        autoRecenterTask = nil
        isFollowLocked = true
        currentAdapter.applyCamera(cameraState, animated: true)
    }

    public func queueOfflineCorridorDownload(_ region: OfflineTilePackRegion) {
        osmAdapter.downloadOfflineCorridor(region)
    }

    private func activateEngine(_ engine: WayFindrMapEngine) {
        activeEngine = engine
        let adapter = currentAdapter
        adapter.applyFraming(framing)
        adapter.applyThermalTier(thermalTier)
        adapter.applyCamera(cameraState, animated: false)
        adapter.renderRoute(activeRoute)
    }

    private func bindAdapters() {
        let adapters: [MapEngineAdapterProtocol] = [googleAdapter, osmAdapter, mapplsAdapter]
        for adapter in adapters {
            adapter.onUserGestureInteraction = { [weak self] in
                self?.handleUserPanGesture()
            }
            adapter.onCameraDidIdle = { [weak self] updatedState in
                guard let self, !self.isFollowLocked else { return }
                self.cameraState = updatedState
            }
        }
    }

    /// Glove-safe auto-recenter lock: if riding > 5 km/h, snaps back after 10s of touch inactivity.
    private func handleUserPanGesture() {
        isFollowLocked = false
        autoRecenterTask?.cancel()

        guard currentVehicleSpeedKmh > 5.0 else { return }
        autoRecenterTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.recenterOnRider()
        }
    }

    private func bindConnectivityFailover() {
        connectivityMonitor.onFailoverStateChanged = { [weak self] offlineActive in
            guard let self else { return }
            self.isOfflineFailoverActive = offlineActive
            if offlineActive && self.activeEngine.requiresCellularNetwork {
                self.activateEngine(.mapLibreOSM)
            } else if !offlineActive && self.activeEngine != self.preferredEngine {
                self.activateEngine(self.preferredEngine)
            }
        }
        connectivityMonitor.start()
    }

    private func startThermalMonitoring() {
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let nextTier = MapThermalTier(processState: ProcessInfo.processInfo.thermalState)
                self.thermalTier = nextTier
                self.currentAdapter.applyThermalTier(nextTier)
                if nextTier.flattensTo2D {
                    self.cameraState.pitch = 0.0
                    self.currentAdapter.applyCamera(self.cameraState, animated: true)
                }
            }
        }
    }
}

// MARK: - 12. SwiftUI Dual-Surface Bridge & Liquid Glass HUD Controls

public struct WayFindrMapCanvas: UIViewRepresentable {
    @ObservedObject public var coordinator: MapCoordinator

    public init(coordinator: MapCoordinator) {
        self.coordinator = coordinator
    }

    public func makeUIView(context: Context) -> UIView {
        let container = UIView(frame: .zero)
        embedActiveEngine(into: container, context: context)
        return container
    }

    public func updateUIView(_ uiView: UIView, context: Context) {
        if context.coordinator.hostedEngine != coordinator.activeEngine {
            embedActiveEngine(into: uiView, context: context)
        }
    }

    public func makeCoordinator() -> HostContext {
        HostContext()
    }

    private func embedActiveEngine(into container: UIView, context: Context) {
        container.subviews.forEach { $0.removeFromSuperview() }
        let adapter = coordinator.currentAdapter
        let mapView = adapter.makeMapView()
        mapView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(mapView)

        NSLayoutConstraint.activate([
            mapView.topAnchor.constraint(equalTo: container.topAnchor),
            mapView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            mapView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            mapView.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        ])

        adapter.applyFraming(coordinator.framing)
        adapter.applyThermalTier(coordinator.thermalTier)
        adapter.applyCamera(coordinator.cameraState, animated: false)
        adapter.renderRoute(coordinator.activeRoute)
        context.coordinator.hostedEngine = coordinator.activeEngine
    }

    public final class HostContext {
        var hostedEngine: WayFindrMapEngine?
    }
}

public struct WayFindrMapHUDView: View {
    @ObservedObject public var coordinator: MapCoordinator

    public init(coordinator: MapCoordinator) {
        self.coordinator = coordinator
    }

    public var body: some View {
        ZStack(alignment: .bottomTrailing) {
            WayFindrMapCanvas(coordinator: coordinator)
                .ignoresSafeArea()

            VStack(alignment: .trailing, spacing: 10) {
                if coordinator.isOfflineFailoverActive {
                    Label("Offline OSM Failover", systemImage: "wifi.slash")
                        .font(.caption.bold())
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .wayFindrMapGlassSurface()
                }

                if coordinator.activeEngine == .mappls {
                    Button {
                        coordinator.toggleMapplsRoutingProfile()
                    } label: {
                        Label(
                            coordinator.mapplsProfile.displayName,
                            systemImage: coordinator.mapplsProfile == .biking ? "bicycle" : "car.fill"
                        )
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    }
                    .wayFindrMapGlassSurface()
                }

                if !coordinator.isFollowLocked {
                    Button {
                        coordinator.recenterOnRider()
                    } label: {
                        Label("Recenter", systemImage: "location.north.fill")
                            .font(.headline)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                    }
                    .wayFindrMapGlassSurface()
                }
            }
            .padding(16)
        }
    }
}

// MARK: - 13. Liquid Glass (iOS 26/27) + iOS 18+ .ultraThinMaterial Fallback

private extension View {
    @ViewBuilder
    func wayFindrMapGlassSurface() -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            self.background(.ultraThinMaterial, in: Capsule())
        }
        #else
        self.background(.ultraThinMaterial, in: Capsule())
        #endif
    }
}