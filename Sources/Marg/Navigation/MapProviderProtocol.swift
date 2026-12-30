//
//  MapProviderProtocol.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 6: Pluggable Map & Road Routing Abstraction
//  - Default zero-key provider: OSRM road routing + OpenFreeMap vector style + OSM Nominatim search.
//  - Clean protocol so Google Maps / MapLibre / Mappls adapters can be swapped in without touching UI or CarPlay.
//

import CoreLocation
import Foundation
import MapKit

public struct MargRouteStep: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let instruction: String
    public let direction: TFTManeuverDirection
    public let distanceMeters: Double
    public let durationSeconds: Double
    public let coordinate: MargCoordinate

    public init(
        id: UUID = UUID(),
        instruction: String,
        direction: TFTManeuverDirection,
        distanceMeters: Double,
        durationSeconds: Double,
        coordinate: MargCoordinate
    ) {
        self.id = id
        self.instruction = instruction
        self.direction = direction
        self.distanceMeters = distanceMeters
        self.durationSeconds = durationSeconds
        self.coordinate = coordinate
    }
}

public struct MargRoutePlan: Equatable, Sendable {
    public let destinationName: String
    public let destinationCoordinate: MargCoordinate
    public let totalDistanceMeters: Double
    public let totalDurationSeconds: Double
    public let polyline: [MargCoordinate]
    public let steps: [MargRouteStep]

    public init(
        destinationName: String,
        destinationCoordinate: MargCoordinate,
        totalDistanceMeters: Double,
        totalDurationSeconds: Double,
        polyline: [MargCoordinate],
        steps: [MargRouteStep]
    ) {
        self.destinationName = destinationName
        self.destinationCoordinate = destinationCoordinate
        self.totalDistanceMeters = totalDistanceMeters
        self.totalDurationSeconds = totalDurationSeconds
        self.polyline = polyline
        self.steps = steps
    }
}

public struct MargSearchResult: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let title: String
    public let subtitle: String
    public let coordinate: MargCoordinate

    public init(id: UUID = UUID(), title: String, subtitle: String, coordinate: MargCoordinate) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.coordinate = coordinate
    }
}

public protocol MargMapProviderProtocol: Sendable {
    var providerName: String { get }
    var openFreeMapStyleURL: URL { get }
    func calculateRoute(from origin: MargCoordinate, to destination: MargSavedDestination) async throws -> MargRoutePlan
    func searchPlaces(query: String, near coordinate: MargCoordinate?) async -> [MargSearchResult]
}

// MARK: - Default OSRM + OpenFreeMap + Nominatim Provider (Zero API Key)

public struct OSRMAndOpenFreeMapProvider: MargMapProviderProtocol {
    public let providerName: String = "OSRM + OpenFreeMap (OSM)"
    public let openFreeMapStyleURL: URL = URL(string: "https://tiles.openfreemap.org/styles/liberty")!

    public init() {}

    public func calculateRoute(from origin: MargCoordinate, to destination: MargSavedDestination) async throws -> MargRoutePlan {
        let urlStr = String(
            format: "https://router.project-osrm.org/route/v1/driving/%.6f,%.6f;%.6f,%.6f?overview=full&geometries=geojson&steps=true",
            origin.longitude, origin.latitude,
            destination.coordinate.longitude, destination.coordinate.latitude
        )
        guard let url = URL(string: urlStr) else {
            return Self.fallbackDirectRoute(from: origin, to: destination)
        }

        do {
            var req = URLRequest(url: url)
            req.timeoutInterval = 8
            req.setValue("Marg-Saarathi-iOS/2.0", forHTTPHeaderField: "User-Agent")
            let (data, _) = try await URLSession.shared.data(for: req)
            let decoded = try JSONDecoder().decode(OSRMRouteResponse.self, from: data)
            guard let route = decoded.routes.first else {
                return Self.fallbackDirectRoute(from: origin, to: destination)
            }

            let poly: [MargCoordinate] = route.geometry.coordinates.compactMap { pair in
                guard pair.count >= 2 else { return nil }
                return MargCoordinate(latitude: pair[1], longitude: pair[0])
            }

            var steps: [MargRouteStep] = []
            for leg in route.legs {
                for s in leg.steps {
                    let coord: MargCoordinate
                    if s.maneuver.location.count >= 2 {
                        coord = MargCoordinate(latitude: s.maneuver.location[1], longitude: s.maneuver.location[0])
                    } else {
                        coord = destination.coordinate
                    }
                    let dir = Self.mapManeuver(type: s.maneuver.type, modifier: s.maneuver.modifier)
                    let road = s.name.isEmpty ? dir.rawValue : "\(dir.rawValue) onto \(s.name)"
                    steps.append(
                        MargRouteStep(
                            instruction: road,
                            direction: dir,
                            distanceMeters: s.distance,
                            durationSeconds: s.duration,
                            coordinate: coord
                        )
                    )
                }
            }

            if steps.isEmpty {
                return Self.fallbackDirectRoute(from: origin, to: destination)
            }

            return MargRoutePlan(
                destinationName: destination.name,
                destinationCoordinate: destination.coordinate,
                totalDistanceMeters: route.distance,
                totalDurationSeconds: route.duration,
                polyline: poly.isEmpty ? [origin, destination.coordinate] : poly,
                steps: steps
            )
        } catch {
            return Self.fallbackDirectRoute(from: origin, to: destination)
        }
    }

    public func searchPlaces(query: String, near coordinate: MargCoordinate?) async -> [MargSearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2,
              let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://nominatim.openstreetmap.org/search?q=\(encoded)&format=json&limit=6") else {
            return []
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        req.setValue("Marg-Saarathi-iOS/2.0", forHTTPHeaderField: "User-Agent")

        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let items = try? JSONDecoder().decode([NominatimItem].self, from: data) else {
            return []
        }

        return items.compactMap { item in
            guard let lat = Double(item.lat), let lon = Double(item.lon) else { return nil }
            let parts = item.displayName.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            let title = parts.first ?? item.displayName
            let subtitle = parts.dropFirst().prefix(2).joined(separator: ", ")
            return MargSearchResult(
                title: title,
                subtitle: subtitle,
                coordinate: MargCoordinate(latitude: lat, longitude: lon)
            )
        }
    }

    private static func mapManeuver(type: String, modifier: String?) -> TFTManeuverDirection {
        if type == "arrive" { return .arrive }
        if type == "roundabout" || type == "rotary" { return .roundabout }
        switch modifier ?? "" {
        case "left": return .left
        case "slight left": return .slightLeft
        case "sharp left": return .sharpLeft
        case "right": return .right
        case "slight right": return .slightRight
        case "sharp right": return .sharpRight
        case "uturn": return .uTurn
        default: return .straight
        }
    }

    private static func fallbackDirectRoute(from origin: MargCoordinate, to destination: MargSavedDestination) -> MargRoutePlan {
        let a = CLLocation(latitude: origin.latitude, longitude: origin.longitude)
        let b = CLLocation(latitude: destination.coordinate.latitude, longitude: destination.coordinate.longitude)
        let dist = max(100, a.distance(from: b))
        let dur = dist / 13.8 // ~50 km/h estimate
        return MargRoutePlan(
            destinationName: destination.name,
            destinationCoordinate: destination.coordinate,
            totalDistanceMeters: dist,
            totalDurationSeconds: dur,
            polyline: [origin, destination.coordinate],
            steps: [
                MargRouteStep(
                    instruction: "Proceed toward \(destination.name)",
                    direction: .straight,
                    distanceMeters: dist,
                    durationSeconds: dur,
                    coordinate: destination.coordinate
                )
            ]
        )
    }

    private struct OSRMRouteResponse: Decodable {
        let routes: [Route]
        struct Route: Decodable {
            let distance: Double
            let duration: Double
            let geometry: Geometry
            let legs: [Leg]
        }
        struct Geometry: Decodable {
            let coordinates: [[Double]]
        }
        struct Leg: Decodable {
            let steps: [Step]
        }
        struct Step: Decodable {
            let distance: Double
            let duration: Double
            let name: String
            let maneuver: Maneuver
        }
        struct Maneuver: Decodable {
            let type: String
            let modifier: String?
            let location: [Double]
        }
    }

    private struct NominatimItem: Decodable {
        let displayName: String
        let lat: String
        let lon: String
        enum CodingKeys: String, CodingKey {
            case displayName = "display_name"
            case lat
            case lon
        }
    }
}

// MARK: - Native Apple Maps Provider (MKDirections + MKLocalSearch — Zero API Key)

public struct AppleMapsProvider: MargMapProviderProtocol {
    public let providerName: String = "Apple Maps"
    public let openFreeMapStyleURL: URL = URL(string: "https://tiles.openfreemap.org/styles/liberty")!

    public init() {}

    public func calculateRoute(from origin: MargCoordinate, to destination: MargSavedDestination) async throws -> MargRoutePlan {
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: origin.latitude, longitude: origin.longitude)))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: destination.coordinate.latitude, longitude: destination.coordinate.longitude)))
        request.transportType = .automobile

        do {
            let directions = MKDirections(request: request)
            let response = try await directions.calculate()
            guard let route = response.routes.first else {
                return try await OSRMAndOpenFreeMapProvider().calculateRoute(from: origin, to: destination)
            }

            let count = route.polyline.pointCount
            var coords = [CLLocationCoordinate2D](repeating: CLLocationCoordinate2D(), count: count)
            route.polyline.getCoordinates(&coords, range: NSRange(location: 0, length: count))
            let poly = coords.map { MargCoordinate(latitude: $0.latitude, longitude: $0.longitude) }

            let steps: [MargRouteStep] = route.steps.compactMap { step in
                let text = step.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                let stepCoord: MargCoordinate
                if step.polyline.pointCount > 0 {
                    var c = CLLocationCoordinate2D()
                    step.polyline.getCoordinates(&c, range: NSRange(location: 0, length: 1))
                    stepCoord = MargCoordinate(latitude: c.latitude, longitude: c.longitude)
                } else {
                    stepCoord = destination.coordinate
                }
                return MargRouteStep(
                    instruction: text,
                    direction: Self.inferDirection(from: text),
                    distanceMeters: max(10, step.distance),
                    durationSeconds: max(5, step.distance / 13.8),
                    coordinate: stepCoord
                )
            }

            guard !steps.isEmpty else {
                return try await OSRMAndOpenFreeMapProvider().calculateRoute(from: origin, to: destination)
            }

            return MargRoutePlan(
                destinationName: destination.name,
                destinationCoordinate: destination.coordinate,
                totalDistanceMeters: route.distance,
                totalDurationSeconds: route.expectedTravelTime,
                polyline: poly.isEmpty ? [origin, destination.coordinate] : poly,
                steps: steps
            )
        } catch {
            return try await OSRMAndOpenFreeMapProvider().calculateRoute(from: origin, to: destination)
        }
    }

    public func searchPlaces(query: String, near coordinate: MargCoordinate?) async -> [MargSearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return [] }

        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = trimmed
        if let coordinate {
            req.region = MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: coordinate.latitude, longitude: coordinate.longitude),
                span: MKCoordinateSpan(latitudeDelta: 0.5, longitudeDelta: 0.5)
            )
        }

        do {
            let response = try await MKLocalSearch(request: req).start()
            return response.mapItems.prefix(8).map { item in
                let coord = item.placemark.coordinate
                let sub = [item.placemark.subLocality, item.placemark.locality, item.placemark.administrativeArea]
                    .compactMap { $0 }
                    .joined(separator: ", ")
                return MargSearchResult(
                    title: item.name ?? trimmed,
                    subtitle: sub.isEmpty ? "Apple Maps" : sub,
                    coordinate: MargCoordinate(latitude: coord.latitude, longitude: coord.longitude)
                )
            }
        } catch {
            return await OSRMAndOpenFreeMapProvider().searchPlaces(query: query, near: coordinate)
        }
    }

    private static func inferDirection(from text: String) -> TFTManeuverDirection {
        let lower = text.lowercased()
        if lower.contains("u-turn") { return .uTurn }
        if lower.contains("roundabout") || lower.contains("rotary") { return .roundabout }
        if lower.contains("sharp left") { return .sharpLeft }
        if lower.contains("slight left") || lower.contains("keep left") { return .slightLeft }
        if lower.contains("left") { return .left }
        if lower.contains("sharp right") { return .sharpRight }
        if lower.contains("slight right") || lower.contains("keep right") { return .slightRight }
        if lower.contains("right") { return .right }
        if lower.contains("arrive") || lower.contains("destination") { return .arrive }
        return .straight
    }
}
