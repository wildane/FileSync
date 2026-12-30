import Foundation

// Model untuk tetapan sambungan dan sync.
struct SyncSettings: Codable, Equatable {
    var host: String = ""
    var port: Int = 22
    var username: String = "wildan"
    // Path folder jauh yang dipilih (dari share.txt).
    var remoteFolderPath: String = ""
    // Bookmark data untuk folder tempatan yang dipilih pengguna.
    var localFolderBookmark: Data? = nil
    // Nama paparan folder tempatan.
    var localFolderName: String = ""
    // Fallback: path folder tempatan jika bookmark tidak dapat dibuat.
    var localFolderPath: String? = nil
    // Guna password jika ada (optional). Key tetap cara utama.
    var usePassword: Bool = false
}

// Satu entri log untuk dipapar di skrin.
struct SyncLogEntry: Identifiable, Equatable {
    enum Kind: String {
        case pulled = "Pulled"
        case pushed = "Pushed"
        case skipped = "Skipped"
        case conflict = "Conflict"
        case info = "Info"
        case error = "Error"
        case folder = "Folder"
        case deleted = "Deleted"
    }

    let id = UUID()
    let date: Date
    let kind: Kind
    let message: String
}

// Maklumat fail jauh/tempatan untuk perbandingan.
struct FileMeta: Equatable {
    let relativePath: String
    let isDirectory: Bool
    let size: Int64
    let modifiedAt: Date?
}

// Konflik: kedua-dua sisi berubah.
struct ConflictItem: Identifiable, Equatable {
    let id = UUID()
    let relativePath: String
    let localSize: Int64
    let remoteSize: Int64
    let localModifiedAt: Date?
    let remoteModifiedAt: Date?
    // Nama fail konflik yang akan dicipta.
    let conflictName: String
}

// Pilihan pengguna untuk konflik.
enum ConflictResolution: String, CaseIterable, Identifiable {
    case keepBoth = "Keep both"
    case useLocal = "Use iPhone version"
    case useRemote = "Use PC version"

    var id: String { rawValue }
}

// Status sync untuk UI.
enum SyncPhase: Equatable {
    case idle
    case connecting
    case readingRemoteList
    case comparing
    case syncing
    case done
    case failed(String)
}
