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

public final class TFTDisplayEngine: @unchecked Sendable {
    private let renderQueue = DispatchQueue(label: "com.marg.tft.render", qos: .userInteractive)
    private let width: Int = K1GConstants.videoWidth
    private let height: Int = K1GConstants.videoHeight
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    private var pixelBufferPool: CVPixelBufferPool?
    private var timer: DispatchSourceTimer?
    private var isRunning: Bool = false
    private var currentFPS: Int = 15
    private var frameTick: Int = 0
    private var displayedRPM: Double = 0.0
    private let himalayanMarkerImage: CGImage?

    private let snapshotLock = NSLock()
    private var latestSnapshot = TFTRenderSnapshot()

    public var onFrameReady: ((CVPixelBuffer, Int) -> Void)?
    public var onProjectionLatchTick: (() -> Void)?

    public init() {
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

    public func updateThermalState(_ state: ProcessInfo.ThermalState) {
        let nextFPS: Int
        switch state {
        case .nominal: nextFPS = 15
        case .fair: nextFPS = 10
        case .serious, .critical: nextFPS = 6
        @unknown default: nextFPS = 10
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
                // Flip to UIKit top-left origin so UIGraphics/NSString drawing is crisp & natural.
                ctx.translateBy(x: 0, y: CGFloat(height))
                ctx.scaleBy(x: 1, y: -1)
                UIGraphicsPushContext(ctx)
                drawTFTFrame(in: ctx, snapshot: snap)
                UIGraphicsPopContext()
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        onFrameReady?(pb, currentFPS)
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

        // Verified Tripper Dash circular safe area: radius 142 px (284x284 centered)
        // with 12 px inner margin so all text/cards stay clear of bezel & OEM chrome.
        let safeDiameter: CGFloat = 284
        let circleRect = CGRect(
            x: (CGFloat(width) - safeDiameter) / 2.0,
            y: (CGFloat(height) - safeDiameter) / 2.0,
            width: safeDiameter,
            height: safeDiameter
        )

        switch snapshot.activeScreen {
        case .navigation:
            if snapshot.navigation.isNavigating {
                drawNavigationScreen(in: ctx, circle: circleRect, snapshot: snapshot, palette: palette)
            } else {
                drawIdleWallpaperScreen(in: ctx, fullRect: fullRect, circle: circleRect, snapshot: snapshot, palette: palette)
            }
        case .music:
            drawMusicScreen(in: ctx, circle: circleRect, snapshot: snapshot, palette: palette)
        case .phone:
            drawPhoneScreen(in: ctx, circle: circleRect, snapshot: snapshot, palette: palette)
        case .weather:
            drawWeatherScreen(in: ctx, fullRect: fullRect, circle: circleRect, snapshot: snapshot, palette: palette)
        case .obd:
            drawOBDScreen(in: ctx, circle: circleRect, snapshot: snapshot, palette: palette)
        case .tpms:
            drawTPMSScreen(in: ctx, circle: circleRect, snapshot: snapshot, palette: palette)
        }

        // Priority Overlay 1: Incoming call banner over any screen
        if snapshot.activeScreen != .phone, snapshot.callStatus.isVisible {
            drawIncomingCallOverlay(in: ctx, circle: circleRect, status: snapshot.callStatus)
        }

        // Priority Overlay 2: Symmetric 32 PSI TPMS Orange/Red Flash Alert Ring & Banner
        if let alert = snapshot.highestTPMSAlert {
            drawTPMSFlashOverlay(in: ctx, circle: circleRect, alert: alert, flashOn: snapshot.flashPhaseOn)
        } else {
            // Smooth fluid RPM edge indicator ring (exponentially smoothed across frames)
            let targetRPM = snapshot.obd.rpm > 0 ? snapshot.obd.rpm : Double(snapshot.bike.rpm)
            displayedRPM += (targetRPM - displayedRPM) * 0.28
            drawRPMEdgeIndicatorRing(in: ctx, circle: circleRect, rpm: displayedRPM, flashOn: snapshot.flashPhaseOn, trackColor: palette.rpmTrack)
        }
    }

    // MARK: 1. Navigation Screen (Dark OLED)

    private func drawNavigationScreen(in ctx: CGContext, circle: CGRect, snapshot: TFTRenderSnapshot, palette: TFTPalette) {
        let nav = snapshot.navigation

        // Top header: GPS dot + screen name + OSM speed limit badge (inset clear of RPM edge ring)
        let gpsColor: UIColor = (nav.gpsAccuracyMeters ?? 99) <= 15
            ? UIColor(red: 0.13, green: 0.77, blue: 0.37, alpha: 1)
            : UIColor(red: 0.98, green: 0.57, blue: 0.24, alpha: 1)
        ctx.setFillColor(gpsColor.cgColor)
        ctx.fillEllipse(in: CGRect(x: circle.midX - 42, y: circle.minY + 30, width: 7, height: 7))

        drawCenteredText(
            nav.isOffRoute ? "RECALCULATING" : "NAVIGATION",
            y: circle.minY + 26,
            circle: circle,
            font: MargTypography.uiPoppins(10.5, weight: .semibold),
            color: nav.isOffRoute ? UIColor.systemOrange : palette.accentBlue
        )

        if let limit = snapshot.osmRoad.postedSpeedLimitKmh {
            let badgeRect = CGRect(x: circle.maxX - 84, y: circle.minY + 52, width: 32, height: 32)
            ctx.setFillColor(UIColor.white.cgColor)
            ctx.fillEllipse(in: badgeRect)
            ctx.setStrokeColor(UIColor.systemRed.cgColor)
            ctx.setLineWidth(3.0)
            ctx.strokeEllipse(in: badgeRect.insetBy(dx: 1.5, dy: 1.5))
            drawText(
                "\(limit)",
                in: CGRect(x: badgeRect.minX, y: badgeRect.minY + 7, width: badgeRect.width, height: 18),
                font: MargTypography.uiPoppins(12, weight: .bold),
                color: .black,
                alignment: .center
            )
        }

        // Maneuver arrow glyph
        let arrowText = maneuverArrowGlyph(nav.maneuverDirection)
        drawCenteredText(
            arrowText,
            y: circle.minY + 52,
            circle: circle,
            font: MargTypography.uiPoppins(42, weight: .bold),
            color: palette.primaryText
        )

        // Distance to turn
        let distStr = nav.maneuverDistanceMeters >= 1000
            ? String(format: "%.1f km", Double(nav.maneuverDistanceMeters) / 1000.0)
            : "\(nav.maneuverDistanceMeters) m"
        drawCenteredText(
            distStr,
            y: circle.minY + 102,
            circle: circle,
            font: MargTypography.uiPoppins(28, weight: .bold),
            color: palette.primaryText
        )

        // Road Hazard Alert Pill (Speed Camera / Speed Bump / Traffic)
        if let hazard = nav.activeRoadAlert {
            let alertRect = CGRect(x: circle.minX + 30, y: circle.minY + 136, width: circle.width - 60, height: 24)
            let bgColor: UIColor
            let fgColor: UIColor
            let prefix: String
            switch hazard.kind {
            case .speedCamera:
                bgColor = UIColor(red: 0.86, green: 0.15, blue: 0.15, alpha: 0.95)
                fgColor = .white
                prefix = "CAM"
            case .speedBump:
                bgColor = UIColor(red: 0.96, green: 0.62, blue: 0.04, alpha: 0.95)
                fgColor = .black
                prefix = "BUMP"
            case .traffic:
                bgColor = UIColor(red: 0.92, green: 0.35, blue: 0.05, alpha: 0.95)
                fgColor = .white
                prefix = "TRAFFIC"
            }
            fillRoundedRect(ctx, rect: alertRect, radius: 12, color: bgColor)
            let text = "\(prefix) \(hazard.distanceMeters)m • \(hazard.label)"
            drawText(
                text,
                in: alertRect.offsetBy(dx: 0, dy: 4),
                font: MargTypography.uiPoppins(10, weight: .bold),
                color: fgColor,
                alignment: .center
            )
        }

        // Bottom instruction banner
        let bannerRect = CGRect(x: circle.minX + 20, y: circle.minY + 162, width: circle.width - 40, height: 36)
        fillRoundedRect(ctx, rect: bannerRect, radius: 11, color: palette.cardFill)
        drawText(
            nav.instructionText,
            in: bannerRect.insetBy(dx: 10, dy: 5),
            font: MargTypography.uiPoppins(11.5, weight: .semibold),
            color: palette.primaryText,
            alignment: .center
        )

        // Switchable Rider Marker (Himalayan 450 PNG sprite or Classic Navigation Arrow)
        let markerCenterY = circle.maxY - 58
        if snapshot.navigationMarker == .himalayan450, let bikeCG = himalayanMarkerImage {
            let bikeH: CGFloat = 40
            let bikeW: CGFloat = bikeH * (CGFloat(bikeCG.width) / max(1, CGFloat(bikeCG.height)))
            let bikeRect = CGRect(x: circle.midX - bikeW / 2, y: markerCenterY - bikeH / 2, width: bikeW, height: bikeH)
            ctx.saveGState()
            ctx.translateBy(x: 0, y: bikeRect.minY + bikeRect.maxY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(bikeCG, in: bikeRect)
            ctx.restoreGState()
        } else {
            ctx.saveGState()
            ctx.setFillColor(palette.accentBlue.cgColor)
            ctx.move(to: CGPoint(x: circle.midX, y: markerCenterY - 12))
            ctx.addLine(to: CGPoint(x: circle.midX - 10, y: markerCenterY + 10))
            ctx.addLine(to: CGPoint(x: circle.midX, y: markerCenterY + 5))
            ctx.addLine(to: CGPoint(x: circle.midX + 10, y: markerCenterY + 10))
            ctx.closePath()
            ctx.fillPath()
            ctx.restoreGState()
        }

        // ETA & Remaining Distance footer
        let footer = String(format: "%.1f km • %@ • %d min", nav.remainingDistanceKm, nav.etaText, nav.durationRemainingMin)
        drawCenteredText(
            footer,
            y: circle.maxY - 34,
            circle: circle,
            font: MargTypography.uiPoppins(10.5, weight: .medium),
            color: palette.secondaryText
        )
    }

    // MARK: 1b. Idle Dash Wallpaper (Full-Bleed 526x300 Custom Photo or Dynamic Road)

    private func drawIdleWallpaperScreen(in ctx: CGContext, fullRect: CGRect, circle: CGRect, snapshot: TFTRenderSnapshot, palette: TFTPalette) {
        let usePhotoOverlay = (snapshot.idleWallpaperMode == .customPhoto && snapshot.idleWallpaperCGImage != nil)
        let primaryText: UIColor = usePhotoOverlay ? .white : palette.primaryText
        let secondaryText: UIColor = usePhotoOverlay ? UIColor(white: 0.85, alpha: 1) : palette.secondaryText

        if snapshot.idleWallpaperMode == .customPhoto, let img = snapshot.idleWallpaperCGImage {
            let imgW = CGFloat(img.width)
            let imgH = CGFloat(img.height)
            let scale = max(fullRect.width / max(1, imgW), fullRect.height / max(1, imgH))
            let drawW = imgW * scale
            let drawH = imgH * scale
            let drawRect = CGRect(
                x: fullRect.midX - drawW / 2.0,
                y: fullRect.midY - drawH / 2.0,
                width: drawW,
                height: drawH
            )
            ctx.saveGState()
            ctx.clip(to: fullRect)
            ctx.translateBy(x: 0, y: CGFloat(height))
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(img, in: drawRect)
            ctx.restoreGState()
            ctx.setFillColor(UIColor.black.withAlphaComponent(0.42).cgColor)
            ctx.fill(fullRect)
        } else {
            let topColor: UIColor = snapshot.isLightTheme
                ? UIColor(red: 0.84, green: 0.91, blue: 0.98, alpha: 1)
                : UIColor(red: 0.05, green: 0.11, blue: 0.22, alpha: 1)
            let bottomColor = palette.background
            if let grad = CGGradient(
                colorsSpace: colorSpace,
                colors: [topColor.cgColor, bottomColor.cgColor] as CFArray,
                locations: [0.0, 1.0]
            ) {
                ctx.drawLinearGradient(
                    grad,
                    start: CGPoint(x: fullRect.midX, y: fullRect.minY),
                    end: CGPoint(x: fullRect.midX, y: fullRect.maxY),
                    options: []
                )
            }
            ctx.setStrokeColor(palette.mutedText.withAlphaComponent(0.35).cgColor)
            ctx.setLineWidth(2)
            ctx.move(to: CGPoint(x: circle.midX - 10, y: circle.midY + 20))
            ctx.addLine(to: CGPoint(x: circle.minX + 40, y: fullRect.maxY))
            ctx.move(to: CGPoint(x: circle.midX + 10, y: circle.midY + 20))
            ctx.addLine(to: CGPoint(x: circle.maxX - 40, y: fullRect.maxY))
            ctx.strokePath()
        }

        let timeFmt = DateFormatter()
        timeFmt.dateFormat = "HH:mm"
        drawCenteredText(timeFmt.string(from: snapshot.timestamp), y: circle.minY + 46, circle: circle, font: MargTypography.uiPoppins(40, weight: .bold), color: primaryText)
        drawCenteredText("\(Int(snapshot.weather.temperatureC.rounded()))°C • \(snapshot.weather.conditionLabel)", y: circle.minY + 102, circle: circle, font: MargTypography.uiPoppins(13, weight: .medium), color: secondaryText)
        let spd = Int((snapshot.bike.speedKmh > 0 ? snapshot.bike.speedKmh : snapshot.obd.speedKmh).rounded())
        drawCenteredText("\(spd) km/h", y: circle.minY + 150, circle: circle, font: MargTypography.uiPoppins(28, weight: .bold), color: UIColor(red: 0.09, green: 0.64, blue: 0.29, alpha: 1))
        drawCenteredText("SAARATHI READY", y: circle.maxY - 56, circle: circle, font: MargTypography.uiPoppins(11, weight: .semibold), color: secondaryText)
    }

    // MARK: 2. Music Screen (Title, Album, Artist + Album-Art Projection)

    private func drawMusicScreen(in ctx: CGContext, circle: CGRect, snapshot: TFTRenderSnapshot, palette: TFTPalette) {
        drawCenteredText("MUSIC", y: circle.minY + 18, circle: circle, font: MargTypography.uiPoppins(11, weight: .semibold), color: palette.accentBlue)

        let artRect = CGRect(x: circle.midX - 43, y: circle.minY + 42, width: 86, height: 86)
        ctx.saveGState()
        let artPath = UIBezierPath(roundedRect: artRect, cornerRadius: 14).cgPath
        ctx.addPath(artPath)
        ctx.clip()
        if let art = snapshot.albumArtCGImage {
            ctx.translateBy(x: 0, y: artRect.minY + artRect.maxY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(art, in: artRect)
        } else {
            ctx.setFillColor(palette.cardFill.cgColor)
            ctx.fill(artRect)
            drawText("♫", in: CGRect(x: artRect.minX, y: artRect.minY + 20, width: artRect.width, height: 44), font: MargTypography.uiPoppins(36, weight: .bold), color: palette.accentBlue, alignment: .center)
        }
        ctx.restoreGState()

        let title = snapshot.media.title.isEmpty ? "No Track Playing" : snapshot.media.title
        let artist = snapshot.media.artist.isEmpty ? "Select Music on Phone" : snapshot.media.artist
        let album = snapshot.media.album

        drawCenteredText(title, y: circle.minY + 140, circle: circle, font: MargTypography.uiPoppins(17, weight: .bold), color: palette.primaryText)
        drawCenteredText(artist, y: circle.minY + 165, circle: circle, font: MargTypography.uiPoppins(13, weight: .medium), color: palette.secondaryText)
        if !album.isEmpty {
            drawCenteredText(album, y: circle.minY + 186, circle: circle, font: MargTypography.uiPoppins(11, weight: .regular), color: palette.mutedText)
        }

        let playIcon = snapshot.media.isPlaying ? "❚❚" : "▶"
        drawCenteredText("◀ Prev   \(playIcon)   Next ▶", y: circle.maxY - 56, circle: circle, font: MargTypography.uiPoppins(12, weight: .semibold), color: UIColor(red: 0.09, green: 0.64, blue: 0.29, alpha: 1))
    }

    // MARK: 3. Phone Screen (Caller Info + Joystick Up/Down Hints)

    private func drawPhoneScreen(in ctx: CGContext, circle: CGRect, snapshot: TFTRenderSnapshot, palette: TFTPalette) {
        drawCenteredText("PHONE", y: circle.minY + 20, circle: circle, font: MargTypography.uiPoppins(11, weight: .semibold), color: palette.accentBlue)

        switch snapshot.callStatus {
        case .idle:
            drawCenteredText("No Active Call", y: circle.midY - 24, circle: circle, font: MargTypography.uiPoppins(20, weight: .bold), color: palette.primaryText)
            drawCenteredText("Missed Calls: \(snapshot.missedCallsCount)", y: circle.midY + 10, circle: circle, font: MargTypography.uiPoppins(13, weight: .medium), color: palette.mutedText)

        case .incoming(let name, let number, _), .active(let name, let number, _):
            let isIncoming: Bool = {
                if case .incoming = snapshot.callStatus { return true }
                return false
            }()
            drawCenteredText(isIncoming ? "INCOMING CALL" : "ACTIVE CALL", y: circle.minY + 62, circle: circle, font: MargTypography.uiPoppins(12, weight: .bold), color: isIncoming ? UIColor(red: 0.09, green: 0.64, blue: 0.29, alpha: 1) : palette.accentBlue)
            drawCenteredText(name, y: circle.minY + 90, circle: circle, font: MargTypography.uiPoppins(22, weight: .bold), color: palette.primaryText)
            if !number.isEmpty {
                drawCenteredText(number, y: circle.minY + 122, circle: circle, font: MargTypography.uiPoppins(13, weight: .medium), color: palette.secondaryText)
            }

            let ansRect = CGRect(x: circle.minX + 36, y: circle.minY + 168, width: 102, height: 34)
            let rejRect = CGRect(x: circle.midX + 6, y: circle.minY + 168, width: 102, height: 34)
            fillRoundedRect(ctx, rect: ansRect, radius: 17, color: UIColor(red: 0.13, green: 0.77, blue: 0.37, alpha: 1))
            fillRoundedRect(ctx, rect: rejRect, radius: 17, color: UIColor(red: 0.94, green: 0.27, blue: 0.27, alpha: 1))
            drawText("▲ UP Answer", in: ansRect.offsetBy(dx: 0, dy: 8), font: MargTypography.uiPoppins(11, weight: .bold), color: .black, alignment: .center)
            drawText("▼ DN Reject", in: rejRect.offsetBy(dx: 0, dy: 8), font: MargTypography.uiPoppins(11, weight: .bold), color: .white, alignment: .center)
        }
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
            if let sunGrad = CGGradient(
                colorsSpace: colorSpace,
                colors: [
                    UIColor(red: 1.0, green: 0.98, blue: 0.85, alpha: 0.92).cgColor,
                    UIColor(red: 0.99, green: 0.85, blue: 0.28, alpha: 0.45).cgColor,
                    UIColor(red: 0.98, green: 0.57, blue: 0.24, alpha: 0.0).cgColor
                ] as CFArray,
                locations: [0.0, 0.42, 1.0]
            ) {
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
                if let uvGrad = CGGradient(
                    colorsSpace: colorSpace,
                    colors: [
                        UIColor.systemGreen.cgColor,
                        UIColor.systemYellow.cgColor,
                        UIColor.systemOrange.cgColor,
                        UIColor.systemRed.cgColor,
                        UIColor.systemPurple.cgColor
                    ] as CFArray,
                    locations: [0.0, 0.25, 0.5, 0.75, 1.0]
                ) {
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

    // MARK: 5. OBD-II & OSM Maps Vehicle Telemetry Screen

    private func drawOBDScreen(in ctx: CGContext, circle: CGRect, snapshot: TFTRenderSnapshot, palette: TFTPalette) {
        drawCenteredText("OBD-II", y: circle.minY + 18, circle: circle, font: MargTypography.uiPoppins(11, weight: .semibold), color: palette.accentBlue)

        let rpm = snapshot.obd.rpm > 0 ? snapshot.obd.rpm : Double(snapshot.bike.rpm)
        let rpmColor: UIColor = rpm >= 7500
            ? UIColor(red: 0.86, green: 0.15, blue: 0.15, alpha: 1)
            : (rpm >= 4700 ? UIColor(red: 0.92, green: 0.35, blue: 0.05, alpha: 1) : palette.primaryText)

        drawCenteredText("\(Int(rpm)) RPM", y: circle.minY + 48, circle: circle, font: MargTypography.uiPoppins(28, weight: .bold), color: rpmColor)
        drawCenteredText("Coolant \(Int(snapshot.obd.coolantTempC))°C  •  \(String(format: "%.1fV", snapshot.obd.batteryVoltage))", y: circle.minY + 94, circle: circle, font: MargTypography.uiPoppins(13, weight: .semibold), color: palette.secondaryText)
        drawCenteredText("Throttle \(Int(snapshot.obd.throttlePercent))%  •  Fuel \(Int(snapshot.obd.fuelLevelPercent))%", y: circle.minY + 120, circle: circle, font: MargTypography.uiPoppins(12, weight: .medium), color: palette.mutedText)

        let osmRect = CGRect(x: circle.minX + 26, y: circle.minY + 154, width: circle.width - 52, height: 68)
        fillRoundedRect(ctx, rect: osmRect, radius: 12, color: palette.cardFill)
        let limitStr = snapshot.osmRoad.postedSpeedLimitKmh.map { "\($0) km/h" } ?? "--"
        drawText("OSM: \(snapshot.osmRoad.roadName) • Max \(limitStr)", in: CGRect(x: osmRect.minX + 8, y: osmRect.minY + 8, width: osmRect.width - 16, height: 18), font: MargTypography.uiPoppins(11, weight: .semibold), color: UIColor(red: 0.09, green: 0.64, blue: 0.29, alpha: 1), alignment: .center)
        drawText("\(snapshot.osmRoad.roadSurface) • Elev \(snapshot.osmRoad.elevationMeters)m", in: CGRect(x: osmRect.minX + 8, y: osmRect.minY + 28, width: osmRect.width - 16, height: 16), font: MargTypography.uiPoppins(11, weight: .medium), color: palette.primaryText, alignment: .center)
        if let fuel = snapshot.osmRoad.nearestFuelLabel {
            drawText(fuel, in: CGRect(x: osmRect.minX + 8, y: osmRect.minY + 46, width: osmRect.width - 16, height: 16), font: MargTypography.uiPoppins(10, weight: .regular), color: palette.mutedText, alignment: .center)
        }
    }

    // MARK: 6. TPMS Screen (32 PSI Recommended Baseline + Under/Over Alerts)

    private func drawTPMSScreen(in ctx: CGContext, circle: CGRect, snapshot: TFTRenderSnapshot, palette: TFTPalette) {
        drawCenteredText("TPMS", y: circle.minY + 20, circle: circle, font: MargTypography.uiPoppins(11, weight: .semibold), color: palette.accentBlue)

        let leftBox = CGRect(x: circle.minX + 26, y: circle.minY + 72, width: 112, height: 112)
        let rightBox = CGRect(x: circle.midX + 7, y: circle.minY + 72, width: 112, height: 112)
        drawTPMSCard(in: ctx, rect: leftBox, title: "FRONT", reading: snapshot.frontTPMS, alert: snapshot.frontAlert, palette: palette)
        drawTPMSCard(in: ctx, rect: rightBox, title: "REAR", reading: snapshot.rearTPMS, alert: snapshot.rearAlert, palette: palette)

        drawCenteredText("Recommended: \(Int(snapshot.recommendedPSI)) PSI (±2 Normal)", y: circle.maxY - 58, circle: circle, font: MargTypography.uiPoppins(11, weight: .medium), color: palette.mutedText)
    }

    private func drawTPMSCard(in ctx: CGContext, rect: CGRect, title: String, reading: TPMSReading?, alert: TPMSAlertLevel, palette: TFTPalette) {
        let accent = tpmsColor(for: alert)
        fillRoundedRect(ctx, rect: rect, radius: 14, color: accent.withAlphaComponent(0.16))
        ctx.setStrokeColor(accent.cgColor)
        ctx.setLineWidth(2.0)
        ctx.addPath(UIBezierPath(roundedRect: rect, cornerRadius: 14).cgPath)
        ctx.strokePath()

        drawText(title, in: CGRect(x: rect.minX, y: rect.minY + 10, width: rect.width, height: 16), font: MargTypography.uiPoppins(11, weight: .semibold), color: palette.secondaryText, alignment: .center)
        let psiStr = reading.map { String(format: "%.1f", $0.pressurePSI) } ?? "--"
        drawText(psiStr, in: CGRect(x: rect.minX, y: rect.minY + 32, width: rect.width, height: 34), font: MargTypography.uiPoppins(28, weight: .bold), color: accent, alignment: .center)
        let sub = reading.map { String(format: "PSI • %d°C", Int($0.temperatureC.rounded())) } ?? "Waiting BLE"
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
        circle: CGRect,
        alert: (wheel: TireWheel, reading: TPMSReading, level: TPMSAlertLevel),
        flashOn: Bool
    ) {
        let color = tpmsColor(for: alert.level)
        if flashOn {
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(8.0)
            ctx.strokeEllipse(in: circle.insetBy(dx: 4, dy: 4))
        }
        let banner = CGRect(x: circle.minX + 42, y: circle.maxY - 40, width: circle.width - 84, height: 24)
        fillRoundedRect(ctx, rect: banner, radius: 12, color: color.withAlphaComponent(flashOn ? 0.95 : 0.55))
        let txt = String(format: "%@ %@ %.1f PSI", alert.wheel.rawValue.uppercased(), alert.level.alertTitle.uppercased(), alert.reading.pressurePSI)
        drawText(txt, in: banner.offsetBy(dx: 0, dy: 4), font: MargTypography.uiPoppins(10, weight: .bold), color: .black, alignment: .center)
    }

    private func drawRPMEdgeIndicatorRing(in ctx: CGContext, circle: CGRect, rpm: Double, flashOn: Bool, trackColor: UIColor) {
        let maxRPM = 9000.0
        let clamped = max(0.0, min(maxRPM, rpm))
        let frac = clamped / maxRPM
        let isRedline = clamped >= 8000.0

        let center = CGPoint(x: circle.midX, y: circle.midY)
        let radius = (circle.width / 2.0) - 3.5
        let startDeg = 135.0
        let sweepDeg = 270.0
        let startRad = CGFloat(startDeg * .pi / 180.0)
        let endTrackRad = CGFloat((startDeg + sweepDeg) * .pi / 180.0)

        ctx.saveGState()
        ctx.setLineCap(.round)

        // Subtle continuous background track
        ctx.setLineWidth(5.5)
        ctx.setStrokeColor(trackColor.cgColor)
        ctx.addArc(center: center, radius: radius, startAngle: startRad, endAngle: endTrackRad, clockwise: false)
        ctx.strokePath()

        guard frac > 0.005 else {
            ctx.restoreGState()
            return
        }

        // Smooth continuous Green -> Orange (@ 4,700) -> Red (@ 7,500) arc with seamless overlap
        let activeSweep = sweepDeg * frac
        let steps = max(24, Int((activeSweep / 1.5).rounded(.up)))
        let alpha: CGFloat = (isRedline && !flashOn) ? 0.45 : 1.0
        ctx.setLineWidth(6.0)
        ctx.setLineCap(.butt)

        // Rounded start cap
        let sX = center.x + radius * cos(startRad)
        let sY = center.y + radius * sin(startRad)
        ctx.setFillColor(fluidRPMColor(at: 0).withAlphaComponent(alpha).cgColor)
        ctx.fillEllipse(in: CGRect(x: sX - 3, y: sY - 3, width: 6, height: 6))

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
        ctx.fillEllipse(in: CGRect(x: tipX - 6, y: tipY - 6, width: 12, height: 12))
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.fillEllipse(in: CGRect(x: tipX - 3, y: tipY - 3, width: 6, height: 6))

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

    private func drawText(_ text: String, in rect: CGRect, font: UIFont, color: UIColor, alignment: NSTextAlignment) {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: style
        ]
        (text as NSString).draw(in: rect, withAttributes: attrs)
    }
}
