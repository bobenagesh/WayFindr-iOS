//
//  CellularTileFetcher.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Thread-safe raster tile fetcher & cache for CARTO (`dark_all`/`voyager`/`light_all`)
//  and OpenStreetMap (`tile.openstreetmap.org`) over cellular `NWConnection`.
//  - Disk cache in `Application Support/MapTiles/<cacheID>/<z>/<x>/<y>.tile`
//    with `isExcludedFromBackup = true` and sidecar `.meta.json` (`etag`, `lastModified`, `expiresAt`).
//  - Honors OSMF HTTP caching (`If-None-Match` / `If-Modified-Since` + `304 Not Modified`).
//  - Hard-enforces `allowsRoutePrefetch == false` for `.osmStandard` (CARTO-only prefetch).
//

import CoreGraphics
import Foundation
import UIKit

public struct TileCacheMetadata: Codable, Equatable, Sendable {
    public var etag: String?
    public var lastModified: String?
    public var expiresAt: Date

    public init(etag: String? = nil, lastModified: String? = nil, expiresAt: Date) {
        self.etag = etag
        self.lastModified = lastModified
        self.expiresAt = expiresAt
    }
}

public struct TileFetcherStats: Equatable, Sendable {
    public var memHit: Int = 0
    public var diskHit: Int = 0
    public var revalidated304: Int = 0
    public var miss: Int = 0
    public var ok: Int = 0
    public var fail: Int = 0
    public var active: Int = 0
    public var queued: Int = 0
    public var status: Int = 0
    public var lastErr: String = "none"
}

public final class CellularTileFetcher: @unchecked Sendable {
    private struct TileKey: Hashable, Sendable {
        let kind: DashBasemapKind
        let z: Int
        let x: Int
        let y: Int
    }

    private let httpClient: CellularHTTPClient
    private let lock = NSLock()
    private let cacheRootURL: URL
    private let maxMemTiles = 64
    private let maxConcurrentFetches = 4

    private var memCache: [TileKey: CGImage] = [:]
    private var memOrder: [TileKey] = []
    private var inFlightTasks: [TileKey: Task<Void, Never>] = [:]
    private var queuedKeys: [TileKey] = []
    private var stats = TileFetcherStats()

    public init(httpClient: CellularHTTPClient = CellularHTTPClient()) {
        self.httpClient = httpClient
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        var root = appSupport.appendingPathComponent("MapTiles", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var res = URLResourceValues()
        res.isExcludedFromBackup = true
        try? root.setResourceValues(res)
        self.cacheRootURL = root
    }

    /// Synchronous fast lookup for the 10 FPS CoreGraphics renderer; schedules an async cellular fetch on miss.
    public func tileImage(for kind: DashBasemapKind, z: Int, x: Int, y: Int) -> CGImage? {
        guard kind.isRasterTileProvider else { return nil }
        let clampedZ = min(max(z, 0), kind.maxZoom)
        let n = 1 << clampedZ
        let wrappedX = ((x % n) + n) % n
        guard y >= 0 && y < n else { return nil }

        let key = TileKey(kind: kind, z: clampedZ, x: wrappedX, y: y)

        lock.lock()
        if let img = memCache[key] {
            stats.memHit += 1
            lock.unlock()
            return img
        }
        lock.unlock()

        // Check disk cache (CARTO & OSM Standard both allow disk cache).
        if kind.policy.allowsDiskCache, let diskResult = readDiskTile(key: key) {
            let now = Date()
            let expired = kind.policy.respectsHTTPCacheMetadata && (diskResult.meta.expiresAt <= now)
            if let cg = UIImage(data: diskResult.data)?.cgImage {
                storeMemTile(cg, for: key)
                lock.lock()
                stats.diskHit += 1
                lock.unlock()
                if expired {
                    enqueueFetch(key: key, existingMeta: diskResult.meta)
                }
                return cg
            }
        }

        lock.lock()
        stats.miss += 1
        lock.unlock()
        enqueueFetch(key: key, existingMeta: nil)
        return nil
    }

    /// Route corridor prefetch — strictly CARTO ONLY (`allowsRoutePrefetch == true`).
    /// Hard no-op for `.osmStandard` and `.appleMapKit*`.
    public func prefetch(coordinates: [MargCoordinate], zoom: Int, kind: DashBasemapKind) {
        guard kind.policy.allowsRoutePrefetch else { return }
        let clampedZ = min(max(zoom, 0), kind.maxZoom)
        var seen = Set<TileKey>()
        for coord in coordinates.prefix(24) {
            let frac = MercatorTileMath.fractionalTile(latitude: coord.latitude, longitude: coord.longitude, zoom: clampedZ)
            let key = TileKey(kind: kind, z: clampedZ, x: Int(floor(frac.x)), y: Int(floor(frac.y)))
            if seen.insert(key).inserted {
                _ = tileImage(for: kind, z: key.z, x: key.x, y: key.y)
            }
        }
    }

    public func cancelAll() {
        lock.lock()
        let tasks = Array(inFlightTasks.values)
        inFlightTasks.removeAll()
        queuedKeys.removeAll()
        stats.active = 0
        stats.queued = 0
        lock.unlock()
        for t in tasks { t.cancel() }
    }

    public func snapshotStats() -> TileFetcherStats {
        lock.lock()
        var s = stats
        s.active = inFlightTasks.count
        s.queued = queuedKeys.count
        lock.unlock()
        return s
    }

    // MARK: - Queue & Cellular Fetch Execution

    private func enqueueFetch(key: TileKey, existingMeta: TileCacheMetadata?) {
        lock.lock()
        if inFlightTasks[key] != nil || queuedKeys.contains(key) {
            lock.unlock()
            return
        }
        if inFlightTasks.count >= maxConcurrentFetches {
            if queuedKeys.count < 32 {
                queuedKeys.append(key)
                stats.queued = queuedKeys.count
            }
            lock.unlock()
            return
        }
        startFetchLocked(key: key, existingMeta: existingMeta)
        lock.unlock()
    }

    private func startFetchLocked(key: TileKey, existingMeta: TileCacheMetadata?) {
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performFetch(key: key, existingMeta: existingMeta)
            self.onFetchFinished(key: key)
        }
        inFlightTasks[key] = task
        stats.active = inFlightTasks.count
    }

    private func onFetchFinished(key: TileKey) {
        lock.lock()
        inFlightTasks.removeValue(forKey: key)
        if !queuedKeys.isEmpty && inFlightTasks.count < maxConcurrentFetches {
            let next = queuedKeys.removeFirst()
            startFetchLocked(key: next, existingMeta: nil)
        }
        stats.active = inFlightTasks.count
        stats.queued = queuedKeys.count
        lock.unlock()
    }

    private func performFetch(key: TileKey, existingMeta: TileCacheMetadata?) async {
        guard let url = BasemapConfig.tileURL(for: key.kind, z: key.z, x: key.x, y: key.y) else {
            lock.lock()
            stats.fail += 1
            stats.lastErr = key.kind.isCARTO ? "missing_carto_key" : "bad_tile_url"
            lock.unlock()
            return
        }

        let ifNoneMatch = key.kind.policy.respectsHTTPCacheMetadata ? existingMeta?.etag : nil
        let ifModifiedSince = key.kind.policy.respectsHTTPCacheMetadata ? existingMeta?.lastModified : nil

        do {
            let resp = try await httpClient.get(
                url: url,
                userAgent: OSMConfig.userAgent,
                ifNoneMatch: ifNoneMatch,
                ifModifiedSince: ifModifiedSince,
                timeoutSeconds: 6.0
            )

            lock.lock()
            stats.status = resp.statusCode
            lock.unlock()

            if resp.statusCode == 304, key.kind.policy.respectsHTTPCacheMetadata {
                // Refresh expiry metadata without re-downloading tile body.
                let newExpiry = BasemapConfig.parseExpiry(
                    cacheControl: resp.headers["cache-control"],
                    expires: resp.headers["expires"]
                )
                let refreshed = TileCacheMetadata(
                    etag: resp.headers["etag"] ?? existingMeta?.etag,
                    lastModified: resp.headers["last-modified"] ?? existingMeta?.lastModified,
                    expiresAt: newExpiry
                )
                writeDiskMetadata(refreshed, key: key)
                lock.lock()
                stats.revalidated304 += 1
                stats.ok += 1
                stats.lastErr = "none"
                lock.unlock()
                return
            }

            guard (200...299).contains(resp.statusCode), !resp.body.isEmpty,
                  let cg = UIImage(data: resp.body)?.cgImage else {
                lock.lock()
                stats.fail += 1
                stats.lastErr = "http_\(resp.statusCode)"
                lock.unlock()
                BasemapConfig.logTileEvent(provider: key.kind, z: key.z, x: key.x, y: key.y, statusCode: resp.statusCode, errorTag: "http_\(resp.statusCode)")
                return
            }

            storeMemTile(cg, for: key)
            if key.kind.policy.allowsDiskCache {
                let expiry = BasemapConfig.parseExpiry(
                    cacheControl: resp.headers["cache-control"],
                    expires: resp.headers["expires"]
                )
                let meta = TileCacheMetadata(
                    etag: resp.headers["etag"],
                    lastModified: resp.headers["last-modified"],
                    expiresAt: expiry
                )
                writeDiskTile(data: resp.body, meta: meta, key: key)
            }

            lock.lock()
            stats.ok += 1
            stats.lastErr = "none"
            lock.unlock()
        } catch {
            let errTag = String(describing: error)
            lock.lock()
            stats.fail += 1
            stats.lastErr = errTag
            lock.unlock()
            BasemapConfig.logTileEvent(provider: key.kind, z: key.z, x: key.x, y: key.y, statusCode: nil, errorTag: errTag)
        }
    }

    // MARK: - Memory & Disk Cache Storage

    private func storeMemTile(_ image: CGImage, for key: TileKey) {
        lock.lock()
        if memCache[key] == nil {
            memOrder.append(key)
            if memOrder.count > maxMemTiles {
                let evict = memOrder.removeFirst()
                memCache.removeValue(forKey: evict)
            }
        }
        memCache[key] = image
        lock.unlock()
    }

    private func tilePaths(for key: TileKey) -> (tile: URL, meta: URL) {
        let dir = cacheRootURL
            .appendingPathComponent(key.kind.cacheID, isDirectory: true)
            .appendingPathComponent("\(key.z)", isDirectory: true)
            .appendingPathComponent("\(key.x)", isDirectory: true)
        return (
            dir.appendingPathComponent("\(key.y).tile"),
            dir.appendingPathComponent("\(key.y).meta.json")
        )
    }

    private func readDiskTile(key: TileKey) -> (data: Data, meta: TileCacheMetadata)? {
        let paths = tilePaths(for: key)
        guard let data = try? Data(contentsOf: paths.tile), !data.isEmpty else { return nil }
        let meta: TileCacheMetadata
        if let metaData = try? Data(contentsOf: paths.meta),
           let decoded = try? JSONDecoder().decode(TileCacheMetadata.self, from: metaData) {
            meta = decoded
        } else {
            meta = TileCacheMetadata(expiresAt: Date().addingTimeInterval(BasemapConfig.defaultOSMCacheTTLSeconds))
        }
        return (data, meta)
    }

    private func writeDiskTile(data: Data, meta: TileCacheMetadata, key: TileKey) {
        let paths = tilePaths(for: key)
        try? FileManager.default.createDirectory(at: paths.tile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: paths.tile, options: .atomic)
        writeDiskMetadata(meta, key: key)
    }

    private func writeDiskMetadata(_ meta: TileCacheMetadata, key: TileKey) {
        let paths = tilePaths(for: key)
        if let encoded = try? JSONEncoder().encode(meta) {
            try? encoded.write(to: paths.meta, options: .atomic)
        }
    }
}
