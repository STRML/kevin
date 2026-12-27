import AVFoundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Camera availability and video-authorization checks shared by Agent and
/// Coordinator composers.
@MainActor
enum CameraAccess {
    enum Outcome: Equatable, Sendable {
        case authorized
        case denied
        case unavailable
    }

    static var isAvailable: Bool {
        UIImagePickerController.isSourceTypeAvailable(.camera)
    }

    static func request() async -> Outcome {
        guard isAvailable else { return .unavailable }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return .authorized
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            return granted ? .authorized : .denied
        default:
            return .denied
        }
    }

    static func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}

/// Encodes a captured camera photo on `ImagePreparer`'s background actor so
/// high-resolution camera frames never block `@MainActor`. `ImagePreparer`
/// applies the EXIF orientation transform, bounds dimensions/bytes, and strips
/// metadata before staging.
struct CameraImageSelection: ImageSelection {
    let image: UIImage

    func loadData() async throws -> Data {
        try Task.checkCancellation()
        guard let data = image.jpegData(compressionQuality: 0.92) ?? image.pngData(),
            !data.isEmpty
        else {
            throw ImagePreparationError.invalidImage
        }
        return data
    }
}

/// Native iOS camera capture sheet (`UIImagePickerController` in `.camera`
/// mode) presented full-screen so shutter and zoom controls sit cleanly inside
/// the viewport.
struct CameraPhotoPicker: UIViewControllerRepresentable {
    let onCapture: (UIImage) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCapture: onCapture, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier]
        picker.allowsEditing = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {
        context.coordinator.onCapture = onCapture
        context.coordinator.onCancel = onCancel
    }

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        var onCapture: (UIImage) -> Void
        var onCancel: () -> Void

        init(onCapture: @escaping (UIImage) -> Void, onCancel: @escaping () -> Void) {
            self.onCapture = onCapture
            self.onCancel = onCancel
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            if let image = info[.originalImage] as? UIImage {
                onCapture(image)
            } else {
                onCancel()
            }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onCancel()
        }
    }
}
