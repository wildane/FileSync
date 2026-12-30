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

    // Pengesahan sync pertama untuk pasangan folder baru.
    @Published var showFirstSyncAlert: Bool = false
    @Published var firstSyncLocalFiles: Int = 0
    @Published var firstSyncRemoteFiles: Int = 0
    private var firstSyncContinuation: CheckedContinuation<Bool, Never>?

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

    // Reset hanya perlu folder local dan folder remote dipilih.
    var canResetSyncRecord: Bool {
        let s = settings
        let hasLocal = s.localFolderBookmark != nil || !(s.localFolderPath ?? "").isEmpty
        return hasLocal && !s.remoteFolderPath.isEmpty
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

            let result = try await engine.runIfConfirmed(
                confirm: { [weak self] summary in
                    guard let self else { return false }
                    return await self.askFirstSyncConfirmation(summary)
                },
                onLog: { [weak self] entry in
                    Task { @MainActor in self?.addLog(entry) }
                },
                onProgress: { [weak self] text in
                    Task { @MainActor in self?.statusLine = text }
                }
            )

            guard let result else {
                await service.close()
                isBusy = false
                phase = .idle
                statusLine = "Sync cancelled."
                addLog(SyncLogEntry(date: Date(), kind: .info, message: "First sync cancelled. Nothing was changed."))
                return
            }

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

    // Tanya pengguna sebelum sync pertama untuk pasangan folder baru.
    @MainActor
    private func askFirstSyncConfirmation(_ summary: SyncEngine.FirstSyncSummary) async -> Bool {
        firstSyncLocalFiles = summary.localFiles
        firstSyncRemoteFiles = summary.remoteFiles
        statusLine = "Waiting for first sync confirmation..."
        showFirstSyncAlert = true
        return await withCheckedContinuation { continuation in
            firstSyncContinuation = continuation
        }
    }

    // Dipanggil oleh butang Cancel atau Sync pada alert.
    func resolveFirstSyncConfirmation(_ confirmed: Bool) {
        showFirstSyncAlert = false
        if !confirmed {
            statusLine = "Sync cancelled."
        }
        let continuation = firstSyncContinuation
        firstSyncContinuation = nil
        continuation?.resume(returning: confirmed)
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
        _ = setSandboxFolder(url: url)
        return url
    }

    // Pilih subfolder dalam sandbox app. Simpan path sahaja, tanpa bookmark.
    @discardableResult
    func setSandboxFolder(url: URL) -> Bool {
        let docs = appDocumentsURL
        guard let sandboxURL = SandboxFolder.resolveSandboxFolder(path: url.path, documentsRoot: docs) else {
            statusLine = "Folder is outside FileSync folder."
            addLog(SyncLogEntry(date: Date(), kind: .error, message: "Folder rejected (outside sandbox): \(url.path)"))
            return false
        }
        try? FileManager.default.createDirectory(at: sandboxURL, withIntermediateDirectories: true)
        let display = SandboxFolder.displayName(for: sandboxURL, documentsRoot: docs)
        var updated = settings
        updated.localFolderName = display
        updated.localFolderPath = sandboxURL.path
        updated.localFolderBookmark = nil
        settings = updated
        statusLine = "Local folder: \(display)"
        addLog(SyncLogEntry(date: Date(), kind: .info, message: "Using sandbox folder: \(sandboxURL.path)"))
        return true
    }

    // Simpan bookmark folder tempatan di luar sandbox (pilihan luar).
    @discardableResult
    func setLocalFolder(url: URL) -> Bool {
        let didStart = url.startAccessingSecurityScopedResource()
        defer { if didStart { url.stopAccessingSecurityScopedResource() } }

        let name = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
        var updated = settings
        updated.localFolderName = name
        updated.localFolderPath = url.path

        var bookmark: Data? = nil
        do {
            bookmark = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            addLog(SyncLogEntry(date: Date(), kind: .error, message: "Bookmark failed: \(error.localizedDescription). Trying fallback."))
            bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        }

        updated.localFolderBookmark = bookmark
        settings = updated
        statusLine = "Local folder: \(name)"
        addLog(SyncLogEntry(date: Date(), kind: .info, message: "Local folder saved: \(url.path)"))
        return true
    }

    // Buang rekod sync (manifest) untuk pasangan folder semasa sahaja.
    // Tiada fail di iPhone atau PC disentuh.
    @discardableResult
    func resetSyncRecord() -> Bool {
        let remote = settings.remoteFolderPath
        guard !remote.isEmpty else {
            statusLine = "Select a remote folder first."
            addLog(SyncLogEntry(date: Date(), kind: .error, message: "Reset failed: no remote folder selected."))
            return false
        }
        guard let localURL = resolveLocalFolderURL() else {
            statusLine = "Local folder is not accessible."
            addLog(SyncLogEntry(date: Date(), kind: .error, message: "Reset failed: no local folder selected."))
            return false
        }
        let removed = SyncEngine.resetManifest(localRoot: localURL, remoteRoot: remote)
        statusLine = "Sync record reset for this folder pair."
        addLog(SyncLogEntry(date: Date(), kind: .info, message: "Sync record reset for this folder pair."))
        addLog(SyncLogEntry(date: Date(), kind: .info, message: removed ? "Removed old manifest file." : "No old manifest file found."))
        return removed
    }

    func resolveLocalFolderURL() -> URL? {
        // Folder dalam sandbox (root atau subfolder) tidak perlu bookmark.
        // Ambil URL Documents semasa setiap kali supaya path container sentiasa betul.
        let docs = appDocumentsURL.standardizedFileURL
        if let sandboxURL = SandboxFolder.resolveSandboxFolder(path: settings.localFolderPath, documentsRoot: docs) {
            let target = sandboxURL.standardizedFileURL.path
            let root = docs.path
            let fresh: URL
            if target == root {
                fresh = docs
            } else {
                let prefix = root.hasSuffix("/") ? root : root + "/"
                let rel = target.hasPrefix(prefix) ? String(target.dropFirst(prefix.count)) : sandboxURL.lastPathComponent
                fresh = docs.appendingPathComponent(rel, isDirectory: true)
            }
            addLog(SyncLogEntry(date: Date(), kind: .info, message: "Using sandbox folder: \(fresh.path)"))
            return fresh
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
