import SwiftUI

// Pemilih folder dalam sandbox FileSync (On My iPhone/FileSync).
struct LocalFolderPickerView: View {
    @ObservedObject var vm: SyncViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var currentURL: URL
    @State private var folders: [URL] = []
    @State private var showNewFolderAlert = false
    @State private var newFolderName = ""
    @State private var errorMessage: String?

    private let rootURL: URL

    init(vm: SyncViewModel) {
        self.vm = vm
        let root = vm.appDocumentsURL
        self.rootURL = root
        _currentURL = State(initialValue: root)
    }

    private var isAtRoot: Bool {
        currentURL.standardizedFileURL.path == rootURL.standardizedFileURL.path
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(.blue)
                        Text(SandboxFolder.displayName(for: currentURL, documentsRoot: rootURL))
                            .font(.subheadline)
                            .lineLimit(2)
                    }
                }

                Section("Folders") {
                    if folders.isEmpty {
                        Text("No subfolders here.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(folders, id: \.self) { url in
                        Button {
                            currentURL = url
                            reload()
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "folder")
                                Text(url.lastPathComponent)
                                    .lineLimit(1)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                }
            }
            .navigationTitle("Choose Folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    HStack(spacing: 12) {
                        Button {
                            goUp()
                        } label: {
                            Label("Back", systemImage: "arrow.up")
                        }
                        .buttonStyle(.bordered)
                        .disabled(isAtRoot)

                        Button {
                            newFolderName = ""
                            showNewFolderAlert = true
                        } label: {
                            Label("New Folder", systemImage: "folder.badge.plus")
                        }
                        .buttonStyle(.bordered)

                        Spacer()
                    }

                    Button {
                        vm.setSandboxFolder(url: currentURL)
                        dismiss()
                    } label: {
                        Text("Use This Folder")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .controlSize(.regular)
                .padding()
                .background(.bar)
            }
            .alert("New Folder", isPresented: $showNewFolderAlert) {
                TextField("Folder name", text: $newFolderName)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button("Cancel", role: .cancel) {}
                Button("Create") {
                    createFolder()
                }
            } message: {
                Text("Folder will be created inside \(SandboxFolder.displayName(for: currentURL, documentsRoot: rootURL)).")
            }
            .alert(
                "Invalid folder name",
                isPresented: Binding(
                    get: { errorMessage != nil },
                    set: { if !$0 { errorMessage = nil } }
                )
            ) {
                Button("OK", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .onAppear { reload() }
        }
    }

    private func reload() {
        try? FileManager.default.createDirectory(at: currentURL, withIntermediateDirectories: true)
        folders = SandboxFolder.subfolders(in: currentURL)
    }

    private func goUp() {
        guard !isAtRoot else { return }
        let parent = currentURL.deletingLastPathComponent().standardizedFileURL
        guard SandboxFolder.isInsideSandbox(parent, documentsRoot: rootURL) else { return }
        currentURL = parent
        reload()
    }

    private func createFolder() {
        let raw = newFolderName
        guard SandboxFolder.isValidFolderName(raw) else {
            errorMessage = "Name cannot be empty and cannot contain \"/\"."
            return
        }
        let name = SandboxFolder.cleanedFolderName(raw)
        if let created = SandboxFolder.createFolder(named: name, in: currentURL) {
            let display = SandboxFolder.displayName(for: created, documentsRoot: rootURL)
            vm.addLog(SyncLogEntry(date: Date(), kind: .folder, message: "Created folder: \(display)"))
            reload()
        } else {
            errorMessage = "Could not create folder \"\(name)\". The name may already exist."
        }
    }
}
