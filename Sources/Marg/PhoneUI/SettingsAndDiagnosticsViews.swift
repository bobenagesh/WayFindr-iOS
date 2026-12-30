//
//  SettingsAndDiagnosticsViews.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 2:
//  - SettingsView (Appearance Light/Dark/System + Liquid Glass Transparency Slider,
//    Vehicles & Devices Add/Manage, Voice Guidance, Screen-Off Streaming, Sensor Info)
//  - DiagnosticsView (Live Stream FPS/Bitrate/Latency, Inbound Bike Telemetry & Logs)
//  - ConnectionDetailsSheet ("Connection details & troubleshooting")
//

import SwiftUI
import UIKit

// MARK: - 1. Settings View

public struct SettingsView: View {
    public let container: AppContainer
    @ObservedObject private var appearance: MargAppearanceSettings
    @ObservedObject private var vehicleStore: MargVehicleStore
    @ObservedObject private var dashboard: MargDashboardState
    @ObservedObject private var tpmsProvider: BoschBLETPMSProvider
    @Environment(\.dismiss) private var dismiss

    @State private var isAddVehiclePresented = false
    @State private var newVehicleName: String = ""
    @State private var newVehicleSSID: String = "RE_MCM5_"
    @State private var newVehiclePSI: Double = 32.0
    @State private var frontTagInput: String = ""
    @State private var rearTagInput: String = ""
    @State private var copiedFrameID: String?

    public init(container: AppContainer) {
        self.container = container
        self.appearance = container.appearance
        self.vehicleStore = container.vehicleStore
        self.dashboard = container.dashboard
        self.tpmsProvider = container.tpmsProvider
    }

    public var body: some View {
        NavigationStack {
            List {
                // Appearance: Light / Dark / System + Liquid Glass Transparency Slider
                Section("Appearance & Liquid Glass") {
                    Picker("Theme Mode", selection: $appearance.mode) {
                        ForEach(MargAppearanceMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Glass Transparency")
                                .font(MargTypography.poppins(13, weight: .medium))
                            Spacer()
                            Text("\(Int((appearance.glassTransparency * 100).rounded()))%")
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $appearance.glassTransparency, in: 0.25...0.95, step: 0.01)
                            .tint(MargPalette.actionBlue)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("TFT & Navigation Map Theme")
                            .font(MargTypography.poppins(13, weight: .medium))
                        Picker("TFT & Map Theme", selection: $appearance.tftMapTheme) {
                            ForEach(MargTFTMapThemeMode.allCases) { tftMode in
                                Text(tftMode.rawValue).tag(tftMode)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Navigation Rider Marker")
                            .font(MargTypography.poppins(13, weight: .medium))
                        Picker("Rider Marker", selection: $appearance.navigationMarker) {
                            ForEach(MargNavigationMarkerStyle.allCases) { style in
                                Text(style.rawValue).tag(style)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                }

                // Vehicles & Devices Management
                Section("Vehicles & Devices") {
                    ForEach(vehicleStore.vehicles) { bike in
                        let isActive = (bike.id == vehicleStore.activeVehicle?.id)
                        HStack(spacing: 10) {
                            Button {
                                vehicleStore.selectActiveVehicle(bike.id)
                                container.tpmsProvider.recommendedPSI = bike.recommendedFrontPSI
                                container.diagnosticsLog.record(category: "Vehicles", message: "Selected active vehicle \(bike.name) (\(bike.confirmedSSID)).")
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(bike.name)
                                            .font(MargTypography.poppins(14, weight: .bold))
                                            .foregroundStyle(.primary)
                                        Text("\(bike.confirmedSSID) • Rec \(Int(bike.recommendedFrontPSI)) PSI")
                                            .font(.system(size: 12, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if isActive {
                                        Label("Active", systemImage: "checkmark.circle.fill")
                                            .font(MargTypography.poppins(12, weight: .bold))
                                            .foregroundStyle(MargPalette.streamingGreen)
                                    }
                                }
                            }
                            .buttonStyle(.plain)

                            Button(role: .destructive) {
                                vehicleStore.removeVehicle(bike.id)
                                container.diagnosticsLog.record(category: "Vehicles", message: "Removed vehicle \(bike.name) (\(bike.confirmedSSID)).")
                            } label: {
                                Image(systemName: "trash.fill")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(MargPalette.criticalRed)
                                    .padding(8)
                                    .background(MargPalette.criticalRed.opacity(0.14), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove \(bike.name)")
                        }
                    }
                    .onDelete { offsets in
                        for idx in offsets {
                            vehicleStore.removeVehicle(vehicleStore.vehicles[idx].id)
                        }
                    }

                    Button {
                        isAddVehiclePresented = true
                    } label: {
                        Label("Add New Device / Vehicle", systemImage: "plus.circle.fill")
                            .font(MargTypography.poppins(14, weight: .semibold))
                            .foregroundStyle(MargPalette.actionBlue)
                    }
                }

                // Navigation, Voice & Streaming
                Section("Navigation & Streaming") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Map Provider (Phone & TFT)")
                            .font(MargTypography.poppins(13, weight: .medium))
                        Picker("Map Provider", selection: $appearance.mapProvider) {
                            ForEach(MargMapProviderOption.allCases) { provider in
                                Text(provider.displayTitle).tag(provider)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                    Picker("Voice Guidance", selection: $dashboard.voiceMode) {
                        ForEach(VoiceGuidanceMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    Toggle("Continue Streaming When Screen Is Off", isOn: $dashboard.screenOffStreamingEnabled)
                    LabeledContent("Active Map Engine", value: appearance.mapProvider.displayTitle)
                }

                // Direct BLE TPMS Sensors (Learn Mode — iOS sandboxing blocks reading Bosch app)
                Section("Bosch / BLE TPMS Sensors") {
                    Text("iOS does not allow reading data from the Bosch app. Saarathi reads live tire pressure directly from your bike's BLE TPMS valve broadcasts.")
                        .font(MargTypography.poppins(11, weight: .regular))
                        .foregroundStyle(.secondary)

                    HStack {
                        Label("Front Tire", systemImage: "gauge.with.dots.needle.33percent")
                            .font(MargTypography.poppins(13, weight: .semibold))
                        Spacer()
                        Text(tpmsProvider.frontReading.map { String(format: "%.1f PSI • %d°C", $0.pressurePSI, Int($0.temperatureC.rounded())) } ?? "Waiting BLE...")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Label("Rear Tire", systemImage: "gauge.with.dots.needle.67percent")
                            .font(MargTypography.poppins(13, weight: .semibold))
                        Spacer()
                        Text(tpmsProvider.rearReading.map { String(format: "%.1f PSI • %d°C", $0.pressurePSI, Int($0.temperatureC.rounded())) } ?? "Waiting BLE...")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }

                    if !tpmsProvider.discoveredCandidates.isEmpty {
                        ForEach(tpmsProvider.discoveredCandidates, id: \.sensorHexID) { cand in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("BLE \(cand.sensorHexID)")
                                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                                    Text(String(format: "%.1f PSI • %d°C • RSSI %d", cand.pressurePSI, Int(cand.temperatureC.rounded()), cand.rssi))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Front") {
                                    container.pairTPMSSensor(hexID: cand.sensorHexID, to: .front)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.mini)
                                Button("Rear") {
                                    container.pairTPMSSensor(hexID: cand.sensorHexID, to: .rear)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }
                    }

                    Button {
                        container.tpmsProvider.clearRawFrames()
                        container.tpmsProvider.startPassiveScanning()
                        container.diagnosticsLog.record(category: "TPMS", message: "Restarted passive BLE 0xFF/0x16 TPMS scan.")
                    } label: {
                        Label("Scan for BLE TPMS Sensors", systemImage: "dot.radiowaves.left.and.right")
                            .font(MargTypography.poppins(13, weight: .semibold))
                            .foregroundStyle(MargPalette.actionBlue)
                    }

                    // Manual Tag ID Entry (Front & Rear)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Manual BLE Tag ID Pairing")
                            .font(MargTypography.poppins(12, weight: .bold))
                        HStack(spacing: 8) {
                            TextField("Front Tag ID (e.g. A4F91C22)", text: $frontTagInput)
                                .textInputAutocapitalization(.characters)
                                .autocorrectionDisabled()
                                .font(.system(size: 12, design: .monospaced))
                            Button("Save") {
                                container.pairTPMSSensor(hexID: frontTagInput, to: .front)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                            .disabled(frontTagInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        HStack(spacing: 8) {
                            TextField("Rear Tag ID (e.g. B7D20E41)", text: $rearTagInput)
                                .textInputAutocapitalization(.characters)
                                .autocorrectionDisabled()
                                .font(.system(size: 12, design: .monospaced))
                            Button("Save") {
                                container.pairTPMSSensor(hexID: rearTagInput, to: .rear)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                            .disabled(rearTagInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(.vertical, 4)

                    // Raw BLE Hex Inspector (0xFF Manufacturer Data & 0x16 Service Data)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Raw BLE Hex Inspector (0xFF / 0x16)")
                                .font(MargTypography.poppins(12, weight: .bold))
                            Spacer()
                            Text("\(tpmsProvider.rawFrames.count) seen")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        if tpmsProvider.rawFrames.isEmpty {
                            Text("Stand near the bike and spin the wheel or release ~1 PSI to capture raw Bosch BLE packets.")
                                .font(MargTypography.poppins(11))
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(tpmsProvider.rawFrames) { frame in
                                let isMatch = frame.matchesTagID(tpmsProvider.pairedFrontTagID) || frame.matchesTagID(tpmsProvider.pairedRearTagID)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text(frame.localName)
                                            .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                                            .lineLimit(1)
                                        if isMatch {
                                            Text("TAG MATCH")
                                                .font(.system(size: 9, weight: .heavy))
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(MargPalette.streamingGreen, in: Capsule())
                                                .foregroundStyle(.black)
                                        }
                                        Spacer()
                                        Text("\(frame.rssi) dBm")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    if !frame.manufacturerHex.isEmpty {
                                        Text("0xFF: \(frame.manufacturerHex)")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(MargPalette.actionBlue)
                                            .textSelection(.enabled)
                                    }
                                    if !frame.serviceDataHex.isEmpty {
                                        Text("0x16: \(frame.serviceDataHex)")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(.orange)
                                            .textSelection(.enabled)
                                    }
                                    HStack {
                                        Spacer()
                                        Button(copiedFrameID == frame.id ? "Copied ✓" : "Copy Hex") {
                                            let summary = "\(frame.localName) | RSSI \(frame.rssi) | 0xFF: \(frame.manufacturerHex) | 0x16: \(frame.serviceDataHex)"
                                            UIPasteboard.general.string = summary
                                            copiedFrameID = frame.id
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                    }
                                }
                                .padding(8)
                                .background(
                                    (isMatch ? MargPalette.streamingGreen.opacity(0.14) : Color.secondary.opacity(0.10)),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                )
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .onAppear {
                    if frontTagInput.isEmpty {
                        frontTagInput = tpmsProvider.pairedFrontTagID ?? vehicleStore.activeVehicle?.frontTPMSSensorHexID ?? ""
                    }
                    if rearTagInput.isEmpty {
                        rearTagInput = tpmsProvider.pairedRearTagID ?? vehicleStore.activeVehicle?.rearTPMSSensorHexID ?? ""
                    }
                }

                // Hardware Safety Summary
                Section("Sensors & Safety Guardrails") {
                    LabeledContent("OBD-II CAN Firewall", value: "Read-Only Active")
                    LabeledContent("TPMS Recommended", value: "32 PSI (±2 Orange / ±4 Red)")
                    LabeledContent("5-Way Handlebar", value: "Up Answer • Down End • L/R Track")
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $isAddVehiclePresented) {
                NavigationStack {
                    Form {
                        Section("Confirm Tripper Dash Device") {
                            TextField("Motorcycle Name (e.g. Himalayan 450)", text: $newVehicleName)
                            TextField("Confirmed SSID (e.g. RE_MCM5_260225)", text: $newVehicleSSID)
                                .textInputAutocapitalization(.characters)
                                .autocorrectionDisabled()
                            Stepper("Recommended Tire PSI: \(Int(newVehiclePSI)) PSI", value: $newVehiclePSI, in: 26...42, step: 1)
                        }
                        Section {
                            Text("Once saved, tapping Connect on the Home screen will directly connect to this confirmed RE_* Tripper Dash.")
                                .font(MargTypography.poppins(12))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .navigationTitle("Add Vehicle / Device")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { isAddVehiclePresented = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Confirm & Save") {
                                vehicleStore.addOrConfirmVehicle(
                                    name: newVehicleName.isEmpty ? "Royal Enfield" : newVehicleName,
                                    ssid: newVehicleSSID,
                                    recommendedPSI: newVehiclePSI
                                )
                                newVehicleName = ""
                                newVehicleSSID = "RE_MCM5_"
                                newVehiclePSI = 32.0
                                isAddVehiclePresented = false
                            }
                            .disabled(newVehicleSSID.trimmingCharacters(in: .whitespacesAndNewlines).count < 4)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - 2. Diagnostics View

public struct DiagnosticsView: View {
    public let container: AppContainer
    @ObservedObject private var dashboard: MargDashboardState
    @ObservedObject private var logStore: MargDiagnosticsLogStore
    @Environment(\.dismiss) private var dismiss

    public init(container: AppContainer) {
        self.container = container
        self.dashboard = container.dashboard
        self.logStore = container.diagnosticsLog
    }

    public var body: some View {
        NavigationStack {
            List {
                Section("H.264 RTP Stream & Link Health") {
                    LabeledContent("State", value: dashboard.connectionPhase.title)
                    LabeledContent("Stream Resolution", value: "526×300 (4\" Circular TFT)")
                    LabeledContent("Frame Rate", value: String(format: "%.1f FPS", dashboard.streamFPS))
                    LabeledContent("Bitrate", value: "\(dashboard.streamBitrateKbps) kbps")
                    LabeledContent("UDP :2002 RX Packets", value: "\(dashboard.udpRxPackets)")
                    LabeledContent("Latency", value: "\(dashboard.latencyMs) ms")
                    LabeledContent("GPS Health", value: dashboard.gpsAccuracyMeters.map { String(format: "±%.0f m Lock", $0) } ?? "Acquiring")
                }

                Section("Inbound Tripper Dash Telemetry") {
                    LabeledContent("Speed / RPM", value: "\(Int(dashboard.bikeSpeedKmh.rounded())) km/h • \(dashboard.bikeRPM) RPM")
                    LabeledContent("Gear / Fuel", value: "G\(dashboard.bikeGear) • \(dashboard.bikeFuelPercent)%")
                    LabeledContent("Battery / Odometer", value: String(format: "%.1f V • %.0f km", dashboard.bikeBatteryVolts, dashboard.bikeOdometerKm))
                    LabeledContent("Last 5-Way Joystick", value: dashboard.lastJoystickLabel)
                }

                Section("Sanitized Live Logs") {
                    if logStore.entries.isEmpty {
                        Text("No diagnostic logs yet.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(logStore.entries) { entry in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(entry.category)
                                        .font(MargTypography.poppins(11, weight: .bold))
                                        .foregroundStyle(MargPalette.actionBlue)
                                    Spacer()
                                    Text(entry.timestamp.formatted(date: .omitted, time: .standard))
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                Text(entry.message)
                                    .font(.system(size: 12, design: .monospaced))
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .navigationTitle("Diagnostics")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Clear") { logStore.clear() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

// MARK: - 3. Connection Details & Troubleshooting Sheet

public struct ConnectionDetailsSheet: View {
    public let container: AppContainer
    @ObservedObject private var vehicleStore: MargVehicleStore
    @ObservedObject private var dashboard: MargDashboardState
    @Environment(\.dismiss) private var dismiss

    public init(container: AppContainer) {
        self.container = container
        self.vehicleStore = container.vehicleStore
        self.dashboard = container.dashboard
    }

    public var body: some View {
        NavigationStack {
            List {
                Section("Active Vehicle Endpoint") {
                    LabeledContent("Vehicle", value: vehicleStore.activeVehicle?.name ?? "None")
                    LabeledContent("Confirmed SSID", value: vehicleStore.activeVehicle?.confirmedSSID ?? "Unpaired")
                    LabeledContent("Dash IP / Control", value: "192.168.1.1 (UDP :2000 / :2002)")
                    LabeledContent("H.264 RTP Stream", value: "192.168.1.1:5000 (PT 96)")
                    LabeledContent("Current Status", value: dashboard.connectionPhase.title)
                }

                Section("Troubleshooting Checklist") {
                    Label("Turn ignition ON and wait ~25 seconds for the Tripper Dash K1G daemon to finish booting.", systemImage: "1.circle.fill")
                    Label("On free sideloaded builds, join your bike's RE_MCM5_* Wi-Fi (password 12345678) in iOS Settings → Wi-Fi, then tap Connect.", systemImage: "2.circle.fill")
                    Label("Ensure Local Network permission is enabled for Saarathi in iOS Settings.", systemImage: "3.circle.fill")
                    Label("Use BLE 4.0/5.0 for OBD-II and Bosch TPMS so iPhone Wi-Fi stays dedicated to the Tripper Dash.", systemImage: "4.circle.fill")
                }
                .font(MargTypography.poppins(13))
            }
            .navigationTitle("Connection Details")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
