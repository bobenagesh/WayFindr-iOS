import SwiftUI

public struct OBDDiagnosticsView: View {
    @ObservedObject public var obd: OBDManager

    public init(obd: OBDManager) {
        self.obd = obd
    }

    public var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        Button {
                            Task { await obd.scanDTCs() }
                        } label: {
                            Label(obd.isScanningDTCs ? "Scanning..." : "Scan DTCs (Mode 03 / 07)", systemImage: "magnifyingglass")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(obd.isScanningDTCs || !obd.isConnected)
                    }
                    .listRowBackground(Color.clear)

                    Label("Read-Only CAN Firewall Active — Mode 04 ECU fault clearing is blocked for safety.", systemImage: "shield.lefthalf.filled")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if let status = obd.dtcStatusMessage {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Active Fault Codes (Mode 03)") {
                    if obd.activeDTCs.isEmpty {
                        Text("No active fault codes.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(obd.activeDTCs) { item in
                            dtcRow(item)
                        }
                    }
                }

                Section("Pending Fault Codes (Mode 07)") {
                    if obd.pendingDTCs.isEmpty {
                        Text("No pending fault codes.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(obd.pendingDTCs) { item in
                            dtcRow(item)
                        }
                    }
                }
            }
            .navigationTitle("ECU Diagnostics")
        }
    }

    private func dtcRow(_ item: DTCItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(item.code)
                    .font(.headline.monospaced().bold())
                    .foregroundStyle(item.isPending ? .orange : .red)
                Spacer()
                Text(item.isPending ? "PENDING" : "ACTIVE")
                    .font(.caption2.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background((item.isPending ? Color.orange : Color.red).opacity(0.2), in: Capsule())
            }
            Text(item.description)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}
