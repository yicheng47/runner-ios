import SwiftUI
import UIKit

/// A copy of the static launch screen that fades out once the app has drawn its first frame.
struct LaunchCover: UIViewRepresentable {
    let onFinish: () -> Void

    func makeUIView(context: Context) -> LaunchCoverView { LaunchCoverView(onFinish: onFinish) }
    func updateUIView(_ view: LaunchCoverView, context: Context) {}
}

// The fade runs in Core Animation because the main thread is busy for most of the first second after launch.
final class LaunchCoverView: UIView {
    private let onFinish: () -> Void
    private let image = UIImageView(image: UIImage(named: "LaunchMark"))
    private var started = false

    init(onFinish: @escaping () -> Void) {
        self.onFinish = onFinish
        super.init(frame: .zero)
        backgroundColor = UIColor(named: "LaunchBackground")
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        addSubview(image)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        image.center = CGPoint(x: bounds.midX, y: bounds.midY)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard let window, !started else { return }
        started = true
        // Match the system launch screen even when Runner overrides the window's appearance.
        overrideUserInterfaceStyle = window.windowScene?.screen.traitCollection.userInterfaceStyle ?? .unspecified
        // Keep the background opaque until the artwork is gone so loading rows can't show through it.
        CATransaction.begin()
        CATransaction.setCompletionBlock { [onFinish] in onFinish() }
        fadeOut(image.layer, after: 0.4)
        fadeOut(layer, after: 0.6)
        CATransaction.commit()
    }

    private func fadeOut(_ layer: CALayer, after hold: TimeInterval) {
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.duration = hold + 0.2
        fade.values = [1, 1, 0]
        fade.keyTimes = [0, NSNumber(value: hold / fade.duration), 1]
        fade.timingFunctions = [CAMediaTimingFunction(name: .linear), CAMediaTimingFunction(name: .easeOut)]
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        layer.add(fade, forKey: "fade")
    }
}
