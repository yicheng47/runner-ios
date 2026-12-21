import AVFoundation
import SwiftUI

enum CameraAccessState: Equatable {
    case checking
    case available(hasTorch: Bool)
    case unavailable
    case denied
}

@MainActor
enum CameraAccess {
    static func requestIfNeeded() async -> CameraAccessState {
        guard let device = AVCaptureDevice.default(for: .video) else {
            return .unavailable
        }
        let hasTorch = device.hasTorch
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return .available(hasTorch: hasTorch)
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            return granted ? .available(hasTorch: hasTorch) : .denied
        case .denied, .restricted:
            return .denied
        @unknown default:
            return .unavailable
        }
    }
}

struct QRCodeScannerView: UIViewRepresentable {
    var isActive: Bool
    var torchOn: Bool
    var onCode: @MainActor (String) -> Void
    var onUnavailable: @MainActor () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCode: onCode, onUnavailable: onUnavailable)
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        context.coordinator.attach(to: view)
        context.coordinator.setActive(isActive)
        context.coordinator.setTorch(torchOn)
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        context.coordinator.onCode = onCode
        context.coordinator.onUnavailable = onUnavailable
        context.coordinator.setActive(isActive)
        context.coordinator.setTorch(torchOn)
    }

    static func dismantleUIView(_ uiView: PreviewView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

        var previewLayer: AVCaptureVideoPreviewLayer {
            layer as! AVCaptureVideoPreviewLayer
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            previewLayer.videoGravity = .resizeAspectFill
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
        private let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "com.yeelinks.runner.qr-camera")
        private var configured = false
        private var active = false
        private var tornDown = false
        private var torchRequested = false
        private var lastCode: String?
        private var lastCodeAt: Date = .distantPast
        @MainActor var onCode: @MainActor (String) -> Void
        @MainActor var onUnavailable: @MainActor () -> Void

        @MainActor
        init(onCode: @escaping @MainActor (String) -> Void, onUnavailable: @escaping @MainActor () -> Void) {
            self.onCode = onCode
            self.onUnavailable = onUnavailable
        }

        @MainActor
        func attach(to view: PreviewView) {
            view.previewLayer.session = session
        }

        func setActive(_ value: Bool) {
            queue.async { [self] in
                guard !tornDown else { return }
                active = value
                if value {
                    if !configured {
                        guard configureSession() else {
                            Task { @MainActor [self] in self.onUnavailable() }
                            return
                        }
                        configured = true
                    }
                    if !session.isRunning {
                        session.startRunning()
                    }
                    applyTorch(torchRequested)
                } else {
                    applyTorch(false)
                    if session.isRunning {
                        session.stopRunning()
                    }
                }
            }
        }

        func setTorch(_ value: Bool) {
            queue.async { [self] in
                guard !tornDown else { return }
                torchRequested = value
                if session.isRunning {
                    applyTorch(value)
                }
            }
        }

        func teardown() {
            queue.async { [self] in
                tornDown = true
                active = false
                applyTorch(false)
                if session.isRunning {
                    session.stopRunning()
                }
            }
        }

        private func configureSession() -> Bool {
            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device)
            else {
                return false
            }
            session.beginConfiguration()
            defer { session.commitConfiguration() }
            guard session.canAddInput(input) else { return false }
            session.addInput(input)

            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return false }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: queue)
            guard output.availableMetadataObjectTypes.contains(.qr) else { return false }
            output.metadataObjectTypes = [.qr]
            return true
        }

        private func applyTorch(_ on: Bool) {
            guard let device = AVCaptureDevice.default(for: .video),
                  device.hasTorch,
                  device.isTorchAvailable
            else { return }
            let target: AVCaptureDevice.TorchMode = on ? .on : .off
            guard device.torchMode != target else { return }
            do {
                try device.lockForConfiguration()
                device.torchMode = target
                device.unlockForConfiguration()
            } catch {}
        }

        nonisolated func metadataOutput(
            _ output: AVCaptureMetadataOutput,
            didOutput metadataObjects: [AVMetadataObject],
            from connection: AVCaptureConnection
        ) {
            guard active, !tornDown else { return }
            guard let value = metadataObjects
                .compactMap({ ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue })
                .first
            else { return }
            let now = Date()
            if value == lastCode && now.timeIntervalSince(lastCodeAt) < 1.5 {
                return
            }
            lastCode = value
            lastCodeAt = now
            Task { @MainActor [self] in
                self.onCode(value)
            }
        }
    }
}
