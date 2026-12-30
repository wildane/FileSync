import SwiftUI
import UIKit

// Skrin utama.
struct ContentView: View {
    @StateObject private var vm: SyncViewModel
    @State private var showSettings = false
    @State private var showFolderPicker = false

    init() {
        let store = SettingsStore()
        _vm = StateObject(wrappedValue: SyncViewModel(settingsStore: store))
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
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showSettings = true
                    } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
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
            .sheet(isPresented: $showFolderPicker) {
                FolderPicker { url in
                    vm.setLocalFolder(url: url)
                }
            }
            .sheet(isPresented: $vm.showConflictSheet) {
                ConflictResolutionView(vm: vm)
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
                    Text(vm.settingsStore.settings.localFolderName.isEmpty ? "Not selected" : vm.settingsStore.settings.localFolderName)
                        .font(.subheadline)
                        .lineLimit(1)
                    Spacer()
                    Button("Choose Folder") {
                        showFolderPicker = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            // Folder jauh
            VStack(alignment: .leading, spacing: 4) {
                Text("Remote folder (PC)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    if vm.remoteFolders.isEmpty {
                        Text(vm.settingsStore.settings.remoteFolderPath.isEmpty ? "No folder loaded" : vm.settingsStore.settings.remoteFolderPath)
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
                    .disabled(vm.isBusy || vm.settingsStore.settings.host.isEmpty)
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
            get: { vm.settingsStore.settings.remoteFolderPath },
            set: { vm.settingsStore.settings.remoteFolderPath = $0 }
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
        let s = vm.settingsStore.settings
        if s.host.isEmpty { return "Set PC host in Settings." }
        if !SSHKeyManager.hasKey() && !vm.hasPassword() { return "Generate an SSH key in Settings." }
        if s.remoteFolderPath.isEmpty { return "Load and select a remote folder." }
        if s.localFolderBookmark == nil { return "Choose a local folder." }
        return "Complete setup to start sync."
    }
}
