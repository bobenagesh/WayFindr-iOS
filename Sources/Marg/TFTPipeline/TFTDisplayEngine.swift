//
//  TFTDisplayEngine.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 5: Headless Off-Screen 526x300 CoreGraphics Renderer
//  - Runs completely off the main thread on `renderQueue` using a reusable `CVPixelBufferPool`.
//  - Clean high-contrast Dark OLED (#000000) circular TFT design — NO Liquid Glass on TFT.
//  - Renders all 6 clean dash screens (Navigation, Music with album-art projection,
//    Phone with caller info & Up/Down hints, Weather, OBD-II + OSM road telemetry,
//    TPMS with symmetric 32 PSI Orange/Red flash alerts) + Idle Dash Wallpapers.
//  - Thermal FPS Governor: 15 FPS (nominal) -> 10 FPS (fair) -> 6 FPS (serious/critical).
//

import CoreGraphics
import CoreVideo
import Foundation
import UIKit

public struct SendablePixelBuffer: @unchecked Sendable {
    public let buffer: CVPixelBuffer
    public let frameHash: UInt64
    public init(_ buffer: CVPixelBuffer, frameHash: UInt64 = 0) {
        self.buffer = buffer
        self.frameHash = frameHash
    }
}

public final class TFTDisplayEngine: @unchecked Sendable {
    private let renderQueue = DispatchQueue(label: "com.marg.tft.render", qos: .userInteractive)
    private let width: Int = K1GConstants.videoWidth
    private let height: Int = K1GConstants.videoHeight
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    // Reusable immutable resources (avoid per-frame CoreGraphics/Foundation allocations at 15 FPS)
    private let bottomScrimGradient: CGGradient?
    private let sunBloomGradient: CGGradient?
    private let uvSpectrumGradient: CGGradient?
    nonisolated(unsafe) private static let leftParagraphStyle: NSParagraphStyle = makeParagraphStyle(.left)
    nonisolated(unsafe) private static let centerParagraphStyle: NSParagraphStyle = makeParagraphStyle(.center)
    nonisolated(unsafe) private static let rightParagraphStyle: NSParagraphStyle = makeParagraphStyle(.right)

    private var pixelBufferPool: CVPixelBufferPool?
    private var timer: DispatchSourceTimer?
    private var isRunning: Bool = false
    private var currentFPS: Int = 10
    private var frameTick: Int = 0
    private var displayedRPM: Double = 0.0
    private var mapZoomScale: Double = 1.0
    private let himalayanMarkerImage: CGImage?
    private let tileFetcher = CellularTileFetcher()
    private let mapKitProvider = MapKitDashSnapshotProvider()
    private var lastMapStatsLogAt: CFAbsoluteTime = 0
    private var lastFrameDrawnTiles: Int = 0
    #if DEBUG
    /// Debug-only isolation toggle: fills 526x300 with solid Red -> Green -> Blue (1 s each) to isolate RTP transport from UI rendering.
    public var debugRGBTestPatternEnabled: Bool = false
    #endif

    private let snapshotLock = NSLock()
    private var latestSnapshot = TFTRenderSnapshot()

    // MUST be `@Sendable` so closures assigned from `@MainActor AppContainer` do NOT inherit
    // `@MainActor` isolation when invoked on `renderQueue`!
    public var onFrameReady: (@Sendable (SendablePixelBuffer, Int) -> Void)?
    public var onProjectionLatchTick: (@Sendable () -> Void)?

    public init() {
        self.bottomScrimGradient = CGGradient(
            colorsSpace: colorSpace,
            colors: [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.80).cgColor] as CFArray,
            locations: [0.0, 1.0]
        )
        self.sunBloomGradient = CGGradient(
            colorsSpace: colorSpace,
            colors: [
                UIColor(red: 1.0, green: 0.98, blue: 0.85, alpha: 0.92).cgColor,
                UIColor(red: 0.99, green: 0.85, blue: 0.28, alpha: 0.45).cgColor,
                UIColor(red: 0.98, green: 0.57, blue: 0.24, alpha: 0.0).cgColor
            ] as CFArray,
            locations: [0.0, 0.42, 1.0]
        )
        self.uvSpectrumGradient = CGGradient(
            colorsSpace: colorSpace,
            colors: [
                UIColor.systemGreen.cgColor,
                UIColor.systemYellow.cgColor,
                UIColor.systemOrange.cgColor,
                UIColor.systemRed.cgColor,
                UIColor.systemPurple.cgColor
            ] as CFArray,
            locations: [0.0, 0.25, 0.5, 0.75, 1.0]
        )

        if let url = Bundle.main.url(forResource: "himalayan450_marker", withExtension: "png")
            ?? Bundle.main.url(forResource: "himalayan450_marker", withExtension: "png", subdirectory: "RiderMarkers"),
           let data = try? Data(contentsOf: url),
           let img = UIImage(data: data)?.cgImage {
            self.himalayanMarkerImage = img
        } else {
            self.himalayanMarkerImage = nil
        }
        createPixelBufferPool()
    }

    deinit {
        stop()
    }

    public func updateSnapshot(_ snapshot: TFTRenderSnapshot) {
        snapshotLock.lock()
        latestSnapshot = snapshot
        snapshotLock.unlock()
    }

    public func adjustMapZoom(delta: Int) {
        renderQueue.async { [weak self] in
            guard let self else { return }
            let factor = delta > 0 ? 1.35 : (1.0 / 1.35)
            self.mapZoomScale = min(max(self.mapZoomScale * factor, 0.35), 4.0)
        }
    }

    public func recenterMap() {
        renderQueue.async { [weak self] in
            self?.mapZoomScale = 1.0
        }
    }

    /// Cancels all in-flight cellular tile fetches and MapKit snapshotters when leaving Navigation.
    public func exitNavigationToMenu() {
        tileFetcher.cancelAll()
        mapKitProvider.cancelAll()
    }

    public func updateThermalState(_ state: ProcessInfo.ThermalState) {
        let nextFPS: Int
        switch state {
        case .nominal: nextFPS = 10
        case .fair: nextFPS = 8
        case .serious, .critical: nextFPS = 6
        @unknown default: nextFPS = 8
        }
        renderQueue.async { [weak self] in
            guard let self, self.currentFPS != nextFPS else { return }
            self.currentFPS = nextFPS
            if self.isRunning {
                self.rescheduleTimer()
            }
        }
    }

    public func start() {
        renderQueue.async { [weak self] in
            guard let self, !self.isRunning else { return }
            self.isRunning = true
            self.frameTick = 0
            self.rescheduleTimer()
        }
    }

    public func stop() {
        renderQueue.sync { [weak self] in
            guard let self else { return }
            self.isRunning = false
            self.timer?.cancel()
            self.timer = nil
        }
    }

    private func rescheduleTimer() {
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: renderQueue)
        let intervalMs = max(66, 1000 / max(1, currentFPS))
        t.schedule(deadline: .now(), repeating: .milliseconds(intervalMs), leeway: .milliseconds(5))
        t.setEventHandler { [weak self] in
            self?.renderNextFrame()
        }
        timer = t
        t.resume()
    }

    private func createPixelBufferPool() {
        let poolAttrs: [CFString: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey: 3
        ]
        let pbAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, pbAttrs as CFDictionary, &pixelBufferPool)
    }

    private func renderNextFrame() {
        guard isRunning, let pool = pixelBufferPool else { return }
        var pbOut: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pbOut) == kCVReturnSuccess,
              let pb = pbOut else { return }

        snapshotLock.lock()
        var snap = latestSnapshot
        snapshotLock.unlock()

        frameTick += 1
        snap.flashPhaseOn = ((frameTick / max(1, currentFPS / 3)) % 2) == 0

        var frameHash: UInt64 = 0
        CVPixelBufferLockBaseAddress(pb, [])
        if let base = CVPixelBufferGetBaseAddress(pb) {
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            if let ctx = CGContext(
                data: base,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) {
                #if DEBUG
                if debugRGBTestPatternEnabled {
                    let phase = (frameTick / max(1, currentFPS)) % 3
                    let testColor: UIColor = (phase == 0) ? .systemRed : (phase == 1 ? .systemGreen : .systemBlue)
                    ctx.setFillColor(testColor.cgColor)
                    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
                } else {
                    ctx.translateBy(x: 0, y: CGFloat(height))
                    ctx.scaleBy(x: 1, y: -1)
                    UIGraphicsPushContext(ctx)
                    drawTFTFrame(in: ctx, snapshot: snap)
                    UIGraphicsPopContext()
                }
                #else
                // Flip to UIKit top-left origin so UIGraphics/NSString drawing is crisp & natural.
                ctx.translateBy(x: 0, y: CGFloat(height))
                ctx.scaleBy(x: 1, y: -1)
                UIGraphicsPushContext(ctx)
                drawTFTFrame(in: ctx, snapshot: snap)
                UIGraphicsPopContext()
                #endif
            }
            // Fast 64-sample FNV-1a pre-encode pixel-buffer hash to distinguish renderer stalls from encoder stalls.
            let totalBytes = bytesPerRow * height
            let step = max(4, totalBytes / 64)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            var h: UInt64 = 14695981039346656037
            var off = 0
            while off + 3 < totalBytes {
                h ^= UInt64(ptr[off]) | (UInt64(ptr[off + 1]) << 8) | (UInt64(ptr[off + 2]) << 16)
                h = h &* 1099511628211
                off += step
            }
            frameHash = h
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        onFrameReady?(SendablePixelBuffer(pb, frameHash: frameHash), currentFPS)
        if frameTick % max(1, currentFPS) == 1 {
            onProjectionLatchTick?()
        }
    }

    // MARK: - Theme Palette (High-Contrast Dark OLED vs Daylight Light Mode)

    private struct TFTPalette {
        let background: UIColor
        let primaryText: UIColor
        let secondaryText: UIColor
        let mutedText: UIColor
        let cardFill: UIColor
        let accentBlue: UIColor
        let rpmTrack: UIColor

        static func forTheme(isLight: Bool) -> TFTPalette {
            if isLight {
                return TFTPalette(
                    background: UIColor(red: 0.957, green: 0.969, blue: 0.984, alpha: 1.0), // #F4F7FB
                    primaryText: UIColor(red: 0.059, green: 0.090, blue: 0.165, alpha: 1.0), // #0F172A
                    secondaryText: UIColor(red: 0.200, green: 0.255, blue: 0.333, alpha: 1.0), // #334155
                    mutedText: UIColor(red: 0.392, green: 0.455, blue: 0.545, alpha: 1.0), // #64748B
                    cardFill: UIColor(red: 0.059, green: 0.090, blue: 0.165, alpha: 0.08),
                    accentBlue: UIColor(red: 0.008, green: 0.518, blue: 0.780, alpha: 1.0), // #0284C7
                    rpmTrack: UIColor(red: 0.059, green: 0.090, blue: 0.165, alpha: 0.14)
                )
            }
            return TFTPalette(
                background: UIColor(red: 0.04, green: 0.05, blue: 0.07, alpha: 1.0),
                primaryText: .white,
                secondaryText: UIColor(white: 0.85, alpha: 1.0),
                mutedText: UIColor(white: 0.68, alpha: 1.0),
                cardFill: UIColor(white: 1.0, alpha: 0.10),
                accentBlue: UIColor(red: 0.35, green: 0.72, blue: 1.0, alpha: 1.0),
                rpmTrack: UIColor(white: 1.0, alpha: 0.10)
            )
        }
    }

    // MARK: - CoreGraphics Full-Bleed 526x300 Dark/Light TFT Drawing (r=142 Safe Circle)

    private func drawTFTFrame(in ctx: CGContext, snapshot: TFTRenderSnapshot) {
        let fullRect = CGRect(x: 0, y: 0, width: width, height: height)
        let palette = TFTPalette.forTheme(isLight: snapshot.isLightTheme)

        // Full-bleed background across the entire 526x300 H.264 raster
        ctx.setFillColor(palette.background.cgColor)
        ctx.fill(fullRect)

        // Real-bike Himalayan 450 upper dome geometry:
        // The 526x300 H.264 stream fills the entire upper circular dome edge-to-edge down to the OEM Golden Line.
        let safeDiameter: CGFloat = 290
        let circleRect = CGRect(
            x: (CGFloat(width) - safeDiameter) / 2.0,
            y: 4.0,
            width: safeDiameter,
            height: safeDiameter
        )

        if snapshot.isIdle && !snapshot.navigation.isNavigating {
            drawIdleWallpaperScreen(in: ctx, fullRect: fullRect, circle: circleRect, snapshot: snapshot, palette: palette)
        } else if snapshot.isMenuDrawerOpen {
            drawMenuDrawerScreen(in: ctx, fullRect: fullRect, snapshot: snapshot, palette: palette)
        } else {
            switch snapshot.activeScreen {
            case .navigation:
                drawNavigationScreen(in: ctx, fullRect: fullRect, circle: circleRect, snapshot: snapshot, palette: palette)
            case .music:
                drawMusicScreen(in: ctx, fullRect: fullRect, circle: circleRect, snapshot: snapshot, palette: palette)
            case .phone:
                drawPhoneScreen(in: ctx, circle: circleRect, snapshot: snapshot, palette: palette)
            case .weather:
                drawWeatherScreen(in: ctx, fullRect: fullRect, circle: circleRect, snapshot: snapshot, palette: palette)
            case .obd:
                drawOBDScreen(in: ctx, fullRect: fullRect, circle: circleRect, snapshot: snapshot, palette: palette)
            case .tpms:
                drawTPMSScreen(in: ctx, circle: circleRect, snapshot: snapshot, palette: palette)
            }
        }

        // Priority Overlay 1: Incoming call banner over any screen
        if snapshot.activeScreen != .phone, snapshot.callStatus.isVisible {
            drawIncomingCallOverlay(in: ctx, circle: circleRect, status: snapshot.callStatus)
        }

        // Priority Overlay 2: Symmetric 32 PSI TPMS Translucent Fill + Bezel-Hugging Circular Flash Arch
        if let alert = snapshot.highestTPMSAlert {
            drawTPMSFlashOverlay(in: ctx, fullRect: fullRect, alert: alert, recommendedPSI: snapshot.recommendedPSI, flashOn: snapshot.flashPhaseOn)
        }
    }

    // MARK: 0. Top-Level 2x3 Root Menu (Vertically Centered, Unified Monochrome SF Symbols)

    private func drawMenuDrawerScreen(in ctx: CGContext, fullRect: CGRect, snapshot: TFTRenderSnapshot, palette: TFTPalette) {
        let screens = TripperDashScreen.allCases
        drawText(
            "SAARATHI  •  MENU",
            in: CGRect(x: 0, y: 22, width: fullRect.width, height: 18),
            font: MargTypography.uiPoppins(12, weight: .bold),
            color: UIColor(red: 0.49, green: 0.83, blue: 0.99, alpha: 1.0),
            alignment: .center
        )

        // Vertically centered 2x3 grid inside 526x300 safe area (header y=22..40, footer y=262..280)
        let tileW: CGFloat = 108
        let tileH: CGFloat = 76
        let gapX: CGFloat = 12
        let gapY: CGFloat = 14
        let totalW = tileW * 3 + gapX * 2
        let totalH = tileH * 2 + gapY
        let startX = (fullRect.width - totalW) / 2.0
        let startY = 44.0 + ((256.0 - 44.0) - totalH) / 2.0 // ~67 -> centered cleanly with zero bottom gap

        let symbolConfig = UIImage.SymbolConfiguration(pointSize: 20, weight: .semibold)

        for (idx, screen) in screens.enumerated() {
            let col = idx % 3
            let row = idx / 3
            let rect = CGRect(
                x: startX + CGFloat(col) * (tileW + gapX),
                y: startY + CGFloat(row) * (tileH + gapY),
                width: tileW,
                height: tileH
            )
            let isSelected = (idx == snapshot.menuCursorIndex)
            let bg = isSelected
                ? palette.accentBlue.withAlphaComponent(0.36)
                : UIColor(white: 1.0, alpha: snapshot.isLightTheme ? 0.12 : 0.14)
            fillRoundedRect(ctx, rect: rect, radius: 15, color: bg)
            ctx.setStrokeColor((isSelected ? palette.accentBlue : UIColor.white.withAlphaComponent(0.18)).cgColor)
            ctx.setLineWidth(isSelected ? 2.4 : 1.0)
            ctx.addPath(UIBezierPath(roundedRect: rect, cornerRadius: 15).cgPath)
            ctx.strokePath()

            // Unified monochrome SF Symbol icon across all 6 tiles (no mixed emoji colors)
            let iconTint: UIColor = isSelected ? .white : UIColor(white: 0.90, alpha: 1.0)
            if let symImg = UIImage(systemName: menuSymbolName(for: screen), withConfiguration: symbolConfig)?
                .withTintColor(iconTint, renderingMode: .alwaysOriginal) {
                let sz = symImg.size
                let iconRect = CGRect(
                    x: rect.midX - sz.width / 2.0,
                    y: rect.minY + 14 + (24 - sz.height) / 2.0,
                    width: sz.width,
                    height: sz.height
                )
                symImg.draw(in: iconRect)
            }

            drawText(
                screen.rawValue,
                in: CGRect(x: rect.minX + 4, y: rect.minY + 46, width: rect.width - 8, height: 18),
                font: MargTypography.uiPoppins(12.5, weight: .bold),
                color: palette.primaryText,
                alignment: .center
            )
        }

        drawText(
            "◀▶▲▼ Select  •  ● Open",
            in: CGRect(x: 32, y: fullRect.maxY - 34, width: fullRect.width - 64, height: 18),
            font: MargTypography.uiPoppins(11, weight: .semibold),
            color: UIColor(white: 0.88, alpha: 1.0),
            alignment: .center
        )
    }

    private func menuSymbolName(for screen: TripperDashScreen) -> String {
        switch screen {
        case .navigation: return "location.north.fill"
        case .music:      return "music.note"
        case .phone:      return "phone.fill"
        case .weather:    return "cloud.sun.fill"
        case .obd:        return "gauge.with.dots.needle.67percent"
        case .tpms:       return "circle.dashed"
        }
    }

    /// Pure heading-up coordinate projection (positive clockwise `headingDegrees` rotates world so heading points UP).
    public nonisolated static func projectHeadingUp(
        coord: MargCoordinate,
        rider: MargCoordinate,
        headingDegrees: Double,
        anchor: CGPoint,
        metersPerPx: Double
    ) -> CGPoint {
        let cosLat = cos(rider.latitude * .pi / 180.0)
        let headingRad = headingDegrees * .pi / 180.0
        let cosH = cos(headingRad)
        let sinH = sin(headingRad)
        let eastM = (coord.longitude - rider.longitude) * 111_412.84 * cosLat
        let northM = (coord.latitude - rider.latitude) * 111_132.92
        let rx = eastM * cosH - northM * sinH
        let ry = eastM * sinH + northM * cosH
        return CGPoint(
            x: anchor.x + CGFloat(rx / metersPerPx),
            y: anchor.y - CGFloat(ry / metersPerPx)
        )
    }

    // MARK: 1. Navigation Screen (Full Upper-Dome OSM / Google Styled Map + Turn Card + Himalayan 450)

    private func drawNavigationScreen(in ctx: CGContext, fullRect: CGRect, circle: CGRect, snapshot: TFTRenderSnapshot, palette: TFTPalette) {
        let nav = snapshot.navigation
        let isGoogle = (snapshot.mapProvider == .googleMaps)
        let isApple = (snapshot.mapProvider == .appleMaps)

        // 1. Full-bleed styled vector map canvas across 526x300 (OSM vs Google vs Apple Maps palette)
        let mapBg: UIColor
        let roadColor: UIColor
        let routeColor: UIColor
        if snapshot.isLightTheme {
            if isApple {
                mapBg = UIColor(red: 0.96, green: 0.96, blue: 0.94, alpha: 1)
                roadColor = UIColor(red: 0.85, green: 0.87, blue: 0.90, alpha: 1)
                routeColor = UIColor(red: 0.00, green: 0.48, blue: 1.00, alpha: 1) // Apple Maps Blue
            } else if isGoogle {
                mapBg = UIColor(red: 0.94, green: 0.95, blue: 0.94, alpha: 1)
                roadColor = UIColor(red: 1.0, green: 0.92, blue: 0.65, alpha: 1)
                routeColor = UIColor(red: 0.10, green: 0.45, blue: 0.91, alpha: 1)
            } else {
                mapBg = UIColor(red: 0.95, green: 0.96, blue: 0.98, alpha: 1)
                roadColor = UIColor(red: 0.82, green: 0.86, blue: 0.91, alpha: 1)
                routeColor = UIColor(red: 0.01, green: 0.52, blue: 0.78, alpha: 1)
            }
        } else {
            if isApple {
                mapBg = UIColor(red: 0.07, green: 0.09, blue: 0.15, alpha: 1)
                roadColor = UIColor(red: 0.18, green: 0.22, blue: 0.31, alpha: 1)
                routeColor = UIColor(red: 0.04, green: 0.52, blue: 1.00, alpha: 1) // Apple Maps Dark Blue
            } else if isGoogle {
                mapBg = UIColor(red: 0.11, green: 0.14, blue: 0.18, alpha: 1)
                roadColor = UIColor(red: 0.22, green: 0.27, blue: 0.34, alpha: 1)
                routeColor = UIColor(red: 0.26, green: 0.52, blue: 0.96, alpha: 1)
            } else {
                mapBg = UIColor(red: 0.05, green: 0.08, blue: 0.13, alpha: 1)
                roadColor = UIColor(red: 0.12, green: 0.17, blue: 0.25, alpha: 1)
                routeColor = UIColor(red: 0.22, green: 0.74, blue: 0.97, alpha: 1)
            }
        }
        // 1. Solid mapBg fill (bottom layer)
        ctx.setFillColor(mapBg.cgColor)
        ctx.fill(fullRect)

        // 2. Fallback 100 m world-anchored grid + 3. Active heading-up basemap layer + 4. Route polyline
        ctx.saveGState()
        let anchor = CGPoint(x: fullRect.midX, y: 195)
        let metersPerPx = max(0.75, 3.0 / mapZoomScale)
        var drawnBasemapUnits = 0

        if let rider = nav.riderCoordinate {
            let cosLat = cos(rider.latitude * .pi / 180.0)
            let headingRad = nav.headingDegrees * .pi / 180.0 // Positive clockwise bearing brings heading UP
            let cosH = cos(headingRad)
            let sinH = sin(headingRad)

            // Layer 2: World-anchored 100 m reference grid (always visible underneath for unloaded tiles / MapKit fallback)
            let gridStepM = 100.0
            let baseNorth = floor((rider.latitude * 111_132.92) / gridStepM) * gridStepM
            let baseEast = floor((rider.longitude * 111_412.84 * cosLat) / gridStepM) * gridStepM
            ctx.setStrokeColor(roadColor.withAlphaComponent(0.85).cgColor)
            ctx.setLineWidth(2.0)
            for k in -6...6 {
                let eOff = baseEast + Double(k) * gridStepM - rider.longitude * 111_412.84 * cosLat
                let nOff = baseNorth + Double(k) * gridStepM - rider.latitude * 111_132.92
                let p1 = CGPoint(
                    x: anchor.x + CGFloat((eOff * cosH - (-600.0) * sinH) / metersPerPx),
                    y: anchor.y - CGFloat((eOff * sinH + (-600.0) * cosH) / metersPerPx)
                )
                let p2 = CGPoint(
                    x: anchor.x + CGFloat((eOff * cosH - 600.0 * sinH) / metersPerPx),
                    y: anchor.y - CGFloat((eOff * sinH + 600.0 * cosH) / metersPerPx)
                )
                ctx.move(to: p1); ctx.addLine(to: p2)

                let q1 = CGPoint(
                    x: anchor.x + CGFloat(((-600.0) * cosH - nOff * sinH) / metersPerPx),
                    y: anchor.y - CGFloat(((-600.0) * sinH + nOff * cosH) / metersPerPx)
                )
                let q2 = CGPoint(
                    x: anchor.x + CGFloat((600.0 * cosH - nOff * sinH) / metersPerPx),
                    y: anchor.y - CGFloat((600.0 * sinH + nOff * cosH) / metersPerPx)
                )
                ctx.move(to: q1); ctx.addLine(to: q2)
            }
            ctx.strokePath()

            // Layer 3: Active basemap (CARTO / OSM Standard raster tiles via cellular NWConnection, or Apple MapKit snapshot)
            let basemap = snapshot.dashBasemap
            if basemap.isRasterTileProvider {
                drawnBasemapUnits = drawRasterBasemapTiles(
                    in: ctx,
                    fullRect: fullRect,
                    rider: rider,
                    headingDegrees: nav.headingDegrees,
                    anchor: anchor,
                    metersPerPx: metersPerPx,
                    kind: basemap
                )
                // Route prefetch strictly CARTO ONLY (never OSM Standard or MapKit)
                if basemap.policy.allowsRoutePrefetch && nav.routePolyline.count >= 2 {
                    let z = MercatorTileMath.bestZoom(latitude: rider.latitude, targetMetersPerPx: metersPerPx, maxZoom: basemap.maxZoom)
                    tileFetcher.prefetch(coordinates: nav.routePolyline, zoom: z, kind: basemap)
                }
            } else if basemap.isMapKit {
                drawnBasemapUnits = drawMapKitSnapshot(
                    in: ctx,
                    fullRect: fullRect,
                    rider: rider,
                    headingDegrees: nav.headingDegrees,
                    anchor: anchor,
                    metersPerPx: metersPerPx,
                    kind: basemap
                )
            }

            // Layer 4: Active live route polyline projected in heading-up coordinates
            if nav.routePolyline.count >= 2 {
                let path = CGMutablePath()
                for (i, pt) in nav.routePolyline.enumerated() {
                    let p = Self.projectHeadingUp(
                        coord: pt,
                        rider: rider,
                        headingDegrees: nav.headingDegrees,
                        anchor: anchor,
                        metersPerPx: metersPerPx
                    )
                    if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
                }
                ctx.setLineJoin(.round)
                ctx.setLineCap(.round)
                ctx.setStrokeColor(routeColor.withAlphaComponent(0.35).cgColor)
                ctx.setLineWidth(16)
                ctx.addPath(path)
                ctx.strokePath()
                ctx.setStrokeColor(routeColor.cgColor)
                ctx.setLineWidth(7.5)
                ctx.addPath(path)
                ctx.strokePath()
                ctx.setStrokeColor(UIColor.white.withAlphaComponent(0.75).cgColor)
                ctx.setLineWidth(2.0)
                ctx.addPath(path)
                ctx.strokePath()
            }
        } else {
            // Pre-GPS-fix fallback schematic
            let turnOffsetX: CGFloat
            switch nav.maneuverDirection {
            case .left, .slightLeft, .sharpLeft: turnOffsetX = -110
            case .right, .slightRight, .sharpRight: turnOffsetX = 110
            default: turnOffsetX = 0
            }
            ctx.setStrokeColor(routeColor.withAlphaComponent(0.28).cgColor)
            ctx.setLineWidth(14)
            ctx.setLineJoin(.round)
            ctx.move(to: CGPoint(x: 263, y: 296))
            ctx.addLine(to: CGPoint(x: 263, y: 152))
            ctx.addLine(to: CGPoint(x: 263 + turnOffsetX, y: 82))
            ctx.strokePath()
            ctx.setStrokeColor(routeColor.cgColor)
            ctx.setLineWidth(6.5)
            ctx.move(to: CGPoint(x: 263, y: 296))
            ctx.addLine(to: CGPoint(x: 263, y: 152))
            ctx.addLine(to: CGPoint(x: 263 + turnOffsetX, y: 82))
            ctx.strokePath()
        }
        ctx.restoreGState()

        // 2. High-Contrast Daylight Top Turn Card + Inset Speed Limit Sign + Active Provider Badge
        let cardRect = CGRect(x: 118, y: 34, width: 290, height: 54)
        fillRoundedRect(ctx, rect: cardRect, radius: 16, color: UIColor.black.withAlphaComponent(0.84))
        ctx.setStrokeColor(UIColor.white.withAlphaComponent(0.22).cgColor)
        ctx.setLineWidth(1.2)
        ctx.addPath(UIBezierPath(roundedRect: cardRect, cornerRadius: 16).cgPath)
        ctx.strokePath()

        // Bold enlarged daylight maneuver arrow
        let arrowText = maneuverArrowGlyph(nav.maneuverDirection)
        drawText(arrowText, in: CGRect(x: cardRect.minX + 6, y: cardRect.minY + 8, width: 38, height: 38), font: MargTypography.uiPoppins(30, weight: .extrabold), color: .white, alignment: .center)

        let distStr: String
        if nav.isNavigating && nav.maneuverDistanceMeters > 0 {
            distStr = nav.maneuverDistanceMeters >= 1000
                ? String(format: "%.1f km", Double(nav.maneuverDistanceMeters) / 1000.0)
                : "\(nav.maneuverDistanceMeters) m"
        } else {
            distStr = nav.riderCoordinate != nil ? "GPS" : "WAIT"
        }
        drawText(distStr, in: CGRect(x: cardRect.minX + 46, y: cardRect.minY + 7, width: 92, height: 22), font: MargTypography.uiPoppins(17, weight: .bold), color: .white, alignment: .left)

        // Crisp high-contrast provider pill (matches active map provider)
        let provName = snapshot.mapProvider.displayTitle
        let provTag = nav.isOffRoute ? "REROUTE" : provName
        let provColor: UIColor = nav.isOffRoute ? .systemOrange : UIColor(red: 0.29, green: 0.87, blue: 0.50, alpha: 1.0)
        drawText(provTag, in: CGRect(x: cardRect.minX + 138, y: cardRect.minY + 10, width: 102, height: 15), font: MargTypography.uiPoppins(10.5, weight: .bold), color: provColor, alignment: .right)

        drawText(nav.instructionText, in: CGRect(x: cardRect.minX + 46, y: cardRect.minY + 30, width: 194, height: 17), font: MargTypography.uiPoppins(12, weight: .semibold), color: UIColor(white: 0.94, alpha: 1.0), alignment: .left)

        if let limit = snapshot.osmRoad.postedSpeedLimitKmh {
            let badgeRect = CGRect(x: cardRect.maxX - 42, y: cardRect.minY + 12, width: 30, height: 30)
            ctx.setFillColor(UIColor.white.cgColor)
            ctx.fillEllipse(in: badgeRect)
            ctx.setStrokeColor(UIColor.systemRed.cgColor)
            ctx.setLineWidth(3.0)
            ctx.strokeEllipse(in: badgeRect.insetBy(dx: 1.5, dy: 1.5))
            drawText("\(limit)", in: CGRect(x: badgeRect.minX, y: badgeRect.minY + 7, width: badgeRect.width, height: 16), font: MargTypography.uiPoppins(11.5, weight: .bold), color: .black, alignment: .center)
        }

        // 3. Switchable Rider Marker (Himalayan 450 PNG sprite or Classic Navigation Arrow)
        let markerCenterY: CGFloat = 195
        lastFrameDrawnTiles = drawnBasemapUnits
        logMapStatsIfNeeded(kind: snapshot.dashBasemap, drawn: drawnBasemapUnits)
        if snapshot.navigationMarker == .himalayan450, let bikeCG = himalayanMarkerImage {
            let bikeH: CGFloat = 68
            let bikeW: CGFloat = bikeH * (CGFloat(bikeCG.width) / max(1, CGFloat(bikeCG.height)))
            let bikeRect = CGRect(x: fullRect.midX - bikeW / 2, y: markerCenterY - bikeH / 2, width: bikeW, height: bikeH)
            ctx.saveGState()
            ctx.translateBy(x: 0, y: bikeRect.minY + bikeRect.maxY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(bikeCG, in: bikeRect)
            ctx.restoreGState()
        } else {
            ctx.saveGState()
            ctx.setFillColor(routeColor.cgColor)
            ctx.move(to: CGPoint(x: fullRect.midX, y: markerCenterY - 14))
            ctx.addLine(to: CGPoint(x: fullRect.midX - 12, y: markerCenterY + 12))
            ctx.addLine(to: CGPoint(x: fullRect.midX, y: markerCenterY + 6))
            ctx.addLine(to: CGPoint(x: fullRect.midX + 12, y: markerCenterY + 12))
            ctx.closePath()
            ctx.fillPath()
            ctx.restoreGState()
        }

        // 4. Un-rotated bottom safe-area attribution text (CARTO, OSM Standard, or Apple Maps legal notice)
        let showAttr = !snapshot.dashBasemap.isMapKit || snapshot.showMapKitLegalNotice
        if showAttr {
            drawText(
                snapshot.dashBasemap.policy.attributionText,
                in: CGRect(x: 138, y: fullRect.maxY - 46, width: 250, height: 12),
                font: MargTypography.uiPoppins(8.5, weight: .medium),
                color: snapshot.isLightTheme ? UIColor(white: 0.20, alpha: 0.78) : UIColor(white: 0.88, alpha: 0.74),
                alignment: .center
            )
        }

        // 5. Compact ETA Pill right above the OEM Golden Line (never displays mock defaults when idle)
        let etaRect = CGRect(x: 138, y: fullRect.maxY - 32, width: 250, height: 22)
        fillRoundedRect(ctx, rect: etaRect, radius: 11, color: UIColor.black.withAlphaComponent(0.80))
        let footer: String
        if nav.isNavigating && nav.durationRemainingMin > 0 {
            footer = String(format: "%.1f km • ETA %@ • %d min", nav.remainingDistanceKm, nav.etaText, nav.durationRemainingMin)
        } else {
            let hdgInt = Int(nav.headingDegrees.rounded()) % 360
            footer = nav.riderCoordinate != nil ? "Free Ride • HDG \(hdgInt)° • \(snapshot.mapProvider.displayTitle)" : "Acquiring GPS Signal..."
        }
        drawText(footer, in: etaRect.offsetBy(dx: 0, dy: 4), font: MargTypography.uiPoppins(11, weight: .semibold), color: .white, alignment: .center)

        // 5. TOPMOST LAYER: Road Hazard Alert Pill (Speed Camera / Speed Bump / Traffic)
        // Drawn LAST so the navigation map, route polyline, and rider marker NEVER overlap it.
        if let hazard = nav.activeRoadAlert {
            let alertRect = CGRect(x: 132, y: 95, width: 262, height: 26)
            let bgColor: UIColor
            let fgColor: UIColor
            let prefix: String
            switch hazard.kind {
            case .speedCamera: bgColor = UIColor(red: 0.86, green: 0.15, blue: 0.15, alpha: 1.0); fgColor = .white; prefix = "CAM"
            case .speedBump: bgColor = UIColor(red: 0.96, green: 0.62, blue: 0.04, alpha: 1.0); fgColor = .black; prefix = "BUMP"
            case .traffic: bgColor = UIColor(red: 0.92, green: 0.35, blue: 0.05, alpha: 1.0); fgColor = .white; prefix = "TRAFFIC"
            }
            fillRoundedRect(ctx, rect: alertRect.insetBy(dx: -2, dy: -2), radius: 15, color: UIColor.black.withAlphaComponent(0.85))
            fillRoundedRect(ctx, rect: alertRect, radius: 14, color: bgColor)
            ctx.setStrokeColor(UIColor.white.withAlphaComponent(0.45).cgColor)
            ctx.setLineWidth(1.2)
            ctx.addPath(UIBezierPath(roundedRect: alertRect, cornerRadius: 14).cgPath)
            ctx.strokePath()
            drawText("\(prefix) \(hazard.distanceMeters)m • \(hazard.label)", in: alertRect.offsetBy(dx: 0, dy: 6), font: MargTypography.uiPoppins(10.5, weight: .bold), color: fgColor, alignment: .center)
        }
    }

    // MARK: 1a. Basemap Tile & MapKit Snapshot Drawing Helpers

    private func drawRasterBasemapTiles(
        in ctx: CGContext,
        fullRect: CGRect,
        rider: MargCoordinate,
        headingDegrees: Double,
        anchor: CGPoint,
        metersPerPx: Double,
        kind: DashBasemapKind
    ) -> Int {
        let zoom = MercatorTileMath.bestZoom(latitude: rider.latitude, targetMetersPerPx: metersPerPx, maxZoom: kind.maxZoom)
        let tileMpp = MercatorTileMath.metersPerPixel(latitude: rider.latitude, zoom: zoom)
        let scaleFactor = CGFloat(tileMpp / max(0.25, metersPerPx))
        let tileDrawSize = CGFloat(BasemapConfig.tilePixelSize) * scaleFactor
        let frac = MercatorTileMath.fractionalTile(latitude: rider.latitude, longitude: rider.longitude, zoom: zoom)
        let centerTileX = Int(floor(frac.x))
        let centerTileY = Int(floor(frac.y))
        let offsetInTileX = CGFloat(frac.x - floor(frac.x)) * tileDrawSize
        let offsetInTileY = CGFloat(frac.y - floor(frac.y)) * tileDrawSize

        var drawn = 0
        ctx.saveGState()
        ctx.clip(to: fullRect)
        ctx.translateBy(x: anchor.x, y: anchor.y)
        // Negative angle in UIKit top-left coords rotates North counter-clockwise by headingDegrees -> heading points UP.
        ctx.rotate(by: CGFloat(-headingDegrees * .pi / 180.0))

        for dy in -2...2 {
            for dx in -2...2 {
                let tx = centerTileX + dx
                let ty = centerTileY + dy
                if let img = tileFetcher.tileImage(for: kind, z: zoom, x: tx, y: ty) {
                    let rx = CGFloat(dx) * tileDrawSize - offsetInTileX
                    let ry = CGFloat(dy) * tileDrawSize - offsetInTileY
                    let rect = CGRect(x: rx, y: ry, width: tileDrawSize + 0.5, height: tileDrawSize + 0.5)
                    ctx.saveGState()
                    ctx.translateBy(x: 0, y: rect.minY + rect.maxY)
                    ctx.scaleBy(x: 1, y: -1)
                    ctx.draw(img, in: rect)
                    ctx.restoreGState()
                    drawn += 1
                }
            }
        }
        ctx.restoreGState()
        return drawn
    }

    private func drawMapKitSnapshot(
        in ctx: CGContext,
        fullRect: CGRect,
        rider: MargCoordinate,
        headingDegrees: Double,
        anchor: CGPoint,
        metersPerPx: Double,
        kind: DashBasemapKind
    ) -> Int {
        guard let entry = mapKitProvider.currentSnapshot(
            for: rider,
            metersPerPx: metersPerPx,
            kind: kind,
            canvasSize: fullRect.size,
            anchor: anchor
        ) else {
            return 0
        }

        // Offset between rider's live GPS and the cached snapshot center (in snapshot pixels, North-up).
        let cosLat = cos(rider.latitude * .pi / 180.0)
        let eastM = (rider.longitude - entry.center.longitude) * 111_412.84 * cosLat
        let northM = (rider.latitude - entry.center.latitude) * 111_132.92
        let scale = CGFloat(entry.metersPerPx / max(0.25, metersPerPx))
        let drawSide = entry.sidePx * scale
        let shiftX = CGFloat(eastM / max(0.25, metersPerPx))
        let shiftY = CGFloat(northM / max(0.25, metersPerPx))

        ctx.saveGState()
        ctx.clip(to: fullRect)
        ctx.translateBy(x: anchor.x, y: anchor.y)
        ctx.rotate(by: CGFloat(-headingDegrees * .pi / 180.0))

        // Draw unmodified full square snapshot (preserves Apple's baked-in corner watermark untouched).
        let rect = CGRect(
            x: -drawSide / 2.0 - shiftX,
            y: -drawSide / 2.0 + shiftY,
            width: drawSide,
            height: drawSide
        )
        ctx.translateBy(x: 0, y: rect.minY + rect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(entry.image, in: rect)
        ctx.restoreGState()
        return 1
    }

    private func logMapStatsIfNeeded(kind: DashBasemapKind, drawn: Int) {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastMapStatsLogAt >= 1.0 else { return }
        lastMapStatsLogAt = now
        if kind.isRasterTileProvider {
            let s = tileFetcher.snapshotStats()
            DashAuditLogger.shared.log(
                "MAP",
                "provider=\(kind.cacheID) mode=cellular memHit=\(s.memHit) diskHit=\(s.diskHit) revalidated304=\(s.revalidated304) miss=\(s.miss) ok=\(s.ok) fail=\(s.fail) active=\(s.active) queued=\(s.queued) status=\(s.status) lastErr=\(s.lastErr) drawn=\(drawn)"
            )
        } else {
            let s = mapKitProvider.snapshotStats()
            DashAuditLogger.shared.log(
                "MAP",
                "provider=\(kind.cacheID) mode=mapkit memHit=\(drawn) diskHit=0 revalidated304=0 miss=\(drawn == 0 ? 1 : 0) ok=\(s.ok) fail=\(s.fail) active=\(s.active) queued=0 status=0 lastErr=\(s.lastErr) drawn=\(drawn)"
            )
        }
    }

    // MARK: 1b. Idle Dash Wallpaper (Clean Photo / Road — Zero Duplicate Speed)

    private func drawIdleWallpaperScreen(in ctx: CGContext, fullRect: CGRect, circle: CGRect, snapshot: TFTRenderSnapshot, palette: TFTPalette) {
        let usePhotoOverlay = (snapshot.idleWallpaperMode == .customPhoto && snapshot.idleWallpaperCGImage != nil)
        let primaryText: UIColor = usePhotoOverlay ? .white : palette.primaryText
        let secondaryText: UIColor = usePhotoOverlay ? UIColor(white: 0.90, alpha: 1) : palette.secondaryText

        if snapshot.idleWallpaperMode == .customPhoto, let img = snapshot.idleWallpaperCGImage {
            let imgW = CGFloat(img.width)
            let imgH = CGFloat(img.height)
            let baseScale = max(fullRect.width / max(1, imgW), fullRect.height / max(1, imgH))
            let scale = baseScale * CGFloat(max(1.0, min(2.5, snapshot.wallpaperZoom)))
            let drawW = imgW * scale
            let drawH = imgH * scale
            let panX = CGFloat(snapshot.wallpaperOffsetX) * fullRect.width * 0.35
            let panY = CGFloat(snapshot.wallpaperOffsetY) * fullRect.height * 0.35
            let drawRect = CGRect(
                x: fullRect.midX - drawW / 2.0 + panX,
                y: fullRect.midY - drawH / 2.0 - panY,
                width: drawW,
                height: drawH
            )
            ctx.saveGState()
            ctx.clip(to: fullRect)
            ctx.translateBy(x: 0, y: CGFloat(height))
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(img, in: drawRect)
            ctx.restoreGState()
            ctx.setFillColor(UIColor.black.withAlphaComponent(CGFloat(max(0.0, min(0.75, snapshot.wallpaperDimOpacity)))).cgColor)
            ctx.fill(fullRect)
        } else {
            let topColor: UIColor = snapshot.isLightTheme
                ? UIColor(red: 0.84, green: 0.91, blue: 0.98, alpha: 1)
                : UIColor(red: 0.05, green: 0.11, blue: 0.22, alpha: 1)
            if let grad = CGGradient(colorsSpace: colorSpace, colors: [topColor.cgColor, palette.background.cgColor] as CFArray, locations: [0.0, 1.0]) {
                ctx.drawLinearGradient(grad, start: CGPoint(x: fullRect.midX, y: fullRect.minY), end: CGPoint(x: fullRect.midX, y: fullRect.maxY), options: [])
            }
        }

        // Subtle bottom scrim so the bottom-aligned clock stays razor-sharp above the OEM Golden Line
        let scrimRect = CGRect(x: 0, y: fullRect.maxY - 122, width: fullRect.width, height: 122)
        if let scrim = bottomScrimGradient {
            ctx.drawLinearGradient(scrim, start: CGPoint(x: fullRect.midX, y: scrimRect.minY), end: CGPoint(x: fullRect.midX, y: scrimRect.maxY), options: [])
        }

        // Dark translucent pill scrim behind clock & weather so daylight sky wallpapers never wash out text
        let pillRect = CGRect(x: 96, y: fullRect.maxY - 88, width: fullRect.width - 192, height: 80)
        fillRoundedRect(ctx, rect: pillRect, radius: 18, color: UIColor.black.withAlphaComponent(0.62))
        ctx.setStrokeColor(UIColor.white.withAlphaComponent(0.16).cgColor)
        ctx.setLineWidth(1.0)
        ctx.addPath(UIBezierPath(roundedRect: pillRect, cornerRadius: 18).cgPath)
        ctx.strokePath()

        // Honor bike cluster 12h/24h preference (`03 08 = AA` -> 12h `04:01`, `55` -> 24h `16:01`)
        let comps = Calendar.current.dateComponents([.hour, .minute], from: snapshot.timestamp)
        let rawHour = comps.hour ?? 0
        let displayHour: Int
        if snapshot.bike.use12HourClock {
            let h12 = rawHour % 12
            displayHour = (h12 == 0) ? 12 : h12
        } else {
            displayHour = rawHour
        }
        let clockStr = String(format: "%02d:%02d", displayHour, comps.minute ?? 0)
        drawText(
            clockStr,
            in: CGRect(x: pillRect.minX + 12, y: fullRect.maxY - 84, width: pillRect.width - 24, height: 50),
            font: MargTypography.uiPoppins(44, weight: .bold),
            color: .white,
            alignment: .center
        )
        let tempVal: Int
        let tempUnit: String
        if snapshot.bike.useMetricUnits {
            tempVal = Int(snapshot.weather.temperatureC.rounded())
            tempUnit = "°C"
        } else {
            tempVal = Int((snapshot.weather.temperatureC * 9.0 / 5.0 + 32.0).rounded())
            tempUnit = "°F"
        }
        drawText(
            "Weather \(tempVal)\(tempUnit) • \(snapshot.weather.conditionLabel) • READY",
            in: CGRect(x: pillRect.minX + 8, y: fullRect.maxY - 30, width: pillRect.width - 16, height: 18),
            font: MargTypography.uiPoppins(11.5, weight: .semibold),
            color: UIColor(white: 0.92, alpha: 1.0),
            alignment: .center
        )
    }

    // MARK: 2. Music Screen (Full-Width Upper Dome + Crisp Vector Controls + Live Volume)

    private func drawMusicScreen(in ctx: CGContext, fullRect: CGRect, circle: CGRect, snapshot: TFTRenderSnapshot, palette: TFTPalette) {
        drawText("MUSIC", in: CGRect(x: 0, y: 24, width: fullRect.width, height: 16), font: MargTypography.uiPoppins(11, weight: .bold), color: palette.accentBlue, alignment: .center)

        let artRect = CGRect(x: 92, y: 66, width: 108, height: 108)
        ctx.saveGState()
        ctx.addPath(UIBezierPath(roundedRect: artRect, cornerRadius: 16).cgPath)
        ctx.clip()
        if let art = snapshot.albumArtCGImage {
            ctx.translateBy(x: 0, y: artRect.minY + artRect.maxY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(art, in: artRect)
        } else {
            ctx.setFillColor(palette.cardFill.cgColor)
            ctx.fill(artRect)
            drawText("♫", in: CGRect(x: artRect.minX, y: artRect.minY + 30, width: artRect.width, height: 48), font: MargTypography.uiPoppins(40, weight: .bold), color: palette.accentBlue, alignment: .center)
        }
        ctx.restoreGState()

        let textX: CGFloat = 216
        let textW: CGFloat = 232
        let title = snapshot.media.title.isEmpty ? "No Track Playing" : snapshot.media.title
        let artist = snapshot.media.artist.isEmpty ? "Select Music on Phone" : snapshot.media.artist
        let album = snapshot.media.album

        drawText(title, in: CGRect(x: textX, y: 78, width: textW, height: 26), font: MargTypography.uiPoppins(18, weight: .bold), color: palette.primaryText, alignment: .left)
        drawText(artist, in: CGRect(x: textX, y: 108, width: textW, height: 20), font: MargTypography.uiPoppins(14, weight: .semibold), color: palette.secondaryText, alignment: .left)
        if !album.isEmpty {
            drawText(album, in: CGRect(x: textX, y: 132, width: textW, height: 18), font: MargTypography.uiPoppins(11.5, weight: .regular), color: palette.mutedText, alignment: .left)
        }

        // Crisp text/vector controls (zero blue iOS emoji boxes) + live volume pill
        let barY: CGFloat = 210
        let prevRect = CGRect(x: 104, y: barY, width: 72, height: 28)
        let playRect = CGRect(x: 186, y: barY, width: 68, height: 28)
        let nextRect = CGRect(x: 264, y: barY, width: 72, height: 28)
        let volRect = CGRect(x: 346, y: barY, width: 78, height: 28)

        fillRoundedRect(ctx, rect: prevRect, radius: 14, color: palette.cardFill)
        fillRoundedRect(ctx, rect: playRect, radius: 14, color: UIColor(red: 0.13, green: 0.77, blue: 0.37, alpha: 1))
        fillRoundedRect(ctx, rect: nextRect, radius: 14, color: palette.cardFill)
        fillRoundedRect(ctx, rect: volRect, radius: 14, color: palette.accentBlue.withAlphaComponent(0.20))

        drawText("< Prev", in: prevRect.offsetBy(dx: 0, dy: 6), font: MargTypography.uiPoppins(11, weight: .bold), color: palette.primaryText, alignment: .center)
        drawText(snapshot.media.isPlaying ? "Pause" : "Play", in: playRect.offsetBy(dx: 0, dy: 6), font: MargTypography.uiPoppins(11, weight: .bold), color: .black, alignment: .center)
        drawText("Next >", in: nextRect.offsetBy(dx: 0, dy: 6), font: MargTypography.uiPoppins(11, weight: .bold), color: palette.primaryText, alignment: .center)
        drawText("Vol \(snapshot.volumePercent)%", in: volRect.offsetBy(dx: 0, dy: 6), font: MargTypography.uiPoppins(10.5, weight: .bold), color: palette.accentBlue, alignment: .center)

        drawText("Up/Down: Volume  •  Left/Right: Song  •  Home: Menu", in: CGRect(x: 40, y: fullRect.maxY - 30, width: fullRect.width - 80, height: 14), font: MargTypography.uiPoppins(9.5, weight: .medium), color: palette.mutedText, alignment: .center)
    }

    // MARK: 3. Phone Screen (Incoming / Recent / Missed Calls Tabs + Joystick Hints)

    private func drawPhoneScreen(in ctx: CGContext, circle: CGRect, snapshot: TFTRenderSnapshot, palette: TFTPalette) {
        let fullW = CGFloat(width)

        // Sub-Tab Pill Bar: Incoming | Recent | Missed (N)
        let tabY: CGFloat = 24
        let tabH: CGFloat = 22
        let missedTitle = snapshot.missedCallsCount > 0 ? "Missed (\(snapshot.missedCallsCount))" : "Missed"
        let tabs: [(MargPhoneSubTab, String, CGRect)] = [
            (.incoming, "Incoming", CGRect(x: 112, y: tabY, width: 92, height: tabH)),
            (.recent, "Recent", CGRect(x: 212, y: tabY, width: 88, height: tabH)),
            (.missed, missedTitle, CGRect(x: 308, y: tabY, width: 106, height: tabH))
        ]
        for (tab, label, rect) in tabs {
            let active = (snapshot.phoneSubTab == tab)
            let bg: UIColor
            let fg: UIColor
            if tab == .missed {
                bg = active ? UIColor(red: 0.94, green: 0.27, blue: 0.27, alpha: 1) : UIColor(red: 0.94, green: 0.27, blue: 0.27, alpha: 0.20)
                fg = active ? .white : UIColor(red: 0.99, green: 0.65, blue: 0.65, alpha: 1)
            } else {
                bg = active ? UIColor(red: 0.13, green: 0.77, blue: 0.37, alpha: 1) : palette.cardFill
                fg = active ? .black : palette.primaryText
            }
            fillRoundedRect(ctx, rect: rect, radius: 11, color: bg)
            drawText(label, in: rect.offsetBy(dx: 0, dy: 4), font: MargTypography.uiPoppins(10.5, weight: .bold), color: fg, alignment: .center)
        }

        switch snapshot.phoneSubTab {
        case .incoming:
            switch snapshot.callStatus {
            case .idle:
                drawText("No Active Call", in: CGRect(x: 60, y: 116, width: fullW - 120, height: 28), font: MargTypography.uiPoppins(21, weight: .bold), color: palette.primaryText, alignment: .center)
                drawText("Recent: \(snapshot.recentCalls.count)  •  Missed: \(snapshot.missedCallsCount)", in: CGRect(x: 60, y: 152, width: fullW - 120, height: 20), font: MargTypography.uiPoppins(12.5, weight: .medium), color: palette.mutedText, alignment: .center)

            case .incoming(let name, let number, _), .active(let name, let number, _):
                let isIncoming: Bool = {
                    if case .incoming = snapshot.callStatus { return true }
                    return false
                }()
                drawText(isIncoming ? "INCOMING CALL" : "ACTIVE CALL", in: CGRect(x: 60, y: 66, width: fullW - 120, height: 18), font: MargTypography.uiPoppins(12, weight: .bold), color: isIncoming ? UIColor(red: 0.13, green: 0.77, blue: 0.37, alpha: 1) : palette.accentBlue, alignment: .center)
                drawText(name, in: CGRect(x: 60, y: 92, width: fullW - 120, height: 30), font: MargTypography.uiPoppins(22, weight: .bold), color: palette.primaryText, alignment: .center)
                if !number.isEmpty {
                    drawText(number, in: CGRect(x: 60, y: 124, width: fullW - 120, height: 20), font: MargTypography.uiPoppins(13, weight: .medium), color: palette.secondaryText, alignment: .center)
                }

                let ansRect = CGRect(x: fullW / 2 - 114, y: 168, width: 106, height: 34)
                let rejRect = CGRect(x: fullW / 2 + 8, y: 168, width: 106, height: 34)
                fillRoundedRect(ctx, rect: ansRect, radius: 17, color: UIColor(red: 0.13, green: 0.77, blue: 0.37, alpha: 1))
                fillRoundedRect(ctx, rect: rejRect, radius: 17, color: UIColor(red: 0.94, green: 0.27, blue: 0.27, alpha: 1))
                drawText("▲ UP Answer", in: ansRect.offsetBy(dx: 0, dy: 8), font: MargTypography.uiPoppins(11, weight: .bold), color: .black, alignment: .center)
                drawText("▼ DN Reject", in: rejRect.offsetBy(dx: 0, dy: 8), font: MargTypography.uiPoppins(11, weight: .bold), color: .white, alignment: .center)
            }

        case .recent, .missed:
            let items = (snapshot.phoneSubTab == .missed) ? snapshot.missedCalls : snapshot.recentCalls
            if items.isEmpty {
                let emptyMsg = (snapshot.phoneSubTab == .missed) ? "No Missed Calls" : "No Recent Calls Yet"
                drawText(emptyMsg, in: CGRect(x: 60, y: 126, width: fullW - 120, height: 26), font: MargTypography.uiPoppins(17, weight: .bold), color: palette.primaryText, alignment: .center)
                drawText("Calls received during rides appear here", in: CGRect(x: 60, y: 158, width: fullW - 120, height: 18), font: MargTypography.uiPoppins(11.5, weight: .medium), color: palette.mutedText, alignment: .center)
            } else {
                let visible = Array(items.prefix(4))
                let selectedIdx = min(max(0, snapshot.phoneListCursor), visible.count - 1)
                let startY: CGFloat = 62
                let rowH: CGFloat = 40
                let rowGap: CGFloat = 6
                for (i, item) in visible.enumerated() {
                    let rowRect = CGRect(x: 92, y: startY + CGFloat(i) * (rowH + rowGap), width: fullW - 184, height: rowH)
                    let isSelected = (i == selectedIdx)
                    let fillCol: UIColor = isSelected
                        ? (item.isMissed ? UIColor(red: 0.94, green: 0.27, blue: 0.27, alpha: 0.28) : palette.accentBlue.withAlphaComponent(0.28))
                        : palette.cardFill
                    fillRoundedRect(ctx, rect: rowRect, radius: 12, color: fillCol)
                    if isSelected {
                        ctx.setStrokeColor((item.isMissed ? UIColor.systemRed : palette.accentBlue).cgColor)
                        ctx.setLineWidth(1.5)
                        ctx.addPath(UIBezierPath(roundedRect: rowRect, cornerRadius: 12).cgPath)
                        ctx.strokePath()
                    }
                    let prefix = item.isMissed ? "✕ " : (item.isOutgoing ? "↗ " : "↙ ")
                    let nameColor: UIColor = item.isMissed ? UIColor(red: 0.99, green: 0.65, blue: 0.65, alpha: 1) : palette.primaryText
                    drawText(prefix + item.callerName, in: CGRect(x: rowRect.minX + 12, y: rowRect.minY + 11, width: rowRect.width - 94, height: 18), font: MargTypography.uiPoppins(12.5, weight: .bold), color: nameColor, alignment: .left)
                    drawText(item.relativeTimeLabel, in: CGRect(x: rowRect.maxX - 78, y: rowRect.minY + 12, width: 66, height: 16), font: MargTypography.uiPoppins(10.5, weight: .semibold), color: palette.mutedText, alignment: .right)
                }
            }
        }

        drawText("◀/▶ Tabs  •  ▲/▼ Scroll  •  ● Call Back  •  ⌂ Menu", in: CGRect(x: 40, y: CGFloat(height) - 26, width: fullW - 80, height: 14), font: MargTypography.uiPoppins(9.5, weight: .medium), color: palette.mutedText, alignment: .center)
    }

    // MARK: 4. Weather Screen (iOS Weather Live Atmospheric Effects)

    private func drawWeatherScreen(in ctx: CGContext, fullRect: CGRect, circle: CGRect, snapshot: TFTRenderSnapshot, palette: TFTPalette) {
        let w = snapshot.weather
        let condLower = w.conditionLabel.lowercased()
        let isStorm = condLower.contains("storm")
        let isRain = isStorm || condLower.contains("rain") || w.rainChancePercent >= 50
        let isFog = condLower.contains("fog")
        let isCloudy = condLower.contains("cloud") || condLower.contains("overcast")

        // 1. Dynamic iOS Weather sky gradient full-bleed across 526x300
        let topCol: UIColor
        let botCol: UIColor
        if isStorm {
            topCol = UIColor(red: 0.12, green: 0.11, blue: 0.29, alpha: 1)
            botCol = UIColor(red: 0.04, green: 0.05, blue: 0.09, alpha: 1)
        } else if isRain {
            topCol = UIColor(red: 0.12, green: 0.23, blue: 0.37, alpha: 1)
            botCol = UIColor(red: 0.06, green: 0.09, blue: 0.16, alpha: 1)
        } else if isFog {
            topCol = UIColor(red: 0.39, green: 0.45, blue: 0.55, alpha: 1)
            botCol = UIColor(red: 0.20, green: 0.25, blue: 0.33, alpha: 1)
        } else if isCloudy {
            topCol = UIColor(red: 0.28, green: 0.33, blue: 0.41, alpha: 1)
            botCol = UIColor(red: 0.12, green: 0.16, blue: 0.23, alpha: 1)
        } else {
            topCol = UIColor(red: 0.01, green: 0.52, blue: 0.78, alpha: 1)
            botCol = UIColor(red: 0.11, green: 0.31, blue: 0.85, alpha: 1)
        }

        if let grad = CGGradient(colorsSpace: colorSpace, colors: [topCol.cgColor, botCol.cgColor] as CFArray, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: fullRect.midX, y: fullRect.minY), end: CGPoint(x: fullRect.midX, y: fullRect.maxY), options: [])
        }

        // 2. Polished multi-layer CoreGraphics atmospheric particles (screen-off safe)
        let phaseFast = CGFloat(frameTick % 40) / 40.0
        let phaseSlow = CGFloat(frameTick % 90) / 90.0
        ctx.saveGState()
        if isRain {
            // Overhead storm cloud canopy
            ctx.setFillColor(UIColor(red: 0.06, green: 0.09, blue: 0.16, alpha: 0.48).cgColor)
            ctx.fillEllipse(in: CGRect(x: circle.minX + 12, y: circle.minY - 12, width: 170, height: 58))
            ctx.fillEllipse(in: CGRect(x: circle.midX - 18, y: circle.minY - 4, width: 160, height: 52))

            // Background slower rain layer
            ctx.setStrokeColor(UIColor(red: 0.73, green: 0.90, blue: 0.99, alpha: 0.35).cgColor)
            ctx.setLineWidth(1.1)
            ctx.setLineCap(.round)
            let slowCount = isStorm ? 14 : 10
            for i in 0..<slowCount {
                let fx = CGFloat(i) / CGFloat(slowCount)
                let p = (phaseSlow + fx * 1.9).truncatingRemainder(dividingBy: 1.0)
                let x = circle.minX + 26 + fx * (circle.width - 52) - p * 18
                let y = circle.minY + p * circle.height
                ctx.move(to: CGPoint(x: x, y: y))
                ctx.addLine(to: CGPoint(x: x - 3.5, y: y + 12))
            }
            ctx.strokePath()

            // Foreground faster shimmering rain layer
            ctx.setStrokeColor(UIColor(red: 0.88, green: 0.95, blue: 1.0, alpha: 0.78).cgColor)
            ctx.setLineWidth(1.7)
            let fastCount = isStorm ? 18 : 13
            for i in 0..<fastCount {
                let fx = CGFloat(i) / CGFloat(fastCount)
                let p = (phaseFast + fx * 1.5).truncatingRemainder(dividingBy: 1.0)
                let x = circle.minX + 22 + fx * (circle.width - 44) - p * 26
                let y = circle.minY + p * circle.height
                ctx.move(to: CGPoint(x: x, y: y))
                ctx.addLine(to: CGPoint(x: x - 5.2, y: y + 20))
            }
            ctx.strokePath()

            // Forked storm lightning bolt + sky bloom
            if isStorm && (frameTick % 48 == 0 || frameTick % 48 == 2) {
                ctx.setFillColor(UIColor(red: 0.88, green: 0.91, blue: 1.0, alpha: 0.30).cgColor)
                ctx.fill(fullRect)
                ctx.setStrokeColor(UIColor.white.withAlphaComponent(0.92).cgColor)
                ctx.setLineWidth(2.2)
                ctx.move(to: CGPoint(x: circle.midX + 24, y: circle.minY + 18))
                ctx.addLine(to: CGPoint(x: circle.midX + 10, y: circle.minY + 56))
                ctx.addLine(to: CGPoint(x: circle.midX + 22, y: circle.minY + 60))
                ctx.addLine(to: CGPoint(x: circle.midX + 4, y: circle.minY + 104))
                ctx.strokePath()
            }
        } else if isFog || isCloudy {
            let driftA = CGFloat(sin(Double(phaseSlow) * .pi * 2.0) * 16.0)
            let driftB = CGFloat(cos(Double(phaseSlow) * .pi * 2.0) * 14.0)
            ctx.setFillColor(UIColor.white.withAlphaComponent(isFog ? 0.26 : 0.22).cgColor)
            ctx.fillEllipse(in: CGRect(x: circle.minX + 20 + driftA, y: circle.minY + 26, width: 155, height: 50))
            ctx.setFillColor(UIColor(white: 0.85, alpha: isFog ? 0.22 : 0.16).cgColor)
            ctx.fillEllipse(in: CGRect(x: circle.midX - 28 - driftB, y: circle.minY + 62, width: 145, height: 44))
            if isFog {
                ctx.setFillColor(UIColor.white.withAlphaComponent(0.18).cgColor)
                ctx.fillEllipse(in: CGRect(x: circle.minX + 16 - driftA, y: circle.maxY - 88, width: 220, height: 46))
            }
        } else {
            // Clear sky volumetric sun bloom + soft rays
            let pulse = 1.0 + CGFloat(sin(Double(phaseSlow) * .pi * 2.0)) * 0.08
            let sunCenter = CGPoint(x: circle.maxX - 78, y: circle.minY + 52)
            let outerR: CGFloat = 68 * pulse
            if let sunGrad = sunBloomGradient {
                ctx.drawRadialGradient(
                    sunGrad,
                    startCenter: sunCenter,
                    startRadius: 4,
                    endCenter: sunCenter,
                    endRadius: outerR,
                    options: []
                )
            }
            // Signature iOS Weather diagonal lens-flare bokeh circles
            ctx.setFillColor(UIColor.white.withAlphaComponent(0.18).cgColor)
            ctx.fillEllipse(in: CGRect(x: circle.midX + 18, y: circle.minY + 86, width: 28, height: 28))
            ctx.fillEllipse(in: CGRect(x: circle.midX - 24, y: circle.minY + 128, width: 16, height: 16))
            ctx.setFillColor(UIColor.white.withAlphaComponent(0.10).cgColor)
            ctx.fillEllipse(in: CGRect(x: circle.minX + 54, y: circle.maxY - 92, width: 38, height: 38))
        }
        ctx.restoreGState()

        // 3. Crisp iOS Weather foreground typography & metric tiles
        drawCenteredText("WEATHER", y: circle.minY + 26, circle: circle, font: MargTypography.uiPoppins(10, weight: .semibold), color: UIColor(white: 0.92, alpha: 0.88))
        drawCenteredText("\(Int(w.temperatureC.rounded()))°", y: circle.minY + 52, circle: circle, font: MargTypography.uiPoppins(48, weight: .bold), color: .white)
        drawCenteredText(w.conditionLabel, y: circle.minY + 114, circle: circle, font: MargTypography.uiPoppins(14.5, weight: .semibold), color: UIColor(white: 0.96, alpha: 1))

        let tileY = circle.minY + 150
        let tileW: CGFloat = 68
        let tileH: CGFloat = 54
        let gap: CGFloat = 8
        let startX = circle.midX - (tileW * 3 + gap * 2) / 2.0
        let tileBg = UIColor.black.withAlphaComponent(0.30)

        let metrics: [(String, String)] = [
            ("RAIN", "\(w.rainChancePercent)%"),
            ("WIND", "\(Int(w.windSpeedKmh)) km/h"),
            ("UV", String(format: "%.0f", w.uvIndex))
        ]
        for (idx, m) in metrics.enumerated() {
            let r = CGRect(x: startX + CGFloat(idx) * (tileW + gap), y: tileY, width: tileW, height: tileH)
            fillRoundedRect(ctx, rect: r, radius: 11, color: tileBg)
            ctx.setStrokeColor(UIColor.white.withAlphaComponent(0.18).cgColor)
            ctx.setLineWidth(1.0)
            ctx.addPath(UIBezierPath(roundedRect: r, cornerRadius: 11).cgPath)
            ctx.strokePath()
            drawText(m.0, in: CGRect(x: r.minX, y: r.minY + 6, width: r.width, height: 14), font: MargTypography.uiPoppins(9, weight: .semibold), color: UIColor(white: 0.78, alpha: 1), alignment: .center)
            drawText(m.1, in: CGRect(x: r.minX, y: r.minY + 21, width: r.width, height: 18), font: MargTypography.uiPoppins(12, weight: .bold), color: .white, alignment: .center)
            if isRain {
                // Signature iOS Weather glistening raindrops perched on top edge of metric cards
                ctx.setFillColor(UIColor(red: 0.85, green: 0.95, blue: 1.0, alpha: 0.85).cgColor)
                ctx.fillEllipse(in: CGRect(x: r.minX + 12, y: r.minY - 2, width: 5, height: 3.5))
                ctx.fillEllipse(in: CGRect(x: r.maxX - 18, y: r.minY - 2, width: 4.5, height: 3.2))
            }
            if idx == 2 {
                // 5-color iOS UV spectrum bar + position dot
                let bar = CGRect(x: r.minX + 8, y: r.maxY - 9, width: r.width - 16, height: 3.5)
                ctx.saveGState()
                ctx.addPath(UIBezierPath(roundedRect: bar, cornerRadius: 2).cgPath)
                ctx.clip()
                if let uvGrad = uvSpectrumGradient {
                    ctx.drawLinearGradient(uvGrad, start: CGPoint(x: bar.minX, y: bar.midY), end: CGPoint(x: bar.maxX, y: bar.midY), options: [])
                }
                ctx.restoreGState()
                let uvFrac = CGFloat(max(0.0, min(1.0, w.uvIndex / 11.0)))
                let dotX = bar.minX + uvFrac * bar.width
                ctx.setFillColor(UIColor.white.cgColor)
                ctx.fillEllipse(in: CGRect(x: dotX - 3, y: bar.midY - 3, width: 6, height: 6))
            }
        }
    }

    // MARK: 5. OBD-II & OSM Maps Vehicle Telemetry Screen (Zero When OBD Disconnected)

    private func drawOBDScreen(in ctx: CGContext, fullRect: CGRect, circle: CGRect, snapshot: TFTRenderSnapshot, palette: TFTPalette) {
        let connected = snapshot.obd.isConnected
        let header = connected ? "OBD-II  •  CONNECTED" : "OBD-II  •  NOT CONNECTED"
        drawText(header, in: CGRect(x: 0, y: 24, width: fullRect.width, height: 16), font: MargTypography.uiPoppins(11, weight: .bold), color: connected ? UIColor(red: 0.13, green: 0.77, blue: 0.37, alpha: 1) : palette.mutedText, alignment: .center)

        let rpm = connected ? snapshot.obd.rpm : 0
        let coolant = connected ? snapshot.obd.coolantTempC : 0
        let batt = connected ? snapshot.obd.batteryVoltage : 0
        let throttle = connected ? snapshot.obd.throttlePercent : 0
        let fuel = connected ? snapshot.obd.fuelLevelPercent : 0

        let rpmColor: UIColor = rpm >= 7500
            ? UIColor(red: 0.86, green: 0.15, blue: 0.15, alpha: 1)
            : (rpm >= 4700 ? UIColor(red: 0.92, green: 0.35, blue: 0.05, alpha: 1) : palette.primaryText)

        drawText("\(Int(rpm)) RPM", in: CGRect(x: 0, y: 52, width: fullRect.width, height: 34), font: MargTypography.uiPoppins(28, weight: .bold), color: rpmColor, alignment: .center)
        drawText("Coolant \(Int(coolant))°C  •  \(String(format: "%.1fV", batt))  •  Thr \(Int(throttle))%  •  Fuel \(Int(fuel))%", in: CGRect(x: 40, y: 96, width: fullRect.width - 80, height: 20), font: MargTypography.uiPoppins(12.5, weight: .semibold), color: palette.secondaryText, alignment: .center)

        let osmRect = CGRect(x: 92, y: 140, width: fullRect.width - 184, height: 74)
        fillRoundedRect(ctx, rect: osmRect, radius: 14, color: palette.cardFill)
        let limitStr = snapshot.osmRoad.postedSpeedLimitKmh.map { "\($0) km/h" } ?? "--"
        drawText("OSM: \(snapshot.osmRoad.roadName) • Max \(limitStr)", in: CGRect(x: osmRect.minX + 8, y: osmRect.minY + 10, width: osmRect.width - 16, height: 18), font: MargTypography.uiPoppins(11.5, weight: .semibold), color: UIColor(red: 0.09, green: 0.64, blue: 0.29, alpha: 1), alignment: .center)
        drawText("\(snapshot.osmRoad.roadSurface) • Elev \(snapshot.osmRoad.elevationMeters)m", in: CGRect(x: osmRect.minX + 8, y: osmRect.minY + 32, width: osmRect.width - 16, height: 16), font: MargTypography.uiPoppins(11, weight: .medium), color: palette.primaryText, alignment: .center)
        if let fuelPoi = snapshot.osmRoad.nearestFuelLabel {
            drawText(fuelPoi, in: CGRect(x: osmRect.minX + 8, y: osmRect.minY + 50, width: osmRect.width - 16, height: 16), font: MargTypography.uiPoppins(10.5, weight: .regular), color: palette.mutedText, alignment: .center)
        }
    }

    // MARK: 6. TPMS Screen (32 PSI Recommended Baseline + PSI/bar Toggle)

    private func drawTPMSScreen(in ctx: CGContext, circle: CGRect, snapshot: TFTRenderSnapshot, palette: TFTPalette) {
        let unitLabel = snapshot.showTPMSInBar ? "bar" : "PSI"
        drawCenteredText("TPMS (\(unitLabel))", y: circle.minY + 24, circle: circle, font: MargTypography.uiPoppins(11, weight: .bold), color: palette.accentBlue)

        let leftBox = CGRect(x: circle.minX + 26, y: circle.minY + 72, width: 112, height: 112)
        let rightBox = CGRect(x: circle.midX + 7, y: circle.minY + 72, width: 112, height: 112)
        drawTPMSCard(in: ctx, rect: leftBox, title: "FRONT", reading: snapshot.frontTPMS, alert: snapshot.frontAlert, showBar: snapshot.showTPMSInBar, palette: palette)
        drawTPMSCard(in: ctx, rect: rightBox, title: "REAR", reading: snapshot.rearTPMS, alert: snapshot.rearAlert, showBar: snapshot.showTPMSInBar, palette: palette)

        drawCenteredText("Recommended: \(Int(snapshot.recommendedPSI)) PSI (±2 Normal)", y: circle.maxY - 58, circle: circle, font: MargTypography.uiPoppins(11, weight: .medium), color: palette.mutedText)
    }

    private func drawTPMSCard(in ctx: CGContext, rect: CGRect, title: String, reading: TPMSReading?, alert: TPMSAlertLevel, showBar: Bool, palette: TFTPalette) {
        let accent = tpmsColor(for: alert)
        fillRoundedRect(ctx, rect: rect, radius: 14, color: accent.withAlphaComponent(0.16))
        ctx.setStrokeColor(accent.cgColor)
        ctx.setLineWidth(2.0)
        ctx.addPath(UIBezierPath(roundedRect: rect, cornerRadius: 14).cgPath)
        ctx.strokePath()

        drawText(title, in: CGRect(x: rect.minX, y: rect.minY + 10, width: rect.width, height: 16), font: MargTypography.uiPoppins(11, weight: .semibold), color: palette.secondaryText, alignment: .center)
        let valStr: String
        if let r = reading {
            valStr = showBar ? String(format: "%.2f", r.pressureBar) : String(format: "%.1f", r.pressurePSI)
        } else {
            valStr = "0.0"
        }
        drawText(valStr, in: CGRect(x: rect.minX, y: rect.minY + 32, width: rect.width, height: 34), font: MargTypography.uiPoppins(28, weight: .bold), color: accent, alignment: .center)
        let unit = showBar ? "bar" : "PSI"
        let sub = reading.map { String(format: "%@ • %d°C", unit, Int($0.temperatureC.rounded())) } ?? "\(unit) • Waiting"
        drawText(sub, in: CGRect(x: rect.minX, y: rect.minY + 76, width: rect.width, height: 16), font: MargTypography.uiPoppins(10, weight: .medium), color: palette.secondaryText, alignment: .center)
    }

    // MARK: Priority Overlays

    private func drawIncomingCallOverlay(in ctx: CGContext, circle: CGRect, status: MargCallStatus) {
        guard case .incoming(let name, _, _) = status else { return }
        let pill = CGRect(x: circle.minX + 34, y: circle.minY + 34, width: circle.width - 68, height: 42)
        fillRoundedRect(ctx, rect: pill, radius: 21, color: UIColor(red: 0.08, green: 0.52, blue: 0.25, alpha: 0.96))
        drawText("Call: \(name)  ▲Ans ▼Rej", in: pill.offsetBy(dx: 0, dy: 12), font: MargTypography.uiPoppins(11, weight: .bold), color: .white, alignment: .center)
    }

    private func drawTPMSFlashOverlay(
        in ctx: CGContext,
        fullRect: CGRect,
        alert: (wheel: TireWheel, reading: TPMSReading, level: TPMSAlertLevel),
        recommendedPSI: Double,
        flashOn: Bool
    ) {
        let color = tpmsColor(for: alert.level)
        let tintBg: UIColor = alert.level.isCriticalRed
            ? UIColor(red: 0.27, green: 0.04, blue: 0.04, alpha: 0.68)
            : UIColor(red: 0.28, green: 0.12, blue: 0.02, alpha: 0.62)

        // Translucent tinted upper-dome fill (lets underlying map show softly through)
        ctx.saveGState()
        ctx.setFillColor(tintBg.cgColor)
        ctx.fill(fullRect)

        // Exact bezel-hugging pulsing circular arch (center (263, 263), radius 254, 169° -> 371°)
        let center = CGPoint(x: fullRect.midX, y: 263.0)
        let radius: CGFloat = 254.0
        let archAlpha: CGFloat = flashOn ? 1.0 : 0.28
        ctx.setStrokeColor(color.withAlphaComponent(archAlpha).cgColor)
        ctx.setLineWidth(11.0)
        ctx.setLineCap(.round)
        ctx.addArc(
            center: center,
            radius: radius,
            startAngle: CGFloat(172.0 * .pi / 180.0),
            endAngle: CGFloat(368.0 * .pi / 180.0),
            clockwise: false
        )
        ctx.strokePath()
        ctx.restoreGState()

        // Crisp centered warning content (never fades out during flash)
        let delta = alert.reading.pressurePSI - recommendedPSI
        let deltaStr = String(format: "%+.1f PSI", delta)
        drawText(alert.level.alertTitle.uppercased(), in: CGRect(x: 60, y: 74, width: fullRect.width - 120, height: 18), font: MargTypography.uiPoppins(12, weight: .bold), color: color, alignment: .center)
        drawText(deltaStr, in: CGRect(x: 60, y: 98, width: fullRect.width - 120, height: 42), font: MargTypography.uiPoppins(36, weight: .bold), color: .white, alignment: .center)
        let detail = String(format: "%@ TIRE: %.1f PSI (Rec %d PSI)", alert.wheel.rawValue.uppercased(), alert.reading.pressurePSI, Int(recommendedPSI))
        drawText(detail, in: CGRect(x: 60, y: 148, width: fullRect.width - 120, height: 18), font: MargTypography.uiPoppins(12.5, weight: .semibold), color: UIColor(white: 0.94, alpha: 1), alignment: .center)

        let pill = CGRect(x: 158, y: 178, width: 210, height: 26)
        fillRoundedRect(ctx, rect: pill, radius: 13, color: color)
        let actionTxt = alert.level.isCriticalRed ? "PULL OVER & CHECK TIRE" : "CHECK TIRE PRESSURE"
        drawText(actionTxt, in: pill.offsetBy(dx: 0, dy: 5), font: MargTypography.uiPoppins(10.5, weight: .bold), color: alert.level.isCriticalRed ? .white : .black, alignment: .center)
    }

    private func drawRPMEdgeIndicatorRing(in ctx: CGContext, fullRect: CGRect, rpm: Double, flashOn: Bool, trackColor: UIColor) {
        let maxRPM = 9000.0
        let clamped = max(0.0, min(maxRPM, rpm))
        let frac = clamped / maxRPM
        let isRedline = clamped >= 8000.0

        // Exact physical Himalayan 450 upper-dome bezel arch (center (263, 263), radius 254):
        // Sweeps cleanly from 186° (left bezel above Golden Line) over 270° (top center) to 354° (right bezel).
        let center = CGPoint(x: fullRect.midX, y: 263.0)
        let radius: CGFloat = 254.0
        let startDeg = 186.0
        let sweepDeg = 168.0
        let startRad = CGFloat(startDeg * .pi / 180.0)
        let endTrackRad = CGFloat((startDeg + sweepDeg) * .pi / 180.0)

        ctx.saveGState()
        ctx.setLineCap(.round)

        // Subtle continuous background track hugging the physical bezel
        ctx.setLineWidth(6.5)
        ctx.setStrokeColor(trackColor.cgColor)
        ctx.addArc(center: center, radius: radius, startAngle: startRad, endAngle: endTrackRad, clockwise: false)
        ctx.strokePath()

        guard frac > 0.005 else {
            ctx.restoreGState()
            return
        }

        // Smooth continuous Green -> Orange (@ 4,700) -> Red (@ 7,500) arch with seamless overlap
        let activeSweep = sweepDeg * frac
        let steps = max(24, Int((activeSweep / 1.5).rounded(.up)))
        let alpha: CGFloat = (isRedline && !flashOn) ? 0.45 : 1.0
        ctx.setLineWidth(7.0)
        ctx.setLineCap(.butt)

        let sX = center.x + radius * cos(startRad)
        let sY = center.y + radius * sin(startRad)
        ctx.setFillColor(fluidRPMColor(at: 0).withAlphaComponent(alpha).cgColor)
        ctx.fillEllipse(in: CGRect(x: sX - 3.5, y: sY - 3.5, width: 7, height: 7))

        for i in 0..<steps {
            let t0 = Double(i) / Double(steps)
            let t1 = Double(i + 1) / Double(steps)
            let globalT = ((t0 + t1) * 0.5) * frac
            let a0 = CGFloat((startDeg + activeSweep * t0) * .pi / 180.0)
            let a1 = CGFloat((startDeg + min(activeSweep, activeSweep * t1 + 0.45)) * .pi / 180.0)

            let color = fluidRPMColor(at: globalT).withAlphaComponent(alpha)
            ctx.setStrokeColor(color.cgColor)
            ctx.addArc(center: center, radius: radius, startAngle: a0, endAngle: a1, clockwise: false)
            ctx.strokePath()
        }

        // Crisp glowing leading tip indicator dot
        let tipRad = CGFloat((startDeg + activeSweep) * .pi / 180.0)
        let tipX = center.x + radius * cos(tipRad)
        let tipY = center.y + radius * sin(tipRad)
        let tipColor = fluidRPMColor(at: frac).withAlphaComponent(alpha)
        ctx.setFillColor(tipColor.withAlphaComponent(0.35).cgColor)
        ctx.fillEllipse(in: CGRect(x: tipX - 6.5, y: tipY - 6.5, width: 13, height: 13))
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.fillEllipse(in: CGRect(x: tipX - 3.2, y: tipY - 3.2, width: 6.4, height: 6.4))

        ctx.restoreGState()
    }

    private func fluidRPMColor(at progress: Double) -> UIColor {
        let rpmVal = max(0.0, min(9000.0, progress * 9000.0))
        // 0 -> 4,400 RPM: Pure Vibrant Green (#22C55E)
        // 4,400 -> 4,700 RPM: Tight luminous Green -> Yellow -> Orange blend (no muddy olive)
        // 4,700 -> 7,200 RPM: Vivid Orange (#F97316) starting right at 4,700 RPM
        // 7,200 -> 7,500 RPM: Tight Orange -> Red blend
        // 7,500 -> 9,000 RPM: Vivid Red (#EF4444) starting right at 7,500 RPM
        if rpmVal < 4400.0 {
            return UIColor(red: 0.13, green: 0.77, blue: 0.37, alpha: 1.0)
        } else if rpmVal < 4700.0 {
            let t = (rpmVal - 4400.0) / 300.0
            if t < 0.5 {
                return lerpColor(from: (0.13, 0.77, 0.37), to: (0.98, 0.80, 0.08), t: CGFloat(t * 2.0))
            } else {
                return lerpColor(from: (0.98, 0.80, 0.08), to: (0.98, 0.45, 0.09), t: CGFloat((t - 0.5) * 2.0))
            }
        } else if rpmVal < 7200.0 {
            return UIColor(red: 0.98, green: 0.45, blue: 0.09, alpha: 1.0)
        } else if rpmVal < 7500.0 {
            let t = CGFloat((rpmVal - 7200.0) / 300.0)
            return lerpColor(from: (0.98, 0.45, 0.09), to: (0.94, 0.27, 0.27), t: t)
        } else {
            return UIColor(red: 0.94, green: 0.27, blue: 0.27, alpha: 1.0)
        }
    }

    private func lerpColor(from a: (CGFloat, CGFloat, CGFloat), to b: (CGFloat, CGFloat, CGFloat), t: CGFloat) -> UIColor {
        UIColor(
            red: a.0 + (b.0 - a.0) * t,
            green: a.1 + (b.1 - a.1) * t,
            blue: a.2 + (b.2 - a.2) * t,
            alpha: 1.0
        )
    }

    // MARK: Drawing Helpers

    private func tpmsColor(for level: TPMSAlertLevel) -> UIColor {
        switch level {
        case .normalGreen: return UIColor(red: 0.13, green: 0.77, blue: 0.37, alpha: 1)
        case .lowOrange, .overOrange: return UIColor(red: 0.98, green: 0.57, blue: 0.24, alpha: 1)
        case .criticalLowRed, .criticalOverRed: return UIColor(red: 0.94, green: 0.27, blue: 0.27, alpha: 1)
        }
    }

    private func maneuverArrowGlyph(_ dir: TFTManeuverDirection) -> String {
        switch dir {
        case .straight: return "↑"
        case .slightLeft: return "↖"
        case .left: return "←"
        case .sharpLeft: return "↙"
        case .slightRight: return "↗"
        case .right: return "→"
        case .sharpRight: return "↘"
        case .uTurn: return "↶"
        case .roundabout: return "↻"
        case .arrive: return "⚑"
        }
    }

    private func fillRoundedRect(_ ctx: CGContext, rect: CGRect, radius: CGFloat, color: UIColor) {
        ctx.setFillColor(color.cgColor)
        ctx.addPath(UIBezierPath(roundedRect: rect, cornerRadius: radius).cgPath)
        ctx.fillPath()
    }

    private func drawCenteredText(_ text: String, y: CGFloat, circle: CGRect, font: UIFont, color: UIColor) {
        let rect = CGRect(x: circle.minX + 18, y: y, width: circle.width - 36, height: font.lineHeight + 4)
        drawText(text, in: rect, font: font, color: color, alignment: .center)
    }

    private static func makeParagraphStyle(_ alignment: NSTextAlignment) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        return style.copy() as! NSParagraphStyle
    }

    private func drawText(_ text: String, in rect: CGRect, font: UIFont, color: UIColor, alignment: NSTextAlignment) {
        let style: NSParagraphStyle
        switch alignment {
        case .left: style = Self.leftParagraphStyle
        case .right: style = Self.rightParagraphStyle
        default: style = Self.centerParagraphStyle
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: style
        ]
        (text as NSString).draw(in: rect, withAttributes: attrs)
    }
}
