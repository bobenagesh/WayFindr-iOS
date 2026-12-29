//
//  DestinationsAndRidesViews.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 2:
//  - DestinationsView (Saved Destinations + Google Maps Share URL Import + OSRM Route Launch)
//  - RidesView (Total Distance, Ride Count, Recorded Time + 3 Latest Rides w/ Vector Route Track)
//  - IdleWallpaperSheet (Circular Idle Dash Wallpaper Picker)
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

    public init(container: AppContainer) {
        self.container = container
        self.destinationStore = container.destinationStore
        self.dashboard = container.dashboard
    }

    public var body: some View {
        NavigationStack {
            List {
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
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(dest.name)
                                    .font(MargTypography.poppins(14, weight: .bold))
                                Text(dest.subtitle.isEmpty ? MargSanitizedLogger.redactCoordinate(lat: dest.coordinate.latitude, lon: dest.coordinate.longitude) : dest.subtitle)
                                    .font(MargTypography.poppins(12))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Route") {
                                dashboard.activeDestinationName = dest.name
                                dashboard.isNavigating = true
                                container.diagnosticsLog.record(category: "Nav", message: "Started OSRM route to saved destination '\(dest.name)'.")
                                dismiss()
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

                Section("Save New Pin") {
                    TextField("Destination Name", text: $customName)
                        .font(MargTypography.poppins(13))
                    HStack {
                        TextField("Latitude", text: $customLatText)
                            .keyboardType(.decimalPad)
                        TextField("Longitude", text: $customLonText)
                            .keyboardType(.decimalPad)
                    }
                    .font(MargTypography.poppins(13))
                    Button("Save Destination") {
                        if let lat = Double(customLatText), let lon = Double(customLonText), !customName.isEmpty {
                            destinationStore.addDestination(name: customName, subtitle: "Saved Pin", latitude: lat, longitude: lon)
                            customName = ""
                            customLatText = ""
                            customLonText = ""
                        }
                    }
                    .disabled(customName.isEmpty || Double(customLatText) == nil || Double(customLonText) == nil)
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
}

// MARK: - 2. Rides View (Totals + 3 Latest Rides with Route Track)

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
                }

                Section("3 Latest Rides (Current & Previous)") {
                    ForEach(rideStore.latestThreeRides) { ride in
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
                        .padding(.vertical, 4)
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

// MARK: - 3. Idle Dash Wallpapers Sheet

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
                Section("Circular Dash Idle Preview") {
                    HStack {
                        Spacer()
                        ZStack {
                            if wallpaperStore.mode == .customPhoto,
                               let data = wallpaperStore.customPhotoData,
                               let uiImage = UIImage(data: data) {
                                Image(uiImage: uiImage)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 170, height: 170)
                                    .clipShape(Circle())
                                    .overlay(Circle().fill(Color.black.opacity(0.32)))
                            } else {
                                Circle()
                                    .fill(
                                        LinearGradient(
                                            colors: [Color(red: 0.05, green: 0.20, blue: 0.36), Color.black],
                                            startPoint: .top,
                                            endPoint: .bottom
                                        )
                                    )
                                    .frame(width: 170, height: 170)
                            }
                            VStack(spacing: 4) {
                                Text(Date().formatted(date: .omitted, time: .shortened))
                                    .font(MargTypography.poppins(24, weight: .extrabold))
                                    .foregroundStyle(.white)
                                Text(wallpaperStore.mode == .customPhoto ? "Custom Idle Photo" : "Dynamic Road")
                                    .font(MargTypography.poppins(11, weight: .semibold))
                                    .foregroundStyle(Color(red: 0.49, green: 0.83, blue: 0.99))
                            }
                        }
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.35), lineWidth: 3))
                        Spacer()
                    }
                    .padding(.vertical, 8)
                }

                Section("Idle Wallpaper Mode") {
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
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Idle Dash Wallpapers")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
