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
#if canImport(UIKit)
import UIKit
#endif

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
    /// Fired strictly when transitioning out of `.music` (to `.menu`, another sibling, or Idle overlay)
    /// so `TripperConnectionManager` releases the OEM media bar (`05 17 AA`) only on real Music exits.
    public var onLeavingMusic: (() -> Void)?
    public var onRequestImmediateFrame: (() -> Void)?
    public var phoneListCountProvider: ((MargPhoneSubTab) -> Int)?

    private var inactivityTask: Task<Void, Never>?
    private var consecutiveMovingFixes: Int = 0
    private var localSeq: UInt64 = 0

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
            let wasInMusic = (rootScreen == .music)
            isIdleOverlayVisible = true
            consecutiveMovingFixes = 0
            lastActionSummary = "Idle Clock Overlay"
            DashAuditLogger.shared.log("IDLE", "state=shown elapsed=\(Int(elapsed))s screen=\(rootScreen.logLabel)")
            if wasInMusic {
                onLeavingMusic?()
            }
            onIdleStateChanged?(true)
        }
    }

    /// Automatically dismisses the Idle Clock overlay once the bike sustains movement
    /// (>= 1.0 m/s ≈ 3.6 km/h for 2 consecutive valid GPS fixes with acc < 25 m).
    public func handleMovementSample(speedMps: Double, horizontalAccuracy: Double) {
        guard isIdleOverlayVisible else {
            consecutiveMovingFixes = 0
            return
        }
        let validMovingFix = (horizontalAccuracy >= 0 && horizontalAccuracy < 25.0 && speedMps >= 1.0)
        if validMovingFix {
            consecutiveMovingFixes += 1
            if consecutiveMovingFixes >= 2 {
                consecutiveMovingFixes = 0
                isIdleOverlayVisible = false
                recordUserInteraction()
                lastActionSummary = "Wake -> Moving"
                DashAuditLogger.shared.log("IDLE", "state=dismissed_by_speed spdMs=\(String(format: "%.1f", speedMps)) accM=\(Int(horizontalAccuracy))")
                onIdleStateChanged?(false)
            }
        } else {
            consecutiveMovingFixes = 0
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

    /// Primary entry point from `DashTelemetryStore` — logs `[INPUT-RX]` and `[INPUT-DECISION]`
    /// unconditionally for EVERY press (including debounced duplicates and unmapped codes).
    public func handleRawButtonEvent(_ event: JoystickRawButtonEvent) {
        let startNs = DispatchTime.now().uptimeNanoseconds
        let screenBefore = rootScreen.logLabel
        let focusBefore = menuCursorIndex
        let appState = Self.currentAppStateLabel()
        let rxMs = Int64((event.rxDate.timeIntervalSince1970 * 1000.0).rounded())

        DashAuditLogger.shared.log(
            "INPUT-RX",
            "seq=\(event.seq) rxMs=\(rxMs) dtPrevMs=\(event.dtPrevMs) tlv=\(event.tlvHex) payload=\(event.payloadHex) fullPkt=\(event.fullPktHex) screen=\(screenBefore) focus=\(focusBefore) idle=\(isIdleOverlayVisible) appState=\(appState)"
        )

        if event.isDebouncedDuplicate {
            emitDecision(seq: event.seq, outcome: "dropped_debounce", action: "same_key_bounce", focusBefore: focusBefore, startNs: startNs, dirtyFrame: false)
            return
        }

        guard let key = event.mappedKey else {
            emitDecision(seq: event.seq, outcome: "ignored_unmapped", action: "unmapped_code_\(String(format: "%02X", event.rawCode))", focusBefore: focusBefore, startNs: startNs, dirtyFrame: false)
            return
        }

        dispatchKey(key, rawCode: event.rawCode, seq: event.seq, focusBefore: focusBefore, startNs: startNs)
    }

    public func handle(key: FiveWayJoystickKey, rawCode: UInt8 = 0) {
        localSeq &+= 1
        let seq = localSeq
        let startNs = DispatchTime.now().uptimeNanoseconds
        let screenBefore = rootScreen.logLabel
        let focusBefore = menuCursorIndex
        let rawHex = DashAuditLogger.fullHex(Data([rawCode]))
        let rxMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())

        DashAuditLogger.shared.log(
            "INPUT-RX",
            "seq=\(seq) rxMs=\(rxMs) dtPrevMs=-1 tlv=0900 payload=\(rawHex) fullPkt=\(rawHex) screen=\(screenBefore) focus=\(focusBefore) idle=\(isIdleOverlayVisible) appState=\(Self.currentAppStateLabel())"
        )

        dispatchKey(key, rawCode: rawCode, seq: seq, focusBefore: focusBefore, startNs: startNs)
    }

    private func dispatchKey(_ key: FiveWayJoystickKey, rawCode: UInt8, seq: UInt64, focusBefore: Int, startNs: UInt64) {
        let rawHex = DashAuditLogger.fullHex(Data([rawCode]))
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
            DashAuditLogger.shared.log("IDLE", "state=woken_by_input elapsed=\(elapsed)s rawHex=\(rawHex)")
            onIdleStateChanged?(false)
            emitDecision(seq: seq, outcome: "wake_swallowed", action: "wake_to_menu", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            return
        }

        recordUserInteraction()

        // 1. Incoming / Active Call Priority: Up = Answer, Down = Reject / End
        if callVisible {
            switch key {
            case .up:
                lastActionSummary = "Call: Answer (Up)"
                onAnswerCall?()
                emitDecision(seq: seq, outcome: "handled", action: "call_answer", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
                return
            case .down:
                lastActionSummary = "Call: Reject / End (Down)"
                onRejectOrEndCall?()
                emitDecision(seq: seq, outcome: "handled", action: "call_reject", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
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
                emitDecision(seq: seq, outcome: "handled", action: "menu_right", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            case .left:
                let next = (currentIdx + count - 1) % count
                rootScreen = .menu(selectedIndex: next)
                lastActionSummary = "Menu: \(TripperDashScreen.allCases[next].rawValue)"
                emitDecision(seq: seq, outcome: "handled", action: "menu_left", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            case .down, .up:
                let next = (currentIdx + 3) % count
                rootScreen = .menu(selectedIndex: next)
                lastActionSummary = "Menu: \(TripperDashScreen.allCases[next].rawValue)"
                emitDecision(seq: seq, outcome: "handled", action: "menu_row", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            case .centerTap:
                let chosen = TripperDashScreen.allCases[currentIdx]
                selectScreen(chosen)
                emitDecision(seq: seq, outcome: "handled", action: "menu_open_\(chosen.rawValue)", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            case .homeButton, .centerLongPress:
                emitDecision(seq: seq, outcome: "handled", action: "menu_home_noop", focusBefore: focusBefore, startNs: startNs, dirtyFrame: false)
            }
            return
        }

        // 3. Uniform Exit to 6-Function `.menu` from ANY sibling screen:
        //    - `0x18` (long center hold) is the primary OEM-safe Back-to-Menu key across all sub-screens.
        //    - `0x12` / `0x08` / `0x20` (`.homeButton`) kept strictly as silent secondary fallback.
        if key == .homeButton || key == .centerLongPress || rawCode == 0x18 {
            if rootScreen == .navigation {
                if let onExitNavigationToMenu {
                    onExitNavigationToMenu()
                } else {
                    returnToMenu(selecting: .navigation)
                }
                emitDecision(seq: seq, outcome: "handled", action: "exit_nav_to_menu", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            } else {
                let current = activeScreen
                let wasInMusic = (rootScreen == .music)
                returnToMenu(selecting: current)
                if wasInMusic {
                    onLeavingMusic?()
                }
                emitDecision(seq: seq, outcome: "handled", action: "back_to_menu", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            }
            return
        }

        // 4. Context-Aware Sibling Screen Bindings
        switch rootScreen {
        case .menu:
            emitDecision(seq: seq, outcome: "ignored_unmapped", action: "menu_fallthrough", focusBefore: focusBefore, startNs: startNs, dirtyFrame: false)

        case .music:
            switch key {
            case .up:
                lastActionSummary = "Music: Volume +"
                onVolumeUp?()
                emitDecision(seq: seq, outcome: "handled", action: "music_vol_up", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            case .down:
                lastActionSummary = "Music: Volume -"
                onVolumeDown?()
                emitDecision(seq: seq, outcome: "handled", action: "music_vol_down", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            case .left:
                lastActionSummary = "Music: Prev Track"
                onPrevTrack?()
                emitDecision(seq: seq, outcome: "handled", action: "music_prev", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            case .right:
                lastActionSummary = "Music: Next Track"
                onNextTrack?()
                emitDecision(seq: seq, outcome: "handled", action: "music_next", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            case .centerTap:
                lastActionSummary = "Music: Play / Pause"
                onTogglePlayPause?()
                emitDecision(seq: seq, outcome: "handled", action: "music_play_pause", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            default:
                emitDecision(seq: seq, outcome: "ignored_unmapped", action: "music_unmapped", focusBefore: focusBefore, startNs: startNs, dirtyFrame: false)
            }

        case .navigation:
            switch key {
            case .up:
                lastActionSummary = "Nav: Zoom In"
                onZoomIn?()
                emitDecision(seq: seq, outcome: "handled", action: "nav_zoom_in", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            case .down:
                lastActionSummary = "Nav: Zoom Out"
                onZoomOut?()
                emitDecision(seq: seq, outcome: "handled", action: "nav_zoom_out", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            case .left:
                lastActionSummary = "Nav: Cycle Voice"
                onCycleVoiceMode?()
                emitDecision(seq: seq, outcome: "handled", action: "nav_cycle_voice", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            case .right:
                lastActionSummary = "Nav: Recenter"
                onRecenterMap?()
                emitDecision(seq: seq, outcome: "handled", action: "nav_recenter", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            case .centerTap:
                lastActionSummary = "Nav: Exit Route"
                if let onExitNavigationToMenu {
                    onExitNavigationToMenu()
                } else {
                    returnToMenu(selecting: .navigation)
                }
                emitDecision(seq: seq, outcome: "handled", action: "nav_center_exit_route", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            default:
                emitDecision(seq: seq, outcome: "ignored_unmapped", action: "nav_unmapped", focusBefore: focusBefore, startNs: startNs, dirtyFrame: false)
            }

        case .phone:
            switch key {
            case .left:
                let tabs = MargPhoneSubTab.allCases
                if let idx = tabs.firstIndex(of: phoneSubTab) {
                    phoneSubTab = tabs[(idx + tabs.count - 1) % tabs.count]
                    phoneListCursor = 0
                    lastActionSummary = "Phone: \(phoneSubTab.rawValue)"
                    emitDecision(seq: seq, outcome: "handled", action: "phone_tab_left", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
                }
            case .right:
                let tabs = MargPhoneSubTab.allCases
                if let idx = tabs.firstIndex(of: phoneSubTab) {
                    phoneSubTab = tabs[(idx + 1) % tabs.count]
                    phoneListCursor = 0
                    lastActionSummary = "Phone: \(phoneSubTab.rawValue)"
                    emitDecision(seq: seq, outcome: "handled", action: "phone_tab_right", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
                }
            case .up:
                if phoneSubTab == .incoming {
                    lastActionSummary = "Phone: Answer"
                    onAnswerCall?()
                } else {
                    phoneListCursor = max(0, phoneListCursor - 1)
                    lastActionSummary = "Phone: Scroll Up"
                }
                emitDecision(seq: seq, outcome: "handled", action: "phone_up", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            case .down:
                if phoneSubTab == .incoming {
                    lastActionSummary = "Phone: End Call"
                    onRejectOrEndCall?()
                } else {
                    phoneListCursor = min(9, phoneListCursor + 1)
                    lastActionSummary = "Phone: Scroll Down"
                }
                emitDecision(seq: seq, outcome: "handled", action: "phone_down", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            case .centerTap:
                let itemCount = phoneListCountProvider?(phoneSubTab) ?? 0
                if phoneSubTab != .incoming && itemCount > 0 {
                    lastActionSummary = "Phone: Call Back"
                    onPhoneCallBack?(phoneSubTab, phoneListCursor)
                    emitDecision(seq: seq, outcome: "handled", action: "phone_callback", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
                } else {
                    // Trigger default-focused `← Menu` chip when list is empty / No Active Call.
                    returnToMenu(selecting: .phone)
                    emitDecision(seq: seq, outcome: "handled", action: "phone_select_back_to_menu", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
                }
            default:
                emitDecision(seq: seq, outcome: "ignored_unmapped", action: "phone_unmapped", focusBefore: focusBefore, startNs: startNs, dirtyFrame: false)
            }

        case .tpms:
            switch key {
            case .up, .down:
                showTPMSInBar.toggle()
                lastActionSummary = showTPMSInBar ? "TPMS: bar" : "TPMS: PSI"
                emitDecision(seq: seq, outcome: "handled", action: "tpms_unit_toggle", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            case .left:
                cycleSibling(delta: -1)
                emitDecision(seq: seq, outcome: "handled", action: "tpms_prev_screen", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            case .right:
                cycleSibling(delta: 1)
                emitDecision(seq: seq, outcome: "handled", action: "tpms_next_screen", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            case .centerTap:
                lastActionSummary = "TPMS: Refresh"
                emitDecision(seq: seq, outcome: "handled", action: "tpms_refresh", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            default:
                emitDecision(seq: seq, outcome: "ignored_unmapped", action: "tpms_unmapped", focusBefore: focusBefore, startNs: startNs, dirtyFrame: false)
            }

        case .weather, .obd:
            switch key {
            case .left:
                cycleSibling(delta: -1)
                emitDecision(seq: seq, outcome: "handled", action: "sibling_prev", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            case .right:
                cycleSibling(delta: 1)
                emitDecision(seq: seq, outcome: "handled", action: "sibling_next", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            case .centerTap:
                lastActionSummary = "\(activeScreen.rawValue): Refresh"
                emitDecision(seq: seq, outcome: "handled", action: "sibling_refresh", focusBefore: focusBefore, startNs: startNs, dirtyFrame: true)
            default:
                emitDecision(seq: seq, outcome: "ignored_unmapped", action: "sibling_unmapped", focusBefore: focusBefore, startNs: startNs, dirtyFrame: false)
            }
        }
    }

    private func emitDecision(
        seq: UInt64,
        outcome: String,
        action: String,
        focusBefore: Int,
        startNs: UInt64,
        dirtyFrame: Bool
    ) {
        let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000)
        DashAuditLogger.shared.log(
            "INPUT-DECISION",
            "seq=\(seq) outcome=\(outcome) action=\(action) focusBefore=\(focusBefore) focusAfter=\(menuCursorIndex) next=\(rootScreen.logLabel) procMs=\(elapsedMs) dirtyFrame=\(dirtyFrame)"
        )
        if dirtyFrame {
            onRequestImmediateFrame?()
        }
    }

    private static func currentAppStateLabel() -> String {
        #if canImport(UIKit)
        switch UIApplication.shared.applicationState {
        case .active: return "fg"
        case .inactive: return "inactive"
        case .background: return "bg"
        @unknown default: return "unknown"
        }
        #else
        return "fg"
        #endif
    }

    public func selectScreen(_ screen: TripperDashScreen) {
        let wasInMusic = (rootScreen == .music)
        isIdleOverlayVisible = false
        rootScreen = DashRootScreen(screen: screen)
        lastActionSummary = "Opened \(screen.rawValue)"
        if wasInMusic && screen != .music {
            onLeavingMusic?()
        }
        onScreenChanged?(screen)
    }

    private func cycleSibling(delta: Int) {
        let screens = TripperDashScreen.allCases
        guard let idx = screens.firstIndex(of: activeScreen) else { return }
        let next = screens[(idx + delta + screens.count) % screens.count]
        selectScreen(next)
    }
}
