//
//  HomeView.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 2: Phone Companion Home Dashboard
//  - Strictly NO in-app TFT / map preview on Home
//  - Exact card layout with Poppins typography & Dark/Light iOS Liquid Glass
//  - Direct 1-tap Connect to active saved vehicle's confirmed RE_MCM5_* SSID
//

import SwiftUI

public struct HomeView: View {
    @Environment(\.colorScheme) private var colorScheme

    public let container: AppContainer
    @ObservedObject private var appearance: MargAppearanceSettings
    @ObservedObject private var thermalMonitor: MargThermalMonitor
    @ObservedObject private var vehicleStore: MargVehicleStore
    @ObservedObject private var dashboard: MargDashboardState
    @ObservedObject private var obdManager: OBDManager

    @State private var isTroubleshootPresented = false
    @State private var isDestinationsPresented = false
    @State private var isRidesPresented = false
    @State private var isTelemetryPresented = false
    @State private var isWallpapersPresented = false
    @State private var isSettingsPresented = false
    @State private var isDiagnosticsPresented = false

    public init(container: AppContainer) {
        self.container = container
        self.appearance = container.appearance
        self.thermalMonitor = container.thermalMonitor
        self.vehicleStore = container.vehicleStore
        self.dashboard = container.dashboard
        self.obdManager = container.obdManager
    }

    private var reduceShaders: Bool { thermalMonitor.shouldReduceGlassShaders }
    private var glassAlpha: Double { appearance.glassTransparency }
    private var isLight: Bool { colorScheme == .light }

    private var statusAccentColor: Color {
        switch dashboard.connectionPhase {
        case .streaming, .connected:
            return MargPalette.streamingGreen
        case .discovering, .joiningWiFi, .handshaking, .awaitingSSIDConfirmation:
            return MargPalette.warningOrange
        case .error:
            return MargPalette.criticalRed
        case .idle:
            return .secondary
        }
    }

    public var body: some View {
        ZStack {
            ambientBackdrop
                .ignoresSafeArea()

            ScrollView(showsIndicators: false) {
                MargGlassContainer(spacing: 14) {
                    VStack(spacing: 14) {
                        headerRow
                        topStatusCard

                        if case .awaitingSSIDConfirmation(let discoveredSSID) = dashboard.connectionPhase {
                            confirmDiscoveredSSIDCard(ssid: discoveredSSID)
                        }

                        primaryConnectPill
                        troubleshootingLink
                        activeNavigationCard
                        twoColumnActionGrid
                        obdTelemetryQuickCard
                        idleWallpaperQuickCard
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 10)
                    .padding(.bottom, 28)
                }
            }
        }
        .sheet(isPresented: $isTroubleshootPresented) {
            ConnectionDetailsSheet(container: container)
        }
        .sheet(isPresented: $isDestinationsPresented) {
            DestinationsView(container: container)
        }
        .sheet(isPresented: $isRidesPresented) {
            RidesView(container: container)
        }
        .sheet(isPresented: $isTelemetryPresented) {
            NavigationStack {
                TelemetryDashboardView(obd: container.obdManager)
            }
        }
        .sheet(isPresented: $isWallpapersPresented) {
            IdleWallpaperSheet(container: container)
        }
        .sheet(isPresented: $isSettingsPresented) {
            SettingsView(container: container)
        }
        .sheet(isPresented: $isDiagnosticsPresented) {
            DiagnosticsView(container: container)
        }
    }

    private var ambientBackdrop: some View {
        ZStack {
            (isLight ? MargPalette.lightCanvas : MargPalette.darkCanvas)
            RadialGradient(
                colors: [
                    Color(red: 0.22, green: 0.74, blue: 0.97).opacity(isLight ? 0.24 : 0.14),
                    .clear
                ],
                center: .topLeading,
                startRadius: 20,
                endRadius: 340
            )
            RadialGradient(
                colors: [
                    MargPalette.streamingGreen.opacity(isLight ? 0.18 : 0.10),
                    .clear
                ],
                center: .bottomTrailing,
                startRadius: 20,
                endRadius: 320
            )
        }
    }

    private var headerRow: some View {
        HStack {
            Text("Saarathi")
                .font(MargTypography.poppins(26, weight: .bold))
                .tracking(-0.3)

            Spacer()

            Button {
                cycleVoiceMode()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: dashboard.voiceMode == .off ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.caption.weight(.bold))
                    Text("Voice: \(dashboard.voiceMode.rawValue)")
                        .font(MargTypography.poppins(12, weight: .semibold))
                }
                .foregroundStyle(MargPalette.actionBlue)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .margLiquidGlass(in: Capsule(), transparency: glassAlpha, interactive: true, reduceShaders: reduceShaders)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 2)
    }

    private var topStatusCard: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(statusAccentColor.opacity(0.20))
                    .frame(width: 50, height: 50)
                Circle()
                    .fill(statusAccentColor)
                    .frame(width: 28, height: 28)
                Image(systemName: dashboard.connectionPhase.isConnectedOrStreaming ? "dot.radiowaves.left.and.right" : "wifi")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.black)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(dashboard.connectionPhase.title)
                    .font(MargTypography.poppins(18, weight: .bold))
                Text(vehicleStore.activeVehicle?.confirmedSSID ?? "No Saved Tripper Dash")
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(16)
        .margLiquidGlass(
            in: RoundedRectangle(cornerRadius: 20, style: .continuous),
            transparency: glassAlpha,
            reduceShaders: reduceShaders
        )
    }

    private func confirmDiscoveredSSIDCard(ssid: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Confirm Discovered Tripper Dash?")
                .font(MargTypography.poppins(14, weight: .bold))
                .foregroundStyle(MargPalette.actionBlue)
            Text("Save \(ssid) for direct one-tap reconnect on future rides.")
                .font(MargTypography.poppins(12, weight: .regular))
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button {
                    vehicleStore.addOrConfirmVehicle(name: "Royal Enfield", ssid: ssid, recommendedPSI: 32.0)
                    dashboard.onConfirmDiscoveredSSID?(ssid, "Royal Enfield")
                    dashboard.tapPrimaryConnect(activeVehicle: vehicleStore.activeVehicle, log: container.diagnosticsLog)
                } label: {
                    Text("Confirm & Save")
                        .font(MargTypography.poppins(13, weight: .bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(MargPalette.streamingGreen, in: Capsule())
                        .foregroundStyle(.black)
                }
                .buttonStyle(.plain)

                Button {
                    dashboard.connectionPhase = .idle
                } label: {
                    Text("Ignore")
                        .font(MargTypography.poppins(13, weight: .semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .margLiquidGlass(in: Capsule(), transparency: glassAlpha, reduceShaders: reduceShaders)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .margLiquidGlass(
            in: RoundedRectangle(cornerRadius: 20, style: .continuous),
            transparency: glassAlpha,
            reduceShaders: reduceShaders
        )
    }

    private var primaryConnectPill: some View {
        Button {
            dashboard.tapPrimaryConnect(activeVehicle: vehicleStore.activeVehicle, log: container.diagnosticsLog)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: dashboard.connectionPhase.isConnectedOrStreaming ? "checkmark.circle.fill" : "bolt.horizontal.fill")
                    .foregroundStyle(dashboard.connectionPhase.isConnectedOrStreaming ? MargPalette.streamingGreen : MargPalette.actionBlue)
                Text(dashboard.connectionPhase.isConnectedOrStreaming ? "Connected" : "Connect")
                    .font(MargTypography.poppins(15, weight: .semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 15)
            .margLiquidGlass(in: Capsule(), transparency: min(0.95, glassAlpha + 0.10), interactive: true, reduceShaders: reduceShaders)
        }
        .buttonStyle(.plain)
    }

    private var troubleshootingLink: some View {
        Button {
            isTroubleshootPresented = true
        } label: {
            Text("Connection details & troubleshooting")
                .font(MargTypography.poppins(13, weight: .medium))
                .foregroundStyle(MargPalette.actionBlue)
        }
        .buttonStyle(.plain)
        .padding(.vertical, 2)
    }

    private var activeNavigationCard: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(MargPalette.streamingGreen.opacity(0.20))
                    .frame(width: 42, height: 42)
                Image(systemName: "location.north.fill")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(MargPalette.streamingGreen)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(dashboard.isNavigating ? "Navigating" : "Ready to Navigate")
                    .font(MargTypography.poppins(16, weight: .bold))
                Text(dashboard.isNavigating ? dashboard.activeDestinationName : "OSRM • Synced to TFT & CarPlay")
                    .font(MargTypography.poppins(12, weight: .regular))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Button {
                dashboard.toggleNavigation(log: container.diagnosticsLog)
            } label: {
                Text(dashboard.isNavigating ? "Stop" : "Start")
                    .font(MargTypography.poppins(13, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .background(dashboard.isNavigating ? MargPalette.criticalRed : MargPalette.actionBlue, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .margLiquidGlass(
            in: RoundedRectangle(cornerRadius: 20, style: .continuous),
            transparency: glassAlpha,
            reduceShaders: reduceShaders
        )
    }

    private var twoColumnActionGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
            actionCard(
                icon: "mappin.and.ellipse",
                tint: Color(red: 0.055, green: 0.647, blue: 0.914),
                title: "Destinations",
                subtitle: "Saved & Google Maps"
            ) {
                isDestinationsPresented = true
            }

            actionCard(
                icon: "road.lanes",
                tint: MargPalette.streamingGreen,
                title: "Rides",
                subtitle: "History & tracks"
            ) {
                isRidesPresented = true
            }

            actionCard(
                icon: "gearshape.fill",
                tint: MargPalette.actionBlue,
                title: "Settings",
                subtitle: "Dash, media, alerts"
            ) {
                isSettingsPresented = true
            }

            actionCard(
                icon: "wrench.and.screwdriver.fill",
                tint: MargPalette.actionBlue,
                title: "Diagnostics",
                subtitle: "Logs and stream stats"
            ) {
                isDiagnosticsPresented = true
            }
        }
    }

    private func actionCard(
        icon: String,
        tint: Color,
        title: String,
        subtitle: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(tint.opacity(0.16))
                        .frame(width: 38, height: 38)
                    Image(systemName: icon)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(tint)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(MargTypography.poppins(15, weight: .bold))
                    Text(subtitle)
                        .font(MargTypography.poppins(12, weight: .regular))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .margLiquidGlass(
                in: RoundedRectangle(cornerRadius: 20, style: .continuous),
                transparency: glassAlpha,
                interactive: true,
                reduceShaders: reduceShaders
            )
        }
        .buttonStyle(.plain)
    }

    private var obdTelemetryQuickCard: some View {
        Button {
            isTelemetryPresented = true
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.cyan.opacity(0.16))
                        .frame(width: 38, height: 38)
                    Image(systemName: "gauge.with.dots.needle.67percent")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.cyan)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("OBD-II Telemetry")
                        .font(MargTypography.poppins(14, weight: .bold))
                    Text(
                        obdManager.isConnected
                            ? "\(obdManager.telemetry.rpm) RPM • Gear \(obdManager.telemetry.gear) • \(obdManager.telemetry.coolantTempC)°C"
                            : "Vgate iCar Pro 2S • Tap to open tachometer"
                    )
                    .font(MargTypography.poppins(12, weight: .regular))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }

                Spacer()

                Text(obdManager.isConnected ? "LIVE" : "Open")
                    .font(MargTypography.poppins(12, weight: .bold))
                    .foregroundStyle(obdManager.isConnected ? MargPalette.streamingGreen : MargPalette.actionBlue)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(MargPalette.actionBlue)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .margLiquidGlass(
                in: RoundedRectangle(cornerRadius: 18, style: .continuous),
                transparency: glassAlpha,
                interactive: true,
                reduceShaders: reduceShaders
            )
        }
        .buttonStyle(.plain)
    }

    private var idleWallpaperQuickCard: some View {
        Button {
            isWallpapersPresented = true
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Idle Dash Wallpapers")
                        .font(MargTypography.poppins(14, weight: .bold))
                    Text("Shown on Tripper Dash when idle")
                        .font(MargTypography.poppins(12, weight: .regular))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("Edit")
                    .font(MargTypography.poppins(13, weight: .semibold))
                    .foregroundStyle(MargPalette.actionBlue)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(MargPalette.actionBlue)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .margLiquidGlass(
                in: RoundedRectangle(cornerRadius: 18, style: .continuous),
                transparency: glassAlpha,
                interactive: true,
                reduceShaders: reduceShaders
            )
        }
        .buttonStyle(.plain)
    }

    private func cycleVoiceMode() {
        let all = VoiceGuidanceMode.allCases
        if let idx = all.firstIndex(of: dashboard.voiceMode) {
            dashboard.voiceMode = all[(idx + 1) % all.count]
        }
    }
}
