import Foundation

// Simpan tetapan biasa (bukan rahsia) dalam UserDefaults.
// SyncViewModel pegang salinan @Published sendiri supaya perubahan tetapan
// terus mengemas kini paparan.
final class SettingsStore {
    private let key = "filesync.settings.v1"

    func load() -> SyncSettings {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode(SyncSettings.self, from: data) {
            return decoded
        }
        return SyncSettings()
    }

    func save(_ settings: SyncSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}
