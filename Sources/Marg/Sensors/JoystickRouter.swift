//
//  JoystickRouter.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 4: 5-Way Handlebar Joystick Router (4 Directional + 1 Center Select Key)
//  - Incoming / active call: Up = Answer, Down = Reject / End
//  - Music active: Left / Right = Prev / Next Track, Center = Play / Pause
//  - Default: Left / Right = Cycle 6 clean dash screens (Navigation, Music, Phone,
//    Weather, OBD-II, TPMS), Center = Select, Long-Press Center = Back to Navigation
//

import Combine
import Foundation

@MainActor
public final class JoystickRouter: ObservableObject {
    @Published public var activeScreen: TripperDashScreen = .navigation
    @Published public private(set) var lastActionSummary: String = "Ready"

    public var isCallVisibleProvider: (() -> Bool)?
    public var onAnswerCall: (() -> Void)?
    public var onRejectOrEndCall: (() -> Void)?
    public var onNextTrack: (() -> Void)?
    public var onPrevTrack: (() -> Void)?
    public var onTogglePlayPause: (() -> Void)?
    public var onZoomIn: (() -> Void)?
    public var onZoomOut: (() -> Void)?
    public var onScreenChanged: ((TripperDashScreen) -> Void)?

    public init() {}

    public func handle(key: FiveWayJoystickKey, rawCode: UInt8 = 0) {
        let callVisible = isCallVisibleProvider?() ?? false

        // 1. Call Priority: Up = Answer, Down = Reject / End
        if callVisible {
            switch key {
            case .up:
                lastActionSummary = "Answered Call (Up)"
                onAnswerCall?()
                return
            case .down:
                lastActionSummary = "Rejected / Ended Call (Down)"
                onRejectOrEndCall?()
                return
            default:
                break
            }
        }

        // 2. Music Screen Priority: Left / Right = Track Skip, Center = Play/Pause
        if activeScreen == .music {
            switch key {
            case .left:
                lastActionSummary = "Previous Track (Left)"
                onPrevTrack?()
                return
            case .right:
                lastActionSummary = "Next Track (Right)"
                onNextTrack?()
                return
            case .centerTap:
                lastActionSummary = "Play / Pause (Center)"
                onTogglePlayPause?()
                return
            case .up:
                cycleScreen(delta: -1)
                return
            case .down:
                cycleScreen(delta: 1)
                return
            case .centerLongPress:
                selectScreen(.navigation)
                return
            }
        }

        // 3. General 5-Way Navigation across the 6 clean dash screens
        switch key {
        case .left:
            cycleScreen(delta: -1)
        case .right:
            cycleScreen(delta: 1)
        case .up:
            if activeScreen == .navigation {
                lastActionSummary = "Map Zoom In (Up)"
                onZoomIn?()
            } else {
                cycleScreen(delta: -1)
            }
        case .down:
            if activeScreen == .navigation {
                lastActionSummary = "Map Zoom Out (Down)"
                onZoomOut?()
            } else {
                cycleScreen(delta: 1)
            }
        case .centerTap:
            if activeScreen == .navigation {
                lastActionSummary = "Play / Pause (Center)"
                onTogglePlayPause?()
            } else {
                lastActionSummary = "Selected \(activeScreen.rawValue)"
            }
        case .centerLongPress:
            selectScreen(.navigation)
        }
    }

    public func selectScreen(_ screen: TripperDashScreen) {
        activeScreen = screen
        lastActionSummary = "Screen: \(screen.rawValue)"
        onScreenChanged?(screen)
    }

    private func cycleScreen(delta: Int) {
        let screens = TripperDashScreen.allCases
        guard let idx = screens.firstIndex(of: activeScreen) else { return }
        let next = screens[(idx + delta + screens.count) % screens.count]
        selectScreen(next)
    }
}
