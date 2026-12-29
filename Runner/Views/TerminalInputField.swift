import SwiftUI

@MainActor final class TerminalKeyboardHandle {
    weak var responder: TerminalKeyboardResponder?
}

struct TerminalInputProxy: UIViewRepresentable {
    let handle: TerminalKeyboardHandle
    let focused: Bool
    var yielding = false
    let allowed: Bool
    var paused = false
    var onPhotos: (([PhotoInput]) -> Void)?
    let appearance: UIKeyboardAppearance
    let modifierArmed: () -> Bool
    let onInput: ([UInt8]) -> Void
    let onKey: (TerminalInputKey, TerminalInputModifiers) -> Void
    let onDraft: (String?) -> Void
    var onCommitDraft: ((String) -> Void)? = nil
    let onPaste: (String) -> Void
    let onFocusGained: () -> Void
    let onFocusLost: () -> Void

    func makeUIView(context: Context) -> TerminalKeyboardResponder {
        let view = TerminalKeyboardResponder()
        view.isAccessibilityElement = false
        handle.responder = view
        return view
    }
    func updateUIView(_ view: TerminalKeyboardResponder, context: Context) {
        handle.responder = view
        view.paused = paused
        view.onPhotos = onPhotos
        view.inputAllowed = allowed
        view.modifierArmed = modifierArmed
        view.onInput = onInput
        view.onKey = onKey
        view.onDraft = onDraft
        view.onCommitDraft = onCommitDraft
        view.onPaste = onPaste
        view.onFocusGained = onFocusGained
        view.onFocusLost = onFocusLost
        if view.keyboardAppearance != appearance {
            view.keyboardAppearance = appearance
            if view.isFirstResponder { view.reloadInputViews() }
        }
        view.wantsFocus = allowed && focused
        view.yielding = yielding
        view.reconcileFocus()
    }
    static func dismantleUIView(_ view: TerminalKeyboardResponder, coordinator: ()) {
        view.wantsFocus = false
        view.inputAllowed = false
        view.onInput = nil; view.onKey = nil; view.onDraft = nil; view.onCommitDraft = nil; view.onPaste = nil
        view.onFocusGained = nil; view.onFocusLost = nil
        view.resignFirstResponder()
    }
}

final class TerminalTextPosition: UITextPosition {
    let offset: Int
    init(_ offset: Int) { self.offset = offset }
    override func isEqual(_ object: Any?) -> Bool {
        (object as? TerminalTextPosition)?.offset == offset
    }
    override var hash: Int { offset.hashValue }
}

final class TerminalTextRange: UITextRange {
    let range: NSRange
    init(_ range: NSRange) { self.range = range }
    override var start: UITextPosition { TerminalTextPosition(range.location) }
    override var end: UITextPosition { TerminalTextPosition(NSMaxRange(range)) }
    override var isEmpty: Bool { range.length == 0 }
    override func isEqual(_ object: Any?) -> Bool {
        (object as? TerminalTextRange)?.range == range
    }
    override var hash: Int {
        var hasher = Hasher()
        hasher.combine(range.location)
        hasher.combine(range.length)
        return hasher.finalize()
    }
}

/// The hidden first responder that takes the software and hardware keyboards. The Ghostty surface stays display-only.
final class TerminalKeyboardResponder: UIView, UITextInput {
    var paused = false
    var onPhotos: (([PhotoInput]) -> Void)?
    var inputAllowed = false {
        didSet { if oldValue, !inputAllowed { cancelDraftOrContext() } }
    }
    var wantsFocus = false
    /// The draft editor is taking the keyboard; letting it take focus directly keeps the keyboard up.
    var yielding = false
    var modifierArmed: () -> Bool = { false }
    var onInput: (([UInt8]) -> Void)?
    var onKey: ((TerminalInputKey, TerminalInputModifiers) -> Void)?
    var onDraft: ((String?) -> Void)?
    var onCommitDraft: ((String) -> Void)?
    var onPaste: ((String) -> Void)?
    var onFocusGained: (() -> Void)?
    var onFocusLost: (() -> Void)?
    private(set) var document = TerminalKeyboardDocument()
    private var hasHeldCommit = false
    private var focusScheduled = false
    private var settingFocus = false
    lazy var tokenizer: any UITextInputTokenizer = UITextInputStringTokenizer(textInput: self)
    weak var inputDelegate: (any UITextInputDelegate)?

    var keyboardAppearance: UIKeyboardAppearance = .default
    var keyboardType: UIKeyboardType = .default
    var returnKeyType: UIReturnKeyType = .default
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var autocorrectionType: UITextAutocorrectionType = .no
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var inlinePredictionType: UITextInlinePredictionType = .no
    var mathExpressionCompletionType: UITextMathExpressionCompletionType = .no
    var enablesReturnKeyAutomatically = false

    override var canBecomeFirstResponder: Bool { inputAllowed }
    var hasText: Bool { inputAllowed }

    override func didMoveToWindow() { super.didMoveToWindow(); reconcileFocus() }
    func reconcileFocus() {
        guard !focusScheduled else { return }
        focusScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            focusScheduled = false
            settingFocus = true
            defer { settingFocus = false }
            if inputAllowed && wantsFocus && window != nil {
                if !isFirstResponder { becomeFirstResponder() }
            } else if isFirstResponder, !(inputAllowed && yielding) { resignFirstResponder() }
        }
    }
    /// Takes the keyboard straight from the draft editor before it leaves, so the keyboard stays up.
    func takeFocus() {
        guard inputAllowed else { return }
        wantsFocus = true
        settingFocus = true
        defer { settingFocus = false }
        becomeFirstResponder()
    }
    @discardableResult override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        // UIKit hands focus back when a prompt closes, so the keyboard returns as in any native editor.
        if became, !settingFocus {
            wantsFocus = true
            onFocusGained?()
        }
        return became
    }
    @discardableResult override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        cancelDraftOrContext()
        if !settingFocus {
            wantsFocus = false
            onFocusLost?()
        }
        return true
    }

    func insertText(_ text: String) {
        guard !paused, inputAllowed else { return }
        if document.draft != nil {
            if modifierArmed() {
                deliverOwed()
                synchronize { document.clear() }
                hasHeldCommit = false
                onDraft?(nil)
                send(Array(text.replacingOccurrences(of: "\n", with: "\r").utf8))
                return
            }
            commitCurrentDraft(replacingWith: text)
            return
        }
        // An armed modifier turns the text into a key, which leaves nothing to revise.
        if modifierArmed() {
            deliverOwed()
            send(Array(text.replacingOccurrences(of: "\n", with: "\r").utf8))
            endContext()
            return
        }
        document.type(text)
        if document.endsLine { endContext() } else { typedChanged() }
    }
    func deleteBackward() {
        guard !paused, inputAllowed else { return }
        switch document.deleteBackward() {
        case .terminal:
            clearHeldCommitIfNeeded()
            deliverOwed()
            send([127])
            // With typed text still after the caret, the terminal deleted text this document holds.
            if !document.isIdle { endContext() }
        case .typed:
            clearHeldCommitIfNeeded()
            typedChanged()
        case .draft:
            hasHeldCommit = false
            onDraft?(document.draft)
        case .none: break
        }
    }
    /// Text that only adds goes at once. An erasing edit waits for the end of UIKit's turn, since dictation can type the same text back within it and the terminal should see only the net change.
    private func typedChanged() {
        guard document.typedLength <= TerminalKeyboardDocument.capacity else { endContext(); return }
        guard let owed = document.owed else { return }
        if owed.deletes == 0 { deliverOwed() }
        else { DispatchQueue.main.async { [weak self] in self?.deliverOwed() } }
    }
    private func deliverOwed() {
        if let edit = document.takeOwed() { send(edit.bytes) }
    }
    private func send(_ bytes: [UInt8]) {
        if !paused, inputAllowed, !bytes.isEmpty { onInput?(bytes) }
    }
    private func synchronize(_ change: () -> Void) {
        inputDelegate?.textWillChange(self)
        inputDelegate?.selectionWillChange(self)
        change()
        inputDelegate?.selectionDidChange(self)
        inputDelegate?.textDidChange(self)
    }
    private func clearHeldCommitIfNeeded() {
        guard hasHeldCommit else { return }
        hasHeldCommit = false
        onDraft?(nil)
    }
    private func commitCurrentDraft(replacingWith text: String?) {
        var committed = ""
        synchronize { committed = document.commitDraft(replacingWith: text) ?? "" }
        deliverOwed()
        let endedLine = document.endsLine
        if endedLine || document.typedLength > TerminalKeyboardDocument.capacity {
            endContext()
        }
        if !endedLine, !committed.isEmpty, let onCommitDraft {
            hasHeldCommit = true
            onCommitDraft(committed)
        } else {
            hasHeldCommit = false
            onDraft?(nil)
        }
    }
    /// Ends the keyboard's context, so it forgets the typed text and any state it keeps between edits.
    func endContext() {
        deliverOwed()
        synchronize { document.clear() }
        clearHeldCommitIfNeeded()
    }
    /// Commits a draft as typed before another key reaches the terminal.
    func finishDraft() {
        guard document.draft != nil else { endContext(); return }
        var bytes: [UInt8] = []
        synchronize {
            _ = document.commitDraft()
            if let edit = document.takeOwed() { bytes = edit.bytes }
            document.clear()
        }
        hasHeldCommit = false
        onDraft?(nil)
        send(bytes)
    }
    /// Discards a draft. Returns whether there was one, so Escape can stop there.
    @discardableResult func cancelDraftOrContext() -> Bool {
        guard document.draft != nil else { endContext(); return false }
        synchronize { document.clear() }
        hasHeldCommit = false
        onDraft?(nil)
        return true
    }

    func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        guard !paused, inputAllowed else { return }
        let starting = document.draft == nil
        if starting, document.text.contains(where: \.isNewline) {
            endContext()
        }
        document.setDraft(markedText, selectedRange: selectedRange)
        if starting { deliverOwed() }
        hasHeldCommit = false
        onDraft?(document.draft)
    }
    func unmarkText() {
        guard !paused, inputAllowed, document.draft != nil else { return }
        if modifierArmed() {
            deliverOwed()
            var draft: String?
            synchronize { draft = document.takeDraft() }
            hasHeldCommit = false
            onDraft?(nil)
            if let draft { send(Array(draft.replacingOccurrences(of: "\n", with: "\r").utf8)) }
            return
        }
        commitCurrentDraft(replacingWith: nil)
    }
    var markedTextRange: UITextRange? { document.marked.map(TerminalTextRange.init) }
    var markedTextStyle: [NSAttributedString.Key: Any]? {
        get { nil }
        set {}
    }
    var selectedTextRange: UITextRange? {
        get { TerminalTextRange(document.selection) }
        set { if !paused, let range = newValue as? TerminalTextRange { document.select(range.range) } }
    }
    func text(in range: UITextRange) -> String? {
        (range as? TerminalTextRange).flatMap { document.text(in: $0.range) }
    }
    func replace(_ range: UITextRange, withText text: String) {
        guard !paused, inputAllowed, let range = range as? TerminalTextRange else { return }
        let marked = document.marked
        let clearsOutsideMarked = marked.map { marked in
            document.isValid(range.range) && !(range.range.location >= marked.location && NSMaxRange(range.range) <= NSMaxRange(marked))
        } ?? false
        let coversMark = marked.map { marked in
            range.range.location <= marked.location && NSMaxRange(range.range) >= NSMaxRange(marked)
        } ?? false
        let replacement: TerminalKeyboardDocument.Replacement
        if clearsOutsideMarked {
            var result: TerminalKeyboardDocument.Replacement = .none
            synchronize { result = document.replace(range.range, with: text) }
            replacement = result
        } else {
            replacement = document.replace(range.range, with: text)
        }
        switch replacement {
        case .draft:
            hasHeldCommit = false
            onDraft?(document.draft)
        case .typed:
            clearHeldCommitIfNeeded()
            if modifierArmed() { endContext() } else { typedChanged() }
        case .committed(let value):
            let armed = modifierArmed()
            deliverOwed()
            let endedLine = document.endsLine
            if endedLine || armed || document.typedLength > TerminalKeyboardDocument.capacity {
                endContext()
            }
            if coversMark, !endedLine, !armed, !value.isEmpty, let onCommitDraft {
                hasHeldCommit = true
                onCommitDraft(value)
            } else {
                hasHeldCommit = false
                onDraft?(nil)
            }
        case .none: break
        }
    }

    var beginningOfDocument: UITextPosition { TerminalTextPosition(0) }
    var endOfDocument: UITextPosition { TerminalTextPosition(document.length) }
    private func clamped(_ offset: Int) -> Int { min(document.length, max(0, offset)) }
    func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
        guard let from = fromPosition as? TerminalTextPosition, let to = toPosition as? TerminalTextPosition else { return nil }
        let lower = clamped(min(from.offset, to.offset)), upper = clamped(max(from.offset, to.offset))
        return TerminalTextRange(NSRange(location: lower, length: upper - lower))
    }
    func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        guard let pos = position as? TerminalTextPosition else { return nil }
        let (target, overflow) = pos.offset.addingReportingOverflow(offset)
        guard !overflow, (0...document.length).contains(target) else { return nil }
        return TerminalTextPosition(target)
    }
    func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int) -> UITextPosition? {
        guard let pos = position as? TerminalTextPosition else { return nil }
        let target: Int
        let overflow: Bool
        switch direction {
        case .right, .down:
            (target, overflow) = pos.offset.addingReportingOverflow(offset)
        case .left, .up:
            (target, overflow) = pos.offset.subtractingReportingOverflow(offset)
        @unknown default:
            return nil
        }
        guard !overflow, (0...document.length).contains(target) else { return nil }
        return TerminalTextPosition(target)
    }
    func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        guard let lhs = position as? TerminalTextPosition, let rhs = other as? TerminalTextPosition else { return .orderedSame }
        return lhs.offset < rhs.offset ? .orderedAscending : lhs.offset > rhs.offset ? .orderedDescending : .orderedSame
    }
    func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
        guard let lhs = from as? TerminalTextPosition, let rhs = toPosition as? TerminalTextPosition else { return 0 }
        return rhs.offset - lhs.offset
    }
    func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
        guard range is TerminalTextRange else { return nil }
        switch direction {
        case .left, .up: return range.start
        case .right, .down: return range.end
        @unknown default: return nil
        }
    }
    func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
        guard let pos = position as? TerminalTextPosition, (0...document.length).contains(pos.offset) else { return nil }
        switch direction {
        case .left, .up:
            return TerminalTextRange(NSRange(location: 0, length: pos.offset))
        case .right, .down:
            return TerminalTextRange(NSRange(location: pos.offset, length: document.length - pos.offset))
        @unknown default:
            return nil
        }
    }
    func baseWritingDirection(for position: UITextPosition, in direction: UITextStorageDirection) -> NSWritingDirection { .natural }
    func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}
    func firstRect(for range: UITextRange) -> CGRect { bounds }
    func caretRect(for position: UITextPosition) -> CGRect { bounds }
    func selectionRects(for range: UITextRange) -> [UITextSelectionRect] { [] }
    func closestPosition(to point: CGPoint) -> UITextPosition? { TerminalTextPosition(document.selection.location) }
    func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? { range.end }
    func characterRange(at point: CGPoint) -> UITextRange? { TerminalTextRange(document.selection) }

    // Without its own placeholder, UIKit stands in for a dictation result with spaces it inserts and removes later, and the terminal would receive both.
    @objc var insertDictationResultPlaceholder: Any { NSObject() }
    @objc(frameForDictationResultPlaceholder:) func frame(forDictationResultPlaceholder placeholder: Any) -> CGRect { bounds }
    @objc(removeDictationResultPlaceholder:willInsertResult:) func removeDictationResultPlaceholder(_ placeholder: Any, willInsertResult: Bool) {}

    override func paste(_ sender: Any?) {
        guard !paused, inputAllowed, !PhotoInput.pasteImage(onPhotos), let text = UIPasteboard.general.string else { return }
        cancelDraftOrContext()
        onPaste?(text)
    }
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(forwardKey(_:)) { return !paused && inputAllowed && document.marked == nil }
        if action == #selector(paste(_:)) { return !paused && inputAllowed }
        return false
    }
    private static let cachedKeyCommands: [UIKeyCommand] = {
        let inputs = [UIKeyCommand.inputEscape, "\t", UIKeyCommand.inputLeftArrow, UIKeyCommand.inputUpArrow,
                      UIKeyCommand.inputDownArrow, UIKeyCommand.inputRightArrow, UIKeyCommand.inputHome,
                      UIKeyCommand.inputEnd, UIKeyCommand.inputPageUp, UIKeyCommand.inputPageDown]
        var commands = inputs.flatMap { input in
            [UIKeyModifierFlags(), .shift, .control, .alternate, [.control, .alternate]].map { (input, $0) }
        }
        commands += "abcdefghijklmnopqrstuvwxyz @[\\]^_?".flatMap { character in
            [UIKeyModifierFlags.control, [.control, .alternate]].map { (String(character), $0) }
        }
        commands += (32...126).map { (String(UnicodeScalar($0)!), UIKeyModifierFlags.alternate) }
        return commands.map { input, modifiers in
            let command = UIKeyCommand(input: input, modifierFlags: modifiers, action: #selector(forwardKey(_:)))
            command.wantsPriorityOverSystemBehavior = true
            return command
        }
    }()
    override var keyCommands: [UIKeyCommand]? {
        guard !paused, inputAllowed, document.marked == nil else { return super.keyCommands }
        return Self.cachedKeyCommands
    }
    @objc func forwardKey(_ command: UIKeyCommand) {
        guard !paused, inputAllowed, document.marked == nil, let input = command.input else { return }
        let key: TerminalInputKey
        switch input {
        case UIKeyCommand.inputEscape: key = .escape
        case "\t": key = command.modifierFlags.contains(.shift) ? .backtab : .tab
        case UIKeyCommand.inputLeftArrow: key = .left
        case UIKeyCommand.inputUpArrow: key = .up
        case UIKeyCommand.inputDownArrow: key = .down
        case UIKeyCommand.inputRightArrow: key = .right
        case UIKeyCommand.inputHome: key = .home
        case UIKeyCommand.inputEnd: key = .end
        case UIKeyCommand.inputPageUp: key = .pageUp
        case UIKeyCommand.inputPageDown: key = .pageDown
        default: key = .text(input)
        }
        endContext()
        onKey?(key, .init(control: command.modifierFlags.contains(.control), alt: command.modifierFlags.contains(.alternate)))
    }
}
