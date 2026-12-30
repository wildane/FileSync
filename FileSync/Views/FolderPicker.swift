import UIKit
import UniformTypeIdentifiers

// Pemilih folder menggunakan UIKit terus (tanpa sheet SwiftUI).
// Coordinator/presenter disimpan kuat oleh singleton ini.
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

    // Tetingkap aktif daripada UIWindowScene.
    static func activeWindow() -> UIWindow? {
        let windowScenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScenes = windowScenes.filter { $0.activationState == .foregroundActive }
        let scenes = activeScenes.isEmpty ? windowScenes : activeScenes

        for scene in scenes {
            if let key = scene.keyWindow, !key.isHidden {
                return key
            }
            if let key = scene.windows.first(where: { $0.isKeyWindow && !$0.isHidden }) {
                return key
            }
            if let normal = scene.windows.first(where: { !$0.isHidden && $0.windowLevel == .normal }) {
                return normal
            }
        }
        return nil
    }

    // View controller teratas. Jangan pulang VC yang sedang dalam transition.
    static func topViewController() -> UIViewController? {
        guard let window = activeWindow() else { return nil }
        var vc = window.rootViewController
        while let presented = vc?.presentedViewController, !presented.isBeingDismissed {
            vc = presented
        }
        return vc
    }

    // Bentangkan picker terus dari root/top view controller tetingkap aktif.
    func present(
        log: @escaping (String, Bool) -> Void,
        onPick: @escaping (URL) -> Void,
        onCancel: @escaping () -> Void
    ) {
        guard !isPresenting else {
            log("Folder picker already open.", false)
            return
        }
        guard let window = Self.activeWindow() else {
            log("Folder picker failed: no active key window.", true)
            return
        }
        guard let root = window.rootViewController else {
            log("Folder picker failed: no root view controller.", true)
            return
        }
        let top = Self.topViewController() ?? root
        log("Window scene found. Root: \(type(of: root)), top: \(type(of: top)), isKey: \(window.isKeyWindow).", false)

        // Tunggu jika view controller masih dalam transition atau sedang dismiss.
        if top.isBeingPresented || top.isBeingDismissed
            || top.transitionCoordinator != nil || root.transitionCoordinator != nil {
            log("Top view controller is in transition. Retry after delay.", false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                self?.present(log: log, onPick: onPick, onCancel: onCancel)
            }
            return
        }

        self.onLog = log
        self.onPick = onPick
        self.onCancel = onCancel
        isPresenting = true

        // Guna UTType.folder secara eksplisit, mod buka (bukan salin).
        let picker: UIDocumentPickerViewController
        if #available(iOS 14.0, *) {
            picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.folder], asCopy: false)
        } else {
            picker = UIDocumentPickerViewController(documentTypes: ["public.folder"], in: .open)
        }
        picker.delegate = self
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        // Pamer penuh (bukan sheet) supaya butang Open picker berfungsi.
        picker.modalPresentationStyle = .fullScreen
        // Mula picker di folder Documents app jika ada.
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            picker.directoryURL = docs
            log("Picker directoryURL: \(docs.path)", false)
        }
        self.picker = picker

        log("Presenting UIDocumentPicker from \(type(of: top)). Style: fullScreen.", false)
        top.present(picker, animated: true) { [weak self, weak top] in
            let presented = top?.presentedViewController.map { String(describing: type(of: $0)) } ?? "nil"
            self?.onLog?("UIDocumentPicker present completion. presentedViewController: \(presented)", false)
        }
    }

    // Kaedah moden (iOS 11+).
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        onLog?("Delegate didPickDocumentsAt called. URL count: \(urls.count).", false)
        if let url = urls.first {
            onLog?("Picked URL: \(url.path)", false)
        } else {
            onLog?("didPickDocumentsAt returned empty URL list.", true)
        }
        finish(pick: urls.first)
    }

    // Kaedah lama (iOS 10).
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentAt url: URL) {
        onLog?("Delegate didPickDocumentAt called. URL: \(url.path)", false)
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
