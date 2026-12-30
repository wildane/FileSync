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
            && (s.localFolderBookmark != nil || !(s.localFolderPath ?? "").isEmpty)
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

    // Folder Documents app sendiri. Tiada bookmark atau security scope diperlukan.
    var appDocumentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    // Tetapkan folder tempatan kepada Documents app. Sentiasa boleh diakses.
    @discardableResult
    func useAppDocumentsFolder() -> URL {
        let url = appDocumentsURL
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var updated = settings
        updated.localFolderName = "On My iPhone/FileSync"
        updated.localFolderPath = url.path
        updated.localFolderBookmark = nil
        settings = updated
        statusLine = "Local folder: On My iPhone/FileSync"
        addLog(SyncLogEntry(date: Date(), kind: .info, message: "Using app Documents folder: \(url.path)"))
        return url
    }

    // Simpan bookmark folder tempatan.
    // Log setiap langkah ke statusLine dan log supaya mudah disiasat.
    @discardableResult
    func setLocalFolder(url: URL) -> Bool {
        statusLine = "Folder selected: \(url.lastPathComponent)"
        addLog(SyncLogEntry(date: Date(), kind: .info, message: "Callback entered. URL: \(url.path)"))

        let didStart = url.startAccessingSecurityScopedResource()
        addLog(SyncLogEntry(date: Date(), kind: .info, message: "startAccessingSecurityScopedResource = \(didStart)"))
        defer { if didStart { url.stopAccessingSecurityScopedResource() } }

        let name = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
        var updated = settings
        updated.localFolderName = name
        updated.localFolderPath = url.path

        var bookmark: Data? = nil
        do {
            bookmark = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
            statusLine = "Bookmark created (.minimalBookmark): \(name)"
            addLog(SyncLogEntry(date: Date(), kind: .info, message: "Bookmark created with .minimalBookmark."))
        } catch {
            addLog(SyncLogEntry(date: Date(), kind: .error, message: "Bookmark with .minimalBookmark failed: \(error.localizedDescription). Trying empty options."))
            statusLine = "Bookmark failed (.minimalBookmark), trying fallback..."
            do {
                bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
                statusLine = "Bookmark created (fallback): \(name)"
                addLog(SyncLogEntry(date: Date(), kind: .info, message: "Bookmark created with empty options."))
            } catch {
                addLog(SyncLogEntry(date: Date(), kind: .error, message: "Bookmark fallback failed: \(error.localizedDescription). Saving path only."))
                statusLine = "Bookmark failed. Saving folder path only: \(name)"
            }
        }

        if let bookmark {
            updated.localFolderBookmark = bookmark
            statusLine = "Local folder saved: \(name)"
            addLog(SyncLogEntry(date: Date(), kind: .info, message: "Local folder saved with bookmark: \(url.path)"))
        } else {
            updated.localFolderBookmark = nil
            statusLine = "Local folder saved (path only): \(name)"
            addLog(SyncLogEntry(date: Date(), kind: .error, message: "Local folder saved as path only: \(url.path). Access may need to be granted again after restart."))
        }

        // Tetapkan seluruh struct supaya didSet menyimpan ke SettingsStore.
        settings = updated
        addLog(SyncLogEntry(date: Date(), kind: .info, message: "Settings saved. localFolderName = \(settings.localFolderName)"))
        return true
    }

    func resolveLocalFolderURL() -> URL? {
        // Folder Documents app tidak perlu bookmark.
        let docs = appDocumentsURL
        if let path = settings.localFolderPath, !path.isEmpty,
           URL(fileURLWithPath: path).standardizedFileURL == docs.standardizedFileURL {
            addLog(SyncLogEntry(date: Date(), kind: .info, message: "Using app Documents folder: \(docs.path)"))
            return docs
        }

        if let bookmark = settings.localFolderBookmark {
            var stale = false
            if let url = resolveBookmark(bookmark, stale: &stale) {
                addLog(SyncLogEntry(date: Date(), kind: .info, message: "Resolved folder bookmark: \(url.path) (stale: \(stale))"))
                if stale {
                    // Cuba segarkan bookmark selepas dapat akses.
                    let didStart = url.startAccessingSecurityScopedResource()
                    defer { if didStart { url.stopAccessingSecurityScopedResource() } }
                    if let newData = try? makeBookmark(for: url) {
                        var updated = settings
                        updated.localFolderBookmark = newData
                        updated.localFolderPath = url.path
                        settings = updated
                        addLog(SyncLogEntry(date: Date(), kind: .info, message: "Refreshed stale folder bookmark."))
                    }
                }
                return url
            }
            addLog(SyncLogEntry(date: Date(), kind: .error, message: "Failed to resolve folder bookmark."))
        }

        if let path = settings.localFolderPath, !path.isEmpty {
            addLog(SyncLogEntry(date: Date(), kind: .info, message: "Using fallback folder path: \(path)"))
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    // Buat bookmark. Folder dari Files app (cth. On My iPhone) perlukan
    // minimalBookmark; sesetengah penyedia fail provider hanya terima options kosong.
    private func makeBookmark(for url: URL) throws -> Data {
        do {
            return try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            return try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        }
    }

    private func resolveBookmark(_ data: Data, stale: inout Bool) -> URL? {
        if let url = try? URL(resolvingBookmarkData: data, options: .withoutUI, relativeTo: nil, bookmarkDataIsStale: &stale) {
            return url
        }
        stale = false
        return try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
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
