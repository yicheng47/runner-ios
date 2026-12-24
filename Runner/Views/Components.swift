import Observation
import SwiftUI
import UIKit

@MainActor
@Observable
final class PaletteStore {
    static let shared = PaletteStore()
    var theme: TerminalThemeID = .runner
    private init() {}
}

@MainActor
enum Palette {
    static var activeTheme: TerminalThemeID { PaletteStore.shared.theme }

    static func apply(_ theme: TerminalThemeID) {
        if PaletteStore.shared.theme != theme {
            PaletteStore.shared.theme = theme
        }
    }

    private static var current: ThemePalette { activeTheme.ui }
    static var background: Color { Color(hex: current.background) }
    static var terminal: Color { activeTheme.backgroundColor }
    static var panel: Color { Color(hex: current.panel) }
    static var raised: Color { Color(hex: current.raised) }
    static var segment: Color { Color(hex: current.segment) }
    static var segmentBorder: Color { Color(hex: current.segmentBorder) }
    static var line: Color { Color(hex: current.line) }
    static var lineStrong: Color { Color(hex: current.lineStrong) }
    static var text: Color { Color(hex: current.text) }
    static var secondary: Color { Color(hex: current.secondary) }
    static var muted: Color { Color(hex: current.muted) }
    static var accent: Color { Color(hex: current.accent) }
    static var accentInk: Color { Color(hex: current.accentInk) }
    static var warning: Color { Color(hex: current.warning) }
    static var danger: Color { Color(hex: current.danger) }
    static var info: Color { Color(hex: current.info) }
    static var accentTint: Color { accent.opacity(0.12) }
    static var accentText: Color {
        if activeTheme == .runnerLight { return Color(hex: 0x007A4A) }
        return activeTheme.isLight ? accent.mix(with: .black, by: 0.22) : accent
    }
    static var infoTint: Color { info.opacity(activeTheme.isLight ? 0.11 : 0.14) }
    static var topoWell: Color {
        switch activeTheme {
        case .runner: Color(hex: 0x131419)
        case .runnerLight: Color(hex: 0xECEEF2)
        default: activeTheme.isLight ? panel.mix(with: background, by: 0.55) : background.mix(with: .black, by: 0.24)
        }
    }
    static var topoEdgeNeutral: Color {
        switch activeTheme {
        case .runner: Color(hex: 0x7C8194)
        case .runnerLight: Color(hex: 0x7B8092)
        default: secondary.opacity(0.85)
        }
    }
    static var topoEdgeMuted: Color {
        switch activeTheme {
        case .runner: Color(hex: 0x3B3E4B)
        case .runnerLight: Color(hex: 0xC6CAD5)
        default: lineStrong
        }
    }
    // The native Paste button draws white text even when foregroundStyle specifies another color.
    static var pasteButtonTint: Color { accent.mix(with: .black, by: activeTheme.isLight ? 0.25 : 0.43) }
    static var warnTint: Color { warning.opacity(0.12) }
    static var dangerTint: Color { danger.opacity(activeTheme.isLight ? 0.10 : 0.14) }
    static var markOff: Color { text.opacity(0.45) }
    static var groupTint: Color { text.opacity(0.03) }
    static var glassSeparator: Color { text.opacity(activeTheme.isLight ? 0.12 : 0.09) }
    static var sidebarSelected: Color { Color(hex: current.sidebarSelected) }
    static var sidebarSelectedBorder: Color { Color(hex: current.sidebarSelectedBorder) }
    static var surfaceSelected: Color { Color(hex: current.surfaceSelected) }
    static var warningInk: Color {
        if activeTheme.isLight { return warning.mix(with: .black, by: 0.36) }
        return warning.mix(with: .white, by: activeTheme == .solarizedDark ? 0.22 : 0.12)
    }
    static var infoInk: Color {
        if activeTheme.isLight { return info.mix(with: .black, by: 0.32) }
        return activeTheme == .solarizedDark ? info.mix(with: .white, by: 0.2) : info
    }
    static var floatingShadow: Color { .black.opacity(activeTheme.isLight ? 0.13 : 0.4) }

    static func hue(_ seed: String) -> Color { Color(hex: activeTheme.avatar.color(for: seed)) }

    static func mark(_ tint: MarkTint) -> Color {
        switch tint {
        case .accent: accent
        case .claude: Color(hex: activeTheme.isLight ? 0xBF5435 : 0xD97757)
        case .copilot: Color(hex: activeTheme.isLight ? 0x8534F3 : 0xB48AFF)
        case .trae: Color(hex: activeTheme.isLight ? 0x00834B : 0x32F08C)
        case .text: text
        case .secondary: secondary
        case .off: markOff
        }
    }
}
extension UIColor {
    convenience init(hex: UInt, alpha: Double = 1) { self.init(red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255, alpha: alpha) }
}
extension Color {
    init(hex: UInt) { self.init(uiColor: UIColor(hex: hex)) }
}

struct Panel<Content: View>: View {
    var cornerRadius: CGFloat = 20
    @ViewBuilder let content: Content
    var body: some View { VStack(spacing: 0) { content }.background(Palette.panel, in: RoundedRectangle(cornerRadius: cornerRadius)) }
}
struct SectionLabel: View {
    let title: String
    var count: Int? = nil
    var color: Color? = nil
    var body: some View {
        HStack(spacing: 8) {
            Text(title.uppercased()).foregroundStyle(color ?? Palette.muted)
            if let count { Text(verbatim: "\(count)").foregroundStyle(Palette.muted) }
        }.uiFont(.badge, weight: .semibold).frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 4)
    }
}
struct DemoNotice: View {
    var offline = false
    var reconnecting = false
    var state: ConnectionState? = nil
    var missingFromAccount = false
    var body: some View {
        if offline {
            let text: String = switch state {
            case .paused:
                AppLocale.string("Paused · remote access was turned off on this computer")
            case .localNetworkDenied:
                AppLocale.string("Local network access is off · allow it in iOS Settings")
            default:
                if missingFromAccount {
                    AppLocale.string("Not on this account · Runner relay unavailable")
                } else {
                    reconnecting
                        ? AppLocale.string("Reconnecting · last-known data · actions unavailable")
                        : AppLocale.string("Offline · last-known data · actions unavailable")
                }
            }
            Text(text)
                .uiFont(.badge).foregroundStyle(Palette.secondary).frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("demoNotice")
        }
    }
}

struct LocalNetworkDeniedCard: View {
    let name: String
    var onRetry: (() -> Void)? = nil
    var openSettings: @MainActor () -> Void = {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("LOCAL NETWORK OFF")
                .uiFont(.badge, weight: .bold)
                .foregroundStyle(Palette.activeTheme.isLight ? Palette.warningInk : Palette.warning)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Palette.warning.opacity(0.14), in: Capsule())

            Text("Local network access is off")
                .uiFont(.body, weight: .bold)
                .foregroundStyle(Palette.text)
                .fixedSize(horizontal: false, vertical: true)

            Text("Allow Local Network for Runner in iOS Settings to connect directly to \(name) over Wi-Fi.")
                .uiFont(.subbody)
                .foregroundStyle(Palette.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button("Open Settings", action: openSettings)
                .buttonStyle(PrimaryButtonStyle())
                .padding(.top, 4)
                .accessibilityIdentifier("localNetwork.openSettings")

            if let onRetry {
                Button("Try again", action: onRetry)
                    .uiFont(.subbody, weight: .semibold)
                    .foregroundStyle(Palette.secondary)
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("localNetwork.retry")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Palette.warning.opacity(0.32), lineWidth: 1)
        )
        .accessibilityIdentifier("localNetwork.deniedCard")
    }
}
struct RuntimeMark: View {
    let runtime: Runtime
    var tint: MarkTint? = nil
    var size: CGFloat = 16
    var body: some View {
        Group {
            if let asset = runtime.asset, runtime.usesOriginalColors {
                Image(asset).renderingMode(.original).resizable().scaledToFit().opacity(tint == .off ? 0.45 : 1)
            } else if let asset = runtime.asset {
                Image(asset).renderingMode(.template).resizable().scaledToFit().foregroundStyle(color)
            } else { Image(systemName: "terminal").resizable().scaledToFit().foregroundStyle(color) }
        }.frame(width: size, height: size).accessibilityLabel(runtime.displayName)
    }
    private var color: Color { Palette.mark(tint ?? .of(kind: .chat, runtime: runtime, stopped: false)) }
}
struct SessionMark: View {
    enum Placement {
        case sidebar(runtimeSize: CGFloat), header, menu

        var avatarSize: CGFloat {
            switch self {
            case .sidebar: 20
            case .header: 18
            case .menu: 30
            }
        }
    }

    let runtime: Runtime
    let avatarSeed: String?
    let tint: MarkTint
    let placement: Placement

    var body: some View {
        if let avatarSeed {
            ZStack { PixelAvatar(seed: avatarSeed, size: placement.avatarSize) }
                .opacity(tint == .off ? 0.45 : 1)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(runtime.displayName)
        } else {
            switch placement {
            case .sidebar(let size):
                RuntimeMark(runtime: runtime, tint: tint, size: size)
            case .header:
                RuntimeMark(runtime: runtime, tint: tint, size: 14)
            case .menu:
                RuntimeMark(runtime: runtime, tint: tint, size: 16)
                    .frame(width: 30, height: 30).background(Palette.raised, in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }
}
// The toolbar's and menus' glass: Liquid Glass on iOS 26, a thin material before it, the solid panel with Reduce Transparency.
struct Glass<S: InsettableShape>: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let shape: S
    var floating = false
    func body(content: Content) -> some View {
        if reduceTransparency {
            content.background { backdrop(shape.fill(Palette.panel)) }
        } else if #available(iOS 26, *) {
            content.glassEffect(floating ? .regular : .regular.interactive(), in: shape)
        } else {
            content.background { backdrop(shape.fill(.thinMaterial)) }
        }
    }
    // The shadow belongs to the shape alone; on the whole view it would shadow every glyph and label too.
    private func backdrop(_ fill: some View) -> some View {
        fill.overlay(shape.strokeBorder(Palette.glassSeparator, lineWidth: 1))
            .shadow(color: floating ? Palette.floatingShadow : .black.opacity(Palette.activeTheme.isLight ? 0.10 : 0.25), radius: floating ? 16 : 6, y: floating ? 12 : 4)
    }
}
extension View {
    func runnerSheetAppearance(_ store: Hosts) -> some View {
        // A presented sheet can retain its original style when a forced scheme returns to Auto.
        tint(Palette.accent)
            .environment(\.uiTextSize, store.appearance.textSize)
            .environment(\.locale, store.effectiveLocale)
            .preferredColorScheme(store.effectiveTheme.isLight ? .light : .dark)
    }

    func glass(in shape: some InsettableShape, floating: Bool = false) -> some View { modifier(Glass(shape: shape, floating: floating)) }
}
@MainActor
private enum PixelAvatarCache {
    private struct Key: Hashable {
        let seed: String
        let sizeBits: UInt64
        let scaleBits: UInt64
        let theme: TerminalThemeID
    }

    private static var images: [Key: UIImage] = [:]
    private static let maxEntries = 256

    static func image(seed: String, size: CGFloat, scale: CGFloat, theme: TerminalThemeID) -> UIImage {
        let clampedSize = max(1, size)
        let clampedScale = max(1, scale)
        let key = Key(
            seed: seed,
            sizeBits: Double(clampedSize).bitPattern,
            scaleBits: Double(clampedScale).bitPattern,
            theme: theme
        )
        if let cached = images[key] { return cached }
        let rendered = render(seed: seed, size: clampedSize, scale: clampedScale, theme: theme)
        if images.count >= maxEntries { images.removeAll(keepingCapacity: true) }
        images[key] = rendered
        return rendered
    }

    private static func render(seed: String, size: CGFloat, scale: CGFloat, theme: TerminalThemeID) -> UIImage {
        let background = theme.isLight ? UIColor(hex: theme.ui.text, alpha: 0.08) : UIColor(hex: theme.ui.raised)
        let foreground = UIColor(hex: theme.avatar.color(for: seed))
        let cells = Avatar.cells(for: seed)
        let cornerRadius = Avatar.cornerRadius(size)

        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format)
        return renderer.image { context in
            let bounds = CGRect(x: 0, y: 0, width: size, height: size)
            UIBezierPath(roundedRect: bounds, cornerRadius: cornerRadius).addClip()
            background.setFill()
            context.fill(bounds)
            foreground.setFill()
            let cell = size / 5
            for (index, on) in cells.enumerated() where on {
                context.fill(CGRect(x: CGFloat(index % 5) * cell, y: CGFloat(index / 5) * cell, width: cell, height: cell))
            }
        }
    }
}

/// A slot's pixel avatar: the desktop's `RoleAvatar` for the same handle.
struct PixelAvatar: View, Equatable {
    let seed: String
    var size: CGFloat = 28
    @Environment(\.displayScale) private var displayScale

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.seed == rhs.seed && lhs.size == rhs.size
    }

    var body: some View {
        let image = PixelAvatarCache.image(
            seed: seed,
            size: size,
            scale: displayScale,
            theme: Palette.activeTheme
        )
        Image(uiImage: image)
            .interpolation(.none)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Tiled slot-avatar picture for a crew: 1 full avatar, 2 side-by-side, or a 2×2 grid of up to 4 slots.
struct CrewPicture: View, Equatable {
    let handles: [String]
    var size: CGFloat = 38

    private var normalizedHandles: [String] {
        handles.prefix(4).map { NewSessionPickerCatalog.cleanHandle($0) }.filter { !$0.isEmpty }
    }

    var body: some View {
        let items = normalizedHandles
        let radius = Avatar.cornerRadius(size)
        Group {
            if items.isEmpty {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Palette.panel)
                    .overlay(
                        Image(systemName: "person.2")
                            .font(.system(size: max(12, (size * 0.42).rounded()), weight: .medium))
                            .foregroundStyle(Palette.muted)
                    )
                    .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Palette.lineStrong, lineWidth: 1))
            } else if items.count == 1 {
                PixelAvatar(seed: items[0], size: size)
            } else {
                let inset = max(2, (size * 0.08).rounded())
                let gap = max(2, (size * 0.055).rounded())
                let tile = max(8, ((size - inset * 2 - gap) / 2).rounded(.down))
                ZStack {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(Palette.panel)
                    if items.count == 2 {
                        HStack(spacing: gap) {
                            PixelAvatar(seed: items[0], size: tile)
                            PixelAvatar(seed: items[1], size: tile)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: gap) {
                            HStack(spacing: gap) {
                                PixelAvatar(seed: items[0], size: tile)
                                PixelAvatar(seed: items[1], size: tile)
                            }
                            HStack(spacing: gap) {
                                PixelAvatar(seed: items[2], size: tile)
                                if items.count >= 4 {
                                    PixelAvatar(seed: items[3], size: tile)
                                } else {
                                    Color.clear.frame(width: tile, height: tile)
                                }
                            }
                        }
                    }
                }
                .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Palette.lineStrong, lineWidth: 1))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
struct TemplateIcon: View {
    let name: String
    let size: CGFloat
    var color: Color? = nil

    var body: some View {
        let icon = Image(name)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
        if let color {
            icon.foregroundStyle(color)
        } else {
            icon
        }
    }
}

struct WorkingSpinnerView: View {
    static let cycleDuration: TimeInterval = 0.9

    static func rotationDegrees(elapsed: TimeInterval, reduceMotion: Bool = false) -> Double {
        guard !reduceMotion else { return 0 }
        let clamped = max(0, elapsed)
        return (clamped / cycleDuration).truncatingRemainder(dividingBy: 1) * 360
    }

    let size: CGFloat
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var startedAt: Date?

    var body: some View {
        if reduceMotion {
            TemplateIcon(name: "StatusLoaderCircle", size: size, color: color)
                .rotationEffect(.degrees(Self.rotationDegrees(elapsed: 0, reduceMotion: reduceMotion)))
        } else {
            TimelineView(.animation) { context in
                let elapsed = max(0, context.date.timeIntervalSince(startedAt ?? context.date))
                TemplateIcon(name: "StatusLoaderCircle", size: size, color: color)
                    .rotationEffect(.degrees(Self.rotationDegrees(elapsed: elapsed, reduceMotion: reduceMotion)))
            }
            .onAppear {
                if startedAt == nil { startedAt = .now }
            }
            .onDisappear {
                startedAt = nil
            }
        }
    }
}

struct StatusGlyph: View {
    enum Size {
        case regular
        case large

        fileprivate var slot: CGFloat { self == .regular ? 16 : 18 }
        fileprivate var icon: CGFloat { self == .regular ? 12 : 14 }
        fileprivate var circle: CGFloat { self == .regular ? 8 : 9 }
        fileprivate var strokeWidth: CGFloat { self == .regular ? 1.15 : 1.25 }
    }

    let kind: StatusGlyphKind
    var size: Size = .regular
    var label: String? = nil
    var tint: Color? = nil

    @UIScaledMetric private var slotSize: CGFloat
    @UIScaledMetric private var iconSize: CGFloat
    @UIScaledMetric private var circleSize: CGFloat

    init(kind: StatusGlyphKind, size: Size = .regular, label: String? = nil, tint: Color? = nil) {
        self.kind = kind
        self.size = size
        self.label = label
        self.tint = tint
        _slotSize = UIScaledMetric(wrappedValue: size.slot)
        _iconSize = UIScaledMetric(wrappedValue: size.icon)
        _circleSize = UIScaledMetric(wrappedValue: size.circle)
    }

    var body: some View {
        Group {
            switch kind {
            case .working:
                WorkingSpinnerView(size: iconSize, color: color)
            case .idle:
                Circle()
                    .strokeBorder(color, lineWidth: size.strokeWidth)
                    .frame(width: circleSize, height: circleSize)
            case .unread:
                Circle()
                    .fill(color)
                    .frame(width: circleSize, height: circleSize)
            case .approval:
                TemplateIcon(name: "StatusHand", size: iconSize, color: color)
            case .answer:
                TemplateIcon(name: "StatusMessageCircle", size: iconSize, color: color)
            case .needsYou:
                TemplateIcon(name: "StatusTriangleAlert", size: iconSize, color: color)
            case .interrupted:
                TemplateIcon(name: "StatusCirclePause", size: iconSize, color: color)
            case .stopped:
                TemplateIcon(name: "StatusSquare", size: iconSize, color: color)
            case .error:
                TemplateIcon(name: "StatusCircleAlert", size: iconSize, color: color)
            }
        }
        .frame(width: slotSize, height: slotSize)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label ?? kind.accessibilityLabel)
    }

    private var color: Color {
        if let tint { return tint }
        return switch kind {
        case .working, .idle, .stopped: Palette.secondary
        case .unread: Palette.accent
        case .approval, .answer, .needsYou, .interrupted: Palette.warning
        case .error: Palette.danger
        }
    }
}

struct PendingAskCountPill: View {
    let count: Int
    @UIScaledMetric(relativeTo: .caption2) private var iconSize: CGFloat = 11

    var body: some View {
        let tint = Palette.warning
        let labelTint = Palette.activeTheme.isLight ? Palette.warningInk : Palette.warning
        let strokeOpacity = Palette.activeTheme.isLight ? 0.48 : 0.6
        let fillOpacity = Palette.activeTheme.isLight ? 0.12 : 0.14
        HStack(spacing: 3) {
            TemplateIcon(name: "StatusHand", size: iconSize, color: tint)
                .accessibilityHidden(true)
            Text(verbatim: "\(count)")
                .uiFont(.badge, weight: .bold)
                .monospacedDigit()
                .foregroundStyle(labelTint)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(tint.opacity(fillOpacity), in: Capsule())
        .overlay(Capsule().strokeBorder(tint.opacity(strokeOpacity), lineWidth: 1))
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(AppLocale.string("\(count) pending questions"))
    }
}

struct SessionTransitionPill: View {
    let title: String
    var accessibilityLabel: String? = nil
    let identifier: String

    var body: some View {
        let pill = HStack(spacing: 10) {
            StatusGlyph(kind: .working, size: .large, tint: Palette.info)
                .accessibilityHidden(true)
            Text(title)
                .uiFont(.subbody, weight: .medium)
                .foregroundStyle(Palette.infoInk)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Palette.info.opacity(0.1), in: Capsule())
        .overlay(Capsule().strokeBorder(Palette.info.opacity(0.4), lineWidth: 1))
        .fixedSize()
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)

        if let accessibilityLabel {
            pill.accessibilityLabel(accessibilityLabel)
        } else {
            pill
        }
    }
}

struct StartingOverlayView: View {
    let overlay: StartingSessionOverlay
    var scrimColor: Color? = nil

    var body: some View {
        ZStack {
            (scrimColor ?? Palette.terminal).opacity(0.7)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            SessionTransitionPill(
                title: overlay.label,
                accessibilityLabel: overlay.accessibilityLabel,
                identifier: "session.starting"
            )
        }
        .allowsHitTesting(false)
    }
}

private struct ArchivingPulseDot: View {
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var startedAt: Date?

    var body: some View {
        if reduceMotion {
            Circle().fill(Palette.warning).frame(width: size, height: size)
        } else {
            TimelineView(.animation) { context in
                let elapsed = max(0, context.date.timeIntervalSince(startedAt ?? context.date))
                Circle()
                    .fill(Palette.warning)
                    .opacity(ArchivingPill.pulseOpacity(elapsed: elapsed))
                    .frame(width: size, height: size)
            }
            .onAppear { if startedAt == nil { startedAt = .now } }
            .onDisappear { startedAt = nil }
        }
    }
}

struct ArchivingPill: View {
    enum Style {
        case overlay
        case compact
    }

    static let pulseCycleDuration: TimeInterval = 0.8

    static func pulseOpacity(elapsed: TimeInterval) -> Double {
        let clamped = max(0, elapsed)
        let phase = (clamped / pulseCycleDuration).truncatingRemainder(dividingBy: 1)
        return phase <= 0.5 ? 0.4 + phase * 1.2 : 1.6 - phase * 1.2
    }

    static func fillOpacity(for theme: TerminalThemeID) -> Double {
        theme.isLight ? 0.12 : 0.15
    }

    let style: Style
    var backdropColor: Color? = nil

    @UIScaledMetric(relativeTo: .subheadline) private var overlayDotSize: CGFloat = 8
    @UIScaledMetric(relativeTo: .subheadline) private var overlayMinHeight: CGFloat = 34
    @UIScaledMetric(relativeTo: .caption) private var compactDotSize: CGFloat = 6
    @UIScaledMetric(relativeTo: .caption) private var compactMinHeight: CGFloat = 24

    var body: some View {
        let tintOpacity = Self.fillOpacity(for: Palette.activeTheme)
        let shadowOpacity = Palette.activeTheme.isLight ? 0.12 : 0.35
        HStack(spacing: style == .overlay ? 8 : 6) {
            ArchivingPulseDot(size: style == .overlay ? overlayDotSize : compactDotSize)
                .accessibilityHidden(true)
            Text("Archiving…")
                .uiFont(style == .overlay ? .sender : .badge, weight: .semibold)
                .foregroundStyle(Palette.warningInk)
        }
        .padding(.horizontal, style == .overlay ? 16 : 10)
        .padding(.vertical, style == .overlay ? 8 : 4)
        .frame(minHeight: style == .overlay ? overlayMinHeight : compactMinHeight)
        .background {
            if style == .overlay {
                Capsule()
                    .fill((backdropColor ?? Palette.terminal).opacity(0.92))
                    .overlay(Capsule().fill(Palette.warning.opacity(tintOpacity)))
            } else {
                Capsule().fill(Palette.warning.opacity(tintOpacity))
            }
        }
        .overlay(Capsule().strokeBorder(Palette.warning.opacity(0.4), lineWidth: 1))
        .shadow(color: style == .overlay ? .black.opacity(shadowOpacity) : .clear, radius: style == .overlay ? 12 : 0, y: style == .overlay ? 6 : 0)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Archiving")
    }
}

struct ArchivingOverlayView: View {
    var identifier = "chat"
    var scrimColor: Color? = nil

    var body: some View {
        ZStack {
            (scrimColor ?? Palette.terminal).opacity(0.8)
                .contentShape(Rectangle())
                .accessibilityHidden(true)
            ArchivingPill(style: .overlay, backdropColor: scrimColor)
                .accessibilityIdentifier(identifier + ".archiving")
        }
    }
}

struct SessionStatus: View {
    let session: DemoSession
    var body: some View {
        StatusGlyph(kind: session.statusGlyph)
    }
}
struct ActionRow: View {
    let title: String
    var detail: String? = nil
    let symbol: String
    var color: Color? = nil
    @UIScaledMetric private var iconBoxSize: CGFloat = 28

    var body: some View {
        let foreground = color ?? Palette.text
        HStack(spacing: 12) {
            Image(systemName: symbol).uiFont(.body).frame(width: iconBoxSize, height: iconBoxSize).padding(8).background(Palette.raised, in: RoundedRectangle(cornerRadius: 10)).foregroundStyle(foreground)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).uiFont(.body).foregroundStyle(foreground)
                if let detail { Text(detail).uiFont(.badge).foregroundStyle(Palette.muted) }
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right").uiFont(.badge).foregroundStyle(Palette.muted)
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }
}
struct PrimaryButtonStyle: ButtonStyle {
    var color: Color? = nil

    func makeBody(configuration: Configuration) -> some View {
        ButtonContent(color: color, configuration: configuration)
    }

    private struct ButtonContent: View {
        let color: Color?
        let configuration: Configuration
        @UIScaledMetric private var minHeight: CGFloat = 48

        var body: some View {
            configuration.label.uiFont(.body, weight: .semibold).foregroundStyle(Palette.accentInk)
                .frame(maxWidth: .infinity, minHeight: minHeight).background(color ?? Palette.accent, in: RoundedRectangle(cornerRadius: 13))
                .opacity(configuration.isPressed ? 0.7 : 1)
        }
    }
}
