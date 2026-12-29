import Foundation
import Observation
import os
import SwiftUI
import Testing
import UIKit
@testable import Runner

@MainActor struct MissionScreenTests {
    private let mac = MockData.mac
    private var id: MissionID { .init(host: mac, local: "562") }
    private func started(asks: [Companion.Ask]? = nil, features: [String] = MockConnection.features, scripted: Bool = false, feeds: [String: Companion.FeedPage] = [:]) async throws -> MockAccount {
        var overview = MockData.overview(for: mac)
        if let asks { overview.missions[0].asks = asks }
        return try await MockAccount([.init(id: mac, name: "Mac", overview: overview, feeds: feeds, features: features)]) {
            MockConnection(overview: $0.overview, feeds: $0.feeds, features: $0.features, scripted: scripted)
        }.start()
    }
    private func entry(_ id: String, kind: String, text: String, from: String, question: String = "done", to: [String] = [], choices: [String]? = ["Yes"], ts: String = "2026-11-11T07:00:00Z") throws -> Companion.FeedEntry {
        var fields: [String: JSONValue] = ["id": .string(id), "ts": .string(ts), "from": .string(from), "to": .array(to.map { .string($0) }), "kind": .string(kind), "question": .string(question)]
        if kind == "ask" { fields["prompt"] = .string(text); fields["choices"] = choices.map { .array($0.map { .string($0) }) } ?? .null }
        else if kind == "signal" { fields["signal"] = .string(text); fields["payload"] = .null }
        else { fields["text"] = .string(text) }
        return try JSONValue.object(fields).decode(Companion.FeedEntry.self)
    }
    private func signalEntry(_ id: String, signal: String, payload: JSONValue, from: String = "router", to: [String] = [], ts: String = "2026-11-11T07:00:00Z") throws -> Companion.FeedEntry {
        try JSONValue.object([
            "id": .string(id), "ts": .string(ts), "from": .string(from),
            "to": .array(to.map { .string($0) }), "kind": .string("signal"),
            "signal": .string(signal), "payload": payload
        ]).decode(Companion.FeedEntry.self)
    }
    private func legacyFeatures() -> [String] {
        MockConnection.features.filter { $0 != "dismissQuestion" && $0 != "reopenQuestion" }
    }
    @Test func headerTracksCurrentViewAndAttentionElsewhere() async throws {
        let account = try await started(), hosts = account.hosts, host = try #require(hosts.computer(mac))
        defer { account.finish() }
        #expect(host.missionHeader("562") == .init(viewName: "Feed", glyph: .answer, otherNeedsYou: true, stopped: false, pendingAskCount: 1))
        #expect(host.missionHeader("562", session: "562-coder") == .init(viewName: "@coder", glyph: .working, otherNeedsYou: true, stopped: false, pendingAskCount: 1))
        #expect(host.missionHeader("562", session: "562-lead").otherNeedsYou)
        await account.connection(mac).update {
            $0.missions[0].asks.append(.init(question: "second-q", from: "reviewer", prompt: "Branch?", choices: nil))
        }
        #expect(host.missionHeader("562").pendingAskCount == 2)
        #expect(host.missionHeader("562").accessibilityState == "2 pending questions")
        #expect(host.missionHeader("562", session: "562-coder").pendingAskCount == 2)
        await account.connection(mac).update { $0.missions[0].asks = [] }
        #expect(!host.missionHeader("562", session: "562-lead").otherNeedsYou)
        #expect(host.missionHeader("562", session: "562-lead").glyph == .answer)
        #expect(host.missionHeader("562").pendingAskCount == 0)
        await account.connection(mac).status("562-lead", .idle)
        #expect(host.missionHeader("562").glyph == .working)
        await account.connection(mac).status("562-coder", .idle)
        #expect(host.missionHeader("562").glyph == .idle)
        #expect(host.missionHeader("562", session: "562-reviewer").glyph == .idle)
        #expect(host.missionHeader("562").accessibilityState == "Idle")
        for handle in ["lead", "coder", "reviewer"] { await account.connection(mac).status("562-" + handle, .stopped) }
        #expect(host.missionHeader("562") == .init(viewName: "Feed", glyph: .stopped, otherNeedsYou: false, stopped: true, pendingAskCount: 0))
        #expect(host.missionHeader("562").accessibilityState == "Stopped")
        #expect(host.missionHeader("562", session: "562-coder").stopped)
        #expect(host.missionHeader("562", session: "562-coder").glyph == .stopped)
    }
    @Test func viewRowsFollowSlotsAndTheirLiveStates() async throws {
        let account = try await started(), hosts = account.hosts
        defer { account.finish() }
        var rows = hosts.missionViewRows(id)
        #expect(rows.map(\.title) == ["Feed", "@lead", "@coder", "@reviewer"])
        #expect(rows.map(\.detail) == ["3 agents · 1 pending question", "Claude Code · Needs you", "Codex · Working", "Codex · Idle"])
        #expect(rows.map { $0.header.glyph } == [.answer, .answer, .working, .idle])
        #expect(MissionView.viewItemTrailing(for: rows[0], selectedSlot: nil) == .mission(.answer, pendingAsks: 1, selected: true))
        await account.connection(mac).update {
            $0.missions[0].asks.append(.init(question: "q2", from: "coder", prompt: "Branch?", choices: nil))
        }
        rows = hosts.missionViewRows(id)
        #expect(rows[0].detail == "3 agents · 2 pending questions")
        #expect(MissionView.viewItemTrailing(for: rows[0], selectedSlot: rows[2].slot?.id) == .mission(.answer, pendingAsks: 2, selected: false))
        #expect(MissionView.viewItemTrailing(for: rows[2], selectedSlot: rows[2].slot?.id) == .mission(.working, pendingAsks: 0, selected: true))
        await account.connection(mac).update { $0.missions[0].asks = [] }
        #expect(hosts.missionViewRows(id)[0].detail == "3 agents · 1 needs you")
        await account.connection(mac).update { overview in overview.missions[0].members.swapAt(0, 2) }
        await account.connection(mac).status("562-reviewer", .stopped)
        rows = hosts.missionViewRows(id)
        #expect(rows.map(\.title) == ["Feed", "@reviewer", "@coder", "@lead"])
        #expect(rows[1].detail == "Codex · Stopped" && rows[1].header.glyph == .stopped)
        await account.connection(mac).update { $0.missions[0].members = Array($0.missions[0].members.prefix(1)) }
        #expect(hosts.missionViewRows(id)[0].detail == "1 agent")
    }
    @Test func choicesAndFreeAnswersAdvanceOnlyWithHostConfirmation() async throws {
        let asks: [Companion.Ask] = [
            .init(question: "first", from: "coder", prompt: "Which?", choices: ["Second", "First", "Third"]),
            .init(question: "next", from: "reviewer", prompt: "Explain", choices: nil),
            .init(question: "later", from: "lead", prompt: "Follow-up", choices: nil)
        ]
        let account = try await started(asks: asks, scripted: true), hosts = account.hosts, connection = account.connection(mac)
        defer { account.finish() }
        let composer = MissionComposer()
        #expect(hosts.openQuestion(for: id)?.id.local == "first")
        #expect(hosts.openQuestion(for: id)?.choices == ["Second", "First", "Third"])
        // Composer targets the oldest open free-text ask across all pending asks, even behind an earlier choice ask.
        #expect(composer.freeQuestion(in: hosts, mission: id)?.id.local == "next")
        #expect(await hosts.answer(.init(host: mac, local: "first"), choice: "Second"))
        #expect(hosts.openQuestion(for: id)?.id.local == "first")
        await connection.update { $0.missions[0].asks.removeFirst() }
        #expect(composer.freeQuestion(in: hosts, mission: id)?.id.local == "next")
        composer.address(hosts.mission(id)?.slots.first { $0.handle == "lead" }); composer.message = "Saved draft"; composer.answer = "Typed answer"
        await composer.send(in: hosts, mission: id)
        guard case .answer(let answer) = await connection.messages.last else { Issue.record("Expected answer request"); return }
        #expect(answer.question == "next" && answer.text == "Typed answer")
        #expect(composer.answer.isEmpty && composer.message == "Saved draft" && composer.recipient?.id.local == "562-lead")
        await connection.update { $0.missions[0].asks.removeFirst() }
        #expect(composer.freeQuestion(in: hosts, mission: id)?.id.local == "later")
        await connection.update { $0.missions[0].asks = [] }
        #expect(composer.freeQuestion(in: hosts, mission: id) == nil)
    }
    @Test func successfulPostResetsRecipientAndFailureKeepsDraft() async throws {
        let account = try await started(asks: [], scripted: true), hosts = account.hosts, connection = account.connection(mac)
        defer { account.finish() }
        let composer = MissionComposer()
        composer.address(hosts.mission(id)?.slots.first { $0.handle == "reviewer" }); composer.message = "Review this"
        await connection.setFailure(.init(code: "failed", message: "Try again"))
        await composer.send(in: hosts, mission: id)
        #expect(composer.recipient?.id.local == "562-reviewer" && composer.message == "Review this")
        await connection.setFailure(nil)
        await composer.send(in: hosts, mission: id)
        guard case .post(let post) = await connection.messages.last else { Issue.record("Expected post request"); return }
        #expect(post.to == ["reviewer"] && post.text == "Review this")
        #expect(composer.recipient == nil && composer.message.isEmpty)
        composer.message = "To everyone"; await composer.send(in: hosts, mission: id)
        guard case .post(let broadcast) = await connection.messages.last else { Issue.record("Expected crew post"); return }
        #expect(broadcast.to.isEmpty)
    }
    @Test func composerSubmitReportsSuccessAndFailureForPostsAndFreeAnswers() async throws {
        let ask = Companion.Ask(question: "free-79", from: "lead", prompt: "What next?", choices: nil)
        let account = try await started(asks: [], scripted: true), hosts = account.hosts, connection = account.connection(mac)
        defer { account.finish() }
        let composer = MissionComposer()

        // Empty or whitespace-only posts return false without sending.
        composer.message = "   \n  "
        #expect(await composer.submit(in: hosts, mission: id) == false)

        // Rejected or offline crew posts return false and preserve draft + recipient.
        composer.address(hosts.mission(id)?.slots.first { $0.handle == "coder" })
        composer.message = "Check build"
        await connection.setFailure(.init(code: "failed", message: "Rejected"))
        #expect(await composer.submit(in: hosts, mission: id) == false)
        #expect(composer.message == "Check build" && composer.recipient?.id.local == "562-coder")

        await connection.setFailure(nil)
        await connection.state(.reconnecting)
        #expect(await composer.submit(in: hosts, mission: id) == false)
        #expect(composer.message == "Check build" && composer.recipient?.id.local == "562-coder")

        // Confirmed addressed post and broadcast post both return true and reset state.
        await connection.state(.connected)
        await connection.push(.welcome(.init(version: 1, name: "Mac", runnerVersion: "0.18.0", platform: "macos", features: MockConnection.features)))
        #expect(await composer.submit(in: hosts, mission: id) == true)
        #expect(composer.message.isEmpty && composer.recipient == nil)

        composer.message = "All hands"
        #expect(await composer.submit(in: hosts, mission: id) == true)
        #expect(composer.message.isEmpty && composer.recipient == nil)

        // Free-text ask answers: empty, failed, and offline return false keeping draft; confirmed returns true.
        await connection.update { $0.missions[0].asks = [ask] }
        composer.address(hosts.mission(id)?.slots.first { $0.handle == "reviewer" })
        composer.message = "Keep unsent crew draft"
        composer.answer = "   "
        #expect(await composer.submit(in: hosts, mission: id) == false)

        composer.answer = "Ship it"
        await connection.setFailure(.init(code: "failed", message: "Answer rejected"))
        #expect(await composer.submit(in: hosts, mission: id) == false)
        #expect(composer.answer == "Ship it" && composer.message == "Keep unsent crew draft" && composer.recipient?.id.local == "562-reviewer")

        await connection.setFailure(nil)
        await connection.state(.reconnecting)
        #expect(await composer.submit(in: hosts, mission: id) == false)
        #expect(composer.answer == "Ship it")

        await connection.state(.connected)
        await connection.push(.welcome(.init(version: 1, name: "Mac", runnerVersion: "0.18.0", platform: "macos", features: MockConnection.features)))
        #expect(await composer.submit(in: hosts, mission: id) == true)
        #expect(composer.answer.isEmpty && composer.message == "Keep unsent crew draft" && composer.recipient?.id.local == "562-reviewer")
        guard case .answer(let answer) = await connection.messages.last else { Issue.record("Expected answer request"); return }
        #expect(answer.question == "free-79" && answer.text == "Ship it")
    }

    @Test func hostedComposerKeepsFocusAndDraftWhenHostDisconnectsMidSubmitAndDismissesOnSuccess() async throws {
        let mid = MissionID(host: mac, local: "562")
        let account = try await started(asks: [], feeds: ["562": .init(entries: [
            try entry("e001", kind: "message", text: "Initial message", from: "coder")
        ], before: nil)])
        let store = account.hosts
        let connection = account.connection(mac)
        defer { account.finish() }

        let controller = UIHostingController(rootView: ContentView().environment(store))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prev = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; prev?.makeKey() }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))

        store.path.append(.mission(mid))
        for _ in 0..<80 {
            if let nav = SwipeBackDelegate.shared.navigation,
               nav.viewControllers.count == 2,
               nav.transitionCoordinator == nil {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(150))
        window.layoutIfNeeded()

        func findComposerTextView(in view: UIView) -> UITextView? {
            if let textView = view as? UITextView { return textView }
            for sub in view.subviews {
                if let found = findComposerTextView(in: sub) { return found }
            }
            return nil
        }

        func findAccessibilityElement(label: String, in root: Any) -> NSObject? {
            var visited: Set<ObjectIdentifier> = []
            func walk(_ node: Any) -> NSObject? {
                let object = node as AnyObject
                guard visited.insert(ObjectIdentifier(object)).inserted else { return nil }
                if let element = node as? NSObject {
                    if element.accessibilityLabel == label { return element }
                    if let children = element.accessibilityElements {
                        for child in children {
                            if let found = walk(child) { return found }
                        }
                    } else {
                        let count = element.accessibilityElementCount()
                        if count != NSNotFound && count > 0 {
                            for index in 0..<count {
                                if let child = element.accessibilityElement(at: index), let found = walk(child) {
                                    return found
                                }
                            }
                        }
                    }
                }
                if let view = node as? UIView {
                    for sub in view.subviews {
                        if let found = walk(sub) { return found }
                    }
                }
                return nil
            }
            return walk(root)
        }

        let field = try #require(findComposerTextView(in: window))
        let fieldHitPoint = { field.convert(CGPoint(x: field.bounds.midX, y: field.bounds.midY), to: window) }
        #expect(window.hitTest(fieldHitPoint(), with: nil)?.isDescendant(of: field) == true)
        #expect(field.becomeFirstResponder())
        try await Task.sleep(for: .milliseconds(100))
        #expect(field.isFirstResponder)

        field.insertText("Keep focus across disconnect")
        try await Task.sleep(for: .milliseconds(100))
        window.layoutIfNeeded()
        #expect(field.text == "Keep focus across disconnect")

        // Hold the post request, trigger Send, then disconnect to .reconnecting while the submit is in flight.
        await connection.hold("post")
        let sendButton = try #require(findAccessibilityElement(label: "Post message", in: window))
        #expect(!sendButton.accessibilityTraits.contains(.notEnabled))
        #expect(sendButton.accessibilityActivate())
        for _ in 0..<200 where await connection.held == nil { await Task.yield() }
        #expect(await connection.held != nil)

        await connection.state(.reconnecting)
        try await Task.sleep(for: .milliseconds(150))
        window.layoutIfNeeded()

        let sameFieldDuringReconnect = try #require(findComposerTextView(in: window))
        #expect(sameFieldDuringReconnect === field)
        #expect(field.isFirstResponder, "Focused composer field must retain focus when host enters reconnecting")
        #expect(window.hitTest(fieldHitPoint(), with: nil)?.isDescendant(of: field) == true)
        #expect(field.text == "Keep focus across disconnect")
        let sendWhileReconnecting = try #require(findAccessibilityElement(label: "Post message", in: window))
        let recipientWhileReconnecting = try #require(findAccessibilityElement(label: "Select message recipient", in: window))
        #expect(sendWhileReconnecting.accessibilityTraits.contains(.notEnabled))
        #expect(recipientWhileReconnecting.accessibilityTraits.contains(.notEnabled))

        // Failing the held submit while reconnecting keeps focus and draft text intact.
        await connection.release(failure: .init(code: "failed", message: "Disconnected"))
        try await Task.sleep(for: .milliseconds(150))
        window.layoutIfNeeded()

        let sameFieldAfterFailure = try #require(findComposerTextView(in: window))
        #expect(sameFieldAfterFailure === field)
        #expect(field.isFirstResponder, "Focused composer field must retain focus after failed submit")
        #expect(field.text == "Keep focus across disconnect")
        #expect(try #require(findAccessibilityElement(label: "Post message", in: window)).accessibilityTraits.contains(.notEnabled))
        #expect(try #require(findAccessibilityElement(label: "Select message recipient", in: window)).accessibilityTraits.contains(.notEnabled))

        // Reconnecting keeps the same focused field across the pre-welcome connected state, re-enables Send/recipient,
        // and a confirmed send clears draft and dismisses focus.
        await connection.state(.connected)
        await connection.push(.welcome(.init(version: 1, name: "Mac", runnerVersion: "0.18.0", platform: "macos", features: MockConnection.features)))
        try await Task.sleep(for: .milliseconds(150))
        window.layoutIfNeeded()

        let sameFieldAfterReconnect = try #require(findComposerTextView(in: window))
        #expect(sameFieldAfterReconnect === field)
        #expect(field.isFirstResponder)
        #expect(field.text == "Keep focus across disconnect")

        field.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0))
        try await Task.sleep(for: .milliseconds(50))
        #expect(field.markedTextRange != nil)
        let sendAfterReconnect = try #require(findAccessibilityElement(label: "Post message", in: window))
        let recipientAfterReconnect = try #require(findAccessibilityElement(label: "Select message recipient", in: window))
        #expect(!sendAfterReconnect.accessibilityTraits.contains(.notEnabled))
        #expect(!recipientAfterReconnect.accessibilityTraits.contains(.notEnabled))
        #expect(sendAfterReconnect.accessibilityActivate())
        for _ in 0..<80 where field.isFirstResponder || !field.text.isEmpty {
            try await Task.sleep(for: .milliseconds(25))
            window.layoutIfNeeded()
        }
        #expect(!field.isFirstResponder, "Confirmed send must dismiss composer focus")
        #expect(field.text.isEmpty && field.markedTextRange == nil)
        let composer = try #require(store.computer(mac)?.feedProjection(for: mid.local).composer)
        #expect(composer.message.isEmpty)
        #expect(await connection.messages.contains { message in
            if case .post(let post) = message { return post.text.hasSuffix("中文") }
            return false
        })

        // Stopping the mission disables the composer and dismisses focus even if focused.
        #expect(field.becomeFirstResponder())
        try await Task.sleep(for: .milliseconds(100))
        #expect(field.isFirstResponder)
        for handle in ["lead", "coder", "reviewer"] { await connection.status("562-" + handle, .stopped) }
        try await Task.sleep(for: .milliseconds(150))
        window.layoutIfNeeded()
        #expect(!field.isFirstResponder)
        #expect(window.hitTest(fieldHitPoint(), with: nil)?.isDescendant(of: field) != true)
        #expect(findAccessibilityElement(label: "Post message", in: window) == nil)
        #expect(try #require(findAccessibilityElement(label: "Select message recipient", in: window)).accessibilityTraits.contains(.notEnabled))
    }
    @Test func composerAndResumeRespectConnectionActionsAndInflightRequests() async throws {
        let account = try await started(asks: [], scripted: true), hosts = account.hosts, connection = account.connection(mac), host = try #require(hosts.computer(mac))
        defer { account.finish() }
        let composer = MissionComposer(); composer.message = "Continue"
        #expect(composer.canSend(in: hosts, mission: id))
        await connection.hold("post")
        let post = Task { await composer.send(in: hosts, mission: id) }
        for _ in 0..<200 where await connection.held == nil { await Task.yield() }
        #expect(!composer.canSend(in: hosts, mission: id))
        await connection.release(); await post.value
        composer.message = "Again"
        await connection.hold("stopMission")
        let action = Task { await host.actOnMission(.stopAll, mission: "562") }
        for _ in 0..<200 where await connection.held == nil { await Task.yield() }
        #expect(!composer.canSend(in: hosts, mission: id))
        #expect(host.missionResumeButton("562") == .disabled)
        await connection.release(); _ = await action.value
        #expect(host.missionResumeButton("562", gridReady: false) == .disabled)
        #expect(host.missionResumeButton("562") == .enabled)
        for handle in ["lead", "coder", "reviewer"] { await connection.status("562-" + handle, .stopped) }
        #expect(!composer.canSend(in: hosts, mission: id))
        await connection.state(.reconnecting)
        #expect(!composer.canSend(in: hosts, mission: id))
        #expect(host.missionResumeButton("562") == .disabled)
    }
    @Test func freeAnswerDisablesWhileAnsweringAndWhenFeatureIsMissing() async throws {
        let ask = Companion.Ask(question: "free", from: "lead", prompt: "Why?", choices: nil)
        let account = try await started(asks: [ask], scripted: true), connection = account.connection(mac), hosts = account.hosts
        defer { account.finish() }
        let composer = MissionComposer(); composer.answer = "Because"
        #expect(composer.canSend(in: hosts, mission: id))
        await connection.hold("answer")
        let answer = Task { await composer.send(in: hosts, mission: id) }
        for _ in 0..<200 where await connection.held == nil { await Task.yield() }
        #expect(!composer.canSend(in: hosts, mission: id))
        await connection.release(); await answer.value
        let limited = try await started(asks: [ask], features: ["post"])
        defer { limited.finish() }
        composer.answer = "Cannot send"
        #expect(!composer.canSend(in: limited.hosts, mission: id))
        #expect(composer.freeQuestion(in: limited.hosts, mission: id) == nil)
        composer.message = "Still able to post"
        #expect(composer.canSend(in: limited.hosts, mission: id))
    }
    @Test func menusGateEachActionForFeedAndSelectedAgent() async throws {
        let account = try await started(), host = try #require(account.hosts.computer(mac))
        defer { account.finish() }
        #expect(host.missionMenu("562") == [[.rename, .pin, .linkMission], [.stopAll], [.archive]])
        #expect(host.missionMenu("562", session: "562-coder") == [[.stop], [.rename, .pin, .linkMission], [.stopAll], [.archive]])
        await account.connection(mac).status("562-coder", .stopped)
        #expect(host.missionMenu("562", session: "562-coder").first == [.resume])
        for handle in ["lead", "reviewer"] { await account.connection(mac).status("562-" + handle, .stopped) }
        #expect(host.missionMenu("562") == [[.rename, .pin, .linkMission], [.resumeAll], [.archive]])
        for feature in HostStore.MissionAction.allCases {
            let limited = try await started(features: [feature.rawValue]), limitedHost = try #require(limited.hosts.computer(mac))
            #expect(limitedHost.missionMenu("562", session: "562-coder").flatMap { $0 }.allSatisfy { $0 == feature })
            #expect(limitedHost.missionResumeButton("562") == (feature == .resumeAll ? .enabled : .hidden))
            limited.finish()
        }
    }
    @Test func disconnectedFreeAnswerKeepsItsModeAndDraftUntilLiveFeaturesReturn() async throws {
        let asks: [Companion.Ask] = [
            .init(question: "free", from: "lead", prompt: "Why?", choices: nil),
            .init(question: "choice", from: "coder", prompt: "Which?", choices: ["A", "B"])
        ]
        let account = try await started(asks: asks, scripted: true), hosts = account.hosts, connection = account.connection(mac)
        defer { account.finish() }
        let composer = MissionComposer(); composer.answer = "A\nB"; composer.message = "Saved message"
        composer.address(hosts.mission(id)?.slots.first { $0.handle == "reviewer" })
        for state in [ConnectionState.reconnecting, .disconnected] {
            await connection.state(state)
            #expect(composer.freeQuestion(in: hosts, mission: id)?.id.local == "free")
            #expect(!composer.canSend(in: hosts, mission: id))
            await composer.send(in: hosts, mission: id)
            #expect(!(await hosts.answer(.init(host: mac, local: "choice"), choice: "B")))
            #expect(!(await hosts.post(to: id, text: "Blocked", recipient: nil)))
            #expect(composer.answer == "A\nB" && composer.message == "Saved message" && composer.recipient?.id.local == "562-reviewer")
        }
        #expect(await connection.messages.allSatisfy { if case .answer = $0 { return false }; if case .post = $0 { return false }; return true })
        await connection.state(.connected)
        #expect(!composer.canSend(in: hosts, mission: id))
        await connection.push(.welcome(.init(version: 1, name: "Mac", runnerVersion: "0.18.0", platform: "macos", features: MockConnection.features)))
        #expect(composer.freeQuestion(in: hosts, mission: id)?.id.local == "free" && composer.canSend(in: hosts, mission: id))
        await composer.send(in: hosts, mission: id)
        await composer.send(in: hosts, mission: id)
        let answers = await connection.messages.compactMap { message -> Companion.AnswerRequest? in if case .answer(let value) = message { value } else { nil } }
        #expect(answers.count == 1 && answers.first?.question == "free" && answers.first?.text == "A\nB")
        #expect(composer.answer.isEmpty && composer.message == "Saved message" && composer.recipient?.id.local == "562-reviewer")
        await connection.push(.welcome(.init(version: 1, name: "Mac", runnerVersion: "0.18.0", platform: "macos", features: ["post"])))
        #expect(composer.freeQuestion(in: hosts, mission: id) == nil)
    }
    @Test func asksAreFeedCardsInPlaceAndFoldHumanAnswersWithoutDuplicateBubbles() async throws {
        let asks: [Companion.Ask] = [
            .init(question: "first", from: "lead", prompt: "Ship?", choices: ["Yes"]),
            .init(question: "second", from: "coder", prompt: "Why?", choices: nil)
        ]
        let account = try await started(asks: asks), hosts = account.hosts, connection = account.connection(mac)
        defer { account.finish() }
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("1", kind: "message", text: "Before", from: "lead"),
            try entry("2", kind: "ask", text: "Ship?", from: "lead", question: "first", to: ["human"]),
            try entry("3", kind: "message", text: "Between", from: "coder"),
            try entry("4", kind: "ask", text: "Why?", from: "coder", question: "second", choices: nil),
            try entry("5", kind: "message", text: "After", from: "reviewer")
        ])))
        var feed = try #require(hosts.feeds[id])
        #expect(feed.map(\.text) == ["Before", "Ship?", "Between", "Why?", "After"])
        #expect(feed.map { $0.ask?.question.local } == [nil, "first", nil, "second", nil])
        #expect(feed[1].ask?.open == true && feed[3].ask?.open == true && feed[1].ask?.answer == nil)
        #expect(feed[1].ask?.choices == ["Yes"] && feed[3].ask?.choices == [])
        #expect(feed[1].sender == "lead" && feed[1].recipient == nil && feed[3].sender == "coder")
        await connection.push(.feedAppended(.init(mission: "562", entries: [try entry("6", kind: "answer", text: "Yes", from: "human", question: "first")])))
        // Loaded folding immediately closes the ask and drops it from pending questions before overview catches up.
        #expect(hosts.feeds[id]?[1].ask?.open == false)
        #expect(hosts.pendingQuestions(for: id).map(\.id.local) == ["second"])
        await connection.update { $0.missions[0].asks.removeFirst() }
        feed = try #require(hosts.feeds[id])
        #expect(feed.map(\.text) == ["Before", "Ship?", "Between", "Why?", "After"])
        #expect(feed[1].ask?.open == false && feed[1].ask?.answer == "Yes")
        #expect(feed[3].ask?.open == true)
        #expect(hosts.openQuestion(for: id)?.id.local == "second")
    }
    @Test func anOpenAskOlderThanTheFirstPageSurfacesOffPageUntilExplicitLoadOlder() async throws {
        try await AppLocale.$timeZoneOverride.withValue(TimeZone(secondsFromGMT: 0)!) {
            try await AppLocale.$override.withValue(Locale(identifier: "en_GB")) {
                let earlier = "2026-10-25T07:00:00Z"
                var entries = try (0..<250).map { try entry(String(format: "e%03d", $0), kind: "message", text: "m\($0)", from: "lead", ts: earlier) }
                entries[120] = try entry("e120", kind: "ask", text: "Old?", from: "lead", question: "old", choices: ["A", "B"], ts: earlier)
                let account = try await started(asks: [.init(question: "old", from: "lead", prompt: "Old?", choices: ["A", "B"])], feeds: ["562": .init(entries: entries, before: nil)])
                let hosts = account.hosts, connection = account.connection(mac), host = try #require(hosts.computer(mac))
                defer { account.finish() }
                await host.loadFeed("562")
                // Initial load fetches only 1 page without unbounded auto-paging; off-page ask surfaces immediately with time == nil.
                #expect(hosts.feeds[id]?.count == 100 && host.feedBefore["562"] == "e150")
                let pending = hosts.pendingQuestions(for: id)
                #expect(pending.count == 1 && pending[0].id.local == "old" && pending[0].isOffPage && pending[0].time == nil)
                // Explicit olderFeed pages in e120 on demand and transitions the pending ask from off-page to loaded.
                await host.olderFeed("562")
                var feed = try #require(hosts.feeds[id])
                #expect(feed.count == 200 && host.feedBefore["562"] == "e050")
                #expect(feed.firstIndex { $0.ask?.question.local == "old" } == 70 && feed[70].ask?.open == true && feed[70].time == "07:00")
                #expect(hosts.pendingQuestions(for: id).first?.feedEventID == feed[70].id)
                await connection.push(.feedAppended(.init(mission: "562", entries: [try entry("e250", kind: "message", text: "Newest", from: "coder", ts: earlier)])))
                #expect(hosts.feeds[id]?.last?.text == "Newest")
                #expect(await hosts.answer(.init(host: mac, local: "old"), choice: "B"))
                feed = try #require(hosts.feeds[id])
                #expect(hosts.openQuestion(for: id) == nil)
                #expect(feed[70].ask?.open == false && feed[70].ask?.answer == "B" && feed.last?.text == "Newest")
            }
        }
    }
    @Test func explicitOlderFeedStopsAtTheStartOfTheFeed() async throws {
        let entries = try (0..<150).map { try entry(String(format: "e%03d", $0), kind: "message", text: "m\($0)", from: "lead") }
        let account = try await started(asks: [.init(question: "lost", from: "lead", prompt: "Lost?", choices: nil)], feeds: ["562": .init(entries: entries, before: nil)])
        let host = try #require(account.hosts.computer(mac))
        defer { account.finish() }
        await host.loadFeed("562")
        #expect(account.hosts.feeds[id]?.count == 100 && host.feedBefore["562"] == "e050")
        await host.olderFeed("562")
        #expect(account.hosts.feeds[id]?.count == 150 && host.feedBefore["562"] == nil)
        #expect(account.hosts.feeds[id]?.contains { $0.ask != nil } == false)
    }
    @Test func aCachedOpenAskCanBeFilledOnDemandWhenReopeningAfterMoreThanOnePage() async throws {
        let ask = try entry("e000", kind: "ask", text: "Old?", from: "lead", question: "old")
        let entries = try [ask] + (1...105).map { try entry(String(format: "e%03d", $0), kind: "message", text: "m\($0)", from: "coder") }
        let account = try await started(asks: [.init(question: "old", from: "lead", prompt: "Old?", choices: ["Yes"])], feeds: ["562": .init(entries: entries, before: nil)])
        let hosts = account.hosts, connection = account.connection(mac), host = try #require(hosts.computer(mac))
        defer { account.finish() }
        await connection.push(.feedAppended(.init(mission: "562", entries: [ask])))
        #expect(hosts.feeds[id]?.count == 1)
        await host.loadFeed("562")
        #expect(host.feedBefore["562"] == "e006")
        await host.olderFeed("562")
        let feed = try #require(hosts.feeds[id])
        #expect(feed.map(\.id.local) == entries.map(\.id))
        #expect(feed[1].text == "m1" && feed.last?.text == "m105")
        #expect(host.feedBefore["562"] == nil)
    }
    @Test func olderHostClosedAskWithoutAnAnswerEntryIsInertAndAnAnswerClosesItBeforeTheOverview() async throws {
        let account = try await started(asks: [.init(question: "q", from: "lead", prompt: "Ship?", choices: ["Yes"])], features: legacyFeatures()), hosts = account.hosts, connection = account.connection(mac)
        defer { account.finish() }
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("a", kind: "ask", text: "Ship?", from: "lead", question: "q"),
            try entry("b", kind: "answer", text: "Yes", from: "human", question: "q")
        ])))
        #expect(hosts.feeds[id]?[0].ask?.open == false && hosts.feeds[id]?[0].ask?.answer == "Yes")
        await connection.update { $0.missions[0].asks = [] }
        await connection.push(.feedAppended(.init(mission: "562", entries: [try entry("c", kind: "ask", text: "Timed out?", from: "lead", question: "gone")])))
        let card = try #require(hosts.feeds[id]?.last?.ask)
        #expect(!card.open && card.answer == nil)
    }
    @Test func nonHumanAnswersProjectAsSignalsAndPartialHumanAnswersTargetTheAsker() async throws {
        let account = try await started(asks: [.init(question: "partial-q", from: "reviewer", prompt: "Ship?", choices: ["Yes"])]), hosts = account.hosts
        defer { account.finish() }
        await account.connection(mac).push(.feedAppended(.init(mission: "562", entries: [
            try entry("a", kind: "ask", text: "Ship?", from: "reviewer", question: "done"),
            try entry("b", kind: "answer", text: "Yes", from: "reviewer", question: "done"),
            try entry("c", kind: "answer", text: "Yes", from: "human", question: "partial-q"),
            try entry("d", kind: "signal", text: "review_requested", from: "coder")
        ])))
        let feed = try #require(hosts.feeds[id])
        #expect(feed.map(\.kind) == ["ASK", "SIGNAL", "ANSWER", "SIGNAL"])
        #expect(feed[0].sender == "reviewer" && feed[0].ask?.open == true && feed[0].ask?.answer == nil)
        #expect(feed[1].sender == "reviewer" && feed[1].text == "respond: Yes" && feed[1].ask == nil)
        #expect(feed[2].sender == "you" && feed[2].recipient?.local == "562-reviewer" && feed[2].text == "Yes")
        #expect(feed[3].kind == "SIGNAL")
    }
    @Test func markdownQuestionsKeepChoicesAndBothAnswerPathsLiteral() async throws {
        let choice = "**Enable** `default`"
        let prompt = "## Release\nEnable `default`?"
        let asks: [Companion.Ask] = [
            .init(question: "choice", from: "coder", prompt: prompt, choices: [choice]),
            .init(question: "free", from: "lead", prompt: "*Why?*", choices: nil)
        ]
        let account = try await started(asks: asks, scripted: true)
        defer { account.finish() }
        let hosts = account.hosts, connection = account.connection(mac)
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("1", kind: "ask", text: prompt, from: "coder", question: "choice", choices: [choice])
        ])))
        let card = try #require(hosts.feed(for: id).first)
        #expect(card.text == prompt && card.ask?.choices == [choice])
        #expect(await hosts.answer(try #require(card.ask?.question), choice: choice))
        guard case .answer(let first) = await connection.messages.last else {
            Issue.record("Missing choice")
            return
        }
        #expect(first.text == choice)
        await connection.update { $0.missions[0].asks.removeFirst() }
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("2", kind: "answer", text: choice, from: "human", question: "choice"),
            try entry("3", kind: "message", text: choice, from: "human")
        ])))
        let feed = hosts.feed(for: id)
        #expect(feed.first?.ask?.answer == choice && feed.first?.ask?.answerChoice == choice)
        #expect(feed.map(\.kind) == ["ASK", nil])
        #expect(feed.map(\.text) == [prompt, choice])
        let composer = MissionComposer()
        let draft = "  # keep this\n\t*exactly*  "
        composer.answer = draft
        #expect(await composer.submit(in: hosts, mission: id))
        guard case .answer(let second) = await connection.messages.last else {
            Issue.record("Missing free-text answer")
            return
        }
        #expect(second.question == "free" && second.text == draft)
    }

    @Test func realHumanMessagesUseThePersonIdentityAndKeepTargets() async throws {
        let account = try await started(asks: []), hosts = account.hosts
        defer { account.finish() }
        await account.connection(mac).push(.feedAppended(.init(mission: "562", entries: [
            try entry("a", kind: "message", text: "Crew post", from: "human"),
            try entry("b", kind: "message", text: "Direct post", from: "human", to: ["reviewer"])
        ])))
        let feed = try #require(hosts.feeds[id])
        #expect(feed.map(\.sender) == ["you", "you"])
        #expect(feed[0].recipient == nil && feed[1].recipient?.local == "562-reviewer")
    }
    @Test func observedAskersSurviveClosureAndDisappearWhenTheMissionDoes() async throws {
        let ask = Companion.Ask(question: "seen", from: "coder", prompt: "Ship?", choices: ["Yes"])
        let partialAsk = Companion.Ask(question: "seen-offpage", from: "reviewer", prompt: "Merge?", choices: ["Yes"])
        let account = try await started(asks: [ask, partialAsk]), hosts = account.hosts, connection = account.connection(mac)
        let host = try #require(hosts.computer(mac))
        defer { account.finish() }
        await connection.push(.feedAppended(.init(mission: "562", entries: [try entry("a", kind: "ask", text: "Ship?", from: "router", question: "seen")])))
        #expect(hosts.feeds[id]?.map(\.ask?.open) == [true])
        await connection.update { $0.missions[0].asks = [] }
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("b", kind: "answer", text: "Yes", from: "human", question: "seen"),
            try entry("c", kind: "answer", text: "Yes", from: "human", question: "seen-offpage")
        ])))
        let feed = try #require(hosts.feeds[id])
        #expect(feed.count == 2)
        #expect(feed[0].sender == "coder" && feed[0].ask?.answer == "Yes")
        #expect(feed[1].sender == "you" && feed[1].recipient?.local == "562-reviewer")
        await connection.state(.reconnecting)
        #expect(host.questionAsker(mission: "562", question: "seen") == "coder")
        await connection.update { $0.missions.removeAll { $0.id == "562" } }
        #expect(host.questionAsker(mission: "562", question: "seen") == nil)
    }
    @Test func unseenHistoricalAsksUseANeutralIdentityAndPartialAnswersStayUntargeted() async throws {
        let account = try await started(asks: []), hosts = account.hosts
        defer { account.finish() }
        await account.connection(mac).push(.feedAppended(.init(mission: "562", entries: [
            try entry("a", kind: "ask", text: "Old ask", from: "router", question: "old-a"),
            try entry("b", kind: "answer", text: "Old answer", from: "human", question: "missing-q"),
            try entry("c", kind: "signal", text: "mission_idle", from: "router")
        ])))
        let feed = try #require(hosts.feeds[id])
        #expect(feed[0].sender == nil && feed[1].sender == "you" && feed[1].recipient == nil)
        #expect(feed.allSatisfy { $0.sender != "router" && $0.sender != "human" })
    }
    @Test func askerMemoryIsMissionScopedAndForgetClearsIt() async throws {
        let account = try await started(asks: [.init(question: "same", from: "lead", prompt: "First", choices: nil)])
        let connection = account.connection(mac), host = try #require(account.hosts.computer(mac))
        defer { account.finish() }
        await connection.update { overview in
            overview.missions[1].asks = [.init(question: "same", from: "reviewer", prompt: "Other", choices: nil)]
        }
        #expect(host.questionAsker(mission: "562", question: "same") == "lead")
        #expect(host.questionAsker(mission: "701", question: "same") == "reviewer")
        host.forget()
        #expect(host.questionAsker(mission: "562", question: "same") == nil)
        #expect(host.questionAsker(mission: "701", question: "same") == nil)
    }

    @Test func legacyMissionGoalRemainsWhenFeedGoalAbsentAndRetiredSignalsFallBackToSignals() async throws {
        let account = try await started(asks: []), hosts = account.hosts
        defer { account.finish() }
        await account.connection(mac).push(.feedAppended(.init(mission: "562", entries: [
            try signalEntry("e1", signal: "mission_goal", payload: .object(["text": .string("Ship legacy cleanly")])),
            try signalEntry("e2", signal: "human_said", payload: .object(["text": .string("Look at Hosts.swift"), "target": .string("coder")])),
            try signalEntry("e3", signal: "ask_lead", payload: .object(["question": .string("Need API key"), "context": .string("CI failed")]), from: "coder"),
            try signalEntry("e4", signal: "mission_goal", payload: .object(["text": .string("   ")]))
        ])))
        let feed = try #require(hosts.feeds[id])
        #expect(feed.map(\.kind) == [nil, "SIGNAL", "SIGNAL", "SIGNAL"])
        #expect(feed[0].sender == "you" && feed[0].text == "Ship legacy cleanly" && feed[0].recipient == nil)
        #expect(feed[1].text == "human_said: Look at Hosts.swift")
        #expect(feed[2].sender == "coder" && feed[2].text == "ask_lead: context: CI failed, question: Need API key")
        #expect(feed[3].text == "mission_goal")
    }

    @Test func missionSignalsRenderReadablePayloadsAndKeepNullCompatibility() async throws {
        let account = try await started(asks: []), hosts = account.hosts
        defer { account.finish() }
        await account.connection(mac).push(.feedAppended(.init(mission: "562", entries: [
            try signalEntry("s01", signal: "feedEntryTooLarge", payload: .object(["message": .string("This feed entry is too large to send. View it on the host.")]), from: "system"),
            try signalEntry("s02", signal: "mission_warning", payload: .object(["message": .string("Rate limit near")]), from: "system"),
            try signalEntry("s03", signal: "ask_lead", payload: .object(["question": .string("Need API key"), "context": .string("CI failed")]), from: "coder"),
            try signalEntry("s04", signal: "mission_start", payload: .object(["title": .string("agy trio")]), from: "runner"),
            try signalEntry("s05", signal: "mission_stopped", payload: .object(["reason": .string("All done")])),
            try signalEntry("s06", signal: "mission_reopened", payload: .object(["status": .string("running")])),
            try signalEntry("s07", signal: "role_joined", payload: .object(["handle": .string("qa"), "runtime": .string("codex")])),
            try signalEntry("s08", signal: "role_removed", payload: .object(["handle": .string("qa")])),
            try signalEntry("s09", signal: "slot_restarted", payload: .object(["handle": .string("coder")])),
            try signalEntry("s10", signal: "session_interrupted", payload: .object(["at": .string("2026-11-13T13:00:00Z"), "session_id": .string("562-coder")]), from: "coder"),
            try signalEntry("s11", signal: "session_interrupted", payload: .object(["reason": .string("Lost PTY")]), from: "system"),
            try signalEntry("s12", signal: "custom_note", payload: .object(["z": .integer(2), "a": .bool(true)]), to: ["coder"]),
            try signalEntry("s13", signal: "scalar_count", payload: .integer(3), from: "coder"),
            try signalEntry("s14", signal: "bare_signal", payload: .null, from: "coder"),
            try signalEntry("s15", signal: "empty_obj", payload: .object([:])),
            try signalEntry("s16", signal: "mission_start", payload: .null, from: "system"),
            try signalEntry("s17", signal: "mission_stopped", payload: .object([:]), from: "system"),
            try signalEntry("s18", signal: "mission_reopened", payload: .string("   "), from: "system"),
            try signalEntry("s19", signal: "session_interrupted", payload: .array([]), from: "coder", to: ["lead"])
        ])))
        let feed = try #require(hosts.feeds[id])
        #expect(feed.allSatisfy { $0.kind == "SIGNAL" })
        #expect(feed.map(\.text) == [
            "This feed entry is too large to send. View it on the host.",
            "Warning: Rate limit near",
            "ask_lead: context: CI failed, question: Need API key",
            "Mission started: agy trio",
            "Mission stopped (reason: All done)",
            "Mission reopened (status: running)",
            "@qa joined (codex)",
            "@qa left",
            "@coder restarted (fresh conversation, brief re-sent)",
            "Interrupted mid-turn (at: 2026-11-13T13:00:00Z, session_id: 562-coder)",
            "Session interrupted (Lost PTY)",
            "custom_note: a: true, z: 2",
            "scalar_count: 3",
            "bare_signal",
            "empty_obj",
            "mission_start",
            "mission_stopped",
            "mission_reopened",
            "session_interrupted"
        ])
        #expect(feed[0].sender == nil && feed[1].sender == nil && feed[2].sender == "coder" && feed[3].sender == nil && feed[13].sender == "coder")
        #expect(feed[11].recipient?.local == "562-coder" && feed[18].sender == "coder" && feed[18].recipient?.local == "562-lead")
    }

    @Test func feedWidthStaysWithinViewportAcrossWideContentAsksAndSignals() async throws {
        let mid = MissionID(host: mac, local: "562")
        let longHandle = String(repeating: "agent_handle_", count: 6)
        let longURL = "https://github.com/example/demo_client/issues/46/" + String(repeating: "segment_", count: 16)
        let unbroken = String(repeating: "W", count: 160)

        let account = try await started(
            asks: [.init(question: "wide-q", from: longHandle, prompt: "Choose " + longURL, choices: ["A_" + unbroken, "B", "C", "D", "E", "F"])],
            feeds: [:]
        )
        let store = account.hosts, connection = account.connection(mac)
        defer { account.finish() }
        await connection.update { ov in
            ov.missions[0].members = [.init(handle: longHandle, session: "562-lead", lead: true),
                                      .init(handle: "coder", session: "562-coder", lead: false)]
        }
        var entries: [Companion.FeedEntry] = [
            try entry("q0", kind: "ask", text: "Choose " + longURL, from: longHandle, question: "wide-q", choices: ["A_" + unbroken, "B", "C", "D", "E", "F"]),
            try entry("m0", kind: "message", text: "Two findings: mission crews keep template_id, and archived missions still list their crew on the crew page.", from: "reviewer", to: ["lead"], ts: "2026-10-26T09:04:00Z"),
            try entry("s0", kind: "signal", text: "signal_" + unbroken, from: longHandle),
            try signalEntry("sg", signal: "mission_goal", payload: .object(["text": .string("Goal " + longURL + " " + unbroken)])),
            try signalEntry("sw", signal: "mission_warning", payload: .object(["message": .string("Warn_" + unbroken)]), to: [longHandle])
        ]
        for i in 1...12 {
            entries.append(try entry("m\(i)", kind: "message", text: "Message \(i) \(longURL) \(unbroken)", from: "coder", to: [longHandle]))
        }
        await connection.push(.feedAppended(.init(mission: "562", entries: entries)))

        let controller = UIHostingController(rootView: ContentView().environment(store))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prev = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; prev?.makeKey() }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        store.path.append(.mission(mid))
        for _ in 0..<50 {
            if let nav = SwipeBackDelegate.shared.navigation,
               nav.viewControllers.count == 2,
               nav.transitionCoordinator == nil {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        window.layoutIfNeeded()

        var scrollViews: [UIScrollView] = []
        var navigation: UINavigationController?
        func collect(_ view: UIView) {
            #expect(view.frame.width <= 393.01, "\(type(of: view)) overflowed width: \(view.frame.width)")
            if let sv = view as? UIScrollView { scrollViews.append(sv) }
            if let nav = view.next as? UINavigationController { navigation = nav }
            for sub in view.subviews { collect(sub) }
        }
        collect(window)

        let feedScroll = try #require(scrollViews.first { $0.frame.height > 400 })
        #expect(feedScroll.frame.width <= 393.01)
        #expect(feedScroll.contentSize.width <= feedScroll.bounds.width + 0.01)
        #expect(!feedScroll.alwaysBounceHorizontal)
        #expect(feedScroll.keyboardDismissMode == .interactive || feedScroll.keyboardDismissMode == .interactiveWithAccessory)

        var checkedAskScroll = false
        for inner in scrollViews where inner !== feedScroll && inner.frame.width > 1 {
            #expect(inner.contentSize.width <= inner.bounds.width + 0.01)
            if inner.frame.height > 100 && inner.frame.height < 400 {
                #expect(inner.keyboardDismissMode == .none)
                checkedAskScroll = true
            }
        }
        #expect(checkedAskScroll)

        let nav = try #require(navigation)
        let pop = try #require(nav.interactivePopGestureRecognizer)
        #expect(nav.viewControllers.count == 2)
        #expect(nav.transitionCoordinator == nil)
        #expect(pop.isEnabled)
        #expect(pop.delegate === SwipeBackDelegate.shared)
        #expect(SwipeBackDelegate.shared.navigation === nav)
        #expect(SwipeBackDelegate.shared.gestureRecognizerShouldBegin(pop))
        #expect(SwipeBackDelegate.shared.gestureRecognizer(pop, shouldBeRequiredToFailBy: feedScroll.panGestureRecognizer))
    }

    @Test func feedPanLeavesHorizontalDragsToMarkdownPanels() {
        let horizontal = CGPoint(x: -24, y: 1)
        let vertical = CGPoint(x: 1, y: -24)
        #expect(!MissionFeedScrollMetrics.shouldBeginFeedPan(translation: horizontal, velocity: .zero))
        #expect(!MissionFeedScrollMetrics.shouldBeginFeedPan(translation: .zero, velocity: CGPoint(x: 120, y: -5)))
        #expect(MissionFeedScrollMetrics.shouldBeginFeedPan(translation: vertical, velocity: .zero))
        #expect(MissionFeedScrollMetrics.shouldBeginFeedPan(translation: .zero, velocity: CGPoint(x: -3, y: 120)))
        #expect(MissionFeedScrollMetrics.shouldBeginFeedPan(translation: .zero, velocity: .zero))
    }

    @Test func markdownRowsConstrainWideBlocksAndKeepTheReadingPosition() async throws {
        let wide = String(repeating: "1234567890", count: 15)
        let markdown = """
        ## Benchmarks
        See [report](https://example.org/results).

        | Query | `Details` |
        | :--- | ---: |
        | 冷启动 🧊 | \(wide) |

        ```bash
        swift run \(wide)
        ```
        """
        let entries = try (0..<40).map { index in
            let body = switch index % 3 {
            case _ where index >= 35: markdown
            case 0: markdown
            case 1: "Message **\(index)** with text that wraps at narrower widths."
            default: "Long token: " + String(repeating: "QA47Workbench", count: 12)
            }
            return try entry(String(format: "e%03d", index), kind: "message", text: body, from: "coder")
        }
        let account = try await started(asks: [], feeds: ["562": .init(entries: entries, before: nil)])
        defer { account.finish() }
        let store = account.hosts
        let controller = UIHostingController(rootView: MissionView(id: id).environment(store).environment(\.uiTextSize, .default))
        controller.traitOverrides.preferredContentSizeCategory = .large
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 375, height: 812)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        controller.view.frame = window.bounds
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(250))
            window.layoutIfNeeded()
        }
        func scrollViews(_ view: UIView) -> [UIScrollView] {
            [view as? UIScrollView].compactMap { $0 } + view.subviews.flatMap(scrollViews)
        }
        try await settle()
        let feed = try #require(scrollViews(window).compactMap { $0 as? UITableView }.first)
        let last = IndexPath(row: 39, section: 0)
        func checkLatest() throws -> CGFloat {
            let row = try #require(feed.cellForRow(at: last))
            let panels = scrollViews(row).filter { $0.contentSize.width > $0.bounds.width + 100 }
            #expect(panels.count == 2)
            for panel in panels {
                #expect(panel.bounds.width <= feed.bounds.width - 70 + 1)
                #expect(panel.bounds.height >= 24)
            }
            #expect(feed.contentSize.width <= feed.bounds.width + 0.5)
            #expect(abs(feed.contentSize.height + feed.adjustedContentInset.bottom - feed.bounds.maxY) < 1)
            #expect(row.bounds.height > 200)
            return row.bounds.height
        }
        let normal = try checkLatest()
        let lastCell = try #require(feed.cellForRow(at: last))
        let initialY = lastCell.convert(lastCell.bounds, to: window).minY
        let first = try #require(feed.indexPathsForVisibleRows?.min())
        try #require(first.row > 1)
        let neighbor = IndexPath(row: first.row - 1, section: 0)
        let initialHeight = feed.contentSize.height
        let measured = feed.rectForRow(at: neighbor).height
        feed.layoutIfNeeded()
        let estimate = try #require(feed.delegate?.tableView?(feed, estimatedHeightForRowAt: neighbor))
        #expect(abs(estimate - measured) < 1)
        #expect(abs(feed.contentSize.height - initialHeight) < 1)
        #expect(abs(lastCell.convert(lastCell.bounds, to: window).minY - initialY) < 1)
        lastCell.invalidateIntrinsicContentSize()
        feed.performBatchUpdates(nil)
        feed.layoutIfNeeded()
        #expect(abs(feed.contentSize.height - initialHeight) < 1)
        #expect(abs(lastCell.convert(lastCell.bounds, to: window).minY - initialY) < 1)
        // The next unmeasured row can still change the content height, but the viewport must stay pinned.
        _ = feed.rectForRow(at: IndexPath(row: first.row - 2, section: 0))
        feed.layoutIfNeeded()
        #expect(abs(feed.contentSize.height - initialHeight) > 1)
        #expect(abs(lastCell.convert(lastCell.bounds, to: window).minY - initialY) < 1)
        let panels = scrollViews(lastCell).filter { $0.contentSize.width > $0.bounds.width + 100 }
        for panel in panels {
            panel.setContentOffset(CGPoint(x: 100, y: 0), animated: false)
            try await settle()
            #expect(abs(panel.contentOffset.x - 100) < 1)
            #expect(abs(lastCell.convert(lastCell.bounds, to: window).minY - initialY) < 1)
        }
        controller.rootView = MissionView(id: id).environment(store).environment(\.uiTextSize, .extraLarge)
        try await settle()
        let large = try checkLatest()
        #expect(large > normal)
        controller.traitOverrides.preferredContentSizeCategory = .extraLarge
        try await settle()
        #expect(try checkLatest() > large)
        controller.traitOverrides.preferredContentSizeCategory = .large
        try await settle()
        #expect(abs(try checkLatest() - large) < 1)
        let anchor = IndexPath(row: 15, section: 0)
        feed.scrollToRow(at: anchor, at: .top, animated: false)
        try await settle()
        feed.contentOffset.y += 34
        let offset = feed.rectForRow(at: anchor).minY - feed.contentOffset.y
        controller.rootView = MissionView(id: id).environment(store).environment(\.uiTextSize, .default)
        try await settle()
        #expect(abs(feed.rectForRow(at: anchor).minY - feed.contentOffset.y - offset) < 1)
        await account.connection(mac).push(.feedAppended(.init(mission: "562", entries: [
            try entry("e040", kind: "message", text: markdown, from: "lead")
        ])))
        try await settle()
        #expect(feed.numberOfRows(inSection: 0) == 41)
        #expect(abs(feed.rectForRow(at: anchor).minY - feed.contentOffset.y - offset) < 1)
        controller.view.frame.size.width = 340
        try await settle()
        #expect(feed.bounds.width == 340)
        #expect(abs(feed.rectForRow(at: anchor).minY - feed.contentOffset.y - offset) < 1)

        for (row, inset) in [(15, 3.0), (16, -5.0)] {
            let leading = IndexPath(row: row, section: 0)
            feed.scrollToRow(at: leading, at: .top, animated: false)
            try await settle()
            feed.contentOffset.y += inset
            try await settle()
            let before = feed.rectForRow(at: leading).minY - feed.contentOffset.y
            let height = feed.rectForRow(at: leading).height
            for size in [UIContentSizeCategory.extraLarge, .large] {
                controller.traitOverrides.preferredContentSizeCategory = size
                try await settle()
                let after = feed.rectForRow(at: leading).minY - feed.contentOffset.y
                #expect(abs(after - before) < 1, "Row \(row) moved from \(before) to \(after) at \(size.rawValue)")
                if size == .extraLarge { #expect(feed.rectForRow(at: leading).height > height) }
            }
        }
    }

    @Test func swipeBackDelegateRulesForNavigationAndScrollViews() throws {
        let root = UIViewController()
        let pushed = UIViewController()
        let nav = UINavigationController(rootViewController: root)
        nav.view.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        nav.view.layoutIfNeeded()
        let scroll = UIScrollView()
        pushed.view.addSubview(scroll)
        let tap = UITapGestureRecognizer()
        scroll.addGestureRecognizer(tap)
        let navPan = UIPanGestureRecognizer()
        nav.view.addGestureRecognizer(navPan)

        let delegate = SwipeBackDelegate()
        delegate.navigation = nav
        let pop = try #require(nav.interactivePopGestureRecognizer)

        // Cannot pop from root; can pop once pushed.
        #expect(!delegate.gestureRecognizerShouldBegin(pop))
        nav.pushViewController(pushed, animated: false)
        nav.view.layoutIfNeeded()
        #expect(delegate.gestureRecognizerShouldBegin(pop))

        // Edge pop wins over descendant pan/scroll recognizers, not non-pan, container, or app edge-back gestures.
        let coordinator = EdgeBackPanCoordinator()
        coordinator.navigation = nav
        coordinator.hostController = pushed
        pushed.view.addGestureRecognizer(coordinator.recognizer)
        #expect(delegate.gestureRecognizer(pop, shouldBeRequiredToFailBy: scroll.panGestureRecognizer))
        #expect(!delegate.gestureRecognizer(pop, shouldBeRequiredToFailBy: tap))
        #expect(!delegate.gestureRecognizer(pop, shouldBeRequiredToFailBy: navPan))
        #expect(!delegate.gestureRecognizer(pop, shouldBeRequiredToFailBy: coordinator.recognizer))
        #expect(!delegate.gestureRecognizer(UIPanGestureRecognizer(), shouldBeRequiredToFailBy: scroll.panGestureRecognizer))

        // App-owned leading-edge back gesture rules: leading-edge band, rightward horizontal pan, commit/cancel thresholds,
        // simultaneous coordination with UIKit pop recognizers (preventing double pop), and UIKit content-pop preservation.
        #expect(EdgeBackPanCoordinator.shouldAllowStart(leadingDistance: 14.07))
        #expect(EdgeBackPanCoordinator.shouldAllowStart(leadingDistance: EdgeBackPanCoordinator.leadingEdgeBand))
        #expect(!EdgeBackPanCoordinator.shouldAllowStart(leadingDistance: 88))
        #expect(EdgeBackPanCoordinator.shouldBegin(
            translation: CGPoint(x: 24, y: 2),
            velocity: CGPoint(x: 900, y: 20),
            leadingDistance: 14.07,
            isRTL: false
        ))
        #expect(!EdgeBackPanCoordinator.shouldBegin(
            translation: CGPoint(x: 4, y: 40),
            velocity: CGPoint(x: 40, y: 600),
            leadingDistance: 14.07,
            isRTL: false
        ))
        #expect(!EdgeBackPanCoordinator.shouldBegin(
            translation: CGPoint(x: -40, y: 0),
            velocity: CGPoint(x: -800, y: 0),
            leadingDistance: 14.07,
            isRTL: false
        ))
        #expect(!EdgeBackPanCoordinator.shouldBegin(
            translation: CGPoint(x: 40, y: 0),
            velocity: CGPoint(x: 800, y: 0),
            leadingDistance: 100,
            isRTL: false
        ))
        #expect(EdgeBackPanCoordinator.shouldBegin(
            translation: CGPoint(x: -30, y: 0),
            velocity: CGPoint(x: -700, y: 10),
            leadingDistance: EdgeBackPanCoordinator.leadingDistance(ofX: 388, inWidth: 402, isRTL: true),
            isRTL: true
        ))
        // Commit rules: fast edge flick, slow full drag, short quick flick commit; reversed cancel and tiny brush stay.
        #expect(EdgeBackPanCoordinator.shouldCommit(translation: CGPoint(x: 350, y: 0), velocity: CGPoint(x: 1500, y: 0), viewWidth: 402, isRTL: false))
        #expect(EdgeBackPanCoordinator.shouldCommit(translation: CGPoint(x: 320, y: 0), velocity: .zero, viewWidth: 402, isRTL: false))
        #expect(EdgeBackPanCoordinator.shouldCommit(translation: CGPoint(x: 36, y: 0), velocity: CGPoint(x: 500, y: 0), viewWidth: 402, isRTL: false))
        #expect(!EdgeBackPanCoordinator.shouldCommit(translation: CGPoint(x: 100, y: 0), velocity: CGPoint(x: -250, y: 0), viewWidth: 402, isRTL: false))
        #expect(!EdgeBackPanCoordinator.shouldCommit(translation: CGPoint(x: 16, y: 0), velocity: CGPoint(x: 80, y: 0), viewWidth: 402, isRTL: false))
        #expect(EdgeBackPanCoordinator.shouldCommit(translation: CGPoint(x: -350, y: 0), velocity: CGPoint(x: -1200, y: 0), viewWidth: 402, isRTL: true))

        #expect(coordinator.gestureRecognizer(coordinator.recognizer, shouldRecognizeSimultaneouslyWith: pop))
        #expect(!coordinator.gestureRecognizer(coordinator.recognizer, shouldRecognizeSimultaneouslyWith: scroll.panGestureRecognizer))
        if #available(iOS 26.0, *), let contentPop = nav.interactiveContentPopGestureRecognizer {
            let originalContentPopDelegate = contentPop.delegate
            delegate.attach(to: nav)
            #expect(contentPop.delegate === originalContentPopDelegate)
            #expect(contentPop.delegate !== delegate)
            #expect(coordinator.gestureRecognizer(coordinator.recognizer, shouldRecognizeSimultaneouslyWith: contentPop))
        }
    }

    @Test func feedProjectionCachesPerMissionAndIgnoresUnrelatedTicks() async throws {
        let mini = MockData.mini
        let account = try await MockAccount([
            .init(id: mac, name: "Mac", overview: MockData.overview(for: mac), feeds: [:], features: legacyFeatures()),
            .init(id: mini, name: "Mini", overview: MockData.overview(for: mini), feeds: [:], features: legacyFeatures())
        ]) {
            MockConnection(overview: $0.overview, feeds: $0.feeds, features: $0.features)
        }.start()
        defer { account.finish() }

        let hosts = account.hosts
        let macHost = try #require(hosts.computer(mac))
        let macConn = account.connection(mac)
        let miniConn = account.connection(mini)

        let m1 = try entry("m1", kind: "message", text: "Hello", from: "lead", ts: "2026-11-11T07:00:00Z")
        let q1 = try entry("q1", kind: "ask", text: "Ship?", from: "lead", question: "release-question", choices: ["Ship alone"], ts: "2026-11-11T07:01:00Z")
        await macConn.push(.feedAppended(.init(mission: "562", entries: [m1, q1])))

        let projection = macHost.feedProjection(for: "562")
        #expect(hosts.feed(for: id) == projection.events)
        #expect(hosts.feeds[id] == projection.events)
        #expect(projection.events.count == 2)
        #expect(projection.events[1].ask?.open == true)

        let baselineRebuilds = projection.rebuildCount
        for _ in 0..<20 {
            _ = hosts.feed(for: id)
            _ = hosts.feeds[id]
        }
        #expect(projection.rebuildCount == baselineRebuilds)

        let invalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = projection.events
        } onChange: {
            invalidated.withLock { $0 = true }
        }

        // Unrelated updates must not rebuild or invalidate mission 562's projection.
        await macConn.status("562-coder", .idle)
        await macConn.event(.latency(42))
        await macConn.push(.feedAppended(.init(mission: "701", entries: [try entry("other-1", kind: "message", text: "Other mission", from: "coder")])))
        await miniConn.push(.feedAppended(.init(mission: "mini-1", entries: [try entry("mini-e1", kind: "message", text: "Other host", from: "lead")])))
        await macConn.update { $0.missions[0].title = "Renamed mission" }
        await macConn.push(.feedAppended(.init(mission: "562", entries: [m1])))

        #expect(projection.rebuildCount == baselineRebuilds)
        #expect(!invalidated.withLock { $0 })

        // Appending to mission 562 invalidates and rebuilds once.
        await macConn.push(.feedAppended(.init(mission: "562", entries: [try entry("m2", kind: "message", text: "Follow up", from: "coder", ts: "2026-11-11T07:02:00Z")])))
        #expect(invalidated.withLock { $0 })
        #expect(projection.rebuildCount == baselineRebuilds + 1)
        #expect(hosts.feed(for: id).count == 3)
        #expect(hosts.feed(for: id).last?.text == "Follow up")

        // Closing the ask in overview invalidates and updates the ask card in place.
        invalidated.withLock { $0 = false }
        let beforeAskCloseRebuilds = projection.rebuildCount
        withObservationTracking {
            _ = projection.events
        } onChange: {
            invalidated.withLock { $0 = true }
        }
        await macConn.update { $0.missions[0].asks = [] }
        #expect(invalidated.withLock { $0 })
        #expect(projection.rebuildCount == beforeAskCloseRebuilds + 1)
        #expect(hosts.feed(for: id)[1].ask?.open == false)
        #expect(projection.openAskIDs.isEmpty)

        // Removing the mission clears asker resolution on cached projections.
        invalidated.withLock { $0 = false }
        withObservationTracking {
            _ = projection.events
        } onChange: {
            invalidated.withLock { $0 = true }
        }
        await macConn.update { $0.missions.removeAll { $0.id == "562" } }
        #expect(invalidated.withLock { $0 })
        #expect(hosts.feed(for: id)[1].sender == nil)

        // Forgetting the host clears cached projections and feeds.
        macHost.forget()
        #expect(projection.events.isEmpty)
        #expect(hosts.feed(for: id).isEmpty)
        #expect(hosts.feeds[id] == nil)
    }

    @Test func largeFeedWithMultipleAsksAndAnswersProjectsAccuratelyInSinglePass() async throws {
        let openAsks: [Companion.Ask] = [
            .init(question: "q-open-1", from: "lead", prompt: "Open choice?", choices: ["Alpha", "Beta"]),
            .init(question: "q-open-2", from: "coder", prompt: "Open free?", choices: nil),
            .init(question: "q-answered-via-router", from: "reviewer", prompt: "Router ask?", choices: ["Yes", "No"])
        ]
        let account = try await started(asks: openAsks, features: legacyFeatures())
        defer { account.finish() }
        let hosts = account.hosts
        let host = try #require(hosts.computer(mac))
        let connection = account.connection(mac)

        var entries: [Companion.FeedEntry] = []
        for i in 0..<260 {
            let ts = String(format: "2026-11-11T07:%02d:%02dZ", i / 60, i % 60)
            let eid = String(format: "e%03d", i)
            switch i {
            case 10:
                entries.append(try entry(eid, kind: "ask", text: "First historical?", from: "coder", question: "q-hist-1", choices: ["One", "Two"], ts: ts))
            case 25:
                entries.append(try entry(eid, kind: "answer", text: "Two", from: "human", question: "q-hist-1", ts: ts))
            case 60:
                entries.append(try entry(eid, kind: "ask", text: "Router ask?", from: "router", question: "q-answered-via-router", choices: ["Yes", "No"], ts: ts))
            case 75:
                entries.append(try entry(eid, kind: "answer", text: "Yes", from: "human", question: "q-answered-via-router", ts: ts))
            case 110:
                entries.append(try entry(eid, kind: "ask", text: "Closed silent?", from: "reviewer", question: "q-closed-silent", choices: ["Ok"], ts: ts))
            case 150:
                entries.append(try entry(eid, kind: "ask", text: "Open choice?", from: "router", question: "q-open-1", choices: ["Alpha", "Beta"], ts: ts))
            case 210:
                entries.append(try entry(eid, kind: "ask", text: "Open free?", from: "coder", question: "q-open-2", choices: nil, ts: ts))
            case _ where i % 20 == 0:
                entries.append(try entry(eid, kind: "signal", text: "checkpoint_\(i)", from: "coder", to: ["lead"], ts: ts))
            default:
                entries.append(try entry(eid, kind: "message", text: "Message \(i)", from: i % 2 == 0 ? "coder" : "lead", to: i % 3 == 0 ? ["reviewer"] : [], ts: ts))
            }
        }

        await connection.push(.feedAppended(.init(mission: "562", entries: entries)))
        let projection = host.feedProjection(for: "562")
        let feed = hosts.feed(for: id)
        // Two human answers (e025, e075) fold into their loaded asks (e010, e060), yielding 258 projected rows.
        #expect(feed.count == 258)

        let hist1 = try #require(feed.first { $0.id.local == "e010" })
        let routerAsk = try #require(feed.first { $0.id.local == "e060" })
        let silentAsk = try #require(feed.first { $0.id.local == "e110" })
        let open1 = try #require(feed.first { $0.id.local == "e150" })
        let open2 = try #require(feed.first { $0.id.local == "e210" })
        #expect(hist1.sender == "coder" && hist1.ask?.open == false && hist1.ask?.answer == "Two")
        #expect(feed.first { $0.id.local == "e025" } == nil)
        #expect(routerAsk.sender == "reviewer" && routerAsk.ask?.open == false && routerAsk.ask?.answer == "Yes")
        #expect(feed.first { $0.id.local == "e075" } == nil)
        #expect(silentAsk.sender == "reviewer" && silentAsk.ask?.open == false && silentAsk.ask?.answer == nil)
        #expect(open1.sender == "lead" && open1.ask?.open == true && open1.ask?.answer == nil)
        #expect(open2.sender == "coder" && open2.ask?.open == true && open2.ask?.choices == [])

        #expect(host.questionAsker(mission: "562", question: "q-hist-1") == "coder")
        #expect(host.questionAsker(mission: "562", question: "q-answered-via-router") == "reviewer")
        #expect(host.questionAsker(mission: "562", question: "q-open-1") == "lead")
        #expect(host.questionAsker(mission: "562", question: "q-open-2") == "coder")

        let rebuilds = projection.rebuildCount
        for _ in 0..<50 {
            #expect(hosts.feed(for: id).count == 258)
        }
        #expect(projection.rebuildCount == rebuilds)
    }

    @Test func scrollPlannerHandlesInitialFollowPrependPostAndHiddenAsks() throws {
        let f: (String) -> FeedID = { FeedID(host: mac, local: $0) }

        // Chronological UITableView coordinates: oldest at -topInset, newest at maxContentOffsetY.
        #expect(MissionFeedScrollMetrics.minContentOffsetY(topInset: 23) == -23)
        #expect(MissionFeedScrollMetrics.maxContentOffsetY(contentHeight: 5000, topInset: 23, bottomInset: 4, boundsHeight: 651) == 4353)
        #expect(MissionFeedScrollMetrics.maxContentOffsetY(contentHeight: 220, topInset: 23, bottomInset: 4, boundsHeight: 651) == -23)
        #expect(MissionFeedScrollMetrics.clampContentOffsetY(-100, contentHeight: 5000, topInset: 23, bottomInset: 4, boundsHeight: 651) == -23)
        #expect(MissionFeedScrollMetrics.clampContentOffsetY(9000, contentHeight: 5000, topInset: 23, bottomInset: 4, boundsHeight: 651) == 4353)
        #expect(MissionFeedScrollMetrics.distanceFromBottom(contentOffsetY: 4353, contentHeight: 5000, topInset: 23, bottomInset: 4, boundsHeight: 651) == 0)
        #expect(MissionFeedScrollMetrics.distanceFromBottom(contentOffsetY: 4273, contentHeight: 5000, topInset: 23, bottomInset: 4, boundsHeight: 651) == 80)
        #expect(MissionFeedScrollMetrics.distanceFromBottom(contentOffsetY: 4272, contentHeight: 5000, topInset: 23, bottomInset: 4, boundsHeight: 651) == 81)
        #expect(MissionFeedScrollMetrics.isNearBottom(contentOffsetY: 4273, contentHeight: 5000, topInset: 23, bottomInset: 4, boundsHeight: 651))
        #expect(!MissionFeedScrollMetrics.isNearBottom(contentOffsetY: 4272, contentHeight: 5000, topInset: 23, bottomInset: 4, boundsHeight: 651))
        #expect(MissionFeedScrollMetrics.isNearBottom(contentOffsetY: -23, contentHeight: 220, topInset: 23, bottomInset: 4, boundsHeight: 651))

        #expect(MissionFeedScrollMetrics.shouldAnimateBottomScroll(requestedAnimated: true, distanceFromBottom: 400, viewportHeight: 651))
        #expect(MissionFeedScrollMetrics.shouldAnimateBottomScroll(requestedAnimated: true, distanceFromBottom: 1302, viewportHeight: 651))
        #expect(!MissionFeedScrollMetrics.shouldAnimateBottomScroll(requestedAnimated: true, distanceFromBottom: 1303, viewportHeight: 651))
        #expect(!MissionFeedScrollMetrics.shouldAnimateBottomScroll(requestedAnimated: false, distanceFromBottom: 100, viewportHeight: 651))
        #expect(!MissionFeedScrollMetrics.shouldAnimateBottomScroll(requestedAnimated: true, distanceFromBottom: 100, viewportHeight: 0))

        // Ask-visibility bounds subtract the 11pt clear cell padding on both top and bottom edges.
        let askCellRect = CGRect(x: 0, y: 1000, width: 393, height: 222) // card occupies 1011...1211
        #expect(!MissionFeedScrollMetrics.isRowContentVisible(rowRect: askCellRect, visibleTop: 1216, visibleBottom: 1878)) // only 6pt bottom padding intersects top edge
        #expect(MissionFeedScrollMetrics.isRowContentVisible(rowRect: askCellRect, visibleTop: 1206, visibleBottom: 1868))  // 5pt of actual card intersects top edge
        #expect(!MissionFeedScrollMetrics.isRowContentVisible(rowRect: askCellRect, visibleTop: 344, visibleBottom: 1006))  // only 6pt top padding intersects bottom edge
        #expect(MissionFeedScrollMetrics.isRowContentVisible(rowRect: askCellRect, visibleTop: 354, visibleBottom: 1016))   // 5pt of actual card intersects bottom edge

        // Bounds resize (keyboard show/hide or composer growth/shrink) keeps bottom-pinned views pinned
        // and keeps scrolled-up views at their current clamped offset.
        #expect(MissionFeedScrollMetrics.reconciledOffsetForBoundsChange(
            currentOffsetY: 4353, contentHeight: 5000, topInset: 23, bottomInset: 4, newBoundsHeight: 331, wasNearBottom: true
        ) == 4673)
        #expect(MissionFeedScrollMetrics.reconciledOffsetForBoundsChange(
            currentOffsetY: 4673, contentHeight: 5000, topInset: 23, bottomInset: 4, newBoundsHeight: 651, wasNearBottom: true
        ) == 4353)
        #expect(MissionFeedScrollMetrics.reconciledOffsetForBoundsChange(
            currentOffsetY: 1200, contentHeight: 5000, topInset: 23, bottomInset: 4, newBoundsHeight: 331, wasNearBottom: false
        ) == 1200)
        #expect(MissionFeedScrollMetrics.reconciledOffsetForBoundsChange(
            currentOffsetY: 4600, contentHeight: 5000, topInset: 23, bottomInset: 4, newBoundsHeight: 651, wasNearBottom: false
        ) == 4353)

        // List items and per-row height estimation.
        let shortMsg = DemoFeedEvent(id: f("m1"), sender: "coder", recipient: nil, kind: nil, text: "Hello", time: "07:00", ask: nil)
        let tallBody = (1...120).map { "Line \($0) of long message wrapping cleanly." }.joined(separator: "\n")
        let tallMsg = DemoFeedEvent(id: f("m2"), sender: "coder", recipient: nil, kind: nil, text: tallBody, time: "07:01", ask: nil)
        let sig = DemoFeedEvent(id: f("s1"), sender: "coder", recipient: nil, kind: "SIGNAL", text: "checkpoint", time: "07:02", ask: nil)
        let manyChoiceAsk = DemoFeedEvent(
            id: f("a1"), sender: "lead", recipient: nil, kind: "ASK", text: "Pick one?", time: "07:03",
            ask: .init(question: .init(host: mac, local: "q"), choices: ["1", "2", "3", "4", "5", "6"], open: true, answer: nil)
        )
        #expect(MissionFeedListLayout.items(for: [shortMsg, tallMsg], hasEarlier: false) == [.event(f("m1")), .event(f("m2"))])
        #expect(MissionFeedListLayout.items(for: [shortMsg, tallMsg], hasEarlier: true) == [.loadEarlier, .event(f("m1")), .event(f("m2"))])
        let shortEst = MissionFeedRowHeightEstimator.estimate(for: shortMsg, contentWidth: 393, bodyFontSize: 15, metaFontSize: 12, avatarSize: 28, choiceMinHeight: 40, askScrollHeight: 280)
        let tallEst = MissionFeedRowHeightEstimator.estimate(for: tallMsg, contentWidth: 393, bodyFontSize: 15, metaFontSize: 12, avatarSize: 28, choiceMinHeight: 40, askScrollHeight: 280)
        let sigEst = MissionFeedRowHeightEstimator.estimate(for: sig, contentWidth: 393, bodyFontSize: 15, metaFontSize: 12, avatarSize: 28, choiceMinHeight: 40, askScrollHeight: 280)
        let askEst = MissionFeedRowHeightEstimator.estimate(for: manyChoiceAsk, contentWidth: 393, bodyFontSize: 15, metaFontSize: 12, avatarSize: 28, choiceMinHeight: 40, askScrollHeight: 280)
        #expect(shortEst >= 56 && shortEst < 120)
        #expect(tallEst > 2000)
        #expect(sigEst >= MissionFeedRowHeightEstimator.minimumRowHeight && sigEst < 90)
        #expect(askEst > 320)

        var planner = MissionFeedScrollPlanner(lastSnapshot: MissionFeedSnapshot(firstID: nil, lastID: nil, count: 0))

        // Initial load jumps directly to the bottom without animation.
        #expect(planner.handleFeedChange(to: .init(firstID: f("e100"), lastID: f("e199"), count: 100)) == .scrollToBottom(animated: false))
        #expect(planner.isNearBottom)

        // Automatic missing-open-ask prepend while sitting at bottom keeps bottom pinned.
        #expect(planner.handleFeedChange(to: .init(firstID: f("e050"), lastID: f("e199"), count: 150)) == .scrollToBottom(animated: false))
        #expect(planner.isNearBottom)

        // Live append while near bottom follows with animation.
        #expect(planner.handleFeedChange(to: .init(firstID: f("e050"), lastID: f("e200"), count: 151)) == .scrollToBottom(animated: true))

        // Scrolled up: chronological live append inserts at the bottom and needs no offset adjustment.
        planner.updateIsNearBottom(false)
        #expect(planner.handleFeedChange(to: .init(firstID: f("e050"), lastID: f("e201"), count: 152)) == .none)

        // Manual prepend preserves the visible anchor, clearing explicitPrependPending and keeping isNearBottom false;
        // an interleaved live append before the older page lands keeps explicitPrependPending armed.
        planner.beginExplicitPrepend()
        #expect(planner.handleFeedChange(to: .init(firstID: f("e050"), lastID: f("e202"), count: 153)) == .none)
        #expect(planner.explicitPrependPending)
        #expect(planner.handleFeedChange(to: .init(firstID: f("e000"), lastID: f("e202"), count: 203)) == .preservePrependAnchor)
        #expect(!planner.explicitPrependPending)
        #expect(!planner.isNearBottom)

        // Explicit Load earlier messages on a short feed where isNearBottom is true clears near-bottom and preserves anchor.
        planner.updateIsNearBottom(true)
        planner.beginExplicitPrepend()
        #expect(planner.handleFeedChange(to: .init(firstID: f("a000-prev"), lastID: f("e202"), count: 213)) == .preservePrependAnchor)
        #expect(!planner.explicitPrependPending)
        #expect(!planner.isNearBottom)

        // Failed or empty prepend cancels cleanly; changed firstID leaves flag for onChange.
        planner.beginExplicitPrepend()
        planner.cancelExplicitPrependIfUnchanged(previousFirstID: f("a000-prev"), currentFirstID: f("a000-prev"))
        #expect(!planner.explicitPrependPending)
        planner.beginExplicitPrepend()
        planner.cancelExplicitPrependIfUnchanged(previousFirstID: f("a000-prev"), currentFirstID: f("a000-older"))
        #expect(planner.explicitPrependPending)
        planner.explicitPrependPending = false

        // Confirmed post with echo already arrived scrolls to bottom and immediately retires pendingFollowAfterSend.
        #expect(planner.confirmSendSuccess(echoAlreadyArrived: true) == .scrollToBottom(animated: true))
        #expect(!planner.pendingFollowAfterSend)
        #expect(planner.isNearBottom)

        // Confirmed post with delayed echo arms follow until the echo lands.
        planner.userDidNavigateAwayFromBottom()
        #expect(planner.confirmSendSuccess(echoAlreadyArrived: false) == .scrollToBottom(animated: true))
        #expect(planner.pendingFollowAfterSend)
        #expect(planner.handleFeedChange(to: .init(firstID: f("a000-prev"), lastID: f("e204"), count: 215)) == .scrollToBottom(animated: true))
        #expect(!planner.pendingFollowAfterSend)

        // Drag start cancels pendingFollowAfterSend without clobbering isNearBottom until dragged away.
        planner.userDidNavigateAwayFromBottom()
        #expect(planner.confirmSendSuccess(echoAlreadyArrived: false) == .scrollToBottom(animated: true))
        planner.cancelPendingFollowAfterSend()
        #expect(!planner.pendingFollowAfterSend && planner.isNearBottom)
        planner.userDidNavigateAwayFromBottom()
        #expect(planner.handleFeedChange(to: .init(firstID: f("a000-prev"), lastID: f("e205"), count: 216)) == .none)

        // Simultaneous prepend + append while scrolled up preserves the visible anchor rather than snapping to bottom.
        #expect(planner.handleFeedChange(to: .init(firstID: f("z000"), lastID: f("e206"), count: 221)) == .preservePrependAnchor)

        // Active scroll suppresses bottom follow on live append while still preserving anchor if older rows prepend.
        planner.updateIsNearBottom(true)
        #expect(planner.handleFeedChange(to: .init(firstID: f("z000"), lastID: f("e207"), count: 222), isUserScrolling: true) == .none)
        #expect(planner.handleFeedChange(to: .init(firstID: f("z000-old"), lastID: f("e207"), count: 272), isUserScrolling: true) == .preservePrependAnchor)

        // Confirmed send supersedes an outstanding Load earlier pagination intent whether older page and delayed echo
        // arrive together in one snapshot, older page first then echo, or echo first then older page.
        planner.updateIsNearBottom(false)
        planner.beginExplicitPrepend()
        #expect(planner.explicitPrependPending)
        #expect(planner.confirmSendSuccess(echoAlreadyArrived: false) == .scrollToBottom(animated: true))
        #expect(!planner.explicitPrependPending && planner.pendingFollowAfterSend && planner.isNearBottom)
        #expect(planner.handleFeedChange(to: .init(firstID: f("z001"), lastID: f("e209"), count: 323)) == .scrollToBottom(animated: true))
        #expect(!planner.explicitPrependPending && !planner.pendingFollowAfterSend && planner.isNearBottom)

        planner.updateIsNearBottom(false)
        planner.beginExplicitPrepend()
        #expect(planner.confirmSendSuccess(echoAlreadyArrived: false) == .scrollToBottom(animated: true))
        #expect(planner.handleFeedChange(to: .init(firstID: f("z002"), lastID: f("e209"), count: 373)) == .scrollToBottom(animated: false))
        #expect(planner.pendingFollowAfterSend && planner.isNearBottom)
        #expect(planner.handleFeedChange(to: .init(firstID: f("z002"), lastID: f("e210"), count: 374)) == .scrollToBottom(animated: true))
        #expect(!planner.pendingFollowAfterSend && planner.isNearBottom)

        planner.updateIsNearBottom(false)
        planner.beginExplicitPrepend()
        #expect(planner.confirmSendSuccess(echoAlreadyArrived: false) == .scrollToBottom(animated: true))
        #expect(planner.handleFeedChange(to: .init(firstID: f("z002"), lastID: f("e211"), count: 375)) == .scrollToBottom(animated: true))
        #expect(!planner.pendingFollowAfterSend && planner.isNearBottom)
        #expect(planner.handleFeedChange(to: .init(firstID: f("z003"), lastID: f("e211"), count: 425)) == .scrollToBottom(animated: false))
        #expect(planner.isNearBottom)

        // Interior chronological insertion (both endpoint IDs unchanged, count increased) keeps pinned feeds at bottom
        // and preserves the reading anchor when scrolled up or actively scrolling.
        #expect(planner.handleFeedChange(to: .init(firstID: f("z003"), lastID: f("e211"), count: 426)) == .scrollToBottom(animated: false))
        #expect(planner.handleFeedChange(to: .init(firstID: f("z003"), lastID: f("e211"), count: 427), isUserScrolling: true) == .preservePrependAnchor)
        planner.updateIsNearBottom(false)
        #expect(planner.handleFeedChange(to: .init(firstID: f("z003"), lastID: f("e211"), count: 428)) == .preservePrependAnchor)

        // In-place update does not scroll.
        #expect(planner.handleFeedChange(to: .init(firstID: f("z003"), lastID: f("e211"), count: 428)) == .none)

        // Hidden open ask selects the oldest off-screen open ask, skips visible or closed asks.
        let closedAsk = DemoFeedEvent(id: f("k0"), sender: "lead", recipient: nil, kind: "ASK", text: "Closed", time: "07:00", ask: .init(question: .init(host: mac, local: "q0"), choices: ["Yes"], open: false, answer: "Yes"))
        let openFirst = DemoFeedEvent(id: f("k1"), sender: "lead", recipient: nil, kind: "ASK", text: "First?", time: "07:01", ask: .init(question: .init(host: mac, local: "q1"), choices: ["Yes"], open: true, answer: nil))
        let openSecond = DemoFeedEvent(id: f("k2"), sender: "coder", recipient: nil, kind: "ASK", text: "Second?", time: "07:02", ask: .init(question: .init(host: mac, local: "q2"), choices: ["No"], open: true, answer: nil))
        let list = [closedAsk, openFirst, openSecond]
        #expect(MissionFeedScrollPlanner.hiddenOpenAsk(in: list, visibleAsks: [])?.id == f("k1"))
        #expect(MissionFeedScrollPlanner.hiddenOpenAsk(in: list, visibleAsks: [f("k1")])?.id == f("k2"))
        #expect(MissionFeedScrollPlanner.hiddenOpenAsk(in: list, visibleAsks: [f("k1"), f("k2")]) == nil)
    }

    @Test func largeFeedVirtualizesOffScreenRowsKeepsWidthBoundsAndDoesNotSnapWhenScrolledUp() async throws {
        let mid = MissionID(host: mac, local: "562")
        let longHandle = String(repeating: "agent_handle_", count: 6)
        let longURL = "https://github.com/example/demo_client/issues/80/" + String(repeating: "segment_", count: 16)
        let unbroken = String(repeating: "W", count: 140)

        var allEntries: [Companion.FeedEntry] = []
        for i in 0..<320 {
            let ts = String(format: "2026-11-11T%02d:%02d:%02dZ", 7 + (i / 3600), (i / 60) % 60, i % 60)
            let eid = String(format: "e%03d", i)
            if i == 125 {
                allEntries.append(try entry(eid, kind: "ask", text: "Early open ask " + longURL, from: longHandle, question: "early-open", choices: ["Yes_" + unbroken, "No"], ts: ts))
            } else if i >= 130 && i <= 250 && i % 10 == 0 {
                let qid = "hist-\(i)"
                allEntries.append(try entry(eid, kind: "ask", text: "Historical ask \(i) " + longURL, from: "coder", question: qid, choices: ["A", "B", "C"], ts: ts))
            } else if i % 15 == 0 {
                allEntries.append(try entry(eid, kind: "signal", text: "signal_\(i)_" + unbroken, from: longHandle, ts: ts))
            } else {
                let body = i > 300
                    ? "Recent message \(i) \(longURL) \(unbroken)\nLine 2 of recent message."
                    : "Message \(i)\nSecond line of feed entry \(i) with enough text to wrap across multiple lines."
                allEntries.append(try entry(eid, kind: "message", text: body, from: i % 2 == 0 ? "coder" : longHandle, to: [longHandle], ts: ts))
            }
        }

        let account = try await started(
            asks: [.init(question: "early-open", from: longHandle, prompt: "Early open ask " + longURL, choices: ["Yes_" + unbroken, "No"])],
            feeds: ["562": .init(entries: allEntries, before: nil)]
        )
        let store = account.hosts
        let host = try #require(store.computer(mac))
        let connection = account.connection(mac)
        defer { account.finish() }

        await connection.update { ov in
            ov.missions[0].members = [
                .init(handle: longHandle, session: "562-lead", lead: true),
                .init(handle: "coder", session: "562-coder", lead: false)
            ]
        }

        let controller = UIHostingController(rootView: ContentView().environment(store))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prev = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; prev?.makeKey() }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))

        store.path.append(.mission(mid))
        for _ in 0..<80 {
            if let nav = SwipeBackDelegate.shared.navigation,
               nav.viewControllers.count == 2,
               nav.transitionCoordinator == nil,
               host.feeds["562"]?.count == 100 {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()

        // Initial load fetches only page 1 (no unbounded auto-paging); explicit olderFeed brings the buried ask on-page.
        #expect(host.feeds["562"]?.count == 100)
        #expect(host.feedBefore["562"] == "e220")
        await host.olderFeed("562")
        try await Task.sleep(for: .milliseconds(300))
        window.layoutIfNeeded()

        #expect(host.feeds["562"]?.count == 200)
        #expect(host.feedBefore["562"] == "e120")

        var scrollViews: [UIScrollView] = []
        var navigation: UINavigationController?
        func collect(_ view: UIView) {
            #expect(view.frame.width <= 393.01, "\(type(of: view)) overflowed width: \(view.frame.width)")
            if let sv = view as? UIScrollView { scrollViews.append(sv) }
            if let nav = view.next as? UINavigationController { navigation = nav }
            for sub in view.subviews { collect(sub) }
        }
        collect(window)

        let feedScroll = try #require(scrollViews.first { $0.frame.height > 400 })
        #expect(feedScroll.frame.width <= 393.01)
        #expect(feedScroll.contentSize.width <= feedScroll.bounds.width + 0.01)
        #expect(!feedScroll.alwaysBounceHorizontal)
        for inner in scrollViews where inner !== feedScroll && inner.frame.width > 1 {
            #expect(inner.contentSize.width <= inner.bounds.width + 0.01)
        }

        // Opened anchored at chronological bottom.
        let initialMaxY = max(-feedScroll.adjustedContentInset.top, feedScroll.contentSize.height + feedScroll.adjustedContentInset.bottom - feedScroll.bounds.height)
        #expect(feedScroll.contentSize.height > feedScroll.bounds.height * 3)
        #expect(abs(feedScroll.contentOffset.y - initialMaxY) < 40, "contentSize=\(feedScroll.contentSize) offset=\(feedScroll.contentOffset) inset=\(feedScroll.adjustedContentInset) bounds=\(feedScroll.bounds)")

        // Cell reuse / virtualization: inspect realized CALayer sublayers inside feedScroll without touching
        // accessibilityElements on feedScroll. UITableView only realizes the visible bottom viewport; the off-screen middle stays unrealized.
        var realizedContentLayers = 0
        var realizedInOffscreenMiddle = 0
        var realizedNearBottom = 0
        let middleStart: CGFloat = 1000
        let middleEnd = feedScroll.contentSize.height - feedScroll.bounds.height - 1000
        #expect(middleEnd > middleStart + 1000)
        func inspectRealizedLayers(_ layer: CALayer) {
            let sublayers = layer.sublayers ?? []
            if sublayers.isEmpty, layer.contents != nil, layer.bounds.width > 10, layer.bounds.height > 1, layer.bounds.height < feedScroll.bounds.height {
                let rectInScroll = layer.convert(layer.bounds, to: feedScroll.layer)
                realizedContentLayers += 1
                if rectInScroll.minY > middleStart && rectInScroll.maxY < middleEnd {
                    realizedInOffscreenMiddle += 1
                }
                if rectInScroll.maxY > feedScroll.contentSize.height - feedScroll.bounds.height - 200 {
                    realizedNearBottom += 1
                }
            }
            for sub in sublayers { inspectRealizedLayers(sub) }
        }
        inspectRealizedLayers(feedScroll.layer)
        #expect(realizedNearBottom > 0, "Expected realized content layers near the visible bottom viewport")
        #expect(realizedInOffscreenMiddle < 60, "Expected off-screen middle rows of 200-entry feed to stay unrealized, found \(realizedInOffscreenMiddle) layers")
        #expect(realizedContentLayers < 160, "Expected lazy realization far below 200 eager rows, found \(realizedContentLayers) content layers")

        // Sticky pending bar is present in the top chrome outside the scroll view for the virtualized off-screen open ask.
        var chromeLabels: [String] = []
        var chromeVisited: Set<ObjectIdentifier> = []
        func collectChromeLabels(from root: Any) {
            if let view = root as? UIView, view === feedScroll { return }
            let object = root as AnyObject
            guard chromeVisited.insert(ObjectIdentifier(object)).inserted else { return }
            if let element = root as? NSObject {
                if let label = element.accessibilityLabel, !label.isEmpty {
                    chromeLabels.append(label)
                }
                if let children = element.accessibilityElements {
                    for child in children { collectChromeLabels(from: child) }
                }
            }
            if let view = root as? UIView {
                for sub in view.subviews { collectChromeLabels(from: sub) }
            }
        }
        collectChromeLabels(from: window)
        #expect(chromeLabels.contains("Jump to question"), "Sticky bar Jump action should appear for virtualized off-screen open ask; labels=\(chromeLabels)")

        // Swipe-back remains active on the virtualized feed: #46 edge pop plus scoped app-owned edge-back gesture,
        // while leaving UIKit's interactiveContentPopGestureRecognizer untouched.
        let nav = try #require(navigation)
        let pop = try #require(nav.interactivePopGestureRecognizer)
        #expect(pop.delegate === SwipeBackDelegate.shared)
        #expect(pop.isEnabled)
        #expect(SwipeBackDelegate.shared.gestureRecognizerShouldBegin(pop))
        #expect(SwipeBackDelegate.shared.gestureRecognizer(pop, shouldBeRequiredToFailBy: feedScroll.panGestureRecognizer))
        #expect(nav.topViewController?.view.gestureRecognizers?.contains(where: { $0 is EdgeBackPanGestureRecognizer }) == true)
        #expect(nav.view.gestureRecognizers?.contains(where: { $0 is EdgeBackPanGestureRecognizer }) != true)
        if #available(iOS 26.0, *), let contentPop = nav.interactiveContentPopGestureRecognizer {
            #expect(contentPop.delegate !== SwipeBackDelegate.shared)
        }

        // Consecutive live appends while anchored at the bottom keep following the newest message.
        for suffix in [320, 321] {
            await connection.push(.feedAppended(.init(mission: "562", entries: [
                try entry("e\(suffix)", kind: "message", text: "Live bottom follow \(suffix)\nLine 2\nLine 3\nLine 4", from: "coder", ts: "2026-11-11T08:00:0\(suffix - 320)Z")
            ])))
            try await Task.sleep(for: .milliseconds(350))
            window.layoutIfNeeded()
            let maxY = max(-feedScroll.adjustedContentInset.top, feedScroll.contentSize.height + feedScroll.adjustedContentInset.bottom - feedScroll.bounds.height)
            #expect(abs(feedScroll.contentOffset.y - maxY) < 40, "Follow \(suffix) drifted: offset=\(feedScroll.contentOffset.y) maxY=\(maxY)")
        }

        // Scroll up into older history and verify live append keeps exact offset without snapping back to bottom.
        let maxYBeforeScrollUp = max(-feedScroll.adjustedContentInset.top, feedScroll.contentSize.height + feedScroll.adjustedContentInset.bottom - feedScroll.bounds.height)
        feedScroll.setContentOffset(CGPoint(x: 0, y: max(0, maxYBeforeScrollUp - 1400)), animated: false)
        feedScroll.delegate?.scrollViewDidScroll?(feedScroll)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(250))
        let offsetAfterScrollUp = feedScroll.contentOffset.y
        #expect(maxYBeforeScrollUp - offsetAfterScrollUp > feedScroll.bounds.height)

        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("e322", kind: "message", text: "Live append while scrolled up", from: "coder", ts: "2026-11-11T08:01:00Z")
        ])))
        try await Task.sleep(for: .milliseconds(300))
        window.layoutIfNeeded()
        let maxYAfterAppend = max(-feedScroll.adjustedContentInset.top, feedScroll.contentSize.height + feedScroll.adjustedContentInset.bottom - feedScroll.bounds.height)
        #expect(abs(feedScroll.contentOffset.y - offsetAfterScrollUp) < 2, "Scrolled-up live append shifted offset: before=\(offsetAfterScrollUp) after=\(feedScroll.contentOffset.y)")
        #expect(maxYAfterAppend - feedScroll.contentOffset.y > feedScroll.bounds.height, "Scrolled-up live append snapped back to bottom: offset=\(feedScroll.contentOffset.y) maxY=\(maxYAfterAppend)")

        // Prepending older entries while scrolled up shifts contentOffset by inserted height without snapping to top or bottom.
        let offsetBeforePrepend = feedScroll.contentOffset.y
        await host.olderFeed("562")
        try await Task.sleep(for: .milliseconds(300))
        window.layoutIfNeeded()
        #expect(host.feeds["562"]?.count == 303)
        let maxYAfterPrepend = max(-feedScroll.adjustedContentInset.top, feedScroll.contentSize.height + feedScroll.adjustedContentInset.bottom - feedScroll.bounds.height)
        #expect(feedScroll.contentOffset.y > offsetBeforePrepend + 500, "Expected prepend to advance contentOffset by prepended height: before=\(offsetBeforePrepend) after=\(feedScroll.contentOffset.y)")
        #expect(feedScroll.contentOffset.y > feedScroll.bounds.height && maxYAfterPrepend - feedScroll.contentOffset.y > feedScroll.bounds.height)

        // Returning to chronological bottom resumes live follow.
        feedScroll.setContentOffset(CGPoint(x: 0, y: maxYAfterPrepend), animated: false)
        feedScroll.delegate?.scrollViewDidScroll?(feedScroll)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("e323", kind: "message", text: "Resumed live follow\nLine 2\nLine 3", from: "coder", ts: "2026-11-11T08:02:00Z")
        ])))
        try await Task.sleep(for: .milliseconds(350))
        window.layoutIfNeeded()
        let maxYAfterResume = max(-feedScroll.adjustedContentInset.top, feedScroll.contentSize.height + feedScroll.adjustedContentInset.bottom - feedScroll.bounds.height)
        #expect(abs(feedScroll.contentOffset.y - maxYAfterResume) < 40, "Resumed live follow drifted: offset=\(feedScroll.contentOffset.y) maxY=\(maxYAfterResume)")
    }

    @Test func variableHeightPrependPreservesVisibleRowAndScreenYAcrossUserMovement() async throws {
        let mid = MissionID(host: mac, local: "562")
        let sixChoices = ["One", "Two", "Three", "Four", "Five", "Six"]
        var allEntries: [Companion.FeedEntry] = []
        for i in 0..<300 {
            let ts = String(format: "2026-11-11T%02d:%02d:%02dZ", 7 + (i / 3600), (i / 60) % 60, i % 60)
            let eid = String(format: "e%03d", i)
            if i == 200 {
                // First entry of page 1 (sits directly beneath "Load earlier messages").
                allEntries.append(try entry(eid, kind: "ask", text: "Top anchor ask", from: "lead", question: "q-top", choices: sixChoices, ts: ts))
            } else if i == 220 {
                // Mid-feed anchor entry with a distinct >5-choice inner scroll view.
                allEntries.append(try entry(eid, kind: "ask", text: "Mid anchor ask", from: "coder", question: "q-mid", choices: sixChoices, ts: ts))
            } else {
                let extraLines = (i % 5 == 0) ? "\n" + Array(repeating: "Variable height paragraph line for entry \(i).", count: 6).joined(separator: "\n") : ""
                allEntries.append(try entry(eid, kind: "message", text: "Entry \(i)\(extraLines)", from: i % 2 == 0 ? "coder" : "lead", ts: ts))
            }
        }

        let account = try await started(asks: [], features: legacyFeatures(), feeds: ["562": .init(entries: allEntries, before: nil)])
        let store = account.hosts
        let host = try #require(store.computer(mac))
        let connection = account.connection(mac)
        defer { account.finish() }

        let controller = UIHostingController(rootView: ContentView().environment(store))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prev = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; prev?.makeKey() }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))

        store.path.append(.mission(mid))
        for _ in 0..<80 {
            if let nav = SwipeBackDelegate.shared.navigation,
               nav.viewControllers.count == 2,
               nav.transitionCoordinator == nil,
               host.feeds["562"]?.count == 100 {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()

        func allScrollViews() -> [UIScrollView] {
            var found: [UIScrollView] = []
            func walk(_ view: UIView) {
                if let sv = view as? UIScrollView { found.append(sv) }
                for sub in view.subviews { walk(sub) }
            }
            walk(window)
            return found
        }

        let feedScroll = try #require(allScrollViews().first { $0.frame.height > 400 })

        // 1. Scroll up to chronological top beneath "Load earlier messages":
        // e200's >5-choice ask scroll view must keep its screen Y across prepend.
        feedScroll.setContentOffset(CGPoint(x: 0, y: -feedScroll.adjustedContentInset.top), animated: false)
        feedScroll.delegate?.scrollViewDidScroll?(feedScroll)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        window.layoutIfNeeded()
        let locatedTopAsk = try #require(
            allScrollViews().first(where: { sv in
                guard sv !== feedScroll, sv.frame.height > 100, sv.frame.height < 400 else { return false }
                let rect = sv.convert(sv.bounds, to: window)
                return rect.minY > 120 && rect.maxY < 760
            }),
            "Expected e200 ask card near visual top"
        )
        let topScreenYBefore = locatedTopAsk.convert(locatedTopAsk.bounds, to: window).minY
        #expect(topScreenYBefore > 120, "Top ask card should sit beneath header + Load earlier messages; got \(topScreenYBefore)")

        await host.olderFeed("562")
        try await Task.sleep(for: .milliseconds(350))
        window.layoutIfNeeded()
        #expect(host.feeds["562"]?.count == 200)

        let topAskScrollAfter = try #require(allScrollViews().first { $0 !== feedScroll && $0.frame.height > 100 && $0.frame.height < 400 })
        let topScreenYAfter = topAskScrollAfter.convert(topAskScrollAfter.bounds, to: window).minY
        #expect(abs(topScreenYAfter - topScreenYBefore) < 8, "Top row lost its screen Y across prepend: before=\(topScreenYBefore) after=\(topScreenYAfter) feedOffset=\(feedScroll.contentOffset) feedSize=\(feedScroll.contentSize) askFrameInFeed=\(topAskScrollAfter.convert(topAskScrollAfter.bounds, to: feedScroll))")

        // 2. Mid-feed movement while olderFeed is in flight: step downward toward newer rows to locate e220,
        // hold olderFeed, shift scroll position mid-flight, release, and verify e220 keeps its screen Y.
        var midAskScroll: UIScrollView?
        let baseY = feedScroll.contentOffset.y
        for step in 1...18 {
            let maxY = max(-feedScroll.adjustedContentInset.top, feedScroll.contentSize.height + feedScroll.adjustedContentInset.bottom - feedScroll.bounds.height)
            let y = min(maxY, baseY + CGFloat(step) * 260)
            feedScroll.setContentOffset(CGPoint(x: 0, y: y), animated: false)
            feedScroll.delegate?.scrollViewDidScroll?(feedScroll)
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            let candidate = allScrollViews().first { sv in
                guard sv !== feedScroll, sv.frame.height > 100, sv.frame.height < 400 else { return false }
                let rect = sv.convert(sv.bounds, to: window)
                return rect.minY > 180 && rect.maxY < 760
            }
            if let candidate, y - baseY > 600 {
                midAskScroll = candidate
                break
            }
        }
        let locatedMidAsk = try #require(midAskScroll, "Expected to bring mid-feed ask e220 into view")

        await connection.hold("feed")
        let prependTask = Task { await host.olderFeed("562") }
        for _ in 0..<200 where await connection.held == nil { await Task.yield() }

        // User moves several rows while the relay request is in flight.
        feedScroll.setContentOffset(CGPoint(x: 0, y: feedScroll.contentOffset.y + 80), animated: false)
        feedScroll.delegate?.scrollViewDidScroll?(feedScroll)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        window.layoutIfNeeded()

        let midScreenYBefore = locatedMidAsk.convert(locatedMidAsk.bounds, to: window).minY
        await connection.release()
        await prependTask.value
        try await Task.sleep(for: .milliseconds(350))
        window.layoutIfNeeded()
        #expect(host.feeds["562"]?.count == 300)

        let midAskAfter = try #require(allScrollViews().first { sv in
            sv !== feedScroll && sv.frame.height > 100 && sv.frame.height < 400
        })
        let midScreenYAfter = midAskAfter.convert(midAskAfter.bounds, to: window).minY
        #expect(abs(midScreenYAfter - midScreenYBefore) < 8, "Mid-feed row lost its post-movement screen Y across prepend: before=\(midScreenYBefore) after=\(midScreenYAfter)")

        // 3. Live append while scrolled up inserts at the bottom and leaves e220's screen Y untouched.
        let midScreenYBeforeLiveAppend = midAskAfter.convert(midAskAfter.bounds, to: window).minY
        let multiLineAppend = (1...12).map { "Live scrolled-up append line \($0) while reading e220." }.joined(separator: "\n")
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("e300", kind: "message", text: multiLineAppend, from: "coder", ts: "2026-11-11T08:00:00Z")
        ])))
        try await Task.sleep(for: .milliseconds(400))
        window.layoutIfNeeded()
        let midAskAfterLiveAppend = try #require(allScrollViews().first { sv in
            sv !== feedScroll && sv.frame.height > 100 && sv.frame.height < 400
        })
        let midScreenYAfterLiveAppend = midAskAfterLiveAppend.convert(midAskAfterLiveAppend.bounds, to: window).minY
        #expect(abs(midScreenYAfterLiveAppend - midScreenYBeforeLiveAppend) < 2, "Mid-feed row shifted across scrolled-up live append: before=\(midScreenYBeforeLiveAppend) after=\(midScreenYAfterLiveAppend)")
    }

    @Test func visibleAskArrivingBeforeOverviewHidesJumpPillUntilScrolledOffScreen() async throws {
        let mid = MissionID(host: mac, local: "562")
        var entries: [Companion.FeedEntry] = []
        for i in 0..<50 {
            let ts = String(format: "2026-11-11T07:%02d:00Z", i)
            entries.append(try entry(String(format: "e%03d", i), kind: "message", text: "History \(i)\nSecond line of message \(i)", from: "coder", ts: ts))
        }
        let account = try await started(asks: [], features: legacyFeatures(), feeds: ["562": .init(entries: entries, before: nil)])
        let store = account.hosts
        let host = try #require(store.computer(mac))
        let connection = account.connection(mac)
        defer { account.finish() }

        let controller = UIHostingController(rootView: ContentView().environment(store))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prev = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; prev?.makeKey() }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))

        store.path.append(.mission(mid))
        for _ in 0..<80 {
            if let nav = SwipeBackDelegate.shared.navigation,
               nav.viewControllers.count == 2,
               nav.transitionCoordinator == nil,
               host.feeds["562"]?.count == 50 {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()

        var foundScroll: UIScrollView?
        func findFeedScroll(_ view: UIView) {
            if let sv = view as? UIScrollView, sv.frame.height > 400 { foundScroll = sv; return }
            for sub in view.subviews where foundScroll == nil { findFeedScroll(sub) }
        }
        findFeedScroll(window)
        let feedScroll = try #require(foundScroll)

        func hasJumpPill() -> Bool {
            var visited: Set<ObjectIdentifier> = []
            func walk(_ root: Any) -> Bool {
                if let view = root as? UIView, view === feedScroll { return false }
                let obj = root as AnyObject
                guard visited.insert(ObjectIdentifier(obj)).inserted else { return false }
                if let element = root as? NSObject {
                    if let id = element.value(forKey: "accessibilityIdentifier") as? String, id == "mission.askJump" {
                        return true
                    }
                    if let children = element.accessibilityElements {
                        for child in children where walk(child) { return true }
                    }
                }
                if let view = root as? UIView {
                    for sub in view.subviews where walk(sub) { return true }
                }
                return false
            }
            return walk(window)
        }

        // 1. Feed entry arrives BEFORE overview opens it, so it initially renders closed while visible at bottom.
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("e050", kind: "ask", text: "Late overview ask?", from: "lead", question: "late-ask", choices: ["Ship", "Hold"], ts: "2026-11-11T08:00:00Z")
        ])))
        try await Task.sleep(for: .milliseconds(350))
        window.layoutIfNeeded()
        #expect(store.feed(for: mid).last?.ask?.open == false)
        #expect(!hasJumpPill())

        // 2. Overview arrives later and opens the ask in place while the card stays visible on screen: jump pill must stay hidden.
        await connection.update { overview in
            overview.missions[0].asks = [.init(question: "late-ask", from: "lead", prompt: "Late overview ask?", choices: ["Ship", "Hold"])]
        }
        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()
        #expect(store.feed(for: mid).last?.ask?.open == true)
        #expect(!hasJumpPill(), "Jump pill must not appear for an ask card already visible on screen")

        // 3. Scrolling the ask card off-screen upward into history reveals the jump pill.
        feedScroll.setContentOffset(CGPoint(x: 0, y: -feedScroll.adjustedContentInset.top), animated: false)
        feedScroll.delegate?.scrollViewDidScroll?(feedScroll)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()
        #expect(hasJumpPill(), "Jump pill should appear once the open ask scrolls off-screen")
    }

    @Test func confirmedSendFollowHandlesFailedInterleavedAppendAndDelayedEcho() async throws {
        let account = try await started(asks: [], scripted: true)
        let hosts = account.hosts
        let host = try #require(hosts.computer(mac))
        let connection = account.connection(mac)
        defer { account.finish() }

        let initial = try entry("e001", kind: "message", text: "Start", from: "lead", ts: "2026-11-11T07:00:00Z")
        await connection.push(.feedAppended(.init(mission: "562", entries: [initial])))

        var planner = MissionFeedScrollPlanner(lastSnapshot: MissionFeedSnapshot(events: hosts.feed(for: id)))
        planner.userDidNavigateAwayFromBottom()

        // 1. Failed post interleaved with a live agent append must never arm follow or snap to bottom.
        let composer = MissionComposer()
        composer.message = "Will fail"
        let preFailLastID = host.feedProjection(for: "562").events.last?.id
        await connection.hold("post")
        let failedSubmit = Task { await composer.submit(in: hosts, mission: id) }
        for _ in 0..<200 where await connection.held == nil { await Task.yield() }

        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("e002", kind: "message", text: "Agent chatter while post pending", from: "coder", ts: "2026-11-11T07:01:00Z")
        ])))
        #expect(planner.handleFeedChange(to: MissionFeedSnapshot(events: hosts.feed(for: id))) == .none)
        #expect(!planner.pendingFollowAfterSend)

        await connection.release(failure: .init(code: "failed", message: "Try again"))
        #expect(await failedSubmit.value == false)
        #expect(composer.message == "Will fail")
        #expect(!MissionFeedScrollPlanner.hasHumanEcho(in: hosts.feed(for: id), after: preFailLastID))
        #expect(!planner.isNearBottom && !planner.pendingFollowAfterSend)

        // 2. Confirmed post whose echo arrives AFTER acknowledgement (with another agent message in between):
        // scrolls on confirmation, keeps follow armed for the delayed echo, then retires it once echo lands.
        composer.message = "Confirmed delayed echo"
        let preDelayLastID = host.feedProjection(for: "562").events.last?.id
        #expect(await composer.submit(in: hosts, mission: id) == true)
        let echoArrivedAtAck = MissionFeedScrollPlanner.hasHumanEcho(in: hosts.feed(for: id), after: preDelayLastID)
        #expect(!echoArrivedAtAck)
        #expect(planner.confirmSendSuccess(echoAlreadyArrived: echoArrivedAtAck) == .scrollToBottom(animated: true))
        #expect(planner.pendingFollowAfterSend)

        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("e003", kind: "message", text: "Confirmed delayed echo", from: "human", ts: "2026-11-11T07:02:00Z")
        ])))
        #expect(MissionFeedScrollPlanner.hasHumanEcho(in: hosts.feed(for: id), after: preDelayLastID))
        #expect(planner.handleFeedChange(to: MissionFeedSnapshot(events: hosts.feed(for: id))) == .scrollToBottom(animated: true))
        #expect(!planner.pendingFollowAfterSend)

        // 3. Confirmed post with delayed echo where user deliberately scrolls back up before echo lands:
        // user navigation cancels pendingFollowAfterSend so the late echo does not snap them back down.
        planner.userDidNavigateAwayFromBottom()
        composer.message = "User scrolls away"
        let preCancelLastID = host.feedProjection(for: "562").events.last?.id
        #expect(await composer.submit(in: hosts, mission: id) == true)
        #expect(!MissionFeedScrollPlanner.hasHumanEcho(in: hosts.feed(for: id), after: preCancelLastID))
        #expect(planner.confirmSendSuccess(echoAlreadyArrived: false) == .scrollToBottom(animated: true))
        #expect(planner.pendingFollowAfterSend)

        planner.userDidNavigateAwayFromBottom()
        #expect(!planner.pendingFollowAfterSend && !planner.isNearBottom)
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("e004", kind: "message", text: "User scrolls away", from: "human", ts: "2026-11-11T07:03:00Z")
        ])))
        #expect(planner.handleFeedChange(to: MissionFeedSnapshot(events: hosts.feed(for: id))) == .none)

        // 4. Confirmed post whose echo already landed alongside a fast agent reply retires pendingFollowAfterSend immediately.
        planner.userDidNavigateAwayFromBottom()
        composer.message = "Fast echo"
        let preFastLastID = host.feedProjection(for: "562").events.last?.id
        await connection.hold("post")
        let fastSubmit = Task { await composer.submit(in: hosts, mission: id) }
        for _ in 0..<200 where await connection.held == nil { await Task.yield() }
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("e005", kind: "message", text: "Fast echo", from: "human", ts: "2026-11-11T07:04:00Z"),
            try entry("e006", kind: "message", text: "Immediate agent reply", from: "coder", ts: "2026-11-11T07:04:01Z")
        ])))
        await connection.release()
        #expect(await fastSubmit.value == true)
        let fastEchoAlreadyArrived = MissionFeedScrollPlanner.hasHumanEcho(in: hosts.feed(for: id), after: preFastLastID)
        #expect(fastEchoAlreadyArrived)
        #expect(planner.confirmSendSuccess(echoAlreadyArrived: fastEchoAlreadyArrived) == .scrollToBottom(animated: true))
        #expect(!planner.pendingFollowAfterSend)
    }

    @Test func viewportHeightRowsPreserveScreenPositionAcrossPrepend() async throws {
        let mid = MissionID(host: mac, local: "562")
        // ~31 lines at 15pt body type + message header ≈ 666pt (matching the ~666pt feed viewport height on a 393×852 iPhone).
        let viewportHeightBody = (1...31).map { "Line \($0) of repeated output." }.joined(separator: "\n")
        let sixChoices = ["One", "Two", "Three", "Four", "Five", "Six"]

        var allEntries: [Companion.FeedEntry] = []
        for i in 0..<220 {
            let ts = String(format: "2026-11-11T%02d:%02d:%02dZ", 7 + (i / 3600), (i / 60) % 60, i % 60)
            let eid = String(format: "e%03d", i)
            if i == 120 || i == 121 {
                // Adjacent identical probe asks let us compute the exact ask row height and therefore the exact height of e122/e123.
                allEntries.append(try entry(eid, kind: "ask", text: "Probe ask \(i)", from: "lead", question: "vh-probe-\(i)", choices: sixChoices, ts: ts))
            } else if i == 122 || i == 123 {
                allEntries.append(try entry(eid, kind: "message", text: "VH \(i)\n\(viewportHeightBody)", from: "coder", ts: ts))
            } else if i == 124 {
                // Probe ask right below e123 whose inner UIScrollView acts as a coordinate probe.
                allEntries.append(try entry(eid, kind: "ask", text: "Probe ask 124", from: "lead", question: "vh-probe-124", choices: sixChoices, ts: ts))
            } else {
                let extra = (i % 4 == 0) ? "\n" + Array(repeating: "Prepended variable line \(i).", count: 5).joined(separator: "\n") : ""
                allEntries.append(try entry(eid, kind: "message", text: "Msg \(i)\(extra)", from: "lead", ts: ts))
            }
        }

        let account = try await started(asks: [], features: legacyFeatures(), feeds: ["562": .init(entries: allEntries, before: nil)])
        let store = account.hosts
        let host = try #require(store.computer(mac))
        defer { account.finish() }

        let controller = UIHostingController(rootView: ContentView().environment(store))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prev = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; prev?.makeKey() }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))

        store.path.append(.mission(mid))
        for _ in 0..<80 {
            if let nav = SwipeBackDelegate.shared.navigation,
               nav.viewControllers.count == 2,
               nav.transitionCoordinator == nil,
               host.feeds["562"]?.count == 100 {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()

        func allScrollViews() -> [UIScrollView] {
            var found: [UIScrollView] = []
            func walk(_ view: UIView) {
                if let sv = view as? UIScrollView { found.append(sv) }
                for sub in view.subviews { walk(sub) }
            }
            walk(window)
            return found
        }

        func collectProbeAskYs(from startY: CGFloat, stepDelta: CGFloat, steps: Int = 18, maxContentY: CGFloat? = nil, stopAfter limit: Int? = nil) async throws -> [CGFloat] {
            var foundYs: [CGFloat] = []
            for step in 0...steps {
                let maxY = max(0, feedScroll.contentSize.height + feedScroll.adjustedContentInset.bottom - feedScroll.bounds.height)
                let y = min(maxY, max(-feedScroll.adjustedContentInset.top, startY + CGFloat(step) * stepDelta))
                feedScroll.setContentOffset(CGPoint(x: 0, y: y), animated: false)
                feedScroll.delegate?.scrollViewDidScroll?(feedScroll)
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(60))
                for sv in allScrollViews() where sv !== feedScroll && sv.frame.height > 100 && sv.frame.height < 400 {
                    let rectInWindow = sv.convert(sv.bounds, to: window)
                    guard rectInWindow.minY > 80 && rectInWindow.minY < 780 else { continue }
                    let contentY = sv.convert(sv.bounds, to: feedScroll).minY
                    if let maxContentY, contentY >= maxContentY { continue }
                    if !foundYs.contains(where: { abs($0 - contentY) < 40 }) {
                        foundYs.append(contentY)
                    }
                }
                if let limit, foundYs.count >= limit { break }
            }
            return foundYs.sorted()
        }

        let feedScroll = try #require(allScrollViews().first { $0.frame.height > 400 })
        let containerHeight = feedScroll.bounds.height - feedScroll.adjustedContentInset.top - feedScroll.adjustedContentInset.bottom

        // In chronological order, e120/e121/e122/e123/e124 sit near the top of page 1:
        // ascending content Y order is e120, e121, then two viewport-height rows (e122, e123), then e124.
        let topStart = -feedScroll.adjustedContentInset.top
        let probesBefore = try await collectProbeAskYs(from: topStart, stepDelta: 240, steps: 14, stopAfter: 3)
        #expect(probesBefore.count == 3, "Expected 3 probe asks (e120, e121, e124), got \(probesBefore)")
        let askRowStride = probesBefore[1] - probesBefore[0] // e121 - e120 == askRowHeight + 22
        let twoVHRowsStride = (probesBefore[2] - probesBefore[1]) - askRowStride // 2 * (vhRowHeight + 22)
        let measuredVHRowHeight = twoVHRowsStride / 2 - 22
        #expect(abs(measuredVHRowHeight - containerHeight) < 32, "Expected viewport-height rows (|H - V| < 32), got H=\(measuredVHRowHeight) V=\(containerHeight)")

        let probe124YBefore = probesBefore[2]
        // Position ~1050pt above e124 inside the viewport-height rows e122/e123 so only viewport-height rows are visible.
        let targetOffsetBefore = probe124YBefore - 1050
        let distanceToProbeBefore = probe124YBefore - targetOffsetBefore
        #expect(distanceToProbeBefore > 900)

        feedScroll.setContentOffset(CGPoint(x: 0, y: targetOffsetBefore), animated: false)
        feedScroll.delegate?.scrollViewDidScroll?(feedScroll)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()

        // 1. Prepend inserts 100 older rows above e120 and preserves exact screen position inside the viewport-height rows.
        await host.olderFeed("562")
        try await Task.sleep(for: .milliseconds(400))
        window.layoutIfNeeded()
        #expect(host.feeds["562"]?.count == 200)

        let offsetAfterPrepend = feedScroll.contentOffset.y
        #expect(offsetAfterPrepend > targetOffsetBefore + 500, "Expected prepend to shift offset by inserted older rows")
        let probesForward = try await collectProbeAskYs(from: offsetAfterPrepend + 240, stepDelta: 240, steps: 10, stopAfter: 1)
        let probe124YAfter = try #require(probesForward.first, "Expected to locate probe ask e124 below offsetAfterPrepend=\(offsetAfterPrepend)")
        let distanceToProbeAfter = probe124YAfter - offsetAfterPrepend
        #expect(abs(distanceToProbeAfter - distanceToProbeBefore) < 16, "Viewport-height row jumped across prepend: beforeDist=\(distanceToProbeBefore) afterDist=\(distanceToProbeAfter) offsetAfter=\(offsetAfterPrepend) probe124YAfter=\(probe124YAfter) H=\(measuredVHRowHeight) V=\(containerHeight)")

        // Return to offsetAfterPrepend and verify scrolled-up live append at the bottom leaves offset completely untouched.
        feedScroll.setContentOffset(CGPoint(x: 0, y: offsetAfterPrepend), animated: false)
        feedScroll.delegate?.scrollViewDidScroll?(feedScroll)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))

        let connection = account.connection(mac)
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("e220", kind: "message", text: "Live append while viewing viewport-height rows\nLine 2\nLine 3\nLine 4", from: "coder", ts: "2026-11-11T08:00:00Z")
        ])))
        try await Task.sleep(for: .milliseconds(400))
        window.layoutIfNeeded()
        #expect(abs(feedScroll.contentOffset.y - offsetAfterPrepend) < 2, "Viewport-height row shifted across scrolled-up live append: before=\(offsetAfterPrepend) after=\(feedScroll.contentOffset.y)")
    }

    @Test func largeBottomSafeAreaResumesLiveFollowAfterReturningToBottom() async throws {
        let mid = MissionID(host: mac, local: "562")
        var entries: [Companion.FeedEntry] = []
        for i in 0..<80 {
            let ts = String(format: "2026-11-11T07:%02d:%02dZ", i / 60, i % 60)
            entries.append(try entry(String(format: "e%03d", i), kind: "message", text: "Message \(i)\nSecond line of message \(i).", from: i % 2 == 0 ? "coder" : "lead", ts: ts))
        }
        let account = try await started(asks: [], feeds: ["562": .init(entries: entries, before: nil)])
        let store = account.hosts
        let host = try #require(store.computer(mac))
        let connection = account.connection(mac)
        defer { account.finish() }

        // Match iPhone 17 Pro dimensions and safe-area insets so adjustedContentInset.bottom (> 80pt)
        // exercises real bottom-threshold detection without double-counting the composer + home indicator inset.
        let controller = UIHostingController(rootView: ContentView().environment(store))
        controller.additionalSafeAreaInsets = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prev = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; prev?.makeKey() }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))

        store.path.append(.mission(mid))
        for _ in 0..<80 {
            if let nav = SwipeBackDelegate.shared.navigation,
               nav.viewControllers.count == 2,
               nav.transitionCoordinator == nil,
               host.feeds["562"]?.count == 80 {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()

        var scrollViews: [UIScrollView] = []
        func walk(_ view: UIView) {
            if let sv = view as? UIScrollView { scrollViews.append(sv) }
            for sub in view.subviews { walk(sub) }
        }
        walk(window)
        let feedScroll = try #require(scrollViews.first { $0 is UITableView })
        // Composer tray sits beneath the feed above the home indicator, keeping visual bottom clearance cleanly on the bottom.
        let feedFrameInWindow = feedScroll.convert(feedScroll.bounds, to: window)
        #expect(feedFrameInWindow.maxY < window.bounds.height - 80, "Expected feed viewport above composer + home indicator, got \(feedFrameInWindow)")
        assertFeedRenderedAtBottom(feedScroll, in: window, expectedLastText: "Second line of message 79.", context: "largeSafeAreaInitial")

        // Scroll up away from visual bottom and confirm live append holds position.
        let maxYBeforeUp = max(-feedScroll.adjustedContentInset.top, feedScroll.contentSize.height + feedScroll.adjustedContentInset.bottom - feedScroll.bounds.height)
        feedScroll.setContentOffset(CGPoint(x: 0, y: max(0, maxYBeforeUp - 600)), animated: false)
        feedScroll.delegate?.scrollViewDidScroll?(feedScroll)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(200))

        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("e080", kind: "message", text: "Off-screen append while scrolled up", from: "coder", ts: "2026-11-11T08:00:00Z")
        ])))
        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()
        let maxYAfterUpAppend = max(-feedScroll.adjustedContentInset.top, feedScroll.contentSize.height + feedScroll.adjustedContentInset.bottom - feedScroll.bounds.height)
        #expect(maxYAfterUpAppend - feedScroll.contentOffset.y > 400, "Scrolled-up append should not snap to bottom: offset=\(feedScroll.contentOffset.y) maxY=\(maxYAfterUpAppend)")

        // Return to visual bottom and confirm consecutive live appends auto-follow.
        feedScroll.setContentOffset(CGPoint(x: 0, y: maxYAfterUpAppend), animated: false)
        feedScroll.delegate?.scrollViewDidScroll?(feedScroll)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(250))

        for suffix in [81, 82] {
            await connection.push(.feedAppended(.init(mission: "562", entries: [
                try entry(String(format: "e%03d", suffix), kind: "message", text: "Bottom follow marker \(suffix)\nLine 2\nLine 3", from: "coder", ts: String(format: "2026-11-11T08:00:%02dZ", suffix - 80))
            ])))
            try await Task.sleep(for: .milliseconds(350))
            window.layoutIfNeeded()
            assertFeedRenderedAtBottom(feedScroll, in: window, expectedLastText: "Bottom follow marker \(suffix)", context: "largeSafeAreaFollow-\(suffix)")
        }
    }

    @Test func swipeBackScopeLeavesUIKitContentPopUntouchedAcrossDestinations() async throws {
        let mid = MissionID(host: mac, local: "562")
        let account = try await started(asks: [], feeds: ["562": .init(entries: [
            try entry("e001", kind: "message", text: "Hello", from: "coder", ts: "2026-11-11T07:00:00Z")
        ], before: nil)])
        let store = account.hosts
        defer { account.finish() }

        let controller = UIHostingController(rootView: ContentView().environment(store))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prev = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; prev?.makeKey() }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))

        func findNav(_ view: UIView) -> UINavigationController? {
            if let nav = view.next as? UINavigationController { return nav }
            for sub in view.subviews { if let nav = findNav(sub) { return nav } }
            return nil
        }

        // Capture UIKit's default content-pop delegate before visiting any hidden-bar screen.
        store.path.append(.settings)
        for _ in 0..<80 {
            if let nav = findNav(window), nav.viewControllers.count == 2, nav.transitionCoordinator == nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let nav = try #require(findNav(window))
        let originalContentPopDelegate: (any UIGestureRecognizerDelegate)?
        if #available(iOS 26.0, *) {
            originalContentPopDelegate = nav.interactiveContentPopGestureRecognizer?.delegate
        } else {
            originalContentPopDelegate = nil
        }
        #expect(nav.topViewController?.view.gestureRecognizers?.contains(where: { $0 is EdgeBackPanGestureRecognizer }) != true)

        // Pop Settings, push MissionView: scoped EdgeBackPanGestureRecognizer attaches to MissionView's host view,
        // while UIKit keeps its own interactiveContentPopGestureRecognizer delegate.
        store.path.removeAll()
        for _ in 0..<80 {
            if nav.viewControllers.count == 1, nav.transitionCoordinator == nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        store.path.append(.mission(mid))
        for _ in 0..<80 {
            if nav.viewControllers.count == 2, nav.transitionCoordinator == nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        window.layoutIfNeeded()

        let missionHostView = try #require(nav.topViewController?.view)
        #expect(missionHostView.gestureRecognizers?.contains(where: { $0 is EdgeBackPanGestureRecognizer }) == true)
        #expect(nav.view.gestureRecognizers?.contains(where: { $0 is EdgeBackPanGestureRecognizer }) != true)
        if #available(iOS 26.0, *), let contentPop = nav.interactiveContentPopGestureRecognizer {
            #expect(contentPop.delegate === originalContentPopDelegate)
            #expect(contentPop.delegate !== SwipeBackDelegate.shared)
        }

        // Programmatic pop (the same call EdgeBackPanCoordinator performs on commit) exits MissionView and detaches the gesture.
        nav.popViewController(animated: false)
        for _ in 0..<80 {
            if nav.viewControllers.count == 1, store.path.isEmpty { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        window.layoutIfNeeded()
        #expect(nav.viewControllers.count == 1)
        #expect(store.path.isEmpty)
        #expect(missionHostView.gestureRecognizers?.contains(where: { $0 is EdgeBackPanGestureRecognizer }) != true)

        // Re-opening native Settings sees no app-owned edge gesture and UIKit still owns content pop.
        store.path.append(.settings)
        for _ in 0..<80 {
            if nav.viewControllers.count == 2, nav.transitionCoordinator == nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        window.layoutIfNeeded()
        #expect(nav.topViewController?.view.gestureRecognizers?.contains(where: { $0 is EdgeBackPanGestureRecognizer }) != true)
        if #available(iOS 26.0, *), let contentPop = nav.interactiveContentPopGestureRecognizer {
            #expect(contentPop.delegate === originalContentPopDelegate)
            #expect(contentPop.delegate !== SwipeBackDelegate.shared)
        }
    }

    private enum TallFeedOpenCase: String, CaseIterable, CustomTestStringConvertible {
        case immediate
        case held
        case reopen
        case reopenExtreme

        var testDescription: String { rawValue }
    }

    private struct FeedBottomInspection {
        let visibleLayerCount: Int
        let lowestVisibleWindowMaxY: CGFloat
        let viewportTop: CGFloat
        let viewportBottom: CGFloat
        let contentOffsetY: CGFloat
        let topInset: CGFloat
        let maxY: CGFloat
        let contentHeight: CGFloat
        let visibleViewportInWindow: CGRect
        let expectedLastFrameInWindow: CGRect?
        let expectedLastHasVisibleLayer: Bool

        var hasVisibleLayersInViewport: Bool { visibleLayerCount > 0 }
        var lowestLayerAtBottom: Bool { lowestVisibleWindowMaxY > 0 && abs(visibleViewportInWindow.maxY - lowestVisibleWindowMaxY) < 40 }
        var offsetAtBottom: Bool { abs(maxY - contentOffsetY) < 40 }
        var expectedLastAtViewportBottom: Bool {
            guard let frame = expectedLastFrameInWindow,
                  frame.width > 10,
                  frame.height > 1 else { return false }
            let clipped = frame.intersection(visibleViewportInWindow)
            return !clipped.isNull
                && clipped.height > 1
                && abs(visibleViewportInWindow.maxY - frame.maxY) < 40
                && expectedLastHasVisibleLayer
        }
        var isRenderedAtBottom: Bool {
            hasVisibleLayersInViewport && lowestLayerAtBottom && offsetAtBottom && expectedLastAtViewportBottom
        }
    }

    private func inspectFeedBottom(
        _ feed: UIScrollView,
        in window: UIWindow,
        expectedLastText: String
    ) -> FeedBottomInspection {
        func hasVisibleAncestors(_ layer: CALayer, in root: CALayer) -> Bool {
            var current: CALayer? = layer
            while let candidate = current, candidate !== root {
                if candidate.isHidden || candidate.opacity < 0.01 { return false }
                current = candidate.superlayer
            }
            return current === root
        }

        let topInset = feed.adjustedContentInset.top
        let viewportTop = feed.contentOffset.y + topInset
        let viewportBottom = feed.contentOffset.y + feed.bounds.height - feed.adjustedContentInset.bottom
        let maxY = max(-topInset, feed.contentSize.height + feed.adjustedContentInset.bottom - feed.bounds.height)
        let visibleRectInFeed = CGRect(
            x: feed.contentOffset.x + feed.adjustedContentInset.left,
            y: viewportTop,
            width: feed.bounds.width - feed.adjustedContentInset.left - feed.adjustedContentInset.right,
            height: feed.bounds.height - topInset - feed.adjustedContentInset.bottom
        )
        let visibleViewportInWindow = feed.convert(visibleRectInFeed, to: window)

        // Snapshot visible CALayers BEFORE touching accessibility so VoiceOver traversal cannot materialize hidden rows.
        var visibleLayerCount = 0
        var lowestVisibleWindowMaxY: CGFloat = -1
        var visibleLayerRectsInWindow: [CGRect] = []
        func inspectLayers(_ layer: CALayer) {
            let sublayers = layer.sublayers ?? []
            if sublayers.isEmpty,
               layer.contents != nil,
               layer.bounds.width > 10,
               layer.bounds.height > 1,
               hasVisibleAncestors(layer, in: feed.layer) {
                let rectInFeed = layer.convert(layer.bounds, to: feed.layer)
                if rectInFeed.maxY > viewportTop, rectInFeed.minY < viewportBottom {
                    let rectInWindow = feed.convert(rectInFeed, to: window)
                    visibleLayerCount += 1
                    visibleLayerRectsInWindow.append(rectInWindow)
                    lowestVisibleWindowMaxY = max(lowestVisibleWindowMaxY, rectInWindow.maxY)
                }
            }
            for sub in sublayers { inspectLayers(sub) }
        }
        inspectLayers(feed.layer)

        var expectedLastFrameInWindow: CGRect?
        var visited: Set<ObjectIdentifier> = []
        func findLastTextElement(_ node: Any) {
            if node is UITextView { return }
            let object = node as AnyObject
            guard visited.insert(ObjectIdentifier(object)).inserted else { return }
            if let element = node as? NSObject {
                if let label = element.accessibilityLabel, label.contains(expectedLastText) {
                    let frameInWindow = window.convert(element.accessibilityFrame, from: nil)
                    if frameInWindow.width > 10, frameInWindow.height > 1 {
                        if let existing = expectedLastFrameInWindow {
                            if frameInWindow.maxY > existing.maxY { expectedLastFrameInWindow = frameInWindow }
                        } else {
                            expectedLastFrameInWindow = frameInWindow
                        }
                    }
                }
                if let children = element.accessibilityElements {
                    for child in children { findLastTextElement(child) }
                } else {
                    let count = element.accessibilityElementCount()
                    if count != NSNotFound && count > 0 {
                        for index in 0..<count {
                            if let child = element.accessibilityElement(at: index) {
                                findLastTextElement(child)
                            }
                        }
                    }
                }
            }
            if let view = node as? UIView {
                for sub in view.subviews { findLastTextElement(sub) }
            }
        }
        findLastTextElement(window)

        let expectedLastHasVisibleLayer: Bool
        if let expectedLastFrameInWindow {
            let clipped = expectedLastFrameInWindow.intersection(visibleViewportInWindow)
            expectedLastHasVisibleLayer = !clipped.isNull
                && visibleLayerRectsInWindow.contains { $0.intersects(clipped) }
        } else {
            expectedLastHasVisibleLayer = false
        }

        return FeedBottomInspection(
            visibleLayerCount: visibleLayerCount,
            lowestVisibleWindowMaxY: lowestVisibleWindowMaxY,
            viewportTop: viewportTop,
            viewportBottom: viewportBottom,
            contentOffsetY: feed.contentOffset.y,
            topInset: topInset,
            maxY: maxY,
            contentHeight: feed.contentSize.height,
            visibleViewportInWindow: visibleViewportInWindow,
            expectedLastFrameInWindow: expectedLastFrameInWindow,
            expectedLastHasVisibleLayer: expectedLastHasVisibleLayer
        )
    }

    private func assertFeedRenderedAtBottom(
        _ feed: UIScrollView,
        in window: UIWindow,
        expectedLastText: String,
        context: String
    ) {
        let result = inspectFeedBottom(feed, in: window, expectedLastText: expectedLastText)
        #expect(
            result.hasVisibleLayersInViewport,
            "[\(context)] blank viewport: offset=\(result.contentOffsetY) topInset=\(result.topInset) maxY=\(result.maxY) contentHeight=\(result.contentHeight) viewport=[\(result.viewportTop)..\(result.viewportBottom)]"
        )
        #expect(
            result.lowestLayerAtBottom,
            "[\(context)] lowest visible layer not at viewport bottom: lowestWindowMaxY=\(result.lowestVisibleWindowMaxY) viewportWindowMaxY=\(result.visibleViewportInWindow.maxY) gap=\(result.visibleViewportInWindow.maxY - result.lowestVisibleWindowMaxY) contentHeight=\(result.contentHeight)"
        )
        #expect(
            result.offsetAtBottom,
            "[\(context)] offset not at bottom end: offset=\(result.contentOffsetY) topInset=\(result.topInset) maxY=\(result.maxY) contentHeight=\(result.contentHeight)"
        )
        #expect(
            result.expectedLastAtViewportBottom,
            "[\(context)] expected last event '\(expectedLastText)' not drawn at viewport bottom: lastFrame=\(String(describing: result.expectedLastFrameInWindow)) visibleViewport=\(result.visibleViewportInWindow) hasVisibleLayer=\(result.expectedLastHasVisibleLayer)"
        )
    }

    @Test(arguments: TallFeedOpenCase.allCases)
    private func tallFeedOpensAtBottomWithVisibleRows(scenario: TallFeedOpenCase) async throws {
        let mid = MissionID(host: mac, local: "562")
        let count = scenario == .reopenExtreme ? 100 : 97
        var entries: [Companion.FeedEntry] = []
        for i in 0..<count {
            let ts = String(format: "2026-11-11T07:%02d:%02dZ", i / 60, i % 60)
            let lines: Int
            if scenario == .reopenExtreme {
                lines = i % 7 == 0 ? 720 : (i % 3 == 0 ? 4 : 1)
            } else {
                lines = i == 0 ? 180 : (i % 7 == 0 ? 96 : (i % 3 == 0 ? 4 : 1))
            }
            let text = (0..<lines).map { "Line \($0) of message \(i) with enough words to wrap across the phone width a little." }.joined(separator: "\n")
            entries.append(try entry(String(format: "e%03d", i), kind: "message", text: text, from: i % 2 == 0 ? "coder" : "lead", ts: ts))
        }
        let expectedLastMarker = "of message \(count - 1) with enough words"

        let account = try await started(asks: [], feeds: ["562": .init(entries: entries, before: nil)])
        let store = account.hosts
        let host = try #require(store.computer(mac))
        let connection = account.connection(mac)
        defer { account.finish() }

        if scenario == .held {
            await connection.hold("feed")
        }

        let controller = UIHostingController(rootView: ContentView().environment(store))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prev = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; prev?.makeKey() }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))

        store.path.append(.mission(mid))
        if scenario == .held {
            for _ in 0..<200 where await connection.held == nil { await Task.yield() }
            try await Task.sleep(for: .milliseconds(400))
            window.layoutIfNeeded()
            await connection.release()
        }

        for _ in 0..<80 {
            if let nav = SwipeBackDelegate.shared.navigation,
               nav.viewControllers.count == 2,
               nav.transitionCoordinator == nil,
               host.feeds["562"]?.count == count {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(600))
        window.layoutIfNeeded()

        if scenario == .reopen || scenario == .reopenExtreme {
            store.path.removeLast()
            for _ in 0..<80 {
                if let nav = SwipeBackDelegate.shared.navigation,
                   nav.viewControllers.count == 1,
                   nav.transitionCoordinator == nil {
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            try await Task.sleep(for: .milliseconds(300))
            store.path.append(.mission(mid))
            for _ in 0..<80 {
                if let nav = SwipeBackDelegate.shared.navigation,
                   nav.viewControllers.count == 2,
                   nav.transitionCoordinator == nil {
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            try await Task.sleep(for: .milliseconds(600))
            window.layoutIfNeeded()
        }

        var scrolls: [UIScrollView] = []
        func collect(_ view: UIView) {
            if let sv = view as? UIScrollView { scrolls.append(sv) }
            for sub in view.subviews { collect(sub) }
        }
        collect(window)
        let feed = try #require(scrolls.filter { $0.frame.height > 400 }.max { $0.contentSize.height < $1.contentSize.height })
        assertFeedRenderedAtBottom(feed, in: window, expectedLastText: expectedLastMarker, context: scenario.rawValue)

        // Negative control (on immediate): aligning the previous row at visual bottom
        // must be rejected by the oracle even though visible layers sit at the viewport bottom.
        if scenario == .immediate {
            let previousMarker = "of message \(count - 2) with enough words"
            let tableView = try #require(feed as? UITableView)
            tableView.scrollToRow(at: IndexPath(row: count - 2, section: 0), at: .bottom, animated: false)
            feed.delegate?.scrollViewDidScroll?(feed)
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            window.layoutIfNeeded()

            let prevCheck = inspectFeedBottom(feed, in: window, expectedLastText: previousMarker)
            #expect(prevCheck.hasVisibleLayersInViewport && prevCheck.expectedLastAtViewportBottom, "Expected previous row to be aligned at viewport bottom for negative control: prevCheck=\(prevCheck)")

            let negativeCheck = inspectFeedBottom(feed, in: window, expectedLastText: expectedLastMarker)
            #expect(negativeCheck.hasVisibleLayersInViewport)
            #expect(!negativeCheck.expectedLastAtViewportBottom, "Oracle must reject previous row aligned at bottom when newest row is off-screen")
            #expect(!negativeCheck.isRenderedAtBottom)
        }
    }

    @Test func tallFeedFollowsLiveAppendsViewSwitchKeyboardShrinkAndPrependNearBottom() async throws {
        let mid = MissionID(host: mac, local: "562")
        // 155 entries with an open ask at index 20 so initial loadFeed automatically prepends page 2 while at bottom.
        // Timestamps precede MockConnection's 2026-10-26 post echo timestamp so posted messages sort at the end.
        var allEntries: [Companion.FeedEntry] = []
        for i in 0..<155 {
            let ts = String(format: "2026-10-25T%02d:%02d:%02dZ", 7 + (i / 3600), (i / 60) % 60, i % 60)
            let eid = String(format: "e%03d", i)
            if i == 20 {
                allEntries.append(try entry(eid, kind: "ask", text: "Earlier open ask?", from: "lead", question: "q-early", choices: ["Yes", "No"], ts: ts))
            } else {
                let lines = (i == 0 || i == 55) ? 180 : (i % 7 == 0 ? 96 : (i % 3 == 0 ? 4 : 1))
                let text = (0..<lines).map { "Line \($0) of entry \(i) wrapping nicely across the viewport width." }.joined(separator: "\n")
                allEntries.append(try entry(eid, kind: "message", text: text, from: i % 2 == 0 ? "coder" : "lead", ts: ts))
            }
        }

        let account = try await started(
            asks: [.init(question: "q-early", from: "lead", prompt: "Earlier open ask?", choices: ["Yes", "No"])],
            feeds: ["562": .init(entries: allEntries, before: nil)]
        )
        let store = account.hosts
        let host = try #require(store.computer(mac))
        let connection = account.connection(mac)
        defer { account.finish() }

        let controller = UIHostingController(rootView: ContentView().environment(store))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prev = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; prev?.makeKey() }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))

        func findFeedScroll() -> UIScrollView? {
            var scrolls: [UIScrollView] = []
            func collect(_ view: UIView) {
                if let sv = view as? UIScrollView { scrolls.append(sv) }
                for sub in view.subviews { collect(sub) }
            }
            collect(window)
            return scrolls.filter { $0.frame.height > 200 }.max { $0.contentSize.height < $1.contentSize.height }
        }

        func findAccessibilityElement(identifier: String, in root: Any) -> NSObject? {
            var visited: Set<ObjectIdentifier> = []
            func walk(_ node: Any) -> NSObject? {
                let object = node as AnyObject
                guard visited.insert(ObjectIdentifier(object)).inserted else { return nil }
                if let element = node as? NSObject {
                    if let id = element.value(forKey: "accessibilityIdentifier") as? String, id == identifier {
                        return element
                    }
                    if let children = element.accessibilityElements {
                        for child in children {
                            if let found = walk(child) { return found }
                        }
                    } else {
                        let count = element.accessibilityElementCount()
                        if count != NSNotFound && count > 0 {
                            for index in 0..<count {
                                if let child = element.accessibilityElement(at: index), let found = walk(child) {
                                    return found
                                }
                            }
                        }
                    }
                }
                if let view = node as? UIView {
                    for sub in view.subviews {
                        if let found = walk(sub) { return found }
                    }
                }
                return nil
            }
            return walk(root)
        }

        // 1. Initial load fetches page 1 (100 entries); explicit olderFeed while near bottom prepends page 0 and keeps e154 drawn at bottom.
        store.path.append(.mission(mid))
        for _ in 0..<80 {
            if let nav = SwipeBackDelegate.shared.navigation,
               nav.viewControllers.count == 2,
               nav.transitionCoordinator == nil,
               host.feeds["562"]?.count == 100 {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()
        #expect(host.feeds["562"]?.count == 100)
        await host.olderFeed("562")
        try await Task.sleep(for: .milliseconds(650))
        window.layoutIfNeeded()
        #expect(host.feeds["562"]?.count == 155)
        assertFeedRenderedAtBottom(try #require(findFeedScroll()), in: window, expectedLastText: "of entry 154 wrapping", context: "prependNearBottom")

        // 2. Switch Feed -> @coder agent view -> back to Feed: cached feed opens with e154 drawn at the bottom.
        let viewsButton = try #require(findAccessibilityElement(identifier: "mission.views", in: window))
        #expect(viewsButton.accessibilityActivate())
        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()
        let coderItem = try #require(findAccessibilityElement(identifier: "mission.view.coder", in: window))
        #expect(coderItem.accessibilityActivate())
        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()

        let viewsButtonFromAgent = try #require(findAccessibilityElement(identifier: "mission.views", in: window))
        #expect(viewsButtonFromAgent.accessibilityActivate())
        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()
        let feedItem = try #require(findAccessibilityElement(identifier: "mission.view.feed", in: window))
        #expect(feedItem.accessibilityActivate())
        try await Task.sleep(for: .milliseconds(650))
        window.layoutIfNeeded()
        assertFeedRenderedAtBottom(try #require(findFeedScroll()), in: window, expectedLastText: "of entry 154 wrapping", context: "reselectFeed")

        // 3. Live append of a long message and a short message while at bottom both follow without blanking.
        let longAppend = (0..<120).map { "Appended long line \($0) wrapping across the feed viewport." }.joined(separator: "\n")
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("e155", kind: "message", text: longAppend, from: "coder", ts: "2026-10-25T08:00:00Z")
        ])))
        try await Task.sleep(for: .milliseconds(600))
        window.layoutIfNeeded()
        assertFeedRenderedAtBottom(try #require(findFeedScroll()), in: window, expectedLastText: "Appended long line 119", context: "liveLongAppend")

        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("e156", kind: "message", text: "Short follow-up after long message.", from: "lead", ts: "2026-10-25T08:00:05Z")
        ])))
        try await Task.sleep(for: .milliseconds(600))
        window.layoutIfNeeded()
        assertFeedRenderedAtBottom(try #require(findFeedScroll()), in: window, expectedLastText: "Short follow-up after long message.", context: "liveShortAppend")

        // 4. Rapid burst of live appends every 120ms (faster than the 220ms animation window), ending on a tall message:
        // active follow retargets without restarting its delay and lands cleanly on the final burst message.
        for burstIndex in 0..<5 {
            let isTall = burstIndex == 1 || burstIndex == 4
            let body = isTall
                ? (0..<100).map { "Burst \(burstIndex) tall line \($0) across viewport width." }.joined(separator: "\n")
                : "Burst \(burstIndex) quick note."
            await connection.push(.feedAppended(.init(mission: "562", entries: [
                try entry("e157-b\(burstIndex)", kind: "message", text: body, from: burstIndex % 2 == 0 ? "coder" : "lead", ts: String(format: "2026-10-25T08:00:%02dZ", 10 + burstIndex))
            ])))
            if burstIndex < 4 {
                try await Task.sleep(for: .milliseconds(120))
            }
        }
        try await Task.sleep(for: .milliseconds(650))
        window.layoutIfNeeded()
        assertFeedRenderedAtBottom(try #require(findFeedScroll()), in: window, expectedLastText: "Burst 4 tall line 99", context: "liveBurstEndingTall")

        // 5. Keyboard shrink and dismiss keep the newest row pinned at the viewport bottom.
        controller.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 0, bottom: 320, right: 0)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(450))
        window.layoutIfNeeded()
        assertFeedRenderedAtBottom(try #require(findFeedScroll()), in: window, expectedLastText: "Burst 4 tall line 99", context: "keyboardShrink")

        controller.additionalSafeAreaInsets = .zero
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(450))
        window.layoutIfNeeded()
        assertFeedRenderedAtBottom(try #require(findFeedScroll()), in: window, expectedLastText: "Burst 4 tall line 99", context: "keyboardExpand")

        // 6. Scrolling up into older history and receiving a live append must not snap back to the bottom.
        let feedBeforeScrollUp = try #require(findFeedScroll())
        feedBeforeScrollUp.setContentOffset(CGPoint(x: 0, y: -feedBeforeScrollUp.adjustedContentInset.top), animated: false)
        feedBeforeScrollUp.delegate?.scrollViewDidScroll?(feedBeforeScrollUp)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(250))

        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("e163", kind: "message", text: "Background update while scrolled up.", from: "coder", ts: "2026-10-25T08:00:25Z")
        ])))
        try await Task.sleep(for: .milliseconds(400))
        window.layoutIfNeeded()
        let feedAfterUpAppend = try #require(findFeedScroll())
        #expect(feedAfterUpAppend.contentOffset.y < 120, "Scrolled-up live append snapped back to bottom: offset=\(feedAfterUpAppend.contentOffset.y)")

        // 7. Posting from the composer while scrolled up at the top of a tall feed follows to the bottom with the sent message drawn.
        func findComposerTextView(in view: UIView) -> UITextView? {
            if let textView = view as? UITextView { return textView }
            for sub in view.subviews {
                if let found = findComposerTextView(in: sub) { return found }
            }
            return nil
        }
        let field = try #require(findComposerTextView(in: window))
        #expect(field.becomeFirstResponder())
        try await Task.sleep(for: .milliseconds(100))
        field.insertText("Post from top of tall feed")
        try await Task.sleep(for: .milliseconds(100))
        window.layoutIfNeeded()
        let sendButton = try #require(findAccessibilityElement(identifier: "mission.send", in: window))
        #expect(sendButton.accessibilityActivate())
        try await Task.sleep(for: .milliseconds(700))
        window.layoutIfNeeded()
        assertFeedRenderedAtBottom(try #require(findFeedScroll()), in: window, expectedLastText: "Post from top of tall feed", context: "postSendFollowFromTop")

        // 8. Jump pill to an open ask >130 rows up in history behind mixed 96-line and 180-line rows brings the ask into view.
        let deepJump = try #require(findAccessibilityElement(identifier: "mission.askJump", in: window))
        #expect(deepJump.accessibilityActivate())
        try await Task.sleep(for: .milliseconds(800))
        window.layoutIfNeeded()
        let feedAfterDeepJump = try #require(findFeedScroll())
        let deepViewport = feedAfterDeepJump.convert(
            CGRect(
                x: feedAfterDeepJump.contentOffset.x,
                y: feedAfterDeepJump.contentOffset.y + feedAfterDeepJump.adjustedContentInset.top,
                width: feedAfterDeepJump.bounds.width,
                height: feedAfterDeepJump.bounds.height - feedAfterDeepJump.adjustedContentInset.top - feedAfterDeepJump.adjustedContentInset.bottom
            ),
            to: window
        )
        let deepAskEl = try #require(findAccessibilityElement(identifier: "mission.ask", in: window), "Expected deep open ask card to enter viewport after tapping jump pill")
        let deepAskFrame = window.convert(deepAskEl.accessibilityFrame, from: nil)
        #expect(deepViewport.intersects(deepAskFrame), "Deep ask frame \(deepAskFrame) did not intersect viewport \(deepViewport)")
        #expect(findAccessibilityElement(identifier: "mission.askJump", in: window) == nil, "Jump pill stayed visible after jumping to deep open ask")
    }

    @Test func tallFeedJumpAskExplicitPrependAndScrolledUpSend() async throws {
        let mid = MissionID(host: mac, local: "562")
        // Matches live QA fixture shape: 178 entries (page 0: 165-line goal + rows 1..77 where row 77 = 121 lines;
        // page 1: rows 78..176 starting with short row 78 + open ask QA87 JUMP ASK near the end of page 1).
        var allEntries: [Companion.FeedEntry] = []
        let goalText = (1...165).map { String(format: "QA87 goal line %03d: Mixed-height feed fixture.", $0) }.joined(separator: "\n")
        allEntries.append(try entry("e000", kind: "message", text: goalText, from: "you", ts: "2026-10-25T07:00:00Z"))
        for i in 1...176 {
            let ts = String(format: "2026-10-25T07:%02d:%02dZ", i / 60, i % 60)
            let isTall = (i % 7 == 0) || (i >= 41 && i <= 45) || i == 1 || i == 77 || i == 129
            let lines = i == 77 ? 121 : (isTall ? 80 + (i * 13) % 120 : 1)
            let text = isTall
                ? (1...lines).map { String(format: "QA87 row %03d line %03d / %03d", i, $0, lines) }.joined(separator: "\n")
                : String(format: "QA87 row %03d short", i)
            allEntries.append(try entry(String(format: "e%03d", i), kind: "message", text: text, from: "you", ts: ts))
        }
        allEntries.append(try entry("e-ask", kind: "ask", text: "QA87 JUMP ASK", from: "coder", question: "q-jump", choices: ["Keep", "Later"], ts: "2026-10-25T07:05:00Z"))

        let account = try await started(
            asks: [.init(question: "q-jump", from: "coder", prompt: "QA87 JUMP ASK", choices: ["Keep", "Later"])],
            feeds: ["562": .init(entries: allEntries, before: nil)]
        )
        let store = account.hosts
        let host = try #require(store.computer(mac))
        let connection = account.connection(mac)
        defer { account.finish() }

        let controller = UIHostingController(rootView: ContentView().environment(store))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prev = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; prev?.makeKey() }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))

        func findFeedScroll() -> UIScrollView? {
            var scrolls: [UIScrollView] = []
            func collect(_ view: UIView) {
                if let sv = view as? UIScrollView { scrolls.append(sv) }
                for sub in view.subviews { collect(sub) }
            }
            collect(window)
            return scrolls.filter { $0.frame.height > 200 }.max { $0.contentSize.height < $1.contentSize.height }
        }

        func findA11y(identifier: String? = nil, labelContains: String? = nil) -> (NSObject, CGRect)? {
            var visited: Set<ObjectIdentifier> = []
            func walk(_ node: Any) -> (NSObject, CGRect)? {
                if node is UITextView, labelContains != nil { return nil }
                let object = node as AnyObject
                guard visited.insert(ObjectIdentifier(object)).inserted else { return nil }
                if let element = node as? NSObject {
                    if let identifier,
                       let id = element.value(forKey: "accessibilityIdentifier") as? String,
                       id == identifier {
                        return (element, window.convert(element.accessibilityFrame, from: nil))
                    }
                    if let labelContains,
                       let label = element.accessibilityLabel,
                       label.contains(labelContains) {
                        let rect = window.convert(element.accessibilityFrame, from: nil)
                        if rect.width > 10, rect.height > 1 { return (element, rect) }
                    }
                    if let children = element.accessibilityElements {
                        for child in children { if let found = walk(child) { return found } }
                    } else {
                        let count = element.accessibilityElementCount()
                        if count != NSNotFound && count > 0 {
                            for index in 0..<count {
                                if let child = element.accessibilityElement(at: index), let found = walk(child) { return found }
                            }
                        }
                    }
                }
                if let view = node as? UIView {
                    for sub in view.subviews { if let found = walk(sub) { return found } }
                }
                return nil
            }
            return walk(window)
        }

        func findComposerTextView(in view: UIView) -> UITextView? {
            if let tv = view as? UITextView { return tv }
            for sub in view.subviews { if let f = findComposerTextView(in: sub) { return f } }
            return nil
        }

        store.path.append(.mission(mid))
        for _ in 0..<80 {
            if let nav = SwipeBackDelegate.shared.navigation,
               nav.viewControllers.count == 2,
               nav.transitionCoordinator == nil,
               host.feeds["562"]?.count == 100 {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(700))
        window.layoutIfNeeded()

        // Append tall follow, burst ending on 147-line tall row, and 165-line tall row + short row so e-ask is well off-screen.
        let longFollow = (1...120).map { String(format: "QA87 LONG FOLLOW line %03d / 120", $0) }.joined(separator: "\n")
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("e-long", kind: "message", text: longFollow, from: "you", ts: "2026-10-25T07:06:00Z")
        ])))
        try await Task.sleep(for: .milliseconds(500))
        for b in 1...4 {
            await connection.push(.feedAppended(.init(mission: "562", entries: [
                try entry("e-b\(b)", kind: "message", text: "QA87 burst short \(b)", from: "you", ts: "2026-10-25T07:06:0\(b)Z")
            ])))
            try await Task.sleep(for: .milliseconds(100))
        }
        let burstTall = (1...147).map { String(format: "QA87 BURST TALL line %03d / 147", $0) }.joined(separator: "\n") + "\nQA87 BURST TALL END"
        let interruptTall = (1...165).map { String(format: "QA87 INTERRUPT TALL line %03d / 165", $0) }.joined(separator: "\n") + "\nQA87 INTERRUPT TALL END"
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("e-burst", kind: "message", text: burstTall, from: "you", ts: "2026-10-25T07:06:10Z"),
            try entry("e-int", kind: "message", text: interruptTall, from: "you", ts: "2026-10-25T07:06:20Z"),
            try entry("e-off", kind: "message", text: "QA87 OFFSCREEN APPEND", from: "you", ts: "2026-10-25T07:06:25Z"),
        ])))
        try await Task.sleep(for: .milliseconds(700))
        window.layoutIfNeeded()
        assertFeedRenderedAtBottom(try #require(findFeedScroll()), in: window, expectedLastText: "QA87 OFFSCREEN APPEND", context: "qaReproAfterTallAppends")

        // 1. Jump pill to off-screen open ask must bring QA87 JUMP ASK into viewport and dismiss the pill,
        // even when a live message arrives during jump recovery.
        let jumpBtn = try #require(findA11y(identifier: "mission.askJump")?.0)
        #expect(jumpBtn.accessibilityActivate())
        try await Task.sleep(for: .milliseconds(40))
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("e-midjump", kind: "message", text: "Live append during ask jump.", from: "coder", ts: "2026-10-25T07:06:30Z")
        ])))
        try await Task.sleep(for: .milliseconds(900))
        window.layoutIfNeeded()
        let feedAfterJump = try #require(findFeedScroll())
        let vpRect = feedAfterJump.convert(
            CGRect(x: feedAfterJump.contentOffset.x, y: feedAfterJump.contentOffset.y + feedAfterJump.adjustedContentInset.top, width: feedAfterJump.bounds.width, height: feedAfterJump.bounds.height - feedAfterJump.adjustedContentInset.top - feedAfterJump.adjustedContentInset.bottom),
            to: window
        )
        let askFrame = try #require(findA11y(labelContains: "QA87 JUMP ASK")?.1, "Expected open ask card to enter viewport after tapping jump pill")
        #expect(vpRect.intersects(askFrame), "Ask frame \(askFrame) did not intersect viewport \(vpRect)")
        #expect(findA11y(identifier: "mission.askJump") == nil, "Jump pill stayed visible after jumping to open ask")

        // 2. Explicit Load earlier messages with tall 121-line row 077 prepended immediately above short row 078
        // preserves row 078's exact screen Y without jumping.
        let fTop = try #require(findFeedScroll())
        fTop.setContentOffset(CGPoint(x: 0, y: -fTop.adjustedContentInset.top), animated: false)
        fTop.delegate?.scrollViewDidScroll?(fTop)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()
        let expectedPrependTotal = allEntries.count + 9
        let row78Before = try #require(findA11y(labelContains: "QA87 row 078 short")?.1)
        let loadBtn = try #require(findA11y(labelContains: "Load earlier messages")?.0)
        #expect(loadBtn.accessibilityActivate())
        for _ in 0..<60 where host.feeds["562"]?.count != expectedPrependTotal {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(host.feeds["562"]?.count == expectedPrependTotal, "Expected older page to prepend before verifying anchor")
        try await Task.sleep(for: .milliseconds(600))
        window.layoutIfNeeded()
        let row78After = try #require(findA11y(labelContains: "QA87 row 078 short")?.1, "Row 078 disappeared off-screen after explicit Load earlier messages")
        #expect(abs(row78After.minY - row78Before.minY) < 8, "Row 078 drifted across prepend: before=\(row78Before.minY) after=\(row78After.minY)")

        // 3. Confirmed composer send from ~450pt above bottom with a 4-line wrapping draft and delayed relay echo
        // (composer shrinks before echo arrives) must still follow to the sent message cleanly.
        let feedForSend = try #require(findFeedScroll())
        let maxYForSend = max(-feedForSend.adjustedContentInset.top, feedForSend.contentSize.height + feedForSend.adjustedContentInset.bottom - feedForSend.bounds.height)
        feedForSend.setContentOffset(CGPoint(x: 0, y: max(-feedForSend.adjustedContentInset.top, maxYForSend - 450)), animated: false)
        feedForSend.delegate?.scrollViewDidScroll?(feedForSend)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        window.layoutIfNeeded()
        let field = try #require(findComposerTextView(in: window))
        #expect(field.becomeFirstResponder())
        try await Task.sleep(for: .milliseconds(100))
        field.insertText("QA87-10 wrapping draft line 1 with enough words to grow the composer bar to four lines before tapping Send\nLine 2\nLine 3\nQA87 iOS composer marker 5168")
        try await Task.sleep(for: .milliseconds(150))
        window.layoutIfNeeded()
        let sendBtn = try #require(findA11y(identifier: "mission.send")?.0)
        #expect(sendBtn.accessibilityActivate())
        try await Task.sleep(for: .milliseconds(900))
        window.layoutIfNeeded()
        assertFeedRenderedAtBottom(try #require(findFeedScroll()), in: window, expectedLastText: "QA87 iOS composer marker 5168", context: "scrolledUpComposerSend")

        // 4. After explicit prepend (full 2-page feed starting with 165-line goal cached) and 7 trailing short rows
        // after a tall row, switching Feed -> @coder -> Feed must still land with OFFSET 7 drawn above the composer.
        for offsetIndex in 1...7 {
            await connection.push(.feedAppended(.init(mission: "562", entries: [
                try entry("e-offset-\(offsetIndex)", kind: "message", text: "QA87-4 PREPEND PAGE OFFSET \(offsetIndex)", from: "you", ts: String(format: "2026-10-26T09:54:0%dZ", offsetIndex))
            ])))
        }
        try await Task.sleep(for: .milliseconds(700))
        window.layoutIfNeeded()
        assertFeedRenderedAtBottom(try #require(findFeedScroll()), in: window, expectedLastText: "QA87-4 PREPEND PAGE OFFSET 7", context: "beforePostPrependViewSwitch")

        for cycle in 1...2 {
            let viewsBtn = try #require(findA11y(identifier: "mission.views")?.0)
            #expect(viewsBtn.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(250))
            window.layoutIfNeeded()
            let coderItem = try #require(findA11y(identifier: "mission.view.coder")?.0)
            #expect(coderItem.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(250))
            window.layoutIfNeeded()

            let viewsBtnBack = try #require(findA11y(identifier: "mission.views")?.0)
            #expect(viewsBtnBack.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(250))
            window.layoutIfNeeded()
            let feedItem = try #require(findA11y(identifier: "mission.view.feed")?.0)
            #expect(feedItem.accessibilityActivate())
            try await Task.sleep(for: .milliseconds(900))
            window.layoutIfNeeded()
            assertFeedRenderedAtBottom(try #require(findFeedScroll()), in: window, expectedLastText: "QA87-4 PREPEND PAGE OFFSET 7", context: "postPrependReselectFeed-\(cycle)")
        }
    }

    @Test func shortFeedAlignsToVisualTopAndOrdersRowsChronologically() async throws {
        let mid = MissionID(host: mac, local: "562")
        let account = try await started(asks: [], feeds: ["562": .init(entries: [
            try entry("e001", kind: "message", text: "Short oldest message", from: "lead", ts: "2026-10-25T07:00:00Z"),
            try entry("e002", kind: "message", text: "Short middle message", from: "coder", ts: "2026-10-25T07:01:00Z"),
            try entry("e003", kind: "message", text: "Short newest message", from: "reviewer", ts: "2026-10-25T07:02:00Z")
        ], before: nil)])
        let store = account.hosts
        let host = try #require(store.computer(mac))
        defer { account.finish() }

        let controller = UIHostingController(rootView: ContentView().environment(store))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prev = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; prev?.makeKey() }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))

        store.path.append(.mission(mid))
        for _ in 0..<80 {
            if let nav = SwipeBackDelegate.shared.navigation,
               nav.viewControllers.count == 2,
               nav.transitionCoordinator == nil,
               host.feeds["562"]?.count == 3 {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(300))
        window.layoutIfNeeded()

        var foundScroll: UIScrollView?
        func findScroll(_ view: UIView) {
            if let sv = view as? UIScrollView, sv.frame.height > 400 { foundScroll = sv; return }
            for sub in view.subviews where foundScroll == nil { findScroll(sub) }
        }
        findScroll(window)
        let feedScroll = try #require(foundScroll)
        let feedRect = feedScroll.convert(feedScroll.bounds, to: window)

        var orderedLabels: [(String, CGRect)] = []
        var visited: Set<ObjectIdentifier> = []
        func walkA11y(_ node: Any) {
            let obj = node as AnyObject
            guard visited.insert(ObjectIdentifier(obj)).inserted else { return }
            if let element = node as? NSObject {
                if let label = element.accessibilityLabel, label.hasPrefix("Short ") {
                    orderedLabels.append((label, window.convert(element.accessibilityFrame, from: nil)))
                }
                if let children = element.accessibilityElements {
                    for child in children { walkA11y(child) }
                } else {
                    let count = element.accessibilityElementCount()
                    if count != NSNotFound && count > 0 {
                        for index in 0..<count {
                            if let child = element.accessibilityElement(at: index) { walkA11y(child) }
                        }
                    }
                }
            }
            if let view = node as? UIView {
                for sub in view.subviews { walkA11y(sub) }
            }
        }
        walkA11y(window)

        let oldest = try #require(orderedLabels.first { $0.0 == "Short oldest message" }?.1)
        let middle = try #require(orderedLabels.first { $0.0 == "Short middle message" }?.1)
        let newest = try #require(orderedLabels.first { $0.0 == "Short newest message" }?.1)
        // Visual chronological top-to-bottom order anchored near the visual top below the header,
        // and UITableView row indices in natural chronological order (0 = oldest, 1 = middle, 2 = newest).
        #expect(oldest.minY < middle.minY && middle.minY < newest.minY, "Expected chronological vertical layout: oldest=\(oldest) middle=\(middle) newest=\(newest)")
        #expect(oldest.minY - feedRect.minY < 100, "Expected short feed anchored near visual top below header: oldest=\(oldest) feedRect=\(feedRect)")
        #expect(feedRect.maxY - newest.maxY > 200, "Expected empty space at visual bottom of short feed: newest=\(newest) feedRect=\(feedRect)")
        let tableView = try #require(feedScroll as? UITableView)
        #expect(tableView.numberOfRows(inSection: 0) == 3)
        let rowFramesInWindow = (0..<3).map { row -> CGRect in
            let rect = tableView.rectForRow(at: IndexPath(row: row, section: 0))
            return tableView.convert(rect, to: window)
        }
        #expect(rowFramesInWindow[0].intersects(oldest) && rowFramesInWindow[1].intersects(middle) && rowFramesInWindow[2].intersects(newest), "Expected UITableView row indices 0..2 to match chronological oldest..newest: rows=\(rowFramesInWindow)")
    }

    @Test func liveAppendDuringActiveScrollMotionAndRealizedJustOffScreenAskJump() async throws {
        let mid = MissionID(host: mac, local: "562")
        var entries: [Companion.FeedEntry] = []
        for i in 0..<80 {
            let ts = String(format: "2026-10-25T07:%02d:%02dZ", i / 60, i % 60)
            let eid = String(format: "e%03d", i)
            if i == 77 {
                entries.append(try entry(eid, kind: "ask", text: "Nearby realized ask?", from: "lead", question: "q-nearby", choices: ["Yes", "No"], ts: ts))
            } else {
                entries.append(try entry(eid, kind: "message", text: "Feed item \(i)\nSecond line of item \(i).", from: i % 2 == 0 ? "coder" : "lead", ts: ts))
            }
        }
        let account = try await started(
            asks: [.init(question: "q-nearby", from: "lead", prompt: "Nearby realized ask?", choices: ["Yes", "No"])],
            feeds: ["562": .init(entries: entries, before: nil)]
        )
        let store = account.hosts
        let host = try #require(store.computer(mac))
        let connection = account.connection(mac)
        defer { account.finish() }

        let controller = UIHostingController(rootView: ContentView().environment(store))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prev = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; prev?.makeKey() }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))

        store.path.append(.mission(mid))
        for _ in 0..<80 {
            if let nav = SwipeBackDelegate.shared.navigation,
               nav.viewControllers.count == 2,
               nav.transitionCoordinator == nil,
               host.feeds["562"]?.count == 80 {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(300))
        window.layoutIfNeeded()

        func findFeedScroll() -> UIScrollView? {
            var found: [UIScrollView] = []
            func walk(_ v: UIView) {
                if let sv = v as? UIScrollView { found.append(sv) }
                for s in v.subviews { walk(s) }
            }
            walk(window)
            return found.filter { $0.frame.height > 400 }.max { $0.contentSize.height < $1.contentSize.height }
        }

        func findA11y(identifier: String? = nil, labelContains: String? = nil) -> (NSObject, CGRect)? {
            var visited: Set<ObjectIdentifier> = []
            func walk(_ node: Any) -> (NSObject, CGRect)? {
                let obj = node as AnyObject
                guard visited.insert(ObjectIdentifier(obj)).inserted else { return nil }
                if let el = node as? NSObject {
                    if let identifier, let id = el.value(forKey: "accessibilityIdentifier") as? String, id == identifier {
                        return (el, window.convert(el.accessibilityFrame, from: nil))
                    }
                    if let labelContains, let label = el.accessibilityLabel, label.contains(labelContains) {
                        let r = window.convert(el.accessibilityFrame, from: nil)
                        if r.width > 10, r.height > 1 { return (el, r) }
                    }
                    if let children = el.accessibilityElements {
                        for c in children { if let f = walk(c) { return f } }
                    } else {
                        let count = el.accessibilityElementCount()
                        if count != NSNotFound && count > 0 {
                            for i in 0..<count {
                                if let c = el.accessibilityElement(at: i), let f = walk(c) { return f }
                            }
                        }
                    }
                }
                if let v = node as? UIView {
                    for s in v.subviews { if let f = walk(s) { return f } }
                }
                return nil
            }
            return walk(window)
        }

        let feedScroll = try #require(findFeedScroll())

        // 1. Nearby just-off-screen ask jump during a 4-message live burst (~60ms apart):
        // e077 starts visible near bottom; push messages until mission.askJump appears (e077 just above header),
        // then tap the pill while 4 messages arrive in a rapid burst.
        for step in 0..<12 {
            if findA11y(identifier: "mission.askJump") != nil { break }
            await connection.push(.feedAppended(.init(mission: "562", entries: [
                try entry("e080-\(step)", kind: "message", text: "Nudge \(step)\nLine 2 of nudge \(step).", from: "coder", ts: String(format: "2026-10-25T08:00:%02dZ", step + 1))
            ])))
            try await Task.sleep(for: .milliseconds(120))
            window.layoutIfNeeded()
        }
        let nearbyJump = try #require(findA11y(identifier: "mission.askJump")?.0, "Expected jump pill once nearby ask moves just off-screen")
        #expect(nearbyJump.accessibilityActivate())
        for burst in 0..<4 {
            try await Task.sleep(for: .milliseconds(60))
            let text = burst == 1
                ? (1...14).map { "Overlapping burst line \($0) during nearby ask jump." }.joined(separator: "\n")
                : "Overlapping short burst \(burst) during nearby ask jump."
            await connection.push(.feedAppended(.init(mission: "562", entries: [
                try entry("e083-b\(burst)", kind: "message", text: text, from: "coder", ts: String(format: "2026-10-25T08:00:%02dZ", 30 + burst))
            ])))
        }
        try await Task.sleep(for: .milliseconds(700))
        window.layoutIfNeeded()
        let vpAfterNearbyJump = feedScroll.convert(
            CGRect(
                x: feedScroll.contentOffset.x,
                y: feedScroll.contentOffset.y + feedScroll.adjustedContentInset.top,
                width: feedScroll.bounds.width,
                height: feedScroll.bounds.height - feedScroll.adjustedContentInset.top - feedScroll.adjustedContentInset.bottom
            ),
            to: window
        )
        let nearbyAskFrame = try #require(findA11y(labelContains: "Nearby realized ask?")?.1, "Expected nearby ask to enter viewport despite 4-message burst")
        #expect(vpAfterNearbyJump.intersects(nearbyAskFrame), "Nearby ask frame \(nearbyAskFrame) did not intersect viewport \(vpAfterNearbyJump)")
        #expect(findA11y(identifier: "mission.askJump") == nil, "Jump pill stayed visible after nearby ask jump")

        // Dismissing the ask closes it in place and clears projection.openAskIDs.
        #expect(host.feedProjection(for: "562").openAskIDs.count == 1)
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try JSONValue.object([
                "id": .string("e083-dismiss"), "ts": .string("2026-10-25T08:00:50Z"), "from": .string("human"), "to": .array([]),
                "kind": .string("questionUpdate"), "question": .string("q-nearby"), "status": .string("dismissed")
            ]).decode(Companion.FeedEntry.self)
        ])))
        await connection.update { $0.missions[0].asks = [] }
        try await Task.sleep(for: .milliseconds(150))
        window.layoutIfNeeded()
        #expect(host.feedProjection(for: "562").openAskIDs.isEmpty)

        // 2. Older-directed slow drag during 3 live appends must progress strictly older with zero visual reversal
        // and no snap-back after finger-up (regression for 87-9 live QA failure #2).
        let tableView = try #require(feedScroll as? UITableView)
        let maxYForDrag = max(-feedScroll.adjustedContentInset.top, feedScroll.contentSize.height + feedScroll.adjustedContentInset.bottom - feedScroll.bounds.height)
        let startDragY = max(1200, maxYForDrag - 600)
        feedScroll.setContentOffset(CGPoint(x: 0, y: startDragY), animated: false)
        feedScroll.delegate?.scrollViewDidScroll?(feedScroll)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))

        feedScroll.delegate?.scrollViewWillBeginDragging?(feedScroll)
        for step in 1...3 {
            let nextY = max(0, feedScroll.contentOffset.y - 120)
            feedScroll.setContentOffset(CGPoint(x: 0, y: nextY), animated: false)
            feedScroll.delegate?.scrollViewDidScroll?(feedScroll)
            window.layoutIfNeeded()
            // Capture the top visible row's exact screen Y BEFORE the live append arrives mid-drag.
            let anchorPath = try #require((tableView.indexPathsForVisibleRows ?? []).sorted().first)
            let screenYBeforeAppend = tableView.convert(tableView.rectForRow(at: anchorPath), to: window).minY
            let offsetBeforeAppend = feedScroll.contentOffset.y
            let dragAppend = (1...18).map { "Mid-drag live append \(step) line \($0) must not reverse slow drag." }.joined(separator: "\n")
            await connection.push(.feedAppended(.init(mission: "562", entries: [
                try entry("e084-\(step)", kind: "message", text: dragAppend, from: "coder", ts: String(format: "2026-10-25T08:01:%02dZ", step))
            ])))
            try await Task.sleep(for: .milliseconds(100))
            window.layoutIfNeeded()
            let screenYAfterAppend = tableView.convert(tableView.rectForRow(at: anchorPath), to: window).minY
            #expect(abs(screenYAfterAppend - screenYBeforeAppend) < 1.0, "Mid-drag live append shifted visible row \(anchorPath.row) on screen: beforeY=\(screenYBeforeAppend) afterY=\(screenYAfterAppend) offsetBefore=\(offsetBeforeAppend) offsetAfter=\(feedScroll.contentOffset.y)")
            #expect(abs(feedScroll.contentOffset.y - offsetBeforeAppend) < 1.0, "Mid-drag live append shifted contentOffset: before=\(offsetBeforeAppend) after=\(feedScroll.contentOffset.y)")
        }
        let finalAnchorPath = try #require((tableView.indexPathsForVisibleRows ?? []).sorted().first)
        let finalScreenYBeforeRelease = tableView.convert(tableView.rectForRow(at: finalAnchorPath), to: window).minY
        feedScroll.delegate?.scrollViewDidEndDragging?(feedScroll, willDecelerate: false)
        try await Task.sleep(for: .milliseconds(350))
        window.layoutIfNeeded()
        let finalScreenYAfterRelease = tableView.convert(tableView.rectForRow(at: finalAnchorPath), to: window).minY
        #expect(abs(finalScreenYAfterRelease - finalScreenYBeforeRelease) < 2, "Reader was pulled back after finger-up: before=\(finalScreenYBeforeRelease) after=\(finalScreenYAfterRelease)")

        // 3. Rapid traversal steps across the feed complete cleanly without stalling and keep rows visible.
        for step in 0..<8 {
            let maxY = max(-feedScroll.adjustedContentInset.top, feedScroll.contentSize.height + feedScroll.adjustedContentInset.bottom - feedScroll.bounds.height)
            let targetY = step % 2 == 0 ? max(-feedScroll.adjustedContentInset.top, maxY * CGFloat(7 - step) / 8) : max(-feedScroll.adjustedContentInset.top, CGFloat(step) * 300)
            feedScroll.setContentOffset(CGPoint(x: 0, y: targetY), animated: false)
            feedScroll.delegate?.scrollViewDidScroll?(feedScroll)
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(!(tableView.indexPathsForVisibleRows ?? []).isEmpty, "Expected visible cells after rapid traversal")
    }

    @Test func scrolledUpWrappingDraftSendWithDelayedRelayEchoFollowsAfterComposerShrink() async throws {
        let mid = MissionID(host: mac, local: "562")
        var entries: [Companion.FeedEntry] = []
        for i in 0..<60 {
            let ts = String(format: "2026-10-25T07:%02d:00Z", i)
            let body = i == 59
                ? (1...128).map { String(format: "QA87-10 FOLLOW TALL line %03d / 128", $0) }.joined(separator: "\n")
                : "Message \(i)\nSecond line of message \(i)."
            entries.append(try entry(String(format: "e%03d", i), kind: "message", text: body, from: "coder", ts: ts))
        }
        // scripted: true holds back automatic echo on post so we reproduce the real-relay delay where
        // the 4-line composer clears and shrinks BEFORE the human echo event arrives from the host.
        let account = try await started(asks: [], scripted: true)
        let store = account.hosts
        let host = try #require(store.computer(mac))
        let connection = account.connection(mac)
        defer { account.finish() }
        await connection.push(.feedAppended(.init(mission: "562", entries: entries)))
        #expect(host.feeds["562"]?.count == 60)

        let controller = UIHostingController(rootView: ContentView().environment(store))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prev = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; prev?.makeKey() }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))

        store.path.append(.mission(mid))
        for _ in 0..<80 {
            if let nav = SwipeBackDelegate.shared.navigation,
               nav.viewControllers.count == 2,
               nav.transitionCoordinator == nil,
               host.feeds["562"]?.count == 60 {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(350))
        window.layoutIfNeeded()

        func findFeedScroll() -> UIScrollView? {
            var found: [UIScrollView] = []
            func walk(_ v: UIView) {
                if let sv = v as? UIScrollView { found.append(sv) }
                for s in v.subviews { walk(s) }
            }
            walk(window)
            return found.first { $0 is UITableView }
        }
        func findComposerTextView(in view: UIView) -> UITextView? {
            if let tv = view as? UITextView { return tv }
            for sub in view.subviews { if let f = findComposerTextView(in: sub) { return f } }
            return nil
        }
        func findSendButton() -> NSObject? {
            var visited: Set<ObjectIdentifier> = []
            func walk(_ node: Any) -> NSObject? {
                let obj = node as AnyObject
                guard visited.insert(ObjectIdentifier(obj)).inserted else { return nil }
                if let el = node as? NSObject {
                    if let id = el.value(forKey: "accessibilityIdentifier") as? String, id == "mission.send" { return el }
                    if let children = el.accessibilityElements {
                        for c in children { if let f = walk(c) { return f } }
                    } else {
                        let count = el.accessibilityElementCount()
                        if count != NSNotFound && count > 0 {
                            for i in 0..<count {
                                if let c = el.accessibilityElement(at: i), let f = walk(c) { return f }
                            }
                        }
                    }
                }
                if let v = node as? UIView {
                    for s in v.subviews { if let f = walk(s) { return f } }
                }
                return nil
            }
            return walk(window)
        }

        let feedScroll = try #require(findFeedScroll())
        let field = try #require(findComposerTextView(in: window))
        #expect(field.becomeFirstResponder())
        try await Task.sleep(for: .milliseconds(100))
        let wrappingDraft = "QA87-10 delayed echo wrapping line 1\nWrapping line 2\nWrapping line 3\nQA87-10 SEND END 5170"
        field.insertText(wrappingDraft)
        try await Task.sleep(for: .milliseconds(150))
        window.layoutIfNeeded()

        // Scroll up ~450pt inside the 128-line tail while the 4-line draft is active, then tap Send.
        let maxY = max(-feedScroll.adjustedContentInset.top, feedScroll.contentSize.height + feedScroll.adjustedContentInset.bottom - feedScroll.bounds.height)
        feedScroll.setContentOffset(CGPoint(x: 0, y: max(-feedScroll.adjustedContentInset.top, maxY - 450)), animated: false)
        feedScroll.delegate?.scrollViewDidScroll?(feedScroll)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(200))

        let sendBtn = try #require(findSendButton())
        #expect(sendBtn.accessibilityActivate())
        // Wait for composer to clear and shrink BEFORE the delayed relay echo arrives.
        for _ in 0..<60 where !field.text.isEmpty {
            try await Task.sleep(for: .milliseconds(25))
            window.layoutIfNeeded()
        }
        #expect(field.text.isEmpty)
        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()

        // Now deliver the delayed real-relay echo after the composer has already shrunk back to 1 line.
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("e060", kind: "message", text: wrappingDraft, from: "human", ts: "2026-10-25T08:05:00Z")
        ])))
        try await Task.sleep(for: .milliseconds(600))
        window.layoutIfNeeded()
        assertFeedRenderedAtBottom(feedScroll, in: window, expectedLastText: "QA87-10 SEND END 5170", context: "delayedRelayEchoAfterComposerShrink")
    }

    @Test func chronologicalInteriorInsertionPreparedOffScreenAskCloseAndPaddingEdgeJumpPill() async throws {
        let mid = MissionID(host: mac, local: "562")
        var entries: [Companion.FeedEntry] = []
        for i in 0..<40 {
            let ts = String(format: "2026-10-25T07:%02d:00Z", i)
            let eid = String(format: "e%03d", i)
            if i == 25 {
                entries.append(try entry(eid, kind: "ask", text: "Edge boundary ask?", from: "lead", question: "q-edge", choices: ["Approve", "Reject"], ts: ts))
            } else {
                entries.append(try entry(eid, kind: "message", text: "Short chronological message \(i)", from: i % 2 == 0 ? "coder" : "lead", ts: ts))
            }
        }
        // Leave a timestamp gap between penultimate (e038 at 07:38:00Z) and newest (e039 at 07:45:00Z).
        entries[39] = try entry("e039", kind: "message", text: "Actual newest short message", from: "lead", ts: "2026-10-25T07:45:00Z")

        let account = try await started(
            asks: [.init(question: "q-edge", from: "lead", prompt: "Edge boundary ask?", choices: ["Approve", "Reject"])],
            features: legacyFeatures(),
            feeds: ["562": .init(entries: entries, before: nil)]
        )
        let store = account.hosts
        let host = try #require(store.computer(mac))
        let connection = account.connection(mac)
        defer { account.finish() }

        let controller = UIHostingController(rootView: ContentView().environment(store))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prev = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; prev?.makeKey() }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))

        store.path.append(.mission(mid))
        for _ in 0..<80 {
            if let nav = SwipeBackDelegate.shared.navigation,
               nav.viewControllers.count == 2,
               nav.transitionCoordinator == nil,
               host.feeds["562"]?.count == 40 {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(350))
        window.layoutIfNeeded()

        func findFeedTable() -> UITableView? {
            var found: UITableView?
            func walk(_ v: UIView) {
                if let tv = v as? UITableView { found = tv; return }
                for s in v.subviews where found == nil { walk(s) }
            }
            walk(window)
            return found
        }
        func findA11y(identifier: String? = nil, labelContains: String? = nil) -> NSObject? {
            var visited: Set<ObjectIdentifier> = []
            func walk(_ node: Any) -> NSObject? {
                let obj = node as AnyObject
                guard visited.insert(ObjectIdentifier(obj)).inserted else { return nil }
                if let el = node as? NSObject {
                    if let identifier, let id = el.value(forKey: "accessibilityIdentifier") as? String, id == identifier {
                        return el
                    }
                    if let labelContains, let label = el.accessibilityLabel, label.contains(labelContains) {
                        return el
                    }
                    if let children = el.accessibilityElements {
                        for c in children { if let f = walk(c) { return f } }
                    } else {
                        let count = el.accessibilityElementCount()
                        if count != NSNotFound && count > 0 {
                            for i in 0..<count {
                                if let c = el.accessibilityElement(at: i), let f = walk(c) { return f }
                            }
                        }
                    }
                }
                if let v = node as? UIView {
                    for s in v.subviews { if let f = walk(s) { return f } }
                }
                return nil
            }
            return walk(window)
        }

        let tableView = try #require(findFeedTable())
        assertFeedRenderedAtBottom(tableView, in: window, expectedLastText: "Actual newest short message", context: "beforeInteriorInsert")

        // 1. Chronological interior insertion between e038 and e039 (both endpoint IDs unchanged):
        // when pinned at bottom, the actual newest row e039 must remain drawn at the viewport bottom.
        let tallInterior = (1...80).map { "Interior tall line \($0) dated between penultimate and newest." }.joined(separator: "\n")
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("e038-mid", kind: "message", text: tallInterior, from: "coder", ts: "2026-10-25T07:40:00Z")
        ])))
        try await Task.sleep(for: .milliseconds(450))
        window.layoutIfNeeded()
        #expect(host.feeds["562"]?.count == 41)
        #expect(host.feeds["562"]?.last?.id == "e039")
        assertFeedRenderedAtBottom(tableView, in: window, expectedLastText: "Actual newest short message", context: "afterInteriorTallInsertPinned")

        // 2. Ask-visibility boundary excludes the 11pt clear cell padding on BOTH top and bottom edges.
        let askPath = IndexPath(row: 25, section: 0)
        tableView.scrollToRow(at: askPath, at: .middle, animated: false)
        tableView.delegate?.scrollViewDidScroll?(tableView)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        window.layoutIfNeeded()
        #expect(findA11y(identifier: "mission.askJump") == nil, "Jump pill must stay hidden while ask card is centered")

        let askRect = tableView.rectForRow(at: askPath)
        let topInset = tableView.adjustedContentInset.top
        let bottomInset = tableView.adjustedContentInset.bottom
        let visibleHeight = tableView.bounds.height - topInset - bottomInset

        // 2a. Top viewport edge: only 5pt of bottom clear padding intersects viewport -> card is offscreen -> pill SHOWN.
        let topPadOnlyOffset = askRect.maxY - 5 - topInset
        tableView.setContentOffset(CGPoint(x: 0, y: topPadOnlyOffset), animated: false)
        tableView.delegate?.scrollViewDidScroll?(tableView)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        #expect(findA11y(identifier: "mission.askJump") != nil, "Jump pill must appear when only bottom padding of ask cell intersects top viewport edge")

        // Shift 12pt older so 7pt of the actual ask card enters the top edge -> pill HIDDEN.
        tableView.setContentOffset(CGPoint(x: 0, y: topPadOnlyOffset - 12), animated: false)
        tableView.delegate?.scrollViewDidScroll?(tableView)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        #expect(findA11y(identifier: "mission.askJump") == nil, "Jump pill must hide once actual ask card intersects top viewport edge")

        // 2b. Bottom viewport edge: only 5pt of top clear padding intersects viewport -> card is offscreen -> sticky bar SHOWN.
        let bottomPadOnlyOffset = askRect.minY + 5 - visibleHeight - topInset
        tableView.setContentOffset(CGPoint(x: 0, y: bottomPadOnlyOffset), animated: false)
        tableView.delegate?.scrollViewDidScroll?(tableView)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        window.layoutIfNeeded()
        #expect(findA11y(identifier: "mission.askJump") != nil, "Sticky jump bar must appear when only top padding of ask cell intersects bottom viewport edge")

        // Shift into the live viewport height (which accounts for the sticky bar mounted above the table) so 7pt of the ask card enters the bottom edge -> sticky bar HIDDEN.
        let visibleHeightWithBar = tableView.bounds.height - tableView.adjustedContentInset.top - tableView.adjustedContentInset.bottom
        let cardVisibleBottomOffset = askRect.minY + 18 - visibleHeightWithBar - tableView.adjustedContentInset.top
        tableView.setContentOffset(CGPoint(x: 0, y: cardVisibleBottomOffset), animated: false)
        tableView.delegate?.scrollViewDidScroll?(tableView)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        #expect(findA11y(identifier: "mission.askJump") == nil, "Sticky jump bar must hide once actual ask card intersects bottom viewport edge")

        // 3. Prepared/prefetched off-screen ask closure while just outside visible rows:
        // folding a human answer transitions the ask to a compact Answered row without stale open state.
        let justOffscreenOffset = askRect.maxY + 24 - topInset
        tableView.setContentOffset(CGPoint(x: 0, y: justOffscreenOffset), animated: false)
        tableView.delegate?.scrollViewDidScroll?(tableView)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        #expect(tableView.indexPathsForVisibleRows?.contains(askPath) != true, "Expected ask row just outside visible rows before closure")

        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("e-ans-edge", kind: "answer", text: "Yes", from: "human", question: "q-edge", ts: "2026-10-25T07:50:00Z")
        ])))
        await connection.update { $0.missions[0].asks = [] }
        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()
        #expect(host.feedProjection(for: "562").openAskIDs.isEmpty)

        // Scroll right back onto the ask row and confirm the compact Answered UI is displayed.
        tableView.scrollToRow(at: askPath, at: .middle, animated: false)
        tableView.delegate?.scrollViewDidScroll?(tableView)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        window.layoutIfNeeded()
        #expect(findA11y(identifier: "mission.askAnswered") != nil, "Expected compact Answered ask row after closure while off-screen")
        #expect(findA11y(identifier: "mission.ask") == nil, "Prepared off-screen ask cell retained stale open identifier")
        #expect(findA11y(labelContains: "Needs your input") == nil, "Prepared off-screen ask cell retained stale 'Needs your input' badge")
        #expect(findA11y(identifier: "mission.choice.0") == nil, "Compact Answered ask row must collapse open choice buttons")
    }

    @Test func feedPageGoalRendersAfterMissionStartPreservesAcrossOlderFeedAndIgnoresBlankGoal() async throws {
        try await AppLocale.$timeZoneOverride.withValue(TimeZone(secondsFromGMT: 0)!) {
            try await AppLocale.$override.withValue(Locale(identifier: "en_GB")) {
                var entries: [Companion.FeedEntry] = [
                    try signalEntry("e000", signal: "mission_start", payload: .object(["title": .string("Ship #10")]), from: "system", ts: "2026-12-23T01:00:00Z")
                ]
                for i in 1...110 {
                    let ts = String(format: "2026-12-23T01:%02d:%02dZ", i / 60, i % 60)
                    entries.append(try entry(String(format: "e%03d", i), kind: "message", text: "Message \(i)", from: "coder", ts: ts))
                }
                // Page 1 has entries e011..e110 (no mission_start yet) and carries FeedPage.goal; olderFeed has mission_start with goal == nil.
                let account = try await started(
                    asks: [],
                    feeds: ["562": .init(goal: "  Verify mission feed goal and lifecycle.  ", entries: entries, before: nil)]
                )
                let host = try #require(account.hosts.computer(mac))
                let hosts = account.hosts
                defer { account.finish() }

                await host.loadFeed("562")
                #expect(host.feedGoals["562"] == "Verify mission feed goal and lifecycle.")
                #expect(hosts.feed(for: id).contains { $0.kind == "GOAL" } == false)

                // Loading older page must preserve FeedPage.goal and insert the GOAL row right after mission_start with its timestamp.
                await host.olderFeed("562")
                #expect(host.feedGoals["562"] == "Verify mission feed goal and lifecycle.")
                let feed = hosts.feed(for: id)
                #expect(feed.count == 112)
                #expect(feed[0].kind == "SIGNAL" && feed[0].text == "Mission started: Ship #10")
                #expect(feed[1].kind == "GOAL" && feed[1].id.local == "e000:goal" && feed[1].text == "Verify mission feed goal and lifecycle." && feed[1].time == "01:00")

                // When FeedPage.goal is present, a legacy mission_goal signal does not duplicate as a message row.
                await account.connection(mac).push(.feedAppended(.init(mission: "562", entries: [
                    try signalEntry("e200", signal: "mission_goal", payload: .object(["text": .string("Duplicate legacy goal")]), ts: "2026-12-23T02:00:00Z")
                ])))
                #expect(hosts.feed(for: id).last?.kind == "SIGNAL")

                // Blank FeedPage.goal never emits an empty goal row.
                let blankAccount = try await started(
                    asks: [],
                    feeds: ["562": .init(goal: "   \n\t ", entries: [
                        try signalEntry("s0", signal: "mission_start", payload: .object(["title": .string("No goal")]), from: "system", ts: "2026-12-23T01:00:00Z")
                    ], before: nil)]
                )
                defer { blankAccount.finish() }
                let blankHost = try #require(blankAccount.hosts.computer(mac))
                await blankHost.loadFeed("562")
                #expect(blankHost.feedGoals["562"] == nil)
                #expect(blankAccount.hosts.feed(for: id).map(\.kind) == ["SIGNAL"])
            }
        }
    }

    @Test func chronologicalQuestionLifecycleFoldingHandlesNotesPartialPagesReopenWithdrawReplaceAndUnknownStatus() async throws {
        let account = try await started(asks: [])
        let hosts = account.hosts
        let host = try #require(hosts.computer(mac))
        let connection = account.connection(mac)
        defer { account.finish() }

        func rawEntry(_ fields: [String: JSONValue]) throws -> Companion.FeedEntry {
            try JSONValue.object(fields).decode(Companion.FeedEntry.self)
        }

        // 1. Answer note formatting vs raw choice matching + rejected signals stay non-actionable SIGNAL rows.
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try rawEntry([
                "id": .string("e01"), "ts": .string("2026-12-23T01:00:00Z"), "from": .string("qa"), "to": .array([]),
                "kind": .string("ask"), "question": .string("q-note"), "prompt": .string("Install emulator?"),
                "choices": .array([.string("Authorize"), .string("Skip")])
            ]),
            try rawEntry([
                "id": .string("e02"), "ts": .string("2026-12-23T01:01:00Z"), "from": .string("human"), "to": .array([]),
                "kind": .string("answer"), "question": .string("q-note"), "text": .string("Authorize"), "note": .string("  Only on Friday  ")
            ]),
            try signalEntry("e03", signal: "ask", payload: .object(["prompt": .string("Rejected ask")]), from: "coder", ts: "2026-12-23T01:02:00Z"),
            try signalEntry("e04", signal: "respond", payload: .object(["choice": .string("Rejected respond")]), from: "coder", ts: "2026-12-23T01:02:01Z"),
            try signalEntry("e05", signal: "dismiss_question", payload: .object(["question_id": .string("q-note")]), from: "coder", ts: "2026-12-23T01:02:02Z"),
            try signalEntry("e06", signal: "reopen_question", payload: .object(["question_id": .string("q-note")]), from: "coder", ts: "2026-12-23T01:02:03Z"),
            try signalEntry("e07", signal: "withdraw_question", payload: .object(["question_id": .string("q-note")]), from: "coder", ts: "2026-12-23T01:02:04Z")
        ])))
        var feed = hosts.feed(for: id)
        #expect(feed.count == 6)
        #expect(feed[0].ask?.open == false)
        #expect(feed[0].ask?.outcome == .answered(choice: "Authorize", note: "Only on Friday"))
        #expect(feed[0].ask?.answer == "Authorize — Only on Friday")
        #expect(feed[0].ask?.answerChoice == "Authorize")
        #expect(feed.dropFirst().allSatisfy { $0.kind == "SIGNAL" && $0.ask == nil })

        // 2. Dismiss -> Reopen -> Unknown status (no-op) -> Withdraw -> Replaced chain.
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try rawEntry([
                "id": .string("e10"), "ts": .string("2026-12-23T01:10:00Z"), "from": .string("qa"), "to": .array([]),
                "kind": .string("ask"), "question": .string("q-life"), "prompt": .string("Window access?"),
                "choices": .array([.string("Grant"), .string("Block")])
            ]),
            try rawEntry([
                "id": .string("e11"), "ts": .string("2026-12-23T01:11:00Z"), "from": .string("human"), "to": .array([]),
                "kind": .string("questionUpdate"), "question": .string("q-life"), "status": .string("dismissed"),
                "asker": .string("qa"), "prompt": .string("Window access?")
            ])
        ])))
        let afterDismiss = try #require(hosts.feed(for: id).first { $0.id.local == "e10" })
        #expect(afterDismiss.ask?.open == false && afterDismiss.ask?.outcome == .dismissed)
        #expect(hosts.pendingQuestions(for: id).isEmpty)

        // Unknown future QuestionUpdateStatus is a strict no-op: does not mutate outcome, emit a row, or seed feedAskSenders.
        let countBeforeUnknown = hosts.feed(for: id).count
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try rawEntry([
                "id": .string("e12"), "ts": .string("2026-12-23T01:12:00Z"), "from": .string("human"), "to": .array([]),
                "kind": .string("questionUpdate"), "question": .string("q-life"), "status": .string("futureSnooze"),
                "asker": .string("spoofed")
            ]),
            try rawEntry([
                "id": .string("e12b"), "ts": .string("2026-12-23T01:12:10Z"), "from": .string("human"), "to": .array([]),
                "kind": .string("questionUpdate"), "question": .string("q-future-only"), "status": .string("futureSnooze"),
                "asker": .string("spoofed"), "prompt": .string("Future prompt")
            ]),
            try rawEntry([
                "id": .string("e12c"), "ts": .string("2026-12-23T01:12:20Z"), "from": .string("human"), "to": .array([.string("reviewer")]),
                "kind": .string("answer"), "question": .string("q-future-only"), "text": .string("Ack")
            ])
        ])))
        #expect(hosts.feed(for: id).count == countBeforeUnknown + 1)
        #expect(hosts.feed(for: id).first { $0.id.local == "e10" }?.ask?.outcome == .dismissed)
        #expect(host.questionAsker(mission: "562", question: "q-future-only") == nil)
        let standaloneAfterUnknown = try #require(hosts.feed(for: id).first { $0.id.local == "e12c" })
        #expect(standaloneAfterUnknown.kind == "ANSWER" && standaloneAfterUnknown.recipient?.local == "562-reviewer")

        // Reopen restores the original Ask card in place to pending, folding silently.
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try rawEntry([
                "id": .string("e13"), "ts": .string("2026-12-23T01:13:00Z"), "from": .string("human"), "to": .array([]),
                "kind": .string("questionUpdate"), "question": .string("q-life"), "status": .string("reopened")
            ])
        ])))
        let afterReopen = try #require(hosts.feed(for: id).first { $0.id.local == "e10" })
        #expect(afterReopen.ask?.open == true && afterReopen.ask?.outcome == nil)
        #expect(hosts.pendingQuestions(for: id).map(\.id.local) == ["q-life"])

        // Replacing Ask collapses q-life into .replaced and exposes replacement jump target even after replacement resolves.
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try rawEntry([
                "id": .string("e14"), "ts": .string("2026-12-23T01:14:00Z"), "from": .string("qa"), "to": .array([]),
                "kind": .string("ask"), "question": .string("q-life-v2"), "prompt": .string("Narrowed question?"),
                "choices": .array([.string("Yes")]), "replaces": .string("q-life"), "reason": .string("Narrowed scope")
            ])
        ])))
        let replacedRow = try #require(hosts.feed(for: id).first { $0.id.local == "e10" })
        #expect(replacedRow.ask?.open == false && replacedRow.ask?.outcome == .replaced(replacement: "q-life-v2", reason: "Narrowed scope"))
        let projection = host.feedProjection(for: "562")
        #expect(projection.eventID(forQuestion: "q-life-v2")?.local == "e14")

        // Resolving the replacement via withdrawn keeps projection.eventID(forQuestion:) intact for View new question.
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try rawEntry([
                "id": .string("e15"), "ts": .string("2026-12-23T01:15:00Z"), "from": .string("qa"), "to": .array([]),
                "kind": .string("questionUpdate"), "question": .string("q-life-v2"), "status": .string("withdrawn"),
                "reason": .string("No longer needed")
            ])
        ])))
        let withdrawnRow = try #require(hosts.feed(for: id).first { $0.id.local == "e14" })
        #expect(withdrawnRow.ask?.open == false && withdrawnRow.ask?.outcome == .withdrawn(reason: "No longer needed"))
        #expect(projection.eventID(forQuestion: "q-life-v2")?.local == "e14")

        // 3. Partial-page QuestionUpdate (dismissed / withdrawn) and partial Answer render cleanly before Ask loads,
        // fold without duplication once older page loads Ask, and reopened removes stale partial dismissed rows.
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try rawEntry([
                "id": .string("e20"), "ts": .string("2026-12-23T01:20:00Z"), "from": .string("human"), "to": .array([]),
                "kind": .string("questionUpdate"), "question": .string("q-partial-dismiss"), "status": .string("dismissed"),
                "asker": .string("reviewer"), "prompt": .string("Old dismissed prompt?")
            ]),
            try rawEntry([
                "id": .string("e21"), "ts": .string("2026-12-23T01:21:00Z"), "from": .string("qa"), "to": .array([]),
                "kind": .string("questionUpdate"), "question": .string("q-partial-withdraw"), "status": .string("withdrawn"),
                "reason": .string("Cached"), "asker": .string("qa"), "prompt": .string("Old withdrawn prompt?")
            ]),
            try rawEntry([
                "id": .string("e22"), "ts": .string("2026-12-23T01:22:00Z"), "from": .string("human"), "to": .array([]),
                "kind": .string("answer"), "question": .string("q-partial-ans"), "text": .string("Ship"), "note": .string("Now")
            ])
        ])))
        feed = hosts.feed(for: id)
        let partialDismiss = try #require(feed.first { $0.id.local == "e20" })
        let partialWithdraw = try #require(feed.first { $0.id.local == "e21" })
        let partialAns = try #require(feed.first { $0.id.local == "e22" })
        #expect(partialDismiss.sender == "reviewer" && partialDismiss.text == "Old dismissed prompt?" && partialDismiss.ask?.outcome == .dismissed && partialDismiss.ask?.isPartial == true)
        #expect(partialWithdraw.sender == "qa" && partialWithdraw.text == "Old withdrawn prompt?" && partialWithdraw.ask?.outcome == .withdrawn(reason: "Cached") && partialWithdraw.ask?.isPartial == true)
        #expect(partialAns.kind == "ANSWER" && partialAns.sender == "you" && partialAns.text == "Ship — Now")

        // Reopening the partial dismissed ask removes the partial row cleanly without emitting a reopened row.
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try rawEntry([
                "id": .string("e23"), "ts": .string("2026-12-23T01:23:00Z"), "from": .string("human"), "to": .array([]),
                "kind": .string("questionUpdate"), "question": .string("q-partial-dismiss"), "status": .string("reopened")
            ])
        ])))
        #expect(hosts.feed(for: id).first { $0.id.local == "e20" } == nil)
        #expect(hosts.feed(for: id).first { $0.id.local == "e23" } == nil)

        // When the older page arrives with the original Ask entries, partial rows fold into the original Ask without duplicates.
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try rawEntry([
                "id": .string("e00-withdraw"), "ts": .string("2026-12-23T00:50:00Z"), "from": .string("qa"), "to": .array([]),
                "kind": .string("ask"), "question": .string("q-partial-withdraw"), "prompt": .string("Old withdrawn prompt?"),
                "choices": .array([.string("Yes")]), "outcome": .object(["kind": .string("withdrawn"), "reason": .string("Cached")])
            ]),
            try rawEntry([
                "id": .string("e00-ans"), "ts": .string("2026-12-23T00:51:00Z"), "from": .string("coder"), "to": .array([]),
                "kind": .string("ask"), "question": .string("q-partial-ans"), "prompt": .string("Deploy now?"),
                "choices": .array([.string("Ship")])
            ])
        ])))
        feed = hosts.feed(for: id)
        #expect(feed.filter { $0.ask?.question.local == "q-partial-withdraw" }.count == 1)
        #expect(feed.first { $0.id.local == "e21" } == nil)
        #expect(feed.first { $0.id.local == "e22" } == nil)
        let foldedAns = try #require(feed.first { $0.id.local == "e00-ans" })
        #expect(foldedAns.ask?.outcome == .answered(choice: "Ship", note: "Now"))
    }

    @Test func foldingIsAuthoritativeAcrossOverviewRacesAndOffPageAsksHaveNoFabricatedTime() async throws {
        try await AppLocale.$timeZoneOverride.withValue(TimeZone(secondsFromGMT: 0)!) {
            try await AppLocale.$override.withValue(Locale(identifier: "en_GB")) {
                // Overview has an off-page ask ("q-offpage") plus a loaded ask ("q-loaded").
                let offPage = Companion.Ask(question: "q-offpage", from: "lead", prompt: "Earlier page ask?", choices: ["A", "B"])
                let loaded = Companion.Ask(question: "q-loaded", from: "coder", prompt: "Loaded ask?", choices: nil)
                let account = try await started(asks: [offPage, loaded])
                let hosts = account.hosts
                let connection = account.connection(mac)
                defer { account.finish() }

                // Loaded feed has q-loaded plus a brand-new q-ahead that overview hasn't pushed yet.
                await connection.push(.feedAppended(.init(mission: "562", entries: [
                    try entry("e1", kind: "ask", text: "Loaded ask?", from: "coder", question: "q-loaded", choices: nil, ts: "2026-12-23T01:00:00Z"),
                    try entry("e2", kind: "ask", text: "Ahead of overview?", from: "reviewer", question: "q-ahead", choices: ["Yes"], ts: "2026-12-23T01:05:00Z")
                ])))
                let pending1 = hosts.pendingQuestions(for: id)
                #expect(pending1.map(\.id.local) == ["q-offpage", "q-loaded", "q-ahead"])
                #expect(pending1[0].isOffPage && pending1[0].time == nil)
                #expect(!pending1[1].isOffPage && pending1[1].time == "01:00")
                #expect(!pending1[2].isOffPage && pending1[2].time == "01:05")

                // feedAppended dismisses q-loaded BEFORE overview removes q-loaded: folding wins and overview does not re-add it.
                await connection.push(.feedAppended(.init(mission: "562", entries: [
                    try JSONValue.object([
                        "id": .string("e3"), "ts": .string("2026-12-23T01:06:00Z"), "from": .string("human"), "to": .array([]),
                        "kind": .string("questionUpdate"), "question": .string("q-loaded"), "status": .string("dismissed")
                    ]).decode(Companion.FeedEntry.self)
                ])))
                #expect(hosts.pendingQuestions(for: id).map(\.id.local) == ["q-offpage", "q-ahead"])

                // feedAppended replaces q-offpage BEFORE overview drops q-offpage: q-offpage is suppressed immediately.
                await connection.push(.feedAppended(.init(mission: "562", entries: [
                    try JSONValue.object([
                        "id": .string("e4"), "ts": .string("2026-12-23T01:07:00Z"), "from": .string("lead"), "to": .array([]),
                        "kind": .string("ask"), "question": .string("q-offpage-v2"), "prompt": .string("Replacement"),
                        "choices": .array([.string("Ok")]), "replaces": .string("q-offpage"), "reason": .string("Updated")
                    ]).decode(Companion.FeedEntry.self)
                ])))
                #expect(hosts.pendingQuestions(for: id).map(\.id.local) == ["q-ahead", "q-offpage-v2"])
            }
        }
    }

    @Test func perQuestionMutationSerializationAndConflictRefreshWorkCleanly() async throws {
        let ask = Companion.Ask(question: "q-ser", from: "lead", prompt: "Proceed?", choices: ["Yes", "No"])
        let askEntry = try entry("e01", kind: "ask", text: "Proceed?", from: "lead", question: "q-ser", choices: ["Yes", "No"])
        let account = try await started(asks: [ask], feeds: ["562": .init(entries: [askEntry], before: nil)])
        let hosts = account.hosts
        let host = try #require(hosts.computer(mac))
        let connection = account.connection(mac)
        defer { account.finish() }

        await host.loadFeed("562")

        // While dismissQuestion is in flight, concurrent answer and reopen on the same question are rejected.
        await connection.hold("dismissQuestion")
        let dismissTask = Task { await hosts.dismissQuestion(.init(host: mac, local: "q-ser"), in: id) }
        for _ in 0..<200 where await connection.held == nil { await Task.yield() }
        #expect(host.dismissing.contains("q-ser") && host.isMutatingQuestion("q-ser"))
        #expect(!(await hosts.answer(.init(host: mac, local: "q-ser"), choice: "Yes")))
        #expect(!(await hosts.reopenQuestion(.init(host: mac, local: "q-ser"), in: id)))
        await connection.release()
        #expect(await dismissTask.value)
        #expect(!host.isMutatingQuestion("q-ser"))
        #expect(hosts.feed(for: id).first?.ask?.outcome == .dismissed)

        // Reopen succeeds and restores pending state.
        #expect(await hosts.reopenQuestion(.init(host: mac, local: "q-ser"), in: id))
        #expect(hosts.feed(for: id).first?.ask?.open == true)
        #expect(hosts.pendingQuestions(for: id).map(\.id.local) == ["q-ser"])

        // Simulate conflict error when answering a question dismissed on desktop behind a >100-message gap:
        // host error persists in missionErrors[mission] while overview + feed refresh discards the stale cached prefix
        // and clears pending IDs, header count, and composer targeting.
        let overviewCountBefore = await connection.messages.filter { if case .overview = $0 { return true }; return false }.count
        let feedCountBefore = await connection.messages.filter { if case .feed = $0 { return true }; return false }.count
        let dismissedEntry = try JSONValue.object([
            "id": .string("e02"), "ts": .string("2026-11-11T07:01:00Z"), "from": .string("human"), "to": .array([]),
            "kind": .string("questionUpdate"), "question": .string("q-ser"), "status": .string("dismissed"),
            "asker": .string("lead"), "prompt": .string("Proceed?")
        ]).decode(Companion.FeedEntry.self)
        var gapEntries: [Companion.FeedEntry] = [askEntry, dismissedEntry]
        for i in 3...110 {
            let ts = String(format: "2026-11-11T07:%02d:%02dZ", i / 60, i % 60)
            gapEntries.append(try entry(String(format: "e%03d", i), kind: "message", text: "Later \(i)", from: "coder", ts: ts))
        }
        await connection.setFeed("562", .init(entries: gapEntries, before: nil))
        await connection.update { $0.missions[0].asks = [] }
        #expect(!(await hosts.answer(.init(host: mac, local: "q-ser"), choice: "Yes")))
        #expect(host.missionErrors["562"] == "That question is no longer pending.")
        let overviewCountAfter = await connection.messages.filter { if case .overview = $0 { return true }; return false }.count
        let feedCountAfter = await connection.messages.filter { if case .feed = $0 { return true }; return false }.count
        #expect(overviewCountAfter == overviewCountBefore + 1)
        #expect(feedCountAfter == feedCountBefore + 1)
        #expect(hosts.pendingQuestions(for: id).isEmpty)
        #expect(host.missionHeader("562").pendingAskCount == 0)
        #expect(MissionComposer().freeQuestion(in: hosts, mission: id) == nil)

        // Stale tap on a question already resolved in the loaded feed is rejected client-side even if overview still lists it.
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("e120", kind: "ask", text: "Stale?", from: "lead", question: "q-stale-tap", choices: ["Yes"], ts: "2026-11-11T08:00:00Z"),
            try JSONValue.object([
                "id": .string("e121"), "ts": .string("2026-11-11T08:01:00Z"), "from": .string("human"), "to": .array([]),
                "kind": .string("questionUpdate"), "question": .string("q-stale-tap"), "status": .string("dismissed")
            ]).decode(Companion.FeedEntry.self)
        ])))
        await connection.update {
            $0.missions[0].asks = [.init(question: "q-stale-tap", from: "lead", prompt: "Stale?", choices: ["Yes"])]
        }
        let answersBeforeStaleTap = await connection.messages.filter { if case .answer = $0 { return true }; return false }.count
        #expect(!(await hosts.answer(.init(host: mac, local: "q-stale-tap"), choice: "Yes")))
        let answersAfterStaleTap = await connection.messages.filter { if case .answer = $0 { return true }; return false }.count
        #expect(answersAfterStaleTap == answersBeforeStaleTap)
    }

    @Test func disconnectedGapOnReentryDiscardsStalePrefixPreservesLiveAppendsAndFoldsOnOlderPage() async throws {
        // 1. Cached pending free-text Q -> unfollow -> dismissed on desktop + >100 messages -> re-enter with live append during fetch.
        let askQ = Companion.Ask(question: "q-gap-dismiss", from: "lead", prompt: "Free-text before gap?", choices: nil)
        let askEntry = try entry("e000", kind: "ask", text: "Free-text before gap?", from: "lead", question: "q-gap-dismiss", choices: nil, ts: "2026-12-23T01:00:00Z")
        let account = try await started(asks: [askQ], feeds: ["562": .init(entries: [askEntry], before: nil)])
        let hosts = account.hosts
        let host = try #require(hosts.computer(mac))
        let connection = account.connection(mac)
        defer { account.finish() }

        await host.loadFeed("562")
        #expect(hosts.pendingQuestions(for: id).map(\.id.local) == ["q-gap-dismiss"])
        #expect(host.missionHeader("562").pendingAskCount == 1)
        #expect(MissionComposer().freeQuestion(in: hosts, mission: id)?.id.local == "q-gap-dismiss")

        host.unfollow("562")
        let dismissEntry = try JSONValue.object([
            "id": .string("e001"), "ts": .string("2026-12-23T01:00:30Z"), "from": .string("human"), "to": .array([]),
            "kind": .string("questionUpdate"), "question": .string("q-gap-dismiss"), "status": .string("dismissed"),
            "asker": .string("lead"), "prompt": .string("Free-text before gap?")
        ]).decode(Companion.FeedEntry.self)
        var afterGap: [Companion.FeedEntry] = [askEntry, dismissEntry]
        for i in 2...106 {
            let ts = String(format: "2026-12-23T01:%02d:%02dZ", i / 60, i % 60)
            afterGap.append(try entry(String(format: "e%03d", i), kind: "message", text: "Gap msg \(i)", from: "coder", ts: ts))
        }
        await connection.setFeed("562", .init(entries: afterGap, before: nil))
        await connection.update {
            $0.missions[0].asks = []
            $0.sessions["562-lead"]?.status = WireValue(.working)
            $0.sessions["562-lead"]?.reason = nil
        }

        // Hold .feed during re-entry and push a live feedAppended while fetch is in flight.
        await connection.hold("feed")
        let reloadTask = Task { await host.loadFeed("562") }
        for _ in 0..<200 where await connection.held == nil { await Task.yield() }
        let liveDuringFetch = try entry("e107", kind: "message", text: "Live during fetch", from: "coder", ts: "2026-12-23T01:02:00Z")
        await connection.push(.feedAppended(.init(mission: "562", entries: [liveDuringFetch])))
        await connection.release()
        await reloadTask.value

        // Before paging: stale cached e000 is discarded, liveDuringFetch is preserved, pending/header/composer are clear.
        #expect(hosts.pendingQuestions(for: id).isEmpty)
        #expect(host.missionHeader("562").pendingAskCount == 0)
        #expect(host.missionHeader("562").glyph == .working)
        #expect(!host.missionFeedDetail("562").contains("pending question"))
        #expect(MissionComposer().freeQuestion(in: hosts, mission: id) == nil)
        #expect(hosts.feed(for: id).contains { $0.id.local == "e000" } == false)
        #expect(hosts.feed(for: id).last?.id.local == "e107")
        #expect(host.feedBefore["562"] == "e007")

        // After explicit older paging: e000 + e001 fold into one single Dismissed row without duplicates.
        await host.olderFeed("562")
        #expect(host.feedBefore["562"] == nil)
        let foldedRows = hosts.feed(for: id).filter { $0.ask?.question.local == "q-gap-dismiss" }
        #expect(foldedRows.count == 1)
        #expect(foldedRows[0].id.local == "e000" && foldedRows[0].ask?.open == false && foldedRows[0].ask?.outcome == .dismissed)
        #expect(hosts.pendingQuestions(for: id).isEmpty)

        // 2. Reverse direction: cached dismissal -> unfollow -> reopened on desktop + >100 messages -> re-enter.
        host.unfollow("562")
        let reopenEntry = try JSONValue.object([
            "id": .string("e108"), "ts": .string("2026-12-23T01:03:00Z"), "from": .string("human"), "to": .array([]),
            "kind": .string("questionUpdate"), "question": .string("q-gap-dismiss"), "status": .string("reopened"),
            "asker": .string("lead"), "prompt": .string("Free-text before gap?")
        ]).decode(Companion.FeedEntry.self)
        var reopenedFeed = afterGap + [liveDuringFetch, reopenEntry]
        for i in 109...215 {
            let ts = String(format: "2026-12-23T02:%02d:%02dZ", (i - 109) / 60, (i - 109) % 60)
            reopenedFeed.append(try entry(String(format: "e%03d", i), kind: "message", text: "Post-reopen \(i)", from: "coder", ts: ts))
        }
        await connection.setFeed("562", .init(entries: reopenedFeed, before: nil))
        await connection.update { $0.missions[0].asks = [askQ] }
        await host.loadFeed("562")

        // Before paging: stale cached dismissal is discarded so the reopened ask surfaces immediately as off-page pending.
        let reopenedPending = hosts.pendingQuestions(for: id)
        #expect(reopenedPending.map(\.id.local) == ["q-gap-dismiss"])
        #expect(reopenedPending[0].isOffPage && reopenedPending[0].time == nil)
        #expect(host.missionHeader("562").pendingAskCount == 1)
        #expect(host.missionHeader("562").glyph == .answer)
        #expect(host.missionFeedDetail("562").contains("1 pending question"))
        #expect(MissionComposer().freeQuestion(in: hosts, mission: id)?.id.local == "q-gap-dismiss")

        // Explicit paging brings e000 + e001 + e108 into one contiguous timeline with a single open Ask row.
        while host.feedBefore["562"] != nil {
            await host.olderFeed("562")
        }
        let reopenedRows = hosts.feed(for: id).filter { $0.ask?.question.local == "q-gap-dismiss" }
        #expect(reopenedRows.count == 1)
        #expect(reopenedRows[0].id.local == "e000" && reopenedRows[0].ask?.open == true && reopenedRows[0].ask?.outcome == nil)
        #expect(hosts.pendingQuestions(for: id).first?.feedEventID?.local == "e000")
    }

    @Test func anchorOrderedPendingQuestionsPreserveRelativeOrderAndKeepComposerDraftAcrossArrival() async throws {
        let older = Companion.Ask(question: "q-older", from: "qa", prompt: "Older unseen choice?", choices: ["Yes", "No"])
        let askA = Companion.Ask(question: "q-a", from: "coder", prompt: "Loaded free-text A?", choices: nil)
        let resolved = Companion.Ask(question: "q-resolved", from: "reviewer", prompt: "Already dismissed?", choices: ["Ok"])
        let askB = Companion.Ask(question: "q-b", from: "lead", prompt: "Newer unseen free-text B?", choices: nil)

        let entryA = try entry("e10", kind: "ask", text: "Loaded free-text A?", from: "coder", question: "q-a", choices: nil, ts: "2026-12-23T01:10:00Z")
        let entryResolved = try entry("e11", kind: "ask", text: "Already dismissed?", from: "reviewer", question: "q-resolved", choices: ["Ok"], ts: "2026-12-23T01:11:00Z")
        let dismissResolved = try JSONValue.object([
            "id": .string("e12"), "ts": .string("2026-12-23T01:12:00Z"), "from": .string("human"), "to": .array([]),
            "kind": .string("questionUpdate"), "question": .string("q-resolved"), "status": .string("dismissed")
        ]).decode(Companion.FeedEntry.self)

        let account = try await started(
            asks: [older, askA],
            feeds: ["562": .init(entries: [entryA, entryResolved, dismissResolved], before: "e10")]
        )
        let hosts = account.hosts
        let host = try #require(hosts.computer(mac))
        let connection = account.connection(mac)
        defer { account.finish() }

        await host.loadFeed("562")
        let composer = MissionComposer()
        composer.answer = "Draft reply for A"
        #expect(hosts.pendingQuestions(for: id).map(\.id.local) == ["q-older", "q-a"])
        #expect(composer.freeQuestion(in: hosts, mission: id)?.id.local == "q-a")

        // Overview arrives with [older unseen, A, resolved (stale), newer unseen B] BEFORE B's feedAppended:
        // A anchors relative order so B stays AFTER A, resolved stays suppressed, and composer stays on A with draft intact.
        let targetBefore = composer.freeQuestion(in: hosts, mission: id)?.id
        await connection.update { $0.missions[0].asks = [older, askA, resolved, askB] }
        let pendingBeforeBFeed = hosts.pendingQuestions(for: id)
        #expect(pendingBeforeBFeed.map(\.id.local) == ["q-older", "q-a", "q-b"])
        #expect(pendingBeforeBFeed.map(\.isOffPage) == [true, false, true])
        #expect(composer.freeQuestion(in: hosts, mission: id)?.id == targetBefore)
        #expect(composer.answer == "Draft reply for A")

        // Feed-only ask F ahead of overview is retained after the anchors without disturbing [older, A, B].
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try entry("e13", kind: "ask", text: "Newer unseen free-text B?", from: "lead", question: "q-b", choices: nil, ts: "2026-12-23T01:13:00Z"),
            try entry("e14", kind: "ask", text: "Feed-only ahead F?", from: "qa", question: "q-feed-only", choices: ["Go"], ts: "2026-12-23T01:14:00Z")
        ])))
        let pendingAfterBFeed = hosts.pendingQuestions(for: id)
        #expect(pendingAfterBFeed.map(\.id.local) == ["q-older", "q-a", "q-b", "q-feed-only"])
        #expect(pendingAfterBFeed.map(\.isOffPage) == [true, false, false, false])
        #expect(composer.freeQuestion(in: hosts, mission: id)?.id == targetBefore)
        #expect(composer.answer == "Draft reply for A")
    }

    @Test func pendingBarStateCyclesOldestFirstTogglesReviewAndReconcilesOnLoadOlder() {
        let q1 = PendingMissionQuestion(
            question: .init(host: mac, local: "q1"), missionID: id, feedEventID: nil,
            sender: "qa", prompt: "Off-page oldest?", choices: ["A", "B"], time: nil
        )
        let q2 = PendingMissionQuestion(
            question: .init(host: mac, local: "q2"), missionID: id, feedEventID: FeedID(host: mac, local: "e20"),
            sender: "reviewer", prompt: "Loaded newer?", choices: [], time: "16:04"
        )
        let loadedQ1 = PendingMissionQuestion(
            question: .init(host: mac, local: "q1"), missionID: id, feedEventID: FeedID(host: mac, local: "e05"),
            sender: "qa", prompt: "Off-page oldest?", choices: ["A", "B"], time: "15:31"
        )
        var state = MissionPendingBarState()

        #expect(!state.isVisible(pendingQuestions: [], visibleAsks: [], stopped: false))
        #expect(!state.isVisible(pendingQuestions: [q1, q2], visibleAsks: [], stopped: true))
        #expect(state.isVisible(pendingQuestions: [q1, q2], visibleAsks: [FeedID(host: mac, local: "e20")], stopped: false))
        #expect(!state.isVisible(pendingQuestions: [loadedQ1, q2], visibleAsks: [FeedID(host: mac, local: "e05"), FeedID(host: mac, local: "e20")], stopped: false))

        // Oldest buried ask selected first, cycling wraps cleanly both forward and backward.
        #expect(state.currentIndex(in: [q1, q2], visibleAsks: []) == 0)
        state.step(by: 1, in: [q1, q2], visibleAsks: [])
        #expect(state.currentIndex(in: [q1, q2], visibleAsks: []) == 1)
        state.step(by: 1, in: [q1, q2], visibleAsks: [])
        #expect(state.currentIndex(in: [q1, q2], visibleAsks: []) == 0)
        state.step(by: -1, in: [q1, q2], visibleAsks: [])
        #expect(state.currentIndex(in: [q1, q2], visibleAsks: []) == 1)
        state.step(by: -1, in: [q1, q2], visibleAsks: [])
        #expect(state.currentIndex(in: [q1, q2], visibleAsks: []) == 0)

        // Toggling Review expands inline sheet for off-page ask; stepping away closes it.
        state.toggleReview(for: q1)
        #expect(state.isReviewing(q1, stopped: false))
        state.step(by: 1, in: [q1, q2], visibleAsks: [])
        #expect(!state.isReviewing(q1, stopped: false))

        // Re-opening Review and then loading the older page closes sheet and returns the newly loaded FeedID to jump to.
        state.toggleReview(for: q1)
        #expect(state.isReviewing(q1, stopped: false))
        let jumpID = state.reconcile(with: [loadedQ1, q2], visibleAsks: [])
        #expect(jumpID == FeedID(host: mac, local: "e05"))
        #expect(state.reviewingQuestionID == nil)

        // Compact resolved row height estimator returns compact height vs pending card height.
        let pendingCard = DemoFeedEvent(
            id: FeedID(host: mac, local: "k1"), sender: "qa", recipient: nil, kind: "ASK", text: "Install?", time: "15:31",
            ask: .init(question: .init(host: mac, local: "q1"), choices: ["A", "B", "C", "D", "E", "F"], open: true, outcome: nil)
        )
        let resolvedRow = DemoFeedEvent(
            id: FeedID(host: mac, local: "k1"), sender: "qa", recipient: nil, kind: "ASK", text: "Install?", time: "15:31",
            ask: .init(question: .init(host: mac, local: "q1"), choices: ["A", "B", "C", "D", "E", "F"], open: false, outcome: .answered(choice: "A", note: "Friday"))
        )
        let goalRow = DemoFeedEvent(id: FeedID(host: mac, local: "g1"), sender: "you", recipient: nil, kind: "GOAL", text: "Ship #10.", time: "15:28", ask: nil)
        let pendingEst = MissionFeedRowHeightEstimator.estimate(for: pendingCard, contentWidth: 393, bodyFontSize: 15, metaFontSize: 12, avatarSize: 28, choiceMinHeight: 40, askScrollHeight: 280)
        let resolvedEst = MissionFeedRowHeightEstimator.estimate(for: resolvedRow, contentWidth: 393, bodyFontSize: 15, metaFontSize: 12, avatarSize: 28, choiceMinHeight: 40, askScrollHeight: 280)
        let goalEst = MissionFeedRowHeightEstimator.estimate(for: goalRow, contentWidth: 393, bodyFontSize: 15, metaFontSize: 12, avatarSize: 28, choiceMinHeight: 40, askScrollHeight: 280)
        #expect(resolvedEst < pendingEst - 150)
        #expect(goalEst >= 56 && goalEst < 120)
    }

    @Test func olderHostGatesDismissAndReopenWhileKeepingLegacyGoalAndRouterFallback() async throws {
        let ask = Companion.Ask(question: "legacy-q", from: "coder", prompt: "Legacy?", choices: ["Yes"])
        let account = try await started(
            asks: [ask],
            features: legacyFeatures(),
            feeds: ["562": .init(entries: [
                try signalEntry("s0", signal: "mission_goal", payload: .object(["text": .string("Legacy goal")]), ts: "2026-12-23T01:00:00Z"),
                try entry("a1", kind: "ask", text: "Legacy?", from: "router", question: "legacy-q", choices: ["Yes"], ts: "2026-12-23T01:01:00Z")
            ], before: nil)]
        )
        let hosts = account.hosts
        let host = try #require(hosts.computer(mac))
        defer { account.finish() }

        await host.loadFeed("562")
        let feed = hosts.feed(for: id)
        #expect(feed.count == 2)
        #expect(feed[0].sender == "you" && feed[0].text == "Legacy goal" && feed[0].kind == nil)
        #expect(feed[1].sender == "coder" && feed[1].ask?.open == true)
        #expect(!(await hosts.dismissQuestion(.init(host: mac, local: "legacy-q"), in: id)))
        #expect(!(await hosts.reopenQuestion(.init(host: mac, local: "legacy-q"), in: id)))
        #expect(await hosts.answer(.init(host: mac, local: "legacy-q"), choice: "Yes"))
        #expect(hosts.feed(for: id)[1].ask?.open == false && hosts.feed(for: id)[1].ask?.answer == "Yes")
    }

    @Test func hostedMissionFeedCoversGoalDismissReopenReplacedJumpStickyBarAndOffPageReview() async throws {
        let mid = MissionID(host: mac, local: "562")
        var allEntries: [Companion.FeedEntry] = [
            try signalEntry("e000", signal: "mission_start", payload: .object(["title": .string("Live Lifecycle")]), from: "system", ts: "2026-12-23T01:00:00Z"),
            try entry("e001", kind: "ask", text: "Off-page install?", from: "qa", question: "q-off", choices: ["Authorize", "Skip"], ts: "2026-12-23T01:01:00Z")
        ]
        for i in 2...110 {
            let ts = String(format: "2026-12-23T01:%02d:%02dZ", i / 60, i % 60)
            allEntries.append(try entry(String(format: "e%03d", i), kind: "message", text: "History message \(i)", from: "coder", ts: ts))
        }
        // Page 1 (newest 100) has e013..e112: include replaced ask, replacement ask (pending), and a free-text ask.
        allEntries.append(try JSONValue.object([
            "id": .string("e111"), "ts": .string("2026-12-23T02:00:00Z"), "from": .string("qa"), "to": .array([]),
            "kind": .string("ask"), "question": .string("q-old"), "prompt": .string("Superseded prompt?"),
            "choices": .array([.string("Old")]),
            "outcome": .object(["kind": .string("replaced"), "replacement": .string("q-new"), "reason": .string("Narrowed")])
        ]).decode(Companion.FeedEntry.self))
        allEntries.append(try JSONValue.object([
            "id": .string("e112"), "ts": .string("2026-12-23T02:01:00Z"), "from": .string("qa"), "to": .array([]),
            "kind": .string("ask"), "question": .string("q-new"), "prompt": .string("Approve combined patch?"),
            "choices": .array([.string("Approve"), .string("Block")]),
            "replaces": .string("q-old"), "reason": .string("Narrowed")
        ]).decode(Companion.FeedEntry.self))

        let account = try await started(
            asks: [
                .init(question: "q-off", from: "qa", prompt: "Off-page install?", choices: ["Authorize", "Skip"]),
                .init(question: "q-new", from: "qa", prompt: "Approve combined patch?", choices: ["Approve", "Block"])
            ],
            feeds: ["562": .init(goal: "Ship mission feed #10 cleanly.", entries: allEntries, before: nil)]
        )
        let store = account.hosts
        let host = try #require(store.computer(mac))
        defer { account.finish() }

        let controller = UIHostingController(rootView: ContentView().environment(store))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prev = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; prev?.makeKey() }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))

        store.path.append(.mission(mid))
        for _ in 0..<80 {
            if let nav = SwipeBackDelegate.shared.navigation,
               nav.viewControllers.count == 2,
               nav.transitionCoordinator == nil,
               host.feeds["562"]?.count == 100 {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(350))
        window.layoutIfNeeded()

        func findA11y(identifier: String? = nil, labelContains: String? = nil) -> NSObject? {
            var visited: Set<ObjectIdentifier> = []
            func walk(_ node: Any) -> NSObject? {
                let obj = node as AnyObject
                guard visited.insert(ObjectIdentifier(obj)).inserted else { return nil }
                if let el = node as? NSObject {
                    if let identifier, let id = el.value(forKey: "accessibilityIdentifier") as? String, id == identifier {
                        return el
                    }
                    if let labelContains, let label = el.accessibilityLabel, label.contains(labelContains) {
                        return el
                    }
                    if let children = el.accessibilityElements {
                        for c in children { if let f = walk(c) { return f } }
                    } else {
                        let count = el.accessibilityElementCount()
                        if count != NSNotFound && count > 0 {
                            for i in 0..<count {
                                if let c = el.accessibilityElement(at: i), let f = walk(c) { return f }
                            }
                        }
                    }
                }
                if let v = node as? UIView {
                    for s in v.subviews { if let f = walk(s) { return f } }
                }
                return nil
            }
            return walk(window)
        }

        // 1. Sticky bar is visible because q-off is off-page (2 pending), shows Earlier page + Review button.
        #expect(findA11y(identifier: "mission.pendingBar") != nil)
        let reviewBtn = try #require(findA11y(identifier: "mission.askReview"))
        #expect(reviewBtn.accessibilityActivate())
        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()
        #expect(findA11y(identifier: "mission.askReviewSheet") != nil)
        #expect(findA11y(identifier: "mission.askReview.loadOlder") != nil)
        #expect(findA11y(identifier: "mission.askReview.dismiss") != nil)
        #expect(findA11y(labelContains: "→ you") != nil)

        // 2. Stepper switches from 1/2 (off-page) to 2/2 (loaded) and hides review sheet.
        let nextBtn = try #require(findA11y(identifier: "mission.askNext"))
        #expect(nextBtn.accessibilityActivate())
        try await Task.sleep(for: .milliseconds(200))
        window.layoutIfNeeded()
        #expect(findA11y(identifier: "mission.askReviewSheet") == nil)
        #expect(findA11y(identifier: "mission.askJump") != nil)

        // 3. Dismiss loaded ask via header × Dismiss button -> collapses to Dismissed by you + Reopen button.
        let dismissBtn = try #require(findA11y(identifier: "mission.ask.dismiss"))
        #expect(dismissBtn.accessibilityActivate())
        try await Task.sleep(for: .milliseconds(300))
        window.layoutIfNeeded()
        #expect(findA11y(identifier: "mission.askDismissed") != nil)
        let reopenBtn = try #require(findA11y(identifier: "mission.ask.reopen"))
        #expect(reopenBtn.accessibilityActivate())
        try await Task.sleep(for: .milliseconds(300))
        window.layoutIfNeeded()
        #expect(findA11y(identifier: "mission.ask") != nil)

        // 4. Replaced row shows View new question button cleanly alongside Runner Light + XL text size.
        #expect(findA11y(identifier: "mission.askReplaced") != nil)
        #expect(findA11y(identifier: "mission.ask.viewReplacement") != nil)

        defer { Palette.apply(.runner) }
        store.appearance.mode = .light
        store.appearance.lightTheme = .runnerLight
        store.appearance.textSize = .extraLarge
        try await Task.sleep(for: .milliseconds(200))
        window.layoutIfNeeded()
        #expect(findA11y(identifier: "mission.ask") != nil)
        #expect(findA11y(identifier: "mission.ask.dismiss") != nil)
    }
}

extension MissionScreenTests {
    private func photoComposer(count: Int = 1, in composer: MissionComposer = MissionComposer()) async throws -> MissionComposer {
        let data = try PhotoTests.data()
        composer.photos.add((1...count).map { i in PhotoInput(name: "screen-\(i)") { data } })
        for _ in 0..<200 where composer.photos.preparing { try await Task.sleep(for: .milliseconds(5)) }
        try #require(composer.photos.ready)
        return composer
    }

    @Test func mentionGuardAndRecipientLossNeverBroadcast() async throws {
        let account = try await started(asks: [], features: MockConnection.features + ["upload", "postAttachments"], scripted: true)
        defer { account.finish() }
        let hosts = account.hosts, connection = account.connection(mac)
        let slots = try #require(hosts.mission(id)?.slots)
        let coder = try #require(slots.first { $0.handle == "coder" })
        let composer = try await photoComposer()
        for address in ["@", "  @cod", "\n @unknown hi", " @coder, @lead: hi"] {
            composer.message = address
            #expect(!composer.canSend(in: hosts, mission: id))
            #expect(await !composer.submit(in: hosts, mission: id))
        }
        composer.address(coder)
        #expect(composer.message == "@lead: hi")
        #expect(composer.canSend(in: hosts, mission: id))
        composer.address(nil)
        #expect(!composer.canSend(in: hosts, mission: id))
        composer.address(coder)
        #expect(composer.message == "hi")
        composer.rosterChanged(slots.filter { $0.id != coder.id })
        composer.rosterChanged(slots)
        #expect(composer.unavailable && composer.recipient?.handle == "coder")
        #expect(await !composer.submit(in: hosts, mission: id))
        #expect(await !connection.messages.contains { $0.requestName == "uploadStart" })
        composer.address(nil)
        composer.message = "Ask @lead"
        #expect(composer.canSend(in: hosts, mission: id))
        composer.address(coder)
        #expect(composer.message == "Ask @lead" && composer.photos.ready)
        composer.photos.remove(composer.photos.items[0].id)
        composer.message = " "
        #expect(!composer.canSend(in: hosts, mission: id))
    }

    @Test(arguments: [true, false]) func singlePhotoPostAndEcho(eventFirst: Bool) async throws {
        let account = try await started(asks: [], features: MockConnection.features + ["upload", "postAttachments"], scripted: true,
                                        feeds: ["562": .init(entries: [], before: nil)])
        defer { account.finish() }
        let hosts = account.hosts, connection = account.connection(mac), host = try #require(hosts.computer(mac))
        await host.loadFeed("562")
        let composer = try await photoComposer(count: 2)
        if eventFirst {
            composer.message = "  @coder: Check @lead  "
            composer.address(hosts.mission(id)?.slots.first { $0.handle == "coder" })
        }
        let caption = eventFirst ? "Check @lead" : ""
        let event = try entry("posted", kind: "message", text: caption, from: "human")
        let push = Companion.HostMessage.feedAppended(.init(mission: "562", entries: [event]))
        await connection.hold("post")
        let task = Task { await composer.submit(in: hosts, mission: id) }
        for _ in 0..<200 where await connection.held == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(composer.photos.confirming && !composer.canSend(in: hosts, mission: id))
        if eventFirst { await connection.push(push) }
        await connection.release()
        #expect(await task.value)
        await connection.push(push)
        #expect(host.feedProjection(for: "562").events.filter { $0.id.local == "posted" }.count == 1)
        #expect(!composer.hasContent && composer.recipient == nil)
        let messages = await connection.messages
        let starts = messages.compactMap { if case .uploadStart(let start) = $0 { return start }; return nil as Companion.UploadStartRequest? }
        #expect(starts.count == 2 && starts.allSatisfy { $0.terminalSession == nil })
        let posts = messages.compactMap { if case .post(let post) = $0 { return post }; return nil as Companion.PostRequest? }
        #expect(posts.count == 1)
        #expect(posts.first?.text == caption && posts.first?.to == (eventFirst ? ["coder"] : []))
        #expect(posts.first?.uploads == starts.map { "photo-\($0.id)" })
    }

    @Test func unsupportedImageNoticeClearsWhenReturningToPlainText() async throws {
        let account = try await started(asks: [], scripted: true)
        defer { account.finish() }
        let composer = MissionComposer()
        composer.photos.notice = "Unsupported"
        composer.message = "Update"
        #expect(composer.photos.notice == nil)
        composer.photos.notice = "Unsupported"
        composer.address(account.hosts.mission(id)?.slots.first)
        #expect(composer.photos.notice == nil)
        composer.photos.notice = "Unsupported"
        #expect(await composer.submit(in: account.hosts, mission: id))
        #expect(composer.photos.notice == nil)
    }

    @Test(arguments: ["uploadStart", "uploadChunk"])
    func cancellingBeforeReplyImmediatelyUnlocksFeedAndCleansUp(held: String) async throws {
        let account = try await started(asks: [], features: MockConnection.features + ["upload", "postAttachments"], scripted: true)
        defer { account.finish() }
        let hosts = account.hosts, connection = account.connection(mac), host = try #require(hosts.computer(mac))
        let composer = try await photoComposer(in: host.feedProjection(for: id.local).composer)
        composer.message = "Retain me"
        await connection.hold(held)
        let send = Task { await composer.submit(in: hosts, mission: id) }
        for _ in 0..<200 where await connection.held == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(host.posting.contains(id.local) && composer.photos.locked)
        composer.photos.cancel()
        for _ in 0..<100 where host.posting.contains(id.local) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!host.posting.contains(id.local) && composer.canSend(in: hosts, mission: id))
        #expect(composer.message == "Retain me" && composer.photos.ready)
        #expect(await connection.held != nil)
        await connection.release()
        #expect(await !send.value)
        for _ in 0..<100 where await !connection.messages.contains(where: { $0.requestName == "uploadCancel" }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let messages = await connection.messages
        #expect(messages.filter { $0.requestName == "uploadCancel" }.count == 1)
        #expect(!messages.contains { $0.requestName == "post" })
    }

    @Test func switchingRoutePreservesOnlyTheOriginatingMissionDraft() async throws {
        let account = try await started(asks: [], features: MockConnection.features + ["upload", "postAttachments"], scripted: true)
        defer { account.finish() }
        let hosts = account.hosts, connection = account.connection(mac), host = try #require(hosts.computer(mac))
        let composer = try await photoComposer(in: host.feedProjection(for: id.local).composer)
        composer.address(hosts.mission(id)?.slots.first)
        composer.message = "Keep here"
        await connection.hold("uploadChunk")
        let upload = Task { await composer.submit(in: hosts, mission: id) }
        for _ in 0..<200 where await connection.held == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(composer.photos.progress?.bytes == 0)
        await connection.event(.routeSwitching)
        #expect(!composer.photos.locked && composer.photos.failure != nil)
        #expect(!host.feedProjection(for: "other").composer.hasContent)
        await connection.release()
        #expect(await !upload.value)
        #expect(host.feedProjection(for: id.local).composer === composer)
        #expect(composer.photos.ready && composer.recipient != nil && composer.message == "Keep here")
        #expect(await !connection.messages.contains { $0.requestName == "post" })
    }

    @Test func questionDuringUploadAndRecipientLoss() async throws {
        let account = try await started(asks: [], features: MockConnection.features + ["upload", "postAttachments"], scripted: true)
        defer { account.finish() }
        let hosts = account.hosts, connection = account.connection(mac)
        let host = try #require(hosts.computer(mac))
        let composer = try await photoComposer(in: host.feedProjection(for: id.local).composer)
        composer.address(hosts.mission(id)?.slots.first { $0.handle == "reviewer" })
        composer.message = "Keep this caption"
        await connection.hold("uploadChunk")
        let upload = Task { await composer.submit(in: hosts, mission: id) }
        for _ in 0..<200 where await connection.held == nil { try await Task.sleep(for: .milliseconds(5)) }
        await connection.update {
            $0.missions[0].asks = [.init(question: "new", from: "lead", prompt: "Ready?", choices: nil)]
        }
        #expect(composer.freeQuestion(in: hosts, mission: id) == nil)
        await connection.update { $0.missions[0].members.removeAll { $0.handle == "reviewer" } }
        #expect(composer.unavailable && !composer.photos.locked)
        await connection.release()
        #expect(await !upload.value)
        #expect(composer.photos.ready && composer.unavailable)
        #expect(composer.freeQuestion(in: hosts, mission: id)?.id.local == "new")
        #expect(await !composer.submit(in: hosts, mission: id))
        composer.answer = "Yes"
        #expect(await composer.submit(in: hosts, mission: id))
        #expect(composer.message == "Keep this caption" && composer.recipient?.handle == "reviewer")
        #expect(await !connection.messages.contains { $0.requestName == "post" })
    }
}

extension MissionScreenTests {
    @Test func mixedAttachmentsAndCountOnlyHistoryKeepEmptyCaptionsAndHostIndices() async throws {
        let raw = #"{"id":"a","from":"qa","to":[],"ts":"2026-11-10T00:00:00Z","kind":"message","text":"","attachmentCount":4,"attachments":[{"kind":"file","index":0,"name":"notes"},{"kind":"image","index":2,"name":"a.png","width":300,"height":600},{"kind":"future","index":5},{"kind":"image","index":7,"missing":true}]}"#
        let entry = try JSONDecoder().decode(Companion.FeedEntry.self, from: Data(raw.utf8))
        let account = try await started(asks: [], scripted: true, feeds: ["562": .init(entries: [entry], before: "a")])
        defer { account.finish() }
        let host = try #require(account.hosts.computer(mac)), channel = account.connection(mac)
        await host.loadFeed("562")
        let projection = host.feedProjection(for: "562")
        let first = try #require(projection.events.first)
        #expect(first.images.map(\.index) == [2, 7] && first.otherCount == 2)
        #expect(first.attachments[2].kind.rawValue == "future")
        #expect(first.images.last?.missing == true && first.text.isEmpty)
        #expect(first.attachmentHeight >= 276)
        var older = entry
        older.id = "0"
        older.ts = "2026-11-09T00:00:00Z"
        older.attachments = nil
        await channel.setFeed("562", .init(entries: [older], before: nil))
        await host.olderFeed("562")
        #expect(projection.events.first?.otherCount == 4 && projection.events.last == first)
        var next = entry
        next.id = "b"
        next.ts = "2026-11-11T00:00:00Z"
        next.content = .message("Caption")
        await channel.push(.feedAppended(.init(mission: "562", entries: [next, next])))
        #expect(projection.events.count == 3)
        #expect(projection.events.last?.images.map(\.index) == [2, 7] && projection.events.last?.text == "Caption")
    }
}

extension MissionScreenTests {
    @Test func visiblePhotoOnlyRowFetchesThumbnailWithoutPostingRights() async throws {
        guard case .feedAppended(let push) = try CompanionFixtures.host("feed_appended_attachments") else {
            Issue.record("Missing photo fixture")
            return
        }
        var item = try #require(push.entries.first)
        item.content = .message("")
        let account = try await started(asks: [], features: ["postAttachments"], scripted: true,
                                        feeds: ["562": .init(entries: [item], before: nil)])
        defer { account.finish() }
        let host = try #require(account.hosts.computer(mac)), connection = account.connection(mac)
        await host.loadFeed("562")
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 667))
        window.rootViewController = UIHostingController(rootView: MissionView(id: id).environment(account.hosts))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        for _ in 0..<100 {
            window.layoutIfNeeded()
            if await connection.messages.contains(where: { $0.requestName == "attachmentFetch" }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let fetches = await connection.messages.compactMap { message -> Companion.AttachmentFetchRequest? in
            if case .attachmentFetch(let fetch) = message { return fetch }
            return nil
        }
        let first = try #require(fetches.first)
        #expect(first.eventId == item.id && first.index == 0 && first.mission == "562")
        #expect(fetches.allSatisfy { $0.variant == .thumbnail })
    }
}
