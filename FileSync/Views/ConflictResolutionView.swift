import SwiftUI

// Skrin untuk pilih versi fail bila ada konflik.
struct ConflictResolutionView: View {
    @ObservedObject var vm: SyncViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("These files changed on both iPhone and PC. Choose what to keep for each file.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                ForEach(vm.conflicts) { conflict in
                    Section(conflict.relativePath) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("iPhone: \(formatSize(conflict.localSize))  \(formatDate(conflict.localModifiedAt))")
                                .font(.caption)
                            Text("PC: \(formatSize(conflict.remoteSize))  \(formatDate(conflict.remoteModifiedAt))")
                                .font(.caption)
                            Text("PC copy saved as: \(conflict.conflictName)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        Picker("Resolution", selection: binding(for: conflict.id)) {
                            ForEach(ConflictResolution.allCases) { option in
                                Text(option.rawValue).tag(option)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                }
            }
            .navigationTitle("Conflicts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Later") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        Task { await vm.applyConflictResolutions() }
                    }
                    .disabled(vm.isBusy)
                }
            }
        }
    }

    private func binding(for id: UUID) -> Binding<ConflictResolution> {
        Binding(
            get: { vm.conflictResolutions[id] ?? .keepBoth },
            set: { vm.conflictResolutions[id] = $0 }
        )
    }

    private func formatSize(_ bytes: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f.string(fromByteCount: bytes)
    }

    private func formatDate(_ date: Date?) -> String {
        guard let date else { return "unknown time" }
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f.string(from: date)
    }
}
