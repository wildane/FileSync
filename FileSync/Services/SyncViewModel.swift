import Foundation
import SwiftUI
import UIKit

// View model utama. Pegang state UI dan jalankan sync.
@MainActor
final class SyncViewModel: ObservableObject {
    @Published var settings: SyncSettings {
        didSet { store.save(settings) }
    }
    @Published var phase: SyncPhase = .idle
    @Published var logs: [SyncLogEntry] = []
    @Published var remoteFolders: [String] = []
    @Published var conflicts: [ConflictItem] = []
    @Published var showConflictSheet: Bool = false
    @Published var statusLine: String = "Ready."
    @Published var isBusy: Bool = false

    // Pilihan penyelesaian konflik.
    @Published var conflictResolutions: [UUID: ConflictResolution] = [:]

    // Untuk paparan kunci awam.
    @Published var publicKey: String = ""

    private let store: SettingsStore

    init(settingsStore: SettingsStore = SettingsStore()) {
        self.store = settingsStore
        self.settings = settingsStore.load()
        self.publicKey = SSHKeyManager.publicKeyString() ?? ""
    }

    var canSync: Bool {
        let s = settings
        return !s.host.trimmingCharacters(in: .whitespaces).isEmpty
            && !s.username.trimmingCharacters(in: .whitespaces).isEmpty
            && !s.remoteFolderPath.isEmpty
            && s.localFolderBookmark != nil
            && (SSHKeyManager.hasKey() || (s.usePassword && hasPassword()))
    }

    func hasPassword() -> Bool {
        guard let data = KeychainService.load(.password) else { return false }
        return !data.isEmpty
    }

    func addLog(_ entry: SyncLogEntry) {
        logs.insert(entry, at: 0)
        // Hadkan log supaya UI kekal ringan.
        if logs.count > 500 { logs = Array(logs.prefix(500)) }
    }

    func clearLog() {
        logs.removeAll()
    }

    func generateKey() {
        do {
            let pub = try SSHKeyManager.generate()
            publicKey = pub
            addLog(SyncLogEntry(date: Date(), kind: .info, message: "New SSH key generated."))
        } catch {
            addLog(SyncLogEntry(date: Date(), kind: .error, message: "Key generation failed: \(error.localizedDescription)"))
        }
    }

    func ensureKeyExists() {
        if !SSHKeyManager.hasKey() {
            generateKey()
        } else {
            publicKey = SSHKeyManager.publicKeyString() ?? ""
        }
    }

    func savePassword(_ password: String) {
        if password.isEmpty {
            KeychainService.delete(.password)
        } else {
            try? KeychainService.save(Data(password.utf8), for: .password)
        }
    }

    func loadPassword() -> String {
        guard let data = KeychainService.load(.password) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    // Baca senarai folder kongsi dari PC.
    func loadRemoteFolders() async {
        let s = settings
        guard !s.host.trimmingCharacters(in: .whitespaces).isEmpty else {
            addLog(SyncLogEntry(date: Date(), kind: .error, message: "Set the PC host first."))
            return
        }
        guard !s.username.trimmingCharacters(in: .whitespaces).isEmpty else {
            addLog(SyncLogEntry(date: Date(), kind: .error, message: "Set the PC username first."))
            return
        }
        isBusy = true
        phase = .readingRemoteList
        statusLine = "Reading share list from PC..."
        let service = SFTPService()
        do {
            try await service.connect(
                host: s.host,
                port: s.port,
                username: s.username,
                password: s.usePassword ? loadPassword() : nil
            )
            let list = try await service.readShareList(username: s.username)
            await service.close()
            remoteFolders = list
            statusLine = "Found \(list.count) shared folder(s)."
            addLog(SyncLogEntry(date: Date(), kind: .info, message: "Loaded \(list.count) shared folder(s) from PC."))
            phase = .idle
        } catch {
            await service.close()
            statusLine = "Failed to read share list."
            addLog(SyncLogEntry(date: Date(), kind: .error, message: "Read share list failed: \(error.localizedDescription)"))
            phase = .failed(error.localizedDescription)
        }
        isBusy = false
    }

    // Jalankan sync.
    func syncNow() async {
        let s = settings
        guard canSync else {
            addLog(SyncLogEntry(date: Date(), kind: .error, message: "Settings are not complete."))
            return
        }
        guard let localURL = resolveLocalFolderURL() else {
            addLog(SyncLogEntry(date: Date(), kind: .error, message: "Local folder is not accessible. Please choose it again."))
            return
        }

        isBusy = true
        phase = .connecting
        statusLine = "Connecting..."
        addLog(SyncLogEntry(date: Date(), kind: .info, message: "Sync started."))

        let didStart = localURL.startAccessingSecurityScopedResource()
        defer {
            if didStart { localURL.stopAccessingSecurityScopedResource() }
        }

        let service = SFTPService()
        do {
            try await service.connect(
                host: s.host,
                port: s.port,
                username: s.username,
                password: s.usePassword ? loadPassword() : nil
            )

            phase = .comparing
            statusLine = "Comparing files..."

            let engine = SyncEngine(
                sftp: service,
                localRoot: localURL,
                remoteRoot: s.remoteFolderPath,
                deviceName: UIDevice.current.name.safeFileName()
            )

            let result = try await engine.run(
                onLog: { [weak self] entry in
                    Task { @MainActor in self?.addLog(entry) }
                },
                onProgress: { [weak self] text in
                    Task { @MainActor in self?.statusLine = text }
                }
            )

            await service.close()

            conflicts = result.conflicts
            conflictResolutions = Dictionary(uniqueKeysWithValues: result.conflicts.map { ($0.id, ConflictResolution.keepBoth) })

            if result.conflicts.isEmpty {
                phase = .done
                statusLine = "Sync done."
                addLog(SyncLogEntry(date: Date(), kind: .info, message: "Sync finished."))
            } else {
                phase = .done
                statusLine = "Sync done with \(result.conflicts.count) conflict(s)."
                addLog(SyncLogEntry(date: Date(), kind: .info, message: "Sync finished with \(result.conflicts.count) conflict(s). Please review."))
                showConflictSheet = true
            }
        } catch {
            await service.close()
            phase = .failed(error.localizedDescription)
            statusLine = "Sync failed."
            addLog(SyncLogEntry(date: Date(), kind: .error, message: "Sync failed: \(error.localizedDescription)"))
        }

        isBusy = false
    }

    // Selesaikan konflik selepas pengguna pilih.
    func applyConflictResolutions() async {
        let s = settings
        guard canSync else {
            addLog(SyncLogEntry(date: Date(), kind: .error, message: "Settings are not complete."))
            return
        }
        guard let localURL = resolveLocalFolderURL() else {
            addLog(SyncLogEntry(date: Date(), kind: .error, message: "Local folder is not accessible."))
            return
        }
        guard !conflicts.isEmpty else { return }

        isBusy = true
        statusLine = "Applying conflict choices..."
        let didStart = localURL.startAccessingSecurityScopedResource()
        defer { if didStart { localURL.stopAccessingSecurityScopedResource() } }

        let service = SFTPService()
        do {
            try await service.connect(
                host: s.host,
                port: s.port,
                username: s.username,
                password: s.usePassword ? loadPassword() : nil
            )
            let engine = SyncEngine(
                sftp: service,
                localRoot: localURL,
                remoteRoot: s.remoteFolderPath,
                deviceName: UIDevice.current.name.safeFileName()
            )
            let currentConflicts = conflicts
            let choices = conflictResolutions
            try await engine.resolveConflicts(currentConflicts, resolutions: choices) { [weak self] entry in
                Task { @MainActor in self?.addLog(entry) }
            }
            await service.close()
            conflicts.removeAll()
            conflictResolutions.removeAll()
            showConflictSheet = false
            statusLine = "Conflicts resolved."
            addLog(SyncLogEntry(date: Date(), kind: .info, message: "Conflict choices applied."))
        } catch {
            await service.close()
            statusLine = "Failed to apply conflict choices."
            addLog(SyncLogEntry(date: Date(), kind: .error, message: "Apply conflicts failed: \(error.localizedDescription)"))
        }
        isBusy = false
    }

    // Simpan bookmark folder tempatan.
    func setLocalFolder(url: URL) {
        let didStart = url.startAccessingSecurityScopedResource()
        defer { if didStart { url.stopAccessingSecurityScopedResource() } }
        do {
            let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            settings.localFolderBookmark = bookmark
            settings.localFolderName = url.lastPathComponent
            addLog(SyncLogEntry(date: Date(), kind: .info, message: "Local folder set: \(url.lastPathComponent)"))
        } catch {
            addLog(SyncLogEntry(date: Date(), kind: .error, message: "Failed to save folder access: \(error.localizedDescription)"))
        }
    }

    func resolveLocalFolderURL() -> URL? {
        guard let bookmark = settings.localFolderBookmark else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
            return nil
        }
        if stale {
            // Cuba segarkan bookmark.
            let didStart = url.startAccessingSecurityScopedResource()
            defer { if didStart { url.stopAccessingSecurityScopedResource() } }
            if let newData = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                settings.localFolderBookmark = newData
            }
        }
        return url
    }
}

extension String {
    // Nama peranti selamat untuk nama fail.
    func safeFileName() -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = self.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }.reduce("") { String($0) + String($1) }
        let trimmed = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? "iphone" : trimmed
    }
}
