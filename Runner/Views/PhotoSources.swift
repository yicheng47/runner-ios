import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

extension PhotoInput {
    @MainActor init(provider: NSItemProvider) {
        let identifier = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .image) == true } ?? UTType.image.identifier
        self.init(name: provider.suggestedName ?? "Photo") {
            await withCheckedContinuation { continuation in
                provider.loadDataRepresentation(forTypeIdentifier: identifier) { data, _ in
                    continuation.resume(returning: data)
                }
            }
        }
    }

    @MainActor static func pasteImage(_ receive: (([PhotoInput]) -> Void)?, from board: UIPasteboard = .general) -> Bool {
        guard let receive else { return false }
        let images = board.itemProviders.filter { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }
        guard !images.isEmpty else { return false }
        receive(images.map(PhotoInput.init(provider:)))
        return true
    }
}

@MainActor @Observable final class PhotoSources {
    struct Request: Identifiable {
        let id = UUID()
        let camera: Bool
        let limit: Int
    }
    var request: Request?
    var cameraUnavailable = false
    private var token: UUID?

    func choose(camera: Bool, limit: Int) {
        guard limit > 0 else { return }
        let next = Request(camera: camera, limit: limit)
        token = next.id
        guard camera else { request = next; return }
        Task {
            let available = UIImagePickerController.isSourceTypeAvailable(.camera)
            let permitted = available ? await AVCaptureDevice.requestAccess(for: .video) : false
            guard token == next.id else { return }
            if permitted { request = next } else { cameraUnavailable = true }
        }
    }

    func invalidate() {
        token = nil
        request = nil
        cameraUnavailable = false
    }

    func finish(_ current: Request, _ inputs: [PhotoInput], receive: ([PhotoInput]) -> Void) {
        guard current.id == token, request?.id == current.id else { return }
        invalidate()
        if !inputs.isEmpty { receive(inputs) }
    }
}

struct PhotoSourceButtons: View {
    let sources: PhotoSources
    let limit: Int

    var body: some View {
        Group {
            Button("Photo Library", systemImage: "photo.on.rectangle") { sources.choose(camera: false, limit: limit) }
            Button("Camera", systemImage: "camera") { sources.choose(camera: true, limit: limit) }
        }.disabled(limit == 0)
    }
}

extension View {
    func photoSources(_ sources: PhotoSources, limit: Int, receive: @escaping ([PhotoInput]) -> Void) -> some View {
        @Bindable var sources = sources
        return sheet(item: $sources.request) { request in
            SystemPhotoPicker(request: request) { inputs in sources.finish(request, inputs, receive: receive) }
                .ignoresSafeArea()
        }.alert("Camera unavailable", isPresented: $sources.cameraUnavailable) {
            Button("Photo Library") { sources.choose(camera: false, limit: limit) }
            Button("Cancel", role: .cancel) {}
        }
    }
}

private struct SystemPhotoPicker: UIViewControllerRepresentable {
    let request: PhotoSources.Request
    let complete: ([PhotoInput]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(complete) }
    func makeUIViewController(context: Context) -> UIViewController {
        if request.camera {
            let picker = UIImagePickerController()
            picker.sourceType = .camera
            picker.delegate = context.coordinator
            return picker
        }
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = request.limit
        config.selection = .ordered
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIViewController, context: Context) {}

    @MainActor final class Coordinator: NSObject, PHPickerViewControllerDelegate, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let complete: ([PhotoInput]) -> Void
        init(_ complete: @escaping ([PhotoInput]) -> Void) { self.complete = complete }
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            complete(results.map { PhotoInput(provider: $0.itemProvider) })
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { complete([]) }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            let image = info[.originalImage] as? UIImage
            complete([PhotoInput(name: "Camera") { image?.jpegData(compressionQuality: 0.95) }])
        }
    }
}
