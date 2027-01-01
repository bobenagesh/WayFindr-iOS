//
//  ControlsGuideView.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Reusable animated Handlebar Controls Tour (.tour) and Settings Reference (.helpPage).
//  Pure SwiftUI vector animations driven by TimelineView (zero third-party deps, Swift 6 strict-concurrency clean).
//

import SwiftUI

public enum ControlsGuideMode: Equatable, Sendable {
    case tour
    case helpPage
}

public enum JoystickDemoKind: Int, CaseIterable, Identifiable, Sendable {
    case shortTapAndDirections = 0
    case holdCenterMenu = 1
    case avoidOEMSquareKey = 2

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .shortTapAndDirections: return "Short Tap & 4-Way Nudge"
        case .holdCenterMenu: return "Hold Center = Back to Menu"
        case .avoidOEMSquareKey: return "Avoid the OEM Square Key"
        }
    }

    public var subtitle: String {
        switch self {
        case .shortTapAndDirections:
            return "Nudge Up/Down/Left/Right to scroll, zoom, or change tracks. Quick center press (0x05) triggers the screen's primary action: Select • Play/Pause • Call • Refresh."
        case .holdCenterMenu:
            return "Press and hold the center joystick (~1s) from Music, Phone, Weather, OBD-II, TPMS, or Navigation to return cleanly to the 2×3 Menu."
        case .avoidOEMSquareKey:
            return "Royal Enfield's cluster intercepts the top square key for its native \"Exit Navigation?\" prompt. If it pops up, select Decline and use Hold Center instead."
        }
    }

    public var badgeText: String {
        switch self {
        case .shortTapAndDirections: return "Select • Play/Pause • Call • Refresh"
        case .holdCenterMenu: return "Works on Music, Phone, Weather, OBD-II, TPMS & Nav"
        case .avoidOEMSquareKey: return "If \"Exit Navigation?\" appears, choose Decline"
        }
    }
}

private struct ControlCheatRow: Identifiable, Sendable {
    let id: String
    let icon: String
    let screen: String
    let bindings: String
}

private let v234CheatSheet: [ControlCheatRow] = [
    ControlCheatRow(
        id: "idle",
        icon: "moon.zzz.fill",
        screen: "Idle Overlay (30s stationary)",
        bindings: "Any tap wakes to Menu (first tap swallowed); riding above ~3–5 km/h dismisses automatically."
    ),
    ControlCheatRow(
        id: "menu",
        icon: "square.grid.2x2.fill",
        screen: "Menu (2×3)",
        bindings: "Short Center = Open • Up/Down = Toggle row • Left/Right = Prev/Next tile."
    ),
    ControlCheatRow(
        id: "nav",
        icon: "location.north.fill",
        screen: "Navigation",
        bindings: "Short or Hold Center = Exit to Menu • Up/Down = Zoom In/Out • Right = Recenter • Left = Cycle voice."
    ),
    ControlCheatRow(
        id: "music",
        icon: "music.note",
        screen: "Music",
        bindings: "Short Center = Play/Pause • Hold Center = Back to Menu • Up/Down = Volume • Left/Right = Prev/Next track."
    ),
    ControlCheatRow(
        id: "phone",
        icon: "phone.fill",
        screen: "Phone",
        bindings: "Short Center = Call (or Back to Menu when empty) • Hold Center = Back to Menu • Up/Down = Scroll • Left/Right = Switch tabs."
    ),
    ControlCheatRow(
        id: "telemetry",
        icon: "gauge.with.dots.needle.67percent",
        screen: "Weather / OBD-II / TPMS",
        bindings: "Short Center = Refresh • Hold Center = Back to Menu • Left/Right = Switch screen • TPMS Up/Down = Toggle PSI/bar."
    )
]

// MARK: - Main Reusable View

public struct ControlsGuideView: View {
    public let mode: ControlsGuideMode
    public let onComplete: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var currentPage: Int = 0
    @State private var isReplayTourPresented: Bool = false

    public init(mode: ControlsGuideMode, onComplete: (() -> Void)? = nil) {
        self.mode = mode
        self.onComplete = onComplete
    }

    private var isLight: Bool { colorScheme == .light }

    public var body: some View {
        switch mode {
        case .tour:
            tourBody
        case .helpPage:
            helpPageBody
        }
    }

    // MARK: - Mode 1: First-Launch Swipeable Tour

    private var tourBody: some View {
        NavigationStack {
            VStack(spacing: 0) {
                TabView(selection: $currentPage) {
                    ForEach(JoystickDemoKind.allCases) { demo in
                        VStack(spacing: 20) {
                            Spacer(minLength: 8)
                            AnimatedJoystickDiagram(demo: demo)
                                .frame(height: 220)
                                .padding(.horizontal, 16)

                            VStack(spacing: 10) {
                                Text(demo.title)
                                    .font(MargTypography.poppins(21, weight: .bold))
                                    .multilineTextAlignment(.center)
                                Text(demo.subtitle)
                                    .font(MargTypography.poppins(13.5))
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false, vertical: true)
                                Text(demo.badgeText)
                                    .font(MargTypography.poppins(11.5, weight: .semibold))
                                    .foregroundStyle(demo == .avoidOEMSquareKey ? MargPalette.warningOrange : MargPalette.actionBlue)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(
                                        Capsule().fill(
                                            (demo == .avoidOEMSquareKey ? MargPalette.warningOrange : MargPalette.actionBlue)
                                                .opacity(0.14)
                                        )
                                    )
                            }
                            .padding(.horizontal, 24)
                            Spacer(minLength: 16)
                        }
                        .tag(demo.rawValue)
                    }

                    // Final Slide: Compact Cheat Sheet
                    ScrollView(showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Screen-by-Screen Quick Reference")
                                .font(MargTypography.poppins(19, weight: .bold))
                                .padding(.top, 8)
                            cheatSheetList
                        }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 24)
                    }
                    .tag(JoystickDemoKind.allCases.count)
                }
                .tabViewStyle(.page(indexDisplayMode: .always))

                // Bottom Next / Done Action Bar
                HStack(spacing: 12) {
                    let lastPage = JoystickDemoKind.allCases.count
                    Button {
                        if currentPage < lastPage {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                currentPage += 1
                            }
                        } else {
                            finishTour()
                        }
                    } label: {
                        Text(currentPage < lastPage ? "Next" : "Start Riding")
                            .font(MargTypography.poppins(15, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(MargPalette.actionBlue))
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }
            .background(isLight ? MargPalette.lightCanvas : MargPalette.darkCanvas)
            .navigationTitle("Handlebar Controls")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Skip") {
                        finishTour()
                    }
                    .font(MargTypography.poppins(13, weight: .semibold))
                }
            }
        }
        .interactiveDismissDisabled(false)
    }

    private func finishTour() {
        onComplete?()
        dismiss()
    }

    // MARK: - Mode 2: Settings Scrollable Controls & Help Page

    private var helpPageBody: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                // Interactive Animated Cards Carousel
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("5-Way Joystick Basics")
                            .font(MargTypography.poppins(16, weight: .bold))
                        Spacer()
                        Button {
                            isReplayTourPresented = true
                        } label: {
                            Label("Replay Tour", systemImage: "play.circle.fill")
                                .font(MargTypography.poppins(12.5, weight: .semibold))
                                .foregroundStyle(MargPalette.actionBlue)
                        }
                    }

                    TabView {
                        ForEach(JoystickDemoKind.allCases) { demo in
                            VStack(spacing: 12) {
                                AnimatedJoystickDiagram(demo: demo)
                                    .frame(height: 175)
                                Text(demo.title)
                                    .font(MargTypography.poppins(15, weight: .bold))
                                Text(demo.subtitle)
                                    .font(MargTypography.poppins(12))
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 12)
                                Text(demo.badgeText)
                                    .font(MargTypography.poppins(11, weight: .semibold))
                                    .foregroundStyle(demo == .avoidOEMSquareKey ? MargPalette.warningOrange : MargPalette.actionBlue)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(
                                        Capsule().fill(
                                            (demo == .avoidOEMSquareKey ? MargPalette.warningOrange : MargPalette.actionBlue)
                                                .opacity(0.14)
                                        )
                                    )
                            }
                            .padding(.vertical, 12)
                            .padding(.horizontal, 8)
                            .frame(maxWidth: .infinity)
                            .background(
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .fill(isLight ? Color.white : Color.white.opacity(0.06))
                            )
                            .padding(.horizontal, 2)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .always))
                    .frame(height: 350)
                }

                // Full Screen-by-Screen Reference
                VStack(alignment: .leading, spacing: 10) {
                    Text("Screen-by-Screen Reference")
                        .font(MargTypography.poppins(16, weight: .bold))
                    cheatSheetList
                }
            }
            .padding(18)
        }
        .background(isLight ? MargPalette.lightCanvas : MargPalette.darkCanvas)
        .navigationTitle("Controls & Help")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $isReplayTourPresented) {
            ControlsGuideView(mode: .tour)
        }
    }

    private var cheatSheetList: some View {
        VStack(spacing: 10) {
            ForEach(v234CheatSheet) { row in
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: row.icon)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(MargPalette.actionBlue)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(MargPalette.actionBlue.opacity(0.14)))

                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.screen)
                            .font(MargTypography.poppins(13.5, weight: .bold))
                        Text(row.bindings)
                            .font(MargTypography.poppins(12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(isLight ? Color.white : Color.white.opacity(0.06))
                )
            }
        }
    }
}

// MARK: - Lightweight Looping Vector Animations (TimelineView, Zero External Assets)

public struct AnimatedJoystickDiagram: View {
    public let demo: JoystickDemoKind
    @Environment(\.colorScheme) private var colorScheme

    public init(demo: JoystickDemoKind) {
        self.demo = demo
    }

    private var isLight: Bool { colorScheme == .light }

    public var body: some View {
        TimelineView(.periodic(from: .now, by: 0.05)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            ZStack {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(isLight ? Color.black.opacity(0.04) : Color.white.opacity(0.05))

                switch demo {
                case .shortTapAndDirections:
                    shortTapCanvas(t: t)
                case .holdCenterMenu:
                    holdCenterCanvas(t: t)
                case .avoidOEMSquareKey:
                    oemSquareCautionCanvas(t: t)
                }
            }
        }
    }

    // Demo 1: Up -> Right -> Down -> Left -> Quick Center Pulse (5s cycle)
    private func shortTapCanvas(t: TimeInterval) -> some View {
        let cycle = t.truncatingRemainder(dividingBy: 5.0)
        let phase = Int(cycle) // 0=Up, 1=Right, 2=Down, 3=Left, 4=Center Tap
        let subFrac = cycle - Double(phase)
        let centerPulse = (phase == 4 && subFrac < 0.45)

        let dx: CGFloat = (phase == 1) ? 10 : (phase == 3 ? -10 : 0)
        let dy: CGFloat = (phase == 0) ? -10 : (phase == 2 ? 10 : 0)

        return ZStack {
            // Outer 5-way housing ring
            Circle()
                .stroke(Color.secondary.opacity(0.28), lineWidth: 2)
                .frame(width: 132, height: 132)

            // Directional arrows
            directionArrow("chevron.up", active: phase == 0, offset: CGSize(width: 0, height: -48))
            directionArrow("chevron.right", active: phase == 1, offset: CGSize(width: 48, height: 0))
            directionArrow("chevron.down", active: phase == 2, offset: CGSize(width: 0, height: 48))
            directionArrow("chevron.left", active: phase == 3, offset: CGSize(width: -48, height: 0))

            // Quick pulse ring on center tap
            if centerPulse {
                Circle()
                    .stroke(MargPalette.streamingGreen.opacity(1.0 - subFrac * 2.0), lineWidth: 3)
                    .frame(width: 46 + CGFloat(subFrac) * 44, height: 46 + CGFloat(subFrac) * 44)
            }

            // Thumbstick cap
            Circle()
                .fill(centerPulse ? MargPalette.streamingGreen : MargPalette.actionBlue)
                .frame(width: centerPulse ? 40 : 44, height: centerPulse ? 40 : 44)
                .shadow(color: MargPalette.actionBlue.opacity(0.35), radius: 6)
                .overlay(
                    Text(phase == 4 ? "TAP" : "5W")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                )
                .offset(x: dx, y: dy)
                .animation(.easeOut(duration: 0.16), value: phase)
        }
    }

    private func directionArrow(_ symbol: String, active: Bool, offset: CGSize) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 14, weight: .bold))
            .foregroundStyle(active ? MargPalette.actionBlue : Color.secondary.opacity(0.45))
            .scaleEffect(active ? 1.25 : 1.0)
            .offset(offset)
            .animation(.easeOut(duration: 0.15), value: active)
    }

    // Demo 2: 1.2s circular ring fill -> 2x3 Menu grid badge reveal (2.8s cycle)
    private func holdCenterCanvas(t: TimeInterval) -> some View {
        let cycle = t.truncatingRemainder(dividingBy: 2.8)
        let fillProgress = min(1.0, max(0.0, cycle / 1.2))
        let showMenuGrid = cycle >= 1.25

        return HStack(spacing: 26) {
            ZStack {
                Circle()
                    .stroke(Color.secondary.opacity(0.25), lineWidth: 6)
                    .frame(width: 84, height: 84)

                Circle()
                    .trim(from: 0, to: CGFloat(fillProgress))
                    .stroke(
                        showMenuGrid ? MargPalette.streamingGreen : MargPalette.actionBlue,
                        style: StrokeStyle(lineWidth: 6, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                    .frame(width: 84, height: 84)

                Circle()
                    .fill(showMenuGrid ? MargPalette.streamingGreen : MargPalette.actionBlue.opacity(0.85))
                    .frame(width: 52, height: 52)
                    .scaleEffect(cycle < 1.2 ? 0.92 : 1.0)
                    .overlay(
                        Text("HOLD")
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                    )
            }

            Image(systemName: "arrow.right")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(showMenuGrid ? MargPalette.streamingGreen : Color.secondary.opacity(0.4))

            // 2x3 Menu Grid Badge
            VStack(spacing: 5) {
                HStack(spacing: 5) {
                    menuMiniTile("location.north.fill", highlighted: showMenuGrid)
                    menuMiniTile("music.note", highlighted: false)
                    menuMiniTile("phone.fill", highlighted: false)
                }
                HStack(spacing: 5) {
                    menuMiniTile("cloud.sun.fill", highlighted: false)
                    menuMiniTile("gauge.medium", highlighted: false)
                    menuMiniTile("tirepressure", highlighted: false)
                }
                Text("2×3 MENU")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(showMenuGrid ? MargPalette.streamingGreen : .secondary)
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isLight ? Color.white : Color.white.opacity(0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(showMenuGrid ? MargPalette.streamingGreen : Color.secondary.opacity(0.22), lineWidth: 1.5)
                    )
            )
            .scaleEffect(showMenuGrid ? 1.04 : 0.96)
            .opacity(showMenuGrid ? 1.0 : 0.55)
        }
    }

    private func menuMiniTile(_ symbol: String, highlighted: Bool) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(highlighted ? .white : .secondary)
            .frame(width: 24, height: 22)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(highlighted ? MargPalette.actionBlue : Color.secondary.opacity(0.18))
            )
    }

    // Demo 3: OEM Square Key with pulsing amber caution ring (2.0s cycle)
    private func oemSquareCautionCanvas(t: TimeInterval) -> some View {
        let cycle = t.truncatingRemainder(dividingBy: 2.0)
        let pulse = 0.5 + 0.5 * sin(cycle * .pi)

        return HStack(spacing: 22) {
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(MargPalette.warningOrange.opacity(0.35 + 0.55 * pulse), lineWidth: 3)
                    .frame(width: 78 + CGFloat(pulse) * 10, height: 78 + CGFloat(pulse) * 10)

                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(MargPalette.warningOrange.opacity(0.18))
                    .frame(width: 64, height: 64)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(MargPalette.warningOrange, lineWidth: 2.5)
                            .frame(width: 26, height: 26)
                    )

                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(MargPalette.warningOrange)
                    .offset(x: 24, y: -24)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("OEM Cluster Prompt")
                    .font(MargTypography.poppins(12.5, weight: .bold))
                    .foregroundStyle(MargPalette.warningOrange)
                Text("Exit Navigation?")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                HStack(spacing: 6) {
                    Text("Confirm")
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.secondary.opacity(0.2)))
                    Text("Decline ✓")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(MargPalette.streamingGreen))
                }
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isLight ? Color.white : Color.white.opacity(0.08))
            )
        }
    }
}
