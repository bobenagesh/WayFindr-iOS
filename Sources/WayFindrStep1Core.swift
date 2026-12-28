//
//  WayFindrStep1Core.swift
//  WayFindr (Native iOS Replica)
//
//  Step 1: Core Domain Protocols, Hardware Safety Guardrails & Liquid Glass Theme
//  - iOS 26/27 Liquid Glass (.glassEffect / GlassEffectContainer) + iOS 18+ .ultraThinMaterial fallback
//  - Deferred Bosch TPMS BLE Sensor Discovery / Interactive "Learn Sensor" Mode (no hardcoded IDs required)
//  - Read-Only OBD-II CAN Bus Firewall (blocks Mode 04 clear / CAN writes while moving)
//  - Multi-Engine MapProviderProtocol (Google Maps, MapLibre OSM, MapMyIndia Mappls)
//  - Keychain Secret Store, Motion-Lock Policy (> 5 km/h), and Thermal State Monitor
//
//  Swift 6 Strict Concurrency | iOS 18.0+ / iOS 26-27 Ready
//

import CoreLocation
import Foundation
import Security
import SwiftUI

// MARK: - 1. App Environment & Motion-Lock Safety Policy

public enum WayFindrSafetyConstants {
    /// Complex keyboard and settings interactions lock automatically above 5 km/h.
    public static let motionLockThresholdKmh: Double = 5.0
    /// Target viewport dimensions for the 4-inch round TFT motorcycle cockpit mode.
    public static let roundTFTViewportSize = CGSize(width: 526, height: 300)
}

public struct MotionLockPolicy: Equatable, Sendable {
    public let currentSpeedKmh: Double

    public var isInputLocked: Bool {
        currentSpeedKmh > WayFindrSafetyConstants.motionLockThresholdKmh
    }

    public init(currentSpeedKmh: Double = 0.0) {
        self.currentSpeedKmh = max(0.0, currentSpeedKmh)
    }
}

// MARK: - 2. Multi-Engine MapProviderProtocol (Domain Contract)

public enum MapProviderKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case googleMaps
    case openStreetMap
    case mapMyIndia

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .googleMaps: return "Google Maps"
        case .openStreetMap: return "OpenStreetMap (MapLibre)"
        case .mapMyIndia: return "MapMyIndia (Mappls)"
        }
    }
}

public struct NavigationManeuver: Equatable, Codable, Sendable {
    public let instruction: String
    public let distanceMeters: Double
    public let symbolName: String
    public let etaSeconds: TimeInterval

    public init(
        instruction: String,
        distanceMeters: Double,
        symbolName: String = "arrow.turn.up.right",
        etaSeconds: TimeInterval = 0
    ) {
        self.instruction = instruction
        self.distanceMeters = max(0, distanceMeters)
        self.symbolName = symbolName
        self.etaSeconds = max(0, etaSeconds)
    }
}

@MainActor
public protocol MapProviderProtocol: AnyObject {
    var providerKind: MapProviderKind { get }
    var supportsOfflineTiles: Bool { get }
    var isReady: Bool { get }

    func configureCredentials(using store: WayFindrKeychainStore) throws
    func updateRiderPosition(coordinate: CLLocationCoordinate2D, heading: CLLocationDirection)
    func displayRouteCoordinates(_ coordinates: [CLLocationCoordinate2D])
    func clearActiveRoute()
}

// MARK: - 3. Bosch TPMS Domain Models & Deferred BLE Discovery / Learn Mode

public enum TirePosition: String, CaseIterable, Codable, Sendable, Identifiable {
    case front
    case rear

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .front: return "Front"
        case .rear: return "Rear"
        }
    }

    /// Typical Himalayan 450 cold tire pressure target range in PSI (reference defaults).
    public var recommendedPSIRange: ClosedRange<Double> {
        switch self {
        case .front: return 30.0...34.0
        case .rear: return 32.0...38.0
        }
    }
}

public struct TPMSSensorReading: Equatable, Codable, Sendable, Identifiable {
    public var id: String { sensorHexID }
    public let sensorHexID: String
    public let position: TirePosition?
    public let pressurePSI: Double
    public let temperatureCelsius: Double
    public let batteryLow: Bool
    public let rssi: Int
    public let timestamp: Date

    public var pressureKPa: Double {
        pressurePSI * 6.89476
    }

    public var isPressureAlertActive: Bool {
        guard let position else { return pressurePSI < 24.0 || pressurePSI > 46.0 }
        let range = position.recommendedPSIRange
        return pressurePSI < (range.lowerBound - 4.0) || pressurePSI > (range.upperBound + 6.0)
    }

    public init(
        sensorHexID: String,
        position: TirePosition?,
        pressurePSI: Double,
        temperatureCelsius: Double,
        batteryLow: Bool = false,
        rssi: Int = -65,
        timestamp: Date = Date()
    ) {
        self.sensorHexID = sensorHexID.uppercased()
        self.position = position
        self.pressurePSI = pressurePSI
        self.temperatureCelsius = temperatureCelsius
        self.batteryLow = batteryLow
        self.rssi = rssi
        self.timestamp = timestamp
    }
}

public enum TPMSDiscoveryState: Equatable, Sendable {
    case idle
    case scanningForUnpairedSensors(targetPosition: TirePosition)
    case paired(frontID: String?, rearID: String?)
}

/// Manages deferred Bosch TPMS BLE sensor pairing so hex IDs can be learned live later.
@MainActor
public final class TPMSSensorRegistry: ObservableObject {
    @Published public private(set) var pairedSensors: [TirePosition: String] = [:]
    @Published public private(set) var discoveredCandidates: [TPMSSensorReading] = []
    @Published public private(set) var discoveryState: TPMSDiscoveryState = .idle

    private let storageKey = "com.wayfindr.tpms.pairedSensors"

    public init() {
        loadPersistedPairings()
    }

    public func beginLearnMode(for position: TirePosition) {
        discoveredCandidates.removeAll()
        discoveryState = .scanningForUnpairedSensors(targetPosition: position)
    }

    public func stopLearnMode() {
        discoveryState = .paired(frontID: pairedSensors[.front], rearID: pairedSensors[.rear])
    }

    public func registerDiscoveredBroadcast(_ reading: TPMSSensorReading) {
        if let index = discoveredCandidates.firstIndex(where: { $0.sensorHexID == reading.sensorHexID }) {
            discoveredCandidates[index] = reading
        } else {
            discoveredCandidates.append(reading)
        }
    }

    public func assignSensor(hexID: String, to position: TirePosition) {
        let normalized = hexID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !normalized.isEmpty else { return }
        pairedSensors[position] = normalized
        persistPairings()
        discoveryState = .paired(frontID: pairedSensors[.front], rearID: pairedSensors[.rear])
    }

    public func position(forSensorHexID hexID: String) -> TirePosition? {
        let normalized = hexID.uppercased()
        return pairedSensors.first(where: { $0.value == normalized })?.key
    }

    private func persistPairings() {
        let raw = Dictionary(uniqueKeysWithValues: pairedSensors.map { ($0.key.rawValue, $0.value) })
        UserDefaults.standard.set(raw, forKey: storageKey)
    }

    private func loadPersistedPairings() {
        guard let raw = UserDefaults.standard.dictionary(forKey: storageKey) as? [String: String] else {
            return
        }
        var loaded: [TirePosition: String] = [:]
        for (k, v) in raw {
            if let pos = TirePosition(rawValue: k) {
                loaded[pos] = v.uppercased()
            }
        }
        pairedSensors = loaded
        if !loaded.isEmpty {
            discoveryState = .paired(frontID: loaded[.front], rearID: loaded[.rear])
        }
    }
}

public protocol TPMSBroadcastDecoderProtocol: Sendable {
    /// Decodes a raw BLE Manufacturer Specific Data (0xFF) frame into a TPMS reading.
    func decodeManufacturerData(_ data: Data, rssi: Int) -> TPMSSensorReading?
}

// MARK: - 4. Read-Only OBD-II CAN Bus Firewall & Telemetry Snapshot

public enum OBDCommandCategory: Sendable {
    case adapterInit       // Safe ELM327 AT configuration commands (e.g., AT Z, AT SP 6)
    case liveTelemetryRead // Standard Mode 01 PIDs (RPM, Speed, Coolant, Voltage, etc.)
    case stationaryDTCRead // Mode 03 Diagnostic Trouble Code read (only permitted at 0 km/h)
    case blockedWrite      // Mode 04 fault clear, Mode 08/09 writes, or raw CAN injection
}

public struct OBDCommand: Equatable, Hashable, Sendable {
    public let rawCommand: String
    public let category: OBDCommandCategory

    public init(rawCommand: String, category: OBDCommandCategory) {
        self.rawCommand = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        self.category = category
    }

    // Standard safe Mode 01 motorcycle telemetry PIDs (ISO 15765-4 CAN / 500 kbps)
    public static let resetAdapter = OBDCommand(rawCommand: "AT Z", category: .adapterInit)
    public static let echoOff = OBDCommand(rawCommand: "AT E0", category: .adapterInit)
    public static let selectCAN500k = OBDCommand(rawCommand: "AT SP 6", category: .adapterInit)
    public static let engineRPM = OBDCommand(rawCommand: "01 0C", category: .liveTelemetryRead)
    public static let vehicleSpeed = OBDCommand(rawCommand: "01 0D", category: .liveTelemetryRead)
    public static let coolantTemp = OBDCommand(rawCommand: "01 05", category: .liveTelemetryRead)
    public static let throttlePosition = OBDCommand(rawCommand: "01 11", category: .liveTelemetryRead)
    public static let controlModuleVoltage = OBDCommand(rawCommand: "01 42", category: .liveTelemetryRead)
    public static let ambientAirTemp = OBDCommand(rawCommand: "01 46", category: .liveTelemetryRead)
    public static let readStoredDTCs = OBDCommand(rawCommand: "03", category: .stationaryDTCRead)
}

public enum OBDFirewallError: Error, LocalizedError, Sendable {
    case writeCommandBlocked(command: String)
    case dtcReadBlockedWhileMoving(speedKmh: Double)
    case unrecognizedCommand(command: String)

    public var errorDescription: String? {
        switch self {
        case .writeCommandBlocked(let cmd):
            return "Blocked unsafe OBD-II write/reset command: \(cmd)"
        case .dtcReadBlockedWhileMoving(let speed):
            return "DTC scan blocked while motorcycle is moving (\(Int(speed)) km/h)."
        case .unrecognizedCommand(let cmd):
            return "OBD-II command not on read-only allowlist: \(cmd)"
        }
    }
}

/// Strict read-only CAN bus firewall ensuring WayFindr never resets ECU state or injects CAN frames.
public actor OBDCommandFirewall {
    private static let allowedATPrefixes: Set<String> = [
        "AT Z", "AT E0", "AT L0", "AT S0", "AT H0", "AT SP 0", "AT SP 6", "AT RV", "AT DP"
    ]

    public init() {}

    public func validate(
        _ command: OBDCommand,
        currentVehicleSpeedKmh: Double
    ) throws -> String {
        let normalized = command.rawCommand
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()

        // Hard-block Mode 04 (Clear DTCs / MIL reset) and raw CAN header/transmit commands
        if normalized.hasPrefix("04") || normalized.hasPrefix("AT SH") || normalized.hasPrefix("AT CRA") {
            throw OBDFirewallError.writeCommandBlocked(command: normalized)
        }

        switch command.category {
        case .blockedWrite:
            throw OBDFirewallError.writeCommandBlocked(command: normalized)

        case .adapterInit:
            guard Self.allowedATPrefixes.contains(normalized) else {
                throw OBDFirewallError.unrecognizedCommand(command: normalized)
            }
            return normalized

        case .liveTelemetryRead:
            guard normalized.hasPrefix("01 ") else {
                throw OBDFirewallError.unrecognizedCommand(command: normalized)
            }
            return normalized

        case .stationaryDTCRead:
            guard currentVehicleSpeedKmh <= 0.5 else {
                throw OBDFirewallError.dtcReadBlockedWhileMoving(speedKmh: currentVehicleSpeedKmh)
            }
            guard normalized == "03" else {
                throw OBDFirewallError.unrecognizedCommand(command: normalized)
            }
            return normalized
        }
    }
}

public struct OBDTelemetrySnapshot: Equatable, Codable, Sendable {
    public var engineRPM: Double
    public var vehicleSpeedKmh: Double
    public var coolantTempCelsius: Double
    public var throttlePercent: Double
    public var batteryVoltage: Double
    public var ambientAirTempCelsius: Double
    public var updatedAt: Date

    public init(
        engineRPM: Double = 0,
        vehicleSpeedKmh: Double = 0,
        coolantTempCelsius: Double = 0,
        throttlePercent: Double = 0,
        batteryVoltage: Double = 12.6,
        ambientAirTempCelsius: Double = 28.0,
        updatedAt: Date = Date()
    ) {
        self.engineRPM = engineRPM
        self.vehicleSpeedKmh = vehicleSpeedKmh
        self.coolantTempCelsius = coolantTempCelsius
        self.throttlePercent = throttlePercent
        self.batteryVoltage = batteryVoltage
        self.ambientAirTempCelsius = ambientAirTempCelsius
        self.updatedAt = updatedAt
    }
}

// MARK: - 5. Keychain Secret Store (API Keys Never Hardcoded)

public enum WayFindrKeychainError: Error, Sendable {
    case encodingFailed
    case osStatus(OSStatus)
}

public struct WayFindrKeychainStore: Sendable {
    private let service: String

    public init(service: String = "com.wayfindr.ios.secrets") {
        self.service = service
    }

    public func save(_ secret: String, forAccount account: String) throws {
        guard let data = secret.data(using: .utf8) else {
            throw WayFindrKeychainError.encodingFailed
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let status = SecItemAdd(addQuery as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw WayFindrKeychainError.osStatus(status)
        }
    }

    public func read(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8) else {
            return nil
        }
        return value
    }

    public func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - 6. Thermal State Monitor

@MainActor
public final class WayFindrThermalMonitor: ObservableObject {
    @Published public private(set) var thermalState: ProcessInfo.ThermalState

    nonisolated(unsafe) private var observer: NSObjectProtocol?

    public var shouldReduceGlassShaders: Bool {
        thermalState == .serious || thermalState == .critical
    }

    public init() {
        self.thermalState = ProcessInfo.processInfo.thermalState
        observer = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.thermalState = ProcessInfo.processInfo.thermalState
            }
        }
    }

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}

// MARK: - 7. iOS 26/27 Liquid Glass + iOS 18+ .ultraThinMaterial Fallback

public struct WayFindrGlassSurfaceModifier<S: InsettableShape>: ViewModifier {
    private let shape: S
    private let interactive: Bool
    private let reduceShaders: Bool

    public init(shape: S, interactive: Bool = true, reduceShaders: Bool = false) {
        self.shape = shape
        self.interactive = interactive
        self.reduceShaders = reduceShaders
    }

    public func body(content: Content) -> some View {
        if reduceShaders {
            content
                .background(Color(.secondarySystemBackground).opacity(0.92), in: shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
        } else {
            #if compiler(>=6.2)
            if #available(iOS 26.0, *) {
                content
                    .glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
            } else {
                content
                    .background(.ultraThinMaterial, in: shape)
                    .overlay(shape.strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
            }
            #else
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
            #endif
        }
    }
}

public extension View {
    func wayFindrLiquidGlass<S: InsettableShape>(
        in shape: S = RoundedRectangle(cornerRadius: 20, style: .continuous),
        interactive: Bool = true,
        reduceShaders: Bool = false
    ) -> some View {
        modifier(
            WayFindrGlassSurfaceModifier(
                shape: shape,
                interactive: interactive,
                reduceShaders: reduceShaders
            )
        )
    }
}

/// Wrapper that adopts GlassEffectContainer on iOS 26/27 and falls back cleanly on iOS 18+.
public struct WayFindrGlassContainer<Content: View>: View {
    private let spacing: CGFloat
    private let content: () -> Content

    public init(spacing: CGFloat = 12, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    public var body: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
        #else
        content()
        #endif
    }
}