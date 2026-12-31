//
//  BasemapConfig.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Single source of truth for the free-only 526x300 Tripper Dash basemap providers:
//    1. CARTO (`dark_all`, `voyager`, `light_all`) — 256x256 PNG via cellular NWConnection
//    2. OpenStreetMap (`tile.openstreetmap.org`) — keyless 256x256 PNG via cellular NWConnection
//    3. Apple MapKit (`MKMapSnapshotter`) — native on-device light/dark snapshots
//

import CoreGraphics
import Foundation

// MARK: - 1. Basemap Kind & Policy

public struct BasemapPolicy: Equatable, Sendable {
    public let usesCellularNWConnection: Bool
    public let allowsDiskCache: Bool
    public let allowsRoutePrefetch: Bool
    public let respectsHTTPCacheMetadata: Bool
    public let attributionText: String

    public init(
        usesCellularNWConnection: Bool,
        allowsDiskCache: Bool,
        allowsRoutePrefetch: Bool,
        respectsHTTPCacheMetadata: Bool,
        attributionText: String
    ) {
        self.usesCellularNWConnection = usesCellularNWConnection
        self.allowsDiskCache = allowsDiskCache
        self.allowsRoutePrefetch = allowsRoutePrefetch
        self.respectsHTTPCacheMetadata = respectsHTTPCacheMetadata
        self.attributionText = attributionText
    }
}

public enum DashBasemapKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case cartoDark = "carto_dark_all"
    case cartoVoyager = "carto_voyager"
    case cartoLight = "carto_light_all"
    case osmStandard = "osm_standard"
    case appleMapKitDark = "mapkit_dark"
    case appleMapKitLight = "mapkit_light"

    public var id: String { rawValue }
    public var cacheID: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .cartoDark: return "CARTO Dark Matter"
        case .cartoVoyager: return "CARTO Voyager"
        case .cartoLight: return "CARTO Positron (Light)"
        case .osmStandard: return "OpenStreetMap Standard"
        case .appleMapKitDark: return "Apple MapKit (Dark)"
        case .appleMapKitLight: return "Apple MapKit (Light)"
        }
    }

    public var maxZoom: Int {
        switch self {
        case .cartoDark, .cartoVoyager, .cartoLight: return 20
        case .osmStandard: return 19
        case .appleMapKitDark, .appleMapKitLight: return 18
        }
    }

    public var isRasterTileProvider: Bool {
        switch self {
        case .cartoDark, .cartoVoyager, .cartoLight, .osmStandard: return true
        case .appleMapKitDark, .appleMapKitLight: return false
        }
    }

    public var isCARTO: Bool {
        switch self {
        case .cartoDark, .cartoVoyager, .cartoLight: return true
        default: return false
        }
    }

    public var isMapKit: Bool {
        switch self {
        case .appleMapKitDark, .appleMapKitLight: return true
        default: return false
        }
    }

    public var cartoStyleSlug: String? {
        switch self {
        case .cartoDark: return "dark_all"
        case .cartoVoyager: return "voyager"
        case .cartoLight: return "light_all"
        default: return nil
        }
    }

    public var policy: BasemapPolicy {
        switch self {
        case .cartoDark, .cartoVoyager, .cartoLight:
            return BasemapPolicy(
                usesCellularNWConnection: true,
                allowsDiskCache: true,
                allowsRoutePrefetch: true,
                respectsHTTPCacheMetadata: false,
                attributionText: "© OpenStreetMap contributors, © CARTO"
            )
        case .osmStandard:
            return BasemapPolicy(
                usesCellularNWConnection: true,
                allowsDiskCache: true,
                allowsRoutePrefetch: false,
                respectsHTTPCacheMetadata: true,
                attributionText: "© OpenStreetMap contributors"
            )
        case .appleMapKitDark, .appleMapKitLight:
            return BasemapPolicy(
                usesCellularNWConnection: false,
                allowsDiskCache: false,
                allowsRoutePrefetch: false,
                respectsHTTPCacheMetadata: false,
                attributionText: "Apple Maps"
            )
        }
    }
}

// MARK: - 2. OSMF Identification Config (Distinct, Email-Free User-Agent)

public enum OSMConfig: Sendable {
    /// Derived from `git remote get-url origin` (normalized public GitHub URL, zero personal email).
    public static let publicRepoURL: String = "https://github.com/bobenagesh/WayFindr-iOS"
    public static let userAgent: String = "Saarathi/1.0 (iOS; com.saarathi.cockpit; +\(publicRepoURL))"
}

// MARK: - 3. Basemap Config, Key Sanitization, Secret Redaction & HTTP Cache Parsing

public enum BasemapConfig: Sendable {
    public static let providerCacheID: String = DashBasemapKind.cartoDark.cacheID
    public static let maxZoom: Int = DashBasemapKind.cartoDark.maxZoom
    public static let tilePixelSize: Int = 256
    public static let attributionText: String = DashBasemapKind.cartoDark.policy.attributionText
    public static let defaultOSMCacheTTLSeconds: TimeInterval = 7 * 24 * 3600 // >= 7-day fallback TTL

    /// Reads `MAP_TILE_API_KEY` from Info.plist, trims whitespace/newlines, preserves exact letter casing,
    /// and returns `nil` if empty or still containing an unsubstituted build placeholder (`$` or `(`).
    public static var apiKey: String? {
        sanitizedAPIKey(from: Bundle.main.object(forInfoDictionaryKey: "MAP_TILE_API_KEY") as? String)
    }

    public static func sanitizedAPIKey(from raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("$"), !trimmed.contains("(") else {
            return nil
        }
        return trimmed
    }

    public static func rasterURLTemplate(for kind: DashBasemapKind = .cartoDark, apiKey: String? = BasemapConfig.apiKey) -> String? {
        switch kind {
        case .cartoDark, .cartoVoyager, .cartoLight:
            guard let style = kind.cartoStyleSlug, let key = sanitizedAPIKey(from: apiKey) else {
                return nil
            }
            return "https://basemaps.cartocdn.com/rastertiles/\(style)/{z}/{x}/{y}.png?key=\(key)"
        case .osmStandard:
            return "https://tile.openstreetmap.org/{z}/{x}/{y}.png"
        case .appleMapKitDark, .appleMapKitLight:
            return nil
        }
    }

    /// Builds a concrete `{z}/{x}/{y}` PNG URL clamped to the provider's valid zoom range.
    public static func tileURL(
        for kind: DashBasemapKind,
        z: Int,
        x: Int,
        y: Int,
        apiKey: String? = BasemapConfig.apiKey
    ) -> URL? {
        guard (0...kind.maxZoom).contains(z) else { return nil }
        let maxIdx = (1 << z) - 1
        guard (0...maxIdx).contains(x), (0...maxIdx).contains(y) else { return nil }
        guard let template = rasterURLTemplate(for: kind, apiKey: apiKey) else { return nil }
        let resolved = template
            .replacingOccurrences(of: "{z}", with: "\(z)")
            .replacingOccurrences(of: "{x}", with: "\(x)")
            .replacingOccurrences(of: "{y}", with: "\(y)")
        return URL(string: resolved)
    }

    /// Strips/redacts any `key=` query parameter so no API key can ever appear in logs.
    public static func redactedURL(_ rawURL: String) -> String {
        guard var comps = URLComponents(string: rawURL), let items = comps.queryItems else {
            if let keyRange = rawURL.range(of: "key=", options: .caseInsensitive) {
                return String(rawURL[..<keyRange.lowerBound]) + "key=REDACTED"
            }
            return rawURL
        }
        comps.queryItems = items.map { item in
            item.name.lowercased() == "key" ? URLQueryItem(name: item.name, value: "REDACTED") : item
        }
        return comps.string ?? rawURL
    }

    /// Secret-free `[MAP]` audit log helper: records ONLY provider, `z/x/y`, HTTP status, and error tag.
    public static func logTileEvent(provider: DashBasemapKind, z: Int, x: Int, y: Int, statusCode: Int?, errorTag: String? = nil) {
        let statusStr = statusCode.map { "\($0)" } ?? "-"
        let errStr = errorTag.map { " err=\($0)" } ?? ""
        DashAuditLogger.shared.log("MAP", "provider=\(provider.cacheID) tile=\(z)/\(x)/\(y) http=\(statusStr)\(errStr)")
    }

    /// Parses HTTP `Cache-Control: max-age=` or RFC 7231 `Expires` header; falls back to `>= 7 days`.
    public static func parseExpiry(
        cacheControl: String?,
        expires: String?,
        now: Date = Date()
    ) -> Date {
        if let cc = cacheControl {
            let parts = cc.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            for part in parts where part.hasPrefix("max-age=") {
                let valStr = part.dropFirst("max-age=".count)
                if let secs = TimeInterval(valStr), secs > 0 {
                    return now.addingTimeInterval(secs)
                }
            }
        }
        if let exp = expires?.trimmingCharacters(in: .whitespacesAndNewlines), !exp.isEmpty {
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.timeZone = TimeZone(secondsFromGMT: 0)
            fmt.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            if let parsed = fmt.date(from: exp), parsed > now {
                return parsed
            }
        }
        return now.addingTimeInterval(defaultOSMCacheTTLSeconds)
    }
}

/// Backward-compatible alias for `MapTileConfig` references.
public typealias MapTileConfig = BasemapConfig

// MARK: - 4. Web Mercator Slippy Tile Math (Exact Alignment with `projectHeadingUp`)

public enum MercatorTileMath: Sendable {
    public static let earthCircumferenceM: Double = 40_075_016.68557849

    /// Ground meters per pixel at latitude `lat` and Web Mercator zoom `z` (256 px tiles).
    public static func metersPerPixel(latitude: Double, zoom: Int) -> Double {
        let clampedLat = min(max(latitude, -85.05112878), 85.05112878)
        let cosLat = cos(clampedLat * .pi / 180.0)
        return (earthCircumferenceM * cosLat) / (256.0 * pow(2.0, Double(zoom)))
    }

    /// Selects the closest integer Web Mercator zoom for a target `metersPerPx` clamped to `0...maxZoom`.
    public static func bestZoom(latitude: Double, targetMetersPerPx: Double, maxZoom: Int) -> Int {
        let clampedLat = min(max(latitude, -85.05112878), 85.05112878)
        let cosLat = max(0.05, cos(clampedLat * .pi / 180.0))
        let zRaw = log2((earthCircumferenceM * cosLat) / (256.0 * max(0.25, targetMetersPerPx)))
        return min(max(Int(zRaw.rounded()), 1), maxZoom)
    }

    /// Fractional slippy tile coordinates `(x, y)` for `(lat, lon)` at zoom `z`.
    public static func fractionalTile(latitude: Double, longitude: Double, zoom: Int) -> (x: Double, y: Double) {
        let clampedLat = min(max(latitude, -85.05112878), 85.05112878)
        let latRad = clampedLat * .pi / 180.0
        let n = pow(2.0, Double(zoom))
        let x = ((longitude + 180.0) / 360.0) * n
        let y = (1.0 - log(tan(latRad) + 1.0 / cos(latRad)) / .pi) * 0.5 * n
        return (x, y)
    }

    /// Geographic coordinate of the northwest corner of tile `(z, x, y)`.
    public static func tileTopLeftCoordinate(z: Int, x: Int, y: Int) -> MargCoordinate {
        let n = pow(2.0, Double(z))
        let lon = (Double(x) / n) * 360.0 - 180.0
        let latRad = atan(sinh(.pi * (1.0 - 2.0 * Double(y) / n)))
        return MargCoordinate(latitude: latRad * 180.0 / .pi, longitude: lon)
    }
}
