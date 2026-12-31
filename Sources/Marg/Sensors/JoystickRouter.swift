//
//  JoystickRouter.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Single Authoritative Top-Level Dash FSM & Handlebar Switchgear Router:
//  - Root state: `.menu(selectedIndex: 0...5)` (cold launch default) + 6 sibling screens.
//  - Orthogonal `isIdleOverlayVisible` driven strictly by genuine user input inactivity
//    (suppressed while actively navigating or moving > 2 km/h; wake press absorbed cleanly).
//  - Every handlebar press logs structured `[INPUT]` telemetry with full non-truncated hex.
//

import Combine
import Foundation

@MainActor
public final class JoystickRouter: ObservableObject {
    @Published public var rootScreen: DashRootScreen = .menu(selectedIndex: 0)
    @Published public var isIdleOverlayVisible: Bool = false
    @Published public var phoneSubTab: MargPhoneSubTab = .incoming
    @Published public var phoneListCursor: Int = 0
    @Published public var showTPMSInBar: Bool = false
    @Published public private(set) var lastActionSummary: String = "Menu Ready"
    @Published public private(set) var lastUserInputAt: Date = Date()

    /// Derived single-source-of-truth helpers (zero duplicate state).
    public var isMenuDrawerOpen: Bool {
        if case .menu = rootScreen { return true }
        return false
    }

    public var menuCursorIndex: Int {
        if case .menu(let idx) = rootScreen { return idx }
        return TripperDashScreen.allCases.firstIndex(of: activeScreen) ?? 0
    }

    public var activeScreen: TripperDashScreen {
        get {
            switch rootScreen {
            case .menu(let idx):
                let all = TripperDashScreen.allCases
                return all.indices.contains(idx) ? all[idx] : .navigation
            case .navigation: return .navigation
            case .music: return .music
            case .phone: return .phone
            case .weather: return .weather
            case .obd: return .obd
            case .tpms: return .tpms
            }
        }
        set {
            rootScreen = DashRootScreen(screen: newValue)
        }
    }

    public var isIdle: Bool {
        get { isIdleOverlayVisible }
        set { isIdleOverlayVisible = newValue }
    }

    public var isCallVisibleProvider: (() -> Bool)?
    public var isNavigatingProvider: (() -> Bool)?
    /// Returns true when bike speed exceeds ~2 km/h so Idle Clock never pops up mid-ride.
    public var isMovingFastProvider: (() -> Bool)?
    public var idleTimeoutSeconds: TimeInterval = 30.0
    public var onIdleStateChanged: ((Bool) -> Void)?
    public var onExitNavigationToMenu: (() -> Void)?
    public var onAnswerCall: (() -> Void)?
    public var onRejectOrEndCall: (() -> Void)?
    public var onPhoneCallBack: ((MargPhoneSubTab, Int) -> Void)?
    public var onNextTrack: (() -> Void)?
    public var onPrevTrack: (() -> Void)?
    public var onTogglePlayPause: (() -> Void)?
    public var onVolumeUp: (() -> Void)?
    public var onVolumeDown: (() -> Void)?
    public var onZoomIn: (() -> Void)?
    public var onZoomOut: (() -> Void)?
    public var onCycleVoiceMode: (() -> Void)?
    public var onRecenterMap: (() -> Void)?
    public var onScreenChanged: ((TripperDashScreen) -> Void)?

    private var inactivityTask: Task<Void, Never>?

    public init() {}

    /// Call ONLY on genuine user interaction (joystick press or explicit phone ride/route controls).
    /// NEVER call from keep-alive ticks, GPS fixes, telemetry polling, or frame renders.
    public func recordUserInteraction(now: Date = Date()) {
        lastUserInputAt = now
        resetInactivityTimer()
    }

    public func resetInactivityTimer() {
        inactivityTask?.cancel()
        let timeoutNs = UInt64(max(1.0, idleTimeoutSeconds) * 1_000_000_000)
        inactivityTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNs)
            guard !Task.isCancelled, let self else { return }
            self.evaluateIdleTransition()
        }
    }

    public func evaluateIdleTransition(now: Date = Date()) {
        let elapsed = now.timeIntervalSince(lastUserInputAt)
        let isNavigating = isNavigatingProvider?() ?? false
        let isMoving = isMovingFastProvider?() ?? false
        guard !isNavigating && !isMoving else {
            // Re-check later when stopped; do NOT mutate lastUserInputAt.
            resetInactivityTimer()
            return
        }
        guard elapsed >= idleTimeoutSeconds - 0.1 else {
            resetInactivityTimer()
            return
        }
        if !isIdleOverlayVisible {
            isIdleOverlayVisible = true
            lastActionSummary = "Idle Clock Overlay"
            DashAuditLogger.shared.log("IDLE", "state=shown elapsed=\(Int(elapsed))s screen=\(rootScreen.logLabel)")
            onIdleStateChanged?(true)
        }
    }

    public func stopInactivityTimer() {
        inactivityTask?.cancel()
        inactivityTask = nil
    }

    public func returnToMenu(selecting screen: TripperDashScreen? = nil) {
        let idx: Int
        if let screen, let found = TripperDashScreen.allCases.firstIndex(of: screen) {
            idx = found
        } else {
            idx = menuCursorIndex
        }
        rootScreen = .menu(selectedIndex: idx)
        lastActionSummary = "Menu: \(TripperDashScreen.allCases[idx].rawValue)"
    }

    public func handle(key: FiveWayJoystickKey, rawCode: UInt8 = 0) {
        let screenBefore = rootScreen.logLabel
        let focusBefore = menuCursorIndex
        let rawHex = DashAuditLogger.hex(Data([rawCode]))
        let callVisible = isCallVisibleProvider?() ?? false

        // 0. Wake from Idle Clock overlay: consume the single wake press cleanly without opening a tile.
        if isIdleOverlayVisible && !callVisible {
            let elapsed = Int(Date().timeIntervalSince(lastUserInputAt))
            isIdleOverlayVisible = false
            recordUserInteraction()
            if case .menu = rootScreen {
                // Already on root menu
            } else {
                rootScreen = .menu(selectedIndex: focusBefore)
            }
            lastActionSummary = "Wake -> Menu"
            DashAuditLogger.shared.log("IDLE", "state=woken_by_input elapsed=\(elapsed)s key=\(key.rawValue)")
            DashAuditLogger.shared.log("INPUT", "screen=\(screenBefore) rawHex=\(rawHex) action=wake_swallowed focusBefore=\(focusBefore) focusAfter=\(menuCursorIndex)")
            onIdleStateChanged?(false)
            return
        }

        recordUserInteraction()

        // 1. Incoming / Active Call Priority: Up = Answer, Down = Reject / End
        if callVisible {
            switch key {
            case .up:
                lastActionSummary = "Call: Answer (Up)"
                onAnswerCall?()
                logInput(screenBefore, rawHex, "call_answer", focusBefore)
                return
            case .down:
                lastActionSummary = "Call: Reject / End (Down)"
                onRejectOrEndCall?()
                logInput(screenBefore, rawHex, "call_reject", focusBefore)
                return
            default:
                break
            }
        }

        // 2. Top-Level Root Menu (`.menu(selectedIndex: 0...5)` — 2x3 Grid)
        if case .menu(let currentIdx) = rootScreen {
            let count = TripperDashScreen.allCases.count
            switch key {
            case .right:
                let next = (currentIdx + 1) % count
                rootScreen = .menu(selectedIndex: next)
                lastActionSummary = "Menu: \(TripperDashScreen.allCases[next].rawValue)"
                logInput(screenBefore, rawHex, "menu_right", focusBefore)
            case .left:
                let next = (currentIdx + count - 1) % count
                rootScreen = .menu(selectedIndex: next)
                lastActionSummary = "Menu: \(TripperDashScreen.allCases[next].rawValue)"
                logInput(screenBefore, rawHex, "menu_left", focusBefore)
            case .down, .up:
                let next = (currentIdx + 3) % count
                rootScreen = .menu(selectedIndex: next)
                lastActionSummary = "Menu: \(TripperDashScreen.allCases[next].rawValue)"
                logInput(screenBefore, rawHex, "menu_row", focusBefore)
            case .centerTap:
                let chosen = TripperDashScreen.allCases[currentIdx]
                selectScreen(chosen)
                logInput(screenBefore, rawHex, "menu_open_\(chosen.rawValue)", focusBefore)
            case .homeButton, .centerLongPress:
                // Already at top-level menu; keep focus cleanly without jumping unexpectedly.
                logInput(screenBefore, rawHex, "menu_home_noop", focusBefore)
            }
            return
        }

        // 3. Dedicated LHS Home / Back from any sibling screen -> return to `.menu`
        if key == .homeButton || key == .centerLongPress {
            if rootScreen == .navigation {
                if let onExitNavigationToMenu {
                    onExitNavigationToMenu()
                } else {
                    returnToMenu(selecting: .navigation)
                }
                logInput(screenBefore, rawHex, "exit_nav_to_menu", focusBefore)
            } else {
                let current = activeScreen
                returnToMenu(selecting: current)
                onScreenChanged?(current)
                logInput(screenBefore, rawHex, "back_to_menu", focusBefore)
            }
            return
        }

        // 4. Context-Aware Sibling Screen Bindings
        switch rootScreen {
        case .menu:
            break

        case .music:
            switch key {
            case .up:
                lastActionSummary = "Music: Volume +"
                onVolumeUp?()
                logInput(screenBefore, rawHex, "music_vol_up", focusBefore)
            case .down:
                lastActionSummary = "Music: Volume -"
                onVolumeDown?()
                logInput(screenBefore, rawHex, "music_vol_down", focusBefore)
            case .left:
                lastActionSummary = "Music: Prev Track"
                onPrevTrack?()
                logInput(screenBefore, rawHex, "music_prev", focusBefore)
            case .right:
                lastActionSummary = "Music: Next Track"
                onNextTrack?()
                logInput(screenBefore, rawHex, "music_next", focusBefore)
            case .centerTap:
                lastActionSummary = "Music: Play / Pause"
                onTogglePlayPause?()
                logInput(screenBefore, rawHex, "music_play_pause", focusBefore)
            default:
                break
            }

        case .navigation:
            switch key {
            case .up:
                lastActionSummary = "Nav: Zoom In"
                onZoomIn?()
                logInput(screenBefore, rawHex, "nav_zoom_in", focusBefore)
            case .down:
                lastActionSummary = "Nav: Zoom Out"
                onZoomOut?()
                logInput(screenBefore, rawHex, "nav_zoom_out", focusBefore)
            case .left:
                lastActionSummary = "Nav: Cycle Voice"
                onCycleVoiceMode?()
                logInput(screenBefore, rawHex, "nav_cycle_voice", focusBefore)
            case .right:
                lastActionSummary = "Nav: Recenter"
                onRecenterMap?()
                logInput(screenBefore, rawHex, "nav_recenter", focusBefore)
            case .centerTap:
                lastActionSummary = "Nav: Exit Route"
                if let onExitNavigationToMenu {
                    onExitNavigationToMenu()
                } else {
                    returnToMenu(selecting: .navigation)
                }
                logInput(screenBefore, rawHex, "nav_center_exit_route", focusBefore)
            default:
                break
            }

        case .phone:
            switch key {
            case .left:
                let tabs = MargPhoneSubTab.allCases
                if let idx = tabs.firstIndex(of: phoneSubTab) {
                    phoneSubTab = tabs[(idx + tabs.count - 1) % tabs.count]
                    phoneListCursor = 0
                    lastActionSummary = "Phone: \(phoneSubTab.rawValue)"
                    logInput(screenBefore, rawHex, "phone_tab_left", focusBefore)
                }
            case .right:
                let tabs = MargPhoneSubTab.allCases
                if let idx = tabs.firstIndex(of: phoneSubTab) {
                    phoneSubTab = tabs[(idx + 1) % tabs.count]
                    phoneListCursor = 0
                    lastActionSummary = "Phone: \(phoneSubTab.rawValue)"
                    logInput(screenBefore, rawHex, "phone_tab_right", focusBefore)
                }
            case .up:
                if phoneSubTab == .incoming {
                    lastActionSummary = "Phone: Answer"
                    onAnswerCall?()
                } else {
                    phoneListCursor = max(0, phoneListCursor - 1)
                    lastActionSummary = "Phone: Scroll Up"
                }
                logInput(screenBefore, rawHex, "phone_up", focusBefore)
            case .down:
                if phoneSubTab == .incoming {
                    lastActionSummary = "Phone: End Call"
                    onRejectOrEndCall?()
                } else {
                    phoneListCursor = min(9, phoneListCursor + 1)
                    lastActionSummary = "Phone: Scroll Down"
                }
                logInput(screenBefore, rawHex, "phone_down", focusBefore)
            case .centerTap:
                if phoneSubTab != .incoming {
                    lastActionSummary = "Phone: Call Back"
                    onPhoneCallBack?(phoneSubTab, phoneListCursor)
                    logInput(screenBefore, rawHex, "phone_callback", focusBefore)
                }
            default:
                break
            }

        case .tpms:
            switch key {
            case .up, .down:
                showTPMSInBar.toggle()
                lastActionSummary = showTPMSInBar ? "TPMS: bar" : "TPMS: PSI"
                logInput(screenBefore, rawHex, "tpms_unit_toggle", focusBefore)
            case .left:
                cycleSibling(delta: -1)
                logInput(screenBefore, rawHex, "tpms_prev_screen", focusBefore)
            case .right:
                cycleSibling(delta: 1)
                logInput(screenBefore, rawHex, "tpms_next_screen", focusBefore)
            case .centerTap:
                lastActionSummary = "TPMS: Refresh"
                logInput(screenBefore, rawHex, "tpms_refresh", focusBefore)
            default:
                break
            }

        case .weather, .obd:
            switch key {
            case .left:
                cycleSibling(delta: -1)
                logInput(screenBefore, rawHex, "sibling_prev", focusBefore)
            case .right:
                cycleSibling(delta: 1)
                logInput(screenBefore, rawHex, "sibling_next", focusBefore)
            case .centerTap:
                lastActionSummary = "\(activeScreen.rawValue): Refresh"
                logInput(screenBefore, rawHex, "sibling_refresh", focusBefore)
            default:
                break
            }
        }
    }

    public func selectScreen(_ screen: TripperDashScreen) {
        isIdleOverlayVisible = false
        rootScreen = DashRootScreen(screen: screen)
        lastActionSummary = "Opened \(screen.rawValue)"
        onScreenChanged?(screen)
    }

    private func cycleSibling(delta: Int) {
        let screens = TripperDashScreen.allCases
        guard let idx = screens.firstIndex(of: activeScreen) else { return }
        let next = screens[(idx + delta + screens.count) % screens.count]
        selectScreen(next)
    }

    private func logInput(_ screenBefore: String, _ rawHex: String, _ action: String, _ focusBefore: Int) {
        DashAuditLogger.shared.log(
            "INPUT",
            "screen=\(screenBefore) rawHex=\(rawHex) action=\(action) focusBefore=\(focusBefore) focusAfter=\(menuCursorIndex) next=\(rootScreen.logLabel)"
        )
    }
}
