//
//  JoystickRouter.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Context-Aware LHS Handlebar Switchgear Router:
//  - Dedicated LHS Home button: exits active function -> 3x2 Dash Menu Drawer (or Drawer -> Navigation)
//  - Menu Drawer: Arrows move cursor, Center opens highlighted app
//  - Music: Up/Down = Volume +/-, Left/Right = Prev/Next Track, Center = Play/Pause
//  - Navigation: Up/Down = Map Zoom, Left = Cycle Voice Guidance, Right = Recenter, Center = Play/Pause
//  - Phone / Incoming Call: Up = Answer, Down = Reject/End
//  - TPMS: Up/Down = Toggle PSI <-> bar
//

import Combine
import Foundation

@MainActor
public final class JoystickRouter: ObservableObject {
    @Published public var activeScreen: TripperDashScreen = .navigation
    @Published public var isMenuDrawerOpen: Bool = false
    @Published public var isIdle: Bool = false
    @Published public var menuCursorIndex: Int = 0
    @Published public var phoneSubTab: MargPhoneSubTab = .incoming
    @Published public var phoneListCursor: Int = 0
    @Published public var showTPMSInBar: Bool = false
    @Published public private(set) var lastActionSummary: String = "Ready"

    public var isCallVisibleProvider: (() -> Bool)?
    public var isNavigatingProvider: (() -> Bool)?
    public var idleTimeoutSeconds: TimeInterval = 30.0
    public var onIdleStateChanged: ((Bool) -> Void)?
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
    private var previousScreen: TripperDashScreen = .navigation

    public init() {}

    public func resetInactivityTimer() {
        inactivityTask?.cancel()
        let timeoutNs = UInt64(max(1.0, idleTimeoutSeconds) * 1_000_000_000)
        inactivityTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNs)
            guard !Task.isCancelled, let self else { return }
            if self.isNavigatingProvider?() != true && !self.isIdle {
                self.isIdle = true
                self.isMenuDrawerOpen = false
                self.lastActionSummary = "Dash Idle Clock"
                self.onIdleStateChanged?(true)
            }
        }
    }

    public func stopInactivityTimer() {
        inactivityTask?.cancel()
        inactivityTask = nil
    }

    public func handle(key: FiveWayJoystickKey, rawCode: UInt8 = 0) {
        let callVisible = isCallVisibleProvider?() ?? false

        // 0. Wake from Idle Clock: consume the wake press cleanly without triggering an accidental action
        //    (unless an incoming call requires immediate answer/reject).
        if isIdle && !callVisible {
            isIdle = false
            resetInactivityTimer()
            lastActionSummary = "Wake from Idle"
            onIdleStateChanged?(false)
            return
        }
        resetInactivityTimer()

        // 1. Incoming / Active Call Priority: Up = Answer, Down = Reject / End
        if callVisible {
            switch key {
            case .up:
                lastActionSummary = "Call: Answer (Up)"
                onAnswerCall?()
                return
            case .down:
                lastActionSummary = "Call: Reject / End (Down)"
                onRejectOrEndCall?()
                return
            default:
                break
            }
        }

        // 2. Dedicated LHS Home Button (or Center Long-Press): Open Menu Drawer, or close back to previous screen
        if key == .homeButton || key == .centerLongPress {
            if isMenuDrawerOpen {
                isMenuDrawerOpen = false
                activeScreen = previousScreen
                menuCursorIndex = TripperDashScreen.allCases.firstIndex(of: previousScreen) ?? 0
                lastActionSummary = "Home -> Close (\(previousScreen.rawValue))"
                onScreenChanged?(previousScreen)
            } else {
                previousScreen = activeScreen
                isMenuDrawerOpen = true
                menuCursorIndex = TripperDashScreen.allCases.firstIndex(of: activeScreen) ?? 0
                lastActionSummary = "Home -> Menu Drawer"
            }
            return
        }

        // 3. Menu Drawer Navigation (3x2 Grid)
        if isMenuDrawerOpen {
            let count = TripperDashScreen.allCases.count
            switch key {
            case .right:
                menuCursorIndex = (menuCursorIndex + 1) % count
                lastActionSummary = "Menu: \(TripperDashScreen.allCases[menuCursorIndex].rawValue)"
            case .left:
                menuCursorIndex = (menuCursorIndex + count - 1) % count
                lastActionSummary = "Menu: \(TripperDashScreen.allCases[menuCursorIndex].rawValue)"
            case .down, .up:
                menuCursorIndex = (menuCursorIndex + 3) % count
                lastActionSummary = "Menu: \(TripperDashScreen.allCases[menuCursorIndex].rawValue)"
            case .centerTap:
                selectScreen(TripperDashScreen.allCases[menuCursorIndex])
            case .homeButton, .centerLongPress:
                selectScreen(previousScreen)
            }
            return
        }

        // 4. Context-Aware Per-Function Key Mapping
        switch activeScreen {
        case .music:
            switch key {
            case .up:
                lastActionSummary = "Music: Volume +"
                onVolumeUp?()
            case .down:
                lastActionSummary = "Music: Volume -"
                onVolumeDown?()
            case .left:
                lastActionSummary = "Music: Prev Track"
                onPrevTrack?()
            case .right:
                lastActionSummary = "Music: Next Track"
                onNextTrack?()
            case .centerTap:
                lastActionSummary = "Music: Play / Pause"
                onTogglePlayPause?()
            default:
                break
            }

        case .navigation:
            switch key {
            case .up:
                lastActionSummary = "Nav: Zoom In"
                onZoomIn?()
            case .down:
                lastActionSummary = "Nav: Zoom Out"
                onZoomOut?()
            case .left:
                lastActionSummary = "Nav: Cycle Voice"
                onCycleVoiceMode?()
            case .right:
                lastActionSummary = "Nav: Recenter"
                onRecenterMap?()
            case .centerTap:
                lastActionSummary = "Nav: Recenter"
                onRecenterMap?()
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
                }
            case .right:
                let tabs = MargPhoneSubTab.allCases
                if let idx = tabs.firstIndex(of: phoneSubTab) {
                    phoneSubTab = tabs[(idx + 1) % tabs.count]
                    phoneListCursor = 0
                    lastActionSummary = "Phone: \(phoneSubTab.rawValue)"
                }
            case .up:
                if phoneSubTab == .incoming {
                    lastActionSummary = "Phone: Answer"
                    onAnswerCall?()
                } else {
                    phoneListCursor = max(0, phoneListCursor - 1)
                    lastActionSummary = "Phone: Scroll Up"
                }
            case .down:
                if phoneSubTab == .incoming {
                    lastActionSummary = "Phone: End Call"
                    onRejectOrEndCall?()
                } else {
                    phoneListCursor = min(9, phoneListCursor + 1)
                    lastActionSummary = "Phone: Scroll Down"
                }
            case .centerTap:
                if phoneSubTab != .incoming {
                    lastActionSummary = "Phone: Call Back"
                    onPhoneCallBack?(phoneSubTab, phoneListCursor)
                }
            default:
                break
            }

        case .tpms:
            switch key {
            case .up, .down:
                showTPMSInBar.toggle()
                lastActionSummary = showTPMSInBar ? "TPMS: bar" : "TPMS: PSI"
            case .left:
                cycleScreen(delta: -1)
            case .right:
                cycleScreen(delta: 1)
            case .centerTap:
                lastActionSummary = "TPMS: Refresh"
            default:
                break
            }

        case .weather, .obd:
            switch key {
            case .left:
                cycleScreen(delta: -1)
            case .right:
                cycleScreen(delta: 1)
            case .centerTap:
                lastActionSummary = "\(activeScreen.rawValue): Refresh"
            default:
                break
            }
        }
    }

    public func selectScreen(_ screen: TripperDashScreen) {
        isMenuDrawerOpen = false
        activeScreen = screen
        menuCursorIndex = TripperDashScreen.allCases.firstIndex(of: screen) ?? 0
        lastActionSummary = "Opened \(screen.rawValue)"
        onScreenChanged?(screen)
    }

    private func cycleScreen(delta: Int) {
        let screens = TripperDashScreen.allCases
        guard let idx = screens.firstIndex(of: activeScreen) else { return }
        let next = screens[(idx + delta + screens.count) % screens.count]
        selectScreen(next)
    }
}
