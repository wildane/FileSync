import Foundation

// Simpan tetapan biasa (bukan rahsia) dalam UserDefaults.
final class SettingsStore: ObservableObject {
    @Published var settings: SyncSettings {
        didSet { save() }
    }

    private let key = "filesync.settings.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode(SyncSettings.self, from: data) {
            self.settings = decoded
        } else {
            self.settings = SyncSettings()
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}
