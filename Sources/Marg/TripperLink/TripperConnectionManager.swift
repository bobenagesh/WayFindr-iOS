//
//  TripperConnectionManager.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 3: Autonomous RE_MCM5_* Wi-Fi Hotspot Handshake, Explicit SSID Confirmation,
//  Keep-Alive Heartbeats & Automatic Mid-Ride Reconnection.
//

import Combine
import Darwin
import Foundation
import Network
import UIKit

#if canImport(NetworkExtension)
import NetworkExtension
#endif

@MainActor
public final class TripperConnectionManager: ObservableObject {
    @Published public private(set) var phase: TripperConnectionPhase = .idle
    @Published public private(set) var isOnTripperSubnet: Bool = false
    @Published public private(set) var currentWiFiSSID: String?

    public let telemetryStore = DashTelemetryStore()
    public var onReadyForH264Stream: ((String) -> Void)?
    public var onStreamMustStop: (() -> Void)?
    /// Live ambient temperature provider (°C) for `makeHeartbeat0044` (avoids hardcoded 24°C).
    public var ambientTempProvider: (() -> Int)?

    private let socket = K1GUDPSocket()
    private let rollingSeq = K1GRollingSequence(start: 0)
    private let pathMonitor = NWPathMonitor(requiredInterfaceType: .wifi)

    private var connectTask: Task<Void, Never>?
    nonisolated(unsafe) private var heartbeatTimer: DispatchSourceTimer?
    nonisolated(unsafe) private var lifecycleObservers: [NSObjectProtocol] = []
    private var activeSSID: String = ""
    private var pendingModulus: Data?
    private var pendingExponent: Data?
    private var receivedAuthOK: Bool = false
    private var autoReconnectEnabled: Bool = true

    private weak var dashboard: MargDashboardState?
    private weak var vehicleStore: MargVehicleStore?
    private weak var logStore: MargDiagnosticsLogStore?

    public init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        telemetryStore.onRequireButtonAck = { [weak self] code in
            guard let self else { return }
            self.socket.send(K1GPacketCodec.makeButtonAck(code: code, seq: self.rollingSeq.next()))
        }
        installLifecycleObservers()
        startWiFiPathMonitoring()
    }

    deinit {
        for obs in lifecycleObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        heartbeatTimer?.cancel()
        pathMonitor.cancel()
    }

    private func installLifecycleObservers() {
        let bgObs = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.phase.isConnectedOrStreaming else { return }
                self.sendImmediateKeepAliveBurst()
            }
        }
        let fgObs = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.phase.isConnectedOrStreaming else { return }
                self.sendImmediateKeepAliveBurst()
            }
        }
        lifecycleObservers = [bgObs, fgObs]
    }

    private func sendImmediateKeepAliveBurst() {
        let batteryPct = UIDevice.current.batteryLevel >= 0 ? Int((UIDevice.current.batteryLevel * 100).rounded()) : 85
        let charging = (UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full)
        let ambientC = ambientTempProvider?() ?? 26
        socket.send(
            K1GPacketCodec.makeHeartbeat0044(
                seq: rollingSeq.next(),
                ambientTempC: ambientC,
                batteryPercent: batteryPct,
                gpsOn: dashboard?.gpsAccuracyMeters != nil,
                isCharging: charging
            )
        )
        socket.send(K1GPacketCodec.makeMetadata0030(seq: rollingSeq.next()))
        socket.send(K1GPacketCodec.makeProjectionFrame(seq: rollingSeq.next()))
        DashAuditLogger.shared.log("K1G", "Sent immediate keep-alive burst (batt=\(batteryPct)% temp=\(ambientC)C)")
    }

    public func attach(
        dashboard: MargDashboardState,
        vehicleStore: MargVehicleStore,
        logStore: MargDiagnosticsLogStore
    ) {
        self.dashboard = dashboard
        self.vehicleStore = vehicleStore
        self.logStore = logStore

        dashboard.onConnectRequested = { [weak self] ssid in
            self?.connectToConfirmedVehicle(ssid: ssid)
        }
        dashboard.onDisconnectRequested = { [weak self] in
            self?.disconnect(manual: true)
        }
        dashboard.onConfirmDiscoveredSSID = { [weak self] ssid, _ in
            self?.logStore?.record(category: "WiFi", message: "Confirmed & saved Tripper Dash SSID: \(ssid).")
        }
    }

    /// Scans current Wi-Fi SSID; if it's a new `RE_*` network not yet saved, asks rider to confirm first.
    public func discoverOrConnectActiveVehicle() {
        Task { [weak self] in
            guard let self else { return }
            self.updatePhase(.discovering)
            let detectedSSID = await Self.fetchCurrentWiFiSSID()
            self.currentWiFiSSID = detectedSSID

            if let ssid = detectedSSID,
               ssid.hasPrefix(K1GConstants.fallbackSSIDPrefix),
               self.vehicleStore?.vehicles.contains(where: { $0.confirmedSSID.caseInsensitiveCompare(ssid) == .orderedSame }) == false {
                self.updatePhase(.awaitingSSIDConfirmation(discoveredSSID: ssid))
                self.logStore?.record(category: "WiFi", message: "Discovered unconfirmed Tripper Dash \(ssid); awaiting rider confirmation.")
                return
            }

            let targetSSID = self.vehicleStore?.activeVehicle?.confirmedSSID ?? detectedSSID ?? "RE_MCM5_260225"
            self.connectToConfirmedVehicle(ssid: targetSSID)
        }
    }

    /// Direct 1-tap connect to a saved/confirmed `RE_MCM5_*` SSID.
    public func connectToConfirmedVehicle(ssid: String) {
        disconnect(manual: false)
        autoReconnectEnabled = true
        activeSSID = ssid
        rollingSeq.reset(to: 0)
        telemetryStore.resetSessionCounters()

        connectTask = Task { [weak self] in
            await self?.runConnectAndHandshake(ssid: ssid)
        }
    }

    public func disconnect(manual: Bool = true) {
        if manual { autoReconnectEnabled = false }
        let wasStreaming = {
            if case .streaming = phase { return true }
            return false
        }()

        connectTask?.cancel()
        connectTask = nil
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        onStreamMustStop?()

        if wasStreaming {
            socket.send(K1GPacketCodec.makeProjectionStop(seq: rollingSeq.next()))
            socket.send(K1GPacketCodec.makeProjectionOff(seq: rollingSeq.next()))
        }

        socket.close()
        pendingModulus = nil
        pendingExponent = nil
        receivedAuthOK = false
        updatePhase(.idle)
    }

    public func sendControlPacket(_ packet: Data) {
        socket.send(packet)
    }

    public func sendProjectionFrameLatch() {
        socket.send(K1GPacketCodec.makeProjectionFrame(seq: rollingSeq.next()))
    }

    public func nextSequence() -> UInt8 {
        rollingSeq.next()
    }

    public func sendNowPlaying(title: String, album: String, artist: String, isPlaying: Bool) {
        guard phase.isConnectedOrStreaming else { return }
        let packets = K1GPacketCodec.makeNowPlayingPackets(
            title: title,
            album: album,
            artist: artist,
            isPlaying: isPlaying,
            seq: rollingSeq
        )
        for pkt in packets { socket.send(pkt) }
        DashAuditLogger.shared.log("K1G", "TX NowPlaying (05 17 55) playing=\(isPlaying)")
    }

    /// Releases the OEM yellow `|<` / `>|` media strip (`05 17 AA`) so the native clock/signal/temp strip remains visible during Navigation.
    public func releaseOEMMediaBar() {
        guard phase.isConnectedOrStreaming else { return }
        let pkt = K1GPacketCodec.encode(
            segments: [K1GSegment(type: .navInfo, sub: 0x17, payload: Data([0xAA]))],
            seq: rollingSeq.next()
        )
        socket.send(pkt)
        DashAuditLogger.shared.log("K1G", "TX Release OEM media bar (05 17 AA)")
    }

    public func sendCallState(_ code: K1GConstants.CallStateCode) {
        guard phase.isConnectedOrStreaming else { return }
        let packets = K1GPacketCodec.makeCallStatePackets(code: code, seq: rollingSeq)
        for pkt in packets { socket.send(pkt) }
    }

    // MARK: Autonomous Wi-Fi Join + K1G RSA Handshake

    private func runConnectAndHandshake(ssid: String) async {
        updatePhase(.joiningWiFi(ssid: ssid))
        await attemptHotspotJoinIfAvailable(ssid: ssid)

        do {
            try socket.open(
                dashIPv4: K1GConstants.dashIPv4,
                txPort: K1GConstants.txPort,
                rxPort: K1GConstants.rxPort
            ) { [weak self] data in
                Task { @MainActor [weak self] in
                    self?.handleInboundDatagram(data)
                }
            }
        } catch {
            updatePhase(.error(error.localizedDescription))
            logStore?.record(category: "Socket", message: error.localizedDescription)
            return
        }

        var authenticated = false
        for attempt in 1...K1GConstants.bootRaceMaxAttempts {
            if Task.isCancelled { return }
            updatePhase(.handshaking(attempt: attempt, maxAttempts: K1GConstants.bootRaceMaxAttempts))
            rollingSeq.reset(to: 0)
            pendingModulus = nil
            pendingExponent = nil
            receivedAuthOK = false

            let burst = K1GPacketCodec.buildInitialGreetingBurst(hostname: UIDevice.current.name, seq: rollingSeq)
            DashAuditLogger.shared.log("K1G", "Handshake attempt \(attempt)/\(K1GConstants.bootRaceMaxAttempts) for \(ssid)")
            for (idx, pkt) in burst.enumerated() {
                if Task.isCancelled { return }
                socket.send(pkt)
                // On retry attempts >= 2, also emit subnet broadcast for packet 0 (requestPubkey) in case dash gateway differs.
                if attempt >= 2 && idx == 0 {
                    socket.sendBroadcast(pkt)
                }
                try? await Task.sleep(nanoseconds: K1GConstants.burstInterPacketDelayNs)
            }

            let gotKey = await waitUntil(timeout: K1GConstants.handshakeStepTimeoutSec) { [weak self] in
                self?.pendingModulus != nil && self?.pendingExponent != nil
            }
            guard gotKey, let mod = pendingModulus, let exp = pendingExponent else {
                DashAuditLogger.shared.log("K1G", "Attempt \(attempt): no RSA pubkey on :2002 within \(Int(K1GConstants.handshakeStepTimeoutSec))s")
                logStore?.record(category: "K1G", message: "Boot-race attempt \(attempt): awaiting RSA pubkey on :2002.")
                try? await Task.sleep(nanoseconds: UInt64(K1GConstants.bootRaceRetryDelaySec * 1_000_000_000))
                continue
            }

            do {
                let bikeKey = try K1GRSAHandshake.makePublicKey(modulus: mod, exponent: exp)
                let aesKey = try K1GRSAHandshake.generateAES256Key()
                let ct = try K1GRSAHandshake.encryptSessionKey(ssid: ssid, aesKey: aesKey, bikePublicKey: bikeKey)
                socket.send(K1GPacketCodec.makeSessionKey(ciphertext: ct, seq: rollingSeq.next()))
                DashAuditLogger.shared.log("K1G", "TX RSA-encrypted session key (128B) for ssid=\(ssid)")
            } catch {
                DashAuditLogger.shared.log("K1G", "RSA session key error: \(error.localizedDescription)")
                updatePhase(.error(error.localizedDescription))
                return
            }

            let authOK = await waitUntil(timeout: K1GConstants.handshakeStepTimeoutSec) { [weak self] in
                self?.receivedAuthOK == true
            }
            if authOK {
                DashAuditLogger.shared.log("K1G", "RX Auth OK (07 01 01) on attempt \(attempt)")
                authenticated = true
                break
            }

            try? await Task.sleep(nanoseconds: UInt64(K1GConstants.bootRaceRetryDelaySec * 1_000_000_000))
        }

        guard authenticated else {
            socket.close()
            updatePhase(.error(K1GHandshakeError.noReplyFromDash.localizedDescription))
            logStore?.record(category: "K1G", message: "Handshake timed out after \(K1GConstants.bootRaceMaxAttempts) attempts.")
            return
        }

        updatePhase(.connected(ssid: ssid))
        logStore?.record(category: "K1G", message: "RSA-1024 handshake confirmed by \(ssid); allocating decoder surface.")

        // Mandatory 4x Route Card + START_NAV + NAV_CTX + EMPTY_LISTS + 0.45s decoder warmup
        let routeTitle = dashboard?.activeDestinationName ?? "Saarathi"
        for i in 0..<K1GConstants.routeCardBurstCount {
            if Task.isCancelled { return }
            socket.send(K1GPacketCodec.makeRouteCard(title: routeTitle, projectionOn: false, seq: rollingSeq.next()))
            if i + 1 < K1GConstants.routeCardBurstCount {
                try? await Task.sleep(nanoseconds: UInt64(K1GConstants.routeCardBurstGapSec * 1_000_000_000))
            }
        }
        socket.send(K1GPacketCodec.makeStartNav(seq: rollingSeq.next()))
        socket.send(K1GPacketCodec.makeNavContext(seq: rollingSeq.next()))
        socket.send(K1GPacketCodec.makeEmptyLists(seq: rollingSeq.next()))
        socket.send(K1GPacketCodec.makeRouteCard(title: routeTitle, projectionOn: true, seq: rollingSeq.next(), includeManeuverPlaceholders: false))
        try? await Task.sleep(nanoseconds: UInt64(K1GConstants.postZ2WarmupSec * 1_000_000_000))
        if Task.isCancelled { return }

        socket.send(K1GPacketCodec.makeProjectionOn(seq: rollingSeq.next()))
        DashAuditLogger.shared.log("K1G", "TX PROJECTION_ON (06 05 55) after 4x RouteCard + 0.45s warmup")
        updatePhase(.streaming(ssid: ssid))
        onReadyForH264Stream?(ssid)
        startHeartbeatAndWatchdog(ssid: ssid)
    }

    private func startHeartbeatAndWatchdog(ssid: String) {
        heartbeatTimer?.cancel()
        // CRITICAL Swift 6 safety: schedule on `.main` because `setEventHandler` takes a non-@Sendable
        // block inside @MainActor, which traps with `_dispatch_assert_queue_fail` on background queues.
        let timer = DispatchSource.makeTimerSource(queue: .main)
        let intervalMs = Int((K1GConstants.heartbeatIntervalSec * 1000.0).rounded())
        timer.schedule(deadline: .now() + .milliseconds(intervalMs), repeating: .milliseconds(intervalMs), leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self, self.phase.isConnectedOrStreaming else { return }

            let silence = Date().timeIntervalSince(self.telemetryStore.lastRxTimestamp)
            if self.telemetryStore.lastRxTimestamp != .distantPast && silence > K1GConstants.rxSilenceTimeoutSec {
                DashAuditLogger.shared.log("K1G", "RX silence >\(Int(K1GConstants.rxSilenceTimeoutSec))s; autoReconnect=\(self.autoReconnectEnabled)")
                self.logStore?.record(category: "WiFi", message: "Dash silent >\(Int(K1GConstants.rxSilenceTimeoutSec))s; triggering automatic reconnect to \(ssid).")
                if self.autoReconnectEnabled {
                    self.connectToConfirmedVehicle(ssid: ssid)
                } else {
                    self.disconnect(manual: true)
                }
                return
            }

            let batteryPct = UIDevice.current.batteryLevel >= 0 ? Int((UIDevice.current.batteryLevel * 100).rounded()) : 85
            let charging = (UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full)
            let ambientC = self.ambientTempProvider?() ?? 26
            self.socket.send(
                K1GPacketCodec.makeHeartbeat0044(
                    seq: self.rollingSeq.next(),
                    ambientTempC: ambientC,
                    batteryPercent: batteryPct,
                    gpsOn: self.dashboard?.gpsAccuracyMeters != nil,
                    isCharging: charging
                )
            )
            self.socket.send(K1GPacketCodec.makeMetadata0030(seq: self.rollingSeq.next()))
            self.mirrorTelemetryToDashboard()
        }
        heartbeatTimer = timer
        timer.resume()
    }

    private func handleInboundDatagram(_ data: Data) {
        let segments = K1GPacketCodec.decode(data)
        guard !segments.isEmpty else {
            DashAuditLogger.shared.log("UDP", "RX :2002 undecodable (\(data.count)B) raw=\(DashAuditLogger.hex(data))")
            return
        }

        for seg in segments {
            switch seg.type {
            case K1GConstants.SegType.auth.rawValue:
                switch seg.sub {
                case K1GConstants.AuthSub.modulus.rawValue where seg.payload.count == K1GConstants.rsaCiphertextLength:
                    pendingModulus = seg.payload
                    DashAuditLogger.shared.log("K1G", "RX RSA modulus (128B)")
                case K1GConstants.AuthSub.exponent.rawValue where !seg.payload.isEmpty:
                    pendingExponent = seg.payload
                    DashAuditLogger.shared.log("K1G", "RX RSA exponent=\(DashAuditLogger.hex(seg.payload))")
                case K1GConstants.AuthSub.status.rawValue:
                    DashAuditLogger.shared.log("K1G", "RX Auth status 07 01 payload=\(DashAuditLogger.hex(seg.payload))")
                    if seg.payload == Data([0x01]) {
                        receivedAuthOK = true
                    }
                default:
                    break
                }
            case K1GConstants.SegType.button.rawValue:
                // Separate `09 00` handlebar button presses from non-button `09 04`/`09 08` status flags.
                let tag = (seg.sub == 0x00) ? "JOY" : "K1G-FLAG"
                DashAuditLogger.shared.log(
                    tag,
                    "RX 09 \(String(format: "%02X", seg.sub)) payload=\(DashAuditLogger.fullHex(seg.payload)) full=\(DashAuditLogger.fullHex(data))"
                )
            case 0x03, 0x0F:
                // TODO: Confirm 03 xx (clock/unit prefs) & 0F xx (dash time/ambient) payloads from live bike log.
                DashAuditLogger.shared.log(
                    "K1G",
                    "RX \(String(format: "%02X %02X", seg.type, seg.sub)) payload=\(DashAuditLogger.hex(seg.payload))"
                )
            default:
                break
            }
        }

        telemetryStore.ingestSegments(segments, rawDatagram: data)
        mirrorTelemetryToDashboard()
    }

    private func mirrorTelemetryToDashboard() {
        guard let dashboard else { return }
        dashboard.udpRxPackets = telemetryStore.rxPacketCount
        dashboard.bikeSpeedKmh = telemetryStore.telemetry.speedKmh
        dashboard.bikeRPM = telemetryStore.telemetry.rpm
        dashboard.bikeGear = telemetryStore.telemetry.gear
        dashboard.bikeFuelPercent = telemetryStore.telemetry.fuelPercent
        dashboard.bikeBatteryVolts = telemetryStore.telemetry.batteryVolts
        dashboard.bikeOdometerKm = telemetryStore.telemetry.odometerKm
        dashboard.lastJoystickLabel = telemetryStore.lastJoystickLabel
    }

    private func updatePhase(_ next: TripperConnectionPhase) {
        phase = next
        dashboard?.connectionPhase = next
    }

    // MARK: NetworkExtension Hotspot Join & Subnet Monitoring

    private func attemptHotspotJoinIfAvailable(ssid: String) async {
        #if canImport(NetworkExtension) && !targetEnvironment(simulator)
        let config: NEHotspotConfiguration
        if ssid.hasSuffix("*") || ssid == K1GConstants.defaultSSIDPrefix || ssid == K1GConstants.fallbackSSIDPrefix {
            let prefix = ssid.replacingOccurrences(of: "*", with: "")
            config = NEHotspotConfiguration(ssidPrefix: prefix, passphrase: K1GConstants.defaultWiFiPassphrase, isWEP: false)
        } else {
            config = NEHotspotConfiguration(ssid: ssid, passphrase: K1GConstants.defaultWiFiPassphrase, isWEP: false)
        }
        // CRITICAL: joinOnce = false prevents iOS from dropping RE_MCM5_* Wi-Fi when the phone is locked or minimized.
        config.joinOnce = false
        do {
            try await NEHotspotConfigurationManager.shared.apply(config)
            logStore?.record(category: "WiFi", message: "Joined \(ssid) via NEHotspotConfigurationManager.")
        } catch {
            logStore?.record(category: "WiFi", message: "NEHotspot fallback (sideload/manual): using current Wi-Fi 192.168.1.x.")
        }
        #endif
    }

    /// Must be `nonisolated` so `NEHotspotNetwork.fetchCurrent`'s XPC callback block does not inherit `@MainActor`.
    private nonisolated static func fetchCurrentWiFiSSID() async -> String? {
        #if canImport(NetworkExtension) && !targetEnvironment(simulator)
        return await withCheckedContinuation { cont in
            NEHotspotNetwork.fetchCurrent { network in
                cont.resume(returning: network?.ssid)
            }
        }
        #else
        return nil
        #endif
    }

    private func startWiFiPathMonitoring() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let satisfied = (path.status == .satisfied)
            let onSubnet = satisfied && (Self.currentWiFiIPv4()?.hasPrefix("192.168.1.") == true)
            Task { @MainActor [weak self] in
                self?.isOnTripperSubnet = onSubnet
            }
        }
        pathMonitor.start(queue: .main)
    }

    private nonisolated static func currentWiFiIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let iface = current.pointee
            if iface.ifa_addr.pointee.sa_family == UInt8(AF_INET),
               let namePtr = iface.ifa_name,
               String(cString: namePtr) == "en0" {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(iface.ifa_addr, socklen_t(iface.ifa_addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let bytes = host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                    return String(decoding: bytes, as: UTF8.self)
                }
            }
            ptr = iface.ifa_next
        }
        return nil
    }

    private func waitUntil(timeout: TimeInterval, condition: @escaping @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !Task.isCancelled && Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 80_000_000)
        }
        return condition()
    }
}
