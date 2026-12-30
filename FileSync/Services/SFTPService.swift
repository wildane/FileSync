import Foundation
import NIOCore
import Citadel

// Servis SFTP. Guna Citadel (SwiftNIO SSH).
// Nota: kod ini ditulis untuk Citadel 0.9+ API. Semak README jika API berubah.
final class SFTPService {
    private var client: SSHClient?
    private var sftp: SFTPClient?

    struct RemoteEntry {
        let name: String
        let isDirectory: Bool
        let size: Int64
        let modifiedAt: Date?
    }

    // Sambung ke PC.
    func connect(host: String, port: Int, username: String, password: String?) async throws {
        let auth: SSHAuthenticationMethod
        if let key = SSHKeyManager.loadPrivateKey() {
            // Guna kunci Ed25519 (cara utama).
            auth = .ed25519(username: username, privateKey: key)
        } else if let password, !password.isEmpty {
            auth = .passwordBased(username: username, password: password)
        } else {
            throw SFTPServiceError.noAuthentication
        }

        // Untuk sambungan LAN peribadi Wildan, terima host key terus.
        // Nota: boleh diperketat dengan simpan host key pada versi akan datang.
        let sshClient = try await SSHClient.connect(
            host: host,
            port: port,
            authenticationMethod: auth,
            hostKeyValidator: .acceptAnything(),
            reconnect: .never
        )
        self.client = sshClient
        self.sftp = try await sshClient.openSFTP()
    }

    func close() async throws {
        try await sftp?.close()
        try await client?.close()
        sftp = nil
        client = nil
    }

    // Baca senarai folder kongsi dari /home/<user>/.filesync/share.txt.
    func readShareList(username: String) async throws -> [String] {
        let path = "/home/\(username)/.filesync/share.txt"
        let data = try await readFile(path: path)
        guard let text = String(data: data, encoding: .utf8) else {
            throw SFTPServiceError.invalidShareFile
        }
        // Satu path setiap baris. Abaikan kosong dan komen #.
        return text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    // Senarai kandungan folder jauh (tidak rekursif).
    func listDirectory(path: String) async throws -> [RemoteEntry] {
        guard let sftp else { throw SFTPServiceError.notConnected }
        let batches = try await sftp.listDirectory(atPath: path)
        var result: [RemoteEntry] = []
        for batch in batches {
            for item in batch.components {
                let name = item.filename
                if name == "." || name == ".." { continue }
                let isDir = isDirectory(attributes: item.attributes, longname: item.longname)
                let size = Int64(item.attributes.size ?? 0)
                let mtime = dateFrom(attributes: item.attributes)
                result.append(RemoteEntry(name: name, isDirectory: isDir, size: size, modifiedAt: mtime))
            }
        }
        return result
    }

    // Senarai rekursif semua fail dalam folder jauh.
    func listRecursive(root: String) async throws -> [FileMeta] {
        var metas: [FileMeta] = []
        try await walk(remotePath: root, relativePath: "", into: &metas)
        return metas
    }

    private func walk(remotePath: String, relativePath: String, into metas: inout [FileMeta]) async throws {
        let entries = try await listDirectory(path: remotePath)
        for entry in entries {
            // Abaikan fail tersembunyi sistem.
            if shouldIgnore(name: entry.name) { continue }
            let childRelative = relativePath.isEmpty ? entry.name : (relativePath as NSString).appendingPathComponent(entry.name)
            let childRemote = (remotePath as NSString).appendingPathComponent(entry.name)
            if entry.isDirectory {
                metas.append(FileMeta(relativePath: childRelative, isDirectory: true, size: 0, modifiedAt: entry.modifiedAt))
                try await walk(remotePath: childRemote, relativePath: childRelative, into: &metas)
            } else {
                metas.append(FileMeta(relativePath: childRelative, isDirectory: false, size: entry.size, modifiedAt: entry.modifiedAt))
            }
        }
    }

    // Muat turun fail jauh ke URL tempatan.
    func downloadFile(remotePath: String, to localURL: URL) async throws {
        let data = try await readFile(path: remotePath)
        try data.write(to: localURL, options: .atomic)
    }

    // Muat naik fail tempatan ke path jauh.
    func uploadFile(localURL: URL, to remotePath: String) async throws {
        let data = try Data(contentsOf: localURL)
        try await writeFile(path: remotePath, data: data)
    }

    // Tentukan sama ada entri ialah folder.
    // Citadel 0.12.x: guna permission bits (mod POSIX), dan longname sebagai sandaran.
    private func isDirectory(attributes: SFTPFileAttributes, longname: String) -> Bool {
        if let perm = attributes.permissions {
            let fileType = perm & 0o170000
            if fileType == 0o040000 { return true }
            if fileType != 0 { return false }
        }
        // Sandaran: format longname seperti "ls -l", huruf pertama 'd' untuk folder.
        if let first = longname.first {
            return first == "d"
        }
        return false
    }

    // Cipta folder jauh jika belum ada.
    func ensureRemoteDirectory(path: String) async throws {
        guard let sftp else { throw SFTPServiceError.notConnected }
        // Cipta secara berperingkat.
        let parts = path.split(separator: "/").map(String.init)
        var current = path.hasPrefix("/") ? "/" : ""
        for part in parts {
            if part.isEmpty { continue }
            current = (current as NSString).appendingPathComponent(part)
            do {
                let attrs = try await sftp.getAttributes(at: current)
                if isDirectory(attributes: attrs) { continue }
                if attrs.permissions == nil {
                    // Jenis tidak diketahui; anggap folder sedia ada.
                    continue
                }
                // Wujud tapi bukan folder.
                throw SFTPServiceError.pathIsNotDirectory(current)
            } catch let error as SFTPServiceError {
                throw error
            } catch {
                // Tidak wujud: cuba cipta.
                try await sftp.createDirectory(atPath: current)
            }
        }
    }

    // Semak sama ada fail jauh wujud.
    func remoteFileExists(path: String) async throws -> Bool {
        guard let sftp else { throw SFTPServiceError.notConnected }
        do {
            _ = try await sftp.getAttributes(at: path)
            return true
        } catch {
            return false
        }
    }

    // Baca fail penuh ke Data.
    func readFile(path: String) async throws -> Data {
        guard let sftp else { throw SFTPServiceError.notConnected }
        let buffer = try await sftp.withFile(filePath: path, flags: .read) { file -> ByteBuffer in
            try await file.readAll()
        }
        if let bytes = buffer.getBytes(at: buffer.readerIndex, length: buffer.readableBytes) {
            return Data(bytes)
        }
        return Data()
    }

    // Tulis Data ke fail jauh (ganti).
    func writeFile(path: String, data: Data) async throws {
        guard let sftp else { throw SFTPServiceError.notConnected }
        var buffer = ByteBufferAllocator().buffer(capacity: data.count)
        buffer.writeBytes(data)
        // Salin ke pemalar supaya closure @Sendable tidak tangkap pemboleh ubah boleh ubah.
        let payload = buffer
        // Buang fail lama jika ada, kemudian tulis baru.
        if try await remoteFileExists(path: path) {
            try? await sftp.remove(at: path)
        }
        try await sftp.withFile(filePath: path, flags: [.write, .create, .forceCreate]) { file in
            try await file.write(payload)
        }
    }

    // Dapatkan atribut fail jauh.
    func getAttributes(path: String) async throws -> FileMeta {
        guard let sftp else { throw SFTPServiceError.notConnected }
        let attrs = try await sftp.getAttributes(at: path)
        let name = (path as NSString).lastPathComponent
        return FileMeta(
            relativePath: name,
            isDirectory: isDirectory(attributes: attrs),
            size: Int64(attrs.size ?? 0),
            modifiedAt: dateFrom(attributes: attrs)
        )
    }

    private func dateFrom(attributes: SFTPFileAttributes) -> Date? {
        // Citadel 0.12.x: masa ubah disimpan dalam accessModificationTime.
        if let am = attributes.accessModificationTime {
            return am.modificationTime
        }
        return nil
    }

    // Tentukan sama ada atribut ialah folder (tanpa longname).
    private func isDirectory(attributes: SFTPFileAttributes) -> Bool {
        if let perm = attributes.permissions {
            let fileType = perm & 0o170000
            if fileType == 0o040000 { return true }
            if fileType != 0 { return false }
        }
        return false
    }

    private func shouldIgnore(name: String) -> Bool {
        // Abaikan fail tersembunyi sistem yang biasa.
        let ignored = [".DS_Store", ".Trash", ".Trashes"]
        if ignored.contains(name) { return true }
        // Abaikan fail metadata AppleDouble.
        if name.hasPrefix("._") { return true }
        return false
    }
}

enum SFTPServiceError: LocalizedError {
    case notConnected
    case noAuthentication
    case invalidShareFile
    case pathIsNotDirectory(String)

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Not connected to the PC."
        case .noAuthentication:
            return "No SSH key or password is set."
        case .invalidShareFile:
            return "The share.txt file is not valid UTF-8 text."
        case .pathIsNotDirectory(let path):
            return "Path exists but is not a folder: \(path)"
        }
    }
}
