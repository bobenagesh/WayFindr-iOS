//
//  MapKitDashSnapshotProvider.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  RAM-only native Apple MapKit snapshot layer for the 526x300 dash canvas.
//  Uses system networking (no NWConnection cellular pinning) and zero disk persistence / prefetch.
//

import CoreGraphics
import CoreLocation
import Foundation
import MapKit
import UIKit

public struct SnapshotCornerVisibility: Equatable, Sendable {
    public let headingDeg: Double
    public let cornersInCanvas: Int
    public let cornersInEstimatedBezel: Int

    public init(headingDeg: Double, cornersInCanvas: Int, cornersInEstimatedBezel: Int) {
        self.headingDeg = headingDeg
        self.cornersInCanvas = cornersInCanvas
        self.cornersInEstimatedBezel = cornersInEstimatedBezel
    }
}

public final class MapKitDashSnapshotProvider: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.saarathi.mapkit.snapshot", qos: .userInitiated)
    private let refreshDistanceMeters: CLLocationDistance
    private let timeoutSeconds: TimeInterval
    private let logHandler: @Sendable (String) -> Void

    private var activeSnapshotter: MKMapSnapshotter?
    private var timeoutWork: DispatchWorkItem?
    private var generationID: UInt64 = 0

    // RAM-only temporary cache (no disk write, no prefetch)
    private var cachedImage: UIImage?
    private var cachedCenter: CLLocationCoordinate2D?
    private var cachedMetersPerPx: Double = 0
    private var cachedIsDark: Bool = true
    private var lastError: String = "none"
    private var lastLogAt = Date.distantPast
    private var didLogCornerVisibility = false

    public init(
        refreshDistanceMeters: CLLocationDistance = 180,
        timeoutSeconds: TimeInterval = 6.0,
        logHandler: @escaping @Sendable (String) -> Void = { DashAuditLogger.shared.log("MAP", $0) }
    ) {
        self.refreshDistanceMeters = refreshDistanceMeters
        self.timeoutSeconds = timeoutSeconds
        self.logHandler = logHandler
    }

    /// Minimum square snapshot size covering every corner of `canvasSize` rotated around `anchor`.
    /// For 526x300 and anchor (263, 195), returns ~660 pt.
    public static func requiredSquareSizePt(canvasSize: CGSize, anchor: CGPoint) -> CGFloat {
        let corners = [
            CGPoint(x: 0, y: 0),
            CGPoint(x: canvasSize.width, y: 0),
            CGPoint(x: 0, y: canvasSize.height),
            CGPoint(x: canvasSize.width, y: canvasSize.height)
        ]
        let maxDist = corners.map { hypot($0.x - anchor.x, $0.y - anchor.y) }.max() ?? 330
        let raw = ceil(maxDist * 2.0) + 4.0
        return raw.truncatingRemainder(dividingBy: 2.0) == 0 ? raw : raw + 1.0
    }

    /// Geometry check showing whether rotated snapshot corners stay inside the 526x300 canvas / estimated round bezel.
    public static func cornerVisibilityReport(
        squareSizePt: CGFloat,
        canvasSize: CGSize,
        anchor: CGPoint,
        headings: [Double] = [0, 45, 90, 180, 270],
        estimatedBezelCenter: CGPoint = CGPoint(x: 263, y: 235),
        estimatedBezelRadius: CGFloat = 263
    ) -> [SnapshotCornerVisibility] {
        let half = squareSizePt / 2.0
        let rect = CGRect(origin: .zero, size: canvasSize)
        let localCorners = [
            CGPoint(x: -half, y: -half),
            CGPoint(x: half, y: -half),
            CGPoint(x: -half, y: half),
            CGPoint(x: half, y: half)
        ]

        return headings.map { deg in
            let rad = CGFloat(-deg * .pi / 180.0)
            let cosA = cos(rad)
            let sinA = sin(rad)
            var inCanvas = 0
            var inBezel = 0

            for pt in localCorners {
                let rx = anchor.x + pt.x * cosA - pt.y * sinA
                let ry = anchor.y + pt.x * sinA + pt.y * cosA
                if rect.contains(CGPoint(x: rx, y: ry)) { inCanvas += 1 }
                if hypot(rx - estimatedBezelCenter.x, ry - estimatedBezelCenter.y) <= estimatedBezelRadius {
                    inBezel += 1
                }
            }
            return SnapshotCornerVisibility(headingDeg: deg, cornersInCanvas: inCanvas, cornersInEstimatedBezel: inBezel)
        }
    }

    public func cancelAll() {
        queue.async { [weak self] in
            self?.cancelLocked()
            self?.cachedImage = nil
            self?.cachedCenter = nil
            self?.cachedMetersPerPx = 0
        }
    }

    /// Draws the cached RAM-only MapKit square rotated heading-up around `anchor` (inside top-left flipped CGContext).
    /// Returns true if a snapshot image was drawn; false falls back cleanly to the 100 m grid.
    @discardableResult
    public func drawSnapshotHeadingUp(
        in context: CGContext,
        riderCoordinate: CLLocationCoordinate2D,
        headingDeg: Double,
        targetMetersPerPx: Double,
        isDark: Bool,
        canvasSize: CGSize,
        anchor: CGPoint
    ) -> Bool {
        let squarePt = Self.requiredSquareSizePt(canvasSize: canvasSize, anchor: anchor)
        var snapshotToDraw: (image: UIImage, center: CLLocationCoordinate2D, metersPerPx: Double)?
        var shouldRefresh = false
        var shouldLogCorners = false

        queue.sync {
            if !didLogCornerVisibility {
                didLogCornerVisibility = true
                shouldLogCorners = true
            }
            if let img = cachedImage, let center = cachedCenter, cachedMetersPerPx > 0 {
                snapshotToDraw = (img, center, cachedMetersPerPx)
                let moved = CLLocation(latitude: center.latitude, longitude: center.longitude)
                    .distance(from: CLLocation(latitude: riderCoordinate.latitude, longitude: riderCoordinate.longitude))
                let zoomDelta = abs(targetMetersPerPx - cachedMetersPerPx) / cachedMetersPerPx
                shouldRefresh = (moved >= refreshDistanceMeters) || (zoomDelta > 0.15) || (cachedIsDark != isDark)
            } else {
                shouldRefresh = true
            }
        }

        if shouldLogCorners {
            let report = Self.cornerVisibilityReport(squareSizePt: squarePt, canvasSize: canvasSize, anchor: anchor)
                .map { "\(Int($0.headingDeg))d:canvas=\($0.cornersInCanvas)/4,bezel=\($0.cornersInEstimatedBezel)/4" }
                .joined(separator: " ")
            logHandler("provider=mapkit_\(isDark ? "dark" : "light") squarePt=\(Int(squarePt)) cornerVisibility=[\(report)]")
        }

        if shouldRefresh {
            requestSnapshot(center: riderCoordinate, targetMetersPerPx: targetMetersPerPx, isDark: isDark, squarePt: squarePt)
        }

        guard let snap = snapshotToDraw, targetMetersPerPx > 0 else { return false }

        // Shift cached image smoothly as the rider moves up to refreshDistanceMeters before refreshing
        let latRad = snap.center.latitude * .pi / 180.0
        let metersPerDegLon = 111_319.49 * cos(latRad)
        let metersPerDegLat = 111_132.92
        let offsetX = -(riderCoordinate.longitude - snap.center.longitude) * metersPerDegLon / targetMetersPerPx
        let offsetY = (riderCoordinate.latitude - snap.center.latitude) * metersPerDegLat / targetMetersPerPx

        let drawScale = snap.metersPerPx / targetMetersPerPx
        let scaledSize = Double(squarePt) * drawScale
        let rect = CGRect(
            x: offsetX - scaledSize / 2.0,
            y: offsetY - scaledSize / 2.0,
            width: scaledSize,
            height: scaledSize
        )

        context.saveGState()
        context.clip(to: CGRect(origin: .zero, size: canvasSize))
        context.translateBy(x: anchor.x, y: anchor.y)
        context.rotate(by: CGFloat(-headingDeg * .pi / 180.0))
        UIGraphicsPushContext(context)
        snap.image.draw(in: rect)
        UIGraphicsPopContext()
        context.restoreGState()
        return true
    }

    private func requestSnapshot(
        center: CLLocationCoordinate2D,
        targetMetersPerPx: Double,
        isDark: Bool,
        squarePt: CGFloat
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.activeSnapshotter == nil else { return }

            self.generationID &+= 1
            let gen = self.generationID

            let spanMeters = max(50.0, Double(squarePt) * targetMetersPerPx)
            let options = MKMapSnapshotter.Options()
            options.region = MKCoordinateRegion(
                center: center,
                latitudinalMeters: spanMeters,
                longitudinalMeters: spanMeters
            )
            options.size = CGSize(width: squarePt, height: squarePt)
            options.scale = 1.0
            options.preferredConfiguration = MKStandardMapConfiguration()
            options.traitCollection = UITraitCollection(userInterfaceStyle: isDark ? .dark : .light)

            let snapshotter = MKMapSnapshotter(options: options)
            self.activeSnapshotter = snapshotter

            let timeout = DispatchWorkItem { [weak self] in
                guard let self, self.generationID == gen else { return }
                self.cancelLocked()
                self.lastError = "timeout"
                self.logThrottled("provider=mapkit_\(isDark ? "dark" : "light") mode=mapkit err=timeout offlineHint=set_blank_router_manual_ip_or_use_carto_osm")
            }
            self.timeoutWork = timeout
            self.queue.asyncAfter(deadline: .now() + self.timeoutSeconds, execute: timeout)

            snapshotter.start(with: self.queue) { [weak self] snapshot, error in
                guard let self, self.generationID == gen else { return }
                self.timeoutWork?.cancel()
                self.timeoutWork = nil
                self.activeSnapshotter = nil

                if let error {
                    self.lastError = error.localizedDescription
                    self.logThrottled("provider=mapkit_\(isDark ? "dark" : "light") mode=mapkit err=\(error.localizedDescription) offlineHint=set_blank_router_manual_ip_or_use_carto_osm")
                    return
                }
                guard let snapshot else {
                    self.lastError = "empty_snapshot"
                    self.logThrottled("provider=mapkit_\(isDark ? "dark" : "light") mode=mapkit err=empty_snapshot")
                    return
                }

                self.cachedImage = snapshot.image
                self.cachedCenter = center
                self.cachedMetersPerPx = targetMetersPerPx
                self.cachedIsDark = isDark
                self.lastError = "none"
                self.logThrottled("provider=mapkit_\(isDark ? "dark" : "light") mode=mapkit ok=1 lastErr=none drawn=1")
            }
        }
    }

    private func cancelLocked() {
        generationID &+= 1
        timeoutWork?.cancel()
        timeoutWork = nil
        activeSnapshotter?.cancel()
        activeSnapshotter = nil
    }

    private func logThrottled(_ message: String) {
        let now = Date()
        guard now.timeIntervalSince(lastLogAt) >= 1.0 else { return }
        lastLogAt = now
        logHandler(message)
    }
}
