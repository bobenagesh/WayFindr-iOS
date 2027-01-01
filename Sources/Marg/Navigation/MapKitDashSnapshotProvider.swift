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

    // App lifecycle & background timeout backoff (queue-isolated)
    private var appStateLabel: String = "fg"
    private var consecutiveBgTimeouts: Int = 0
    private var retryAfter: Date = .distantPast
    private var forceRefreshOnForeground: Bool = false
    nonisolated(unsafe) private var lifecycleObservers: [NSObjectProtocol] = []

    public static let backgroundBackoffSeconds: TimeInterval = 18.0

    public init(
        refreshDistanceMeters: CLLocationDistance = 180,
        timeoutSeconds: TimeInterval = 6.0,
        logHandler: @escaping @Sendable (String) -> Void = { DashAuditLogger.shared.log("MAP", $0) }
    ) {
        self.refreshDistanceMeters = refreshDistanceMeters
        self.timeoutSeconds = timeoutSeconds
        self.logHandler = logHandler
        registerLifecycleObservers()
    }

    deinit {
        lifecycleObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    private func registerLifecycleObservers() {
        let nc = NotificationCenter.default
        let activeObs = nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handleAppDidBecomeActive()
        }
        let inactiveObs = nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.setAppState("inactive")
        }
        let bgObs = nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.setAppState("bg")
        }
        lifecycleObservers = [activeObs, inactiveObs, bgObs]
    }

    public func setAppState(_ label: String) {
        queue.async { [weak self] in
            self?.appStateLabel = label
        }
    }

    /// Resets background timeout backoff and marks the next frame for an immediate foreground refresh.
    public func handleAppDidBecomeActive() {
        queue.async { [weak self] in
            guard let self else { return }
            self.appStateLabel = "fg"
            self.consecutiveBgTimeouts = 0
            self.retryAfter = .distantPast
            self.forceRefreshOnForeground = true
        }
    }

    /// Records a background timeout and applies an 18 s backoff after 2 consecutive background timeouts.
    @discardableResult
    public func recordBackgroundTimeout(now: Date = Date()) -> Bool {
        queue.sync {
            consecutiveBgTimeouts += 1
            if consecutiveBgTimeouts >= 2 {
                retryAfter = now.addingTimeInterval(Self.backgroundBackoffSeconds)
                return true
            }
            return false
        }
    }

    public func isBackingOff(now: Date = Date()) -> Bool {
        queue.sync { now < retryAfter }
    }

    /// True when the phone is locked/backgrounded and no cached MapKit snapshot exists yet.
    public var isPausedInBackgroundWithoutSnapshot: Bool {
        queue.sync {
            appStateLabel != "fg" && cachedImage == nil && (consecutiveBgTimeouts > 0 || lastError == "timeout")
        }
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

    /// Cancels in-flight snapshotters while retaining the last valid RAM snapshot so returning
    /// to Free Ride while the phone is locked still displays the last known map instead of an empty grid.
    public func cancelAll() {
        queue.async { [weak self] in
            self?.cancelLocked()
        }
    }

    /// Computes the local-space draw rect (centered around `anchor` prior to heading rotation)
    /// for a cached square snapshot of side `squarePt`.
    public static func snapshotDrawRect(
        riderCoordinate: CLLocationCoordinate2D,
        snapshotCenter: CLLocationCoordinate2D,
        snapshotMetersPerPx: Double,
        targetMetersPerPx: Double,
        squarePt: CGFloat
    ) -> CGRect {
        let latRad = snapshotCenter.latitude * .pi / 180.0
        let metersPerDegLon = 111_319.49 * cos(latRad)
        let metersPerDegLat = 111_132.92
        let offsetX = -(riderCoordinate.longitude - snapshotCenter.longitude) * metersPerDegLon / targetMetersPerPx
        let offsetY = (riderCoordinate.latitude - snapshotCenter.latitude) * metersPerDegLat / targetMetersPerPx
        let drawScale = snapshotMetersPerPx / targetMetersPerPx
        let scaledSize = Double(squarePt) * drawScale
        return CGRect(
            x: offsetX - scaledSize / 2.0,
            y: offsetY - scaledSize / 2.0,
            width: scaledSize,
            height: scaledSize
        )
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
            let now = Date()
            if let img = cachedImage, let center = cachedCenter, cachedMetersPerPx > 0 {
                snapshotToDraw = (img, center, cachedMetersPerPx)
                let moved = CLLocation(latitude: center.latitude, longitude: center.longitude)
                    .distance(from: CLLocation(latitude: riderCoordinate.latitude, longitude: riderCoordinate.longitude))
                let zoomDelta = abs(targetMetersPerPx - cachedMetersPerPx) / cachedMetersPerPx
                shouldRefresh = forceRefreshOnForeground || (moved >= refreshDistanceMeters) || (zoomDelta > 0.15) || (cachedIsDark != isDark)
            } else {
                shouldRefresh = true
            }
            if shouldRefresh && now < retryAfter {
                shouldRefresh = false
            } else if shouldRefresh {
                forceRefreshOnForeground = false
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

        let rect = Self.snapshotDrawRect(
            riderCoordinate: riderCoordinate,
            snapshotCenter: snap.center,
            snapshotMetersPerPx: snap.metersPerPx,
            targetMetersPerPx: targetMetersPerPx,
            squarePt: squarePt
        )

        context.saveGState()
        context.clip(to: CGRect(origin: .zero, size: canvasSize))
        context.translateBy(x: anchor.x, y: anchor.y)
        context.rotate(by: CGFloat(-headingDeg * .pi / 180.0))
        if let cgImage = snap.image.cgImage {
            // Direct CoreGraphics draw with local Y-flip avoids nested UIGraphicsPushContext / UIImage scale quirks.
            context.translateBy(x: 0, y: rect.minY + rect.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(cgImage, in: rect)
        } else {
            UIGraphicsPushContext(context)
            snap.image.draw(in: rect)
            UIGraphicsPopContext()
        }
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
            let startedAt = Date()

            let spanMeters = max(50.0, Double(squarePt) * targetMetersPerPx)
            let options = MKMapSnapshotter.Options()
            options.region = MKCoordinateRegion(
                center: center,
                latitudinalMeters: spanMeters,
                longitudinalMeters: spanMeters
            )
            options.size = CGSize(width: squarePt, height: squarePt)
            options.preferredConfiguration = MKStandardMapConfiguration()
            options.traitCollection = UITraitCollection(traitsFrom: [
                UITraitCollection(userInterfaceStyle: isDark ? .dark : .light),
                UITraitCollection(displayScale: 1.0)
            ])

            let snapshotter = MKMapSnapshotter(options: options)
            self.activeSnapshotter = snapshotter

            let timeout = DispatchWorkItem { [weak self] in
                guard let self, self.generationID == gen else { return }
                self.cancelLocked()
                self.lastError = "timeout"
                let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000.0)
                let state = self.appStateLabel
                if state != "fg" {
                    self.consecutiveBgTimeouts += 1
                    if self.consecutiveBgTimeouts >= 2 {
                        self.retryAfter = Date().addingTimeInterval(Self.backgroundBackoffSeconds)
                    }
                    self.logThrottled("provider=mapkit_\(isDark ? "dark" : "light") mode=mapkit appState=\(state) elapsedMs=\(elapsedMs) err=timeout backoffSec=\(self.consecutiveBgTimeouts >= 2 ? Int(Self.backgroundBackoffSeconds) : 0) hint=ios_throttles_mapkit_in_background_keep_screen_on_or_use_carto_osm")
                } else {
                    self.logThrottled("provider=mapkit_\(isDark ? "dark" : "light") mode=mapkit appState=\(state) elapsedMs=\(elapsedMs) err=timeout offlineHint=set_blank_router_manual_ip_or_use_carto_osm")
                }
            }
            self.timeoutWork = timeout
            self.queue.asyncAfter(deadline: .now() + self.timeoutSeconds, execute: timeout)

            snapshotter.start(with: self.queue) { [weak self] snapshot, error in
                guard let self, self.generationID == gen else { return }
                self.timeoutWork?.cancel()
                self.timeoutWork = nil
                self.activeSnapshotter = nil
                let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000.0)
                let state = self.appStateLabel

                if let error {
                    self.lastError = error.localizedDescription
                    let hint = (state != "fg")
                        ? "hint=ios_throttles_mapkit_in_background_keep_screen_on_or_use_carto_osm"
                        : "offlineHint=set_blank_router_manual_ip_or_use_carto_osm"
                    self.logThrottled("provider=mapkit_\(isDark ? "dark" : "light") mode=mapkit appState=\(state) elapsedMs=\(elapsedMs) err=\(error.localizedDescription) \(hint)")
                    return
                }
                guard let snapshot else {
                    self.lastError = "empty_snapshot"
                    self.logThrottled("provider=mapkit_\(isDark ? "dark" : "light") mode=mapkit appState=\(state) elapsedMs=\(elapsedMs) err=empty_snapshot")
                    return
                }

                self.cachedImage = snapshot.image
                self.cachedCenter = center
                self.cachedMetersPerPx = targetMetersPerPx
                self.cachedIsDark = isDark
                self.consecutiveBgTimeouts = 0
                self.retryAfter = .distantPast
                self.lastError = "none"
                self.logThrottled("provider=mapkit_\(isDark ? "dark" : "light") mode=mapkit appState=\(state) elapsedMs=\(elapsedMs) ok=1 img=\(Int(snapshot.image.size.width))x\(Int(snapshot.image.size.height))@\(Int(snapshot.image.scale))x lastErr=none drawn=1")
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
