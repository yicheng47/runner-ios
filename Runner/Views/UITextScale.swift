import SwiftUI
import UIKit

private struct UITextSizeKey: EnvironmentKey {
    static let defaultValue: UITextSizePreset = .default
}

private struct UITextSizeCapKey: EnvironmentKey {
    static let defaultValue: UITextSizePreset? = nil
}

extension EnvironmentValues {
    var uiTextSize: UITextSizePreset {
        get { self[UITextSizeKey.self] }
        set { self[UITextSizeKey.self] = newValue }
    }

    var uiTextSizeCap: UITextSizePreset? {
        get { self[UITextSizeCapKey.self] }
        set { self[UITextSizeCapKey.self] = newValue }
    }
}

private struct ScaledSystemFontModifier: ViewModifier {
    @ScaledMetric private var scaledSize: CGFloat
    private let weight: Font.Weight
    private let design: Font.Design

    init(baseSize: CGFloat, weight: Font.Weight, design: Font.Design, relativeTo textStyle: Font.TextStyle) {
        _scaledSize = ScaledMetric(wrappedValue: baseSize, relativeTo: textStyle)
        self.weight = weight
        self.design = design
    }

    func body(content: Content) -> some View {
        content.font(.system(size: scaledSize, weight: weight, design: design))
    }
}

private struct UIRoleFontModifier: ViewModifier {
    @Environment(\.uiTextSize) private var uiTextSize
    @Environment(\.uiTextSizeCap) private var cap
    let role: UITextRole
    let weight: Font.Weight
    let design: Font.Design

    func body(content: Content) -> some View {
        let effective = cap.map { uiTextSize.capped(at: $0) } ?? uiTextSize
        let base = role.pointSize(for: effective)
        content.modifier(ScaledSystemFontModifier(baseSize: base, weight: weight, design: design, relativeTo: role.textStyle))
    }
}

private struct UIScaledFontModifier: ViewModifier {
    @Environment(\.uiTextSize) private var uiTextSize
    @Environment(\.uiTextSizeCap) private var cap
    let baseSize: CGFloat
    let weight: Font.Weight
    let design: Font.Design
    let textStyle: Font.TextStyle

    func body(content: Content) -> some View {
        let effective = cap.map { uiTextSize.capped(at: $0) } ?? uiTextSize
        let adjustedBase = (baseSize * effective.scaleFactor).rounded()
        content.modifier(ScaledSystemFontModifier(baseSize: adjustedBase, weight: weight, design: design, relativeTo: textStyle))
    }
}

@propertyWrapper
struct UIScaledMetric: DynamicProperty {
    @Environment(\.uiTextSize) private var uiTextSize
    @Environment(\.uiTextSizeCap) private var cap
    @ScaledMetric private var scaledBase: CGFloat

    init(wrappedValue: CGFloat, relativeTo textStyle: Font.TextStyle = .body) {
        _scaledBase = ScaledMetric(wrappedValue: wrappedValue, relativeTo: textStyle)
    }

    var wrappedValue: CGFloat {
        let effective = cap.map { uiTextSize.capped(at: $0) } ?? uiTextSize
        return scaledBase * effective.scaleFactor
    }
}

private struct NavigationBarAppearanceUpdater: UIViewControllerRepresentable {
    let titleColor: UIColor
    let accentColor: UIColor
    let fontSize: CGFloat

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.apply(titleColor: titleColor, accentColor: accentColor, fontSize: fontSize)
    }

    final class Controller: UIViewController {
        private var lastTitleColor: UIColor?
        private var lastAccentColor: UIColor?
        private var lastSize: CGFloat?
        private weak var appliedBar: UINavigationBar?

        override func viewDidLoad() {
            super.viewDidLoad()
            registerForTraitChanges([UITraitPreferredContentSizeCategory.self, UITraitUserInterfaceStyle.self]) { (controller: Controller, _) in
                controller.reapply()
            }
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            reapply()
        }

        private func reapply() {
            appliedBar = nil
            if let lastTitleColor, let lastAccentColor, let lastSize {
                apply(titleColor: lastTitleColor, accentColor: lastAccentColor, fontSize: lastSize)
            }
        }

        func apply(titleColor: UIColor, accentColor: UIColor, fontSize: CGFloat) {
            if let appliedBar, appliedBar === navigationController?.navigationBar,
               lastTitleColor == titleColor, lastAccentColor == accentColor, lastSize == fontSize {
                return
            }
            lastTitleColor = titleColor
            lastAccentColor = accentColor
            lastSize = fontSize
            guard let navBar = navigationController?.navigationBar else { return }
            appliedBar = navBar
            let standard = configured(navBar.standardAppearance, titleColor: titleColor, fontSize: fontSize)
            navBar.standardAppearance = standard
            navBar.scrollEdgeAppearance = navBar.scrollEdgeAppearance.map {
                configured($0, titleColor: titleColor, fontSize: fontSize)
            } ?? standard
            if let compact = navBar.compactAppearance {
                navBar.compactAppearance = configured(compact, titleColor: titleColor, fontSize: fontSize)
            }
            if let compactScrollEdge = navBar.compactScrollEdgeAppearance {
                navBar.compactScrollEdgeAppearance = configured(compactScrollEdge, titleColor: titleColor, fontSize: fontSize)
            }
            navBar.tintColor = accentColor
            navBar.setNeedsLayout()
        }

        private func configured(_ appearance: UINavigationBarAppearance, titleColor: UIColor, fontSize: CGFloat) -> UINavigationBarAppearance {
            let copy = appearance.copy()
            let titleFont = UIFontMetrics(forTextStyle: .headline).scaledFont(
                for: UIFont.systemFont(ofSize: fontSize, weight: .semibold),
                compatibleWith: traitCollection
            )
            let buttonFont = UIFontMetrics(forTextStyle: .body).scaledFont(
                for: UIFont.systemFont(ofSize: fontSize, weight: .regular),
                compatibleWith: traitCollection
            )
            copy.titleTextAttributes = [
                .foregroundColor: titleColor,
                .font: titleFont
            ]
            for buttonAppearance in [copy.buttonAppearance, copy.backButtonAppearance] {
                for state in [buttonAppearance.normal, buttonAppearance.highlighted, buttonAppearance.disabled, buttonAppearance.focused] {
                    var attrs = state.titleTextAttributes
                    attrs[.font] = buttonFont
                    state.titleTextAttributes = attrs
                }
            }
            for state in [copy.doneButtonAppearance.normal, copy.doneButtonAppearance.highlighted, copy.doneButtonAppearance.disabled, copy.doneButtonAppearance.focused] {
                var attrs = state.titleTextAttributes
                attrs[.font] = titleFont
                state.titleTextAttributes = attrs
            }
            return copy
        }
    }
}

private struct NavigationBarAppearanceModifier: ViewModifier {
    @Environment(\.uiTextSize) private var uiTextSize
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func body(content: Content) -> some View {
        let capped = uiTextSize.clampedForChrome
        let _ = dynamicTypeSize
        let titleColor = UIColor(Palette.text)
        let accentColor = UIColor(Palette.accent)
        content.background {
            NavigationBarAppearanceUpdater(
                titleColor: titleColor,
                accentColor: accentColor,
                fontSize: UITextRole.body.pointSize(for: capped)
            )
            .frame(width: 0, height: 0)
        }
    }
}

extension View {
    func uiFont(
        _ role: UITextRole,
        weight: Font.Weight = .regular,
        design: Font.Design = .default
    ) -> some View {
        modifier(UIRoleFontModifier(role: role, weight: weight, design: design))
    }

    func uiScaledFont(
        _ baseSize: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default,
        relativeTo textStyle: Font.TextStyle = .body
    ) -> some View {
        modifier(UIScaledFontModifier(baseSize: baseSize, weight: weight, design: design, textStyle: textStyle))
    }

    func uiTextCappedAtLarge() -> some View {
        environment(\.uiTextSizeCap, .large)
    }

    func navigationBarAppearanceSync() -> some View {
        modifier(NavigationBarAppearanceModifier())
    }
}
