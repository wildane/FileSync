import UIKit
import UniformTypeIdentifiers

// Pemilih folder menggunakan UIKit terus (tanpa sheet SwiftUI).
// Coordinator disimpan kuat oleh singleton ini supaya delegate tidak dilepaskan.
@MainActor
final class FolderPickerPresenter: NSObject, UIDocumentPickerDelegate {
    static let shared = FolderPickerPresenter()

    private var onPick: ((URL) -> Void)?
    private var onCancel: (() -> Void)?
    private var onLog: ((String, Bool) -> Void)?
    private var picker: UIDocumentPickerViewController?
    private var isPresenting = false

    private override init() {
        super.init()
    }

    // Cari view controller teratas dari UIWindow aktif.
    static func topViewController() -> UIViewController? {
        let windowScenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScenes = windowScenes.filter { $0.activationState == .foregroundActive }
        let scenes = activeScenes.isEmpty ? windowScenes : activeScenes

        var window: UIWindow?
        for scene in scenes {
            if let key = scene.keyWindow {
                window = key
                break
            }
            if let key = scene.windows.first(where: { $0.isKeyWindow }) {
                window = key
                break
            }
            if let first = scene.windows.first {
                window = first
                break
            }
        }

        var vc = window?.rootViewController
        while let presented = vc?.presentedViewController, !presented.isBeingDismissed {
            vc = presented
        }
        return vc
    }

    // Bentangkan picker terus dari view controller teratas.
    func present(
        log: @escaping (String, Bool) -> Void,
        onPick: @escaping (URL) -> Void,
        onCancel: @escaping () -> Void
    ) {
        guard !isPresenting else {
            log("Folder picker already open.", false)
            return
        }
        guard let vc = Self.topViewController() else {
            log("Folder picker failed: no top view controller.", true)
            return
        }
        self.onLog = log
        self.onPick = onPick
        self.onCancel = onCancel
        isPresenting = true

        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        self.picker = picker

        log("Presenting UIDocumentPicker from \(type(of: vc)).", false)
        vc.present(picker, animated: true) { [weak self] in
            self?.onLog?("UIDocumentPicker presented.", false)
        }
    }

    // Kaedah moden (iOS 11+).
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        onLog?("Delegate didPickDocumentsAt called. URL count: \(urls.count).", false)
        let url = urls.first
        finish(pick: url)
    }

    // Kaedah lama (iOS 10).
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentAt url: URL) {
        onLog?("Delegate didPickDocumentAt called.", false)
        finish(pick: url)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        onLog?("Delegate documentPickerWasCancelled called.", false)
        finish(pick: nil)
    }

    private func finish(pick url: URL?) {
        let log = onLog
        let pick = onPick
        let cancel = onCancel
        picker?.dismiss(animated: true)
        picker = nil
        onPick = nil
        onCancel = nil
        onLog = nil
        isPresenting = false

        // Pastikan callback dijalankan di main thread.
        let work = {
            if let url {
                log?("Picker returned URL: \(url.path)", false)
                pick?(url)
            } else {
                log?("Folder picker cancelled or returned no URL.", false)
                cancel?()
            }
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }
}
