import SwiftUI

public struct ExhaustiveSensorsView: View {
    @ObservedObject public var obd: OBDManager
    private var t: TelemetryData { obd.telemetry }

    private let columns = [GridItem(.flexible()), GridItem(.flexible())]

    public init(obd: OBDManager) {
        self.obd = obd
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    sectionHeader("Ignition & Load")
                    LazyVGrid(columns: columns, spacing: 10) {
                        sensorCard("IGNITION ADVANCE", String(format: "%.1f°", t.ignitionAdvanceDeg), .orange)
                        sensorCard("ENGINE LOAD", "\(t.engineLoadPct)%", .cyan)
                        sensorCard("GRIP (RBW)", "\(t.gripPositionPct)%", .mint)
                        sensorCard("THROTTLE BODY", "\(t.throttlePct)%", .mint)
                    }

                    sectionHeader("Air-Fuel & O2 Sensors")
                    LazyVGrid(columns: columns, spacing: 10) {
                        sensorCard("LIVE AFR", String(format: "%.2f : 1", t.liveAFR), .yellow)
                        sensorCard("TARGET AFR", String(format: "%.2f : 1", t.targetAFR), .yellow)
                        sensorCard("O2 SENSOR 1", String(format: "%.3f V", t.o2Sensor1V), .purple)
                        sensorCard("O2 SENSOR 2", String(format: "%.3f V", t.o2Sensor2V), .purple)
                        sensorCard("STFT", String(format: "%+.1f%%", t.stftPct), abs(t.stftPct) > 10 ? .orange : .green)
                        sensorCard("LTFT", String(format: "%+.1f%%", t.ltftPct), abs(t.ltftPct) > 10 ? .red : .green)
                    }
                    HStack {
                        Text("FUEL LOOP")
                            .font(.caption2.bold())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(t.fuelSystemStatus.rawValue)
                            .font(.caption.bold())
                            .foregroundStyle(.cyan)
                    }
                    .padding(12)
                    .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))

                    sectionHeader("Intake, Altitude & Electrical")
                    LazyVGrid(columns: columns, spacing: 10) {
                        sensorCard("MAP PRESSURE", "\(t.mapKpa) kPa", .blue)
                        sensorCard("INTAKE AIR (IAT)", "\(t.intakeAirTempC)°C", .cyan)
                        sensorCard("BARO / ALTITUDE", "\(t.baroKpa) kPa (\(t.estimatedAltitudeM)m)", .teal)
                        sensorCard("ECU VOLTAGE", String(format: "%.2f V", t.batteryVoltage), .green)
                        sensorCard("FUEL LEVEL", t.fuelLevelPct.map { "\($0)%" } ?? "--", .orange)
                        sensorCard("RUNTIME", formatRuntime(t.engineRuntimeSec), .gray)
                    }

                    Text("Discovered ECU PIDs: \(obd.supportedPIDs.sorted().joined(separator: ", "))")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                }
                .padding()
            }
            .background(Color.black)
            .navigationTitle("Live ECU Sensors")
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.caption.bold())
            .tracking(1.2)
            .foregroundStyle(.secondary)
    }

    private func sensorCard(_ label: String, _ value: String, _ accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.caption2.bold())
                .foregroundStyle(.secondary)
            Text(value)
                .font(.headline.monospacedDigit().bold())
                .foregroundStyle(accent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
    }

    private func formatRuntime(_ sec: Int) -> String {
        String(format: "%02d:%02d", sec / 60, sec % 60)
    }
}
