//
//  WayFindrStep7DashUI.swift
//  WayFindr (Native iOS Replica)
//
//  Step 7B: Dash Experience Views
//  - WayFindrDashNavigationCard: Maneuver, Distance, Arrival Time (ETA clock), & Time Left
//  - WayFindrDashMediaCallCard: Song, Artist, Media Buttons & Joystick Answer/Hang-Up Call Card
//  - WayFindrInfoRingView: Rain, Wind, UV, AQI, Sun, Battery, Signal & GPS
//  - WayFindrDynamicWallpaperView: Round-Glass Photos (fixed/rotating) + Dynamic Time/Weather Road
//  - WayFindrDashCustomizationSheet: Round-Glass Photo Editor, 3 Joystick Profiles, Siri/Gemini, 10 Languages
//  - WayFindrPocketLockOverlay: True-black OLED Pocket Lock with proximity screen-off & 1.5s hold unlock
//  - WayFindrHelpSheet: Localized "?" contextual help for main screens
//
//  Swift 6 Strict Concurrency | iOS 18.0+ / iOS 26-27 Liquid Glass Ready
//

import Foundation
import PhotosUI
import SwiftUI
import UIKit

// MARK: - 1. Dash Navigation Card (Maneuver, Distance, Arrival Time & Time Left)

public struct WayFindrDashNavigationCard: View, Equatable {
    public let maneuver: NavigationManeuver
    public let etaLabel: String
    public let timeLeftLabel: String
    public let compact: Bool
    public let reduceShaders: Bool

    public init(
        maneuver: NavigationManeuver,
        etaLabel: String = "ETA",
        timeLeftLabel: String = "Left",
        compact: Bool = false,
        reduceShaders: Bool = false
    ) {
        self.maneuver = maneuver
        self.etaLabel = etaLabel
        self.timeLeftLabel = timeLeftLabel
        self.compact = compact
        self.reduceShaders = reduceShaders
    }

    nonisolated public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.maneuver == rhs.maneuver
            && lhs.etaLabel == rhs.etaLabel
            && lhs.timeLeftLabel == rhs.timeLeftLabel
            && lhs.compact == rhs.compact
            && lhs.reduceShaders == rhs.reduceShaders
    }

    private var formattedDistance: String {
        if maneuver.distanceMeters >= 1000.0 {
            return String(format: "%.1f km", maneuver.distanceMeters / 1000.0)
        }
        return "\(Int(maneuver.distanceMeters.rounded())) m"
    }

    private var formattedTimeLeft: String {
        let totalMins = max(1, Int((maneuver.etaSeconds / 60.0).rounded()))
        if totalMins >= 60 {
            let hrs = totalMins / 60
            let rem = totalMins % 60
            return "\(hrs)h \(rem)m"
        }
        return "\(totalMins) min"
    }

    private var formattedArrivalTime: String {
        let arrival = Date().addingTimeInterval(max(60.0, maneuver.etaSeconds))
        return arrival.formatted(date: .omitted, time: .shortened)
    }

    public var body: some View {
        let shape = RoundedRectangle(
            cornerRadius: compact ? WayFindrDesignTokens.Radius.compactCard : WayFindrDesignTokens.Radius.card,
            style: .continuous
        )

        HStack(spacing: compact ? WayFindrDesignTokens.Spacing.xs : WayFindrDesignTokens.Spacing.sm) {
            Image(systemName: maneuver.symbolName)
                .font(.system(size: compact ? 18 : 24, weight: .bold))
                .foregroundStyle(WayFindrDesignTokens.Colors.telemetryAccent)
                .frame(width: compact ? 30 : 38, height: compact ? 30 : 38)
                .background(WayFindrDesignTokens.Colors.telemetryAccent.opacity(0.18), in: Circle())
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(formattedDistance)
                        .font((compact ? Font.subheadline : Font.headline).weight(.heavy))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                    Text("• \(maneuver.instruction)")
                        .font(compact ? .caption2.weight(.semibold) : .subheadline.weight(.medium))
                        .lineLimit(1)
                        .foregroundStyle(WayFindrDesignTokens.Colors.subtleText)
                }

                if maneuver.etaSeconds > 0 {
                    HStack(spacing: WayFindrDesignTokens.Spacing.sm) {
                        Label("\(etaLabel) \(formattedArrivalTime)", systemImage: "clock.fill")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(WayFindrDesignTokens.Colors.nominalGreen)
                        Label("\(timeLeftLabel) \(formattedTimeLeft)", systemImage: "hourglass")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(WayFindrDesignTokens.Colors.telemetryAccent)
                    }
                }
            }
        }
        .padding(.horizontal, compact ? WayFindrDesignTokens.Spacing.sm : WayFindrDesignTokens.Spacing.md)
        .padding(.vertical, compact ? 6 : WayFindrDesignTokens.Spacing.xs + 2)
        .background(Color.black.opacity(0.42), in: shape)
        .wayFindrLiquidGlass(in: shape, interactive: false, reduceShaders: reduceShaders)
        .overlay(shape.strokeBorder(WayFindrDesignTokens.Colors.surfaceHairline, lineWidth: 1))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Navigation")
        .accessibilityValue("In \(formattedDistance), \(maneuver.instruction), arrival \(formattedArrivalTime), \(formattedTimeLeft) left")
    }
}

// MARK: - 2. Dash Music & Call Card (Joystick Answer / Hang Up)

public struct WayFindrDashMediaCallCard: View {
    @ObservedObject public var mediaCall: WayFindrMediaCallController
    @ObservedObject public var localizer: WayFindrLocalizer
    public let compact: Bool
    public let reduceShaders: Bool

    public init(
        mediaCall: WayFindrMediaCallController,
        localizer: WayFindrLocalizer,
        compact: Bool = false,
        reduceShaders: Bool = false
    ) {
        self.mediaCall = mediaCall
        self.localizer = localizer
        self.compact = compact
        self.reduceShaders = reduceShaders
    }

    public var body: some View {
        let shape = RoundedRectangle(
            cornerRadius: compact ? WayFindrDesignTokens.Radius.compactCard : WayFindrDesignTokens.Radius.card,
            style: .continuous
        )

        Group {
            switch mediaCall.callState {
            case .incoming(let caller, _):
                callCardContent(
                    title: localizer.t(.incomingCall),
                    subtitle: caller,
                    isIncoming: true
                )
            case .active(let caller, _):
                callCardContent(
                    title: localizer.t(.activeCall),
                    subtitle: caller,
                    isIncoming: false
                )
            case .idle:
                musicCardContent
            }
        }
        .padding(.horizontal, compact ? WayFindrDesignTokens.Spacing.xs + 2 : WayFindrDesignTokens.Spacing.sm)
        .padding(.vertical, compact ? 6 : WayFindrDesignTokens.Spacing.xs)
        .background(Color.black.opacity(0.40), in: shape)
        .wayFindrLiquidGlass(in: shape, interactive: true, reduceShaders: reduceShaders)
        .overlay(
            shape.strokeBorder(
                mediaCall.callState.isCallVisible
                    ? WayFindrDesignTokens.Colors.nominalGreen.opacity(0.9)
                    : WayFindrDesignTokens.Colors.surfaceHairline,
                lineWidth: mediaCall.callState.isCallVisible ? 2 : 1
            )
        )
    }

    private var musicCardContent: some View {
        HStack(spacing: compact ? 6 : WayFindrDesignTokens.Spacing.xs) {
            Image(systemName: "music.note")
                .font(.caption.weight(.bold))
                .foregroundStyle(WayFindrDesignTokens.Colors.telemetryAccent)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(mediaCall.media.title.isEmpty ? localizer.t(.noTrack) : mediaCall.media.title)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if !mediaCall.media.artist.isEmpty {
                    Text(mediaCall.media.artist)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(WayFindrDesignTokens.Colors.subtleText)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: compact ? 86 : 136, alignment: .leading)

            HStack(spacing: compact ? 4 : 8) {
                Button { mediaCall.previousTrack() } label: {
                    Image(systemName: "backward.fill")
                        .font(.caption2.weight(.bold))
                        .frame(width: compact ? 24 : 32, height: compact ? 24 : 32)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .accessibilityLabel("Previous track")

                Button { mediaCall.togglePlayPause() } label: {
                    Image(systemName: mediaCall.media.isPlaying ? "pause.fill" : "play.fill")
                        .font(.caption.weight(.bold))
                        .frame(width: compact ? 28 : 34, height: compact ? 28 : 34)
                        .background(WayFindrDesignTokens.Colors.telemetryAccent.opacity(0.22), in: Circle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .accessibilityLabel(mediaCall.media.isPlaying ? "Pause" : "Play")

                Button { mediaCall.nextTrack() } label: {
                    Image(systemName: "forward.fill")
                        .font(.caption2.weight(.bold))
                        .frame(width: compact ? 24 : 32, height: compact ? 24 : 32)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .accessibilityLabel("Next track")
            }
        }
    }

    private func callCardContent(title: String, subtitle: String, isIncoming: Bool) -> some View {
        HStack(spacing: WayFindrDesignTokens.Spacing.xs) {
            Image(systemName: isIncoming ? "phone.arrow.down.left.fill" : "phone.fill")
                .font(.caption.weight(.bold))
                .foregroundStyle(WayFindrDesignTokens.Colors.nominalGreen)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption2.weight(.heavy))
                    .foregroundStyle(WayFindrDesignTokens.Colors.nominalGreen)
                Text(subtitle)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }

            if isIncoming {
                Button { mediaCall.answerIncomingCall() } label: {
                    Image(systemName: "phone.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(WayFindrDesignTokens.Colors.nominalGreen, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(localizer.t(.answer))
            }

            Button { mediaCall.hangUpCurrentCall() } label: {
                Image(systemName: "phone.down.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(WayFindrDesignTokens.Colors.dangerCrimson, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(localizer.t(.hangUp))
        }
    }
}

// MARK: - 3. Info Ring View (Rain, Wind, UV, AQI, Sun, Battery, Signal & GPS)

public struct WayFindrInfoRingView: View, Equatable {
    public let snapshot: WayFindrInfoRingSnapshot
    public let compact: Bool
    public let reduceShaders: Bool

    public init(
        snapshot: WayFindrInfoRingSnapshot,
        compact: Bool = false,
        reduceShaders: Bool = false
    ) {
        self.snapshot = snapshot
        self.compact = compact
        self.reduceShaders = reduceShaders
    }

    nonisolated public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.snapshot == rhs.snapshot
            && lhs.compact == rhs.compact
            && lhs.reduceShaders == rhs.reduceShaders
    }

    private var uvColor: Color {
        if snapshot.uvIndex >= 8.0 { return WayFindrDesignTokens.Colors.dangerCrimson }
        if snapshot.uvIndex >= 6.0 { return WayFindrDesignTokens.Colors.warningAmber }
        return WayFindrDesignTokens.Colors.telemetryAccent
    }

    private var aqiColor: Color {
        if snapshot.airQualityIndex >= 150 { return WayFindrDesignTokens.Colors.dangerCrimson }
        if snapshot.airQualityIndex >= 100 { return WayFindrDesignTokens.Colors.warningAmber }
        return WayFindrDesignTokens.Colors.nominalGreen
    }

    private var batteryColor: Color {
        if snapshot.isBatteryCharging { return WayFindrDesignTokens.Colors.nominalGreen }
        if snapshot.batteryPercent <= 20 { return WayFindrDesignTokens.Colors.dangerCrimson }
        return .white
    }

    private var gpsLabel: String {
        if let acc = snapshot.gpsAccuracyMeters {
            return "±\(Int(acc.rounded()))m"
        }
        return "GPS"
    }

    public var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: compact ? 8 : 12) {
                ringItem(
                    icon: "cloud.rain.fill",
                    text: "\(snapshot.rainProbabilityPercent)%",
                    tint: snapshot.rainProbabilityPercent >= 50 ? WayFindrDesignTokens.Colors.telemetryAccent : .white
                )
                ringItem(
                    icon: "wind",
                    text: "\(Int(snapshot.windSpeedKmh.rounded())) \(snapshot.cardinalWindDirection)",
                    tint: .white
                )
                ringItem(
                    icon: "sun.max.trianglebadge.exclamationmark.fill",
                    text: "UV \(Int(snapshot.uvIndex.rounded()))",
                    tint: uvColor
                )
                ringItem(
                    icon: "aqi.medium",
                    text: "AQI \(snapshot.airQualityIndex)",
                    tint: aqiColor
                )
                ringItem(
                    icon: "sunrise.fill",
                    text: snapshot.sunEventLabel,
                    tint: WayFindrDesignTokens.Colors.warningAmber
                )
                ringItem(
                    icon: snapshot.isBatteryCharging ? "battery.100.bolt" : "battery.75",
                    text: "\(snapshot.batteryPercent)%",
                    tint: batteryColor
                )
                ringItem(
                    icon: snapshot.networkSignal.symbolName,
                    text: snapshot.networkSignal.rawValue,
                    tint: snapshot.networkSignal == .offline ? WayFindrDesignTokens.Colors.warningAmber : .white
                )
                ringItem(
                    icon: "location.circle.fill",
                    text: gpsLabel,
                    tint: snapshot.gpsAccuracyMeters != nil ? WayFindrDesignTokens.Colors.nominalGreen : WayFindrDesignTokens.Colors.subtleText
                )
            }
            .padding(.horizontal, compact ? 10 : 14)
            .padding(.vertical, compact ? 4 : 7)
        }
        .background(Color.black.opacity(0.38), in: Capsule())
        .wayFindrLiquidGlass(in: Capsule(), interactive: false, reduceShaders: reduceShaders)
        .overlay(Capsule().strokeBorder(WayFindrDesignTokens.Colors.surfaceHairline, lineWidth: 1))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Environment and Status Info Ring")
        .accessibilityValue(
            "Rain \(snapshot.rainProbabilityPercent) percent, Wind \(Int(snapshot.windSpeedKmh.rounded())) km/h, UV \(Int(snapshot.uvIndex.rounded())), AQI \(snapshot.airQualityIndex), Sun \(snapshot.sunEventLabel), Battery \(snapshot.batteryPercent) percent, \(snapshot.networkSignal.rawValue), GPS \(gpsLabel)"
        )
    }

    @ViewBuilder
    private func ringItem(icon: String, text: String, tint: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: compact ? 9 : 11, weight: .bold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: compact ? 10 : 11, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(tint)
        }
    }
}

// MARK: - 4. Dynamic Time-of-Day & Weather Road + Round-Glass Photo Wallpaper Renderer

public struct WayFindrDynamicWallpaperView: View {
    @ObservedObject public var wallpaperStore: WayFindrWallpaperStore
    public let weatherCondition: DashWeatherCondition
    public let reduceShaders: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        wallpaperStore: WayFindrWallpaperStore,
        weatherCondition: DashWeatherCondition,
        reduceShaders: Bool = false
    ) {
        self.wallpaperStore = wallpaperStore
        self.weatherCondition = weatherCondition
        self.reduceShaders = reduceShaders
    }

    public var body: some View {
        switch wallpaperStore.mode {
        case .mapOnly:
            Color.clear
        case .dynamicRoadWeather:
            dynamicRoadCanvas
        case .fixedPhoto, .rotatingPhotos:
            if let photo = wallpaperStore.activePhoto,
               let uiImage = wallpaperStore.loadUIImage(for: photo) {
                GeometryReader { proxy in
                    Image(uiImage: uiImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .scaleEffect(photo.crop.scale)
                        .offset(x: photo.crop.offsetX, y: photo.crop.offsetY)
                        .blur(radius: reduceShaders ? 0 : photo.crop.blurRadius)
                        .clipped()
                        .overlay(Color.black.opacity(photo.crop.dimOpacity))
                }
            } else {
                dynamicRoadCanvas
            }
        }
    }

    private var skyGradientColors: [Color] {
        let hour = Calendar.current.component(.hour, from: Date())
        let base: [Color]
        switch hour {
        case 5..<8:
            // Dawn
            base = [Color(red: 0.14, green: 0.18, blue: 0.34), Color(red: 0.78, green: 0.42, blue: 0.28)]
        case 8..<17:
            // Daylight
            base = [Color(red: 0.08, green: 0.32, blue: 0.56), Color(red: 0.28, green: 0.55, blue: 0.74)]
        case 17..<20:
            // Golden hour / Dusk
            base = [Color(red: 0.16, green: 0.13, blue: 0.30), Color(red: 0.82, green: 0.38, blue: 0.22)]
        default:
            // Night
            base = [Color(red: 0.03, green: 0.05, blue: 0.10), Color(red: 0.08, green: 0.12, blue: 0.22)]
        }

        switch weatherCondition {
        case .rain, .storm:
            return [Color(red: 0.07, green: 0.10, blue: 0.16), Color(red: 0.16, green: 0.22, blue: 0.30)]
        case .fog, .overcast:
            return [Color(red: 0.16, green: 0.20, blue: 0.26), Color(red: 0.34, green: 0.39, blue: 0.44)]
        default:
            return base
        }
    }

    private var dynamicRoadCanvas: some View {
        TimelineView(.animation(minimumInterval: 0.12, paused: reduceMotion || reduceShaders)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            Canvas { context, size in
                let horizonY = size.height * 0.52

                // 1. Sky gradient driven by time-of-day & live weather
                let skyRect = CGRect(x: 0, y: 0, width: size.width, height: horizonY + 10)
                context.fill(
                    Path(skyRect),
                    with: .linearGradient(
                        Gradient(colors: skyGradientColors),
                        startPoint: CGPoint(x: size.width * 0.5, y: 0),
                        endPoint: CGPoint(x: size.width * 0.5, y: horizonY)
                    )
                )

                // 2. Mountain silhouette
                var mountain = Path()
                mountain.move(to: CGPoint(x: 0, y: horizonY))
                mountain.addLine(to: CGPoint(x: size.width * 0.18, y: horizonY - 34))
                mountain.addLine(to: CGPoint(x: size.width * 0.36, y: horizonY - 12))
                mountain.addLine(to: CGPoint(x: size.width * 0.58, y: horizonY - 46))
                mountain.addLine(to: CGPoint(x: size.width * 0.80, y: horizonY - 18))
                mountain.addLine(to: CGPoint(x: size.width, y: horizonY - 32))
                mountain.addLine(to: CGPoint(x: size.width, y: horizonY + 4))
                mountain.addLine(to: CGPoint(x: 0, y: horizonY + 4))
                mountain.closeSubpath()
                context.fill(mountain, with: .color(Color.black.opacity(0.45)))

                // 3. Ground plane
                let groundRect = CGRect(x: 0, y: horizonY, width: size.width, height: size.height - horizonY)
                context.fill(
                    Path(groundRect),
                    with: .linearGradient(
                        Gradient(colors: [Color(red: 0.08, green: 0.09, blue: 0.11), Color(red: 0.04, green: 0.05, blue: 0.07)]),
                        startPoint: CGPoint(x: 0, y: horizonY),
                        endPoint: CGPoint(x: 0, y: size.height)
                    )
                )

                // 4. Perspective highway asphalt
                var road = Path()
                road.move(to: CGPoint(x: size.width * 0.46, y: horizonY))
                road.addLine(to: CGPoint(x: size.width * 0.54, y: horizonY))
                road.addLine(to: CGPoint(x: size.width * 0.86, y: size.height))
                road.addLine(to: CGPoint(x: size.width * 0.14, y: size.height))
                road.closeSubpath()
                context.fill(road, with: .color(Color(red: 0.12, green: 0.13, blue: 0.16)))

                // 5. Center lane dashes scrolling cleanly forward
                let phase = (t * 1.4).truncatingRemainder(dividingBy: 1.0)
                for idx in 0..<5 {
                    let progress = (Double(idx) / 5.0 + phase / 5.0)
                    let y0 = horizonY + (size.height - horizonY) * pow(progress, 1.7)
                    let y1 = horizonY + (size.height - horizonY) * pow(min(1.0, progress + 0.08), 1.7)
                    let width = max(2.0, 8.0 * progress)
                    let dash = Path(CGRect(x: size.width * 0.5 - width / 2.0, y: y0, width: width, height: max(3.0, y1 - y0)))
                    context.fill(dash, with: .color(WayFindrDesignTokens.Colors.warningAmber.opacity(0.85)))
                }

                // 6. Weather rain streaks if raining/storming
                if weatherCondition == .rain || weatherCondition == .storm {
                    for drop in 0..<24 {
                        let rx = CGFloat((drop * 53) % max(1, Int(size.width)))
                        let ry = CGFloat(((Int(t * 260) + drop * 37) % max(1, Int(size.height))))
                        var streak = Path()
                        streak.move(to: CGPoint(x: rx, y: ry))
                        streak.addLine(to: CGPoint(x: rx - 4, y: ry + 14))
                        context.stroke(streak, with: .color(Color.white.opacity(0.32)), lineWidth: 1.2)
                    }
                }
            }
        }
    }
}

// MARK: - 5. Pocket Lock Mode Overlay (True-Black OLED + Proximity Screen-Off)

public struct WayFindrPocketLockOverlay: View {
    @ObservedObject public var localizer: WayFindrLocalizer
    public let speedKmh: Double
    public let hasTireAlert: Bool
    public let onUnlock: () -> Void

    @State private var isHoldingUnlock = false
    @State private var unlockProgress: CGFloat = 0.0
    @State private var holdTask: Task<Void, Never>?

    public init(
        localizer: WayFindrLocalizer,
        speedKmh: Double,
        hasTireAlert: Bool,
        onUnlock: @escaping () -> Void
    ) {
        self.localizer = localizer
        self.speedKmh = speedKmh
        self.hasTireAlert = hasTireAlert
        self.onUnlock = onUnlock
    }

    public var body: some View {
        ZStack {
            // True black saves OLED power while proximity sensor turns screen off in pocket
            Color.black.ignoresSafeArea()

            VStack(spacing: WayFindrDesignTokens.Spacing.lg) {
                Image(systemName: hasTireAlert ? "exclamationmark.triangle.fill" : "lock.shield.fill")
                    .font(.system(size: 36, weight: .bold))
                    .foregroundStyle(hasTireAlert ? WayFindrDesignTokens.Colors.dangerCrimson : Color.white.opacity(0.35))
                    .accessibilityHidden(true)

                Text(localizer.t(.pocketLock))
                    .font(.headline.weight(.bold))
                    .foregroundStyle(Color.white.opacity(0.65))

                Text(localizer.t(.pocketLockSubtitle))
                    .font(.caption)
                    .foregroundStyle(Color.white.opacity(0.42))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, WayFindrDesignTokens.Spacing.lg)

                if hasTireAlert {
                    Label("TPMS Alert Active", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.heavy))
                        .foregroundStyle(WayFindrDesignTokens.Colors.dangerCrimson)
                }

                // 1.5-second glove-safe hold ring (resists accidental pocket touches)
                ZStack {
                    Circle()
                        .stroke(Color.white.opacity(0.18), lineWidth: 5)
                        .frame(width: 96, height: 96)
                    Circle()
                        .trim(from: 0, to: unlockProgress)
                        .stroke(WayFindrDesignTokens.Colors.telemetryAccent, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .frame(width: 96, height: 96)
                    Image(systemName: "lock.open.fill")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(Color.white.opacity(0.75))
                }
                .contentShape(Circle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in startHoldUnlock() }
                        .onEnded { _ in cancelHoldUnlock() }
                )
                .accessibilityLabel(localizer.t(.holdToUnlock))

                Text(localizer.t(.holdToUnlock))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.white.opacity(0.45))
            }
        }
        .onAppear {
            UIDevice.current.isProximityMonitoringEnabled = true
        }
        .onDisappear {
            cancelHoldUnlock()
            UIDevice.current.isProximityMonitoringEnabled = false
        }
    }

    private func startHoldUnlock() {
        guard !isHoldingUnlock else { return }
        isHoldingUnlock = true
        unlockProgress = 0.0
        holdTask?.cancel()
        holdTask = Task { @MainActor in
            let steps = 30
            for step in 1...steps {
                try? await Task.sleep(nanoseconds: 50_000_000) // 1.5s total
                guard !Task.isCancelled, isHoldingUnlock else { return }
                unlockProgress = CGFloat(step) / CGFloat(steps)
            }
            isHoldingUnlock = false
            onUnlock()
        }
    }

    private func cancelHoldUnlock() {
        isHoldingUnlock = false
        holdTask?.cancel()
        holdTask = nil
        unlockProgress = 0.0
    }
}

// MARK: - 6. Dash Customization, Round-Glass Photo Editor, Joystick & 10-Language Sheet

public struct WayFindrDashCustomizationSheet: View {
    @ObservedObject public var localizer: WayFindrLocalizer
    @ObservedObject public var wallpaperStore: WayFindrWallpaperStore
    @ObservedObject public var joystick: WayFindrJoystickController
    @ObservedObject public var voiceAssistant: WayFindrVoiceAssistantBridge
    @ObservedObject public var mediaCall: WayFindrMediaCallController
    @ObservedObject public var infoRing: WayFindrInfoRingController
    public let mapCoordinate: RouteCoordinate
    public let isMotionLocked: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var selectedPickerItems: [PhotosPickerItem] = []
    @State private var geminiKeyInput: String = ""

    public init(
        localizer: WayFindrLocalizer,
        wallpaperStore: WayFindrWallpaperStore,
        joystick: WayFindrJoystickController,
        voiceAssistant: WayFindrVoiceAssistantBridge,
        mediaCall: WayFindrMediaCallController,
        infoRing: WayFindrInfoRingController,
        mapCoordinate: RouteCoordinate,
        isMotionLocked: Bool
    ) {
        self.localizer = localizer
        self.wallpaperStore = wallpaperStore
        self.joystick = joystick
        self.voiceAssistant = voiceAssistant
        self.mediaCall = mediaCall
        self.infoRing = infoRing
        self.mapCoordinate = mapCoordinate
        self.isMotionLocked = isMotionLocked
    }

    public var body: some View {
        NavigationStack {
            List {
                if isMotionLocked {
                    Section {
                        Label(localizer.t(.lockedWhileRiding), systemImage: "lock.shield.fill")
                            .foregroundStyle(WayFindrDesignTokens.Colors.warningAmber)
                    }
                }

                // 1. 10-Language Picker
                Section(localizer.t(.language)) {
                    Picker(localizer.t(.language), selection: $localizer.language) {
                        ForEach(WayFindrLanguage.allCases) { lang in
                            Text(lang.nativeName).tag(lang)
                        }
                    }
                }

                // 2. Wallpaper & Round-Glass Photo Editor
                Section(localizer.t(.wallpaper)) {
                    Picker("Mode", selection: $wallpaperStore.mode) {
                        ForEach(WayFindrWallpaperMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .disabled(isMotionLocked)

                    PhotosPicker(
                        selection: $selectedPickerItems,
                        maxSelectionCount: 8,
                        matching: .images
                    ) {
                        Label("Add Photos from Library (Fixed or Slideshow)", systemImage: "photo.on.rectangle.angled")
                    }
                    .disabled(isMotionLocked)
                    .onChange(of: selectedPickerItems) { _, items in
                        Task {
                            for item in items {
                                if let data = try? await item.loadTransferable(type: Data.self) {
                                    wallpaperStore.addPhotoData(data)
                                }
                            }
                            selectedPickerItems.removeAll()
                        }
                    }

                    if wallpaperStore.mode == .rotatingPhotos {
                        Picker("Slideshow Turn", selection: $wallpaperStore.rotationIntervalSeconds) {
                            Text("15 seconds").tag(15.0)
                            Text("1 minute").tag(60.0)
                            Text("5 minutes").tag(300.0)
                        }
                        .disabled(isMotionLocked)
                    }

                    // Live Round-Glass Editor Preview (526:300 ratio)
                    if let active = wallpaperStore.activePhoto,
                       wallpaperStore.mode == .fixedPhoto || wallpaperStore.mode == .rotatingPhotos {
                        roundGlassPhotoEditor(for: active)
                    }

                    if !wallpaperStore.photos.isEmpty {
                        ForEach(Array(wallpaperStore.photos.enumerated()), id: \.element.id) { index, photo in
                            HStack {
                                Button("Photo \(index + 1)") {
                                    wallpaperStore.activePhotoIndex = index
                                }
                                Spacer()
                                if index == wallpaperStore.activePhotoIndex {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(WayFindrDesignTokens.Colors.nominalGreen)
                                }
                                Button(role: .destructive) {
                                    wallpaperStore.removePhoto(id: photo.id)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }

                // 3. Handlebar Joystick (3 Ready-Made Profiles) & Siri/Gemini
                Section(localizer.t(.joystick)) {
                    HStack {
                        Text("Controller")
                        Spacer()
                        Text(joystick.connectedDeviceName ?? "Ready (Bluetooth HID / Gamepad)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Picker("Profile", selection: $joystick.selectedProfile) {
                        ForEach(JoystickProfile.allCases) { profile in
                            Text(profile.rawValue).tag(profile)
                        }
                    }
                    .disabled(isMotionLocked)

                    Text(joystick.selectedProfile.mappingSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Picker(localizer.t(.voiceAssistant), selection: $voiceAssistant.preferredProvider) {
                        ForEach(VoiceAssistantProvider.allCases) { provider in
                            Text(provider.rawValue).tag(provider)
                        }
                    }
                    .disabled(isMotionLocked)

                    if voiceAssistant.preferredProvider == .geminiAPIKeychain {
                        HStack {
                            SecureField("Gemini API Key (saved in Keychain)", text: $geminiKeyInput)
                            Button("Save") {
                                voiceAssistant.saveGeminiAPIKey(geminiKeyInput)
                                geminiKeyInput = ""
                            }
                            .buttonStyle(.bordered)
                            .disabled(geminiKeyInput.isEmpty || isMotionLocked)
                        }
                    }

                    Button("Simulate Incoming Call (Test Joystick Answer/Hang Up)") {
                        mediaCall.triggerDemoIncomingCall()
                        dismiss()
                    }
                }

                // 4. Info Ring Live Weather Refresh
                Section("Info Ring (Open-Meteo + Device Sensors)") {
                    Button {
                        infoRing.refreshEnvironment(
                            latitude: mapCoordinate.latitude,
                            longitude: mapCoordinate.longitude,
                            force: true
                        )
                    } label: {
                        HStack {
                            Label("Refresh Live Weather, Wind, UV & AQI", systemImage: "cloud.sun.rain.fill")
                            Spacer()
                            if infoRing.isRefreshing {
                                ProgressView()
                            }
                        }
                    }
                }
            }
            .navigationTitle(localizer.t(.dashSettings))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(localizer.t(.done)) { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private func roundGlassPhotoEditor(for photo: SavedDashPhoto) -> some View {
        let cropBinding = Binding<RoundGlassPhotoCrop>(
            get: { photo.crop },
            set: { wallpaperStore.updateCrop(for: photo.id, crop: $0) }
        )

        VStack(spacing: WayFindrDesignTokens.Spacing.xs) {
            Text("Round-Glass Editor (Drag & Zoom)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            ZStack {
                if let uiImage = wallpaperStore.loadUIImage(for: photo) {
                    Image(uiImage: uiImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 263, height: 150)
                        .scaleEffect(photo.crop.scale)
                        .offset(x: photo.crop.offsetX * 0.5, y: photo.crop.offsetY * 0.5)
                        .blur(radius: photo.crop.blurRadius)
                        .overlay(Color.black.opacity(photo.crop.dimOpacity))
                }
            }
            .frame(width: 263, height: 150)
            .clipShape(RoundedRectangle(cornerRadius: 75, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 75, style: .continuous)
                    .strokeBorder(WayFindrDesignTokens.Colors.telemetryAccent, lineWidth: 2)
            )
            .gesture(
                DragGesture()
                    .onChanged { value in
                        var next = photo.crop
                        next.offsetX = min(max(value.translation.width * 2.0, -180), 180)
                        next.offsetY = min(max(value.translation.height * 2.0, -120), 120)
                        cropBinding.wrappedValue = next
                    }
            )

            VStack(spacing: 4) {
                HStack {
                    Text("Zoom")
                        .font(.caption2)
                        .frame(width: 44, alignment: .leading)
                    Slider(value: cropBinding.scale, in: 0.8...2.5)
                }
                HStack {
                    Text("Dim")
                        .font(.caption2)
                        .frame(width: 44, alignment: .leading)
                    Slider(value: cropBinding.dimOpacity, in: 0.0...0.75)
                }
                HStack {
                    Text("Blur")
                        .font(.caption2)
                        .frame(width: 44, alignment: .leading)
                    Slider(value: cropBinding.blurRadius, in: 0.0...12.0)
                }
            }
        }
        .padding(.vertical, WayFindrDesignTokens.Spacing.xs)
        .disabled(isMotionLocked)
    }
}

// MARK: - 7. Contextual "?" Help Sheet

public struct WayFindrHelpSheet: View {
    @ObservedObject public var localizer: WayFindrLocalizer
    @Environment(\.dismiss) private var dismiss

    public init(localizer: WayFindrLocalizer) {
        self.localizer = localizer
    }

    public var body: some View {
        NavigationStack {
            List {
                helpSection(
                    icon: "arrow.triangle.turn.up.right.diamond.fill",
                    title: "Navigation Cards & OpenStreetMap",
                    detail: "The top dash card displays your next maneuver, distance, live Arrival Time (ETA), and Time Left. Tap OSM (when stopped) to switch Vector / Night / OpenTopoMap styles, search destinations via Nominatim, route via OSRM, find Fuel/Mechanics, or download offline mountain corridors."
                )
                helpSection(
                    icon: "music.note.list",
                    title: "Music & Calls on the Dash",
                    detail: "See the current track & artist with tactile Previous / Play-Pause / Next controls. When a call arrives, the dash switches to an Answer / Hang Up card controlled directly by your handlebar joystick."
                )
                helpSection(
                    icon: "gamecontroller.fill",
                    title: "Handlebar Joystick & Siri / Gemini",
                    detail: "Pair a Bluetooth handlebar joystick or HID keypad (3 ready-made profiles: Himalayan 5-Way, BarButtons/WunderLINQ, Compact Media+Nav) to pan/zoom the map, control music & calls, and trigger Siri or Google Gemini hands-free."
                )
                helpSection(
                    icon: "cloud.sun.rain.fill",
                    title: "Info Ring",
                    detail: "Shows live Rain %, Wind speed & direction, UV index, Air Quality (AQI), next Sunrise/Sunset, iPhone Battery, Network Signal, and GPS accuracy in meters."
                )
                helpSection(
                    icon: "photo.fill",
                    title: "Round-Glass Wallpaper",
                    detail: "Choose Live Map, the Dynamic Road & Sky (adapting to time of day & live weather), a Fixed Photo, or a rotating Photo Slideshow framed with the Round-Glass zoom/pan/dim editor."
                )
                helpSection(
                    icon: "lock.shield.fill",
                    title: "Pocket Lock & Riding Safety",
                    detail: "Tap Pocket Lock so your phone can ride in your jacket pocket with the screen off (proximity sensor + true-black OLED) while GPS, CarPlay, TPMS alerts, and joystick audio keep running. Hold the unlock ring for 1.5 seconds to exit. Setup forms automatically lock above 5 km/h."
                )
            }
            .navigationTitle(localizer.t(.helpTitle))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(localizer.t(.done)) { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private func helpSection(icon: String, title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: WayFindrDesignTokens.Spacing.xxs + 2) {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.bold))
                .foregroundStyle(WayFindrDesignTokens.Colors.telemetryAccent)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}
