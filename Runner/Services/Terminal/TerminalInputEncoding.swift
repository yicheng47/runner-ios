import Foundation

enum TerminalInputKey: Equatable {
    case escape, tab, backtab, left, up, down, right, home, end, pageUp, pageDown, enter, backspace
    case text(String)
}

enum TerminalKeyLayer: CaseIterable {
    case main, first

    mutating func advance() { self = self == .main ? .first : .main }

    func keys(shell: Bool) -> [TerminalInputKey] {
        switch self {
        case .main: []
        case .first: (shell ? [.text("\u{12}"), .text("~")] : [.text("/"), .text("@")]) + [.backtab, .left, .up, .down, .right]
        }
    }
}

struct TerminalInputModes: Equatable {
    private enum MouseFormat: Int { case legacy = 0, utf8 = 1005, sgr = 1006, urxvt = 1015, pixels = 1016 }
    private(set) var applicationCursor = false
    private(set) var bracketedPaste = false
    private(set) var altScreen = false
    private(set) var alternateScroll = true
    private(set) var mouseTrackingMode: Int?
    var mouseReporting: Bool { mouseTrackingMode != nil }
    private var mouseFormat = MouseFormat.legacy
    private var pressOnly: Bool { mouseTrackingMode == 9 }

    private var revision: UInt64 = 0

    func scrollRoute(canInput: Bool) -> TerminalScrollRoute {
        guard canInput else { return .history }
        if mouseReporting { return .wheel }
        return altScreen && alternateScroll ? .arrows : .history
    }

    mutating func set(_ mode: Int, enabled: Bool) {
        // A mode can change and change back within one chunk of terminal output.
        let previous = self
        defer { if self != previous { revision &+= 1 } }
        switch mode {
        case 1: applicationCursor = enabled
        case 47, 1047, 1049: altScreen = enabled
        case 1007: alternateScroll = enabled
        case 2004: bracketedPaste = enabled
        case 9, 1000, 1002, 1003:
            if enabled { mouseTrackingMode = mode }
            else if mouseTrackingMode == mode { mouseTrackingMode = nil }
        default:
            if let format = MouseFormat(rawValue: mode), format != .legacy {
                if enabled { mouseFormat = format }
                else if mouseFormat == format { mouseFormat = .legacy }
            }
        }
    }

    mutating func resetPrivateMode(_ mode: Int) -> Bool {
        if Self.isMouseTrackingMode(mode), let active = mouseTrackingMode, active != mode { return false }
        set(mode, enabled: false)
        return true
    }

    private static func isMouseTrackingMode(_ mode: Int) -> Bool {
        mode == 9 || mode == 1000 || mode == 1002 || mode == 1003
    }

    func encode(_ key: TerminalInputKey) -> [UInt8] {
        let final: UInt8
        switch key {
        case .text(let text): return Array(text.replacingOccurrences(of: "\n", with: "\r").utf8)
        case .enter: return [13]
        case .backspace: return [127]
        case .pageUp: return [27, 91, 53, 126]
        case .pageDown: return [27, 91, 54, 126]
        case .home: final = 72
        case .end: final = 70
        case .escape: return [27]
        case .tab: return [9]
        case .backtab: return [27, 91, 90]
        case .left: final = 68
        case .up: final = 65
        case .down: final = 66
        case .right: final = 67
        }
        return [27, applicationCursor ? 79 : 91, final]
    }

    func paste(_ text: String) -> [UInt8] {
        let bytes = Array(text.utf8)
        return bracketedPaste ? [27, 91, 50, 48, 48, 126] + bytes + [27, 91, 50, 48, 49, 126] : bytes
    }

    func wheel(lines: Int, column: Int, row: Int, pixelX: Int, pixelY: Int) -> [UInt8] {
        guard mouseReporting, lines != 0 else { return [] }
        let report = mouseReport(button: lines > 0 ? 64 : 65, release: false, column: column, row: row, pixelX: pixelX, pixelY: pixelY)
        return Array(repeating: report, count: abs(lines)).flatMap { $0 }
    }

    func alternateScroll(lines: Int) -> [UInt8] {
        guard !mouseReporting, altScreen, alternateScroll, lines != 0 else { return [] }
        let arrow = encode(lines > 0 ? .up : .down)
        return Array(repeating: arrow, count: abs(lines)).flatMap { $0 }
    }

    /// A left-button press and release; X10 mode reports the press alone.
    func click(column: Int, row: Int, pixelX: Int, pixelY: Int) -> [UInt8] {
        guard mouseReporting else { return [] }
        let press = mouseReport(button: 0, release: false, column: column, row: row, pixelX: pixelX, pixelY: pixelY)
        return pressOnly ? press : press + mouseReport(button: 0, release: true, column: column, row: row, pixelX: pixelX, pixelY: pixelY)
    }

    private func mouseReport(button: Int, release: Bool, column: Int, row: Int, pixelX: Int, pixelY: Int) -> [UInt8] {
        // Only SGR names the released button; the older formats report a release as button 3.
        let code = release ? 3 : button
        switch mouseFormat {
        case .sgr:
            return Array("\u{1B}[<\(button);\(column + 1);\(row + 1)\(release ? "m" : "M")".utf8)
        case .pixels:
            return Array("\u{1B}[<\(button);\(pixelX + 1);\(pixelY + 1)\(release ? "m" : "M")".utf8)
        case .urxvt:
            return Array("\u{1B}[\(code + 32);\(column + 1);\(row + 1)M".utf8)
        case .utf8:
            return [27, 91, 77] + [code + 32, column + 33, row + 33].flatMap { Array(String(UnicodeScalar($0)!).utf8) }
        case .legacy:
            return [27, 91, 77, UInt8(code + 32), UInt8(min(255, column + 33)), UInt8(min(255, row + 33))]
        }
    }
}

/// The draft's text lives on `TerminalSession`, so it outlasts these states.
struct TerminalInputState: Equatable {
    enum End: Equatable { case add, live, keyboard }
    private(set) var drafting = false
    private(set) var draftFocused = false
    private(set) var keyboardVisible = false
    /// This open of the session has settled its keyboard, so a reconnect doesn't bring back one the person hid.
    private(set) var opened = false
    /// Resume discards a split tab's stale keyboard state from before the stopped card.
    private(set) var resumed = false
    var typing: Bool { drafting ? draftFocused : keyboardVisible }

    /// Only switching panes carries an open keyboard; a newly opened session follows `defaultOpen`.
    static func opensKeyboard(carried: Bool?, defaultOpen: Bool = false) -> Bool { carried ?? defaultOpen }
    func opensKeyboard(carried: Bool?, defaultOpen: Bool = false) -> Bool {
        Self.opensKeyboard(carried: resumed ? nil : carried, defaultOpen: defaultOpen)
    }

    var leading: End? { drafting ? nil : .add }
    var trailing: End { drafting ? .live : .keyboard }

    mutating func openDraft() {
        drafting = true
        draftFocused = true
        keyboardVisible = false
    }
    mutating func typeLive() {
        drafting = false
        draftFocused = false
        keyboardVisible = true
    }
    mutating func draftSent() {
        drafting = false
        draftFocused = false
        keyboardVisible = false
    }
    mutating func toggleKeyboard() { keyboardVisible.toggle() }
    mutating func focusChanged(_ focused: Bool) { if !drafting { keyboardVisible = focused } }
    mutating func draftFocusChanged(_ focused: Bool) { if drafting { draftFocused = focused } }
    struct Gate: Equatable {
        var stopped: Bool
        var ready: Bool
    }
    /// A chat's stopped and ready edges can land in the same update, and resuming must be settled before readiness reads it.
    mutating func gateChanged(
        from old: Gate,
        to new: Gate,
        carried: Bool?,
        keyboardOnOpen: Bool = false
    ) {
        if old.stopped != new.stopped {
            if new.stopped { sessionStopped() } else { chatResumed() }
        }
        if new.ready {
            sessionCanInput(carried: carried, keyboardOnOpen: keyboardOnOpen)
        }
    }
    mutating func sessionCanInput(
        carried: Bool?,
        keyboardOnOpen: Bool = false
    ) {
        guard !opened else { return }
        opened = true
        let shouldOpenKeyboard = opensKeyboard(carried: carried, defaultOpen: keyboardOnOpen)
        resumed = false
        if !drafting, shouldOpenKeyboard { keyboardVisible = true }
    }
    mutating func sessionStopped() { inputLost(); opened = false }
    mutating func chatResumed() { opened = false; resumed = true }
    mutating func inputLost() {
        drafting = false
        draftFocused = false
        keyboardVisible = false
    }
    mutating func reset() { inputLost(); opened = false; resumed = false }
}

struct TerminalInputModifiers: Equatable {
    var control = false
    var alt = false

    func apply(to bytes: [UInt8]) -> [UInt8] {
        guard !bytes.isEmpty else { return [] }
        var result = bytes
        if control {
            if bytes.count == 3, bytes[0] == 27, [79, 91].contains(bytes[1]), (65...72).contains(bytes[2]) {
                result = [27, 91, 49, 59, 53, bytes[2]]
            } else if bytes == [27, 91, 90] {
                result = [27, 91, 49, 59, 54, 90]
            } else if bytes.count == 4, bytes.starts(with: [27, 91]), bytes[3] == 126 {
                result = [27, 91, bytes[2], 59, 53, 126]
            } else if let byte = bytes.first, byte != 27 {
                let translated: UInt8
                switch byte {
                case 32, 64: translated = 0
                case 63, 127: translated = 127
                case 47: translated = 31
                case 65...126: translated = byte & 0x1f
                default: translated = byte
                }
                result = [translated] + bytes.dropFirst()
            }
        }
        return (alt ? [27] : []) + result
    }

    mutating func consume(_ bytes: [UInt8]) -> [UInt8] {
        guard !bytes.isEmpty else { return [] }
        let result = apply(to: bytes)
        self = Self()
        return result
    }
}

/// What the software keyboard's text system reads and edits. It holds a placeholder, the text typed since the keyboard's context last ended, and any input-method draft, in UTF-16 offsets as UIKit addresses them.
///
/// UIKit stops a held Backspace once the caret reaches the document's start, so the placeholder keeps it off the start. Typed text stays because dictation revises what it already inserted; the terminal is sent the difference. A line break from a revision waits for the keyboard's own insert, since it would run the line.
struct TerminalKeyboardDocument: Equatable {
    static let placeholder = " "
    static let capacity = 4096
    private static let typedStart = 1

    struct Edit: Equatable {
        var deletes: Int
        var text: String
        var bytes: [UInt8] { Array(repeating: 127, count: deletes) + Array(text.replacingOccurrences(of: "\n", with: "\r").utf8) }
    }
    enum Deletion: Equatable { case terminal, typed, draft, none }
    enum Replacement: Equatable { case draft, typed, committed(String), none }

    private(set) var text = placeholder
    private(set) var selection = NSRange(location: typedStart, length: 0)
    private(set) var marked: NSRange?
    private(set) var endsLine = false
    private var held = ""
    private var keptPlaceholder = false
    private var typedSpace = false

    var length: Int { (text as NSString).length }
    var draft: String? { marked.map { (text as NSString).substring(with: $0) } }
    var isIdle: Bool { marked == nil && length == Self.typedStart && held.isEmpty }
    var typedLength: Int { (marked?.location ?? length) - Self.typedStart }

    private var typed: String {
        let unmarked = marked.map { (text as NSString).replacingCharacters(in: $0, with: "") } ?? text
        return (unmarked as NSString).substring(from: Self.typedStart)
    }
    private var sendable: Substring { endsLine ? Substring(typed) : typed.prefix { !$0.isNewline } }

    var owed: Edit? {
        let target = sendable
        let same = zip(held, target).prefix { $0 == $1 }.count
        let edit = Edit(deletes: held.count - same, text: String(target.dropFirst(same)))
        return edit.deletes == 0 && edit.text.isEmpty ? nil : edit
    }
    mutating func takeOwed() -> Edit? {
        guard let edit = owed else { return nil }
        held = String(sendable)
        return edit
    }

    func isValid(_ range: NSRange) -> Bool {
        range.location >= 0 && range.length >= 0 && NSMaxRange(range) <= length
    }
    func text(in range: NSRange) -> String? {
        isValid(range) ? (text as NSString).substring(with: range) : nil
    }

    mutating func type(_ value: String) {
        var value = value
        // A keyboard that deleted a selection over the placeholder types it back, as Korean does while reassembling a syllable.
        if keptPlaceholder, value.hasPrefix(Self.placeholder) { value.removeFirst() }
        keptPlaceholder = false
        edit(selection, with: value)
        typedSpace = value == " "
        if value.contains(where: \.isNewline) { endsLine = true }
    }

    mutating func setDraft(_ value: String?, selectedRange: NSRange) {
        keptPlaceholder = false
        typedSpace = false
        var target = marked ?? selection
        if target.location < Self.typedStart {
            target = NSRange(location: Self.typedStart, length: max(0, NSMaxRange(target) - Self.typedStart))
        }
        let value = value ?? ""
        text = (text as NSString).replacingCharacters(in: target, with: value)
        let count = (value as NSString).length
        marked = count == 0 ? nil : NSRange(location: target.location, length: count)
        let caret = selectedRange.location == NSNotFound ? count : min(max(0, selectedRange.location), count)
        selection = NSRange(location: target.location + caret, length: min(max(0, selectedRange.length), count - caret))
    }

    mutating func commitDraft(replacingWith value: String? = nil) -> String? {
        guard let marked else { return nil }
        keptPlaceholder = false
        typedSpace = false
        let replacement = value ?? (text as NSString).substring(with: marked)
        text = (text as NSString).replacingCharacters(in: marked, with: replacement)
        let count = (replacement as NSString).length
        self.marked = nil
        selection = NSRange(location: marked.location + count, length: 0)
        if replacement.contains(where: \.isNewline) { endsLine = true }
        return replacement
    }

    mutating func takeDraft() -> String? {
        guard let draft else { return nil }
        clear()
        return draft
    }

    mutating func deleteBackward() -> Deletion {
        if let marked {
            var target = selection
            if target.length == 0 {
                guard target.location > marked.location else { return .none }
                target = (text as NSString).rangeOfComposedCharacterSequence(at: target.location - 1)
            }
            guard contains(marked, target) else { return .none }
            text = (text as NSString).replacingCharacters(in: target, with: "")
            selection = NSRange(location: target.location, length: 0)
            let remaining = marked.length - target.length
            self.marked = remaining == 0 ? nil : NSRange(location: marked.location, length: remaining)
            return .draft
        }
        var target = selection
        if target.length == 0, target.location > Self.typedStart {
            target = (text as NSString).rangeOfComposedCharacterSequence(at: target.location - 1)
        }
        // The keyboard also selects the placeholder alone before a Backspace on a fresh context.
        guard NSMaxRange(target) > Self.typedStart else {
            keptPlaceholder = false
            typedSpace = false
            selection = NSRange(location: Self.typedStart, length: 0)
            return .terminal
        }
        keptPlaceholder = target.location < Self.typedStart
        typedSpace = false
        edit(target, with: "")
        return .typed
    }

    mutating func replace(_ range: NSRange, with value: String) -> Replacement {
        keptPlaceholder = false
        // No trait turns off the keyboard's double-space shortcut: it replaces the space just typed with "." and then inserts another.
        let shortcut = typedSpace && value == "." && text(in: range) == " "
        typedSpace = false
        guard !shortcut else { return .typed }
        guard isValid(range) else { return .none }
        guard let marked else {
            edit(range, with: value)
            return .typed
        }
        guard contains(marked, range) else {
            text = (text as NSString).replacingCharacters(in: marked, with: "")
            self.marked = nil
            let mappedStart = removingMarkedOffset(range.location, marked: marked)
            let mappedEnd = removingMarkedOffset(NSMaxRange(range), marked: marked)
            edit(NSRange(location: mappedStart, length: mappedEnd - mappedStart), with: value)
            if value.contains(where: \.isNewline) { endsLine = true }
            return .committed(value)
        }
        text = (text as NSString).replacingCharacters(in: range, with: value)
        let count = (value as NSString).length, remaining = marked.length - range.length + count
        self.marked = remaining == 0 ? nil : NSRange(location: marked.location, length: remaining)
        selection = NSRange(location: range.location + count, length: 0)
        return .draft
    }

    mutating func select(_ range: NSRange) {
        guard isValid(range) else { return }
        if let marked {
            guard contains(marked, range) else { return }
        } else if range.location < Self.typedStart, range.length == 0 { return }
        selection = range
    }

    mutating func clear() { self = Self() }

    private func contains(_ outer: NSRange, _ inner: NSRange) -> Bool {
        inner.location >= outer.location && NSMaxRange(inner) <= NSMaxRange(outer)
    }
    private func removingMarkedOffset(_ offset: Int, marked: NSRange) -> Int {
        if offset <= marked.location { return offset }
        if offset <= NSMaxRange(marked) { return marked.location }
        return offset - marked.length
    }
    private mutating func edit(_ range: NSRange, with value: String) {
        let start = max(range.location, Self.typedStart), end = max(NSMaxRange(range), start)
        text = (text as NSString).replacingCharacters(in: NSRange(location: start, length: end - start), with: value)
        selection = NSRange(location: start + (value as NSString).length, length: 0)
    }
}
