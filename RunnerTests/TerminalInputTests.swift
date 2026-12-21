import Observation
import SwiftUI
import Testing
import UIKit
@testable import Runner

@MainActor struct TerminalInputTests {
    @Test func everyCapsuleKeyHasTerminalBytes() {
        var modes = TerminalInputModes()
        let fixed: [(TerminalInputKey, [UInt8])] = [
            (.escape, [27]), (.tab, [9]), (.backtab, [27, 91, 90]), (.enter, [13]), (.backspace, [127]),
            (.text("/"), [47]), (.text("@"), [64]), (.text("|"), [124]), (.text("~"), [126]),
            (.text("\u{3}"), [3]), (.text("\u{4}"), [4]), (.text("\u{12}"), [18]),
            (.pageUp, [27, 91, 53, 126]), (.pageDown, [27, 91, 54, 126]), (.text("你好"), Array("你好".utf8))
        ]
        let navigation: [(TerminalInputKey, UInt8)] = [(.left, 68), (.up, 65), (.down, 66), (.right, 67), (.home, 72), (.end, 70)]
        for application in [false, true] {
            modes.set(1, enabled: application)
            for (key, expected) in fixed { #expect(modes.encode(key) == expected) }
            for (key, final) in navigation { #expect(modes.encode(key) == [27, application ? 79 : 91, final]) }
        }
    }

    @Test func stickyModifiersApplyToTypedAndTappedKeysOnce() {
        let modes = TerminalInputModes()
        for (text, expected) in [("c", UInt8(3)), ("D", 4), ("r", 18), (" ", 0), ("@", 0), ("[", 27), ("\\", 28), ("]", 29), ("^", 30), ("_", 31), ("?", 127), ("|", 28), ("~", 30), ("/", 31)] {
            var modifiers = TerminalInputModifiers(control: true)
            #expect(modifiers.consume(modes.encode(.text(text))) == [expected])
            #expect(modifiers == TerminalInputModifiers())
            #expect(modifiers.consume([99]) == [99])
        }
        var modifiers = TerminalInputModifiers(control: true, alt: true)
        #expect(modifiers.consume(modes.encode(.text("c"))) == [27, 3])
        modifiers.alt = true
        #expect(modifiers.consume(modes.encode(.tab)) == [27, 9])
        #expect(!modifiers.alt)
        modifiers.control = true
        #expect(modifiers.consume(modes.encode(.up)) == Array("\u{1B}[1;5A".utf8))
        modifiers.alt = true
        #expect(modifiers.consume(modes.encode(.text("你好"))) == [27] + Array("你好".utf8))
        modifiers.control = true
        #expect(modifiers.consume(Array("cmd".utf8)) == [3, 109, 100])
        modifiers.control = true
        #expect(modifiers.consume([]).isEmpty)
        #expect(modifiers.control)
    }

    @Test func modifiersCoverTappedNavigationInBothCursorModes() {
        var modes = TerminalInputModes()
        let keys: [(TerminalInputKey, [UInt8])] = [
            (.left, [27, 91, 49, 59, 53, 68]), (.up, [27, 91, 49, 59, 53, 65]),
            (.down, [27, 91, 49, 59, 53, 66]), (.right, [27, 91, 49, 59, 53, 67]),
            (.home, [27, 91, 49, 59, 53, 72]), (.end, [27, 91, 49, 59, 53, 70]),
            (.pageUp, [27, 91, 53, 59, 53, 126]), (.pageDown, [27, 91, 54, 59, 53, 126]),
            (.backtab, [27, 91, 49, 59, 54, 90]), (.tab, [9]), (.escape, [27])
        ]
        for application in [false, true] {
            modes.set(1, enabled: application)
            for (key, control) in keys {
                #expect(TerminalInputModifiers(control: true).apply(to: modes.encode(key)) == control)
                #expect(TerminalInputModifiers(alt: true).apply(to: modes.encode(key)) == [27] + modes.encode(key))
            }
        }
    }

    private func responder() -> (TerminalKeyboardResponder, () -> [UInt8]) {
        let view = TerminalKeyboardResponder()
        view.inputAllowed = true
        var bytes: [UInt8] = []
        view.onInput = { bytes += $0 }
        return (view, { defer { bytes = [] }; return bytes })
    }
    private func settle() async throws { try await Task.sleep(for: .milliseconds(20)) }

    @Test func documentKeepsTheCaretOffItsStartSoAHeldBackspaceRepeats() {
        let (view, sent) = responder()
        #expect(view.hasText)
        #expect(view.document.text == TerminalKeyboardDocument.placeholder)
        #expect(view.compare(view.selectedTextRange!.start, to: view.beginningOfDocument) == .orderedDescending)
        for _ in 0..<4 { view.deleteBackward() }
        #expect(sent() == [127, 127, 127, 127])
        #expect(view.document.isIdle)
        #expect(view.compare(view.selectedTextRange!.start, to: view.beginningOfDocument) == .orderedDescending)
    }

    @Test func aBackspaceOverTheSelectedPlaceholderStillReachesTheTerminal() {
        let (view, sent) = responder()
        view.selectedTextRange = TerminalTextRange(NSRange(location: 0, length: 1))
        view.deleteBackward()
        #expect(sent() == [127])
        #expect(view.document.selection == NSRange(location: 1, length: 0))
    }

    @Test func typedTextGoesAtOnceAndBackspaceErasesItThenTheTerminalsLine() async throws {
        let (view, sent) = responder()
        view.insertText("pwd")
        #expect(sent() == Array("pwd".utf8))
        view.deleteBackward()
        try await settle()
        #expect(sent() == [127])
        view.deleteBackward(); view.deleteBackward()
        try await settle()
        #expect(sent() == [127, 127])
        view.deleteBackward()
        #expect(sent() == [127])
        view.insertText("\n")
        #expect(sent() == [13])
        #expect(view.document.isIdle)
    }

    @Test func dictationRevisionSendsOnlyTheDifference() async throws {
        let (view, sent) = responder()
        view.insertText("hello")
        #expect(sent() == Array("hello".utf8))
        view.replace(TerminalTextRange(NSRange(location: 1, length: 5)), withText: "hello there")
        #expect(sent() == Array(" there".utf8))
        view.replace(TerminalTextRange(NSRange(location: 7, length: 5)), withText: "world")
        try await settle()
        #expect(sent() == Array(repeating: 127, count: 5) + Array("world".utf8))
        #expect(view.document.text == " hello world")
    }

    @Test func dictationErasingAndRetypingInOneTurnLeavesTheTerminalAlone() async throws {
        let (view, sent) = responder()
        view.insertText("hello world")
        _ = sent()
        view.replace(TerminalTextRange(NSRange(location: 1, length: 11)), withText: "")
        view.insertText("hello world")
        try await settle()
        #expect(sent().isEmpty)
    }

    @Test func aDictatedLineBreakWaitsForTheKeyboardsOwnInsert() async throws {
        let (view, sent) = responder()
        view.insertText("echo one")
        _ = sent()
        view.replace(TerminalTextRange(NSRange(location: 1, length: 8)), withText: "echo one\necho")
        try await settle()
        #expect(sent().isEmpty)
        view.replace(TerminalTextRange(NSRange(location: 1, length: 13)), withText: "")
        view.insertText("echo one\necho two\n")
        #expect(sent() == Array("\recho two\r".utf8))
        #expect(view.document.isIdle)
    }

    @Test func draftStaysLocalUntilCommittedAndTravelsToTheRenderer() {
        let (view, sent) = responder()
        var drawn: [String?] = []
        view.onDraft = { drawn.append($0) }
        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
        view.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0))
        #expect(sent().isEmpty)
        #expect(view.markedTextRange != nil)
        view.deleteBackward()
        #expect(view.document.draft == "niha")
        #expect(sent().isEmpty)
        view.insertText("你好")
        #expect(sent() == Array("你好".utf8))
        #expect(view.markedTextRange == nil)
        view.setMarkedText("ma", selectedRange: NSRange(location: 2, length: 0))
        view.unmarkText()
        #expect(sent() == Array("ma".utf8))
        #expect(drawn == ["ni", "nihao", "niha", nil, "ma", nil])
    }

    @Test func aDraftDeletedToNothingSendsNothing() {
        let (view, sent) = responder()
        view.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0))
        view.deleteBackward()
        #expect(view.document.isIdle)
        #expect(sent().isEmpty)
        view.deleteBackward()
        #expect(sent() == [127])
    }

    @Test func appKeysSettleTheDraftAndEndTheKeyboardsContext() {
        let (view, sent) = responder()
        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
        #expect(view.cancelDraftOrContext())
        #expect(sent().isEmpty)
        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
        view.finishDraft()
        #expect(sent() == Array("ni".utf8))
        view.insertText("ab"); _ = sent()
        #expect(!view.cancelDraftOrContext())
        #expect(view.document.isIdle)
        view.insertText("c")
        #expect(sent() == Array("c".utf8))
    }

    @Test func anArmedModifierTurnsTextIntoAKeyWithNothingToRevise() {
        let (view, sent) = responder()
        view.modifierArmed = { true }
        view.insertText("c")
        #expect(sent() == Array("c".utf8))
        #expect(view.document.isIdle)
    }

    @Test func longTypedTextEndsTheContextSoTheDocumentStaysSmall() {
        let (view, sent) = responder()
        view.insertText(String(repeating: "a", count: TerminalKeyboardDocument.capacity + 1))
        #expect(sent().count == TerminalKeyboardDocument.capacity + 1)
        #expect(view.document.isIdle)
    }

    @Test func nothingIsSentOnceInputIsNotAllowedAndADraftEnds() {
        let (view, sent) = responder()
        var drawn: [String?] = []
        view.onDraft = { drawn.append($0) }
        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
        view.inputAllowed = false
        #expect(drawn == ["ni", nil])
        view.deleteBackward(); view.insertText("ignored")
        #expect(sent().isEmpty)
        #expect(view.document.isIdle)
    }

    @Test func anotherEditorTakingFocusDoesNotReactivateTheProxyOnUpdateAndUIKitCanHandItBack() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let controller = UIViewController()
        window.rootViewController = controller
        let proxy = TerminalKeyboardResponder(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        let editor = UITextField(frame: CGRect(x: 20, y: 30, width: 200, height: 44))
        var focused = true
        proxy.inputAllowed = true; proxy.wantsFocus = focused
        proxy.onFocusLost = { focused = false }
        proxy.onFocusGained = { focused = true }
        controller.view.addSubview(proxy); controller.view.addSubview(editor)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        #expect(proxy.becomeFirstResponder())
        #expect(editor.becomeFirstResponder())
        #expect(!focused && !proxy.wantsFocus)
        proxy.wantsFocus = focused
        proxy.reconcileFocus()
        try await settle()
        #expect(editor.isFirstResponder)
        #expect(!proxy.isFirstResponder)
        #expect(proxy.becomeFirstResponder())
        #expect(focused && proxy.wantsFocus)
        focused = false; proxy.wantsFocus = false; proxy.reconcileFocus()
        try await settle()
        #expect(!proxy.isFirstResponder)
        focused = true; proxy.wantsFocus = focused; proxy.reconcileFocus()
        try await settle()
        #expect(proxy.isFirstResponder)
    }

    @Test func aDeniedInputLeavesTheIntentWhileAPausedConnectionComesBack() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIViewController()
        let proxy = TerminalKeyboardResponder(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        var lost = 0
        proxy.onFocusLost = { lost += 1 }
        proxy.inputAllowed = true; proxy.wantsFocus = true
        window.rootViewController!.view.addSubview(proxy)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await settle()
        #expect(proxy.isFirstResponder)
        proxy.inputAllowed = false; proxy.reconcileFocus()
        try await settle()
        #expect(!proxy.isFirstResponder)
        #expect(lost == 0)
        proxy.inputAllowed = true; proxy.reconcileFocus()
        try await settle()
        #expect(proxy.isFirstResponder)
    }

    @Test func theDoubleSpaceShortcutKeepsBothSpacesButARevisionStillApplies() async throws {
        let (view, sent) = responder()
        view.insertText("a"); view.insertText(" "); _ = sent()
        view.replace(TerminalTextRange(NSRange(location: 2, length: 1)), withText: ".")
        view.insertText(" ")
        try await settle()
        #expect(sent() == [32])
        #expect(view.document.text == " a  ")
        view.endContext()
        view.insertText("hello "); _ = sent()
        view.replace(TerminalTextRange(NSRange(location: 6, length: 1)), withText: ".")
        try await settle()
        #expect(sent() == [127] + Array(".".utf8), "Dictation revising a space it inserted is not the shortcut")
        #expect(view.document.text == " hello.")
    }

    @Test func draftEditorKeepsBytesAndCorrectsOnlyAnAgentsProse() {
        let shell = TerminalComposeTextView()
        let agent = TerminalComposeTextView(); agent.prose = true
        for editor in [shell, agent] {
            #expect(editor.smartQuotesType == .no)
            #expect(editor.smartDashesType == .no)
            #expect(editor.smartInsertDeleteType == .no)
        }
        #expect(shell.autocorrectionType == .no && shell.spellCheckingType == .no && shell.autocapitalizationType == UITextAutocapitalizationType.none)
        #expect(agent.autocorrectionType == .yes && agent.spellCheckingType == .yes && agent.autocapitalizationType == .sentences)
    }

    @Test func sessionsTypeLiveByDefaultAndDraftFromThePencil() {
        var input = TerminalInputState()
        #expect(input.leading == .pencil && input.trailing == .keyboard && !input.drafting && !input.keyboardVisible)
        input.toggleKeyboard()
        #expect(input.keyboardVisible && !input.drafting, "The keyboard button opens live typing")
        input.openDraft()
        #expect(input.drafting && input.leading == nil && input.trailing == .live)
        input.focusChanged(false)
        #expect(input.drafting, "Losing editor focus does not leave drafting")
        input.typeLive()
        #expect(!input.drafting && input.keyboardVisible && input.leading == .pencil && input.trailing == .keyboard)
        input.toggleKeyboard()
        #expect(!input.keyboardVisible && input.trailing == .keyboard, "Hiding the keyboard keeps the keyboard pill")
        input.focusChanged(true)
        #expect(input.keyboardVisible, "UIKit handing focus back keeps typing live")
        input.reset()
        #expect(input == TerminalInputState())
    }

    @Test func draftSendDismissesKeyboardAccordingToTypingDefault() {
        var draftDefault = TerminalInputState()
        draftDefault.sessionCanInput(carried: nil, typingDefault: .draft, keyboardOnOpen: true)
        #expect(draftDefault.drafting && draftDefault.draftFocused && !draftDefault.keyboardVisible && draftDefault.typing)
        draftDefault.draftSent(typingDefault: .draft)
        #expect(draftDefault.drafting && !draftDefault.draftFocused && !draftDefault.keyboardVisible && !draftDefault.typing)
        #expect(draftDefault.leading == nil && draftDefault.trailing == .live && draftDefault.opened)
        draftDefault.draftFocusChanged(true)
        #expect(draftDefault.drafting && draftDefault.draftFocused && !draftDefault.keyboardVisible && draftDefault.typing)
        draftDefault.typeLive()
        #expect(!draftDefault.drafting && !draftDefault.draftFocused && draftDefault.keyboardVisible && draftDefault.typing)
        #expect(draftDefault.leading == .pencil && draftDefault.trailing == .keyboard)

        var liveDefault = TerminalInputState()
        liveDefault.sessionCanInput(carried: nil, typingDefault: .live, keyboardOnOpen: false)
        liveDefault.toggleKeyboard()
        liveDefault.openDraft()
        #expect(liveDefault.drafting && liveDefault.draftFocused && !liveDefault.keyboardVisible && liveDefault.typing)
        liveDefault.draftSent(typingDefault: .live)
        #expect(!liveDefault.drafting && !liveDefault.draftFocused && !liveDefault.keyboardVisible && !liveDefault.typing)
        #expect(liveDefault.leading == .pencil && liveDefault.trailing == .keyboard && liveDefault.opened)
        liveDefault.inputLost()
        liveDefault.sessionCanInput(carried: nil, typingDefault: .live, keyboardOnOpen: true)
        #expect(!liveDefault.drafting && !liveDefault.keyboardVisible && !liveDefault.typing, "Reconnect keeps keyboard down after send")
        liveDefault.openDraft()
        liveDefault.typeLive()
        #expect(!liveDefault.drafting && !liveDefault.draftFocused && liveDefault.keyboardVisible && liveDefault.typing)
    }

    @Test func draftSendResignsComposeEditorWithoutProxyReclaimingFocus() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let controller = UIViewController()
        window.rootViewController = controller
        let proxy = TerminalKeyboardResponder(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        let editor = TerminalComposeTextView(frame: CGRect(x: 16, y: 80, width: 320, height: 62))
        editor.autoFocusOnMount = false
        var input = TerminalInputState()
        input.sessionCanInput(carried: nil, typingDefault: .live)

        func syncProxy() {
            proxy.inputAllowed = true
            proxy.wantsFocus = input.keyboardVisible && !input.drafting
            proxy.yielding = input.drafting && input.draftFocused
            proxy.reconcileFocus()
        }

        proxy.onFocusGained = { input.focusChanged(true) }
        proxy.onFocusLost = { input.focusChanged(false) }
        controller.view.addSubview(proxy)
        controller.view.addSubview(editor)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        // Typing == .live: Live keyboard -> Pencil -> Send dismisses editor without proxy reclaiming focus.
        input.toggleKeyboard()
        syncProxy()
        try await settle()
        #expect(proxy.isFirstResponder)

        input.openDraft()
        syncProxy()
        editor.text = "echo hi"
        #expect(editor.becomeFirstResponder())
        #expect(editor.isFirstResponder && !proxy.isFirstResponder)

        editor.text = ""
        input.draftSent(typingDefault: .live)
        editor.resignFirstResponder()
        syncProxy()
        try await settle()
        #expect(!editor.isFirstResponder && !proxy.isFirstResponder)
        #expect(!input.drafting && !input.keyboardVisible && !input.typing)

        // Typing == .draft: Send keeps drafting unfocused with keyboard down, re-tap refocuses, explicit Live takes focus.
        input.openDraft()
        syncProxy()
        editor.text = "next prompt"
        #expect(editor.becomeFirstResponder())
        editor.text = ""
        input.draftSent(typingDefault: .draft)
        editor.resignFirstResponder()
        syncProxy()
        try await settle()
        #expect(input.drafting && !input.draftFocused && !input.typing)
        #expect(!editor.isFirstResponder && !proxy.isFirstResponder)

        #expect(editor.becomeFirstResponder())
        input.draftFocusChanged(true)
        syncProxy()
        try await settle()
        #expect(editor.isFirstResponder && !proxy.isFirstResponder && input.typing)

        input.typeLive()
        proxy.takeFocus()
        syncProxy()
        try await settle()
        #expect(proxy.isFirstResponder && !editor.isFirstResponder && !input.drafting && input.keyboardVisible)

        // Cancelling autoFocusOnMount before the mount async block runs prevents focus bounce.
        let fastEditor = TerminalComposeTextView(frame: CGRect(x: 16, y: 160, width: 320, height: 62))
        fastEditor.autoFocusOnMount = true
        controller.view.addSubview(fastEditor)
        fastEditor.autoFocusOnMount = false
        try await settle()
        #expect(!fastEditor.isFirstResponder)
    }

    @Test func alternateScreenAndAlternateScrollModesTrackAndReset() {
        var stream = TerminalByteStream()
        #expect(!stream.inputModes.altScreen && stream.inputModes.alternateScroll)
        for enter in ["\u{1B}[?47h", "\u{1B}[?1047h", "\u{1B}[?1049h"] {
            let leave = String(enter.dropLast()) + "l"
            _ = stream.feed(Array(enter.utf8)[...], maxRepeat: 100)
            #expect(stream.inputModes.altScreen)
            #expect(stream.inputModes.alternateScroll(lines: 2) == Array("\u{1B}[A\u{1B}[A".utf8))
            #expect(stream.inputModes.alternateScroll(lines: -1) == Array("\u{1B}[B".utf8))
            _ = stream.feed(Array(leave.utf8)[...], maxRepeat: 100)
            #expect(!stream.inputModes.altScreen && stream.inputModes.alternateScroll(lines: 1).isEmpty)
        }
        _ = stream.feed(Array("\u{1B}[?1049h\u{1B}[?1h".utf8)[...], maxRepeat: 100)
        #expect(stream.inputModes.alternateScroll(lines: 1) == Array("\u{1B}OA".utf8))
        #expect(stream.inputModes.alternateScroll(lines: -1) == Array("\u{1B}OB".utf8))
        _ = stream.feed(Array("\u{1B}[?1007l".utf8)[...], maxRepeat: 100)
        #expect(!stream.inputModes.alternateScroll && stream.inputModes.alternateScroll(lines: 1).isEmpty)
        _ = stream.feed(Array("\u{1B}[?1007h".utf8)[...], maxRepeat: 100)
        #expect(stream.inputModes.alternateScroll && stream.inputModes.alternateScroll(lines: 1) == Array("\u{1B}OA".utf8))
        _ = stream.feed(Array("\u{1B}[?1000l\u{1B}[?1002h".utf8)[...], maxRepeat: 100)
        #expect(stream.inputModes.mouseReporting && stream.inputModes.alternateScroll(lines: 1).isEmpty)
        _ = stream.feed(Array("\u{1B}[?1002l\u{1B}[?1003h".utf8)[...], maxRepeat: 100)
        #expect(stream.inputModes.mouseReporting)
        _ = stream.feed(Array("\u{1B}[?1003l".utf8)[...], maxRepeat: 100)
        #expect(!stream.inputModes.mouseReporting && stream.inputModes.alternateScroll(lines: 1) == Array("\u{1B}OA".utf8))
        _ = stream.feed(Array("\u{1B}[?1007l\u{1B}c".utf8)[...], maxRepeat: 100)
        #expect(!stream.inputModes.altScreen && stream.inputModes.alternateScroll && !stream.inputModes.mouseReporting)
    }

    @Test func inactiveMouseResetsPreserveActiveTrackingThroughMixedAndSplitCSIs() {
        var stream = TerminalByteStream()
        let snapshot = "\u{1B}[?1049h\u{1B}[?1000l\u{1B}[?1002h\u{1B}[?1003l\u{1B}[?1006h\u{1B}[?1007h"
        let translated = stream.feed(Array(snapshot.utf8)[...], maxRepeat: 100)
        #expect(String(decoding: translated, as: UTF8.self) == "\u{1B}[?1049h\u{1B}[?1000l\u{1B}[?1002h\u{1B}[?1006h\u{1B}[?1007h")
        #expect(stream.inputModes.mouseTrackingMode == 1002 && stream.inputModes.mouseReporting)
        #expect(stream.inputModes.wheel(lines: 1, column: 0, row: 0, pixelX: 0, pixelY: 0) == Array("\u{1B}[<64;1;1M".utf8))
        #expect(stream.inputModes.alternateScroll(lines: 1).isEmpty)

        // Mixed DECRST drops inactive mouse resets while keeping non-mouse modes and active tracking.
        let mixed = stream.feed(Array("\u{1B}[?1049;1003l".utf8)[...], maxRepeat: 100)
        #expect(String(decoding: mixed, as: UTF8.self) == "\u{1B}[?1049l")
        #expect(!stream.inputModes.altScreen && stream.inputModes.mouseTrackingMode == 1002 && stream.inputModes.mouseReporting)

        // Inactive-only resets are omitted completely, while explicit reset of 1002 passes through and clears tracking.
        #expect(stream.feed(Array("\u{1B}[?1000;1003l".utf8)[...], maxRepeat: 100).isEmpty)
        #expect(stream.inputModes.mouseTrackingMode == 1002)
        #expect(String(decoding: stream.feed(Array("\u{1B}[?1002l".utf8)[...], maxRepeat: 100), as: UTF8.self) == "\u{1B}[?1002l")
        #expect(stream.inputModes.mouseTrackingMode == nil && !stream.inputModes.mouseReporting)

        // Switching 1002 -> 1003 -> 9 and filtering inactive resets across 1-byte chunks.
        var splitOutput: [UInt8] = []
        for byte in "\u{1B}[?1049h\u{1B}[?1002h\u{1B}[?1003l\u{1B}[?1002l\u{1B}[?1003h\u{1B}[?1000l\u{1B}[?1002l".utf8 {
            splitOutput += stream.feed([byte][...], maxRepeat: 100)
        }
        #expect(String(decoding: splitOutput, as: UTF8.self) == "\u{1B}[?1049h\u{1B}[?1002h\u{1B}[?1002l\u{1B}[?1003h")
        #expect(stream.inputModes.mouseTrackingMode == 1003 && stream.inputModes.mouseReporting)

        _ = stream.feed(Array("\u{1B}[?1003l\u{1B}[?9h\u{1B}[?1000l\u{1B}[?1002l".utf8)[...], maxRepeat: 100)
        #expect(stream.inputModes.mouseTrackingMode == 9)
        #expect(stream.inputModes.click(column: 0, row: 0, pixelX: 0, pixelY: 0) == Array("\u{1B}[<0;1;1M".utf8))
        _ = stream.feed(Array("\u{1B}c".utf8)[...], maxRepeat: 100)
        #expect(stream.inputModes.mouseTrackingMode == nil && !stream.inputModes.mouseReporting)
    }

    @Test func filteredResetsPreserveCancelledPrefixesAndLongParameterLists() {
        func feedSplit(_ input: String, into stream: inout TerminalByteStream) -> String {
            var out: [UInt8] = []
            for byte in input.utf8 { out += stream.feed([byte][...], maxRepeat: 100) }
            return String(decoding: out, as: UTF8.self)
        }

        var stream = TerminalByteStream()
        _ = stream.feed(Array("\u{1B}[?1002;2004h".utf8)[...], maxRepeat: 100)
        // Interrupted CSI, repeated ESC, embedded BEL/LF, and ESC # before a suppressed reset must not leave Ghostty in ESC/CSI.
        #expect(feedSplit("\u{1B}[\u{1B}[?1003lHello", into: &stream) == "Hello")
        #expect(feedSplit("\u{1B}\u{1B}[?1003lHello", into: &stream) == "Hello")
        #expect(feedSplit("\u{1B}\u{07}[?1003lHello", into: &stream) == "\u{07}Hello")
        #expect(feedSplit("\u{1B}[?1003\nlHello", into: &stream) == "\nHello")
        let afterEscHash = feedSplit("\u{1B}#\u{1B}[?1003lHello", into: &stream)
        #expect(afterEscHash == "\u{1B}#\u{1B}\\Hello")
        #expect(stream.inputModes.mouseTrackingMode == 1002)

        // Parameter lists >64 bytes keep every trailing non-mouse parameter and mode update.
        let longMixed = "\u{1B}[?1003;1004;1005;1006;1007;1015;1016;1047;1048;1049;2001;2002;2003;2004lHello"
        let longTranslated = feedSplit(longMixed, into: &stream)
        #expect(longTranslated == "\u{1B}[?1004;1005;1006;1007;1015;1016;1047;1048;1049;2001;2002;2003;2004lHello")
        #expect(stream.inputModes.mouseTrackingMode == 1002 && !stream.inputModes.bracketedPaste && !stream.inputModes.altScreen && !stream.inputModes.alternateScroll)

        // Excessively long CSIs beyond the buffer cap stream raw without truncating trailing bytes.
        let oversized = "\u{1B}[?" + String(repeating: "0;", count: 300) + "2004hOK"
        #expect(feedSplit(oversized, into: &stream) == oversized)
    }

    @Test func draftTextOutlastsLeavingSwitchingAndReconnecting() async {
        let service = TerminalSession(id: "s", connection: MockConnection(scripted: true))
        service.connectionChanged(.connected)
        service.attach(columns: 40, rows: 20)
        service.draft = "keep this"
        service.detach()
        service.connectionChanged(.reconnecting); service.connectionChanged(.connected)
        service.attach(columns: 40, rows: 20)
        await service.drainCommands()
        #expect(service.draft == "keep this")
    }

    @Test func answerAndReturnKeysSendTheirBytesAtOnce() {
        var stream = TerminalByteStream()
        #expect(stream.inputModes.encode(.enter) == [13])
        #expect(stream.inputModes.encode(.escape) == [27])
        #expect([stream.inputModes.encode(.up), stream.inputModes.encode(.down)] == [Array("\u{1B}[A".utf8), Array("\u{1B}[B".utf8)])
        _ = stream.feed(Array("\u{1B}[?1h".utf8)[...], maxRepeat: 100)
        #expect([stream.inputModes.encode(.up), stream.inputModes.encode(.down)] == [Array("\u{1B}OA".utf8), Array("\u{1B}OB".utf8)], "Arrows follow the program's cursor-key mode")
    }

    @Test func bracketedPasteTracksSplitCommandsDisableAndReset() {
        var stream = TerminalByteStream()
        let text = "one\ntwo你好"
        #expect(stream.inputModes.paste(text) == Array(text.utf8))
        for byte in Array("\u{1B}[?2004h".utf8) { _ = stream.feed([byte][...], maxRepeat: 100) }
        #expect(stream.inputModes.bracketedPaste)
        #expect(stream.inputModes.paste(text) == Array("\u{1B}[200~\(text)\u{1B}[201~".utf8))
        _ = stream.feed(Array("\u{1B}[?2004l".utf8)[...], maxRepeat: 100)
        #expect(!stream.inputModes.bracketedPaste)
        _ = stream.feed(Array("\u{1B}[?1;2004h\u{1B}c".utf8)[...], maxRepeat: 100)
        #expect(!stream.inputModes.bracketedPaste && !stream.inputModes.applicationCursor)
    }

    @Test func composeIsOnePasteAndReturnAndReadOnlyDropsEverything() async throws {
        let connection = MockConnection(scripted: true)
        let service = TerminalSession(id: "s", connection: connection)
        service.connectionChanged(.connected); service.attach(columns: 100, rows: 30)
        service.receive(try CompanionFixtures.host("snapshot_final"), applied: AppliedMessage())
        service.receive(.resized(.init(session: "s", seq: 10, cols: 100, rows: 30, controller: .you)), applied: AppliedMessage())
        var modes = TerminalInputModes()
        service.encodeKey = { modes.encode($0) }
        service.encodePaste = { modes.paste($0) }
        service.compose("first\nsecond", allowed: true)
        modes.set(2004, enabled: true)
        service.compose("你好\nworld", allowed: true)
        service.paste("paste", allowed: true)
        service.compose("", allowed: true)
        let expected = ["first\nsecond\r", "\u{1B}[200~你好\nworld\u{1B}[201~\r", "\u{1B}[200~paste\u{1B}[201~"]
        await connection.expectInputs(expected, from: service)
        service.receive(.resized(.init(session: "s", seq: 11, cols: 100, rows: 30, controller: .desktop)), applied: AppliedMessage())
        service.compose("ignored", allowed: true); service.paste("ignored", allowed: true); service.sendKey(.enter)
        await connection.expectInputs(expected, from: service)
    }

    @Test func markedCommitMarkedPreservesContextAndSynchronizesDelegate() async throws {
        let (view, sent) = responder()
        let delegate = RecordingInputDelegate()
        view.inputDelegate = delegate
        var drafts: [String?] = []
        var commits: [String] = []
        view.onDraft = { drafts.append($0) }
        view.onCommitDraft = { commits.append($0) }

        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
        #expect(view.markedTextRange != nil)
        #expect(view.document.text == " ni")
        #expect(sent().isEmpty)

        // Commit via insertText wraps in synchronize, keeps committed text, and holds committed draft for echo.
        view.insertText("你")
        #expect(delegate.events == ["textWillChange", "selectionWillChange", "selectionDidChange", "textDidChange"])
        #expect(view.markedTextRange == nil)
        #expect(view.document.text == " 你")
        #expect(view.document.selection == NSRange(location: 2, length: 0))
        #expect(sent() == Array("你".utf8))
        #expect(commits == ["你"])
        #expect(drafts == ["ni"])
        let caret = try #require(view.selectedTextRange?.start)
        let leftContext = try #require(view.characterRange(byExtending: caret, in: .left))
        #expect(view.text(in: leftContext) == " 你")

        // Next-word candidate without marked text appends cleanly and sends only the new character.
        view.insertText("好")
        #expect(view.document.text == " 你好")
        #expect(sent() == Array("好".utf8))

        // Second marked composition followed by unmarkText wraps in synchronize and keeps full committed context.
        delegate.events.removeAll()
        view.setMarkedText("ma", selectedRange: NSRange(location: 2, length: 0))
        #expect(view.document.text == " 你好ma")
        #expect(view.document.marked == NSRange(location: 3, length: 2))
        #expect(sent().isEmpty)

        view.unmarkText()
        #expect(delegate.events == ["textWillChange", "selectionWillChange", "selectionDidChange", "textDidChange"])
        #expect(view.markedTextRange == nil)
        #expect(view.document.text == " 你好ma")
        #expect(view.document.selection == NSRange(location: 5, length: 0))
        #expect(sent() == Array("ma".utf8))
        #expect(commits == ["你", "ma"])
        #expect(drafts == ["ni", "ma"])

        // Backspace after commit deletes one character and clears the held commit draft.
        view.deleteBackward()
        try await settle()
        #expect(view.document.text == " 你好m")
        #expect(sent() == [127])
        #expect(drafts == ["ni", "ma", nil])

        // Commit ending a line clears context and does not hold a commit preedit.
        view.setMarkedText("ok", selectedRange: NSRange(location: 2, length: 0))
        view.insertText("ok\n")
        #expect(sent() == Array("ok\r".utf8))
        #expect(view.document.isIdle)
        #expect(commits == ["你", "ma"])
        #expect(drafts == ["ni", "ma", nil, "ok", nil])

        // Commit with armed modifier clears context and preedit immediately.
        view.setMarkedText("c", selectedRange: NSRange(location: 1, length: 0))
        view.modifierArmed = { true }
        delegate.events.removeAll()
        view.insertText("c")
        view.modifierArmed = { false }
        #expect(delegate.events == ["textWillChange", "selectionWillChange", "selectionDidChange", "textDidChange"])
        #expect(sent() == Array("c".utf8))
        #expect(view.document.isIdle)
        #expect(commits == ["你", "ma"])
        #expect(drafts == ["ni", "ma", nil, "ok", nil, "c", nil])

        // Cancel after a held commit clears the held preedit.
        view.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0))
        view.insertText("中")
        #expect(commits == ["你", "ma", "中"])
        #expect(!view.cancelDraftOrContext())
        #expect(view.document.isIdle)
        #expect(drafts == ["ni", "ma", nil, "ok", nil, "c", nil, "zhong", nil])
    }

    @Test func capsuleFinishAndCrossMarkReplacementSendNetTerminalDiff() {
        // Selecting earlier typed text, starting marked composition, and finishing for a capsule key must delete the replaced slice.
        let (capsuleView, capsuleSent) = responder()
        var capsuleDrafts: [String?] = []
        capsuleView.onDraft = { capsuleDrafts.append($0) }
        capsuleView.insertText("abc")
        #expect(capsuleSent() == Array("abc".utf8))
        capsuleView.selectedTextRange = TerminalTextRange(NSRange(location: 3, length: 1))
        capsuleView.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
        #expect(capsuleSent() == [127])
        #expect(capsuleView.document.text == " abni")
        capsuleView.finishDraft()
        #expect(capsuleSent() == Array("ni".utf8))
        #expect(capsuleView.document.isIdle)
        #expect(capsuleDrafts == ["ni", nil])

        // Replacing a range containing the entire mark commits the candidate with net terminal diff and routes through the echo hold.
        let (replaceView, replaceSent) = responder()
        let delegate = RecordingInputDelegate()
        replaceView.inputDelegate = delegate
        var replaceDrafts: [String?] = []
        var replaceCommits: [String] = []
        replaceView.onDraft = { replaceDrafts.append($0) }
        replaceView.onCommitDraft = { replaceCommits.append($0) }
        replaceView.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
        replaceView.insertText("你")
        #expect(replaceSent() == Array("你".utf8))
        replaceView.setMarkedText("ma", selectedRange: NSRange(location: 2, length: 0))
        #expect(replaceSent().isEmpty)
        #expect(replaceView.document.text == " 你ma")

        delegate.events.removeAll()
        replaceView.replace(TerminalTextRange(NSRange(location: 1, length: 3)), withText: "好吗")
        #expect(delegate.events == ["textWillChange", "selectionWillChange", "selectionDidChange", "textDidChange"])
        #expect(replaceView.markedTextRange == nil)
        #expect(replaceView.document.text == " 好吗")
        #expect(replaceSent() == [127] + Array("好吗".utf8))
        #expect(replaceCommits == ["你", "好吗"])
        #expect(replaceDrafts == ["ni", "ma"])

        // Follow-up input after the full-mark replacement appends without duplicating.
        replaceView.insertText("呢")
        #expect(replaceView.document.text == " 好吗呢")
        #expect(replaceSent() == Array("呢".utf8))

        // Disjoint replacement outside the mark must discard uncommitted Pinyin instead of leaking it to the terminal.
        let (disjointView, disjointSent) = responder()
        var disjointDrafts: [String?] = []
        var disjointCommits: [String] = []
        disjointView.onDraft = { disjointDrafts.append($0) }
        disjointView.onCommitDraft = { disjointCommits.append($0) }
        disjointView.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
        disjointView.insertText("你")
        _ = disjointSent()
        disjointView.setMarkedText("ma", selectedRange: NSRange(location: 2, length: 0))
        disjointView.replace(TerminalTextRange(NSRange(location: 1, length: 1)), withText: "您")
        #expect(disjointView.markedTextRange == nil)
        #expect(disjointView.document.text == " 您")
        #expect(disjointSent() == [127] + Array("您".utf8))
        #expect(disjointCommits == ["你"])
        #expect(disjointDrafts == ["ni", "ma", nil])

        // Partial overlap crossing into the mark must drop the untouched remainder of the mark instead of sending it.
        let (partialView, partialSent) = responder()
        var partialDrafts: [String?] = []
        var partialCommits: [String] = []
        partialView.onDraft = { partialDrafts.append($0) }
        partialView.onCommitDraft = { partialCommits.append($0) }
        partialView.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
        partialView.insertText("你")
        _ = partialSent()
        partialView.setMarkedText("ma", selectedRange: NSRange(location: 2, length: 0))
        partialView.replace(TerminalTextRange(NSRange(location: 1, length: 2)), withText: "好")
        #expect(partialView.markedTextRange == nil)
        #expect(partialView.document.text == " 好")
        #expect(partialSent() == [127] + Array("好".utf8))
        #expect(partialCommits == ["你"])
        #expect(partialDrafts == ["ni", "ma", nil])
    }

    @Test func textInputPositionsRangesAndDirectionalContract() throws {
        let p1 = TerminalTextPosition(3)
        let p2 = TerminalTextPosition(3)
        let p3 = TerminalTextPosition(4)
        #expect(p1.isEqual(p2))
        #expect(p1.hash == p2.hash)
        #expect(!p1.isEqual(p3))
        #expect(!p1.isEqual("not a position"))

        let r1 = TerminalTextRange(NSRange(location: 1, length: 3))
        let r2 = TerminalTextRange(NSRange(location: 1, length: 3))
        let r3 = TerminalTextRange(NSRange(location: 1, length: 2))
        #expect(r1.isEqual(r2))
        #expect(r1.hash == r2.hash)
        #expect(!r1.isEqual(r3))
        #expect(!r1.isEqual("not a range"))

        let (view, _) = responder()
        view.insertText("你好ab")
        #expect(view.document.length == 5)

        // position(from:offset:) returns nil when out of bounds or overflowing.
        #expect(view.position(from: view.beginningOfDocument, offset: -1) == nil)
        #expect(view.position(from: view.endOfDocument, offset: 1) == nil)
        #expect(view.position(from: view.beginningOfDocument, offset: Int.max) == nil)
        #expect(view.position(from: view.endOfDocument, offset: Int.min) == nil)
        #expect(view.position(from: view.beginningOfDocument, offset: 0)?.isEqual(TerminalTextPosition(0)) == true)
        #expect(view.position(from: view.beginningOfDocument, offset: 5)?.isEqual(TerminalTextPosition(5)) == true)
        #expect(view.position(from: TerminalTextPosition(99), offset: 0) == nil)

        // position(from:in:offset:) honors all four directions and boundary limits.
        let middle = TerminalTextPosition(3)
        #expect(view.position(from: middle, in: .right, offset: 2)?.isEqual(TerminalTextPosition(5)) == true)
        #expect(view.position(from: middle, in: .down, offset: 1)?.isEqual(TerminalTextPosition(4)) == true)
        #expect(view.position(from: middle, in: .left, offset: 2)?.isEqual(TerminalTextPosition(1)) == true)
        #expect(view.position(from: middle, in: .up, offset: 3)?.isEqual(TerminalTextPosition(0)) == true)
        #expect(view.position(from: middle, in: .left, offset: 4) == nil)
        #expect(view.position(from: middle, in: .up, offset: 4) == nil)
        #expect(view.position(from: middle, in: .right, offset: 3) == nil)
        #expect(view.position(from: middle, in: .down, offset: 3) == nil)
        #expect(view.position(from: middle, in: .left, offset: Int.min) == nil)

        // position(within:farthestIn:) honors direction.
        let sample = TerminalTextRange(NSRange(location: 1, length: 3))
        #expect(view.position(within: sample, farthestIn: .left)?.isEqual(TerminalTextPosition(1)) == true)
        #expect(view.position(within: sample, farthestIn: .up)?.isEqual(TerminalTextPosition(1)) == true)
        #expect(view.position(within: sample, farthestIn: .right)?.isEqual(TerminalTextPosition(4)) == true)
        #expect(view.position(within: sample, farthestIn: .down)?.isEqual(TerminalTextPosition(4)) == true)

        // characterRange(byExtending:in:) extends to the real boundary in each direction.
        let leftRange = try #require(view.characterRange(byExtending: middle, in: .left))
        let upRange = try #require(view.characterRange(byExtending: middle, in: .up))
        let rightRange = try #require(view.characterRange(byExtending: middle, in: .right))
        let downRange = try #require(view.characterRange(byExtending: middle, in: .down))
        #expect(leftRange.isEqual(TerminalTextRange(NSRange(location: 0, length: 3))))
        #expect(upRange.isEqual(leftRange))
        #expect(view.text(in: leftRange) == " 你好")
        #expect(rightRange.isEqual(TerminalTextRange(NSRange(location: 3, length: 2))))
        #expect(downRange.isEqual(rightRange))
        #expect(view.text(in: rightRange) == "ab")
        #expect(view.characterRange(byExtending: TerminalTextPosition(0), in: .left)?.isEqual(TerminalTextRange(NSRange(location: 0, length: 0))) == true)
        #expect(view.characterRange(byExtending: TerminalTextPosition(5), in: .right)?.isEqual(TerminalTextRange(NSRange(location: 5, length: 0))) == true)
        #expect(view.characterRange(byExtending: TerminalTextPosition(6), in: .left) == nil)
    }

    @Test func keyCommandsAreCachedAndGatedOnInputAndMarkedText() throws {
        let view = TerminalKeyboardResponder()
        #expect(view.keyCommands == nil)
        #expect(!view.canPerformAction(#selector(TerminalKeyboardResponder.forwardKey(_:)), withSender: nil))

        view.inputAllowed = true
        let first = try #require(view.keyCommands)
        let second = try #require(view.keyCommands)
        #expect(first.count == 213)
        #expect(first.count == second.count)
        #expect(zip(first, second).allSatisfy { $0 === $1 })

        let other = TerminalKeyboardResponder()
        other.inputAllowed = true
        let otherCommands = try #require(other.keyCommands)
        #expect(zip(first, otherCommands).allSatisfy { $0 === $1 })

        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
        #expect(view.keyCommands == nil)
        #expect(!view.canPerformAction(#selector(TerminalKeyboardResponder.forwardKey(_:)), withSender: nil))

        view.insertText("你")
        let afterCommit = try #require(view.keyCommands)
        #expect(zip(first, afterCommit).allSatisfy { $0 === $1 })
        #expect(view.canPerformAction(#selector(TerminalKeyboardResponder.forwardKey(_:)), withSender: nil))
    }

    @Test func composeEditorSkipsBindingWritesDuringMarkedTextAndSyncsOnNativeUnmark() async throws {
        let state = HostedComposeState()
        let handle = TerminalComposeHandle()
        let host = UIHostingController(rootView: HostedComposeView(state: state, handle: handle))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        defer { window.isHidden = true }

        try await settle()
        let editor = try #require(handle.editor)
        let initialColor = try #require(editor.textColor)
        #expect(editor.becomeFirstResponder())

        // Native setMarkedText triggers UITextViewDelegate without writing the draft binding while marked.
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
        editor.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0))
        #expect(editor.markedTextRange != nil)
        #expect(state.draft.isEmpty)
        #expect(state.writes.isEmpty)
        #expect(state.markedStates == [true])

        // Drive a real SwiftUI updateUIView pass with stale draft == "" while marked text is active.
        state.autoFocus = true
        try await settle()
        #expect(editor.autoFocusOnMount)
        #expect(editor.markedTextRange != nil)
        #expect(editor.text == "nihao")
        #expect(editor.textColor === initialColor)

        // Native candidate commit clears marked text and syncs the binding once.
        editor.insertText("你好")
        #expect(editor.markedTextRange == nil)
        #expect(state.draft == "你好")
        #expect(state.writes == ["你好"])
        #expect(state.markedStates == [true, false])

        // Native metadata-only unmarkText() (no character change) must sync the binding and marked state before the next updateUIView.
        editor.setMarkedText("ma", selectedRange: NSRange(location: 2, length: 0))
        #expect(editor.markedTextRange != nil)
        #expect(state.draft == "你好")
        #expect(state.writes == ["你好"])
        #expect(state.markedStates == [true, false, true])

        editor.unmarkText()
        #expect(editor.markedTextRange == nil)
        #expect(state.draft == "你好ma")
        #expect(state.writes == ["你好", "你好ma"])
        #expect(state.markedStates == [true, false, true, false])

        // Another real updateUIView pass keeps "你好ma" instead of reverting to "你好".
        state.autoFocus = false
        try await settle()
        #expect(!editor.autoFocusOnMount)
        #expect(editor.text == "你好ma")

        // Actual theme switch updates textColor once per theme change.
        let alternate: TerminalThemeID = Palette.activeTheme == .runner ? .catppuccinMocha : .runner
        editor.applyTheme(alternate)
        #expect(editor.textColor !== initialColor)
        editor.applyTheme(Palette.activeTheme)
    }
}

@MainActor @Observable private final class HostedComposeState {
    var draft = ""
    var autoFocus = false
    @ObservationIgnored var writes: [String] = []
    @ObservationIgnored var markedStates: [Bool] = []
}

private struct HostedComposeView: View {
    let state: HostedComposeState
    let handle: TerminalComposeHandle
    var body: some View {
        TerminalComposeEditor(
            text: Binding(
                get: { state.draft },
                set: { state.draft = $0; state.writes.append($0) }
            ),
            prose: false,
            handle: handle,
            autoFocus: state.autoFocus,
            onMarkedTextChange: { state.markedStates.append($0) }
        )
        .frame(width: 320, height: 62)
    }
}

@MainActor private final class RecordingInputDelegate: NSObject, UITextInputDelegate {
    var events: [String] = []
    func selectionWillChange(_ textInput: (any UITextInput)?) { events.append("selectionWillChange") }
    func selectionDidChange(_ textInput: (any UITextInput)?) { events.append("selectionDidChange") }
    func textWillChange(_ textInput: (any UITextInput)?) { events.append("textWillChange") }
    func textDidChange(_ textInput: (any UITextInput)?) { events.append("textDidChange") }
    @available(iOS 18.4, *)
    func conversationContext(_ context: UIConversationContext?, didChange textInput: (any UITextInput)?) {}
}
