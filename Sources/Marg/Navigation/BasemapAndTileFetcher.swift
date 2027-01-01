//
//  BasemapAndTileFetcher.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  CARTO (`dark_all`, `voyager`, `light_all`) + `tile.openstreetmap.org` policy-safe
//  cellular raster tile fetcher, disk/memory cache, and heading-up CGContext drawer.
//

import CoreGraphics
import Foundation
import UIKit

public struct BasemapPolicy: Equatable, Sendable {
    public let cacheID: String
    public let usesCellularNWConnection: Bool
    public let allowsDiskCache: Bool
    public let allowsRoutePrefetch: Bool
    public let respectsHTTPCacheMetadata: Bool
    public let maxZoom: Int
    public let attributionText: String

    public init(
        cacheID: String,
        usesCellularNWConnection: Bool,
        allowsDiskCache: Bool,
        allowsRoutePrefetch: Bool,
        respectsHTTPCacheMetadata: Bool,
        maxZoom: Int,
        attributionText: String
    ) {
        self.cacheID = cacheID
        self.usesCellularNWConnection = usesCellularNWConnection
        self.allowsDiskCache = allowsDiskCache
        self.allowsRoutePrefetch = allowsRoutePrefetch
        self.respectsHTTPCacheMetadata = respectsHTTPCacheMetadata
        self.maxZoom = maxZoom
        self.attributionText = attributionText
    }
}

public enum DashBasemapKind: String, CaseIterable, Codable, Identifiable, Sendable {
    case cartoDark
    case cartoVoyager
    case cartoLight
    case osmStandard
    case appleMapKitDark
    case appleMapKitLight

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .cartoDark: return "CARTO Dark"
        case .cartoVoyager: return "CARTO Voyager"
        case .cartoLight: return "CARTO Light"
        case .osmStandard: return "OpenStreetMap"
        case .appleMapKitDark: return "Apple MapKit Dark"
        case .appleMapKitLight: return "Apple MapKit Light"
        }
    }

    public var displayTitle: String { displayName }

    public var cartoStyle: String? {
        switch self {
        case .cartoDark: return "dark_all"
        case .cartoVoyager: return "voyager"
        case .cartoLight: return "light_all"
        default: return nil
        }
    }

    public var isMapKit: Bool {
        self == .appleMapKitDark || self == .appleMapKitLight
    }

    public var isRasterTileProvider: Bool { !isMapKit }

    /// Safely decodes a persisted `UserDefaults` rawValue, migrating legacy `"google"` / `"google_maps"`
    /// or unknown values to `.cartoDark` (or `.osmStandard` if CARTO key is absent) without returning nil.
    public static func fromStoredRawValue(
        _ raw: String?,
        hasCartoKey: Bool = (MapTileConfig.cartoAPIKey != nil)
    ) -> DashBasemapKind {
        if let raw, let parsed = DashBasemapKind(rawValue: raw) {
            return parsed
        }
        return hasCartoKey ? .cartoDark : .osmStandard
    }

    /// Resolves the effective render basemap for the current app lifecycle state WITHOUT mutating
    /// the user's saved `UserDefaults` preference.
    /// When backgrounded on Apple MapKit, automatically switches to the matching CARTO style
    /// (`mapkit_dark` -> `carto_dark_all`, `mapkit_light` -> `carto_light_all`), or `osm_standard` if unkeyed.
    public static func resolveEffectiveBasemap(
        selected: DashBasemapKind,
        isBackgrounded: Bool,
        hasCartoKey: Bool = (MapTileConfig.cartoAPIKey != nil)
    ) -> DashBasemapKind {
        guard isBackgrounded else { return selected }
        switch selected {
        case .appleMapKitDark:
            return hasCartoKey ? .cartoDark : .osmStandard
        case .appleMapKitLight:
            return hasCartoKey ? .cartoLight : .osmStandard
        default:
            return selected
        }
    }

    public var policy: BasemapPolicy {
        switch self {
        case .cartoDark:
            return BasemapPolicy(
                cacheID: "carto_dark_all",
                usesCellularNWConnection: true,
                allowsDiskCache: true,
                allowsRoutePrefetch: true,
                respectsHTTPCacheMetadata: false,
                maxZoom: 20,
                attributionText: "© OpenStreetMap contributors, © CARTO"
            )
        case .cartoVoyager:
            return BasemapPolicy(
                cacheID: "carto_voyager",
                usesCellularNWConnection: true,
                allowsDiskCache: true,
                allowsRoutePrefetch: true,
                respectsHTTPCacheMetadata: false,
                maxZoom: 20,
                attributionText: "© OpenStreetMap contributors, © CARTO"
            )
        case .cartoLight:
            return BasemapPolicy(
                cacheID: "carto_light_all",
                usesCellularNWConnection: true,
                allowsDiskCache: true,
                allowsRoutePrefetch: true,
                respectsHTTPCacheMetadata: false,
                maxZoom: 20,
                attributionText: "© OpenStreetMap contributors, © CARTO"
            )
        case .osmStandard:
            return BasemapPolicy(
                cacheID: "osm_standard",
                usesCellularNWConnection: true,
                allowsDiskCache: true,
                allowsRoutePrefetch: false,
                respectsHTTPCacheMetadata: true,
                maxZoom: 19,
                attributionText: "© OpenStreetMap contributors"
            )
        case .appleMapKitDark:
            return BasemapPolicy(
                cacheID: "mapkit_dark",
                usesCellularNWConnection: false,
                allowsDiskCache: false,
                allowsRoutePrefetch: false,
                respectsHTTPCacheMetadata: false,
                maxZoom: 19,
                attributionText: "Apple Maps"
            )
        case .appleMapKitLight:
            return BasemapPolicy(
                cacheID: "mapkit_light",
                usesCellularNWConnection: false,
                allowsDiskCache: false,
                allowsRoutePrefetch: false,
                respectsHTTPCacheMetadata: false,
                maxZoom: 19,
                attributionText: "Apple Maps"
            )
        }
    }
}

public enum MapTileConfig: Sendable {
    public static var cartoAPIKey: String? {
        sanitizedKey(Bundle.main.object(forInfoDictionaryKey: "MAP_TILE_API_KEY") as? String)
    }

    public static func sanitizedKey(_ raw: String?) -> String? {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty, !trimmed.contains("$"), !trimmed.contains("(") else { return nil }
        return trimmed
    }

    public static func tileURL(for kind: DashBasemapKind, z: Int, x: Int, y: Int, apiKeyOverride: String? = nil) -> URL? {
        guard (0...kind.policy.maxZoom).contains(z) else { return nil }
        if let style = kind.cartoStyle {
            guard let key = sanitizedKey(apiKeyOverride ?? cartoAPIKey) else { return nil }
            let encodedKey = key.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? key
            return URL(string: "https://basemaps.cartocdn.com/rastertiles/\(style)/\(z)/\(x)/\(y).png?key=\(encodedKey)")
        }
        if kind == .osmStandard {
            return URL(string: "https://tile.openstreetmap.org/\(z)/\(x)/\(y).png")
        }
        return nil
    }
}

public enum OSMConfig: Sendable {
    /// Derived from `git remote get-url origin` (normalized https://github.com/<owner>/<repo>, no .git, no email).
    public static let publicRepoURL = "https://github.com/bobenagesh/WayFindr-iOS"

    public static let userAgent = "Saarathi/1.0 (iOS; com.saarathi.cockpit; +\(publicRepoURL))"
}

public struct TileKey: Hashable, Sendable {
    public let kind: DashBasemapKind
    public let z: Int
    public let x: Int
    public let y: Int

    public init(kind: DashBasemapKind, z: Int, x: Int, y: Int) {
        self.kind = kind
        self.z = z
        self.x = x
        self.y = y
    }
}

public struct TileCacheMetadata: Codable, Equatable, Sendable {
    public var etag: String?
    public var lastModified: String?
    public var expiresAt: Date
    public var noStore: Bool

    public static let defaultFallbackTTL: TimeInterval = 7 * 86_400

    public init(etag: String?, lastModified: String?, expiresAt: Date, noStore: Bool) {
        self.etag = etag
        self.lastModified = lastModified
        self.expiresAt = expiresAt
        self.noStore = noStore
    }

    public static func parse(headers: [String: String], now: Date = Date()) -> TileCacheMetadata {
        let cc = (headers["cache-control"] ?? "").lowercased()
        let noStore = cc.contains("no-store")

        var expiresAt: Date?
        if let maxAgePart = cc.split(separator: ",")
            .map({ $0.trimmingCharacters(in: .whitespaces) })
            .first(where: { $0.hasPrefix("max-age=") }),
           let seconds = TimeInterval(maxAgePart.dropFirst("max-age=".count)),
           seconds >= 0 {
            expiresAt = now.addingTimeInterval(seconds)
        } else if let expiresHeader = headers["expires"], let parsed = parseHTTPDate(expiresHeader) {
            expiresAt = parsed
        }

        return TileCacheMetadata(
            etag: headers["etag"],
            lastModified: headers["last-modified"],
            expiresAt: expiresAt ?? now.addingTimeInterval(defaultFallbackTTL),
            noStore: noStore
        )
    }

    public static func parseHTTPDate(_ value: String) -> Date? {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        for pattern in [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy"
        ] {
            fmt.dateFormat = pattern
            if let date = fmt.date(from: value) { return date }
        }
        return nil
    }
}

public final class CellularTileFetcher: @unchecked Sendable {
    private let httpClient: CellularHTTPClient
    private let queue = DispatchQueue(label: "com.saarathi.tiles.fetcher", qos: .utility)
    private let memoryCache = NSCache<NSString, UIImage>()
    private let diskCacheURL: URL
    private let maxConcurrent: Int
    private let requestTimeout: TimeInterval
    private let failureCooldown: TimeInterval
    private let logHandler: @Sendable (String) -> Void

    // Queue-isolated state
    private var sessionGeneration: UInt64 = 0
    private var activeKind: DashBasemapKind = .cartoDark
    private var inFlight: [TileKey: [(UIImage?) -> Void]] = [:]
    private var pendingQueue: [TileKey] = []
    private var activeRequests: [TileKey: CellularHTTPRequest] = [:]
    private var staleRevalidationImages: [TileKey: UIImage] = [:]
    private var failedUntil: [TileKey: Date] = [:]
    private var didLogUnconfiguredURL = false

    // Lock-protected counter batched per frame so 25 tiles x 10 fps avoids 250 GCD dispatches/sec
    private let memHitLock = NSLock()
    private var pendingMemHits = 0

    // 1 Hz metrics (queue-isolated)
    private var memHits = 0
    private var diskHits = 0
    private var revalidated304 = 0
    private var cacheMisses = 0
    private var fetchOK = 0
    private var fetchFail = 0
    private var lastAttemptStatus = 0
    private var lastError = "none"
    private var lastDrawn = 0
    private var lastLogAt = Date.distantPast

    public init(
        httpClient: CellularHTTPClient = .shared,
        cacheDirectory: URL? = nil,
        maxConcurrent: Int = 4,
        requestTimeout: TimeInterval = 8.0,
        failureCooldown: TimeInterval = 15.0,
        logHandler: @escaping @Sendable (String) -> Void = { DashAuditLogger.shared.log("MAP", $0) }
    ) {
        self.httpClient = httpClient
        let fm = FileManager.default
        let dir: URL
        if let cacheDirectory {
            dir = cacheDirectory
        } else {
            var base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
                .appendingPathComponent("MapTiles", isDirectory: true)
                ?? fm.temporaryDirectory.appendingPathComponent("MapTiles", isDirectory: true)
            try? fm.createDirectory(at: base, withIntermediateDirectories: true)
            var rv = URLResourceValues()
            rv.isExcludedFromBackup = true
            try? base.setResourceValues(rv)
            dir = base
        }
        self.diskCacheURL = dir
        self.maxConcurrent = max(1, maxConcurrent)
        self.requestTimeout = requestTimeout
        self.failureCooldown = failureCooldown
        self.logHandler = logHandler

        memoryCache.countLimit = 400
        memoryCache.totalCostLimit = 32 * 1024 * 1024
        try? fm.createDirectory(at: diskCacheURL, withIntermediateDirectories: true)
    }

    public var currentGeneration: UInt64 {
        queue.sync { sessionGeneration }
    }

    public func setActiveKind(_ kind: DashBasemapKind) {
        queue.async { [weak self] in
            guard let self, self.activeKind != kind else { return }
            self.activeKind = kind
            self.didLogUnconfiguredURL = false
            self.memHitLock.lock()
            self.pendingMemHits = 0
            self.memHitLock.unlock()
            self.memHits = 0
            self.diskHits = 0
            self.revalidated304 = 0
            self.cacheMisses = 0
            self.fetchOK = 0
            self.fetchFail = 0
            self.lastAttemptStatus = 0
            self.lastError = "none"
            self.lastDrawn = 0
            self.cancelAllLocked()
        }
    }

    /// Non-blocking lookup for the 526x300 render loop.
    public func tileForRendering(_ key: TileKey) -> UIImage? {
        guard key.kind.policy.usesCellularNWConnection else { return nil }
        let cacheKey = Self.cacheKeyString(key)
        if let hit = memoryCache.object(forKey: cacheKey) {
            memHitLock.lock()
            pendingMemHits += 1
            memHitLock.unlock()
            return hit
        }
        let gen = currentGeneration
        requestTile(for: key, expectedGeneration: gen, completion: nil)
        return nil
    }

    public func requestTile(for key: TileKey, expectedGeneration: UInt64? = nil, completion: (@Sendable (UIImage?) -> Void)?) {
        guard key.kind.policy.usesCellularNWConnection else {
            completion?(nil)
            return
        }
        if key.kind.cartoStyle != nil, MapTileConfig.cartoAPIKey == nil {
            queue.async { [weak self] in
                guard let self, !self.didLogUnconfiguredURL else { return }
                self.didLogUnconfiguredURL = true
                self.logHandler("provider=\(key.kind.policy.cacheID) mode=cellular status=0 lastErr=unconfigured_tile_url")
            }
            completion?(nil)
            return
        }

        queue.async { [weak self] in
            guard let self else {
                completion?(nil)
                return
            }
            if let expectedGeneration, expectedGeneration != self.sessionGeneration {
                completion?(nil)
                return
            }

            let cacheKey = Self.cacheKeyString(key)
            if let hit = self.memoryCache.object(forKey: cacheKey) {
                self.memHits += 1
                self.maybeLogSummaryLocked()
                completion?(hit)
                return
            }

            if let retryAt = self.failedUntil[key], retryAt > Date() {
                completion?(nil)
                return
            }

            if self.inFlight[key] != nil {
                if let completion {
                    self.inFlight[key]?.append(completion)
                }
                return
            }

            self.inFlight[key] = completion.map { [$0] } ?? []

            if key.kind.policy.allowsDiskCache,
               let loaded = self.loadFromDisk(key) {
                let expired = key.kind.policy.respectsHTTPCacheMetadata
                    && (loaded.metadata?.expiresAt ?? Date.distantPast) <= Date()
                if !expired {
                    self.storeInMemory(loaded.image, for: key)
                    self.diskHits += 1
                    self.maybeLogSummaryLocked()
                    self.resolveWaitersLocked(for: key, image: loaded.image)
                    return
                }
                // Keep stale tile ready for conditional 304 Not Modified refresh
                self.staleRevalidationImages[key] = loaded.image
                self.storeInMemory(loaded.image, for: key)
            }

            self.cacheMisses += 1
            self.pendingQueue.append(key)
            self.pumpQueueLocked()
        }
    }

    /// Strict policy gate: prefetches ONLY for basemaps where `allowsRoutePrefetch == true` (CARTO).
    public func prefetch(_ keys: [TileKey]) {
        for key in keys {
            guard key.kind.policy.allowsRoutePrefetch else { continue }
            requestTile(for: key, completion: nil)
        }
    }

    public func prefetchRouteCoordinates(_ coordinates: [MargCoordinate], targetMetersPerPx: Double, kind: DashBasemapKind) {
        guard kind.policy.allowsRoutePrefetch, !coordinates.isEmpty, targetMetersPerPx > 0 else { return }
        let sampleLat = max(-85.0511, min(85.0511, coordinates[0].latitude))
        let rawZoom = log2((156_543.03392 * cos(sampleLat * .pi / 180.0)) / targetMetersPerPx)
        let zoom = max(0, min(kind.policy.maxZoom, Int(round(rawZoom))))
        let n = pow(2.0, Double(zoom))
        var seen = Set<TileKey>()
        var keys: [TileKey] = []
        for c in coordinates.prefix(24) {
            let latRad = max(-85.0511, min(85.0511, c.latitude)) * .pi / 180.0
            let tx = Int(floor(((c.longitude + 180.0) / 360.0) * n))
            let ty = Int(floor((1.0 - log(tan(latRad) + 1.0 / cos(latRad)) / .pi) * 0.5 * n))
            let k = TileKey(kind: kind, z: zoom, x: tx, y: ty)
            if seen.insert(k).inserted { keys.append(k) }
        }
        prefetch(keys)
    }

    public func cancelAll() {
        queue.sync {
            self.cancelAllLocked()
        }
    }

    /// Draws heading-up tiles into an already top-left flipped 526x300 CGContext.
    /// Does NOT flip the CGContext again.
    @discardableResult
    public func drawTilesHeadingUp(
        in context: CGContext,
        kind: DashBasemapKind,
        centerLat: Double,
        centerLon: Double,
        headingDeg: Double,
        targetMetersPerPx: Double,
        canvasSize: CGSize,
        anchor: CGPoint
    ) -> Int {
        guard kind.policy.usesCellularNWConnection, targetMetersPerPx > 0 else { return 0 }

        let clampedLat = max(-85.0511, min(85.0511, centerLat))
        let latRad = clampedLat * .pi / 180.0
        let rawZoom = log2((156_543.03392 * cos(latRad)) / targetMetersPerPx)
        let zoom = max(0, min(kind.policy.maxZoom, Int(round(rawZoom))))

        let tileMetersPerPx = (156_543.03392 * cos(latRad)) / pow(2.0, Double(zoom))
        let drawScale = tileMetersPerPx / targetMetersPerPx
        let worldTiles = Int(pow(2.0, Double(zoom)))
        let worldSizePx = Double(worldTiles) * 256.0

        let centerWorldX = (centerLon + 180.0) / 360.0 * worldSizePx
        let centerWorldY = (1.0 - log(tan(latRad) + 1.0 / cos(latRad)) / .pi) / 2.0 * worldSizePx

        // Corner-covering radius around anchor so rotated diagonals show no gaps
        let corners = [
            CGPoint(x: 0, y: 0),
            CGPoint(x: canvasSize.width, y: 0),
            CGPoint(x: 0, y: canvasSize.height),
            CGPoint(x: canvasSize.width, y: canvasSize.height)
        ]
        let maxRadiusPt = corners.map { hypot($0.x - anchor.x, $0.y - anchor.y) }.max() ?? 340
        let radiusWorldPx = Double(maxRadiusPt) / drawScale

        let minTX = Int(floor((centerWorldX - radiusWorldPx) / 256.0))
        let maxTX = Int(floor((centerWorldX + radiusWorldPx) / 256.0))
        let minTY = max(0, Int(floor((centerWorldY - radiusWorldPx) / 256.0)))
        let maxTY = min(worldTiles - 1, Int(floor((centerWorldY + radiusWorldPx) / 256.0)))

        context.saveGState()
        context.clip(to: CGRect(origin: .zero, size: canvasSize))
        context.translateBy(x: anchor.x, y: anchor.y)
        context.rotate(by: CGFloat(-headingDeg * .pi / 180.0))

        var drawn = 0
        UIGraphicsPushContext(context)
        for ty in minTY...maxTY {
            for rawTX in minTX...maxTX {
                let tx = ((rawTX % worldTiles) + worldTiles) % worldTiles
                let rect = CGRect(
                    x: (Double(rawTX) * 256.0 - centerWorldX) * drawScale,
                    y: (Double(ty) * 256.0 - centerWorldY) * drawScale,
                    width: 256.0 * drawScale,
                    height: 256.0 * drawScale
                )
                let key = TileKey(kind: kind, z: zoom, x: tx, y: ty)
                if let image = tileForRendering(key) {
                    image.draw(in: rect)
                    drawn += 1
                }
            }
        }
        UIGraphicsPopContext()
        context.restoreGState()

        let frameHits: Int
        memHitLock.lock()
        frameHits = pendingMemHits
        pendingMemHits = 0
        memHitLock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            self.memHits += frameHits
            self.lastDrawn = drawn
            self.maybeLogSummaryLocked()
        }
        return drawn
    }

    // MARK: - Queue & Network (queue-isolated)

    private func cancelAllLocked() {
        sessionGeneration &+= 1
        let active = activeRequests
        activeRequests.removeAll()
        pendingQueue.removeAll()
        staleRevalidationImages.removeAll()
        active.values.forEach { $0.cancel() }

        let waiters = inFlight
        inFlight.removeAll()
        for list in waiters.values {
            list.forEach { $0(nil) }
        }
    }

    private func pumpQueueLocked() {
        while activeRequests.count < maxConcurrent, !pendingQueue.isEmpty {
            // LIFO (newest-first) prioritizes tiles for the current view after fast turns/zooms
            let key = pendingQueue.removeLast()
            guard inFlight[key] != nil else { continue }
            guard let url = MapTileConfig.tileURL(for: key.kind, z: key.z, x: key.x, y: key.y) else {
                recordFailureLocked(for: key, status: 0, error: "invalid_or_missing_url")
                continue
            }

            var headers: [String: String] = [
                "Accept": "image/png,image/*;q=0.8"
            ]
            if key.kind == .osmStandard {
                // Distinct email-free User-Agent, no Referer, no no-cache headers
                headers["User-Agent"] = OSMConfig.userAgent
            } else {
                headers["User-Agent"] = "Saarathi/1.0 (iOS; com.saarathi.cockpit)"
            }
            if key.kind.policy.respectsHTTPCacheMetadata,
               let meta = loadMetadata(for: key) {
                if let etag = meta.etag, !etag.isEmpty {
                    headers["If-None-Match"] = etag
                }
                if let lm = meta.lastModified, !lm.isEmpty {
                    headers["If-Modified-Since"] = lm
                }
            }

            let gen = sessionGeneration
            let req = httpClient.perform(url: url, method: "GET", headers: headers, timeout: requestTimeout) { [weak self] result in
                guard let self else { return }
                self.queue.async {
                    guard gen == self.sessionGeneration else { return }
                    guard self.activeRequests.removeValue(forKey: key) != nil else { return }
                    self.handleResultLocked(result, for: key)
                    self.pumpQueueLocked()
                }
            }
            activeRequests[key] = req
        }
    }

    private func handleResultLocked(_ result: Result<CellularHTTPResponse, CellularHTTPError>, for key: TileKey) {
        switch result {
        case .success(let response):
            lastAttemptStatus = response.statusCode
            if response.statusCode == 304,
               key.kind.policy.respectsHTTPCacheMetadata,
               let existing = staleRevalidationImages.removeValue(forKey: key) {
                let updatedMeta = TileCacheMetadata.parse(headers: response.headers)
                saveMetadata(updatedMeta, for: key)
                revalidated304 += 1
                lastError = "none"
                failedUntil.removeValue(forKey: key)
                maybeLogSummaryLocked()
                resolveWaitersLocked(for: key, image: existing)
                return
            }

            guard response.statusCode == 200 else {
                staleRevalidationImages.removeValue(forKey: key)
                recordFailureLocked(for: key, status: response.statusCode, error: "http_\(response.statusCode)")
                return
            }

            guard let raw = UIImage(data: response.body), raw.size.width > 0 else {
                staleRevalidationImages.removeValue(forKey: key)
                recordFailureLocked(for: key, status: response.statusCode, error: "invalid_image")
                return
            }

            let decoded = raw.preparingForDisplay() ?? raw
            storeInMemory(decoded, for: key)
            if key.kind.policy.allowsDiskCache {
                let meta = TileCacheMetadata.parse(headers: response.headers)
                if !meta.noStore {
                    saveToDisk(response.body, metadata: meta, for: key)
                }
            }
            staleRevalidationImages.removeValue(forKey: key)
            failedUntil.removeValue(forKey: key)
            fetchOK += 1
            lastError = "none"
            maybeLogSummaryLocked()
            resolveWaitersLocked(for: key, image: decoded)

        case .failure(let error):
            staleRevalidationImages.removeValue(forKey: key)
            // Always record status=0 on transport errors (never reuse prior tile's HTTP status)
            recordFailureLocked(for: key, status: 0, error: error.localizedDescription)
        }
    }

    private func recordFailureLocked(for key: TileKey, status: Int, error: String) {
        lastAttemptStatus = status
        lastError = error
        fetchFail += 1
        failedUntil[key] = Date().addingTimeInterval(failureCooldown)
        maybeLogSummaryLocked()
        resolveWaitersLocked(for: key, image: nil)
    }

    private func resolveWaitersLocked(for key: TileKey, image: UIImage?) {
        let callbacks = inFlight.removeValue(forKey: key) ?? []
        callbacks.forEach { $0(image) }
    }

    private func maybeLogSummaryLocked() {
        let now = Date()
        guard now.timeIntervalSince(lastLogAt) >= 1.0 else { return }
        lastLogAt = now
        let line = "provider=\(activeKind.policy.cacheID) mode=cellular memHit=\(memHits) diskHit=\(diskHits) revalidated304=\(revalidated304) miss=\(cacheMisses) ok=\(fetchOK) fail=\(fetchFail) active=\(activeRequests.count) queued=\(pendingQueue.count) status=\(lastAttemptStatus) lastErr=\(lastError) drawn=\(lastDrawn)"
        logHandler(line)
    }

    // MARK: - Memory & Disk Helpers

    private func storeInMemory(_ image: UIImage, for key: TileKey) {
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
        memoryCache.setObject(image, forKey: Self.cacheKeyString(key), cost: cost)
    }

    private func loadFromDisk(_ key: TileKey) -> (image: UIImage, metadata: TileCacheMetadata?)? {
        let url = tileFileURL(for: key)
        guard let data = try? Data(contentsOf: url),
              let raw = UIImage(data: data),
              raw.size.width > 0 else {
            return nil
        }
        return (raw.preparingForDisplay() ?? raw, loadMetadata(for: key))
    }

    private func loadMetadata(for key: TileKey) -> TileCacheMetadata? {
        guard let data = try? Data(contentsOf: metadataFileURL(for: key)) else { return nil }
        return try? JSONDecoder().decode(TileCacheMetadata.self, from: data)
    }

    private func saveToDisk(_ data: Data, metadata: TileCacheMetadata, for key: TileKey) {
        let url = tileFileURL(for: key)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        saveMetadata(metadata, for: key)
    }

    private func saveMetadata(_ metadata: TileCacheMetadata, for key: TileKey) {
        let url = metadataFileURL(for: key)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let encoded = try? JSONEncoder().encode(metadata) {
            try? encoded.write(to: url, options: .atomic)
        }
    }

    private func tileFileURL(for key: TileKey) -> URL {
        diskCacheURL
            .appendingPathComponent(key.kind.policy.cacheID, isDirectory: true)
            .appendingPathComponent("\(key.z)", isDirectory: true)
            .appendingPathComponent("\(key.x)", isDirectory: true)
            .appendingPathComponent("\(key.y).tile")
    }

    private func metadataFileURL(for key: TileKey) -> URL {
        diskCacheURL
            .appendingPathComponent(key.kind.policy.cacheID, isDirectory: true)
            .appendingPathComponent("\(key.z)", isDirectory: true)
            .appendingPathComponent("\(key.x)", isDirectory: true)
            .appendingPathComponent("\(key.y).meta.json")
    }

    private static func cacheKeyString(_ key: TileKey) -> NSString {
        "\(key.kind.policy.cacheID)_\(key.z)_\(key.x)_\(key.y)" as NSString
    }
}
