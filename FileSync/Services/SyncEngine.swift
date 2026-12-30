import Foundation

// Enjin sync dua hala.
// Logik: banding fail tempatan dan jauh ikut saiz + masa ubah.
// Guna manifest sync lepas untuk kesan "dua-dua ubah".
final class SyncEngine {
    private let sftp: SFTPService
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

    init(sftp: SFTPService, localRoot: URL, remoteRoot: String, deviceName: String) {
        self.sftp = sftp
        self.localRoot = localRoot
        self.remoteRoot = remoteRoot
        self.deviceName = deviceName
        // Simpan manifest dalam Application Support.
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("FileSync", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Satu manifest per folder jauh (nama selamat).
        let safe = remoteRoot.replacingOccurrences(of: "/", with: "_")
        self.manifestURL = dir.appendingPathComponent("manifest_\(safe).json")
    }

    struct SyncResult {
        var logs: [SyncLogEntry] = []
        var conflicts: [ConflictItem] = []
    }

    func run(
        onLog: @escaping (SyncLogEntry) -> Void,
        onProgress: @escaping (String) -> Void
    ) async throws -> SyncResult {
        var result = SyncResult()
        var manifest = loadManifest()
        var newManifest: Manifest = [:]

        onProgress("Reading remote folder...")
        let remoteMetas = try await sftp.listRecursive(root: remoteRoot)
        onProgress("Reading local folder...")
        let localMetas = try listLocalRecursive(root: localRoot)

        let remoteMap = Dictionary(uniqueKeysWithValues: remoteMetas.map { ($0.relativePath, $0) })
        let localMap = Dictionary(uniqueKeysWithValues: localMetas.map { ($0.relativePath, $0) })

        // Semua path unik.
        var allPaths = Set(remoteMap.keys)
        allPaths.formUnion(localMap.keys)

        // Urus folder dulu supaya parent wujud.
        let sorted = allPaths.sorted()
        let folders = sorted.filter { (remoteMap[$0]?.isDirectory == true) || (localMap[$0]?.isDirectory == true) }
        let files = sorted.filter { !folders.contains($0) }

        // Cipta folder yang belum ada.
        for path in folders {
            let r = remoteMap[path]
            let l = localMap[path]
            let localURL = localRoot.appendingPathComponent(path, isDirectory: true)
            let remotePath = (remoteRoot as NSString).appendingPathComponent(path)

            if r?.isDirectory == true && l == nil {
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

            // Pastikan folder parent tempatan wujud.
            let parentLocal = localURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parentLocal, withIntermediateDirectories: true)
            // Pastikan folder parent jauh wujud.
            let parentRemote = (remotePath as NSString).deletingLastPathComponent
            try await sftp.ensureRemoteDirectory(path: parentRemote)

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
                    try await sftp.downloadFile(remotePath: remotePath, to: conflictURL)
                    let entry = SyncLogEntry(date: Date(), kind: .conflict, message: "Conflict: \(path) (kept both, PC copy saved as \(conflictName))")
                    result.logs.append(entry); onLog(entry)
                    // Jangan kemas kini manifest untuk path ini; tunggu pilihan pengguna.
                } else if remoteChanged {
                    // PC lebih baru: tarik.
                    try await sftp.downloadFile(remotePath: remotePath, to: localURL)
                    setLocalMTime(localURL, to: r.modifiedAt)
                    let entry = SyncLogEntry(date: Date(), kind: .pulled, message: "Pulled: \(path)")
                    result.logs.append(entry); onLog(entry)
                    newManifest[path] = record(from: r)
                } else if localChanged {
                    // Telefon lebih baru: hantar.
                    try await sftp.uploadFile(localURL: localURL, to: remotePath)
                    let entry = SyncLogEntry(date: Date(), kind: .pushed, message: "Pushed: \(path)")
                    result.logs.append(entry); onLog(entry)
                    newManifest[path] = record(from: l)
                } else {
                    // Tiada rekod lama, tapi kandungan berbeza.
                    // Anggap fail lebih baru menang (ikut mtime). Jika tiada mtime, anggap konflik.
                    let decision = decideByMTime(local: l, remote: r)
                    switch decision {
                    case .pull:
                        try await sftp.downloadFile(remotePath: remotePath, to: localURL)
                        setLocalMTime(localURL, to: r.modifiedAt)
                        let entry = SyncLogEntry(date: Date(), kind: .pulled, message: "Pulled (newer on PC): \(path)")
                        result.logs.append(entry); onLog(entry)
                        newManifest[path] = record(from: r)
                    case .push:
                        try await sftp.uploadFile(localURL: localURL, to: remotePath)
                        let entry = SyncLogEntry(date: Date(), kind: .pushed, message: "Pushed (newer on iPhone): \(path)")
                        result.logs.append(entry); onLog(entry)
                        newManifest[path] = record(from: l)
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
                        try await sftp.downloadFile(remotePath: remotePath, to: conflictURL)
                        let entry = SyncLogEntry(date: Date(), kind: .conflict, message: "Conflict: \(path) (kept both, PC copy saved as \(conflictName))")
                        result.logs.append(entry); onLog(entry)
                        // Tiada rekod manifest.
                    }
                }
            } else if let r, l == nil {
                // Hanya ada di PC: tarik.
                try await sftp.downloadFile(remotePath: remotePath, to: localURL)
                setLocalMTime(localURL, to: r.modifiedAt)
                let entry = SyncLogEntry(date: Date(), kind: .pulled, message: "Pulled (new): \(path)")
                result.logs.append(entry); onLog(entry)
                newManifest[path] = record(from: r)
            } else if let l, r == nil {
                // Hanya ada di telefon.
                if let last, !last.isDirectory {
                    // Dulu ada, sekarang hilang di PC: ikut polisi selamat, jangan padam.
                    // Hantar semula? Lebih selamat: anggap fail tempatan masih diperlukan.
                    // Kita pilih hantar semula supaya tiada kehilangan data.
                    try await sftp.uploadFile(localURL: localURL, to: remotePath)
                    let entry = SyncLogEntry(date: Date(), kind: .pushed, message: "Pushed (missing on PC): \(path)")
                    result.logs.append(entry); onLog(entry)
                    newManifest[path] = record(from: l)
                } else {
                    // Fail baru di telefon: hantar.
                    try await sftp.uploadFile(localURL: localURL, to: remotePath)
                    let entry = SyncLogEntry(date: Date(), kind: .pushed, message: "Pushed (new): \(path)")
                    result.logs.append(entry); onLog(entry)
                    newManifest[path] = record(from: l)
                }
            }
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
            let choice = resolutions[conflict.id] ?? .keepBoth
            let localURL = localRoot.appendingPathComponent(conflict.relativePath, isDirectory: false)
            let remotePath = (remoteRoot as NSString).appendingPathComponent(conflict.relativePath)
            let conflictURL = localRoot.appendingPathComponent(conflict.conflictName, isDirectory: false)

            switch choice {
            case .keepBoth:
                // Salinan PC sudah disimpan sebagai fail konflik. Kekalkan kedua-dua.
                // Muat naik versi tempatan sebagai nama asal juga? Versi tempatan masih di nama asal.
                // Untuk elak konflik berulang, rekod manifest ikut versi tempatan semasa.
                if let attrs = try? localFileMeta(url: localURL, relativePath: conflict.relativePath) {
                    // Hantar versi tempatan ke PC supaya kedua-dua ada versi "utama".
                    try await sftp.uploadFile(localURL: localURL, to: remotePath)
                    // Muat naik juga salinan konflik ke PC.
                    let remoteConflict = (remoteRoot as NSString).appendingPathComponent(conflict.conflictName)
                    if FileManager.default.fileExists(atPath: conflictURL.path) {
                        try await sftp.uploadFile(localURL: conflictURL, to: remoteConflict)
                    }
                    manifest[conflict.relativePath] = record(from: attrs)
                    onLog(SyncLogEntry(date: Date(), kind: .info, message: "Conflict kept both: \(conflict.relativePath)"))
                }
            case .useLocal:
                try await sftp.uploadFile(localURL: localURL, to: remotePath)
                // Buang fail konflik tempatan jika ada.
                try? FileManager.default.removeItem(at: conflictURL)
                // Buang juga di PC jika sempat dimuat naik sebelum ini (best effort).
                let remoteConflict = (remoteRoot as NSString).appendingPathComponent(conflict.conflictName)
                // Tidak semua server SFTP benarkan remove; abaikan ralat.
                // (Kita tidak panggil remove khusus untuk elak pergantungan API; fail konflik tidak bahaya.)
                _ = remoteConflict
                if let attrs = try? localFileMeta(url: localURL, relativePath: conflict.relativePath) {
                    manifest[conflict.relativePath] = record(from: attrs)
                }
                onLog(SyncLogEntry(date: Date(), kind: .pushed, message: "Conflict resolved (iPhone): \(conflict.relativePath)"))
            case .useRemote:
                // Guna salinan PC (yang sudah disimpan sebagai conflict file) atau muat turun semula.
                if FileManager.default.fileExists(atPath: conflictURL.path) {
                    try? FileManager.default.removeItem(at: localURL)
                    try FileManager.default.moveItem(at: conflictURL, to: localURL)
                } else {
                    try await sftp.downloadFile(remotePath: remotePath, to: localURL)
                }
                if let attrs = try? localFileMeta(url: localURL, relativePath: conflict.relativePath) {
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
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey], options: [], errorHandler: { _, _ in true }) else {
            return []
        }
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            if shouldIgnore(name: name) { continue }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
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
        let rootPath = root.standardizedFileURL.path
        let filePath = url.standardizedFileURL.path
        guard filePath.hasPrefix(rootPath) else { return url.lastPathComponent }
        var rel = String(filePath.dropFirst(rootPath.count))
        if rel.hasPrefix("/") { rel.removeFirst() }
        return rel
    }

    // MARK: - Compare

    private func isSame(_ a: FileMeta, _ b: FileMeta) -> Bool {
        guard a.size == b.size else { return false }
        return mtimeClose(a.modifiedAt, b.modifiedAt)
    }

    private func hasChanged(meta: FileMeta, record: ManifestRecord?) -> Bool {
        guard let record else { return false }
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
