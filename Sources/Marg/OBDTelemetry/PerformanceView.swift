import SwiftUI

public struct PerformanceView: View {
    @ObservedObject public var obd: OBDManager
    private var p: PerformanceMetrics { obd.performance }

    public init(obd: OBDManager) {
        self.obd = obd
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    leanAngleCard
                    accelTimersCard
                }
                .padding()
            }
            .background(Color.black)
            .navigationTitle("Performance")
        }
    }

    // MARK: - CoreMotion Lean Angle Gauge

    private var leanAngleCard: some View {
        VStack(spacing: 14) {
            HStack {
                Label("LEAN ANGLE", systemImage: "gyroscope")
                    .font(.caption.bold())
                    .tracking(1.2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Zero Upright") {
                    obd.calibrateLeanUpright()
                }
                .font(.caption.bold())
                .foregroundStyle(.cyan)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.08), in: Capsule())
            }

            // Visual Motorcycle Lean Horizon
            ZStack {
                // Reference tick arc (-60 to +60 deg)
                LeanArcTrack()
                    .stroke(Color.white.opacity(0.14), style: StrokeStyle(lineWidth: 10, lineCap: .round))
                    .frame(width: 220, height: 120)

                // Center upright marker
                Rectangle()
                    .fill(Color.white.opacity(0.35))
                    .frame(width: 2, height: 16)
                    .offset(y: -52)

                // Tilting bike icon
                VStack(spacing: 4) {
                    Image(systemName: "bicycle")
                        .font(.system(size: 38, weight: .bold))
                        .foregroundStyle(leanColor(abs(p.leanAngleDeg)))
                        .rotationEffect(.degrees(p.leanAngleDeg))
                        .animation(.easeOut(duration: 0.08), value: p.leanAngleDeg)

                    Text(String(format: "%.0f° %@", abs(p.leanAngleDeg), leanDirection(p.leanAngleDeg)))
                        .font(.title2.monospacedDigit().bold())
                        .foregroundStyle(.white)
                }
                .offset(y: 16)
            }
            .frame(height: 140)

            // Max Left / Lateral G / Max Right
            HStack(spacing: 10) {
                statPill("MAX LEFT", String(format: "%.1f°", p.maxLeftLeanDeg), .cyan)
                statPill("LAT G", String(format: "%.2f G", abs(p.lateralG)), .orange)
                statPill("MAX RIGHT", String(format: "%.1f°", p.maxRightLeanDeg), .cyan)
            }

            Button {
                obd.resetLeanPeaks()
            } label: {
                Text("Reset Max Lean")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - Automatic 0-60 & 0-100 km/h Timers

    private var accelTimersCard: some View {
        VStack(spacing: 14) {
            HStack {
                Label("ACCELERATION TIMERS", systemImage: "stopwatch")
                    .font(.caption.bold())
                    .tracking(1.2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(p.accelState.rawValue)
                    .font(.caption2.bold())
                    .foregroundStyle(timerStateColor(p.accelState))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(timerStateColor(p.accelState).opacity(0.18), in: Capsule())
            }

            // Live Run Clock
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("CURRENT RUN")
                        .font(.caption2.bold())
                        .foregroundStyle(.secondary)
                    Text(String(format: "%.2f s", p.currentRunElapsedSec))
                        .font(.system(size: 36, weight: .heavy, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text("LIVE SPEED")
                        .font(.caption2.bold())
                        .foregroundStyle(.secondary)
                    Text("\(obd.telemetry.speedKmh) km/h")
                        .font(.title3.monospacedDigit().bold())
                        .foregroundStyle(.cyan)
                }
            }

            HStack(spacing: 12) {
                accelTile(
                    title: "0 - 60 KM/H",
                    last: p.last0to60Sec,
                    best: p.best0to60Sec,
                    tint: .mint
                )
                accelTile(
                    title: "0 - 100 KM/H",
                    last: p.last0to100Sec,
                    best: p.best0to100Sec,
                    tint: .orange
                )
            }

            Button {
                obd.resetAccelTimers()
            } label: {
                Text("Reset Best Times")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - Helpers

    private func statPill(_ title: String, _ value: String, _ tint: Color) -> some View {
        VStack(spacing: 4) {
            Text(title)
                .font(.caption2.bold())
                .foregroundStyle(.secondary)
            Text(value)
                .font(.headline.monospacedDigit().bold())
                .foregroundStyle(tint)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
    }

    private func accelTile(title: String, last: Double?, best: Double?, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption2.bold())
                .tracking(0.8)
                .foregroundStyle(.secondary)

            Text(last.map { String(format: "%.2fs", $0) } ?? "--.--s")
                .font(.title2.monospacedDigit().bold())
                .foregroundStyle(tint)

            Text("BEST: " + (best.map { String(format: "%.2fs", $0) } ?? "--.--s"))
                .font(.caption2.monospacedDigit().bold())
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
    }

    private func leanDirection(_ deg: Double) -> String {
        if abs(deg) < 1.5 { return "UP" }
        return deg < 0 ? "L" : "R"
    }

    private func leanColor(_ absDeg: Double) -> Color {
        if absDeg >= 40 { return .red }
        if absDeg >= 28 { return .orange }
        return .cyan
    }

    private func timerStateColor(_ state: AccelTimerState) -> Color {
        switch state {
        case .waitingForStop: return .gray
        case .armed:          return .green
        case .running:        return .orange
        case .finished:       return .cyan
        }
    }
}

private struct LeanArcTrack: Shape {
    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.maxY)
        let radius = min(rect.width / 2, rect.height) - 8
        var path = Path()
        // 210 deg to 330 deg = 120-degree top arc (-60 to +60 deg)
        path.addArc(center: center, radius: radius, startAngle: .degrees(210), endAngle: .degrees(330), clockwise: false)
        return path
    }
}
