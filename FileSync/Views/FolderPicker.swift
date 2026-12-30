import UIKit
import UniformTypeIdentifiers

// Pemilih folder sistem (pilihan luar). Bukan cara utama.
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

    // View controller teratas.
    static func topViewController() -> UIViewController? {
        guard let window = activeWindow() else { return nil }
        var vc = window.rootViewController
        while let presented = vc?.presentedViewController, !presented.isBeingDismissed {
            vc = presented
        }
        return vc
    }

    func present(
        log: @escaping (String, Bool) -> Void,
        onPick: @escaping (URL) -> Void,
        onCancel: @escaping () -> Void
    ) {
        guard !isPresenting else {
            log("Folder picker already open.", false)
            return
        }
        guard let window = Self.activeWindow(), let root = window.rootViewController else {
            log("Folder picker failed: no active window.", true)
            return
        }
        let top = Self.topViewController() ?? root
        if top.isBeingPresented || top.isBeingDismissed
            || top.transitionCoordinator != nil || root.transitionCoordinator != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                self?.present(log: log, onPick: onPick, onCancel: onCancel)
            }
            return
        }

        self.onLog = log
        self.onPick = onPick
        self.onCancel = onCancel
        isPresenting = true

        let picker: UIDocumentPickerViewController
        if #available(iOS 14.0, *) {
            picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.folder], asCopy: false)
        } else {
            picker = UIDocumentPickerViewController(documentTypes: ["public.folder"], in: .open)
        }
        picker.delegate = self
        picker.allowsMultipleSelection = false
        picker.modalPresentationStyle = .fullScreen
        self.picker = picker

        log("Presenting UIDocumentPicker from \(type(of: top)).", false)
        top.present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        if let url = urls.first {
            onLog?("Folder picked: \(url.path)", false)
        } else {
            onLog?("Folder picker returned no URL.", true)
        }
        finish(pick: urls.first)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        onLog?("Folder picker cancelled.", false)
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

        let work = {
            if let url {
                pick?(url)
            } else {
                log?("Folder picker closed without URL.", false)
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
