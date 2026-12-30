import Foundation

// Enjin sync dua hala.
// Logik: banding fail tempatan dan jauh ikut saiz + masa ubah.
// Guna manifest sync lepas untuk kesan "dua-dua ubah".
final class SyncEngine {
    private let sftp: any RemoteFileService
    private let localRoot: URL
    private let remoteRoot: String
    private let manifestURL: URL
    private let deviceName: String

    // Manifest: relativePath -> rekod terakhir yang disync.
    struct ManifestRecord: Codable, Equatable {
        let size: Int64
        let mtime: Double? // epoch seconds
        let isDirectory: Bool
    }

    typealias Manifest = [String: ManifestRecord]

    init(sftp: any RemoteFileService, localRoot: URL, remoteRoot: String, deviceName: String, manifestDirectory: URL? = nil) {
        self.sftp = sftp
        self.localRoot = localRoot
        self.remoteRoot = remoteRoot
        self.deviceName = deviceName
        // Simpan manifest dalam Application Support (atau folder ujian).
        let dir: URL
        if let manifestDirectory {
            dir = manifestDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            dir = appSupport.appendingPathComponent("FileSync", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Satu manifest per pasangan folder (local + remote).
        self.manifestURL = Self.manifestFileURL(localRoot: localRoot, remoteRoot: remoteRoot, directory: dir)
    }

    // MARK: - Manifest lokasi

    // Folder Application Support/FileSync untuk manifest.
    static func defaultManifestDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("FileSync", isDirectory: true)
    }

    // Nama fail manifest ikut PASANGAN folder: path local + path remote.
    // Setiap pasangan mula dengan rekod sendiri. Tukar salah satu folder = pasangan baru.
    static func manifestFileURL(localRoot: URL, remoteRoot: String, directory: URL? = nil) -> URL {
        let dir = directory ?? defaultManifestDirectory()
        let localPath = localRoot.standardizedFileURL.path
        var remote = remoteRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        while remote.count > 1 && remote.hasSuffix("/") {
            remote.removeLast()
        }
        let raw = localPath + "|" + remote
        let safeLocal = safePart(localRoot.standardizedFileURL.lastPathComponent, fallback: "local")
        let safeRemote = safePart(remote, fallback: "remote")
        let hash = stableHash(raw)
        return dir.appendingPathComponent("manifest_\(safeLocal)_\(safeRemote)_\(hash).json")
    }

    // Semak sama ada manifest sudah wujud untuk pasangan folder ini.
    static func hasManifest(localRoot: URL, remoteRoot: String, directory: URL? = nil) -> Bool {
        let url = manifestFileURL(localRoot: localRoot, remoteRoot: remoteRoot, directory: directory)
        return FileManager.default.fileExists(atPath: url.path)
    }

    // Buang fail manifest untuk pasangan folder ini sahaja. Tiada fail sync disentuh.
    @discardableResult
    static func resetManifest(localRoot: URL, remoteRoot: String, directory: URL? = nil) -> Bool {
        let url = manifestFileURL(localRoot: localRoot, remoteRoot: remoteRoot, directory: directory)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            return false
        }
    }

    // Bahagian nama fail yang selamat (huruf, angka, - dan _ sahaja), dipendekkan.
    private static func safePart(_ text: String, fallback: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = text.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }.reduce("") { $0 + String($1) }
        let trimmed = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        let base = trimmed.isEmpty ? fallback : trimmed
        return String(base.prefix(24))
    }

    // Hash stabil 64-bit (FNV-1a) untuk bezakan pasangan folder.
    static func stableHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }

    struct SyncResult {
        var logs: [SyncLogEntry] = []
        var conflicts: [ConflictItem] = []
    }

    // Ringkasan sebelum sync pertama untuk pasangan folder baru.
    struct FirstSyncSummary: Equatable {
        let hasManifest: Bool
        let localFiles: Int
        let remoteFiles: Int
        var needsConfirmation: Bool { !hasManifest }
    }

    // Semak manifest dan kira fail di kedua-dua sisi jika pasangan baru.
    func firstSyncSummary() async throws -> FirstSyncSummary {
        let manifestDir = manifestURL.deletingLastPathComponent()
        let exists = Self.hasManifest(localRoot: localRoot, remoteRoot: remoteRoot, directory: manifestDir)
        if exists {
            return FirstSyncSummary(hasManifest: true, localFiles: 0, remoteFiles: 0)
        }
        let localCount = try listLocalRecursive(root: localRoot).filter { !$0.isDirectory }.count
        let remoteMetas = try await sftp.listRecursive(root: remoteRoot)
        let remoteCount = remoteMetas.filter { !$0.isDirectory }.count
        return FirstSyncSummary(hasManifest: false, localFiles: localCount, remoteFiles: remoteCount)
    }

    // Jalankan sync. Jika pasangan folder baru, minta pengesahan dahulu.
    // Pulang nil jika pengguna membatalkan; tiada fail ditulis atau dipadam.
    func runIfConfirmed(
        confirm: (FirstSyncSummary) async -> Bool,
        onLog: @escaping (SyncLogEntry) -> Void,
        onProgress: @escaping (String) -> Void
    ) async throws -> SyncResult? {
        let summary = try await firstSyncSummary()
        if summary.needsConfirmation {
            let ok = await confirm(summary)
            guard ok else { return nil }
        }
        return try await run(onLog: onLog, onProgress: onProgress)
    }

    func run(
        onLog: @escaping (SyncLogEntry) -> Void,
        onProgress: @escaping (String) -> Void
    ) async throws -> SyncResult {
        var result = SyncResult()
        let manifest = loadManifest()
        var newManifest: Manifest = [:]

        onProgress("Reading remote folder...")
        let remoteMetas = try await sftp.listRecursive(root: remoteRoot)
        onProgress("Reading local folder...")
        let localMetas = try listLocalRecursive(root: localRoot)

        // Tolak path yang boleh keluar dari folder akar (path traversal).
        for meta in remoteMetas + localMetas {
            guard isSafeRelativePath(meta.relativePath) else {
                throw SyncEngineError.invalidPath(meta.relativePath)
            }
        }

        let remoteMap = Dictionary(uniqueKeysWithValues: remoteMetas.map { ($0.relativePath, $0) })
        let localMap = Dictionary(uniqueKeysWithValues: localMetas.map { ($0.relativePath, $0) })

        // Semua path unik.
        var allPaths = Set(remoteMap.keys)
        allPaths.formUnion(localMap.keys)

        // Urus folder dulu supaya parent wujud.
        let sorted = allPaths.sorted()
        let folderPaths = Set(sorted.filter { (remoteMap[$0]?.isDirectory == true) || (localMap[$0]?.isDirectory == true) })
        let folders = sorted.filter { folderPaths.contains($0) }
        let files = sorted.filter { !folderPaths.contains($0) }

        do {
            // Cipta folder yang belum ada.
            for path in folders {
                let r = remoteMap[path]
                let l = localMap[path]
                let localURL = localRoot.appendingPathComponent(path, isDirectory: true)
                let remotePath = (remoteRoot as NSString).appendingPathComponent(path)

                // Nama sama tetapi satu folder dan satu fail: log dan langkau.
                if let r, let l, r.isDirectory != l.isDirectory {
                    appendLog("Name conflict: folder and file share name: \(path). Skipped.", kind: .conflict, result: &result, onLog: onLog)
                    continue
                }

                if r?.isDirectory == true && l == nil {
                    // Jangan tulis folder ke atas fail tempatan yang sudah wujud.
                    if FileManager.default.fileExists(atPath: localURL.path) && !isLocalDirectory(at: localURL) {
                        appendLog("Name conflict: local file has same name as remote folder: \(path). Skipped.", kind: .conflict, result: &result, onLog: onLog)
                        continue
                    }
                    appendLog("Pulling folder: \(path)", result: &result, onLog: onLog)
                    try FileManager.default.createDirectory(at: localURL, withIntermediateDirectories: true)
                    let entry = SyncLogEntry(date: Date(), kind: .folder, message: "Created local folder: \(path)")
                    result.logs.append(entry); onLog(entry)
                } else if l?.isDirectory == true && r == nil {
                    try await sftp.ensureRemoteDirectory(path: remotePath)
                    let entry = SyncLogEntry(date: Date(), kind: .folder, message: "Created remote folder: \(path)")
                    result.logs.append(entry); onLog(entry)
                }
                // Rekod folder dalam manifest.
                newManifest[path] = ManifestRecord(size: 0, mtime: nil, isDirectory: true)
            }

            // Proses fail.
            for path in files {
                let r = remoteMap[path]
                let l = localMap[path]

                // Abaikan jika salah satu sisi ialah folder (jarang, tapi selamat).
                if r?.isDirectory == true || l?.isDirectory == true { continue }

                let localURL = localRoot.appendingPathComponent(path, isDirectory: false)
                let remotePath = (remoteRoot as NSString).appendingPathComponent(path)

                // Jangan sekali-kali tulis fail ke path yang ialah folder tempatan.
                if isLocalDirectory(at: localURL) {
                    appendLog("Name conflict: local folder has same name as remote file: \(path). Skipped.", kind: .conflict, result: &result, onLog: onLog)
                    continue
                }
                // Jika ada fail tempatan pada laluan parent, langkau fail ini.
                if hasLocalFileInParentPath(path) {
                    appendLog("Name conflict: local parent path is a file: \(path). Skipped.", kind: .conflict, result: &result, onLog: onLog)
                    continue
                }

                // Pastikan folder parent tempatan wujud.
                let parentLocal = localURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: parentLocal, withIntermediateDirectories: true)
                // Pastikan folder parent jauh wujud. Jika gagal, langkau fail ini.
                let parentRemote = (remotePath as NSString).deletingLastPathComponent
                do {
                    try await sftp.ensureRemoteDirectory(path: parentRemote)
                } catch {
                    appendLog("Name conflict: remote parent path is not a folder: \(path). Skipped.", kind: .conflict, result: &result, onLog: onLog)
                    continue
                }

                let last = manifest[path]

                if let l, let r {
                    // Kedua-dua wujud.
                    let localChanged = hasChanged(meta: l, record: last)
                    let remoteChanged = hasChanged(meta: r, record: last)
                    let sameNow = isSame(l, r)

                    if sameNow {
                        let entry = SyncLogEntry(date: Date(), kind: .skipped, message: "Same: \(path)")
                        result.logs.append(entry); onLog(entry)
                        newManifest[path] = record(from: r)
                    } else if localChanged && remoteChanged {
                        // Dua-dua ubah: konflik.
                        let conflictName = makeConflictName(for: path)
                        let conflict = ConflictItem(
                            relativePath: path,
                            localSize: l.size,
                            remoteSize: r.size,
                            localModifiedAt: l.modifiedAt,
                            remoteModifiedAt: r.modifiedAt,
                            conflictName: conflictName
                        )
                        result.conflicts.append(conflict)
                        // Simpan salinan jauh sebagai fail konflik di telefon (jangan timpa).
                        let conflictURL = localRoot.appendingPathComponent(conflictName, isDirectory: false)
                        try FileManager.default.createDirectory(at: conflictURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                        logPullingFile(path, size: r.size, result: &result, onLog: onLog)
                        try await sftp.downloadFile(remotePath: remotePath, to: conflictURL)
                        let entry = SyncLogEntry(date: Date(), kind: .conflict, message: "Conflict: \(path) (kept both, PC copy saved as \(conflictName))")
                        result.logs.append(entry); onLog(entry)
                        // Jangan kemas kini manifest untuk path ini; tunggu pilihan pengguna.
                    } else if remoteChanged {
                        // PC lebih baru: tarik.
                        logPullingFile(path, size: r.size, result: &result, onLog: onLog)
                        try await sftp.downloadFile(remotePath: remotePath, to: localURL)
                        setLocalMTime(localURL, to: r.modifiedAt)
                        let entry = SyncLogEntry(date: Date(), kind: .pulled, message: "Pulled: \(path)")
                        result.logs.append(entry); onLog(entry)
                        newManifest[path] = record(from: r)
                    } else if localChanged {
                        // Telefon lebih baru: hantar.
                        try await uploadAndRecord(localURL: localURL, localMeta: l, remotePath: remotePath, into: &newManifest, path: path)
                        let entry = SyncLogEntry(date: Date(), kind: .pushed, message: "Pushed: \(path)")
                        result.logs.append(entry); onLog(entry)
                    } else {
                        // Tiada rekod lama, tapi kandungan berbeza.
                        // Anggap fail lebih baru menang (ikut mtime). Jika tiada mtime, anggap konflik.
                        let decision = decideByMTime(local: l, remote: r)
                        switch decision {
                        case .pull:
                            logPullingFile(path, size: r.size, result: &result, onLog: onLog)
                            try await sftp.downloadFile(remotePath: remotePath, to: localURL)
                            setLocalMTime(localURL, to: r.modifiedAt)
                            let entry = SyncLogEntry(date: Date(), kind: .pulled, message: "Pulled (newer on PC): \(path)")
                            result.logs.append(entry); onLog(entry)
                            newManifest[path] = record(from: r)
                        case .push:
                            try await uploadAndRecord(localURL: localURL, localMeta: l, remotePath: remotePath, into: &newManifest, path: path)
                            let entry = SyncLogEntry(date: Date(), kind: .pushed, message: "Pushed (newer on iPhone): \(path)")
                            result.logs.append(entry); onLog(entry)
                        case .conflict:
                            let conflictName = makeConflictName(for: path)
                            let conflict = ConflictItem(
                                relativePath: path,
                                localSize: l.size,
                                remoteSize: r.size,
                                localModifiedAt: l.modifiedAt,
                                remoteModifiedAt: r.modifiedAt,
                                conflictName: conflictName
                            )
                            result.conflicts.append(conflict)
                            let conflictURL = localRoot.appendingPathComponent(conflictName, isDirectory: false)
                            try FileManager.default.createDirectory(at: conflictURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                            try await sftp.downloadFile(remotePath: remotePath, to: conflictURL)
                            let entry = SyncLogEntry(date: Date(), kind: .conflict, message: "Conflict: \(path) (kept both, PC copy saved as \(conflictName))")
                            result.logs.append(entry); onLog(entry)
                            // Tiada rekod manifest.
                        }
                    }
                } else if let r, l == nil {
                    // Hanya ada di PC, tiada di telefon.
                    if let last, !last.isDirectory {
                        // Fail wujud dalam manifest lepas.
                        if hasChanged(meta: r, record: last) {
                            // Fail berubah di PC: jangan padam. Tarik balik ke telefon.
                            logPullingFile(path, size: r.size, result: &result, onLog: onLog)
                            try await sftp.downloadFile(remotePath: remotePath, to: localURL)
                            setLocalMTime(localURL, to: r.modifiedAt)
                            let entry = SyncLogEntry(date: Date(), kind: .pulled, message: "Pulled (changed on PC, not deleted): \(path)")
                            result.logs.append(entry); onLog(entry)
                            newManifest[path] = record(from: r)
                        } else {
                            // Fail tidak berubah: dianggap dipadam di telefon.
                            try await sftp.deleteRemoteFile(path: remotePath)
                            let entry = SyncLogEntry(date: Date(), kind: .deleted, message: "Deleted (removed on iPhone): \(path)")
                            result.logs.append(entry); onLog(entry)
                            // Jangan masukkan path dalam manifest baru.
                        }
                    } else {
                        // Fail baru di PC: tarik.
                        logPullingFile(path, size: r.size, result: &result, onLog: onLog)
                        try await sftp.downloadFile(remotePath: remotePath, to: localURL)
                        setLocalMTime(localURL, to: r.modifiedAt)
                        let entry = SyncLogEntry(date: Date(), kind: .pulled, message: "Pulled (new): \(path)")
                        result.logs.append(entry); onLog(entry)
                        newManifest[path] = record(from: r)
                    }
                } else if let l, r == nil {
                    // Hanya ada di telefon, tiada di PC.
                    if let last, !last.isDirectory {
                        // Fail wujud dalam manifest lepas.
                        if hasChanged(meta: l, record: last) {
                            // Fail berubah di telefon: jangan padam. Hantar balik.
                            try await uploadAndRecord(localURL: localURL, localMeta: l, remotePath: remotePath, into: &newManifest, path: path)
                            let entry = SyncLogEntry(date: Date(), kind: .pushed, message: "Pushed (changed on iPhone, not deleted): \(path)")
                            result.logs.append(entry); onLog(entry)
                        } else {
                            // Fail tidak berubah: dianggap dipadam di PC.
                            try FileManager.default.removeItem(at: localURL)
                            let entry = SyncLogEntry(date: Date(), kind: .deleted, message: "Deleted (removed on PC): \(path)")
                            result.logs.append(entry); onLog(entry)
                            // Jangan masukkan path dalam manifest baru.
                        }
                    } else {
                        // Fail baru di telefon: hantar.
                        try await uploadAndRecord(localURL: localURL, localMeta: l, remotePath: remotePath, into: &newManifest, path: path)
                        let entry = SyncLogEntry(date: Date(), kind: .pushed, message: "Pushed (new): \(path)")
                        result.logs.append(entry); onLog(entry)
                    }
                }
            }
        } catch {
            // Simpan kemajuan manifest supaya fail yang sudah siap tidak berulang.
            saveManifest(newManifest)
            throw error
        }

        // Kekalkan rekod lama untuk path konflik (supaya next sync masih tahu).
        for conflict in result.conflicts {
            if let old = manifest[conflict.relativePath] {
                newManifest[conflict.relativePath] = old
            }
        }

        saveManifest(newManifest)
        return result
    }

    // Selesaikan konflik ikut pilihan pengguna.
    func resolveConflicts(_ conflicts: [ConflictItem], resolutions: [UUID: ConflictResolution], onLog: @escaping (SyncLogEntry) -> Void) async throws {
        var manifest = loadManifest()
        for conflict in conflicts {
            guard isSafeRelativePath(conflict.relativePath) else {
                throw SyncEngineError.invalidPath(conflict.relativePath)
            }
            guard isSafeRelativePath(conflict.conflictName) else {
                throw SyncEngineError.invalidPath(conflict.conflictName)
            }
            let choice = resolutions[conflict.id] ?? .keepBoth
            let localURL = localRoot.appendingPathComponent(conflict.relativePath, isDirectory: false)
            let remotePath = (remoteRoot as NSString).appendingPathComponent(conflict.relativePath)
            let conflictURL = localRoot.appendingPathComponent(conflict.conflictName, isDirectory: false)
            let remoteConflict = (remoteRoot as NSString).appendingPathComponent(conflict.conflictName)

            switch choice {
            case .keepBoth:
                // Salinan PC sudah disimpan sebagai fail konflik. Kekalkan kedua-dua.
                // Hantar versi tempatan ke PC sebagai nama asal.
                if let attrs = try? localFileMeta(url: localURL, relativePath: conflict.relativePath) {
                    try await sftp.uploadFile(localURL: localURL, to: remotePath)
                    // Muat naik juga salinan konflik ke PC.
                    if FileManager.default.fileExists(atPath: conflictURL.path) {
                        try await sftp.uploadFile(localURL: conflictURL, to: remoteConflict)
                    }
                    manifest[conflict.relativePath] = try await recordAfterUpload(localURL: localURL, localMeta: attrs, remotePath: remotePath)
                    onLog(SyncLogEntry(date: Date(), kind: .info, message: "Conflict kept both: \(conflict.relativePath)"))
                }
            case .useLocal:
                if let attrs = try? localFileMeta(url: localURL, relativePath: conflict.relativePath) {
                    let rec = try await recordAfterUpload(localURL: localURL, localMeta: attrs, remotePath: remotePath)
                    manifest[conflict.relativePath] = rec
                } else {
                    try await sftp.uploadFile(localURL: localURL, to: remotePath)
                }
                // Buang fail konflik tempatan jika ada.
                try? FileManager.default.removeItem(at: conflictURL)
                // Fail konflik di PC (jika ada) dibiarkan; ia tidak bahaya.
                onLog(SyncLogEntry(date: Date(), kind: .pushed, message: "Conflict resolved (iPhone): \(conflict.relativePath)"))
            case .useRemote:
                // Guna salinan PC (yang sudah disimpan sebagai conflict file) atau muat turun semula.
                if FileManager.default.fileExists(atPath: conflictURL.path) {
                    try? FileManager.default.removeItem(at: localURL)
                    try FileManager.default.moveItem(at: conflictURL, to: localURL)
                } else {
                    let remoteAttrs = try? await sftp.getAttributes(path: remotePath)
                    onLog(SyncLogEntry(date: Date(), kind: .info, message: "Pulling file: \(conflict.relativePath) (\(remoteAttrs?.size ?? 0) bytes)"))
                    try await sftp.downloadFile(remotePath: remotePath, to: localURL)
                }
                if let remote = try? await sftp.getAttributes(path: remotePath) {
                    setLocalMTime(localURL, to: remote.modifiedAt)
                    manifest[conflict.relativePath] = record(from: remote)
                } else if let attrs = try? localFileMeta(url: localURL, relativePath: conflict.relativePath) {
                    manifest[conflict.relativePath] = record(from: attrs)
                }
                onLog(SyncLogEntry(date: Date(), kind: .pulled, message: "Conflict resolved (PC): \(conflict.relativePath)"))
            }
        }
        saveManifest(manifest)
    }

    // MARK: - Local

    private func listLocalRecursive(root: URL) throws -> [FileMeta] {
        var result: [FileMeta] = []
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey], options: [], errorHandler: { _, _ in true }) else {
            return []
        }
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            if shouldIgnore(name: name) { continue }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
            if values?.isSymbolicLink == true { continue }
            let isDir = values?.isDirectory ?? false
            let rel = relativePath(from: root, to: url)
            if rel.isEmpty { continue }
            let size = Int64(values?.fileSize ?? 0)
            let mtime = values?.contentModificationDate
            result.append(FileMeta(relativePath: rel, isDirectory: isDir, size: isDir ? 0 : size, modifiedAt: mtime))
        }
        return result
    }

    private func localFileMeta(url: URL, relativePath: String) throws -> FileMeta {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
        return FileMeta(
            relativePath: relativePath,
            isDirectory: values.isDirectory ?? false,
            size: Int64(values.fileSize ?? 0),
            modifiedAt: values.contentModificationDate
        )
    }

    private func relativePath(from root: URL, to url: URL) -> String {
        let rootComponents = root.standardizedFileURL.pathComponents
        let fileComponents = url.standardizedFileURL.pathComponents
        guard fileComponents.count > rootComponents.count,
              Array(fileComponents.prefix(rootComponents.count)) == rootComponents else {
            return ""
        }
        return fileComponents.dropFirst(rootComponents.count).joined(separator: "/")
    }

    // Semak path relatif selamat: tiada "..", tiada "/" di awal, tiada komponen kosong.
    private func isSafeRelativePath(_ path: String) -> Bool {
        if path.isEmpty || path.hasPrefix("/") { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        for component in components {
            if component.isEmpty || component == "." || component == ".." {
                return false
            }
        }
        return true
    }

    // MARK: - Log bantuan

    private func appendLog(_ message: String, kind: SyncLogEntry.Kind = .info, result: inout SyncResult, onLog: (SyncLogEntry) -> Void) {
        let entry = SyncLogEntry(date: Date(), kind: kind, message: message)
        result.logs.append(entry)
        onLog(entry)
    }

    private func logPullingFile(_ path: String, size: Int64, result: inout SyncResult, onLog: (SyncLogEntry) -> Void) {
        appendLog("Pulling file: \(path) (\(size) bytes)", result: &result, onLog: onLog)
    }

    private func isLocalDirectory(at url: URL) -> Bool {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) {
            return isDir.boolValue
        }
        return false
    }

    // Semak laluan parent tempatan: pulang true jika ada fail (bukan folder) di situ.
    private func hasLocalFileInParentPath(_ relativePath: String) -> Bool {
        let comps = relativePath.split(separator: "/")
        guard comps.count > 1 else { return false }
        var url = localRoot
        for comp in comps.dropLast() {
            url = url.appendingPathComponent(String(comp), isDirectory: true)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue {
                return true
            }
        }
        return false
    }

    // MARK: - Compare

    private func isSame(_ a: FileMeta, _ b: FileMeta) -> Bool {
        guard a.size == b.size else { return false }
        return mtimeClose(a.modifiedAt, b.modifiedAt)
    }

    private func hasChanged(meta: FileMeta, record: ManifestRecord?) -> Bool {
        guard let record else { return false }
        if record.isDirectory != meta.isDirectory { return true }
        if meta.size != record.size { return true }
        let metaSec = meta.modifiedAt?.timeIntervalSince1970
        if let metaSec, let recSec = record.mtime {
            return abs(metaSec - recSec) > 2.0
        }
        // Jika tiada masa, beza saiz sudah disemak.
        return false
    }

    private func mtimeClose(_ a: Date?, _ b: Date?) -> Bool {
        switch (a, b) {
        case let (a?, b?):
            return abs(a.timeIntervalSince1970 - b.timeIntervalSince1970) <= 2.0
        case (nil, nil):
            return true
        default:
            // Jika satu ada masa dan satu tiada, anggap tidak sama.
            return false
        }
    }

    private enum MTimeDecision { case pull, push, conflict }

    private func decideByMTime(local: FileMeta, remote: FileMeta) -> MTimeDecision {
        guard let lm = local.modifiedAt?.timeIntervalSince1970 else { return .conflict }
        guard let rm = remote.modifiedAt?.timeIntervalSince1970 else { return .conflict }
        if abs(lm - rm) <= 2.0 { return local.size == remote.size ? .pull : .conflict }
        return lm > rm ? .push : .pull
    }

    private func record(from meta: FileMeta) -> ManifestRecord {
        ManifestRecord(size: meta.size, mtime: meta.modifiedAt?.timeIntervalSince1970, isDirectory: meta.isDirectory)
    }

    // Hantar fail ke PC, kemudian samakan masa ubah tempatan dengan masa ubah
    // fail jauh supaya sync seterusnya tidak mengulang muat naik/muat turun.
    private func recordAfterUpload(localURL: URL, localMeta: FileMeta, remotePath: String) async throws -> ManifestRecord {
        try await sftp.uploadFile(localURL: localURL, to: remotePath)
        if let remote = try? await sftp.getAttributes(path: remotePath) {
            setLocalMTime(localURL, to: remote.modifiedAt)
            return record(from: remote)
        }
        return record(from: localMeta)
    }

    private func uploadAndRecord(localURL: URL, localMeta: FileMeta, remotePath: String, into manifest: inout Manifest, path: String) async throws {
        manifest[path] = try await recordAfterUpload(localURL: localURL, localMeta: localMeta, remotePath: remotePath)
    }

    private func makeConflictName(for path: String) -> String {
        let ns = path as NSString
        let ext = ns.pathExtension
        let base = ns.deletingPathExtension
        let stamp = Self.conflictStamp()
        let suffix = "conflict-\(deviceName)-\(stamp)"
        if ext.isEmpty {
            return "\(base).\(suffix)"
        }
        return "\(base).\(suffix).\(ext)"
    }

    private static func conflictStamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: Date())
    }

    private func shouldIgnore(name: String) -> Bool {
        let ignored = [".DS_Store", ".Trash", ".Trashes"]
        if ignored.contains(name) { return true }
        if name.hasPrefix("._") { return true }
        return false
    }

    private func setLocalMTime(_ url: URL, to date: Date?) {
        guard let date else { return }
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    // MARK: - Manifest

    private func loadManifest() -> Manifest {
        guard let data = try? Data(contentsOf: manifestURL) else { return [:] }
        return (try? JSONDecoder().decode(Manifest.self, from: data)) ?? [:]
    }

    private func saveManifest(_ manifest: Manifest) {
        guard let data = try? JSONEncoder().encode(manifest) else { return }
        try? data.write(to: manifestURL, options: .atomic)
    }
}

enum SyncEngineError: LocalizedError {
    case invalidPath(String)

    var errorDescription: String? {
        switch self {
        case .invalidPath(let path):
            return "Invalid relative path: \(path)"
        }
    }
}
