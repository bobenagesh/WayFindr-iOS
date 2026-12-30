import SwiftUI

public struct TelemetryDashboardView: View {
    @ObservedObject public var obd: OBDManager
    @Environment(\.dismiss) private var dismiss
    @State private var shiftFlash = false

    public init(obd: OBDManager) {
        self.obd = obd
    }

    private var t: TelemetryData { obd.telemetry }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 16) {
                topStatusBar
                shiftLightBar
                tachometerSection
                metricsRow
                loggingControls
            }
            .padding()
        }
        .preferredColorScheme(.dark)
        .navigationTitle("OBD-II Telemetry")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Done") { dismiss() }
            }
        }
        .onChange(of: t.isShiftAlert) { _, isAlert in
            if isAlert {
                withAnimation(.easeInOut(duration: 0.14).repeatForever(autoreverses: true)) {
                    shiftFlash = true
                }
            } else {
                withAnimation(.default) {
                    shiftFlash = false
                }
            }
        }
    }

    // MARK: - Top Status, Simulator Toggle & Peak RPM

    private var topStatusBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(obd.isConnected ? Color.green : Color.red)
                    .frame(width: 8, height: 8)
                Text(obd.isSimulating ? "SIMULATOR" : (obd.isConnected ? "OBD-II LIVE" : "SCANNING..."))
                    .font(.caption.bold())
                    .tracking(1)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            #if DEBUG
            Button(obd.isSimulating ? "STOP SIM" : "SIMULATE") {
                obd.isSimulating ? obd.stopSimulation() : obd.startSimulation()
            }
            .font(.caption.bold())
            .foregroundStyle(obd.isSimulating ? .red : .cyan)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.white.opacity(0.08), in: Capsule())
            #endif

            Button {
                obd.resetPeakRPM()
            } label: {
                HStack(spacing: 4) {
                    Text("PEAK \(t.peakRpm)")
                        .font(.caption.monospacedDigit().bold())
                    Image(systemName: "arrow.counterclockwise")
                        .font(.caption2)
                }
                .foregroundStyle(.orange)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.08), in: Capsule())
            }
        }
    }

    // MARK: - Shift-Light Bar (8,000+ RPM)

    private var shiftLightBar: some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(t.isShiftAlert ? (shiftFlash ? Color.red : Color.orange) : Color.white.opacity(0.06))
            .frame(height: 10)
            .overlay {
                if t.isShiftAlert {
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.white.opacity(shiftFlash ? 0.9 : 0.2), lineWidth: 1)
                }
            }
            .shadow(color: t.isShiftAlert && shiftFlash ? .red.opacity(0.9) : .clear, radius: 12)
    }

    // MARK: - Animated 240-Degree RPM Tachometer + Speed & Gear

    private var tachometerSection: some View {
        ZStack {
            ArcShape(progress: 1.0)
                .stroke(Color.white.opacity(0.12), style: StrokeStyle(lineWidth: 18, lineCap: .round))

            ArcShape(progress: t.rpmProgress)
                .stroke(zoneColor(for: t.rpmZone), style: StrokeStyle(lineWidth: 18, lineCap: .round))
                .animation(.interpolatingSpring(stiffness: 180, damping: 22), value: t.rpmProgress)

            VStack(spacing: 6) {
                Text("\(t.speedKmh)")
                    .font(.system(size: 72, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .contentTransition(.numericText())

                Text("KM/H")
                    .font(.caption.bold())
                    .tracking(2)
                    .foregroundStyle(.secondary)

                Text(t.gear)
                    .font(.system(size: 32, weight: .black, design: .rounded))
                    .foregroundStyle(t.gear == "N" ? .green : .white)
                    .frame(width: 56, height: 48)
                    .background(
                        RoundedRectangle(cornerRadius: 12)
                            .fill(t.gear == "N" ? Color.green.opacity(0.18) : Color.white.opacity(0.1))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(t.gear == "N" ? Color.green.opacity(0.6) : Color.white.opacity(0.2), lineWidth: 1.5)
                    )
                    .padding(.top, 4)

                Text("\(t.rpm) RPM")
                    .font(.subheadline.monospacedDigit().bold())
                    .foregroundStyle(zoneColor(for: t.rpmZone))
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: 300, maxHeight: 300)
        .aspectRatio(1, contentMode: .fit)
        .padding(.vertical, 8)
    }

    // MARK: - Bottom Telemetry Strip

    private var metricsRow: some View {
        HStack(spacing: 12) {
            MetricTile(
                title: "COOLANT",
                value: "\(t.coolantTempC)°C",
                icon: "thermometer.medium",
                tint: t.coolantTempC >= 102 ? .red : (t.coolantTempC >= 92 ? .orange : .cyan)
            )

            MetricTile(
                title: "THROTTLE",
                value: "\(t.throttlePct)%",
                icon: "gauge.with.needle",
                tint: .mint,
                progress: Double(t.throttlePct) / 100.0
            )

            MetricTile(
                title: "BATTERY",
                value: String(format: "%.1fV", t.batteryVoltage),
                icon: "bolt.batteryblock.fill",
                tint: batteryColor(t.batteryVoltage)
            )
        }
    }

    // MARK: - Ride CSV Logging Controls

    private var loggingControls: some View {
        HStack(spacing: 12) {
            Button {
                obd.isRecording ? obd.stopRecording() : obd.startRecording()
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(obd.isRecording ? Color.red : Color.white)
                        .frame(width: 8, height: 8)
                    Text(obd.isRecording ? "STOP LOG" : "REC RIDE")
                        .font(.caption.bold())
                        .tracking(1)
                }
                .foregroundStyle(obd.isRecording ? .red : .white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(
                    (obd.isRecording ? Color.red.opacity(0.18) : Color.white.opacity(0.1)),
                    in: RoundedRectangle(cornerRadius: 12)
                )
            }

            if let exportURL = obd.lastExportURL {
                ShareLink(item: exportURL) {
                    Label("EXPORT CSV", systemImage: "square.and.arrow.up")
                        .font(.caption.bold())
                        .tracking(1)
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color.cyan, in: RoundedRectangle(cornerRadius: 12))
                }
            }
        }
    }

    // MARK: - Helpers

    private func zoneColor(for zone: RPMZone) -> Color {
        switch zone {
        case .idle:      return .gray
        case .normal:    return .cyan
        case .powerband: return .orange
        case .shift:     return .red
        case .redline:   return .pink
        }
    }

    private func batteryColor(_ volts: Double) -> Color {
        if volts == 0 { return .gray }
        if volts < 12.2 || volts > 14.8 { return .red }
        if volts < 12.6 { return .orange }
        return .green
    }
}

private struct ArcShape: Shape {
    var progress: Double

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2 - 12
        let startAngle = Angle.degrees(150)
        let endAngle = Angle.degrees(150 + (240 * progress))

        var path = Path()
        path.addArc(center: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: false)
        return path
    }
}

private struct MetricTile: View {
    let title: String
    let value: String
    let icon: String
    let tint: Color
    var progress: Double? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.caption2)
                    .foregroundStyle(tint)
                Text(title)
                    .font(.caption2.bold())
                    .tracking(0.8)
                    .foregroundStyle(.secondary)
            }

            Text(value)
                .font(.title3.monospacedDigit().bold())
                .foregroundStyle(.white)

            if let progress {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.12))
                        Capsule()
                            .fill(tint)
                            .frame(width: geo.size.width * min(max(progress, 0), 1))
                            .animation(.easeOut(duration: 0.1), value: progress)
                    }
                }
                .frame(height: 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 14))
    }
}

#Preview {
    let mockOBD = OBDManager()
    TelemetryDashboardView(obd: mockOBD)
        .onAppear { mockOBD.startSimulation() }
}
