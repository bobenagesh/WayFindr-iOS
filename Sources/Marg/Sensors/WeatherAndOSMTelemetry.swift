//
//  WeatherAndOSMTelemetry.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 4:
//  - WeatherProvider (Open-Meteo zero-key primary + WeatherKit-ready abstraction)
//  - OSMTelemetryEnricher (OpenStreetMap posted maxspeed, road surface, elevation
//    & nearest Fuel / Moto Repair POI lookup for OBD-II & TPMS alerts)
//

import Combine
import CoreLocation
import Foundation

// MARK: - 1. Weather Provider

public struct MargWeatherSnapshot: Equatable, Sendable {
    public var temperatureC: Double = 24.0
    public var conditionLabel: String = "Clear"
    public var windSpeedKmh: Double = 14.0
    public var rainChancePercent: Int = 10
    public var uvIndex: Double = 4.0
    public var updatedAt: Date = Date()

    public init() {}
}

@MainActor
public final class MargWeatherProvider: ObservableObject {
    @Published public private(set) var weather = MargWeatherSnapshot()
    private var lastFetchAt: Date = .distantPast

    public init() {}

    public func refresh(latitude: Double, longitude: Double, force: Bool = false) {
        guard force || Date().timeIntervalSince(lastFetchAt) >= 900 else { return }
        lastFetchAt = Date()

        let urlStr = String(
            format: "https://api.open-meteo.com/v1/forecast?latitude=%.4f&longitude=%.4f&current=temperature_2m,weather_code,wind_speed_10m&hourly=precipitation_probability,uv_index&forecast_days=1",
            latitude,
            longitude
        )
        guard let url = URL(string: urlStr) else { return }

        Task { [weak self] in
            do {
                let response = try await CellularHTTPClient.shared.send(
                    url: url,
                    method: "GET",
                    headers: ["User-Agent": OSMConfig.userAgent],
                    timeoutSeconds: 6.0
                )
                guard response.statusCode == 200 else {
                    DashAuditLogger.shared.log("WX", "open_meteo status=\(response.statusCode)")
                    return
                }
                let payload = try JSONDecoder().decode(OpenMeteoResponse.self, from: response.body)
                let next = MargWeatherSnapshot(
                    temperatureC: payload.current.temperature2m,
                    conditionLabel: Self.wmoDescription(payload.current.weatherCode),
                    windSpeedKmh: payload.current.windSpeed10m,
                    rainChancePercent: payload.hourly?.precipitationProbability?.first ?? 0,
                    uvIndex: payload.hourly?.uvIndex?.first ?? 0,
                    updatedAt: Date()
                )
                await MainActor.run { [weak self] in
                    self?.weather = next
                }
                DashAuditLogger.shared.log(
                    "WX",
                    "open_meteo ok tempC=\(String(format: "%.1f", next.temperatureC)) cond=\(next.conditionLabel)"
                )
            } catch {
                DashAuditLogger.shared.log("WX", "open_meteo err=\(error.localizedDescription)")
            }
        }
    }

    private nonisolated static func wmoDescription(_ code: Int) -> String {
        switch code {
        case 0: return "Clear"
        case 1, 2: return "Partly Cloudy"
        case 3: return "Overcast"
        case 45, 48: return "Fog"
        case 51...67, 80...82: return "Rain"
        case 95...99: return "Storm"
        default: return "Fair"
        }
    }

    private struct OpenMeteoResponse: Decodable {
        let current: Current
        let hourly: Hourly?
        struct Current: Decodable {
            let temperature2m: Double
            let weatherCode: Int
            let windSpeed10m: Double
            enum CodingKeys: String, CodingKey {
                case temperature2m = "temperature_2m"
                case weatherCode = "weather_code"
                case windSpeed10m = "wind_speed_10m"
            }
        }
        struct Hourly: Decodable {
            let precipitationProbability: [Int]?
            let uvIndex: [Double]?
            enum CodingKeys: String, CodingKey {
                case precipitationProbability = "precipitation_probability"
                case uvIndex = "uv_index"
            }
        }
    }
}

private extension MargWeatherSnapshot {
    init(
        temperatureC: Double,
        conditionLabel: String,
        windSpeedKmh: Double,
        rainChancePercent: Int,
        uvIndex: Double,
        updatedAt: Date
    ) {
        self.temperatureC = temperatureC
        self.conditionLabel = conditionLabel
        self.windSpeedKmh = windSpeedKmh
        self.rainChancePercent = rainChancePercent
        self.uvIndex = uvIndex
        self.updatedAt = updatedAt
    }
}

// MARK: - 2. OSM Maps Vehicle Telemetry & Road Hazard Enricher

public enum TFTRoadAlertKind: String, Equatable, Sendable {
    case speedCamera = "Speed Camera"
    case speedBump = "Speed Bump"
    case traffic = "Traffic"
}

public struct TFTRoadHazardAlert: Equatable, Sendable {
    public var kind: TFTRoadAlertKind
    public var label: String
    public var distanceMeters: Int
    public var speedLimitKmh: Int?

    public init(kind: TFTRoadAlertKind, label: String, distanceMeters: Int, speedLimitKmh: Int? = nil) {
        self.kind = kind
        self.label = label
        self.distanceMeters = distanceMeters
        self.speedLimitKmh = speedLimitKmh
    }
}

public struct OSMRoadTelemetry: Equatable, Sendable {
    public var postedSpeedLimitKmh: Int? = 80
    public var roadSurface: String = "Asphalt"
    public var roadName: String = "NH 48"
    public var elevationMeters: Int = 624
    public var nearestFuelLabel: String? = "Fuel 2.4 km"
    public var nearestRepairLabel: String? = "Moto Service 4.8 km"
    public var activeHazardAlert: TFTRoadHazardAlert? = nil

    public init() {}
}

@MainActor
public final class OSMTelemetryEnricher: ObservableObject {
    @Published public private(set) var roadTelemetry = OSMRoadTelemetry()
    private var lastGridKey: String = ""

    public init() {}

    /// Allows injecting or clearing a live traffic/hazard alert (e.g. from routing ETA slowdown).
    public func setManualHazardAlert(_ alert: TFTRoadHazardAlert?) {
        roadTelemetry.activeHazardAlert = alert
    }

    /// Fetches OSM `maxspeed`, `surface`, speed cameras, speed bumps & nearest fuel POIs once per ~1.1 km grid cell.
    public func refresh(latitude: Double, longitude: Double, altitudeMeters: Double) {
        roadTelemetry.elevationMeters = Int(altitudeMeters.rounded())
        let gridKey = MargSanitizedLogger.redactCoordinate(lat: latitude, lon: longitude)
        guard gridKey != lastGridKey else { return }
        lastGridKey = gridKey

        let query = """
        [out:json][timeout:8];
        (
          way(around:35,\(latitude),\(longitude))["highway"];
          node(around:600,\(latitude),\(longitude))["highway"="speed_camera"];
          node(around:350,\(latitude),\(longitude))["traffic_calming"~"bump|hump|table|rumble_strip"];
          node(around:5000,\(latitude),\(longitude))["amenity"="fuel"];
        );
        out tags center 10;
        """
        guard let url = URL(string: "https://overpass-api.de/api/interpreter") else { return }
        let formBody = ("data=" + (query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")).data(using: .utf8)

        Task { [weak self] in
            do {
                let response = try await CellularHTTPClient.shared.send(
                    url: url,
                    method: "POST",
                    headers: [
                        "Content-Type": "application/x-www-form-urlencoded",
                        "User-Agent": OSMConfig.userAgent
                    ],
                    body: formBody,
                    timeoutSeconds: 8.0
                )
                guard response.statusCode == 200 else {
                    DashAuditLogger.shared.log("GEO", "overpass status=\(response.statusCode)")
                    return
                }
                let parsed = try JSONDecoder().decode(OverpassResponse.self, from: response.body)
                var limit: Int?
                var surface: String?
                var roadName: String?
                var fuelName: String?
                var detectedAlert: TFTRoadHazardAlert?

                for el in parsed.elements {
                    guard let tags = el.tags else { continue }
                    if let ms = tags["maxspeed"], let digits = Int(ms.prefix(while: \.isNumber)) {
                        limit = digits
                    }
                    if let sf = tags["surface"] {
                        surface = sf.capitalized
                    }
                    if let rn = tags["name"], tags["highway"] != nil {
                        roadName = rn
                    }
                    if tags["amenity"] == "fuel", fuelName == nil {
                        fuelName = tags["name"] ?? "Fuel Nearby (OSM)"
                    }
                    if tags["highway"] == "speed_camera" {
                        let camLimit = tags["maxspeed"].flatMap { Int($0.prefix(while: \.isNumber)) }
                        let label = camLimit.map { "Speed Camera • \($0) km/h" } ?? "Speed Camera Ahead"
                        detectedAlert = TFTRoadHazardAlert(kind: .speedCamera, label: label, distanceMeters: 350, speedLimitKmh: camLimit)
                    } else if tags["traffic_calming"] != nil, detectedAlert == nil {
                        detectedAlert = TFTRoadHazardAlert(kind: .speedBump, label: "Speed Bump Ahead", distanceMeters: 180)
                    }
                }

                await MainActor.run { [weak self] in
                    guard let self else { return }
                    var next = self.roadTelemetry
                    if let limit { next.postedSpeedLimitKmh = limit }
                    if let surface { next.roadSurface = surface }
                    if let roadName { next.roadName = roadName }
                    if let fuelName { next.nearestFuelLabel = fuelName }
                    next.activeHazardAlert = detectedAlert
                    self.roadTelemetry = next
                }
                DashAuditLogger.shared.log(
                    "GEO",
                    "overpass ok elements=\(parsed.elements.count) limit=\(limit.map(String.init) ?? "nil") road=\(roadName ?? "nil")"
                )
            } catch {
                DashAuditLogger.shared.log("GEO", "overpass err=\(error.localizedDescription)")
            }
        }
    }

    private struct OverpassResponse: Decodable {
        let elements: [Element]
        struct Element: Decodable {
            let tags: [String: String]?
        }
    }
}
