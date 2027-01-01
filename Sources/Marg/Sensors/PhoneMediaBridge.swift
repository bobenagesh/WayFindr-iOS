//
//  PhoneMediaBridge.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 4: Music (Title, Album, Artist + Album-Art Projection) & CallKit Bridge
//  - Simulator-safe MediaPlayer wrapper (#if !targetEnvironment(simulator))
//  - CallKit CXCallObserver + Answer (Joystick Up) / Reject-End (Joystick Down)
//

import CallKit
import Combine
import Foundation
import MediaPlayer
import UIKit

public struct MargMediaTrack: Equatable, Sendable {
    public var title: String
    public var album: String
    public var artist: String
    public var isPlaying: Bool

    public init(title: String = "", album: String = "", artist: String = "", isPlaying: Bool = false) {
        self.title = title
        self.album = album
        self.artist = artist
        self.isPlaying = isPlaying
    }
}

public enum MargPhoneSubTab: String, CaseIterable, Sendable {
    case incoming = "Incoming"
    case recent = "Recent"
    case missed = "Missed"
}

public struct MargCallHistoryItem: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var callerName: String
    public var callerNumber: String
    public var relativeTimeLabel: String
    public var isOutgoing: Bool
    public var isMissed: Bool

    public init(
        id: UUID = UUID(),
        callerName: String,
        callerNumber: String = "",
        relativeTimeLabel: String = "Just now",
        isOutgoing: Bool = false,
        isMissed: Bool = false
    ) {
        self.id = id
        self.callerName = callerName
        self.callerNumber = callerNumber
        self.relativeTimeLabel = relativeTimeLabel
        self.isOutgoing = isOutgoing
        self.isMissed = isMissed
    }
}

public enum MargCallStatus: Equatable, Sendable {
    case idle
    case incoming(callerName: String, callerNumber: String, uuid: UUID)
    case active(callerName: String, callerNumber: String, uuid: UUID)

    public var isVisible: Bool {
        if case .idle = self { return false }
        return true
    }

    public var k1gCode: K1GConstants.CallStateCode {
        switch self {
        case .idle: return .none
        case .incoming: return .incoming
        case .active: return .active
        }
    }
}

private final class MargCallObserverProxy: NSObject, CXCallObserverDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.marg.phone.calls", qos: .userInitiated)
    private let observer = CXCallObserver()
    private let onUpdate: @Sendable (MargCallStatus) -> Void

    init(onUpdate: @escaping @Sendable (MargCallStatus) -> Void) {
        self.onUpdate = onUpdate
        super.init()
        observer.setDelegate(self, queue: queue)
    }

    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        if call.hasEnded {
            onUpdate(.idle)
        } else if call.hasConnected {
            onUpdate(.active(callerName: "Active Call", callerNumber: "", uuid: call.uuid))
        } else if !call.isOutgoing {
            onUpdate(.incoming(callerName: "Incoming Call", callerNumber: "Phone", uuid: call.uuid))
        } else {
            onUpdate(.active(callerName: "Calling...", callerNumber: "", uuid: call.uuid))
        }
    }
}

@MainActor
public final class PhoneMediaBridge: ObservableObject {
    @Published public private(set) var currentTrack = MargMediaTrack()
    @Published public private(set) var albumArtwork: UIImage?
    @Published public private(set) var callStatus: MargCallStatus = .idle
    @Published public private(set) var missedCallsCount: Int = 0
    @Published public private(set) var recentCalls: [MargCallHistoryItem] = []
    @Published public private(set) var missedCalls: [MargCallHistoryItem] = []
    @Published public private(set) var volumePercent: Int = 70

    public var onTrackChanged: ((MargMediaTrack) -> Void)?
    public var onCallStatusChanged: ((MargCallStatus) -> Void)?

    #if !targetEnvironment(simulator)
    private nonisolated(unsafe) let player = MPMusicPlayerController.systemMusicPlayer
    private let hiddenVolumeView = MPVolumeView(frame: .zero)
    /// Dedicated serial utility queue so MPMusicPlayerController IPC never stalls @MainActor (60–762 ms spikes).
    private let mediaQueue = DispatchQueue(label: "com.saarathi.media.bridge", qos: .utility)
    #endif
    private let callController = CXCallController()
    private var callProxy: MargCallObserverProxy?
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    private let demoTracks: [MargMediaTrack] = [
        MargMediaTrack(title: "Himalayan Highway", album: "Ladakh Sessions", artist: "Sherpa Collective", isPlaying: false),
        MargMediaTrack(title: "Tamhini Monsoon", album: "Coast to Crest", artist: "Western Ghats FM", isPlaying: true),
        MargMediaTrack(title: "Khardung La Dawn", album: "High Altitude", artist: "Open Road Radio", isPlaying: true)
    ]
    private var demoIndex: Int = 0

    public init() {
        setupMusicObservers()
        setupCallObserver()
    }

    deinit {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    public func togglePlayPause() {
        #if targetEnvironment(simulator)
        currentTrack.isPlaying.toggle()
        onTrackChanged?(currentTrack)
        #else
        let shouldPause = currentTrack.isPlaying
        currentTrack.isPlaying.toggle()
        onTrackChanged?(currentTrack)
        let player = self.player
        mediaQueue.async { [weak self] in
            if shouldPause || player.playbackState == .playing {
                player.pause()
            } else {
                player.play()
            }
            Task { @MainActor [weak self] in
                self?.refreshNowPlaying()
            }
        }
        #endif
    }

    public func nextTrack() {
        #if targetEnvironment(simulator)
        demoIndex = (demoIndex + 1) % demoTracks.count
        currentTrack = demoTracks[demoIndex]
        currentTrack.isPlaying = true
        onTrackChanged?(currentTrack)
        #else
        let player = self.player
        mediaQueue.async { [weak self] in
            player.skipToNextItem()
            Task { @MainActor [weak self] in
                self?.refreshNowPlaying()
            }
        }
        #endif
    }

    public func previousTrack() {
        #if targetEnvironment(simulator)
        demoIndex = (demoIndex - 1 + demoTracks.count) % demoTracks.count
        currentTrack = demoTracks[demoIndex]
        currentTrack.isPlaying = true
        onTrackChanged?(currentTrack)
        #else
        let player = self.player
        mediaQueue.async { [weak self] in
            player.skipToPreviousItem()
            Task { @MainActor [weak self] in
                self?.refreshNowPlaying()
            }
        }
        #endif
    }

    public func volumeUp() {
        adjustVolume(delta: 0.10)
    }

    public func volumeDown() {
        adjustVolume(delta: -0.10)
    }

    private func adjustVolume(delta: Float) {
        let nextPct = max(0, min(100, volumePercent + Int((delta * 100).rounded())))
        volumePercent = nextPct
        #if !targetEnvironment(simulator)
        if let slider = hiddenVolumeView.subviews.first(where: { $0 is UISlider }) as? UISlider {
            let clamped = max(0.0, min(1.0, slider.value + delta))
            slider.value = clamped
            volumePercent = Int((clamped * 100).rounded())
        }
        #endif
    }

    /// Triggered by 5-Way Joystick UP when a call is incoming.
    public func answerIncomingCall() {
        guard case .incoming(let name, let number, let uuid) = callStatus else { return }
        let tx = CXTransaction(action: CXAnswerCallAction(call: uuid))
        Self.submitCallTransaction(callController, transaction: tx) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.callStatus = .active(callerName: name, callerNumber: number, uuid: uuid)
                self.onCallStatusChanged?(self.callStatus)
            }
        }
    }

    /// Triggered by 5-Way Joystick DOWN when a call is incoming or active.
    public func rejectOrEndCall() {
        let uuid: UUID?
        switch callStatus {
        case .incoming(_, _, let id), .active(_, _, let id): uuid = id
        case .idle: uuid = nil
        }
        guard let uuid else { return }
        let tx = CXTransaction(action: CXEndCallAction(call: uuid))
        Self.submitCallTransaction(callController, transaction: tx) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.callStatus = .idle
                self.onCallStatusChanged?(.idle)
            }
        }
    }

    /// Nonisolated wrapper so CallKit's background XPC completion block never inherits `@MainActor`.
    private nonisolated static func submitCallTransaction(
        _ controller: CXCallController,
        transaction: CXTransaction,
        onDone: @escaping @Sendable () -> Void
    ) {
        controller.request(transaction) { _ in
            onDone()
        }
    }

    private func setupMusicObservers() {
        #if targetEnvironment(simulator)
        currentTrack = demoTracks[0]
        #else
        player.beginGeneratingPlaybackNotifications()
        refreshNowPlaying()

        let itemObs = NotificationCenter.default.addObserver(
            forName: .MPMusicPlayerControllerNowPlayingItemDidChange,
            object: player,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshNowPlaying() }
        }
        let stateObs = NotificationCenter.default.addObserver(
            forName: .MPMusicPlayerControllerPlaybackStateDidChange,
            object: player,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshNowPlaying() }
        }
        observers = [itemObs, stateObs]
        #endif
    }

    private func refreshNowPlaying() {
        #if !targetEnvironment(simulator)
        let item = player.nowPlayingItem
        let next = MargMediaTrack(
            title: item?.title ?? "",
            album: item?.albumTitle ?? "",
            artist: item?.artist ?? "",
            isPlaying: player.playbackState == .playing
        )
        albumArtwork = item?.artwork?.image(at: CGSize(width: 140, height: 140))
        if next != currentTrack {
            currentTrack = next
            onTrackChanged?(next)
        }
        #endif
    }

    public func callBack(item: MargCallHistoryItem) {
        let digits = item.callerNumber.filter { $0.isNumber || $0 == "+" }
        guard !digits.isEmpty, let url = URL(string: "tel://\(digits)") else { return }
        #if !targetEnvironment(simulator)
        UIApplication.shared.open(url)
        #endif
    }

    private func setupCallObserver() {
        callProxy = MargCallObserverProxy { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let fmt = DateFormatter()
                fmt.dateFormat = "HH:mm"
                let stamp = fmt.string(from: Date())
                if case .incoming(let name, let number, _) = self.callStatus, case .idle = status {
                    self.missedCallsCount += 1
                    let entry = MargCallHistoryItem(
                        callerName: name,
                        callerNumber: number,
                        relativeTimeLabel: stamp,
                        isOutgoing: false,
                        isMissed: true
                    )
                    self.missedCalls.insert(entry, at: 0)
                    if self.missedCalls.count > 10 { self.missedCalls.removeLast() }
                    self.recentCalls.insert(entry, at: 0)
                    if self.recentCalls.count > 15 { self.recentCalls.removeLast() }
                } else if case .active(let name, let number, _) = self.callStatus, case .idle = status {
                    let entry = MargCallHistoryItem(
                        callerName: name,
                        callerNumber: number,
                        relativeTimeLabel: stamp,
                        isOutgoing: true,
                        isMissed: false
                    )
                    self.recentCalls.insert(entry, at: 0)
                    if self.recentCalls.count > 15 { self.recentCalls.removeLast() }
                }
                self.callStatus = status
                self.onCallStatusChanged?(status)
            }
        }
    }
}
