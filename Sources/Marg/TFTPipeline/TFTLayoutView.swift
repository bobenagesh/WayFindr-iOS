//
//  TFTLayoutView.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 5: Isolated Headless TFT Snapshot Model & Preserved Clean Dark-OLED
//  Circular TFT Drop-In View.
//
//  Design Rules:
//  - Strictly isolated to the Tripper Dash TFT pipeline (NEVER embedded in Phone HomeView).
//  - Clean high-contrast Dark OLED (#000000) — NO Liquid Glass blur shaders on TFT.
//  - All 6 clean screens (zero "TFT Menu" prefix): Navigation, Music, Phone, Weather, OBD-II, TPMS.
//  - Poppins typography via MargTypography.
//

import CoreGraphics
import Foundation
import SwiftUI
import UIKit

// MARK: - 1. Immutable Headless Render Snapshot

public enum TFTManeuverDirection: String, Equatable, Sendable {
    case straight = "Straight"
    case slightLeft = "Slight Left"
    case left = "Turn Left"
    case sharpLeft = "Sharp Left"
    case slightRight = "Slight Right"
    case right = "Turn Right"
    case sharpRight = "Sharp Right"
    case uTurn = "U-Turn"
    case roundabout = "Roundabout"
    case arrive = "Arrive"

    public var sfSymbol: String {
        switch self {
        case .straight: return "arrow.up"
        case .slightLeft: return "arrow.up.left"
        case .left: return "arrow.turn.up.left"
        case .sharpLeft: return "arrow.uturn.left"
        case .slightRight: return "arrow.up.right"
        case .right: return "arrow.turn.up.right"
        case .sharpRight: return "arrow.uturn.right"
        case .uTurn: return "arrow.uturn.down"
        case .roundabout: return "arrow.triangle.2.circlepath"
        case .arrive: return "flag.checkered"
        }
    }
}

public struct TFTNavigationSnapshot: Equatable, Sendable {
    public var isNavigating: Bool = false
    public var destinationName: String = ""
    public var maneuverDirection: TFTManeuverDirection = .straight
    public var maneuverDistanceMeters: Int = 0
    public var instructionText: String = "Free Ride • GPS Ready"
    public var remainingDistanceKm: Double = 0.0
    public var etaText: String = "--:--"
    public var durationRemainingMin: Int = 0
    public var gpsAccuracyMeters: Double? = nil
    public var isOffRoute: Bool = false
    public var activeRoadAlert: TFTRoadHazardAlert? = nil
    public var riderCoordinate: MargCoordinate? = nil
    public var headingDegrees: Double = 0.0
    public var routePolyline: [MargCoordinate] = []

    public init() {}
}

public struct TFTRenderSnapshot: @unchecked Sendable {
    public var activeScreen: TripperDashScreen
    public var navigation: TFTNavigationSnapshot
    public var media: MargMediaTrack
    public var albumArtCGImage: CGImage?
    public var callStatus: MargCallStatus
    public var missedCallsCount: Int
    public var recentCalls: [MargCallHistoryItem]
    public var missedCalls: [MargCallHistoryItem]
    public var phoneSubTab: MargPhoneSubTab
    public var phoneListCursor: Int
    public var weather: MargWeatherSnapshot
    public var obd: OBDLiveSnapshot
    public var bike: BikeInboundTelemetry
    public var osmRoad: OSMRoadTelemetry
    public var frontTPMS: TPMSReading?
    public var rearTPMS: TPMSReading?
    public var frontAlert: TPMSAlertLevel
    public var rearAlert: TPMSAlertLevel
    public var recommendedPSI: Double
    public var idleWallpaperMode: IdleWallpaperMode
    public var idleWallpaperCGImage: CGImage?
    public var wallpaperZoom: Double
    public var wallpaperOffsetX: Double
    public var wallpaperOffsetY: Double
    public var wallpaperDimOpacity: Double
    public var isLightTheme: Bool
    public var navigationMarker: MargNavigationMarkerStyle
    public var mapProvider: MargMapProviderOption
    public var dashBasemap: DashBasemapKind
    public var showMapKitLegalNotice: Bool
    public var isMenuDrawerOpen: Bool
    public var isIdle: Bool
    public var menuCursorIndex: Int
    public var showTPMSInBar: Bool
    public var volumePercent: Int
    public var flashPhaseOn: Bool
    public var timestamp: Date

    public init(
        activeScreen: TripperDashScreen = .navigation,
        navigation: TFTNavigationSnapshot = TFTNavigationSnapshot(),
        media: MargMediaTrack = MargMediaTrack(),
        albumArtCGImage: CGImage? = nil,
        callStatus: MargCallStatus = .idle,
        missedCallsCount: Int = 0,
        recentCalls: [MargCallHistoryItem] = [],
        missedCalls: [MargCallHistoryItem] = [],
        phoneSubTab: MargPhoneSubTab = .incoming,
        phoneListCursor: Int = 0,
        weather: MargWeatherSnapshot = MargWeatherSnapshot(),
        obd: OBDLiveSnapshot = OBDLiveSnapshot(),
        bike: BikeInboundTelemetry = BikeInboundTelemetry(),
        osmRoad: OSMRoadTelemetry = OSMRoadTelemetry(),
        frontTPMS: TPMSReading? = nil,
        rearTPMS: TPMSReading? = nil,
        frontAlert: TPMSAlertLevel = .normalGreen,
        rearAlert: TPMSAlertLevel = .normalGreen,
        recommendedPSI: Double = 32.0,
        idleWallpaperMode: IdleWallpaperMode = .dynamicRoad,
        idleWallpaperCGImage: CGImage? = nil,
        wallpaperZoom: Double = 1.15,
        wallpaperOffsetX: Double = 0.0,
        wallpaperOffsetY: Double = 0.0,
        wallpaperDimOpacity: Double = 0.32,
        isLightTheme: Bool = false,
        navigationMarker: MargNavigationMarkerStyle = .himalayan450,
        mapProvider: MargMapProviderOption = .osm,
        dashBasemap: DashBasemapKind = .cartoDark,
        showMapKitLegalNotice: Bool = true,
        isMenuDrawerOpen: Bool = false,
        isIdle: Bool = false,
        menuCursorIndex: Int = 0,
        showTPMSInBar: Bool = false,
        volumePercent: Int = 70,
        flashPhaseOn: Bool = false,
        timestamp: Date = Date()
    ) {
        self.activeScreen = activeScreen
        self.navigation = navigation
        self.media = media
        self.albumArtCGImage = albumArtCGImage
        self.callStatus = callStatus
        self.missedCallsCount = missedCallsCount
        self.recentCalls = recentCalls
        self.missedCalls = missedCalls
        self.phoneSubTab = phoneSubTab
        self.phoneListCursor = phoneListCursor
        self.weather = weather
        self.obd = obd
        self.bike = bike
        self.osmRoad = osmRoad
        self.frontTPMS = frontTPMS
        self.rearTPMS = rearTPMS
        self.frontAlert = frontAlert
        self.rearAlert = rearAlert
        self.recommendedPSI = recommendedPSI
        self.idleWallpaperMode = idleWallpaperMode
        self.idleWallpaperCGImage = idleWallpaperCGImage
        self.wallpaperZoom = wallpaperZoom
        self.wallpaperOffsetX = wallpaperOffsetX
        self.wallpaperOffsetY = wallpaperOffsetY
        self.wallpaperDimOpacity = wallpaperDimOpacity
        self.isLightTheme = isLightTheme
        self.navigationMarker = navigationMarker
        self.mapProvider = mapProvider
        self.dashBasemap = dashBasemap
        self.showMapKitLegalNotice = showMapKitLegalNotice
        self.isMenuDrawerOpen = isMenuDrawerOpen
        self.isIdle = isIdle
        self.menuCursorIndex = menuCursorIndex
        self.showTPMSInBar = showTPMSInBar
        self.volumePercent = volumePercent
        self.flashPhaseOn = flashPhaseOn
        self.timestamp = timestamp
    }

    public var highestTPMSAlert: (wheel: TireWheel, reading: TPMSReading, level: TPMSAlertLevel)? {
        if let f = frontTPMS, frontAlert.isCriticalRed { return (.front, f, frontAlert) }
        if let r = rearTPMS, rearAlert.isCriticalRed { return (.rear, r, rearAlert) }
        if let f = frontTPMS, frontAlert.isFlashingAlert { return (.front, f, frontAlert) }
        if let r = rearTPMS, rearAlert.isFlashingAlert { return (.rear, r, rearAlert) }
        return nil
    }
}

// MARK: - 2. Isolated Preserved Dark-OLED SwiftUI Drop-In View (TFT-Only, Never in Phone Home)

/// Clean isolated SwiftUI drop-in representing the preserved dark-OLED 526x300 circular TFT layout.
/// Kept strictly decoupled from Phone UI so custom TFT SwiftUI layouts can be dropped in directly.
public struct TFTLayoutView: View {
    public let snapshot: TFTRenderSnapshot

    public init(snapshot: TFTRenderSnapshot) {
        self.snapshot = snapshot
    }

    public var body: some View {
        ZStack {
            Color.black
            Circle()
                .fill(Color(red: 0.04, green: 0.05, blue: 0.07))
                .frame(width: 288, height: 288)
                .overlay(
                    VStack(spacing: 8) {
                        Text(snapshot.activeScreen.rawValue.uppercased())
                            .font(MargTypography.poppins(11, weight: .semibold))
                            .foregroundStyle(Color(red: 0.35, green: 0.72, blue: 1.0))

                        switch snapshot.activeScreen {
                        case .navigation:
                            Image(systemName: snapshot.navigation.maneuverDirection.sfSymbol)
                                .font(.system(size: 40, weight: .bold))
                                .foregroundStyle(.white)
                            Text("\(snapshot.navigation.maneuverDistanceMeters) m")
                                .font(MargTypography.poppins(26, weight: .bold))
                                .foregroundStyle(.white)
                            Text(snapshot.navigation.instructionText)
                                .font(MargTypography.poppins(12, weight: .medium))
                                .foregroundStyle(.white.opacity(0.85))
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 28)

                        case .music:
                            Text(snapshot.media.title.isEmpty ? "No Track Playing" : snapshot.media.title)
                                .font(MargTypography.poppins(18, weight: .bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(snapshot.media.artist)
                                .font(MargTypography.poppins(13, weight: .medium))
                                .foregroundStyle(.white.opacity(0.75))
                                .lineLimit(1)
                            Text(snapshot.media.album)
                                .font(MargTypography.poppins(11, weight: .regular))
                                .foregroundStyle(.white.opacity(0.55))
                                .lineLimit(1)

                        case .phone:
                            phoneBody

                        case .weather:
                            Text("\(Int(snapshot.weather.temperatureC.rounded()))°C")
                                .font(MargTypography.poppins(34, weight: .bold))
                                .foregroundStyle(.white)
                            Text(snapshot.weather.conditionLabel)
                                .font(MargTypography.poppins(14, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.85))
                            Text("Wind \(Int(snapshot.weather.windSpeedKmh)) km/h • Rain \(snapshot.weather.rainChancePercent)%")
                                .font(MargTypography.poppins(11, weight: .medium))
                                .foregroundStyle(.white.opacity(0.65))

                        case .obd:
                            Text("\(Int(snapshot.obd.rpm > 0 ? snapshot.obd.rpm : Double(snapshot.bike.rpm))) RPM")
                                .font(MargTypography.poppins(24, weight: .bold))
                                .foregroundStyle(.white)
                            Text("Coolant \(Int(snapshot.obd.coolantTempC))°C • \(String(format: "%.1fV", snapshot.obd.batteryVoltage))")
                                .font(MargTypography.poppins(12, weight: .medium))
                                .foregroundStyle(.white.opacity(0.8))
                            Text("\(snapshot.osmRoad.roadName) • \(snapshot.osmRoad.roadSurface)")
                                .font(MargTypography.poppins(11, weight: .regular))
                                .foregroundStyle(.white.opacity(0.65))

                        case .tpms:
                            HStack(spacing: 18) {
                                tireColumn(label: "FRONT", reading: snapshot.frontTPMS)
                                tireColumn(label: "REAR", reading: snapshot.rearTPMS)
                            }
                            Text("Rec: \(Int(snapshot.recommendedPSI)) PSI")
                                .font(MargTypography.poppins(11, weight: .medium))
                                .foregroundStyle(.white.opacity(0.65))
                        }
                    }
                )
        }
        .frame(width: CGFloat(K1GConstants.videoWidth), height: CGFloat(K1GConstants.videoHeight))
    }

    @ViewBuilder
    private var phoneBody: some View {
        switch snapshot.callStatus {
        case .idle:
            Text("No Active Call")
                .font(MargTypography.poppins(16, weight: .semibold))
                .foregroundStyle(.white)
            Text("Missed: \(snapshot.missedCallsCount)")
                .font(MargTypography.poppins(12, weight: .medium))
                .foregroundStyle(.white.opacity(0.65))
        case .incoming(let name, let number, _), .active(let name, let number, _):
            Text(name)
                .font(MargTypography.poppins(18, weight: .bold))
                .foregroundStyle(.white)
            if !number.isEmpty {
                Text(number)
                    .font(MargTypography.poppins(12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.7))
            }
            Text("▲ UP Answer   ▼ DOWN Reject")
                .font(MargTypography.poppins(11, weight: .semibold))
                .foregroundStyle(Color(red: 0.13, green: 0.77, blue: 0.37))
        }
    }

    private func tireColumn(label: String, reading: TPMSReading?) -> some View {
        VStack(spacing: 2) {
            Text(label)
                .font(MargTypography.poppins(10, weight: .semibold))
                .foregroundStyle(.white.opacity(0.6))
            Text(reading.map { String(format: "%.1f", $0.pressurePSI) } ?? "--")
                .font(MargTypography.poppins(24, weight: .bold))
                .foregroundStyle(.white)
            Text("PSI")
                .font(MargTypography.poppins(10, weight: .medium))
                .foregroundStyle(.white.opacity(0.65))
        }
    }
}
