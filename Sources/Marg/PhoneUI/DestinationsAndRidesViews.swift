//
//  DestinationsAndRidesViews.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  - DestinationsView (Quick Home/Work/Favourite Presets + Google Maps Import + Saved Pins)
//  - RidesView (Summary Totals + Export All CSV + Per-Ride GPX Export & Delete)
//  - IdleWallpaperSheet (Adjustable Upper-Dome 526x300 Zoom / X-Y Pan / Dim Editor)
//

import PhotosUI
import SwiftUI
import UIKit

// MARK: - 1. Destinations View

public struct DestinationsView: View {
    public let container: AppContainer
    @ObservedObject private var destinationStore: MargDestinationStore
    @ObservedObject private var dashboard: MargDashboardState
    @Environment(\.dismiss) private var dismiss

    @State private var sharedURLText: String = ""
    @State private var customName: String = ""
    @State private var customLatText: String = ""
    @State private var customLonText: String = ""
    @State private var selectedPreset: MargDestinationPreset = .other

    public init(container: AppContainer) {
        self.container = container
        self.destinationStore = container.destinationStore
        self.dashboard = container.dashboard
    }

    public var body: some View {
        NavigationStack {
            List {
                // Quick Default Locations: Home, Work, Favourite
                Section("Quick Locations (Home • Work • Favourite)") {
                    HStack(spacing: 10) {
                        quickPresetCard(.home, tint: MargPalette.streamingGreen)
                        quickPresetCard(.work, tint: MargPalette.actionBlue)
                        quickPresetCard(.favourite, tint: MargPalette.warningOrange)
                    }
                    .padding(.vertical, 4)
                }

                Section("Share from Google Maps") {
                    TextField("Paste Google Maps link (e.g. @18.7186,73.3849)", text: $sharedURLText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(MargTypography.poppins(13))

                    Button {
                        if let imported = destinationStore.importFromSharedURL(sharedURLText) {
                            sharedURLText = ""
                            container.diagnosticsLog.record(category: "Destinations", message: "Imported '\(imported.name)' from Google Maps link.")
                        }
                    } label: {
                        Label("Import & Build OSRM Route", systemImage: "square.and.arrow.down.fill")
                            .font(MargTypography.poppins(13, weight: .semibold))
                    }
                    .disabled(sharedURLText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if let notice = destinationStore.lastImportNotice {
                        Text(notice)
                            .font(MargTypography.poppins(12))
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Saved Destinations") {
                    ForEach(destinationStore.saved) { dest in
                        HStack(spacing: 10) {
                            Image(systemName: dest.preset.sfSymbol)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(presetColor(dest.preset))
                                .frame(width: 26)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(dest.name)
                                    .font(MargTypography.poppins(14, weight: .bold))
                                Text(dest.subtitle.isEmpty ? MargSanitizedLogger.redactCoordinate(lat: dest.coordinate.latitude, lon: dest.coordinate.longitude) : dest.subtitle)
                                    .font(MargTypography.poppins(12))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Route") {
                                startRoute(to: dest)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(MargPalette.streamingGreen)
                            .foregroundStyle(.black)
                        }
                    }
                    .onDelete { offsets in
                        for idx in offsets {
                            destinationStore.removeDestination(destinationStore.saved[idx].id)
                        }
                    }
                }

                Section("Save / Assign New Pin") {
                    Picker("Slot", selection: $selectedPreset) {
                        ForEach(MargDestinationPreset.allCases) { preset in
                            Text(preset.rawValue).tag(preset)
                        }
                    }
                    .pickerStyle(.segmented)

                    TextField("Destination Name (e.g. Home, Office)", text: $customName)
                        .font(MargTypography.poppins(13))
                    HStack {
                        TextField("Latitude", text: $customLatText)
                            .keyboardType(.decimalPad)
                        TextField("Longitude", text: $customLonText)
                            .keyboardType(.decimalPad)
                    }
                    .font(MargTypography.poppins(13))
                    Button("Save \(selectedPreset.rawValue) Pin") {
                        if let lat = Double(customLatText), let lon = Double(customLonText) {
                            let label = customName.trimmingCharacters(in: .whitespacesAndNewlines)
                            destinationStore.addDestination(
                                name: label.isEmpty ? selectedPreset.rawValue : label,
                                subtitle: selectedPreset == .other ? "Saved Pin" : selectedPreset.rawValue,
                                latitude: lat,
                                longitude: lon,
                                preset: selectedPreset
                            )
                            customName = ""
                            customLatText = ""
                            customLonText = ""
                        }
                    }
                    .disabled(Double(customLatText) == nil || Double(customLonText) == nil)
                }
            }
            .navigationTitle("Destinations")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private func quickPresetCard(_ preset: MargDestinationPreset, tint: Color) -> some View {
        let existing = destinationStore.destination(for: preset)
        Button {
            if let existing {
                startRoute(to: existing)
            } else {
                selectedPreset = preset
                customName = preset.rawValue
            }
        } label: {
            VStack(spacing: 4) {
                Image(systemName: preset.sfSymbol)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(tint)
                Text(preset.rawValue)
                    .font(MargTypography.poppins(12, weight: .bold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(existing != nil ? "1-Tap Go" : "+ Set Pin")
                    .font(MargTypography.poppins(10, weight: .semibold))
                    .foregroundStyle(existing != nil ? tint : .secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .padding(.horizontal, 6)
            .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(tint.opacity(0.4), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func startRoute(to dest: MargSavedDestination) {
        container.navigationCoordinator.startNavigation(to: dest)
        container.diagnosticsLog.record(category: "Nav", message: "Started route to '\(dest.name)'.")
        dismiss()
    }

    private func presetColor(_ preset: MargDestinationPreset) -> Color {
        switch preset {
        case .home: return MargPalette.streamingGreen
        case .work: return MargPalette.actionBlue
        case .favourite: return MargPalette.warningOrange
        case .other: return .secondary
        }
    }
}

// MARK: - 2. Rides View (Totals + Export CSV/GPX & Delete Management)

public struct RidesView: View {
    public let container: AppContainer
    @ObservedObject private var rideStore: MargRideHistoryStore
    @Environment(\.dismiss) private var dismiss

    public init(container: AppContainer) {
        self.container = container
        self.rideStore = container.rideStore
    }

    public var body: some View {
        NavigationStack {
            List {
                Section("Ride Summary") {
                    HStack(spacing: 12) {
                        summaryMetric(title: "Total Dist", value: String(format: "%.1f km", rideStore.totalDistanceKm), tint: MargPalette.streamingGreen)
                        summaryMetric(title: "Rides", value: "\(rideStore.rideCount)", tint: .primary)
                        summaryMetric(title: "Recorded", value: formatDuration(rideStore.totalRecordedSeconds), tint: MargPalette.actionBlue)
                    }
                    .padding(.vertical, 4)

                    if let csvURL = rideStore.exportAllRidesAsCSV() {
                        ShareLink(item: csvURL) {
                            Label("Export All Rides (CSV)", systemImage: "square.and.arrow.up")
                                .font(MargTypography.poppins(13, weight: .semibold))
                                .foregroundStyle(MargPalette.actionBlue)
                        }
                    }
                }

                Section("Manage Rides (Export GPX • Delete)") {
                    if rideStore.rides.isEmpty {
                        Text("No recorded rides yet.")
                            .font(MargTypography.poppins(13))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(rideStore.rides) { ride in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Text(ride.title)
                                                .font(MargTypography.poppins(14, weight: .bold))
                                            if ride.isActiveRide {
                                                Text("LIVE")
                                                    .font(MargTypography.poppins(10, weight: .bold))
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(MargPalette.streamingGreen.opacity(0.22), in: Capsule())
                                                    .foregroundStyle(MargPalette.streamingGreen)
                                            }
                                        }
                                        Text(
                                            String(
                                                format: "%.1f km • %@ • Avg %.0f • Max %.0f km/h",
                                                ride.distanceKm,
                                                formatDuration(ride.durationSeconds),
                                                ride.averageSpeedKmh,
                                                ride.maxSpeedKmh
                                            )
                                        )
                                        .font(MargTypography.poppins(12))
                                        .foregroundStyle(.secondary)
                                    }

                                    Spacer()

                                    RideTrackThumbnail(
                                        points: ride.trackPoints,
                                        strokeColor: ride.isActiveRide ? MargPalette.streamingGreen : MargPalette.actionBlue
                                    )
                                    .frame(width: 56, height: 40)
                                }

                                HStack(spacing: 10) {
                                    Spacer()
                                    if let gpxURL = rideStore.exportRideAsGPX(ride) {
                                        ShareLink(item: gpxURL) {
                                            Label("Export GPX", systemImage: "square.and.arrow.up")
                                                .font(MargTypography.poppins(11, weight: .bold))
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 5)
                                                .background(MargPalette.actionBlue.opacity(0.16), in: Capsule())
                                                .foregroundStyle(MargPalette.actionBlue)
                                        }
                                        .buttonStyle(.plain)
                                    }

                                    Button(role: .destructive) {
                                        rideStore.removeRide(ride.id)
                                        container.diagnosticsLog.record(category: "Rides", message: "Deleted ride '\(ride.title)'.")
                                    } label: {
                                        Label("Delete", systemImage: "trash.fill")
                                            .font(MargTypography.poppins(11, weight: .bold))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(MargPalette.criticalRed.opacity(0.16), in: Capsule())
                                            .foregroundStyle(MargPalette.criticalRed)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .onDelete { offsets in
                            for idx in offsets {
                                rideStore.removeRide(rideStore.rides[idx].id)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Rides")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func summaryMetric(title: String, value: String, tint: Color) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(MargTypography.poppins(16, weight: .extrabold))
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(title)
                .font(MargTypography.poppins(11))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let totalMins = max(1, Int((seconds / 60.0).rounded()))
        let h = totalMins / 60
        let m = totalMins % 60
        return h > 0 ? "\(h)h \(m)m" : "\(m)m"
    }
}

private struct RideTrackThumbnail: View {
    let points: [MargCoordinate]
    let strokeColor: Color

    var body: some View {
        Canvas { ctx, size in
            guard points.count >= 2 else { return }
            let lats = points.map(\.latitude)
            let lons = points.map(\.longitude)
            guard let minLat = lats.min(), let maxLat = lats.max(),
                  let minLon = lons.min(), let maxLon = lons.max() else { return }
            let latSpan = max(0.0001, maxLat - minLat)
            let lonSpan = max(0.0001, maxLon - minLon)
            let pad: CGFloat = 5

            var path = Path()
            for (idx, pt) in points.enumerated() {
                let x = pad + CGFloat((pt.longitude - minLon) / lonSpan) * (size.width - pad * 2)
                let y = size.height - pad - CGFloat((pt.latitude - minLat) / latSpan) * (size.height - pad * 2)
                if idx == 0 {
                    path.move(to: CGPoint(x: x, y: y))
                } else {
                    path.addLine(to: CGPoint(x: x, y: y))
                }
            }
            ctx.stroke(path, with: .color(strokeColor), style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
        }
    }
}

// MARK: - 3. Adjustable Idle Dash Wallpapers Sheet (Upper Dome 526x300 + Golden Line)

public struct IdleWallpaperSheet: View {
    public let container: AppContainer
    @ObservedObject private var wallpaperStore: MargIdleWallpaperStore
    @Environment(\.dismiss) private var dismiss

    @State private var selectedPhotoItem: PhotosPickerItem?

    public init(container: AppContainer) {
        self.container = container
        self.wallpaperStore = container.wallpaperStore
    }

    public var body: some View {
        NavigationStack {
            List {
                Section("Upper-Dome Dash Framing Preview") {
                    HStack {
                        Spacer()
                        VStack(spacing: 0) {
                            ZStack {
                                if wallpaperStore.mode == .customPhoto,
                                   let data = wallpaperStore.customPhotoData,
                                   let uiImage = UIImage(data: data) {
                                    Image(uiImage: uiImage)
                                        .resizable()
                                        .scaledToFill()
                                        .scaleEffect(wallpaperStore.zoom)
                                        .offset(
                                            x: CGFloat(wallpaperStore.offsetX * 65.0),
                                            y: CGFloat(wallpaperStore.offsetY * 45.0)
                                        )
                                } else {
                                    LinearGradient(
                                        colors: [Color(red: 0.05, green: 0.20, blue: 0.36), Color.black],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                }
                                Color.black.opacity(wallpaperStore.dimOpacity)
                                VStack(spacing: 2) {
                                    Text(Date().formatted(date: .omitted, time: .shortened))
                                        .font(MargTypography.poppins(24, weight: .extrabold))
                                        .foregroundStyle(.white)
                                    Text("SAARATHI READY")
                                        .font(MargTypography.poppins(9, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.85))
                                }
                            }
                            .frame(width: 190, height: 114)
                            .clipped()

                            // OEM Golden Line Cutoff Preview
                            VStack(spacing: 6) {
                                Text("OEM GOLDEN LINE")
                                    .font(MargTypography.poppins(8, weight: .bold))
                                    .foregroundStyle(.black)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 3)
                                    .background(Color(red: 0.79, green: 0.70, blue: 0.45))
                                Text("Speed • Gear • Fuel")
                                    .font(MargTypography.poppins(9))
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                            .frame(width: 190, height: 76)
                            .background(Color.black)
                        }
                        .frame(width: 190, height: 190)
                        .clipShape(Circle())
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.35), lineWidth: 3))
                        Spacer()
                    }
                    .padding(.vertical, 8)
                }

                Section("Photo & Framing Adjustments") {
                    Picker("Mode", selection: $wallpaperStore.mode) {
                        ForEach(IdleWallpaperMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }

                    PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                        Label("Choose Photo for Tripper Dash", systemImage: "photo.on.rectangle.angled")
                            .font(MargTypography.poppins(13, weight: .semibold))
                    }
                    .onChange(of: selectedPhotoItem) { _, newItem in
                        guard let newItem else { return }
                        Task {
                            if let data = try? await newItem.loadTransferable(type: Data.self) {
                                await MainActor.run {
                                    wallpaperStore.customPhotoData = data
                                    wallpaperStore.mode = .customPhoto
                                    container.pushTFTSnapshot()
                                }
                            }
                        }
                    }

                    sliderRow(title: "Zoom", valueText: "\(Int((wallpaperStore.zoom * 100).rounded()))%", value: $wallpaperStore.zoom, range: 1.0...2.5)
                    sliderRow(title: "Horizontal (X)", valueText: "\(Int((wallpaperStore.offsetX * 100).rounded()))%", value: $wallpaperStore.offsetX, range: -1.0...1.0)
                    sliderRow(title: "Vertical (Y)", valueText: "\(Int((wallpaperStore.offsetY * 100).rounded()))%", value: $wallpaperStore.offsetY, range: -1.0...1.0)
                    sliderRow(title: "Clock Contrast Dim", valueText: "\(Int((wallpaperStore.dimOpacity * 100).rounded()))%", value: $wallpaperStore.dimOpacity, range: 0.0...0.75)

                    Button("Reset Framing") {
                        wallpaperStore.resetFraming()
                        container.pushTFTSnapshot()
                    }
                    .font(MargTypography.poppins(13, weight: .semibold))
                    .foregroundStyle(MargPalette.actionBlue)
                }
            }
            .navigationTitle("Idle Dash Wallpapers")
            .onChange(of: wallpaperStore.zoom) { _, _ in container.pushTFTSnapshot() }
            .onChange(of: wallpaperStore.offsetX) { _, _ in container.pushTFTSnapshot() }
            .onChange(of: wallpaperStore.offsetY) { _, _ in container.pushTFTSnapshot() }
            .onChange(of: wallpaperStore.dimOpacity) { _, _ in container.pushTFTSnapshot() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func sliderRow(title: String, valueText: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(MargTypography.poppins(13, weight: .medium))
                Spacer()
                Text(valueText)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
                .tint(MargPalette.actionBlue)
        }
    }
}
