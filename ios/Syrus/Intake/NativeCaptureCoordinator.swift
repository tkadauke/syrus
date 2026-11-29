import AVFoundation
import PDFKit
import PhotosUI
@preconcurrency import ReplayKit
import UIKit
import UniformTypeIdentifiers
import VisionKit

enum NativeCaptureSource: String { case camera, photos, files, scan, screencast }
enum NativeCaptureError: String, Error { case cancelled, permissionDenied = "permission_denied", unavailable, invalidResult = "invalid_result", policyRejected = "policy_rejected", interrupted, insufficientStorage = "insufficient_storage" }

struct NativeCaptureRequest {
    let source: NativeCaptureSource
    let serverOrigin: String
    let chatPath: String
}

/// Presents system-owned capture UI and stages normalized results in the same
/// origin-scoped store used by the share extension. Photos are re-encoded to
/// avoid carrying location/EXIF metadata; scans become one PDF.
@MainActor
final class NativeCaptureCoordinator: NSObject {
    enum ScreencastState: Equatable { case idle, recording, processing, previewing }
    enum ScreencastEvent { case started, stopped, previewReady, cleanedUp }
    enum CameraPermissionDisposition: Equatable { case present, request, deny }
    typealias Completion = (Result<Int, NativeCaptureError>) -> Void
    private let store: IntakeStore?
    private weak var presenter: UIViewController?
    private var request: NativeCaptureRequest?
    private var completion: Completion?
    private(set) var screencastState: ScreencastState = .idle
    private var recordingURL: URL?

    init(store: IntakeStore?) { self.store = store }

    func present(_ request: NativeCaptureRequest, from presenter: UIViewController?, completion: @escaping Completion) {
        guard self.completion == nil, let presenter, store != nil else { return completion(.failure(.unavailable)) }
        self.presenter = presenter
        self.request = request
        self.completion = completion
        switch request.source {
        case .camera: presentCamera()
        case .photos: presentPhotos()
        case .files: presentFiles()
        case .scan: presentScanner()
        case .screencast: chooseMicrophone()
        }
    }

    private func chooseMicrophone() {
        guard let presenter else { return finish(.failure(.unavailable)) }
        let prompt = UIAlertController(title: "Record screen", message: "Choose whether to include microphone audio. iOS shows its recording indicator during capture.", preferredStyle: .actionSheet)
        prompt.addAction(UIAlertAction(title: "Screen + microphone", style: .default) { [weak self] _ in self?.startScreencast(microphone: true) })
        prompt.addAction(UIAlertAction(title: "Screen only", style: .default) { [weak self] _ in self?.startScreencast(microphone: false) })
        prompt.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in self?.finish(.failure(.cancelled)) })
        presenter.present(prompt, animated: true)
    }

    private func startScreencast(microphone: Bool) {
        let recorder = RPScreenRecorder.shared()
        guard recorder.isAvailable else { return finish(.failure(.unavailable)) }
        recorder.delegate = self
        recorder.isMicrophoneEnabled = microphone
        recorder.startRecording { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                if error != nil { self.finish(.failure(.permissionDenied)) } else { self.screencastState = Self.nextScreencastState(from: self.screencastState, event: .started) }
            }
        }
    }

    func stopScreencast() {
        guard screencastState == .recording else { return }
        screencastState = Self.nextScreencastState(from: screencastState, event: .stopped)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Syrus-Walkthrough-\(UUID().uuidString).mov")
        recordingURL = url
        RPScreenRecorder.shared().stopRecording(withOutput: url) { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                if let nsError = error as NSError? {
                    self.deleteRecording()
                    self.finish(.failure(nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteOutOfSpaceError ? .insufficientStorage : .interrupted))
                } else {
                    self.presentEditor(url)
                }
            }
        }
    }

    func cancelScreencast() {
        guard screencastState == .recording else { return }
        screencastState = Self.nextScreencastState(from: screencastState, event: .stopped)
        RPScreenRecorder.shared().stopRecording { [weak self] _, _ in
            Task { @MainActor in self?.deleteRecording(); self?.finish(.failure(.cancelled)) }
        }
    }

    private func presentEditor(_ url: URL) {
        guard UIVideoEditorController.canEditVideo(atPath: url.path), let presenter else {
            deleteRecording(); return finish(.failure(.invalidResult))
        }
        screencastState = Self.nextScreencastState(from: screencastState, event: .previewReady)
        let editor = UIVideoEditorController()
        editor.videoPath = url.path
        editor.videoMaximumDuration = 15 * 60
        editor.delegate = self
        presenter.present(editor, animated: true)
    }

    private func deleteRecording() {
        if let recordingURL { try? FileManager.default.removeItem(at: recordingURL) }
        recordingURL = nil
        screencastState = Self.nextScreencastState(from: screencastState, event: .cleanedUp)
    }

    static func nextScreencastState(from state: ScreencastState, event: ScreencastEvent) -> ScreencastState {
        switch (state, event) {
        case (.idle, .started): .recording
        case (.recording, .stopped): .processing
        case (.processing, .previewReady): .previewing
        case (_, .cleanedUp): .idle
        default: state
        }
    }

    private func presentCamera() {
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else { return finish(.failure(.unavailable)) }
        withCameraPermission { [weak self] in
            guard let self else { return }
            let picker = UIImagePickerController()
            picker.sourceType = .camera
            picker.mediaTypes = [UTType.image.identifier]
            picker.delegate = self
            presenter?.present(picker, animated: true)
        }
    }

    private func withCameraPermission(_ show: @escaping () -> Void) {
        switch Self.cameraPermissionDisposition(AVCaptureDevice.authorizationStatus(for: .video)) {
        case .present: show()
        case .request: AVCaptureDevice.requestAccess(for: .video) { allowed in Task { @MainActor in allowed ? show() : self.finish(.failure(.permissionDenied)) } }
        case .deny: finish(.failure(.permissionDenied))
        }
    }

    private func presentPhotos() {
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.filter = .images
        configuration.selectionLimit = 10
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        presenter?.present(picker, animated: true)
    }

    private func presentFiles() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = self
        presenter?.present(picker, animated: true)
    }

    private func presentScanner() {
        guard VNDocumentCameraViewController.isSupported else { return finish(.failure(.unavailable)) }
        withCameraPermission { [weak self] in
            guard let self else { return }
            let scanner = VNDocumentCameraViewController()
            scanner.delegate = self
            presenter?.present(scanner, animated: true)
        }
    }

    static func normalizedJPEG(_ image: UIImage) -> Data? { image.jpegData(compressionQuality: 0.9) }

    static func cameraPermissionDisposition(_ status: AVAuthorizationStatus) -> CameraPermissionDisposition {
        switch status {
        case .authorized: .present
        case .notDetermined: .request
        default: .deny
        }
    }

    static func normalizedScan(_ images: [UIImage]) -> Data? {
        guard !images.isEmpty else { return nil }
        let document = PDFDocument()
        for (index, image) in images.enumerated() {
            guard let page = PDFPage(image: image) else { return nil }
            document.insert(page, at: index)
        }
        return document.dataRepresentation()
    }

    private func stage(data: Data, name: String, mimeType: String) throws {
        guard let store, let request else { throw NativeCaptureError.unavailable }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent(name)
        try data.write(to: file, options: .atomic)
        do {
            try store.stageFile(at: file, name: name, mimeType: mimeType, serverOrigin: request.serverOrigin, chatPath: request.chatPath)
        } catch let error as IntakeStore.StoreError where error == .unsupportedType || error == .itemTooLarge || error == .storeTooLarge {
            throw NativeCaptureError.policyRejected
        }
    }

    private func finish(_ result: Result<Int, NativeCaptureError>) {
        let callback = completion
        request = nil
        completion = nil
        presenter = nil
        if case .failure = result { deleteRecording() }
        callback?(result)
    }
}

extension NativeCaptureCoordinator: UIVideoEditorControllerDelegate {
    func videoEditorController(_ editor: UIVideoEditorController, didSaveEditedVideoToPath editedVideoPath: String) {
        editor.dismiss(animated: true)
        guard let store, let request else { deleteRecording(); return finish(.failure(.unavailable)) }
        let editedURL = URL(fileURLWithPath: editedVideoPath)
        do {
            try store.stageWalkthrough(at: editedURL, name: "Syrus Walkthrough.mov", mimeType: "video/quicktime", serverOrigin: request.serverOrigin, chatPath: request.chatPath)
            try? FileManager.default.removeItem(at: editedURL)
            deleteRecording()
            finish(.success(1))
        } catch let error as IntakeStore.StoreError where error == .itemTooLarge {
            try? FileManager.default.removeItem(at: editedURL); deleteRecording(); finish(.failure(.policyRejected))
        } catch {
            try? FileManager.default.removeItem(at: editedURL); deleteRecording(); finish(.failure(.invalidResult))
        }
    }

    func videoEditorControllerDidCancel(_ editor: UIVideoEditorController) { editor.dismiss(animated: true); deleteRecording(); finish(.failure(.cancelled)) }
    func videoEditorController(_ editor: UIVideoEditorController, didFailWithError error: Error) { editor.dismiss(animated: true); deleteRecording(); finish(.failure(.invalidResult)) }
}

extension NativeCaptureCoordinator: RPScreenRecorderDelegate {
    func screenRecorderDidChangeAvailability(_ screenRecorder: RPScreenRecorder) {
        guard screencastState == .recording, !screenRecorder.isAvailable else { return }
        stopScreencast()
    }
}

extension NativeCaptureCoordinator: UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { picker.dismiss(animated: true); finish(.failure(.cancelled)) }
    func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        picker.dismiss(animated: true)
        guard let image = info[.originalImage] as? UIImage, let data = Self.normalizedJPEG(image) else { return finish(.failure(.invalidResult)) }
        do { try stage(data: data, name: "Photo.jpg", mimeType: "image/jpeg"); finish(.success(1)) } catch let error as NativeCaptureError { finish(.failure(error)) } catch { finish(.failure(.invalidResult)) }
    }
}

extension NativeCaptureCoordinator: PHPickerViewControllerDelegate {
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard !results.isEmpty else { return finish(.failure(.cancelled)) }
        Task {
            do {
                var count = 0
                for result in results {
                    let data: Data = try await withCheckedThrowingContinuation { continuation in
                        result.itemProvider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, error in
                            if let data { continuation.resume(returning: data) }
                            else { continuation.resume(throwing: error ?? NativeCaptureError.invalidResult) }
                        }
                    }
                    guard let image = UIImage(data: data), let normalized = Self.normalizedJPEG(image) else { throw NativeCaptureError.invalidResult }
                    try stage(data: normalized, name: "Photo-\(count + 1).jpg", mimeType: "image/jpeg")
                    count += 1
                }
                finish(.success(count))
            } catch let error as NativeCaptureError { finish(.failure(error)) } catch { finish(.failure(.invalidResult)) }
        }
    }
}

extension NativeCaptureCoordinator: UIDocumentPickerDelegate {
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish(.failure(.cancelled)) }
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        do {
            for url in urls {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let type = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)?.preferredMIMEType ?? "application/octet-stream"
                try store?.stageFile(at: url, name: url.lastPathComponent, mimeType: type, serverOrigin: request!.serverOrigin, chatPath: request!.chatPath)
            }
            finish(.success(urls.count))
        } catch { finish(.failure(.policyRejected)) }
    }
}

extension NativeCaptureCoordinator: VNDocumentCameraViewControllerDelegate {
    func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) { controller.dismiss(animated: true); finish(.failure(.cancelled)) }
    func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) { controller.dismiss(animated: true); finish(.failure(.invalidResult)) }
    func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
        controller.dismiss(animated: true)
        let images = (0..<scan.pageCount).map { scan.imageOfPage(at: $0) }
        guard let data = Self.normalizedScan(images) else { return finish(.failure(.invalidResult)) }
        do { try stage(data: data, name: "Scan.pdf", mimeType: "application/pdf"); finish(.success(1)) } catch let error as NativeCaptureError { finish(.failure(error)) } catch { finish(.failure(.invalidResult)) }
    }
}
