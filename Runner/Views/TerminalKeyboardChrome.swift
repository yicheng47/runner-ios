import SwiftUI

struct TerminalKeyboardChrome: View {
    let shell: Bool
    var customKeys: [TerminalKeyRole]? = nil
    let input: TerminalInputState
    let keysEnabled: Bool
    var answering = false
    @Binding var navigation: TerminalKeyLayer
    @Binding var modifiers: TerminalInputModifiers
    var sources: PhotoSources?
    var onPhotos: (([PhotoInput]) -> Void)?
    let onDraft: () -> Void
    let onLive: () -> Void
    let onToggleKeyboard: () -> Void
    let onKey: (TerminalInputKey) -> Void
    let onPaste: (String) -> Void

    private var activeCustomKeys: [TerminalKeyRole] {
        customKeys ?? (shell ? TerminalKeyRole.defaultShellKeys : TerminalKeyRole.defaultAgentKeys)
    }

    var body: some View {
        HStack(spacing: 2) {
            if let leading = input.leading { end(leading) }
            Group {
            if answering {
                answer(Text(verbatim: "↑"), AppLocale.string("Up arrow"), .up)
                answer(Text(verbatim: "↓"), AppLocale.string("Down arrow"), .down)
                answer(Text(Image(systemName: "return")), AppLocale.string("Return"), .enter)
                escape
            } else if navigation != .main {
                ForEach(Array(navigation.keys(shell: shell).enumerated()), id: \.offset) { _, key in
                    layerKey(key)
                }
                more
            } else {
                ForEach(activeCustomKeys) { role in
                    customKey(role)
                }
                more
            }
            }.disabled(!keysEnabled).opacity(keysEnabled ? 1 : 0.45)
            end(input.trailing)
        }.buttonStyle(.plain).font(.system(size: 17, weight: .medium)).foregroundStyle(Palette.text)
            .padding(.horizontal, 5)
            .frame(height: 50)
            .background {
                ZStack {
                    Capsule().fill(Palette.panel)
                    Capsule().strokeBorder(Palette.lineStrong, lineWidth: 1)
                }.allowsHitTesting(false)
            }
            .accessibilityElement(children: .contain).accessibilityIdentifier("terminal.capsule")
    }
    @ViewBuilder private func end(_ end: TerminalInputState.End) -> some View {
        switch end {
        case .add:
            let plus = Image(systemName: "plus").foregroundStyle(Palette.text)
                .frame(width: 38, height: 38).background(Palette.raised, in: Circle())
                .frame(width: 44, height: 44).contentShape(Rectangle())
            if let sources, !answering {
                Menu {
                    Button("Write a draft", systemImage: "square.and.pencil", action: onDraft)
                    Divider()
                    PhotoSourceButtons(sources: sources, limit: PreparedPhoto.maxCount)
                } label: { plus }.accessibilityLabel("Add")
            } else {
                Button(action: onDraft) { plus }.accessibilityLabel("Write a draft")
            }
        case .live:
            Button(action: onLive) {
                Text("Live").font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.secondary)
                    .frame(width: 42, height: 30).overlay(Capsule().stroke(Palette.line, lineWidth: 1))
            }.accessibilityLabel("Type live").frame(width: 46, height: 44)
        case .keyboard:
            Button(action: onToggleKeyboard) {
                Image(systemName: input.keyboardVisible ? "keyboard.chevron.compact.down" : "keyboard")
                    .foregroundStyle(input.keyboardVisible ? Palette.text : Palette.accent)
                    .frame(width: 44, height: 38)
                    .background(input.keyboardVisible ? Palette.raised : Palette.accentTint, in: Capsule())
            }.accessibilityLabel(input.keyboardVisible ? AppLocale.string("Hide keyboard") : AppLocale.string("Show keyboard")).frame(height: 44)
        }
    }
    private func answer(_ glyph: Text, _ label: String, _ key: TerminalInputKey) -> some View {
        Button { onKey(key) } label: {
            glyph.font(.system(size: 17, weight: .medium)).frame(maxWidth: .infinity).frame(height: 32)
                .frame(height: 44).contentShape(Rectangle())
        }.accessibilityLabel(label)
    }
    private var returnKey: some View {
        Button { onKey(.enter) } label: {
            Image(systemName: "return").frame(maxWidth: .infinity).frame(height: 44).contentShape(Rectangle())
        }.accessibilityLabel("Return")
    }
    private var escape: some View { key("esc", AppLocale.string("Escape"), .escape) }
    private var control: some View {
        Button { modifiers.control.toggle() } label: { glyph("^", armed: modifiers.control) }
            .accessibilityLabel("Control modifier").accessibilityValue(modifiers.control ? AppLocale.string("Armed") : AppLocale.string("Off"))
            .disabled(input.drafting).opacity(input.drafting ? 0.45 : 1)
    }
    private var alt: some View {
        Button { modifiers.alt.toggle() } label: { glyph("⌥", armed: modifiers.alt) }
            .accessibilityLabel("Alt modifier").accessibilityValue(modifiers.alt ? AppLocale.string("Armed") : AppLocale.string("Off"))
            .disabled(input.drafting).opacity(input.drafting ? 0.45 : 1)
    }
    private var paste: some View {
        // iOS's own paste button drew as an empty box on a phone, so this reads the clipboard itself.
        Button { if !PhotoInput.pasteImage(onPhotos), let text = UIPasteboard.general.string { onPaste(text) } } label: {
            Image(systemName: "doc.on.clipboard").frame(maxWidth: .infinity).frame(height: 44).contentShape(Rectangle())
        }.accessibilityLabel("Paste")
    }
    @ViewBuilder private func customKey(_ role: TerminalKeyRole) -> some View {
        switch role {
        case .control: control
        case .alt: alt
        case .paste: paste
        case .returnKey: returnKey.disabled(input.drafting).opacity(input.drafting ? 0.45 : 1)
        default:
            if let liveGlyph = role.liveGlyph, let inputKey = role.inputKey {
                key(liveGlyph, role.accessibilityLabel, inputKey)
            }
        }
    }
    private var more: some View {
        Button { navigation.advance() } label: { glyph("⋯", armed: navigation != .main) }
            .accessibilityLabel("More keys")
            .accessibilityValue(navigation == .main ? AppLocale.string("Off") : AppLocale.string("On"))
    }
    private func glyph(_ title: String, armed: Bool = false) -> some View {
        Text(title).font(.system(size: title.count > 1 ? 15 : 17, weight: .medium)).lineLimit(1).minimumScaleFactor(0.75)
            .frame(width: title == "⋯" ? 36 : 30, height: 30)
            .foregroundStyle(armed ? Palette.accent : Palette.text)
            .background(armed ? Palette.accentTint : .clear, in: Capsule())
            .frame(maxWidth: .infinity).frame(height: 44).contentShape(Rectangle())
    }
    private func key(_ title: String, _ label: String, _ key: TerminalInputKey) -> some View {
        Button { onKey(key) } label: { glyph(title) }.accessibilityLabel(label)
    }
    private func repeatKey(_ title: String, _ label: String, _ key: TerminalInputKey) -> some View {
        TerminalRepeatingKey(title: title, label: label) { onKey(key) }.frame(maxWidth: .infinity).frame(height: 44)
    }
    @ViewBuilder private func layerKey(_ value: TerminalInputKey) -> some View {
        switch value {
        case .text("/"): key("/", AppLocale.string("Slash"), value)
        case .text("@"): key("@", AppLocale.string("At sign"), value)
        case .text("\u{12}"): key("^R", AppLocale.string("Control R"), value)
        case .text("~"): key("~", AppLocale.string("Tilde"), value)
        case .backtab: key("⇤", AppLocale.string("Shift Tab"), value)
        case .left: repeatKey("←", AppLocale.string("Left arrow"), value)
        case .up: repeatKey("↑", AppLocale.string("Up arrow"), value)
        case .down: repeatKey("↓", AppLocale.string("Down arrow"), value)
        case .right: repeatKey("→", AppLocale.string("Right arrow"), value)
        default: EmptyView()
        }
    }
}

private struct TerminalRepeatingKey: UIViewRepresentable {
    let title: String
    let label: String
    let onKey: () -> Void
    func makeUIView(context: Context) -> RepeatingTerminalButton { RepeatingTerminalButton(type: .custom) }
    func updateUIView(_ button: RepeatingTerminalButton, context: Context) {
        button.setTitle(title, for: .normal)
        button.setTitleColor(UIColor(Palette.text), for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 17, weight: .medium)
        button.accessibilityLabel = label
        button.onKey = onKey
        button.isEnabled = context.environment.isEnabled
    }
    static func dismantleUIView(_ button: RepeatingTerminalButton, coordinator: ()) { button.stop() }
}

private final class RepeatingTerminalButton: UIButton {
    var onKey: (() -> Void)?
    private var repeating: Task<Void, Never>?
    override init(frame: CGRect) {
        super.init(frame: frame)
        addTarget(self, action: #selector(start), for: [.touchDown, .touchDragEnter])
        addTarget(self, action: #selector(stop), for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit])
    }
    required init?(coder: NSCoder) { nil }
    @objc private func start() {
        stop(); onKey?()
        repeating = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(450))
                while !Task.isCancelled {
                    guard let self, isEnabled, window != nil else { return }
                    onKey?()
                    try await Task.sleep(for: .milliseconds(70))
                }
            } catch {}
        }
    }
    @objc func stop() { repeating?.cancel(); repeating = nil }
    override func didMoveToWindow() { super.didMoveToWindow(); if window == nil { stop() } }
    override func accessibilityActivate() -> Bool { guard isEnabled else { return false }; onKey?(); return true }
}

struct TerminalComposePanel: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var draft: String
    let prose: Bool
    let handle: TerminalComposeHandle
    var autoFocus = true
    let canSend: Bool
    var sources: PhotoSources?
    var photosEnabled = true
    var onPhotos: (([PhotoInput]) -> Void)?
    var selection: NSRange?
    var onSelection: ((NSRange) -> Void)?
    var onFocusChange: (Bool) -> Void = { _ in }
    let onCancel: () -> Void
    let onSend: () -> Void
    @State private var hasMarkedText = false
    private var canSubmit: Bool { (!draft.isEmpty || hasMarkedText) && canSend }
    var body: some View {
        let cancelButton = Button {
            hasMarkedText = false
            onCancel()
        } label: {
            Text("Cancel")
                .font(.body)
                .foregroundStyle(Palette.secondary)
                .padding(.vertical, 6)
                .frame(minHeight: 34)
        }
        .fixedSize(horizontal: true, vertical: true)
        .accessibilityIdentifier("terminal.compose.cancel")

        let sendButton = Button {
            hasMarkedText = false
            onSend()
        } label: {
            Text("Send")
                .font(.body.weight(.semibold))
                .foregroundStyle(Palette.accentInk)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .frame(minHeight: 34)
                .background(Palette.accent, in: Capsule())
        }
        .fixedSize(horizontal: true, vertical: true)
        .disabled(!canSubmit)
        .opacity(canSubmit ? 1 : 0.45)
        .accessibilityLabel("Send compose draft")
        .accessibilityIdentifier("terminal.compose.send")

        let hint = Text("Pastes, then Return")
            .font(.caption)
            .foregroundStyle(Palette.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("terminal.compose.hint")

        VStack(alignment: .leading, spacing: 8) {
            TerminalComposeEditor(text: $draft, prose: prose, handle: handle, autoFocus: autoFocus, onPhotos: onPhotos, selection: selection, onSelection: onSelection, onFocusChange: onFocusChange, onMarkedTextChange: { hasMarkedText = $0 }).padding(.horizontal, 4).frame(height: 62)
                .background(Palette.raised, in: RoundedRectangle(cornerRadius: 12))
            if dynamicTypeSize.isAccessibilitySize {
                hint.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 12) {
                if let sources {
                    Menu { PhotoSourceButtons(sources: sources, limit: PreparedPhoto.maxCount) } label: {
                        Image(systemName: "plus").foregroundStyle(Palette.accent).frame(width: 36, height: 36)
                            .background(Palette.accentTint, in: Circle()).frame(width: 44, height: 44)
                    }.accessibilityLabel("Add photos").disabled(!photosEnabled).opacity(photosEnabled ? 1 : 0.45)
                }
                cancelButton
                if !dynamicTypeSize.isAccessibilitySize { hint.lineLimit(2).minimumScaleFactor(0.85) }
                Spacer(minLength: 0)
                sendButton
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .fixedSize(horizontal: false, vertical: true)
        .background(Palette.panel)
        .overlay(alignment: .top) { Rectangle().fill(Palette.line).frame(height: 0.5) }
    }
}

@MainActor final class TerminalComposeHandle {
    weak var editor: TerminalComposeTextView?
}

struct TerminalComposeEditor: UIViewRepresentable {
    private let theme = Palette.activeTheme
    @Binding var text: String
    let prose: Bool
    let handle: TerminalComposeHandle
    var autoFocus = true
    var onPhotos: (([PhotoInput]) -> Void)?
    var selection: NSRange?
    var onSelection: ((NSRange) -> Void)?
    var onFocusChange: (Bool) -> Void = { _ in }
    var onMarkedTextChange: (Bool) -> Void = { _ in }
    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, onFocusChange: onFocusChange, onMarkedTextChange: onMarkedTextChange)
    }
    func makeUIView(context: Context) -> TerminalComposeTextView {
        let view = TerminalComposeTextView()
        view.prose = prose
        view.autoFocusOnMount = autoFocus
        view.text = text
        if let selection, NSMaxRange(selection) <= text.utf16.count { view.selectedRange = selection }
        view.delegate = context.coordinator
        view.onMarkedTextEnded = { [weak coordinator = context.coordinator, weak view] in
            guard let coordinator, let view else { return }
            coordinator.syncAfterMarkedTextEnded(view)
        }
        handle.editor = view
        return view
    }
    static func dismantleUIView(_ view: TerminalComposeTextView, coordinator: Coordinator) {
        view.onMarkedTextEnded = nil
        view.delegate = nil
    }
    func updateUIView(_ view: TerminalComposeTextView, context: Context) {
        let _ = context.environment.locale
        handle.editor = view
        view.onPhotos = onPhotos
        context.coordinator.onSelection = onSelection
        context.coordinator.text = $text
        context.coordinator.onFocusChange = onFocusChange
        context.coordinator.onMarkedTextChange = onMarkedTextChange
        view.autoFocusOnMount = autoFocus
        view.applyTheme(theme)
        if view.markedTextRange == nil, view.text != text { view.text = text }
        let isEditable = context.environment.isEnabled
        if view.isEditable != isEditable { view.isEditable = isEditable }
        let appearance: UIKeyboardAppearance = theme.isLight ? .light : .dark
        if view.keyboardAppearance != appearance {
            view.keyboardAppearance = appearance
            if view.isFirstResponder { view.reloadInputViews() }
        }
    }
    final class Coordinator: NSObject, UITextViewDelegate {
        var onSelection: ((NSRange) -> Void)?
        var text: Binding<String>
        var onFocusChange: (Bool) -> Void
        var onMarkedTextChange: (Bool) -> Void
        private var earlierSpace: Int?
        private var lastHasMarkedText = false
        init(
            text: Binding<String>,
            onFocusChange: @escaping (Bool) -> Void,
            onMarkedTextChange: @escaping (Bool) -> Void = { _ in }
        ) {
            self.text = text
            self.onFocusChange = onFocusChange
            self.onMarkedTextChange = onMarkedTextChange
        }
        func textViewDidBeginEditing(_ textView: UITextView) {
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self, textView?.isFirstResponder == true else { return }
                self.onFocusChange(true)
            }
        }
        func textViewDidEndEditing(_ textView: UITextView) {
            if lastHasMarkedText {
                lastHasMarkedText = false
                onMarkedTextChange(false)
            }
            if textView.markedTextRange == nil, text.wrappedValue != textView.text {
                text.wrappedValue = textView.text
            }
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self, textView?.isFirstResponder != true else { return }
                self.onFocusChange(false)
            }
        }
        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText value: String) -> Bool {
            let isSecondSpace = value == " " && range.length == 0 && range.location > 0
                && (textView.text as NSString).substring(with: NSRange(location: range.location - 1, length: 1)) == " "
            earlierSpace = isSecondSpace ? range.location - 1 : nil
            return true
        }
        func textViewDidChange(_ textView: UITextView) {
            let composing = textView.markedTextRange != nil && !(textView.text ?? "").isEmpty
            if lastHasMarkedText != composing {
                lastHasMarkedText = composing
                onMarkedTextChange(composing)
            }
            guard textView.markedTextRange == nil else {
                earlierSpace = nil
                return
            }
            // No trait turns off the keyboard's double-space shortcut, and UITextView applies its period without asking this delegate.
            if let earlierSpace, earlierSpace < (textView.text as NSString).length,
               (textView.text as NSString).substring(with: NSRange(location: earlierSpace, length: 1)) == "." {
                textView.textStorage.replaceCharacters(in: NSRange(location: earlierSpace, length: 1), with: " ")
            }
            earlierSpace = nil
            if text.wrappedValue != textView.text {
                text.wrappedValue = textView.text
            }
        }
        func textViewDidChangeSelection(_ textView: UITextView) {
            if textView.markedTextRange == nil { onSelection?(textView.selectedRange) }
            guard lastHasMarkedText, textView.markedTextRange == nil else { return }
            syncAfterMarkedTextEnded(textView)
        }
        func syncAfterMarkedTextEnded(_ textView: UITextView) {
            guard textView.markedTextRange == nil else { return }
            if lastHasMarkedText {
                lastHasMarkedText = false
                onMarkedTextChange(false)
            }
            earlierSpace = nil
            let current = textView.text ?? ""
            if text.wrappedValue != current {
                text.wrappedValue = current
            }
        }
    }
}

/// SwiftUI's TextEditor cannot turn off UIKit's smart punctuation, which would change the bytes of a command.
class PhotoTextView: UITextView {
    var onPhotos: (([PhotoInput]) -> Void)?
    var locked = false
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if locked { return false }
        if action == #selector(paste(_:)), onPhotos != nil { return true }
        return super.canPerformAction(action, withSender: sender)
    }
    override func insertText(_ text: String) {
        if !locked { super.insertText(text) }
    }
    override func deleteBackward() {
        if !locked { super.deleteBackward() }
    }
    override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        if !locked { super.setMarkedText(markedText, selectedRange: selectedRange) }
    }
    override func paste(_ sender: Any?) {
        guard !locked, !PhotoInput.pasteImage(onPhotos) else { return }
        super.paste(sender)
    }
}

final class TerminalComposeTextView: PhotoTextView {
    var autoFocusOnMount = true
    var onMarkedTextEnded: (() -> Void)?
    private var appliedTheme: TerminalThemeID?
    /// An agent's draft is prose, with autocorrect, spell check and sentence capitalization; a shell's is not.
    var prose = false {
        didSet {
            autocorrectionType = prose ? .yes : .no
            spellCheckingType = prose ? .yes : .no
            autocapitalizationType = prose ? .sentences : .none
        }
    }
    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        backgroundColor = .clear
        font = .preferredFont(forTextStyle: .body)
        adjustsFontForContentSizeCategory = true
        applyTheme(Palette.activeTheme)
        autocapitalizationType = .none
        autocorrectionType = .no
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        inlinePredictionType = .no
        mathExpressionCompletionType = .no
        accessibilityIdentifier = "terminal.compose.draft"
    }
    required init?(coder: NSCoder) { nil }
    override var accessibilityLabel: String? {
        get { super.accessibilityLabel ?? AppLocale.string("Compose draft") }
        set { super.accessibilityLabel = newValue }
    }
    func applyTheme(_ theme: TerminalThemeID) {
        guard appliedTheme != theme else { return }
        appliedTheme = theme
        textColor = UIColor(hex: theme.ui.text)
        tintColor = UIColor(hex: theme.ui.accent)
    }
    override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        let wasMarked = markedTextRange != nil
        super.setMarkedText(markedText, selectedRange: selectedRange)
        if wasMarked, markedTextRange == nil {
            onMarkedTextEnded?()
        }
    }
    override func unmarkText() {
        let wasMarked = markedTextRange != nil
        super.unmarkText()
        if wasMarked, markedTextRange == nil {
            onMarkedTextEnded?()
        }
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, autoFocusOnMount else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window != nil, self.autoFocusOnMount else { return }
            self.becomeFirstResponder()
        }
    }
}

struct TerminalPhotoReview: View {
    let draft: PhotoDraft
    let sources: PhotoSources
    let destination: String
    let eligible: Bool
    let unsupported: Bool
    let paste: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(destination, systemImage: "desktopcomputer").lineLimit(1)
                Text(draft.items.count == 1 ? AppLocale.string("1 photo · \(PreparedPhoto.size(draft.total))") :
                     AppLocale.string("\(draft.items.count) photos · \(PreparedPhoto.size(draft.total))"))
                    .foregroundStyle(Palette.secondary).fixedSize(horizontal: true, vertical: false)
            }.font(.subheadline).dynamicTypeSize(...DynamicTypeSize.accessibility1)
            PhotoTray(draft: draft, sources: eligible ? sources : nil)
            if unsupported { Text("Update Runner on this computer to paste photos.").font(.caption) }
            PhotoTransferStatus(draft: draft, terminal: true)
            if !draft.locked {
                actions.buttonStyle(.plain).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8).background(Palette.panel)
        .accessibilityElement(children: .contain).accessibilityLabel("Review photos")
    }

    @ViewBuilder private var actions: some View {
        let cancel = Button { draft.discard() } label: {
            Text("Cancel").foregroundStyle(Palette.secondary).lineLimit(1)
                .frame(minWidth: 44, minHeight: 44, alignment: .leading).contentShape(Rectangle())
        }
        .accessibilityIdentifier("terminal.photos.cancel")

        if draft.unconfirmed {
            cancel
        } else {
            let hint = Text("No automatic Return").font(.caption).foregroundStyle(Palette.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("terminal.photos.hint")
            let canPaste = eligible && draft.ready
            let pasteButton = Button(action: paste) {
                Text(draft.failure == nil ? AppLocale.string("Paste photos") : AppLocale.string("Retry"))
                    .font(.subheadline.bold()).foregroundStyle(Palette.accentInk).lineLimit(1)
                    .padding(.horizontal, 14).padding(.vertical, 6).frame(minHeight: 36)
                    .background(Palette.accent, in: Capsule())
                    .frame(minHeight: 44).contentShape(Rectangle())
            }
            .disabled(!canPaste).opacity(canPaste ? 1 : 0.45)
            .accessibilityIdentifier("terminal.photos.paste")

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    cancel
                    Spacer(minLength: 0)
                    hint
                    pasteButton
                }
                VStack(alignment: .leading, spacing: 4) {
                    hint
                    let buttons = HStack(spacing: 8) {
                        cancel
                        Spacer(minLength: 0)
                        pasteButton
                    }
                    ViewThatFits(in: .horizontal) {
                        buttons
                        buttons.dynamicTypeSize(...DynamicTypeSize.accessibility2).minimumScaleFactor(0.75)
                    }
                }
            }
        }
    }
}
