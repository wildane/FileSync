import UIKit
import UniformTypeIdentifiers

// Pemilih folder dan fail menggunakan UIKit terus (tanpa sheet SwiftUI).
// Coordinator/presenter disimpan kuat oleh singleton ini.
@MainActor
final class FolderPickerPresenter: NSObject, UIDocumentPickerDelegate {
    static let shared = FolderPickerPresenter()

    private enum Mode {
        case folder
        case testFile
    }

    private var mode: Mode = .folder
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

    // Picker folder (ciri asal, tidak berubah).
    func present(
        log: @escaping (String, Bool) -> Void,
        onPick: @escaping (URL) -> Void,
        onCancel: @escaping () -> Void
    ) {
        presentPicker(
            make: {
                // Guna UTType.folder secara eksplisit, mod buka (bukan salin).
                let picker: UIDocumentPickerViewController
                if #available(iOS 14.0, *) {
                    picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.folder], asCopy: false)
                } else {
                    picker = UIDocumentPickerViewController(documentTypes: ["public.folder"], in: .open)
                }
                picker.allowsMultipleSelection = false
                picker.shouldShowFileExtensions = true
                // Pamer penuh (bukan sheet) supaya butang Open picker berfungsi.
                picker.modalPresentationStyle = .fullScreen
                // Mula picker di folder Documents app jika ada.
                if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                    picker.directoryURL = docs
                    log("Picker directoryURL: \(docs.path)", false)
                }
                return picker
            },
            mode: .folder,
            log: log,
            onPick: onPick,
            onCancel: onCancel
        )
    }

    // Picker fail ujian: mod salin, jenis .item, delegate dan VC yang sama.
    func presentTestFilePicker(
        log: @escaping (String, Bool) -> Void,
        onPick: @escaping (URL) -> Void,
        onCancel: @escaping () -> Void
    ) {
        presentPicker(
            make: {
                let picker: UIDocumentPickerViewController
                if #available(iOS 14.0, *) {
                    picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.item], asCopy: true)
                } else {
                    picker = UIDocumentPickerViewController(documentTypes: ["public.item"], in: .import)
                }
                picker.allowsMultipleSelection = false
                picker.shouldShowFileExtensions = true
                picker.modalPresentationStyle = .fullScreen
                return picker
            },
            mode: .testFile,
            log: log,
            onPick: onPick,
            onCancel: onCancel
        )
    }

    // Log keadaan tetingkap dan gesture untuk diagnostik.
    private func logEnvironment(
        _ log: (String, Bool) -> Void,
        window: UIWindow,
        root: UIViewController,
        top: UIViewController
    ) {
        let sceneState: String
        switch window.windowScene?.activationState {
        case .foregroundActive: sceneState = "foregroundActive"
        case .foregroundInactive: sceneState = "foregroundInactive"
        case .background: sceneState = "background"
        case .unattached: sceneState = "unattached"
        default: sceneState = "nil"
        }
        let windowCount = window.windowScene?.windows.count ?? 0
        let windowGestures = window.gestureRecognizers?.count ?? 0
        let rootGestures = root.view.gestureRecognizers?.count ?? 0
        let topGestures = top.view.gestureRecognizers?.count ?? 0
        log("Diagnostic: scenes \(UIApplication.shared.connectedScenes.count), scene \(sceneState), windows \(windowCount), windowLevel \(window.windowLevel.rawValue), isKey \(window.isKeyWindow), root \(type(of: root)), top \(type(of: top)).", false)
        log("Overlay check: window gestures \(windowGestures), root gestures \(rootGestures), top gestures \(topGestures).", false)
    }

    private func presentPicker(
        make: @escaping () -> UIDocumentPickerViewController,
        mode: Mode,
        log: @escaping (String, Bool) -> Void,
        onPick: @escaping (URL) -> Void,
        onCancel: @escaping () -> Void
    ) {
        guard !isPresenting else {
            log("Picker already open.", false)
            return
        }
        guard let window = Self.activeWindow() else {
            log("Picker failed: no active key window.", true)
            return
        }
        guard let root = window.rootViewController else {
            log("Picker failed: no root view controller.", true)
            return
        }
        let top = Self.topViewController() ?? root
        let isTest: Bool
        switch mode {
        case .testFile: isTest = true
        case .folder: isTest = false
        }
        let label = isTest ? "Test file picker" : "Folder picker"
        log("\(label) window found. Root: \(type(of: root)), top: \(type(of: top)), isKey: \(window.isKeyWindow).", false)
        logEnvironment(log, window: window, root: root, top: top)

        // Tunggu jika view controller masih dalam transition atau sedang dismiss.
        if top.isBeingPresented || top.isBeingDismissed
            || top.transitionCoordinator != nil || root.transitionCoordinator != nil {
            log("\(label): top view controller is in transition. Retry after delay.", false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                self?.presentPicker(make: make, mode: mode, log: log, onPick: onPick, onCancel: onCancel)
            }
            return
        }

        self.mode = mode
        self.onLog = log
        self.onPick = onPick
        self.onCancel = onCancel
        isPresenting = true

        let picker = make()
        picker.delegate = self
        self.picker = picker

        if isTest {
            log("Presenting TEST UIDocumentPicker (.item, asCopy: true) from \(type(of: top)). Style: fullScreen.", false)
        } else {
            log("Presenting UIDocumentPicker from \(type(of: top)). Style: fullScreen.", false)
        }
        top.present(picker, animated: true) { [weak self, weak top] in
            let presented = top?.presentedViewController.map { String(describing: type(of: $0)) } ?? "nil"
            self?.onLog?("UIDocumentPicker present completion. presentedViewController: \(presented)", false)
        }
    }

    // Kaedah moden (iOS 11+).
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        if case .testFile = mode {
            if let url = urls.first {
                onLog?("File picker picked: \(url.path)", false)
                logFileInfo(url)
            } else {
                onLog?("File picker callback error: didPickDocumentsAt returned empty URL list.", true)
            }
            finish(pick: urls.first)
            return
        }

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
        if case .testFile = mode {
            onLog?("File picker picked: \(url.path)", false)
            logFileInfo(url)
            finish(pick: url)
            return
        }
        onLog?("Delegate didPickDocumentAt called. URL: \(url.path)", false)
        finish(pick: url)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        if case .testFile = mode {
            onLog?("File picker cancelled", false)
        } else {
            onLog?("Delegate documentPickerWasCancelled called.", false)
        }
        finish(pick: nil)
    }

    // Semak fail yang dipilih untuk diagnostik.
    private func logFileInfo(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        let exists = FileManager.default.fileExists(atPath: url.path)
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? -1
        if scoped { url.stopAccessingSecurityScopedResource() }
        onLog?("File picker callback: exists \(exists), size \(size), securityScoped \(scoped).", false)
    }

    private func finish(pick url: URL?) {
        let log = onLog
        let pick = onPick
        let cancel = onCancel
        let pickerMode = mode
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
                if case .testFile = pickerMode {
                    log?("Test file picker closed without URL.", false)
                } else {
                    log?("Folder picker cancelled or returned no URL.", false)
                }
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
