import Foundation

// Logik folder dalam sandbox app (On My iPhone/FileSync = Documents app).
// Semua fungsi tulen supaya mudah diuji.
enum SandboxFolder {
    static let rootDisplayName = "On My iPhone/FileSync"

    // Nama folder sah: bukan kosong, tiada "/", bukan "." atau "..".
    static func isValidFolderName(_ raw: String) -> Bool {
        let name = cleanedFolderName(raw)
        guard !name.isEmpty else { return false }
        if name == "." || name == ".." { return false }
        if name.contains("/") || name.contains("\\") || name.contains("\0") { return false }
        return true
    }

    // Buang ruang di hujung nama folder.
    static func cleanedFolderName(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // URL berada dalam sandbox (root atau subfolder).
    static func isInsideSandbox(_ url: URL, documentsRoot: URL) -> Bool {
        let root = documentsRoot.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        if path == root { return true }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return path.hasPrefix(prefix)
    }

    // Selesaikan path sandbox tanpa bookmark. Pulang nil jika kosong atau di luar sandbox.
    static func resolveSandboxFolder(path: String?, documentsRoot: URL) -> URL? {
        guard let path, !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        guard isInsideSandbox(url, documentsRoot: documentsRoot) else { return nil }
        return url
    }

    // Nama paparan: "On My iPhone/FileSync" atau "On My iPhone/FileSync/<subfolder>".
    static func displayName(for url: URL, documentsRoot: URL) -> String {
        let root = documentsRoot.standardizedFileURL
        let target = url.standardizedFileURL
        if target.path == root.path { return rootDisplayName }
        let rootComps = root.pathComponents
        let comps = target.pathComponents
        if comps.count > rootComps.count, Array(comps.prefix(rootComps.count)) == rootComps {
            let rel = comps.dropFirst(rootComps.count).joined(separator: "/")
            return rootDisplayName + "/" + rel
        }
        return target.lastPathComponent
    }

    // Cipta subfolder dalam folder semasa. Pulang URL atau nil jika nama tidak sah / gagal.
    static func createFolder(named raw: String, in parent: URL) -> URL? {
        guard isValidFolderName(raw) else { return nil }
        let name = cleanedFolderName(raw)
        let url = parent.appendingPathComponent(name, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            return url
        } catch {
            return nil
        }
    }

    // Senarai subfolder dalam folder, disusun ikut nama.
    static func subfolders(in folder: URL) -> [URL] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return items.filter { url in
            let values = try? url.resourceValues(forKeys: Set(keys))
            return values?.isDirectory == true && values?.isSymbolicLink != true
        }.sorted {
            $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending
        }
    }
}
