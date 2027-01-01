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
    @State private var bleSearchFilter: String = ""
    @State private var bleMinRSSI: Double = -85.0
    @State private var bleTPMSOnly: Bool = true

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
                // Handlebar Controls Guide & Interactive Tour
                Section("Guide & Reference") {
                    NavigationLink {
                        ControlsGuideView(mode: .helpPage)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "gamecontroller.fill")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(MargPalette.actionBlue)
                                .frame(width: 30, height: 30)
                                .background(Circle().fill(MargPalette.actionBlue.opacity(0.14)))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Controls & Help")
                                    .font(MargTypography.poppins(14, weight: .bold))
                                Text("5-way joystick animations & screen cheat sheet")
                                    .font(MargTypography.poppins(11.5))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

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
                        Text("Routing Engine (Phone & TFT)")
                            .font(MargTypography.poppins(13, weight: .medium))
                        Picker("Routing Engine", selection: $appearance.mapProvider) {
                            ForEach(MargMapProviderOption.allCases) { provider in
                                Text(provider.displayTitle).tag(provider)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Picker("TFT Dash Basemap", selection: $appearance.dashBasemap) {
                            ForEach(DashBasemapKind.allCases) { kind in
                                Text(kind.displayTitle).tag(kind)
                            }
                        }
                        Text(
                            appearance.dashBasemap.isMapKit
                                ? "Apple MapKit renders via iOS GPU and pauses when the phone locks; use CARTO or OpenStreetMap for locked-screen riding."
                                : "CARTO & OpenStreetMap (tile.openstreetmap.org) load automatically over mobile data via NWConnection while connected to offline RE_* Wi-Fi."
                        )
                        .font(MargTypography.poppins(10.5))
                        .foregroundStyle(.secondary)
                        if appearance.dashBasemap.cartoStyle != nil && MapTileConfig.cartoAPIKey == nil {
                            Text("Map key missing in this build — configure CARTO_API_KEY in CI or use OSM Standard / Apple MapKit.")
                                .font(MargTypography.poppins(10.5, weight: .semibold))
                                .foregroundStyle(.orange)
                        }
                    }

                    if appearance.dashBasemap.isMapKit {
                        Toggle("Show Bottom 'Apple Maps' Legal Notice", isOn: $appearance.showMapKitLegalNotice)
                    }

                    Picker("Voice Guidance", selection: $dashboard.voiceMode) {
                        ForEach(VoiceGuidanceMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    Toggle("Continue Streaming When Screen Is Off", isOn: $dashboard.screenOffStreamingEnabled)
                    LabeledContent("Active Routing Engine", value: appearance.mapProvider.displayTitle)
                    LabeledContent("Active TFT Basemap", value: appearance.dashBasemap.displayTitle)
                }

                // nRF-Style BLE TPMS Scanner & 1-Tap Front/Rear Tire Adder (Zero External Dependencies, Main-Queue Safe)
                Section("BLE TPMS Scanner (nRF Core • Bosch 0x02A6)") {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Direct BLE Valve Scanner")
                                .font(MargTypography.poppins(13, weight: .bold))
                            Text("Auto-identifies Robert Bosch GmbH (0x02A6 / 0xFDE9), SensAiry & BLE TPMS valves.")
                                .font(MargTypography.poppins(10.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            if tpmsProvider.isActivelyScanning {
                                tpmsProvider.stopScanning()
                            } else {
                                tpmsProvider.setInteractiveScannerOpen(true)
                            }
                        } label: {
                            Text(tpmsProvider.isActivelyScanning ? "SCANNING" : "PAUSED")
                                .font(.system(size: 10, weight: .heavy, design: .monospaced))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(
                                    (tpmsProvider.isActivelyScanning ? MargPalette.streamingGreen : Color.secondary).opacity(0.20),
                                    in: Capsule()
                                )
                                .foregroundStyle(tpmsProvider.isActivelyScanning ? MargPalette.streamingGreen : .secondary)
                        }
                        .buttonStyle(.plain)
                    }

                    // Paired Front & Rear Tire Slots
                    HStack(spacing: 10) {
                        pairedTireSlotCard(
                            title: "FRONT TIRE",
                            wheel: .front,
                            tagID: tpmsProvider.pairedFrontTagID,
                            reading: tpmsProvider.frontReading
                        )
                        pairedTireSlotCard(
                            title: "REAR TIRE",
                            wheel: .rear,
                            tagID: tpmsProvider.pairedRearTagID,
                            reading: tpmsProvider.rearReading
                        )
                    }
                    .padding(.vertical, 2)

                    // nRF Filter Bar: Search + TPMS Only Toggle + RSSI Proximity Slider
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TextField("Filter Tag ID, Bosch, 02A6, or hex...", text: $bleSearchFilter)
                                .textInputAutocapitalization(.characters)
                                .autocorrectionDisabled()
                                .font(.system(size: 12, design: .monospaced))
                            Button(bleTPMSOnly ? "TPMS Only" : "All BLE") {
                                bleTPMSOnly.toggle()
                            }
                            .font(MargTypography.poppins(10.5, weight: .bold))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(bleTPMSOnly ? MargPalette.actionBlue : Color.secondary.opacity(0.20), in: Capsule())
                            .foregroundStyle(bleTPMSOnly ? .white : .primary)
                            .buttonStyle(.plain)
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text("Proximity Filter (Near Valve)")
                                    .font(MargTypography.poppins(11, weight: .medium))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("≥ \(Int(bleMinRSSI)) dBm")
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .foregroundStyle(MargPalette.actionBlue)
                            }
                            Slider(value: $bleMinRSSI, in: -98...(-45), step: 1)
                                .tint(MargPalette.actionBlue)
                        }
                    }
                    .padding(.vertical, 4)

                    // Live Discovered BLE Devices List with 1-Tap +Front / +Rear Assignment
                    let filteredFrames = tpmsProvider.rawFrames.filter { frame in
                        if bleTPMSOnly && frame.isConsumerNoise && !frame.matchesTagID(tpmsProvider.pairedFrontTagID) && !frame.matchesTagID(tpmsProvider.pairedRearTagID) {
                            return false
                        }
                        if bleTPMSOnly && !frame.isLikelyTPMS && !frame.matchesTagID(tpmsProvider.pairedFrontTagID) && !frame.matchesTagID(tpmsProvider.pairedRearTagID) && bleSearchFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            // When TPMS Only is active, hide generic non-TPMS devices unless matched or searched
                            return false
                        }
                        if Double(frame.rssi) < bleMinRSSI { return false }
                        return frame.matchesSearchQuery(bleSearchFilter)
                    }

                    HStack {
                        Text("Discovered BLE Devices (\(filteredFrames.count) / \(tpmsProvider.rawFrames.count))")
                            .font(MargTypography.poppins(11.5, weight: .bold))
                        Spacer()
                        Button("Clear List") {
                            tpmsProvider.clearRawFrames()
                        }
                        .font(MargTypography.poppins(11, weight: .semibold))
                        .foregroundStyle(MargPalette.actionBlue)
                        .buttonStyle(.plain)
                    }

                    if filteredFrames.isEmpty {
                        Text(bleTPMSOnly
                             ? "No TPMS broadcasts above \(Int(bleMinRSSI)) dBm yet. Spin the wheel / release ~1 PSI, or tap 'TPMS Only' to switch to 'All BLE'."
                             : "No BLE devices match current RSSI / search filter.")
                            .font(MargTypography.poppins(11))
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 4)
                    } else {
                        ForEach(filteredFrames) { frame in
                            let isFront = frame.matchesTagID(tpmsProvider.pairedFrontTagID)
                            let isRear = frame.matchesTagID(tpmsProvider.pairedRearTagID)
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 6) {
                                    Text(frame.localName)
                                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                                        .lineLimit(1)
                                    if isFront {
                                        Text("FRONT")
                                            .font(.system(size: 9, weight: .heavy))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(MargPalette.streamingGreen, in: Capsule())
                                            .foregroundStyle(.black)
                                    } else if isRear {
                                        Text("REAR")
                                            .font(.system(size: 9, weight: .heavy))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(MargPalette.actionBlue, in: Capsule())
                                            .foregroundStyle(.white)
                                    }
                                    Spacer()
                                    Text("\(frame.rssi) dBm")
                                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                                        .foregroundStyle(frame.rssi >= -65 ? MargPalette.streamingGreen : .orange)
                                }

                                HStack {
                                    Text(frame.vendorLabel)
                                        .font(MargTypography.poppins(10, weight: .semibold))
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(MargPalette.actionBlue.opacity(0.15), in: Capsule())
                                        .foregroundStyle(MargPalette.actionBlue)
                                    Spacer()
                                    Text("Tag \(frame.suggestedTagID) • \(frame.isConnectable ? "GATT" : "0xFF")")
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }

                                if let psi = frame.decodedPSI {
                                    Text(String(format: "Decoded: %.1f PSI • %d°C", psi, Int((frame.decodedTempC ?? 30).rounded())))
                                        .font(MargTypography.poppins(11.5, weight: .bold))
                                        .foregroundStyle(MargPalette.streamingGreen)
                                }

                                if !frame.manufacturerHex.isEmpty {
                                    Text("0xFF: \(frame.manufacturerHex)")
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                                if !frame.serviceDataHex.isEmpty {
                                    Text("0x16: \(frame.serviceDataHex)")
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.orange)
                                        .textSelection(.enabled)
                                }

                                HStack(spacing: 8) {
                                    Button(isFront ? "✓ Front Tire" : "+ Front Tire") {
                                        frontTagInput = frame.suggestedTagID
                                        container.pairTPMSSensor(hexID: frame.suggestedTagID, to: .front)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(isFront ? MargPalette.streamingGreen : MargPalette.actionBlue)
                                    .foregroundStyle(isFront ? .black : .white)
                                    .controlSize(.mini)

                                    Button(isRear ? "✓ Rear Tire" : "+ Rear Tire") {
                                        rearTagInput = frame.suggestedTagID
                                        container.pairTPMSSensor(hexID: frame.suggestedTagID, to: .rear)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(isRear ? MargPalette.streamingGreen : Color.secondary.opacity(0.35))
                                    .foregroundStyle(isRear ? .black : .primary)
                                    .controlSize(.mini)

                                    Spacer()

                                    Button(copiedFrameID == frame.id ? "Copied ✓" : "Copy Hex") {
                                        let summary = "\(frame.localName) | \(frame.vendorLabel) | Tag \(frame.suggestedTagID) | RSSI \(frame.rssi) | 0xFF: \(frame.manufacturerHex) | 0x16: \(frame.serviceDataHex)"
                                        UIPasteboard.general.string = summary
                                        copiedFrameID = frame.id
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }
                            .padding(10)
                            .background(
                                ((isFront || isRear) ? MargPalette.streamingGreen.opacity(0.12) : Color.secondary.opacity(0.09)),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                        }
                    }

                    // Manual Tag ID Fallback Entry
                    DisclosureGroup("Manual BLE Tag ID Entry") {
                        VStack(alignment: .leading, spacing: 8) {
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
                        .padding(.top, 6)
                    }
                    .font(MargTypography.poppins(12, weight: .semibold))
                }
                .onAppear {
                    if frontTagInput.isEmpty {
                        frontTagInput = tpmsProvider.pairedFrontTagID ?? vehicleStore.activeVehicle?.frontTPMSSensorHexID ?? ""
                    }
                    if rearTagInput.isEmpty {
                        rearTagInput = tpmsProvider.pairedRearTagID ?? vehicleStore.activeVehicle?.rearTPMSSensorHexID ?? ""
                    }
                    tpmsProvider.setInteractiveScannerOpen(true)
                }
                .onDisappear {
                    tpmsProvider.setInteractiveScannerOpen(false)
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

    @ViewBuilder
    private func pairedTireSlotCard(
        title: String,
        wheel: TireWheel,
        tagID: String?,
        reading: TPMSReading?
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                Spacer()
                if tagID != nil {
                    Button {
                        if wheel == .front { frontTagInput = "" } else { rearTagInput = "" }
                        container.unpairTPMSSensor(wheel: wheel)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            Text(tagID ?? "Not Paired")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(tagID != nil ? MargPalette.streamingGreen : .secondary)
                .lineLimit(1)
            Text(
                reading.map { String(format: "%.1f PSI • %d°C", $0.pressurePSI, Int($0.temperatureC.rounded())) }
                    ?? (tagID != nil ? "Waiting BLE..." : "Tap + below")
            )
            .font(.system(size: 11.5, weight: .bold, design: .monospaced))
            .foregroundStyle(.primary)
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(
            (tagID != nil ? MargPalette.streamingGreen.opacity(0.11) : Color.secondary.opacity(0.10)),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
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

                Section("Ride Logs (Documents/RideLogs)") {
                    NavigationLink {
                        RideLogsListView()
                    } label: {
                        HStack {
                            Label("Saved Ride Audit Logs", systemImage: "doc.text.magnifyingglass")
                                .font(MargTypography.poppins(14, weight: .semibold))
                            Spacer()
                            if DashAuditLogger.shared.isPausedLowStorage {
                                Text("LOW DISK")
                                    .font(.system(size: 10, weight: .heavy, design: .monospaced))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(MargPalette.criticalRed, in: Capsule())
                            }
                        }
                    }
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

// MARK: - 4. Saved Ride Logs Browser (Share / Export + Manual User-Confirmed Delete Only)

public struct RideLogsListView: View {
    @State private var logs: [RideLogFile] = []
    @State private var pendingDeleteLog: RideLogFile?

    public init() {}

    public var body: some View {
        List {
            if DashAuditLogger.shared.isPausedLowStorage {
                Section {
                    Label(
                        "Ride logging paused: free storage is below 200 MB. Free space on iPhone to resume writing.",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(MargTypography.poppins(12.5, weight: .semibold))
                    .foregroundStyle(MargPalette.criticalRed)
                }
            }

            Section("Saved Ride Logs (Non-Overwriting)") {
                if logs.isEmpty {
                    Text("No saved ride logs yet.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(logs) { item in
                        let isActive = (item.name == DashAuditLogger.shared.activeLogName)
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(item.name)
                                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                        .lineLimit(1)
                                    if isActive {
                                        Text("ACTIVE")
                                            .font(.system(size: 9, weight: .heavy, design: .monospaced))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(MargPalette.streamingGreen, in: Capsule())
                                    }
                                }
                                Text("\(item.modifiedAt.formatted(date: .abbreviated, time: .shortened)) • \(ByteCountFormatter.string(fromByteCount: item.byteSize, countStyle: .file))")
                                    .font(MargTypography.poppins(11))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if let shareURL = DashAuditLogger.shared.makeShareSnapshotURL(for: item.url) {
                                ShareLink(item: shareURL) {
                                    Image(systemName: "square.and.arrow.up")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(MargPalette.actionBlue)
                                }
                                .buttonStyle(.plain)
                            }
                            if !isActive {
                                Button(role: .destructive) {
                                    pendingDeleteLog = item
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(MargPalette.criticalRed)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .navigationTitle("Ride Logs")
        .onAppear { reloadLogs() }
        .refreshable { reloadLogs() }
        .alert("Delete Ride Log?", isPresented: Binding(
            get: { pendingDeleteLog != nil },
            set: { if !$0 { pendingDeleteLog = nil } }
        )) {
            Button("Delete", role: .destructive) {
                if let target = pendingDeleteLog {
                    _ = DashAuditLogger.shared.deleteRideLog(at: target.url)
                    pendingDeleteLog = nil
                    reloadLogs()
                }
            }
            Button("Cancel", role: .cancel) { pendingDeleteLog = nil }
        } message: {
            Text(pendingDeleteLog?.name ?? "")
        }
    }

    private func reloadLogs() {
        DashAuditLogger.shared.flush()
        logs = DashAuditLogger.shared.listRideLogs()
    }
}
