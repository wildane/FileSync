import SwiftUI
import UIKit

// Skrin utama.
struct ContentView: View {
    @StateObject private var vm: SyncViewModel
    @State private var showSettings = false

    init() {
        _vm = StateObject(wrappedValue: SyncViewModel())
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                controlPanel
                Divider()
                LogView(logs: vm.logs)
            }
            .navigationTitle("FileSync")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        showSettings = true
                    } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        vm.clearLog()
                    } label: {
                        Label("Clear Log", systemImage: "trash")
                    }
                    .disabled(vm.logs.isEmpty)
                }
            }
            .sheet(isPresented: $showSettings) {
                SettingsView(vm: vm)
            }
            .sheet(isPresented: $vm.showConflictSheet) {
                ConflictResolutionView(vm: vm)
            }
            .onAppear {
                // Auto pilih folder Documents app jika belum ada folder dipilih.
                let s = vm.settings
                if s.localFolderBookmark == nil && (s.localFolderPath ?? "").isEmpty {
                    vm.useAppDocumentsFolder()
                }
            }
        }
    }

    private var controlPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Status
            HStack(spacing: 8) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 10, height: 10)
                Text(vm.statusLine)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                if vm.isBusy {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            // Folder tempatan
            VStack(alignment: .leading, spacing: 4) {
                Text("Local folder (iPhone)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Text(vm.settings.localFolderName.isEmpty ? "Not selected" : vm.settings.localFolderName)
                        .font(.subheadline)
                        .lineLimit(1)
                    Spacer()
                    Button("Use App Folder") {
                        vm.useAppDocumentsFolder()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button("Pick Other") {
                        vm.statusLine = "Opening folder picker..."
                        vm.addLog(SyncLogEntry(date: Date(), kind: .info, message: "Open folder picker requested."))
                        FolderPickerPresenter.shared.present(
                            log: { message, isError in
                                vm.statusLine = message
                                vm.addLog(SyncLogEntry(date: Date(), kind: isError ? .error : .info, message: message))
                            },
                            onPick: { url in
                                vm.addLog(SyncLogEntry(date: Date(), kind: .info, message: "Folder picker callback: 1 URL received."))
                                vm.setLocalFolder(url: url)
                            },
                            onCancel: {
                                vm.statusLine = "Folder picker cancelled."
                                vm.addLog(SyncLogEntry(date: Date(), kind: .info, message: "Folder picker cancelled."))
                            }
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Button("Test File Pick") {
                    vm.statusLine = "Opening test file picker..."
                    vm.addLog(SyncLogEntry(date: Date(), kind: .info, message: "Test file picker requested."))
                    FolderPickerPresenter.shared.presentTestFilePicker(
                        log: { message, isError in
                            vm.statusLine = message
                            vm.addLog(SyncLogEntry(date: Date(), kind: isError ? .error : .info, message: message))
                        },
                        onPick: { url in
                            vm.addLog(SyncLogEntry(date: Date(), kind: .info, message: "Test file picker callback received: \(url.lastPathComponent)"))
                        },
                        onCancel: {
                            vm.statusLine = "File picker cancelled."
                            vm.addLog(SyncLogEntry(date: Date(), kind: .info, message: "Test file picker callback: cancelled."))
                        }
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            // Folder jauh
            VStack(alignment: .leading, spacing: 4) {
                Text("Remote folder (PC)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    if vm.remoteFolders.isEmpty {
                        Text(vm.settings.remoteFolderPath.isEmpty ? "No folder loaded" : vm.settings.remoteFolderPath)
                            .font(.subheadline)
                            .lineLimit(1)
                    } else {
                        Picker("Remote folder", selection: remoteFolderBinding) {
                            Text("Select a folder").tag("")
                            ForEach(vm.remoteFolders, id: \.self) { path in
                                Text(path).tag(path)
                            }
                        }
                        .labelsHidden()
                        .lineLimit(1)
                    }
                    Spacer()
                    Button("Load") {
                        Task { await vm.loadRemoteFolders() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(vm.isBusy || vm.settings.host.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }

            // Butang sync
            HStack(spacing: 12) {
                Button {
                    Task { await vm.syncNow() }
                } label: {
                    Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!vm.canSync || vm.isBusy)

                if !vm.conflicts.isEmpty {
                    Button {
                        vm.showConflictSheet = true
                    } label: {
                        Label("\(vm.conflicts.count)", systemImage: "exclamationmark.triangle")
                    }
                    .buttonStyle(.bordered)
                    .tint(.orange)
                }
            }

            if !vm.canSync {
                Text(setupHint)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding()
        .background(Color(.secondarySystemBackground))
    }

    private var remoteFolderBinding: Binding<String> {
        Binding(
            get: { vm.settings.remoteFolderPath },
            set: { vm.settings.remoteFolderPath = $0 }
        )
    }

    private var statusColor: Color {
        switch vm.phase {
        case .idle: return .gray
        case .connecting, .readingRemoteList, .comparing, .syncing: return .blue
        case .done: return .green
        case .failed: return .red
        }
    }

    private var setupHint: String {
        let s = vm.settings
        if s.host.trimmingCharacters(in: .whitespaces).isEmpty { return "Set PC host in Settings." }
        if !SSHKeyManager.hasKey() && !(s.usePassword && vm.hasPassword()) { return "Generate an SSH key in Settings." }
        if s.remoteFolderPath.isEmpty { return "Load and select a remote folder." }
        if s.localFolderBookmark == nil && (s.localFolderPath ?? "").isEmpty { return "Tap Use App Folder." }
        return "Complete setup to start sync."
    }
}
