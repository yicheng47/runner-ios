import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Runner

@MainActor struct ViewedAndOverviewRetryTests {
    private let mac = MockData.mac

    private func startedHost(
        overview: Companion.Overview,
        features: [String] = MockConnection.features,
        scripted: Bool = false,
        overviewRetryDelay: @escaping @MainActor (Int) -> Duration = HostStore.overviewRetryDelay(forFailureCount:)
    ) async throws -> (host: HostStore, connection: MockConnection) {
        let connection = MockConnection(overview: overview, features: features, scripted: scripted)
        let host = HostStore(
            computer: .init(id: mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true),
            pairing: nil,
            connection: connection,
            overviewRetryDelay: overviewRetryDelay
        )
        host.start()
        for _ in 0..<200 where host.overview == nil || (host.features.isEmpty && !features.isEmpty) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(host.overview != nil)
        return (host, connection)
    }

    private func markViewedSessions(on connection: MockConnection) async -> [String] {
        await connection.messages.compactMap { message in
            if case .markViewed(let request) = message { return request.session }
            return nil
        }
    }

    private func findElement(in root: Any, id targetID: String) -> NSObject? {
        guard let el = root as? NSObject else { return nil }
        let idSelector = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
        if el.responds(to: idSelector), (el.value(forKey: "accessibilityIdentifier") as? String) == targetID {
            return el
        }
        if let children = el.accessibilityElements {
            for child in children {
                if let found = findElement(in: child, id: targetID) { return found }
            }
        }
        let count = el.accessibilityElementCount()
        if count != NSNotFound && count > 0 {
            for i in 0..<count {
                if let child = el.accessibilityElement(at: i), let found = findElement(in: child, id: targetID) {
                    return found
                }
            }
        }
        if let view = el as? UIView {
            for subview in view.subviews {
                if let found = findElement(in: subview, id: targetID) { return found }
            }
        }
        return nil
    }

    @Test func markViewedSendsOncePerStatusClearsHostUnreadAndPersistsAcrossRelaunch() async throws {
        var overview = MockData.overview(for: mac)
        overview.sessions["retry"]?.status = WireValue(.stopped)
        overview.sessions["retry"]?.unread = true

        let connection = MockConnection(overview: overview)
        let account = try await MockAccount([
            .init(id: mac, name: "MacBook Pro", overview: overview)
        ]) { _ in connection }.start()
        defer { account.finish() }

        let store = account.hosts
        let host = try #require(store.computer(mac))
        #expect(host.activeRows.contains { $0.localID == "retry" })
        #expect(host.isUnread("retry"))

        let token = UUID()
        let chatID = SessionID(host: mac, local: "retry")
        store.beginViewing(chatID, token: token)
        #expect(!host.isUnread("retry"))
        #expect(!host.activeRows.contains { $0.localID == "retry" })

        for _ in 0..<200 where host.overview?.sessions["retry"]?.unread != false {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(host.overview?.sessions["retry"]?.unread == false)
        #expect(await markViewedSessions(on: connection) == ["retry"])

        // Re-marking or re-applying the same overview never sends another ack.
        store.markRead(.session(chatID))
        host.applyOverview(try #require(host.overview))
        try await Task.sleep(for: .milliseconds(25))
        #expect(await markViewedSessions(on: connection) == ["retry"])

        store.endViewing(chatID, token: token)

        // A fresh HostStore (simulating cold relaunch) against the same host stays read and out of Active.
        await host.stop()
        let relaunched = HostStore(
            computer: .init(id: mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true),
            pairing: nil,
            connection: connection
        )
        relaunched.start()
        defer { Task { await relaunched.stop() } }
        for _ in 0..<200 where relaunched.overview == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!relaunched.isUnread("retry"))
        #expect(!relaunched.activeRows.contains { $0.localID == "retry" })
        #expect(await markViewedSessions(on: connection) == ["retry"])
    }

    @Test func markViewedGatesOnReadStateFeatureConnectionAndOverviewCurrent() async throws {
        var overview = MockData.overview(for: mac)
        overview.sessions["retry"]?.status = WireValue(.stopped)
        overview.sessions["retry"]?.unread = true
        overview.sessions["shortcuts"]?.unread = false

        // 1. Read sessions send nothing.
        let (host, connection) = try await startedHost(overview: overview)
        defer { Task { await host.stop() } }
        host.markRead("shortcuts")
        try await Task.sleep(for: .milliseconds(25))
        #expect(await markViewedSessions(on: connection).isEmpty)

        // 2. Host without markViewed keeps locallyRead and sends nothing.
        let legacyFeatures = MockConnection.features.filter { $0 != "markViewed" }
        let (legacyHost, legacyConnection) = try await startedHost(overview: overview, features: legacyFeatures)
        defer { Task { await legacyHost.stop() } }
        legacyHost.markRead("retry")
        #expect(!legacyHost.isUnread("retry"))
        try await Task.sleep(for: .milliseconds(25))
        #expect(await markViewedSessions(on: legacyConnection).isEmpty)

        // 3. Disconnected and connected-before-overviewCurrent send nothing; once overviewCurrent becomes true while on screen, sends once.
        await connection.state(.reconnecting)
        let viewToken = UUID()
        host.beginViewing("retry", token: viewToken)
        #expect(!host.isUnread("retry"))
        try await Task.sleep(for: .milliseconds(25))
        #expect(await markViewedSessions(on: connection).isEmpty)

        await connection.failNextOverview(.init(code: "failed", message: "Timed out"))
        await connection.state(.connected)
        await connection.push(.welcome(.init(version: 1, name: "Mac", runnerVersion: "0.21.3", platform: "macos", features: MockConnection.features)))
        for _ in 0..<200 where host.error == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(host.state == .connected && !host.overviewCurrent)
        host.markRead("retry")
        try await Task.sleep(for: .milliseconds(25))
        #expect(await markViewedSessions(on: connection).isEmpty)

        await connection.update { $0.sessions["retry"]?.unread = true }
        for _ in 0..<200 where host.overview?.sessions["retry"]?.unread != false {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(host.overviewCurrent)
        #expect(await markViewedSessions(on: connection) == ["retry"])
        host.endViewing(token: viewToken)
    }

    @Test func markViewedReAcksOnNewUnreadStatusWhileOnScreenAndStopsAfterEndViewing() async throws {
        var overview = MockData.overview(for: mac)
        overview.sessions["shortcuts"]?.status = WireValue(.idle)
        overview.sessions["shortcuts"]?.unread = false

        let connection = MockConnection(overview: overview)
        let account = try await MockAccount([
            .init(id: mac, name: "MacBook Pro", overview: overview)
        ]) { _ in connection }.start()
        defer { account.finish() }

        let store = account.hosts
        let host = try #require(store.computer(mac))
        let chatID = SessionID(host: mac, local: "shortcuts")
        let token = UUID()

        store.beginViewing(chatID, token: token)
        try await Task.sleep(for: .milliseconds(20))
        #expect(await markViewedSessions(on: connection).isEmpty)

        // First unread completion while on screen -> 1 ack.
        await connection.status("shortcuts", .working, unread: false)
        await connection.status("shortcuts", .idle, unread: true)
        for _ in 0..<200 where host.overview?.sessions["shortcuts"]?.unread != false {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await markViewedSessions(on: connection) == ["shortcuts"])

        // Second unread completion while still on screen -> 2nd ack.
        await connection.status("shortcuts", .working, unread: false)
        await connection.status("shortcuts", .idle, unread: true)
        for _ in 0..<200 where await markViewedSessions(on: connection).count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        for _ in 0..<200 where host.overview?.sessions["shortcuts"]?.unread != false {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await markViewedSessions(on: connection) == ["shortcuts", "shortcuts"])

        // Leaving the screen stops passive acking.
        store.endViewing(chatID, token: token)
        await connection.status("shortcuts", .working, unread: false)
        await connection.status("shortcuts", .idle, unread: true)
        try await Task.sleep(for: .milliseconds(25))
        #expect(host.isUnread("shortcuts"))
        #expect(await markViewedSessions(on: connection) == ["shortcuts", "shortcuts"])
    }

    @Test func missionViewAcksOnlySelectedSlotFromFeedToAToB() async throws {
        var overview = MockData.overview(for: mac)
        overview.sessions["562-lead"]?.status = WireValue(.idle)
        overview.sessions["562-lead"]?.unread = false
        overview.sessions["562-coder"]?.status = WireValue(.idle)
        overview.sessions["562-coder"]?.unread = true
        overview.sessions["562-reviewer"]?.status = WireValue(.idle)
        overview.sessions["562-reviewer"]?.unread = true

        let connection = MockConnection(overview: overview)
        let account = try await MockAccount([
            .init(id: mac, name: "MacBook Pro", overview: overview)
        ]) { _ in connection }.start()
        defer { account.finish() }

        let store = account.hosts
        let host = try #require(store.computer(mac))
        let missionID = MissionID(host: mac, local: "562")

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = UIHostingController(rootView: MissionView(id: missionID).environment(store))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(60))

        // On Feed: local mission read clears local dot, but zero host markViewed requests are sent for hidden slots.
        #expect(!host.isUnread("562-coder") && !host.isUnread("562-reviewer"))
        #expect(host.overview?.sessions["562-coder"]?.unread == true)
        #expect(host.overview?.sessions["562-reviewer"]?.unread == true)
        #expect(await markViewedSessions(on: connection).isEmpty)

        // Open view switcher and pick slot A (@coder): only 562-coder is acknowledged.
        let viewsButton = try #require(findElement(in: window, id: "mission.views"))
        #expect(viewsButton.accessibilityActivate())
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        let coderItem = try #require(findElement(in: window, id: "mission.view.coder"))
        #expect(coderItem.accessibilityActivate())
        window.layoutIfNeeded()
        for _ in 0..<200 where host.overview?.sessions["562-coder"]?.unread != false {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await markViewedSessions(on: connection) == ["562-coder"])
        #expect(host.overview?.sessions["562-reviewer"]?.unread == true)

        // While slot A is visible, a new unread/error push on hidden slot B (@reviewer) is NOT acknowledged.
        await connection.status("562-reviewer", .error, unread: true, errorAcknowledged: false)
        try await Task.sleep(for: .milliseconds(35))
        #expect(await markViewedSessions(on: connection) == ["562-coder"])
        #expect(host.overview?.sessions["562-reviewer"]?.unread == true)
        #expect(host.overview?.sessions["562-reviewer"]?.errorAcknowledged == false)

        // Switch from slot A to slot B (@reviewer): now 562-reviewer is acknowledged.
        let viewsButtonAgain = try #require(findElement(in: window, id: "mission.views"))
        #expect(viewsButtonAgain.accessibilityActivate())
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        let reviewerItem = try #require(findElement(in: window, id: "mission.view.reviewer"))
        #expect(reviewerItem.accessibilityActivate())
        window.layoutIfNeeded()
        for _ in 0..<200 where host.overview?.sessions["562-reviewer"]?.errorAcknowledged != true {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(host.overview?.sessions["562-reviewer"]?.unread == false)
        #expect(await markViewedSessions(on: connection) == ["562-coder", "562-reviewer"])

        // While slot B is visible, a new unread push on now-hidden slot A is NOT acknowledged.
        await connection.status("562-coder", .working, unread: false)
        await connection.status("562-coder", .idle, unread: true)
        try await Task.sleep(for: .milliseconds(35))
        #expect(host.isUnread("562-coder"))
        #expect(await markViewedSessions(on: connection) == ["562-coder", "562-reviewer"])
    }

    @Test func missionViewUnmountsHiddenSlotsAndDetachesOnSwitchToFeedOrAnotherMember() async throws {
        var overview = MockData.overview(for: mac)
        overview.sessions["562-coder"]?.status = WireValue(.idle)
        overview.sessions["562-reviewer"]?.status = WireValue(.idle)

        let connection = MockConnection(overview: overview)
        let account = try await MockAccount([
            .init(id: mac, name: "MacBook Pro", overview: overview)
        ]) { _ in connection }.start()
        defer { account.finish() }

        let store = account.hosts
        let host = try #require(store.computer(mac))
        let missionID = MissionID(host: mac, local: "562")

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = UIHostingController(rootView: MissionView(id: missionID).environment(store))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(60))

        func attachSessions() async -> [String] {
            await connection.messages.compactMap { if case .attach(let req) = $0 { req.session } else { nil } }
        }
        func detachSessions() async -> [String] {
            await connection.messages.compactMap { if case .detach(let req) = $0 { req.session } else { nil } }
        }
        func pickMissionView(_ itemID: String) async throws {
            let viewsButton = try #require(findElement(in: window, id: "mission.views"))
            #expect(viewsButton.accessibilityActivate())
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
            let item = try #require(findElement(in: window, id: itemID))
            #expect(item.accessibilityActivate())
            window.layoutIfNeeded()
        }

        let coderTerminal = host.terminal("562-coder")
        let reviewerTerminal = host.terminal("562-reviewer")

        // Switch Feed -> @coder: mounts @coder and attaches after layout settle.
        try await pickMissionView("mission.view.coder")
        for _ in 0..<200 where !(await attachSessions().contains("562-coder")) || !coderTerminal.canInput {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await attachSessions() == ["562-coder"])
        #expect(coderTerminal.isAttached && coderTerminal.canInput && coderTerminal.hasMountedRenderer)

        // Switch @coder -> @reviewer: unmounts @coder, sends ClientMessage::Detach, and mounts @reviewer.
        try await pickMissionView("mission.view.reviewer")
        for _ in 0..<200 {
            if await detachSessions().contains("562-coder"), await attachSessions().contains("562-reviewer") { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await detachSessions() == ["562-coder"])
        #expect(!coderTerminal.wantsAttachment && !coderTerminal.isAttached && !coderTerminal.hasMountedRenderer)
        #expect(reviewerTerminal.isAttached)

        // Wait past the 150 ms delayed attach window: unmounted @coder must never re-attach.
        try await Task.sleep(for: .milliseconds(220))
        #expect(await attachSessions() == ["562-coder", "562-reviewer"])
        #expect(!coderTerminal.isAttached && !coderTerminal.wantsAttachment)

        // Switch @reviewer -> Mission Feed: unmounts @reviewer and sends ClientMessage::Detach.
        try await pickMissionView("mission.view.feed")
        for _ in 0..<200 where !(await detachSessions().contains("562-reviewer")) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await detachSessions() == ["562-coder", "562-reviewer"])
        #expect(!reviewerTerminal.wantsAttachment && !reviewerTerminal.isAttached && !reviewerTerminal.hasMountedRenderer)

        // Switching to @coder and back to Feed BEFORE the 150 ms delayed attach cancels the pending attach.
        try await pickMissionView("mission.view.coder")
        try await Task.sleep(for: .milliseconds(30))
        try await pickMissionView("mission.view.feed")
        try await Task.sleep(for: .milliseconds(240))
        #expect(await attachSessions() == ["562-coder", "562-reviewer"])
        #expect(!coderTerminal.isAttached && !coderTerminal.wantsAttachment)
    }

    @Test func backgroundGraceSuppressesPassiveMarkViewedUntilActiveReturn() async throws {
        var overview = MockData.overview(for: mac)
        overview.sessions["shortcuts"]?.status = WireValue(.idle)
        overview.sessions["shortcuts"]?.unread = false

        let connection = MockConnection(overview: overview)
        let account = try await MockAccount([
            .init(id: mac, name: "MacBook Pro", overview: overview)
        ]) { _ in connection }.start()
        defer { account.finish() }

        let store = account.hosts
        let host = try #require(store.computer(mac))
        let chatID = SessionID(host: mac, local: "shortcuts")
        let token = UUID()
        store.beginViewing(chatID, token: token)
        defer { store.endViewing(chatID, token: token) }

        var lifecycle = SceneLifecycle()
        let grace = BackgroundGrace()
        defer { grace.end() }
        lifecycle.handleChange(from: .inactive, to: .active, store: store, grace: grace)

        // Control Center / app switcher (.inactive): connection stays .connected, but passive markViewed is suppressed.
        lifecycle.handleChange(from: .active, to: .inactive, store: store, grace: grace)
        #expect(host.state == .connected && !store.sceneActive)
        await connection.status("shortcuts", .working, unread: false)
        await connection.status("shortcuts", .idle, unread: true)
        try await Task.sleep(for: .milliseconds(35))
        #expect(host.isUnread("shortcuts"))
        #expect(await markViewedSessions(on: connection).isEmpty)

        // Returning to .active reconciles the still-visible chat and sends exactly one markViewed.
        lifecycle.handleChange(from: .inactive, to: .active, store: store, grace: grace)
        #expect(!host.isUnread("shortcuts"))
        for _ in 0..<200 where host.overview?.sessions["shortcuts"]?.unread != false {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await markViewedSessions(on: connection) == ["shortcuts"])

        // Going Home (.background) closes cleanly; returning .background -> .inactive reconnects while keeping markViewed suppressed until .active.
        lifecycle.handleChange(from: .active, to: .inactive, store: store, grace: grace)
        lifecycle.handleChange(from: .inactive, to: .background, store: store, grace: grace)
        #expect(!store.active && !store.sceneActive)
        for _ in 0..<200 where host.hasPendingStop {
            try await Task.sleep(for: .milliseconds(5))
        }
        await connection.update { $0.sessions["shortcuts"]?.unread = true }

        lifecycle.handleChange(from: .background, to: .inactive, store: store, grace: grace)
        for _ in 0..<200 where host.state != .connected || !host.overviewCurrent {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(25))
        #expect(host.isUnread("shortcuts"))
        #expect(await markViewedSessions(on: connection) == ["shortcuts"], "still inactive before becoming active")

        lifecycle.handleChange(from: .inactive, to: .active, store: store, grace: grace)
        #expect(!host.isUnread("shortcuts"))
        for _ in 0..<200 where host.overview?.sessions["shortcuts"]?.unread != false {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await markViewedSessions(on: connection) == ["shortcuts", "shortcuts"])
    }

    @Test func synchronousOverviewChangesBeforeYieldDropStaleQueuedMarkViewedTasks() async throws {
        var overview = MockData.overview(for: mac)
        overview.sessions["retry"]?.status = WireValue(.idle)
        overview.sessions["retry"]?.unread = false

        let (host, connection) = try await startedHost(overview: overview, scripted: true)
        defer { Task { await host.stop() } }

        let token = UUID()
        host.beginViewing("retry", token: token)
        defer { host.endViewing(token: token) }

        // 1. Unread followed synchronously by read before yielding: stale queued task drops itself.
        var unreadOverview = overview
        unreadOverview.sessions["retry"]?.unread = true
        var readOverview = overview
        readOverview.sessions["retry"]?.unread = false

        host.applyOverview(unreadOverview)
        host.applyOverview(readOverview)
        try await Task.sleep(for: .milliseconds(35))
        #expect(await markViewedSessions(on: connection).isEmpty)

        // 2. Two successive eligible statuses before yielding: only the latest status sends one request.
        var stoppedUnread = unreadOverview
        stoppedUnread.sessions["retry"]?.status = WireValue(.stopped)
        host.applyOverview(unreadOverview)
        host.applyOverview(stoppedUnread)
        try await Task.sleep(for: .milliseconds(35))
        #expect(await markViewedSessions(on: connection) == ["retry"])

        // 3. Going inactive before a queued task runs drops it and clears its ack record so return still acks once.
        var errorUnacked = stoppedUnread
        errorUnacked.sessions["retry"]?.status = WireValue(.error)
        errorUnacked.sessions["retry"]?.unread = false
        errorUnacked.sessions["retry"]?.errorAcknowledged = false

        host.applyOverview(errorUnacked)
        host.setViewingActive(false)
        try await Task.sleep(for: .milliseconds(35))
        #expect(await markViewedSessions(on: connection) == ["retry"])

        host.setViewingActive(true)
        for _ in 0..<200 where await markViewedSessions(on: connection).count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await markViewedSessions(on: connection) == ["retry", "retry"])
    }

    @Test func markViewedAcknowledgesUnacknowledgedErrorAndMatchesDesktopRule() async throws {
        func session(status: Companion.Status, unread: Bool, errorAcknowledged: Bool?) -> Companion.Session {
            .init(kind: WireValue(.chat), title: "Chat", runtime: "codex", cwd: nil, status: WireValue(status), reason: nil, unread: unread, errorAcknowledged: errorAcknowledged)
        }
        #expect(!HostStore.sessionNeedsViewedAck(session(status: .idle, unread: false, errorAcknowledged: nil)))
        #expect(HostStore.sessionNeedsViewedAck(session(status: .idle, unread: true, errorAcknowledged: nil)))
        #expect(HostStore.sessionNeedsViewedAck(session(status: .stopped, unread: true, errorAcknowledged: nil)))
        #expect(HostStore.sessionNeedsViewedAck(session(status: .error, unread: false, errorAcknowledged: nil)))
        #expect(HostStore.sessionNeedsViewedAck(session(status: .error, unread: false, errorAcknowledged: false)))
        #expect(!HostStore.sessionNeedsViewedAck(session(status: .error, unread: false, errorAcknowledged: true)))
        #expect(HostStore.sessionNeedsViewedAck(session(status: .error, unread: true, errorAcknowledged: true)))

        var overview = MockData.overview(for: mac)
        overview.sessions["retry"]?.status = WireValue(.error)
        overview.sessions["retry"]?.unread = false
        overview.sessions["retry"]?.errorAcknowledged = false

        let (host, connection) = try await startedHost(overview: overview)
        defer { Task { await host.stop() } }
        #expect(host.activeRows.contains { $0.localID == "retry" })

        let token = UUID()
        host.beginViewing("retry", token: token)
        for _ in 0..<200 where host.overview?.sessions["retry"]?.errorAcknowledged != true {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(host.overview?.sessions["retry"]?.errorAcknowledged == true)
        #expect(!host.activeRows.contains { $0.localID == "retry" })
        #expect(await markViewedSessions(on: connection) == ["retry"])

        // Already-acknowledged error sends nothing on repeat views.
        host.endViewing(token: token)
        host.markRead("retry")
        try await Task.sleep(for: .milliseconds(25))
        #expect(await markViewedSessions(on: connection) == ["retry"])
    }

    @Test func failedMarkViewedKeepsLocalReadAndDoesNotLoop() async throws {
        var overview = MockData.overview(for: mac)
        overview.sessions["retry"]?.status = WireValue(.stopped)
        overview.sessions["retry"]?.unread = true

        let (host, connection) = try await startedHost(overview: overview, scripted: true)
        defer { Task { await host.stop() } }
        await connection.setFailure(.init(code: "failed", message: "Host busy"))

        let token = UUID()
        host.beginViewing("retry", token: token)
        for _ in 0..<200 where await markViewedSessions(on: connection).isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(25))

        // Another overview push with the same unread status keeps local read and does not re-send.
        await connection.update { $0.sessions["shortcuts"]?.title = "Unrelated change" }
        try await Task.sleep(for: .milliseconds(25))
        #expect(!host.isUnread("retry"))
        #expect(host.error == nil)
        #expect(await markViewedSessions(on: connection) == ["retry"])
        host.endViewing(token: token)
    }

    @Test func swipeTrayInvalidatesImmediatelyOnActionChangeIncludingNormalMotionAndReDrag() async throws {
        var overview = MockData.overview(for: mac)
        let (host, _) = try await startedHost(overview: overview)
        defer { Task { await host.stop() } }

        let controller = SessionSwipeController()
        var abortedTouches = 0
        controller.callbacks.onAbortTouch = { abortedTouches += 1 }

        func resolve(_ rowID: String) -> SwipeRowTarget? {
            guard host.state == .connected, let row = host.row(id: rowID), !host.isArchiving(row) else { return nil }
            let leading = host.swipeActions(for: row, leading: true)
            let trailing = host.swipeActions(for: row, leading: false)
            let leadingWidth = SessionSwipeController.trayWidth(for: leading)
            let trailingWidth = SessionSwipeController.trayWidth(for: trailing)
            guard leadingWidth > 0 || trailingWidth > 0 else { return nil }
            return SwipeRowTarget(
                rowID: rowID,
                frame: CGRect(x: 18, y: 140, width: 357, height: 52),
                leadingWidth: leadingWidth,
                trailingWidth: trailingWidth,
                leadingActions: leading.map { .init(action: $0, label: host.menuLabel($0, row: row)) },
                trailingActions: trailing.map { .init(action: $0, label: host.menuLabel($0, row: row)) }
            )
        }

        let chatRowID = try #require(host.sidebarRows.first { $0.localID == "shortcuts" }).id
        let chatTarget = try #require(resolve(chatRowID))
        #expect(chatTarget.trailingWidth == 156)
        #expect(chatTarget.trailingActions.map(\.action) == [.stop, .archive])

        // Open Stop|Archive tray with normal motion (animated: true); benign title/idle update leaves it open.
        controller.beginDrag(target: chatTarget, animated: true)
        controller.updateDrag(translationX: -120)
        controller.endDrag(velocityX: 0, animated: true)
        #expect(controller.openRowID == chatRowID)
        #expect(controller.allowsAction(.init(action: .stop, label: "Stop"), for: chatRowID, on: .trailing))
        #expect(!controller.allowsAction(.init(action: .resume, label: "Resume"), for: chatRowID, on: .trailing))

        overview.sessions["shortcuts"]?.title = "Still running"
        overview.sessions["shortcuts"]?.status = WireValue(.idle)
        host.applyOverview(overview)
        controller.reconcile(connected: true, animated: true, resolve: resolve)
        #expect(controller.openRowID == chatRowID && controller.offset(for: chatRowID) == -156)

        // Chat stops remotely -> before reconcile even runs, Resume is rejected for display and tap; reconcile closes immediately even with animated: true.
        controller.beginConfirmation(for: chatRowID)
        overview.sessions["shortcuts"]?.status = WireValue(.stopped)
        host.applyOverview(overview)
        let stoppedTarget = try #require(resolve(chatRowID))
        #expect(stoppedTarget.trailingWidth == 156)
        #expect(stoppedTarget.trailingActions.map(\.action) == [.resume, .archive])
        #expect(!controller.displaysActions(stoppedTarget.trailingActions, for: chatRowID, on: .trailing))
        #expect(!controller.allowsAction(.init(action: .resume, label: "Resume"), for: chatRowID, on: .trailing))

        controller.reconcile(connected: true, animated: true, resolve: resolve)
        #expect(!controller.hasOpenSwipe && !controller.isConfirmationPresented && controller.offset(for: chatRowID) == 0)

        // Re-drag on an already-open row whose actions changed aborts touch and closes immediately.
        controller.beginDrag(target: stoppedTarget, animated: true)
        controller.updateDrag(translationX: -120)
        controller.endDrag(velocityX: 0, animated: true)
        #expect(controller.openRowID == chatRowID)
        controller.beginDrag(target: chatTarget, animated: true)
        #expect(!controller.isDragging && !controller.hasOpenSwipe && controller.offset(for: chatRowID) == 0 && abortedTouches == 1)

        // Mid-drag action change (Resume -> Stop) aborts the drag and closes with force.
        controller.beginDrag(target: stoppedTarget, animated: true)
        controller.updateDrag(translationX: -48)
        #expect(controller.isDragging)
        overview.sessions["shortcuts"]?.status = WireValue(.working)
        host.applyOverview(overview)
        controller.reconcile(connected: true, animated: true, resolve: resolve)
        #expect(!controller.isDragging && controller.activeRowID == nil && abortedTouches == 2)

        // Leading Unpin tray closes immediately when row gets unpinned remotely (Unpin -> Pin at same 82 width).
        let pinTarget = try #require(resolve(chatRowID))
        #expect(pinTarget.leadingActions == [.init(action: .pin, label: "Unpin")])
        controller.beginDrag(target: pinTarget, animated: true)
        controller.updateDrag(translationX: 60)
        controller.endDrag(velocityX: 0, animated: true)
        #expect(controller.openEdge == .leading && controller.offset(for: chatRowID) == 82)
        if let tabIdx = overview.tabs.firstIndex(where: { $0.id == "shortcuts" }) {
            overview.tabs[tabIdx].pinned = false
        }
        if let nodeIdx = overview.sidebar?.firstIndex(where: { $0.kind.effective == .tab && $0.id == "shortcuts" }) {
            overview.sidebar?[nodeIdx].pinnedPosition = nil
        }
        host.applyOverview(overview)
        #expect(try #require(resolve(chatRowID)).leadingActions == [.init(action: .pin, label: "Pin")])
        controller.reconcile(connected: true, animated: true, resolve: resolve)
        #expect(!controller.hasOpenSwipe && controller.offset(for: chatRowID) == 0)
    }

    @Test func mountedSwipeTrayNeverExposesResumeWhenRunningChatStopsWithNormalMotion() async throws {
        let overview = MockData.overview(for: mac)
        let connection = MockConnection(overview: overview)
        let account = try await MockAccount([
            .init(id: mac, name: "MacBook Pro", overview: overview)
        ]) { _ in connection }.start()
        defer { account.finish() }

        let host = try #require(account.hosts.computer(mac))
        let row = try #require(host.sidebarRows.first { $0.localID == "shortcuts" })
        let controller = SessionSwipeController()

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 140)
        window.rootViewController = UIHostingController(
            rootView: MountedSwipeRowHarness(rowID: row.id, host: host, controller: controller)
                .environment(account.hosts)
        )
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        let target = SwipeRowTarget(
            rowID: row.id,
            frame: CGRect(x: 16, y: 20, width: 361, height: 52),
            leadingWidth: 82,
            trailingWidth: 156,
            leadingActions: [.init(action: .pin, label: "Unpin")],
            trailingActions: [.init(action: .stop, label: "Stop"), .init(action: .archive, label: "Archive")]
        )
        controller.beginDrag(target: target, animated: true)
        controller.updateDrag(translationX: -120)
        controller.endDrag(velocityX: 0, animated: true)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        #expect(findElement(in: window, id: "sessions.swipe.stop") != nil)

        // Chat stops remotely while tray is open: Resume must never appear even before reconcile runs, and reconcile closes with zero resume requests.
        await connection.status("shortcuts", .stopped)
        window.layoutIfNeeded()
        #expect(findElement(in: window, id: "sessions.swipe.resume") == nil)
        controller.reconcile(connected: true, animated: true) { id in
            guard let live = host.row(id: id) else { return nil }
            let leading = host.swipeActions(for: live, leading: true)
            let trailing = host.swipeActions(for: live, leading: false)
            return SwipeRowTarget(
                rowID: id,
                frame: target.frame,
                leadingWidth: SessionSwipeController.trayWidth(for: leading),
                trailingWidth: SessionSwipeController.trayWidth(for: trailing),
                leadingActions: leading.map { .init(action: $0, label: host.menuLabel($0, row: live)) },
                trailingActions: trailing.map { .init(action: $0, label: host.menuLabel($0, row: live)) }
            )
        }
        window.layoutIfNeeded()
        #expect(!controller.hasOpenSwipe && controller.offset(for: row.id) == 0)
        #expect(findElement(in: window, id: "sessions.swipe.resume") == nil)
        #expect(await connection.messages.allSatisfy { $0.requestName != "resume" })
    }

    @Test func glassMenuPresenterDismissesWhenStopTurnsIntoResumeAndStaysOpenOnBenignUpdates() async throws {
        let state = MenuChangeHostState(actions: [.rename, .pin, .stop, .archive])
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = UIHostingController(rootView: MenuChangeHarness(state: state))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(40))

        // Benign enablement update keeps the open menu presented.
        state.enabled = false
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(40))
        #expect(state.closed == 0)

        // Stop turning into Resume dismisses the open menu.
        state.actions = [.rename, .pin, .resume, .archive]
        window.layoutIfNeeded()
        for _ in 0..<40 where state.closed == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(state.closed == 1)
    }

    @Test func overviewRetryScheduleDoublesFromOneSecondAndCapsAtThirty() {
        #expect(HostStore.overviewRetryDelay(forFailureCount: 0) == .seconds(1))
        #expect(HostStore.overviewRetryDelay(forFailureCount: 1) == .seconds(1))
        #expect(HostStore.overviewRetryDelay(forFailureCount: 2) == .seconds(2))
        #expect(HostStore.overviewRetryDelay(forFailureCount: 3) == .seconds(4))
        #expect(HostStore.overviewRetryDelay(forFailureCount: 4) == .seconds(8))
        #expect(HostStore.overviewRetryDelay(forFailureCount: 5) == .seconds(16))
        #expect(HostStore.overviewRetryDelay(forFailureCount: 6) == .seconds(30))
        #expect(HostStore.overviewRetryDelay(forFailureCount: 7) == .seconds(30))
        #expect(HostStore.overviewRetryDelay(forFailureCount: 100) == .seconds(30))
    }

    @Test func failedOverviewRefreshRetriesAndStopsOnSuccessPushAndDisconnect() async throws {
        let overview = MockData.overview(for: mac)
        let timeout = ServiceFailure(code: "timeout", message: "Timed out")
        let probe = RetryScheduleProbe(delay: .milliseconds(15))

        let (host, connection) = try await startedHost(
            overview: overview,
            overviewRetryDelay: { failures in
                probe.recordedFailures.append(failures)
                return probe.delay
            }
        )
        defer { Task { await host.stop() } }

        func overviewCount() async -> Int {
            await connection.messages.filter { $0.requestName == "overview" }.count
        }

        // 1. Retries after failNextOverview and stops as soon as a retry succeeds.
        let beforeRetry = await overviewCount()
        await connection.state(.reconnecting)
        await connection.failNextOverviews(2, with: timeout)
        await connection.state(.connected)
        for _ in 0..<200 where !host.overviewCurrent {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(host.overviewCurrent && host.error == nil)
        #expect(probe.recordedFailures == [1, 2])
        let afterSuccess = await overviewCount()
        #expect(afterSuccess == beforeRetry + 3)
        try await Task.sleep(for: .milliseconds(60))
        #expect(await overviewCount() == afterSuccess, "stops retrying after overview succeeds")

        // 2. Stops as soon as a host-pushed overview arrives before the retry fires.
        probe.recordedFailures.removeAll()
        probe.delay = .milliseconds(80)
        await connection.state(.reconnecting)
        await connection.failNextOverviews(5, with: timeout)
        await connection.state(.connected)
        for _ in 0..<200 where host.error == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!host.overviewCurrent && probe.recordedFailures == [1])
        let countBeforePush = await overviewCount()
        await connection.update { $0.sessions["shortcuts"]?.title = "Pushed overview" }
        #expect(host.overviewCurrent)
        try await Task.sleep(for: .milliseconds(120))
        #expect(await overviewCount() == countBeforePush, "pushed overview cancels scheduled retry")

        // 3. Stops as soon as the host disconnects.
        probe.recordedFailures.removeAll()
        probe.delay = .milliseconds(15)
        await connection.state(.reconnecting)
        await connection.failNextOverviews(10, with: timeout)
        await connection.state(.connected)
        for _ in 0..<200 where probe.recordedFailures.count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        await connection.state(.reconnecting)
        let countAtDisconnect = await overviewCount()
        try await Task.sleep(for: .milliseconds(80))
        #expect(await overviewCount() == countAtDisconnect, "disconnect cancels scheduled retry")

        // 4. refreshOverviewAfterDeleteFailure never starts a retry loop.
        await connection.clearOverviewFailures()
        probe.recordedFailures.removeAll()
        await connection.state(.connected)
        for _ in 0..<200 where !host.overviewCurrent {
            try await Task.sleep(for: .milliseconds(5))
        }
        probe.recordedFailures.removeAll()
        let countBeforeDeleteRefresh = await overviewCount()
        await connection.failNextOverview(timeout)
        #expect(!(await host.refreshOverviewAfterDeleteFailure()))
        try await Task.sleep(for: .milliseconds(60))
        #expect(probe.recordedFailures.isEmpty)
        #expect(await overviewCount() == countBeforeDeleteRefresh + 1)
    }
}

@MainActor
private final class RetryScheduleProbe {
    var recordedFailures: [Int] = []
    var delay: Duration

    init(delay: Duration) {
        self.delay = delay
    }
}

private struct MountedSwipeRowHarness: View {
    let rowID: String
    let host: HostStore
    let controller: SessionSwipeController

    var body: some View {
        if let row = host.row(id: rowID) {
            SidebarSessionRow(
                row: row,
                host: host,
                grid: nil,
                swipeController: controller,
                open: {},
                started: { _ in }
            )
            .padding(.horizontal, 16)
        }
    }
}

@MainActor @Observable
private final class MenuChangeHostState {
    var actions: [SidebarAction]
    var enabled = true
    var closed = 0

    init(actions: [SidebarAction]) {
        self.actions = actions
    }
}

private struct MenuChangeHarness: View {
    let state: MenuChangeHostState

    var body: some View {
        GlassMenuPresenter(
            page: .actions(state.actions, enabled: { _ in state.enabled }) { _ in },
            placement: .top(.topTrailing, inset: 50),
            identifier: "test.menu",
            close: { state.closed += 1 }
        )
    }
}
