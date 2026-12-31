//
//  MapKitDashSnapshotProvider.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Native Apple MapKit (`MKMapSnapshotter`) basemap provider for the 526x300
//  Himalayan 450 Tripper Dash stream.
//  - RAM-only single active snapshot (NO disk cache, NO route prefetch).
//  - Dynamically sized square snapshot (~660x660 pt at scale 1.0) covering the
//    rotated 526x300 frame around the lowered rider anchor (263, 195).
//  - Never crops, masks, blurs, or hides Apple's baked-in corner watermark.
//  - Short timeout with clean fallback to the 100 m grid + offlineHint log on
//    offline `RE_*` Wi-Fi without a blank-Router manual IP.
//

import CoreGraphics
import CoreLocation
import Foundation
import MapKit
import UIKit

public struct MapKitSnapshotEntry: @unchecked Sendable {
    public let image: CGImage
    public let center: MargCoordinate
    public let metersPerPx: Double
    public let sidePx: CGFloat
    public let kind: DashBasemapKind
}

public struct MapKitCornerVisibility: Equatable, Sendable {
    public let headingDegrees: Double
    public let bottomLeftInRect: Bool
    public let bottomRightInRect: Bool
    public let bottomLeftInBezel: Bool
    public let bottomRightInBezel: Bool

    public var anyBottomCornerVisibleInBezel: Bool {
        bottomLeftInBezel || bottomRightInBezel
    }
}

public struct MapKitSnapshotStats: Equatable, Sendable {
    public var ok: Int = 0
    public var fail: Int = 0
    public var active: Int = 0
    public var lastErr: String = "none"
}

public final class MapKitDashSnapshotProvider: @unchecked Sendable {
    private let lock = NSLock()
    private let snapshotQueue = DispatchQueue(label: "com.marg.basemap.mapkit", qos: .utility)

    private var cachedEntry: MapKitSnapshotEntry?
    private var activeSnapshotter: MKMapSnapshotter?
    private var activeTimeoutTask: Task<Void, Never>?
    private var generationID: UInt64 = 0
    private var hasLoggedCornerVisibility: Bool = false
    private var stats = MapKitSnapshotStats()

    public init() {}

    // MARK: - Pure Geometry Helpers (Unit-Tested)

    /// Computes the minimum square snapshot side (rounded up to a clean multiple of 10 pt)
    /// so rotating around `anchor` covers all 4 corners of `canvasSize` at any heading.
    public static func minimumSnapshotSquareSide(
        canvasSize: CGSize = CGSize(width: 526, height: 300),
        anchor: CGPoint = CGPoint(x: 263, y: 195)
    ) -> CGFloat {
        let corners = [
            CGPoint(x: 0, y: 0),
            CGPoint(x: canvasSize.width, y: 0),
            CGPoint(x: 0, y: canvasSize.height),
            CGPoint(x: canvasSize.width, y: canvasSize.height)
        ]
        var maxRadius: CGFloat = 0
        for c in corners {
            let r = hypot(c.x - anchor.x, c.y - anchor.y)
            if r > maxRadius { maxRadius = r }
        }
        let rawSide = maxRadius * 2.0
        return ceil(rawSide / 10.0) * 10.0 // For (263,195) in 526x300: 2*327.4 = 654.8 -> 660 pt
    }

    /// Evaluates whether the rotated square snapshot's bottom-left & bottom-right corners
    /// (where Apple's baked-in attribution watermark sits) remain inside `canvasSize` and the
    /// round Himalayan 450 upper dome bezel (`center=(263, 263), radius=254`).
    public static func rotatedCornerVisibility(
        snapshotSide: CGFloat = 660,
        anchor: CGPoint = CGPoint(x: 263, y: 195),
        canvasSize: CGSize = CGSize(width: 526, height: 300),
        bezelCenter: CGPoint = CGPoint(x: 263, y: 263),
        bezelRadius: CGFloat = 254,
        headingDegrees: Double
    ) -> MapKitCornerVisibility {
        let half = snapshotSide / 2.0
        // Positive clockwise heading rotates the snapshot counter-clockwise on screen (-headingRad in UIKit coords).
        let rad = CGFloat(-headingDegrees * .pi / 180.0)
        let cosA = cos(rad)
        let sinA = sin(rad)

        func rotateLocal(_ dx: CGFloat, _ dy: CGFloat) -> CGPoint {
            CGPoint(
                x: anchor.x + dx * cosA - dy * sinA,
                y: anchor.y + dx * sinA + dy * cosA
            )
        }

        // Bottom-left and bottom-right corners (inset 12 px for logo centroid).
        let bl = rotateLocal(-half + 12, half - 12)
        let br = rotateLocal(half - 12, half - 12)
        let rect = CGRect(origin: .zero, size: canvasSize)

        func inBezel(_ p: CGPoint) -> Bool {
            rect.contains(p) && hypot(p.x - bezelCenter.x, p.y - bezelCenter.y) <= bezelRadius
        }

        return MapKitCornerVisibility(
            headingDegrees: headingDegrees,
            bottomLeftInRect: rect.contains(bl),
            bottomRightInRect: rect.contains(br),
            bottomLeftInBezel: inBezel(bl),
            bottomRightInBezel: inBezel(br)
        )
    }

    /// Returns true if the cached snapshot needs a refresh (>= 160 m displacement, >= 20% scale delta, or style change).
    public static func needsRefresh(
        cachedCenter: MargCoordinate?,
        cachedMetersPerPx: Double?,
        cachedKind: DashBasemapKind?,
        rider: MargCoordinate,
        metersPerPx: Double,
        kind: DashBasemapKind,
        displacementThresholdM: Double = 160.0
    ) -> Bool {
        guard let cCenter = cachedCenter, let cMpp = cachedMetersPerPx, let cKind = cachedKind else {
            return true
        }
        if cKind != kind { return true }
        if abs(metersPerPx - cMpp) / max(0.1, cMpp) >= 0.20 { return true }
        let cosLat = cos(rider.latitude * .pi / 180.0)
        let dy = (rider.latitude - cCenter.latitude) * 111_132.92
        let dx = (rider.longitude - cCenter.longitude) * 111_412.84 * cosLat
        return hypot(dx, dy) >= displacementThresholdM
    }

    // MARK: - Snapshot Access & Refresh

    public func currentSnapshot(
        for rider: MargCoordinate,
        metersPerPx: Double,
        kind: DashBasemapKind,
        canvasSize: CGSize = CGSize(width: 526, height: 300),
        anchor: CGPoint = CGPoint(x: 263, y: 195)
    ) -> MapKitSnapshotEntry? {
        guard kind.isMapKit else { return nil }

        lock.lock()
        let entry = cachedEntry
        let shouldLogCorners = !hasLoggedCornerVisibility
        if shouldLogCorners { hasLoggedCornerVisibility = true }
        let alreadyInFlight = (activeSnapshotter != nil)
        lock.unlock()

        if shouldLogCorners {
            let side = Self.minimumSnapshotSquareSide(canvasSize: canvasSize, anchor: anchor)
            let summary = [0.0, 45.0, 90.0, 180.0, 270.0].map { hdg -> String in
                let v = Self.rotatedCornerVisibility(snapshotSide: side, anchor: anchor, canvasSize: canvasSize, headingDegrees: hdg)
                return "\(Int(hdg))°=\(v.anyBottomCornerVisibleInBezel ? "in" : "off")"
            }.joined(separator: ",")
            DashAuditLogger.shared.log("MAP", "provider=mapkit side=\(Int(side))px cornerVisibility[\(summary)]")
        }

        let refreshNeeded = Self.needsRefresh(
            cachedCenter: entry?.center,
            cachedMetersPerPx: entry?.metersPerPx,
            cachedKind: entry?.kind,
            rider: rider,
            metersPerPx: metersPerPx,
            kind: kind
        )

        if refreshNeeded && !alreadyInFlight {
            requestSnapshot(center: rider, metersPerPx: metersPerPx, kind: kind, canvasSize: canvasSize, anchor: anchor)
        }

        return (entry?.kind == kind) ? entry : nil
    }

    public func cancelAll() {
        lock.lock()
        generationID &+= 1
        let snap = activeSnapshotter
        activeSnapshotter = nil
        activeTimeoutTask?.cancel()
        activeTimeoutTask = nil
        stats.active = 0
        lock.unlock()
        snap?.cancel()
    }

    public func snapshotStats() -> MapKitSnapshotStats {
        lock.lock()
        let s = stats
        lock.unlock()
        return s
    }

    private func requestSnapshot(
        center: MargCoordinate,
        metersPerPx: Double,
        kind: DashBasemapKind,
        canvasSize: CGSize,
        anchor: CGPoint
    ) {
        let side = Self.minimumSnapshotSquareSide(canvasSize: canvasSize, anchor: anchor)
        let spanMeters = Double(side) * max(0.5, metersPerPx)

        let options = MKMapSnapshotter.Options()
        options.preferredConfiguration = MKStandardMapConfiguration()
        options.traitCollection = UITraitCollection(
            userInterfaceStyle: (kind == .appleMapKitLight) ? .light : .dark
        )
        options.size = CGSize(width: side, height: side)
        options.scale = 1.0
        options.region = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: center.latitude, longitude: center.longitude),
            latitudinalMeters: spanMeters,
            longitudinalMeters: spanMeters
        )

        let snapshotter = MKMapSnapshotter(options: options)

        lock.lock()
        generationID &+= 1
        let myGen = generationID
        activeSnapshotter?.cancel()
        activeTimeoutTask?.cancel()
        activeSnapshotter = snapshotter
        stats.active = 1
        lock.unlock()

        // Short 4 s timeout so offline RE_* Wi-Fi without blank-Router manual IP drops cleanly to the 100 m grid.
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.handleCompletion(gen: myGen, image: nil, center: center, metersPerPx: metersPerPx, side: side, kind: kind, errorTag: "timeout_4s")
        }

        lock.lock()
        if generationID == myGen {
            activeTimeoutTask = timeoutTask
        } else {
            timeoutTask.cancel()
        }
        lock.unlock()

        snapshotter.start(with: snapshotQueue) { [weak self] snapshot, error in
            guard let self else { return }
            if let cg = snapshot?.image.cgImage {
                self.handleCompletion(gen: myGen, image: cg, center: center, metersPerPx: metersPerPx, side: side, kind: kind, errorTag: nil)
            } else {
                let tag = error?.localizedDescription ?? "empty_snapshot"
                self.handleCompletion(gen: myGen, image: nil, center: center, metersPerPx: metersPerPx, side: side, kind: kind, errorTag: tag)
            }
        }
    }

    private func handleCompletion(
        gen: UInt64,
        image: CGImage?,
        center: MargCoordinate,
        metersPerPx: Double,
        side: CGFloat,
        kind: DashBasemapKind,
        errorTag: String?
    ) {
        lock.lock()
        guard generationID == gen else {
            lock.unlock()
            return
        }
        let snap = activeSnapshotter
        activeSnapshotter = nil
        activeTimeoutTask?.cancel()
        activeTimeoutTask = nil
        stats.active = 0

        if let image {
            cachedEntry = MapKitSnapshotEntry(
                image: image,
                center: center,
                metersPerPx: metersPerPx,
                sidePx: side,
                kind: kind
            )
            stats.ok += 1
            stats.lastErr = "none"
            lock.unlock()
        } else {
            stats.fail += 1
            stats.lastErr = errorTag ?? "unknown"
            lock.unlock()
            snap?.cancel()
            DashAuditLogger.shared.log(
                "MAP",
                "provider=mapkit err=\(errorTag ?? "unknown") offlineHint=set_blank_router_manual_ip_or_use_carto_osm"
            )
        }
    }
}
