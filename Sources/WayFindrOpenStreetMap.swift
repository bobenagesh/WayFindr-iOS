//
//  WayFindrOpenStreetMap.swift
//  WayFindr (Native iOS Replica)
//
//  Full OpenStreetMap + MapLibre Native iOS Integration (Zero API Keys Required)
//  - Curated MapLibre OpenStreetMap styles: OpenFreeMap Vector (Liberty / Bright / Night Fiord),
//    Classic OpenStreetMap Standard Raster, and OpenTopoMap Mountain Contours
//  - OSM Nominatim Geocoder (rate-limited 1 req/s, compliant User-Agent, distance ranking)
//  - OSM OSRM Turn-by-Turn Routing -> Step 2 RouteOverlayModel + Step 1 [NavigationManeuver]
//  - OSM Overpass Rider POI Finder (Fuel, Moto Repair, Hospital, Mountain Passes/Viewpoints)
//  - Offline Mountain Corridor Tile Pack Presets + Current-Viewport Caching (Z13-15)
//  - Motion-Locked (<= 5 km/h) UI/UX Pro Max WayFindrOSMSearchSheet with OSM Attribution
//
//  Swift 6 Strict Concurrency | iOS 18.0+ / iOS 26-27 Ready
//

import CoreLocation
import Foundation
import SwiftUI

// MARK: - 1. OpenStreetMap MapLibre Style Presets

public enum OSMMapStylePreset: String, CaseIterable, Codable, Sendable, Identifiable {
    case openFreeMapLiberty = "OSM Vector (Liberty)"
    case openFreeMapBright = "OSM Vector (Daylight Bright)"
    case openFreeMapFiordDark = "OSM Vector (Night Fiord)"
    case osmStandardRaster = "Classic OpenStreetMap"
    case openTopoMapContours = "OpenTopoMap (Mountain Contours)"

    public var id: String { rawValue }

    public var symbolName: String {
        switch self {
        case .openFreeMapLiberty: return "map.fill"
        case .openFreeMapBright: return "sun.max.fill"
        case .openFreeMapFiordDark: return "moon.stars.fill"
        case .osmStandardRaster: return "globe.asia.australia.fill"
        case .openTopoMapContours: return "mountain.2.fill"
        }
    }

    public var attributionText: String {
        switch self {
        case .openFreeMapLiberty, .openFreeMapBright, .openFreeMapFiordDark:
            return "© OpenStreetMap contributors • Vector tiles by OpenFreeMap"
        case .osmStandardRaster:
            return "© OpenStreetMap contributors (ODbL)"
        case .openTopoMapContours:
            return "Map data: © OpenStreetMap contributors, SRTM • Style: © OpenTopoMap (CC-BY-SA)"
        }
    }

    public var remoteStyleURL: URL? {
        switch self {
        case .openFreeMapLiberty:
            return URL(string: "https://tiles.openfreemap.org/styles/liberty")
        case .openFreeMapBright:
            return URL(string: "https://tiles.openfreemap.org/styles/bright")
        case .openFreeMapFiordDark:
            return URL(string: "https://tiles.openfreemap.org/styles/fiord")
        case .osmStandardRaster, .openTopoMapContours:
            return nil
        }
    }

    /// MapLibre Style Specification v8 inline JSON for raster OpenStreetMap / OpenTopoMap tiles.
    public var inlineStyleJSON: String? {
        switch self {
        case .osmStandardRaster:
            return """
            {
              "version": 8,
              "name": "WayFindr Classic OpenStreetMap",
              "sources": {
                "osm-standard": {
                  "type": "raster",
                  "tiles": ["https://tile.openstreetmap.org/{z}/{x}/{y}.png"],
                  "tileSize": 256,
                  "maxzoom": 19,
                  "attribution": "© OpenStreetMap contributors"
                }
              },
              "layers": [
                {
                  "id": "osm-standard-layer",
                  "type": "raster",
                  "source": "osm-standard",
                  "minzoom": 0,
                  "maxzoom": 22
                }
              ]
            }
            """
        case .openTopoMapContours:
            return """
            {
              "version": 8,
              "name": "WayFindr OpenTopoMap",
              "sources": {
                "opentopomap": {
                  "type": "raster",
                  "tiles": ["https://tile.opentopomap.org/{z}/{x}/{y}.png"],
                  "tileSize": 256,
                  "maxzoom": 17,
                  "attribution": "© OpenStreetMap contributors, SRTM | © OpenTopoMap"
                }
              },
              "layers": [
                {
                  "id": "opentopomap-layer",
                  "type": "raster",
                  "source": "opentopomap",
                  "minzoom": 0,
                  "maxzoom": 22
                }
              ]
            }
            """
        case .openFreeMapLiberty, .openFreeMapBright, .openFreeMapFiordDark:
            return nil
        }
    }
}

// MARK: - 2. Shared OpenStreetMap Models & Haversine Helper

public enum OSMServiceConstants {
    public static let userAgent = "WayFindr-iOS/1.0 (+https://github.com/bobenagesh/WayFindr-iOS)"
}

public enum OSMServiceError: Error, LocalizedError, Sendable {
    case invalidURL
    case emptyQuery
    case networkFailure(String)
    case httpStatus(Int)
    case decodingFailed
    case noRouteFound

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Could not construct OpenStreetMap request URL."
        case .emptyQuery:
            return "Enter a place, highway, or landmark to search."
        case .networkFailure(let detail):
            return "OpenStreetMap service unavailable: \(detail)"
        case .httpStatus(let code):
            return "OpenStreetMap server returned HTTP \(code)."
        case .decodingFailed:
            return "Could not parse OpenStreetMap response."
        case .noRouteFound:
            return "No drivable OpenStreetMap route found between these points."
        }
    }
}

public struct OSMPlaceResult: Identifiable, Equatable, Codable, Sendable {
    public let id: String
    public let shortName: String
    public let displayName: String
    public let coordinate: RouteCoordinate
    public let category: String
    public let distanceKm: Double?

    public init(
        id: String,
        shortName: String,
        displayName: String,
        coordinate: RouteCoordinate,
        category: String,
        distanceKm: Double? = nil
    ) {
        self.id = id
        self.shortName = shortName
        self.displayName = displayName
        self.coordinate = coordinate
        self.category = category
        self.distanceKm = distanceKm
    }
}

public enum OSMRiderPOICategory: String, CaseIterable, Codable, Sendable, Identifiable {
    case fuel = "Fuel"
    case motorcycleRepair = "Moto Repair"
    case hospital = "Hospital"
    case mountainPass = "Passes"

    public var id: String { rawValue }

    public var symbolName: String {
        switch self {
        case .fuel: return "fuelpump.fill"
        case .motorcycleRepair: return "wrench.and.screwdriver.fill"
        case .hospital: return "cross.case.fill"
        case .mountainPass: return "mountain.2.fill"
        }
    }

    public var hazardType: RouteHazardType {
        switch self {
        case .fuel: return .fuelStop
        case .motorcycleRepair, .hospital: return .tollPlaza
        case .mountainPass: return .sharpCurve
        }
    }

    fileprivate var overpassFilter: String {
        switch self {
        case .fuel:
            return #"["amenity"="fuel"]"#
        case .motorcycleRepair:
            return #"["shop"~"motorcycle|motorcycle_repair"]"#
        case .hospital:
            return #"["amenity"="hospital"]"#
        case .mountainPass:
            return #"["mountain_pass"="yes"]"#
        }
    }
}

public struct OSMRiderPOI: Identifiable, Equatable, Codable, Sendable {
    public let id: String
    public let name: String
    public let category: OSMRiderPOICategory
    public let coordinate: RouteCoordinate
    public let distanceKm: Double

    public init(
        id: String,
        name: String,
        category: OSMRiderPOICategory,
        coordinate: RouteCoordinate,
        distanceKm: Double
    ) {
        self.id = id
        self.name = name
        self.category = category
        self.coordinate = coordinate
        self.distanceKm = distanceKm
    }
}

public struct OSMComputedRoute: Equatable, Sendable {
    public let overlay: RouteOverlayModel
    public let maneuvers: [NavigationManeuver]
    public let totalDistanceMeters: Double
    public let totalDurationSeconds: TimeInterval

    public var primaryManeuver: NavigationManeuver? {
        maneuvers.first
    }

    public init(
        overlay: RouteOverlayModel,
        maneuvers: [NavigationManeuver],
        totalDistanceMeters: Double,
        totalDurationSeconds: TimeInterval
    ) {
        self.overlay = overlay
        self.maneuvers = maneuvers
        self.totalDistanceMeters = max(0.0, totalDistanceMeters)
        self.totalDurationSeconds = max(0.0, totalDurationSeconds)
    }
}

public enum OSMGeometryMath {
    /// Great-circle Haversine distance in kilometers.
    public static func distanceKm(from a: RouteCoordinate, to b: RouteCoordinate) -> Double {
        let earthRadiusKm = 6371.0
        let dLat = (b.latitude - a.latitude) * .pi / 180.0
        let dLon = (b.longitude - a.longitude) * .pi / 180.0
        let lat1 = a.latitude * .pi / 180.0
        let lat2 = b.latitude * .pi / 180.0
        let h = sin(dLat / 2.0) * sin(dLat / 2.0)
            + cos(lat1) * cos(lat2) * sin(dLon / 2.0) * sin(dLon / 2.0)
        return 2.0 * earthRadiusKm * asin(min(1.0, sqrt(h)))
    }
}

// MARK: - 3. OpenStreetMap Nominatim Geocoder Actor (Rate-Limited)

public actor OSMNominatimGeocoder {
    private let session: URLSession
    private let baseURLString: String
    private var lastRequestDate: Date?

    public init(
        baseURLString: String = "https://nominatim.openstreetmap.org",
        session: URLSession = .shared
    ) {
        self.baseURLString = baseURLString
        self.session = session
    }

    public func searchPlaces(
        query: String,
        near origin: RouteCoordinate? = nil,
        limit: Int = 8
    ) async throws -> [OSMPlaceResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw OSMServiceError.emptyQuery }

        await respectNominatimRateLimit()

        guard var components = URLComponents(string: "\(baseURLString)/search") else {
            throw OSMServiceError.invalidURL
        }
        components.queryItems = [
            URLQueryItem(name: "format", value: "jsonv2"),
            URLQueryItem(name: "q", value: trimmed),
            URLQueryItem(name: "limit", value: String(min(max(limit, 1), 15))),
            URLQueryItem(name: "addressdetails", value: "0")
        ]
        guard let url = components.url else { throw OSMServiceError.invalidURL }

        var request = URLRequest(url: url, timeoutInterval: 15.0)
        request.setValue(OSMServiceConstants.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await performRequest(request)
        guard let http = response as? HTTPURLResponse else {
            throw OSMServiceError.networkFailure("Invalid HTTP response.")
        }
        guard (200...299).contains(http.statusCode) else {
            throw OSMServiceError.httpStatus(http.statusCode)
        }

        let decoded: [NominatimSearchItem]
        do {
            decoded = try JSONDecoder().decode([NominatimSearchItem].self, from: data)
        } catch {
            throw OSMServiceError.decodingFailed
        }

        let mapped: [OSMPlaceResult] = decoded.compactMap { item in
            guard let lat = Double(item.lat), let lon = Double(item.lon) else { return nil }
            let coord = RouteCoordinate(latitude: lat, longitude: lon)
            let dist = origin.map { OSMGeometryMath.distanceKm(from: $0, to: coord) }
            let primaryName = item.name?.isEmpty == false
                ? item.name!
                : (item.displayName.split(separator: ",").first.map(String.init) ?? item.displayName)
            return OSMPlaceResult(
                id: String(item.placeID),
                shortName: primaryName.trimmingCharacters(in: .whitespacesAndNewlines),
                displayName: item.displayName,
                coordinate: coord,
                category: item.category ?? item.type ?? "place",
                distanceKm: dist
            )
        }

        SanitizedMapLogger.info("OSM Nominatim returned \(mapped.count) candidate places.")
        return mapped
    }

    public func reverseGeocode(coordinate: RouteCoordinate) async throws -> OSMPlaceResult? {
        await respectNominatimRateLimit()

        guard var components = URLComponents(string: "\(baseURLString)/reverse") else {
            throw OSMServiceError.invalidURL
        }
        components.queryItems = [
            URLQueryItem(name: "format", value: "jsonv2"),
            URLQueryItem(name: "lat", value: String(format: "%.5f", coordinate.latitude)),
            URLQueryItem(name: "lon", value: String(format: "%.5f", coordinate.longitude))
        ]
        guard let url = components.url else { throw OSMServiceError.invalidURL }

        var request = URLRequest(url: url, timeoutInterval: 15.0)
        request.setValue(OSMServiceConstants.userAgent, forHTTPHeaderField: "User-Agent")

        let (data, response) = try await performRequest(request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            return nil
        }

        guard let item = try? JSONDecoder().decode(NominatimSearchItem.self, from: data) else {
            return nil
        }
        let primaryName = item.name?.isEmpty == false
            ? item.name!
            : (item.displayName.split(separator: ",").first.map(String.init) ?? item.displayName)
        return OSMPlaceResult(
            id: String(item.placeID),
            shortName: primaryName,
            displayName: item.displayName,
            coordinate: coordinate,
            category: item.category ?? "location",
            distanceKm: 0.0
        )
    }

    /// Enforces OSM Nominatim's 1 request/second policy.
    private func respectNominatimRateLimit() async {
        if let last = lastRequestDate {
            let elapsed = Date().timeIntervalSince(last)
            if elapsed < 1.05 {
                let waitNs = UInt64((1.05 - elapsed) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: waitNs)
            }
        }
        lastRequestDate = Date()
    }

    private func performRequest(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request)
        } catch {
            throw OSMServiceError.networkFailure(error.localizedDescription)
        }
    }

    private struct NominatimSearchItem: Decodable {
        let placeID: Int
        let lat: String
        let lon: String
        let name: String?
        let displayName: String
        let category: String?
        let type: String?

        enum CodingKeys: String, CodingKey {
            case placeID = "place_id"
            case lat
            case lon
            case name
            case displayName = "display_name"
            case category
            case type
        }
    }
}

// MARK: - 4. OpenStreetMap OSRM Turn-by-Turn Routing Actor

public actor OSMRoutingClient {
    private let session: URLSession
    private let baseURLString: String

    public init(
        baseURLString: String = "https://router.project-osrm.org",
        session: URLSession = .shared
    ) {
        self.baseURLString = baseURLString
        self.session = session
    }

    public func computeRoute(
        from origin: RouteCoordinate,
        to destination: RouteCoordinate,
        destinationName: String
    ) async throws -> OSMComputedRoute {
        let path = String(
            format: "%@/route/v1/driving/%.6f,%.6f;%.6f,%.6f",
            baseURLString,
            origin.longitude,
            origin.latitude,
            destination.longitude,
            destination.latitude
        )
        guard var components = URLComponents(string: path) else {
            throw OSMServiceError.invalidURL
        }
        components.queryItems = [
            URLQueryItem(name: "overview", value: "full"),
            URLQueryItem(name: "geometries", value: "geojson"),
            URLQueryItem(name: "steps", value: "true")
        ]
        guard let url = components.url else { throw OSMServiceError.invalidURL }

        var request = URLRequest(url: url, timeoutInterval: 20.0)
        request.setValue(OSMServiceConstants.userAgent, forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw OSMServiceError.networkFailure(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw OSMServiceError.networkFailure("Invalid OSRM response.")
        }
        guard (200...299).contains(http.statusCode) else {
            throw OSMServiceError.httpStatus(http.statusCode)
        }

        let payload: OSRMResponse
        do {
            payload = try JSONDecoder().decode(OSRMResponse.self, from: data)
        } catch {
            throw OSMServiceError.decodingFailed
        }

        guard let primary = payload.routes.first, !primary.geometry.coordinates.isEmpty else {
            throw OSMServiceError.noRouteFound
        }

        let coordinates: [RouteCoordinate] = primary.geometry.coordinates.compactMap { pair in
            guard pair.count >= 2 else { return nil }
            return RouteCoordinate(latitude: pair[1], longitude: pair[0])
        }

        let maneuvers: [NavigationManeuver] = primary.legs.flatMap { leg in
            leg.steps.map { step in
                let road = step.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let instruction = Self.humanInstruction(
                    type: step.maneuver.type,
                    modifier: step.maneuver.modifier,
                    roadName: road,
                    destinationName: destinationName
                )
                return NavigationManeuver(
                    instruction: instruction,
                    distanceMeters: step.distance,
                    symbolName: Self.symbolName(type: step.maneuver.type, modifier: step.maneuver.modifier),
                    etaSeconds: primary.duration
                )
            }
        }

        let overlay = RouteOverlayModel(
            name: "OSM → \(destinationName)",
            coordinates: coordinates
        )

        SanitizedMapLogger.info(
            "OSRM computed OSM route (\(coordinates.count) pts, \(String(format: "%.1f", primary.distance / 1000.0)) km) near \(SanitizedMapLogger.redactCoordinate(lat: destination.latitude, lon: destination.longitude))."
        )

        return OSMComputedRoute(
            overlay: overlay,
            maneuvers: maneuvers,
            totalDistanceMeters: primary.distance,
            totalDurationSeconds: primary.duration
        )
    }

    private static func humanInstruction(
        type: String,
        modifier: String?,
        roadName: String,
        destinationName: String
    ) -> String {
        let onRoad = roadName.isEmpty ? "" : " onto \(roadName)"
        switch type.lowercased() {
        case "depart":
            return roadName.isEmpty ? "Head toward \(destinationName)" : "Depart on \(roadName)"
        case "arrive":
            return "Arrive at \(destinationName)"
        case "roundabout", "rotary":
            return roadName.isEmpty ? "Enter roundabout" : "At roundabout, take exit\(onRoad)"
        case "merge":
            return "Merge\(onRoad)"
        case "fork":
            let side = modifier?.replacingOccurrences(of: "_", with: " ") ?? "straight"
            return "Keep \(side)\(onRoad)"
        default:
            let action = modifier?.replacingOccurrences(of: "_", with: " ").capitalized ?? "Continue"
            return "\(action)\(onRoad)"
        }
    }

    private static func symbolName(type: String, modifier: String?) -> String {
        switch type.lowercased() {
        case "arrive":
            return "flag.checkered"
        case "roundabout", "rotary":
            return "arrow.triangle.2.circlepath"
        default:
            break
        }
        switch modifier?.lowercased() {
        case "left", "sharp left":
            return "arrow.turn.up.left"
        case "slight left":
            return "arrow.up.left"
        case "right", "sharp right":
            return "arrow.turn.up.right"
        case "slight right":
            return "arrow.up.right"
        case "uturn":
            return "arrow.uturn.down"
        default:
            return "arrow.up"
        }
    }

    private struct OSRMResponse: Decodable {
        let routes: [OSRMRoute]
    }

    private struct OSRMRoute: Decodable {
        let distance: Double
        let duration: Double
        let geometry: OSRMGeometry
        let legs: [OSRMLeg]
    }

    private struct OSRMGeometry: Decodable {
        let coordinates: [[Double]]
    }

    private struct OSRMLeg: Decodable {
        let steps: [OSRMStep]
    }

    private struct OSRMStep: Decodable {
        let distance: Double
        let duration: Double
        let name: String
        let maneuver: OSRMManeuver
    }

    private struct OSRMManeuver: Decodable {
        let type: String
        let modifier: String?
    }
}

// MARK: - 5. OpenStreetMap Overpass Rider POI Finder Actor

public actor OSMOverpassPOIService {
    private let session: URLSession
    private let endpointURLString: String

    public init(
        endpointURLString: String = "https://overpass-api.de/api/interpreter",
        session: URLSession = .shared
    ) {
        self.endpointURLString = endpointURLString
        self.session = session
    }

    public func fetchNearbyPOIs(
        category: OSMRiderPOICategory,
        around center: RouteCoordinate,
        radiusMeters: Int = 15_000
    ) async throws -> [OSMRiderPOI] {
        guard let url = URL(string: endpointURLString) else {
            throw OSMServiceError.invalidURL
        }

        let clampedRadius = min(max(radiusMeters, 1_000), 50_000)
        let query = """
        [out:json][timeout:15];
        (
          node\(category.overpassFilter)(around:\(clampedRadius),\(center.latitude),\(center.longitude));
          way\(category.overpassFilter)(around:\(clampedRadius),\(center.latitude),\(center.longitude));
        );
        out center 15;
        """

        var request = URLRequest(url: url, timeoutInterval: 20.0)
        request.httpMethod = "POST"
        request.setValue(OSMServiceConstants.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        let encodedQuery = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        request.httpBody = Data("data=\(encodedQuery)".utf8)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw OSMServiceError.networkFailure(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw OSMServiceError.networkFailure("Invalid Overpass response.")
        }
        guard (200...299).contains(http.statusCode) else {
            throw OSMServiceError.httpStatus(http.statusCode)
        }

        let decoded: OverpassResponse
        do {
            decoded = try JSONDecoder().decode(OverpassResponse.self, from: data)
        } catch {
            throw OSMServiceError.decodingFailed
        }

        let pois: [OSMRiderPOI] = decoded.elements.compactMap { el in
            let lat = el.lat ?? el.center?.lat
            let lon = el.lon ?? el.center?.lon
            guard let lat, let lon else { return nil }
            let coord = RouteCoordinate(latitude: lat, longitude: lon)
            let name = el.tags?["name"]
                ?? el.tags?["brand"]
                ?? "\(category.rawValue) (OSM)"
            return OSMRiderPOI(
                id: "\(el.type)-\(el.id)",
                name: name,
                category: category,
                coordinate: coord,
                distanceKm: OSMGeometryMath.distanceKm(from: center, to: coord)
            )
        }
        .sorted { $0.distanceKm < $1.distanceKm }

        SanitizedMapLogger.info("OSM Overpass found \(pois.count) nearby \(category.rawValue) POIs.")
        return pois
    }

    private struct OverpassResponse: Decodable {
        let elements: [OverpassElement]
    }

    private struct OverpassElement: Decodable {
        let type: String
        let id: Int64
        let lat: Double?
        let lon: Double?
        let center: OverpassCenter?
        let tags: [String: String]?
    }

    private struct OverpassCenter: Decodable {
        let lat: Double
        let lon: Double
    }
}

// MARK: - 6. Offline OpenStreetMap Corridor Presets (Himalayan & Touring Routes)

public enum OSMOfflineCorridorCatalog {
    public static let indianTouringCorridors: [OfflineTilePackRegion] = [
        OfflineTilePackRegion(
            id: "osm-mumbai-lonavala-pune",
            name: "Mumbai – Lonavala – Pune",
            southWest: RouteCoordinate(latitude: 18.45, longitude: 72.80),
            northEast: RouteCoordinate(latitude: 19.15, longitude: 73.95),
            minZoom: 13,
            maxZoom: 15
        ),
        OfflineTilePackRegion(
            id: "osm-manali-leh",
            name: "Manali – Leh Highway",
            southWest: RouteCoordinate(latitude: 32.15, longitude: 76.95),
            northEast: RouteCoordinate(latitude: 34.25, longitude: 78.10),
            minZoom: 12,
            maxZoom: 14
        ),
        OfflineTilePackRegion(
            id: "osm-spiti-loop",
            name: "Spiti Valley Loop",
            southWest: RouteCoordinate(latitude: 31.40, longitude: 77.30),
            northEast: RouteCoordinate(latitude: 32.55, longitude: 78.65),
            minZoom: 12,
            maxZoom: 14
        ),
        OfflineTilePackRegion(
            id: "osm-bangalore-coorg",
            name: "Bangalore – Coorg – Wayanad",
            southWest: RouteCoordinate(latitude: 11.55, longitude: 75.60),
            northEast: RouteCoordinate(latitude: 13.05, longitude: 77.70),
            minZoom: 13,
            maxZoom: 15
        )
    ]

    public static func regionAround(
        center: RouteCoordinate,
        spanDegrees: Double = 0.25,
        name: String = "Current Riding Area (OSM Z13–15)"
    ) -> OfflineTilePackRegion {
        let half = max(0.05, spanDegrees / 2.0)
        return OfflineTilePackRegion(
            id: "osm-viewport-\(Int((center.latitude * 100).rounded()))-\(Int((center.longitude * 100).rounded()))",
            name: name,
            southWest: RouteCoordinate(
                latitude: max(-85.0, center.latitude - half),
                longitude: max(-180.0, center.longitude - half)
            ),
            northEast: RouteCoordinate(
                latitude: min(85.0, center.latitude + half),
                longitude: min(180.0, center.longitude + half)
            ),
            minZoom: 13,
            maxZoom: 15
        )
    }
}

// MARK: - 7. Unified OpenStreetMap Coordinator (@MainActor)

@MainActor
public final class WayFindrOSMManager: ObservableObject {
    @Published public private(set) var selectedStyle: OSMMapStylePreset = .openFreeMapLiberty
    @Published public private(set) var searchResults: [OSMPlaceResult] = []
    @Published public private(set) var nearbyPOIs: [OSMRiderPOI] = []
    @Published public private(set) var activeComputedRoute: OSMComputedRoute?
    @Published public private(set) var isBusy: Bool = false
    @Published public private(set) var statusMessage: String?

    private let geocoder = OSMNominatimGeocoder()
    private let routingClient = OSMRoutingClient()
    private let poiService = OSMOverpassPOIService()

    public init() {}

    public func applyStyle(_ preset: OSMMapStylePreset, to mapCoordinator: MapCoordinator) {
        selectedStyle = preset
        mapCoordinator.selectEngine(.mapLibreOSM)
        if let osmAdapter = mapCoordinator.adapter(for: .mapLibreOSM) as? MapLibreOSMAdapter {
            if let url = preset.remoteStyleURL {
                osmAdapter.applyStyleURL(url)
            } else if let json = preset.inlineStyleJSON {
                osmAdapter.applyStyleJSON(json)
            }
        }
        statusMessage = "Active style: \(preset.rawValue)"
    }

    public func search(query: String, near origin: RouteCoordinate) async {
        isBusy = true
        statusMessage = nil
        defer { isBusy = false }

        do {
            let results = try await geocoder.searchPlaces(query: query, near: origin)
            searchResults = results
            statusMessage = results.isEmpty
                ? "No OpenStreetMap matches found."
                : "Found \(results.count) OpenStreetMap destination(s)."
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    public func findNearbyPOIs(category: OSMRiderPOICategory, around center: RouteCoordinate) async {
        isBusy = true
        statusMessage = nil
        defer { isBusy = false }

        do {
            let pois = try await poiService.fetchNearbyPOIs(category: category, around: center)
            nearbyPOIs = pois
            statusMessage = pois.isEmpty
                ? "No \(category.rawValue.lowercased()) found within 15 km on OSM."
                : "Found \(pois.count) nearby \(category.rawValue) spot(s)."
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    public func routeTo(
        destination: RouteCoordinate,
        name: String,
        from origin: RouteCoordinate,
        mapCoordinator: MapCoordinator,
        onManeuverUpdated: ((NavigationManeuver) -> Void)? = nil
    ) async {
        isBusy = true
        statusMessage = nil
        defer { isBusy = false }

        do {
            let computed = try await routingClient.computeRoute(
                from: origin,
                to: destination,
                destinationName: name
            )
            activeComputedRoute = computed
            mapCoordinator.selectEngine(.mapLibreOSM)
            mapCoordinator.setRoute(computed.overlay)

            if let firstManeuver = computed.primaryManeuver {
                onManeuverUpdated?(firstManeuver)
                WayFindrCarPlaySharedBridge.shared.updateActiveManeuver(
                    firstManeuver,
                    destinationName: name
                )
            }

            let km = computed.totalDistanceMeters / 1000.0
            let mins = max(1, Int((computed.totalDurationSeconds / 60.0).rounded()))
            statusMessage = String(format: "OSM route ready: %.1f km (%d min)", km, mins)
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    public func queueOfflineCorridor(
        _ region: OfflineTilePackRegion,
        using mapCoordinator: MapCoordinator
    ) {
        mapCoordinator.queueOfflineCorridorDownload(region)
        statusMessage = "Queued offline OSM pack: \(region.name)"
    }
}

// MARK: - 8. Motion-Locked OpenStreetMap Search, Styles, POIs & Offline Sheet

public struct WayFindrOSMSearchSheet: View {
    @ObservedObject public var osmManager: WayFindrOSMManager
    @ObservedObject public var mapCoordinator: MapCoordinator
    public let isMotionLocked: Bool
    public var onManeuverUpdated: ((NavigationManeuver) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var searchQuery: String = ""

    public init(
        osmManager: WayFindrOSMManager,
        mapCoordinator: MapCoordinator,
        isMotionLocked: Bool,
        onManeuverUpdated: ((NavigationManeuver) -> Void)? = nil
    ) {
        self.osmManager = osmManager
        self.mapCoordinator = mapCoordinator
        self.isMotionLocked = isMotionLocked
        self.onManeuverUpdated = onManeuverUpdated
    }

    private var currentOrigin: RouteCoordinate {
        RouteCoordinate(
            latitude: mapCoordinator.cameraState.latitude,
            longitude: mapCoordinator.cameraState.longitude
        )
    }

    public var body: some View {
        NavigationStack {
            List {
                if isMotionLocked {
                    Section {
                        Label(
                            "OpenStreetMap search and downloads are locked above 5 km/h.",
                            systemImage: "lock.shield.fill"
                        )
                        .foregroundStyle(WayFindrDesignTokens.Colors.warningAmber)
                        .font(.subheadline.weight(.semibold))
                    }
                }

                if let status = osmManager.statusMessage {
                    Section {
                        HStack(spacing: WayFindrDesignTokens.Spacing.xs) {
                            if osmManager.isBusy {
                                ProgressView()
                            } else {
                                Image(systemName: "map.circle.fill")
                                    .foregroundStyle(WayFindrDesignTokens.Colors.telemetryAccent)
                                    .accessibilityHidden(true)
                            }
                            Text(status)
                                .font(.caption.weight(.semibold))
                        }
                    }
                }

                Section("MapLibre OpenStreetMap Style (Zero API Keys)") {
                    ForEach(OSMMapStylePreset.allCases) { preset in
                        Button {
                            osmManager.applyStyle(preset, to: mapCoordinator)
                        } label: {
                            HStack {
                                Image(systemName: preset.symbolName)
                                    .foregroundStyle(WayFindrDesignTokens.Colors.telemetryAccent)
                                    .frame(width: 22)
                                    .accessibilityHidden(true)
                                Text(preset.rawValue)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if osmManager.selectedStyle == preset {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(WayFindrDesignTokens.Colors.nominalGreen)
                                        .accessibilityLabel("Selected")
                                }
                            }
                        }
                    }
                }

                Section("Search OpenStreetMap (Nominatim + OSRM Routing)") {
                    HStack(spacing: WayFindrDesignTokens.Spacing.xs) {
                        TextField("Search pass, city, or landmark…", text: $searchQuery)
                            .textInputAutocapitalization(.words)
                            .submitLabel(.search)
                            .onSubmit {
                                triggerSearch()
                            }
                        Button("Search") {
                            triggerSearch()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isMotionLocked || osmManager.isBusy)
                    }
                    .disabled(isMotionLocked)

                    ForEach(osmManager.searchResults) { place in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(place.shortName)
                                    .font(.subheadline.weight(.semibold))
                                Text(place.displayName)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                if let km = place.distanceKm {
                                    Text(String(format: "%.1f km away", km))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(WayFindrDesignTokens.Colors.telemetryAccent)
                                }
                            }
                            Spacer()
                            Button("Route") {
                                routeAndClose(to: place.coordinate, name: place.shortName)
                            }
                            .buttonStyle(.bordered)
                            .disabled(isMotionLocked || osmManager.isBusy)
                        }
                    }
                }

                Section("Nearby Rider POIs (OSM Overpass • 15 km)") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: WayFindrDesignTokens.Spacing.xs) {
                            ForEach(OSMRiderPOICategory.allCases) { category in
                                Button {
                                    Task {
                                        await osmManager.findNearbyPOIs(
                                            category: category,
                                            around: currentOrigin
                                        )
                                    }
                                } label: {
                                    Label(category.rawValue, systemImage: category.symbolName)
                                        .font(.caption.weight(.bold))
                                }
                                .buttonStyle(.bordered)
                                .disabled(isMotionLocked || osmManager.isBusy)
                            }
                        }
                        .padding(.vertical, 2)
                    }

                    ForEach(osmManager.nearbyPOIs) { poi in
                        HStack {
                            Image(systemName: poi.category.symbolName)
                                .foregroundStyle(WayFindrDesignTokens.Colors.warningAmber)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(poi.name)
                                    .font(.subheadline.weight(.semibold))
                                Text(String(format: "%.1f km away • %@", poi.distanceKm, poi.category.rawValue))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Route") {
                                routeAndClose(to: poi.coordinate, name: poi.name)
                            }
                            .buttonStyle(.bordered)
                            .disabled(isMotionLocked || osmManager.isBusy)
                        }
                    }
                }

                Section("Offline OpenStreetMap Corridors (MapLibre Cache)") {
                    Button {
                        let region = OSMOfflineCorridorCatalog.regionAround(center: currentOrigin)
                        osmManager.queueOfflineCorridor(region, using: mapCoordinator)
                    } label: {
                        Label("Cache Current Map Area (Zoom 13–15)", systemImage: "arrow.down.circle.fill")
                    }
                    .disabled(isMotionLocked)

                    ForEach(OSMOfflineCorridorCatalog.indianTouringCorridors) { corridor in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(corridor.name)
                                    .font(.subheadline.weight(.semibold))
                                Text("Zoom \(Int(corridor.minZoom))–\(Int(corridor.maxZoom)) Offline Pack")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Download") {
                                osmManager.queueOfflineCorridor(corridor, using: mapCoordinator)
                            }
                            .buttonStyle(.bordered)
                            .disabled(isMotionLocked)
                        }
                    }
                }

                Section {
                    Text(osmManager.selectedStyle.attributionText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("OpenStreetMap")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func triggerSearch() {
        guard !isMotionLocked else { return }
        let query = searchQuery
        let origin = currentOrigin
        Task {
            await osmManager.search(query: query, near: origin)
        }
    }

    private func routeAndClose(to destination: RouteCoordinate, name: String) {
        let origin = currentOrigin
        Task {
            await osmManager.routeTo(
                destination: destination,
                name: name,
                from: origin,
                mapCoordinator: mapCoordinator,
                onManeuverUpdated: onManeuverUpdated
            )
            if osmManager.activeComputedRoute != nil {
                dismiss()
            }
        }
    }
}
