import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Runner

@MainActor struct TerminalControlTests {
    private static let en = Locale(identifier: "en")
    private static let zhHans = Locale(identifier: "zh-Hans")

    private func findA11y(identifier: String, in root: AnyObject) -> NSObject? {
        var visited: Set<ObjectIdentifier> = []
        func walk(_ node: AnyObject) -> NSObject? {
            guard visited.insert(ObjectIdentifier(node)).inserted else { return nil }
            if let obj = node as? NSObject {
                let idSelector = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
                if obj.responds(to: idSelector),
                   let id = obj.value(forKey: "accessibilityIdentifier") as? String,
                   id == identifier {
                    return obj
                }
                if let elements = obj.accessibilityElements {
                    for child in elements {
                        if let found = walk(child as AnyObject) { return found }
                    }
                } else {
                    let count = obj.accessibilityElementCount()
                    if count != NSNotFound && count > 0 {
                        for idx in 0..<count {
                            if let child = obj.accessibilityElement(at: idx),
                               let found = walk(child as AnyObject) {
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

    private func collectLabels(in root: AnyObject) -> [String] {
        var labels: [String] = []
        var visited: Set<ObjectIdentifier> = []
        func walk(_ node: AnyObject) {
            guard visited.insert(ObjectIdentifier(node)).inserted else { return }
            if let obj = node as? NSObject {
                if let label = obj.accessibilityLabel, !label.isEmpty {
                    labels.append(label)
                }
                if let elements = obj.accessibilityElements {
                    for child in elements { walk(child as AnyObject) }
                } else {
                    let count = obj.accessibilityElementCount()
                    if count != NSNotFound && count > 0 {
                        for idx in 0..<count {
                            if let child = obj.accessibilityElement(at: idx) { walk(child as AnyObject) }
                        }
                    }
                }
            }
            if let view = node as? UIView {
                for sub in view.subviews { walk(sub) }
            }
        }
        walk(root)
        return labels
    }

    private func frame(of element: NSObject, in window: UIWindow) -> CGRect {
        if let view = element as? UIView {
            return view.convert(view.bounds, to: window)
        }
        return window.convert(element.accessibilityFrame, from: nil)
    }

    private func pump(_ window: UIWindow, rounds: Int = 6) async {
        for _ in 0..<rounds {
            window.setNeedsLayout()
            window.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(15))
        }
        window.setNeedsLayout()
        window.layoutIfNeeded()
    }

    private func attachWithController(
        _ terminal: TerminalSession,
        localID: String,
        controller: Companion.Controller
    ) async throws -> UInt64 {
        terminal.attach(columns: 48, rows: 30)
        await terminal.drainCommands()
        guard case .snapshot(var snapshot) = try CompanionFixtures.host("snapshot_final") else {
            Issue.record("Missing snapshot fixture")
            return 0
        }
        snapshot.session = localID
        terminal.receive(.snapshot(snapshot), applied: AppliedMessage())
        terminal.receive(
            .resized(.init(session: localID, seq: snapshot.seq, cols: snapshot.cols, rows: snapshot.rows, controller: controller)),
            applied: AppliedMessage()
        )
        return snapshot.seq
    }

    @Test func bannerStateMapsControllersAndLocalizesWithoutDoubleTranslatingNames() throws {
        guard case .resized(let unknownResized) = try CompanionFixtures.host("unknown_controller") else {
            Issue.record("Missing unknown_controller fixture")
            return
        }

        func expectState(
            _ controller: Companion.Controller,
            symbol: String,
            label: String,
            action: String
        ) {
            let state = TerminalControlBannerState(controller: controller)
            #expect(state?.symbol == symbol)
            #expect(state?.label == label)
            #expect(state?.actionLabel == action)
        }

        AppLocale.$override.withValue(Self.en) {
            #expect(TerminalControlBannerState(controller: .you) == nil)

            expectState(.desktop, symbol: "desktopcomputer", label: "Desktop has control", action: "Take control")
            expectState(.browser("Alex’s MacBook Pro"), symbol: "laptopcomputer", label: "Alex’s MacBook Pro has control", action: "Take control")
            expectState(.browser("  Chrome on Windows \n "), symbol: "laptopcomputer", label: "Chrome on Windows has control", action: "Take control")

            for unnamed in [Companion.Controller.browser(""), .browser("   \t\n "), .none, unknownResized.controller, unknownResized.controller.effective] {
                expectState(unnamed, symbol: "eye", label: "Read-only", action: "Take control")
            }
        }

        AppLocale.$override.withValue(Self.zhHans) {
            #expect(TerminalControlBannerState(controller: .you) == nil)
            expectState(.desktop, symbol: "desktopcomputer", label: "桌面端持有控制权", action: "获取控制权")
            expectState(.browser("Alex’s MacBook Pro"), symbol: "laptopcomputer", label: "Alex’s MacBook Pro 持有控制权", action: "获取控制权")
            expectState(.browser("Settings"), symbol: "laptopcomputer", label: "Settings 持有控制权", action: "获取控制权")
            expectState(.browser("Alice %@"), symbol: "laptopcomputer", label: "Alice %@ 持有控制权", action: "获取控制权")
            expectState(.browser("   "), symbol: "eye", label: "只读", action: "获取控制权")
            expectState(.none, symbol: "eye", label: "只读", action: "获取控制权")
            expectState(unknownResized.controller, symbol: "eye", label: "只读", action: "获取控制权")
        }

        // Explicit SwiftUI environment locale resolves cleanly when no AppLocale override/activeLocale is set.
        AppLocale.withIsolatedActiveLocale {
            #expect(TerminalControlBannerState(controller: .desktop, locale: Self.zhHans)?.label == "桌面端持有控制权")
            #expect(TerminalControlBannerState(controller: .desktop, locale: Self.zhHans)?.actionLabel == "获取控制权")
            #expect(TerminalControlBannerState(controller: .none, locale: Self.en)?.label == "Read-only")
            #expect(TerminalControlBannerState(controller: .none, locale: Self.en)?.actionLabel == "Take control")
        }
    }

    @Test func controllerChangesTakeoverConfirmationAndUnknownControllerReconnect() async throws {
        let connection = MockConnection(scripted: true)
        let service = TerminalSession(id: "s", connection: connection)
        service.setCanResume(true)
        service.connectionChanged(.connected)
        service.attach(columns: 52, rows: 36)
        await service.drainCommands()

        // No takeover eligibility during transient attach before snapshot + resized.
        #expect(!service.canTakeControl && !service.canInput)
        guard case .snapshot(var snapshot) = try CompanionFixtures.host("snapshot_final") else {
            Issue.record("Missing snapshot fixture")
            return
        }
        snapshot.session = "s"
        snapshot.seq = 10
        service.receive(.snapshot(snapshot), applied: AppliedMessage())
        #expect(!service.canTakeControl && !service.canInput)

        // Start as owner with an unsent draft.
        service.receive(.resized(.init(session: "s", seq: 10, cols: snapshot.cols, rows: snapshot.rows, controller: .you)), applied: AppliedMessage())
        service.draft = "preserve my draft"
        #expect(service.canInput && !service.canTakeControl)

        // Desktop -> named browser -> blank browser -> unknown/none updates controller while staying read-only and preserving draft.
        service.receive(.resized(.init(session: "s", seq: 11, cols: 100, rows: 30, controller: .desktop)), applied: AppliedMessage())
        #expect(service.controller == .desktop && service.canTakeControl && !service.canInput && !service.keepsInputPresented)

        service.receive(.resized(.init(session: "s", seq: 12, cols: 90, rows: 28, controller: .browser("Alex’s MacBook Pro"))), applied: AppliedMessage())
        #expect(service.controller == .browser("Alex’s MacBook Pro") && service.canTakeControl && !service.canInput)

        service.receive(.resized(.init(session: "s", seq: 13, cols: 90, rows: 28, controller: .browser("   "))), applied: AppliedMessage())
        #expect(service.controller == .browser("   ") && service.canTakeControl && !service.canInput)

        // Take control sends the existing request but waits for host resized(.you) before restoring input.
        await connection.hold("takeControl")
        service.takeControl()
        for _ in 0..<200 where await connection.held == nil { await Task.yield() }
        #expect(service.canTakeControl && !service.canInput && !service.keepsInputPresented)
        await connection.release()
        await service.drainCommands()
        #expect(service.canTakeControl && !service.canInput && !service.keepsInputPresented, "Control stays read-only until host sends resized(.you)")
        #expect(await connection.messages.last?.requestName == "takeControl")

        service.receive(.resized(.init(session: "s", seq: 14, cols: 52, rows: 36, controller: .you)), applied: AppliedMessage())
        #expect(service.canInput && !service.canTakeControl && service.keepsInputPresented)
        #expect(service.draft == "preserve my draft")

        // Losing control to an unknown/none controller drops heldControl so reconnect never pauses input or steals control,
        // and a foreground resume with no new Resized preserves Read-only eligibility without flashing .you.
        guard case .resized(var unknownResized) = try CompanionFixtures.host("unknown_controller") else {
            Issue.record("Missing unknown_controller fixture")
            return
        }
        unknownResized.session = "s"
        unknownResized.seq = 15
        service.receive(.resized(unknownResized), applied: AppliedMessage())
        #expect(service.controller == .none && service.canTakeControl && !service.canInput && !service.inputPaused && !service.keepsInputPresented)

        actor ResumedConnection: CompanionConnection {
            private(set) var attaches: [Companion.AttachRequest] = []
            private var holdNextResume = false
            private var heldResume: CheckedContinuation<JSONValue, Error>?
            var isHoldingResume: Bool { heldResume != nil }

            func holdResume() { holdNextResume = true }
            func releaseHeldResume(_ value: JSONValue = .null) {
                let waiter = heldResume
                heldResume = nil
                holdNextResume = false
                waiter?.resume(returning: value)
            }
            func run(secret: PairingSecret?, pairing: PairedComputer?, name: String, fingerprint: String, deliver: @escaping @Sendable (HostEvent) async -> Void) async {}
            func request(_ make: @Sendable (UInt64) -> Companion.ClientMessage) async throws -> JSONValue {
                let message = make(UInt64(attaches.count + 1))
                if case .attach(let req) = message {
                    attaches.append(req)
                    if req.resume != nil, holdNextResume {
                        return try await withCheckedThrowingContinuation { heldResume = $0 }
                    }
                    return req.resume == nil ? .null : .object(["resumed": .bool(true)])
                }
                return .null
            }
            func stop(detaching: [String]) async {}
        }

        let resumeConnection = ResumedConnection()
        let resumeSession = TerminalSession(id: "s", connection: resumeConnection)
        resumeSession.setCanResume(true)
        resumeSession.connectionChanged(.connected)
        resumeSession.attach(columns: 52, rows: 36)
        await resumeSession.drainCommands()
        resumeSession.receive(.snapshot(snapshot), applied: AppliedMessage())
        resumeSession.receive(.resized(.init(session: "s", seq: snapshot.seq, cols: snapshot.cols, rows: snapshot.rows, controller: .you)), applied: AppliedMessage())
        resumeSession.draft = "preserve my draft"
        var resumeUnknown = unknownResized
        resumeUnknown.seq = snapshot.seq + 1
        resumeSession.receive(.resized(resumeUnknown), applied: AppliedMessage())
        #expect(resumeSession.controller == .none && resumeSession.canTakeControl && !resumeSession.canInput && !resumeSession.inputPaused)

        // First foreground resume is interrupted by another disconnect before it replies;
        // the second resume returns resumed=true with no new Resized and must restore explicit Read-only state.
        await resumeConnection.holdResume()
        resumeSession.connectionChanged(.reconnecting)
        #expect(!resumeSession.inputPaused && !resumeSession.keepsInputPresented && !resumeSession.canTakeControl)
        resumeSession.connectionChanged(.connected)
        for _ in 0..<200 where !(await resumeConnection.isHoldingResume) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await resumeConnection.isHoldingResume)
        #expect(!resumeSession.canTakeControl && !resumeSession.canInput)

        resumeSession.connectionChanged(.reconnecting)
        await resumeConnection.releaseHeldResume()
        #expect(!resumeSession.inputPaused && !resumeSession.keepsInputPresented && !resumeSession.canTakeControl)

        resumeSession.connectionChanged(.connected)
        await resumeSession.drainCommands()
        let resumeAttaches = await resumeConnection.attaches
        #expect(resumeAttaches.count == 3)
        #expect(resumeAttaches[1].control.effective == .ifFree && resumeAttaches[1].resume == snapshot.seq + 1)
        #expect(resumeAttaches[2].control.effective == .ifFree && resumeAttaches[2].resume == snapshot.seq + 1)
        #expect(resumeSession.controller == .none && resumeSession.canTakeControl && !resumeSession.canInput && !resumeSession.keepsInputPresented)
        #expect(resumeSession.draft == "preserve my draft")
    }

    @Test(arguments: ["uploadChunk", "terminalPasteUploads"])
    func hidingSplitPaneInterruptsStagingAndSuppressesLateConfirmation(held: String) async throws {
        let mac = MockData.mac, overview = MockData.overview(for: mac)
        let features = MockConnection.features + ["upload", "terminalPasteUploads"]
        let connection = MockConnection(overview: overview, features: features, scripted: true)
        let account = try await MockAccount([.init(id: mac, name: "Mac", overview: overview, features: features)]) { _ in connection }.start()
        defer { account.finish() }
        let store = account.hosts
        let session = try #require(store.session(.init(host: mac, local: "shell")))
        let terminal = try #require(store.terminal(for: session.id))
        let controller = UIHostingController(rootView: TerminalPane(session: session).environment(store))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        await pump(window, rounds: 14)
        _ = try await attachWithController(terminal, localID: session.id.local, controller: .you)
        let data = try PhotoTests.data()
        terminal.photos.add([PhotoInput(name: "first") { data }])
        await pump(window)
        await connection.hold(held)
        let paste = try #require(findA11y(identifier: "terminal.photos.paste", in: window))
        #expect(paste.accessibilityActivate())
        for _ in 0..<100 where await connection.held == nil { await pump(window, rounds: 1) }
        #expect(terminal.photos.locked)
        controller.rootView = TerminalPane(session: session, isVisible: false).environment(store)
        await pump(window)
        #expect(terminal.photos.confirming == (held == "terminalPasteUploads"))
        #expect(terminal.photos.progress == nil)
        await connection.release()
        await pump(window)
        controller.rootView = TerminalPane(session: session, isVisible: true).environment(store)
        await pump(window)
        #expect(findA11y(identifier: "terminal.photos.pasted", in: window) == nil)
        #expect(terminal.photos.ready == (held == "uploadChunk"))
        let pastes = await connection.messages.filter { $0.requestName == "terminalPasteUploads" }
        #expect(pastes.count == (held == "uploadChunk" ? 0 : 1))
    }

    @Test func hostedChatsShellsAndMissionAgentsPlaceCompactRowBelowHeaderAndTransitionOnTakeover() async throws {
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(true) }

        let mac = MockData.mac
        let overview = MockData.overview(for: mac)
        let feeds = MockData.feeds(for: mac)
        let connection = MockConnection(overview: overview, feeds: feeds, features: MockConnection.features, scripted: true)
        let account = try await MockAccount([
            .init(id: mac, name: "MacBook Pro", overview: overview, feeds: feeds, features: MockConnection.features)
        ]) { _ in connection }.start()
        defer { account.finish() }

        let store = account.hosts
        let host = try #require(store.computer(mac))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        let cases: [(localID: String, backID: String, initialController: Companion.Controller, expectedLabel: String, makeView: () -> AnyView)] = [
            (
                "shortcuts",
                "session.back",
                .desktop,
                "Desktop has control",
                { AnyView(ChatSessionView(id: SessionID(host: mac, local: "shortcuts")).environment(store)) }
            ),
            (
                "shell",
                "session.back",
                .none,
                "Read-only",
                { AnyView(ShellTerminalView(id: SessionID(host: mac, local: "shell")).environment(store)) }
            ),
            (
                "562-coder",
                "mission.back",
                .browser("Alex’s MacBook Pro"),
                "Alex’s MacBook Pro has control",
                { AnyView(MissionView(id: MissionID(host: mac, local: "562"), initialSlot: SlotID(host: mac, local: "562-coder")).environment(store)) }
            ),
        ]

        try await AppLocale.$override.withValue(Self.en) {
            for item in cases {
                let terminal = host.terminal(item.localID)
                terminal.draft = "draft-\(item.localID)"
                var seq = try await attachWithController(terminal, localID: item.localID, controller: item.initialController)

                window.rootViewController = UIHostingController(
                    rootView: item.makeView()
                        .environment(\.locale, Self.en)
                        .environment(\.uiTextSize, .default)
                        .environment(\.dynamicTypeSize, .large)
                )
                await pump(window, rounds: 8)

                let backButton = try #require(findA11y(identifier: item.backID, in: window), "Missing header back button for \(item.localID)")
                let row = try #require(findA11y(identifier: "terminal.controlRow", in: window), "Missing control row for \(item.localID)")
                let label = try #require(findA11y(identifier: "terminal.controlLabel", in: window))
                let button = try #require(findA11y(identifier: "terminal.takeControl", in: window))
                let viewport = try #require(findA11y(identifier: "terminal.viewport", in: window))

                let backFrame = frame(of: backButton, in: window)
                let rowFrame = frame(of: row, in: window)
                let buttonFrame = frame(of: button, in: window)
                let viewportFrame = frame(of: viewport, in: window)

                #expect(label.accessibilityLabel == item.expectedLabel)
                #expect(button.accessibilityLabel == "Take control")
                #expect(abs(rowFrame.height - 44) <= 1, "Expected 44 pt compact row for \(item.localID), got \(rowFrame.height)")
                #expect(buttonFrame.height >= 43.5, "Expected full-size tap target for \(item.localID), got \(buttonFrame.height)")
                #expect(rowFrame.minY >= backFrame.maxY - 1 && rowFrame.minY <= backFrame.maxY + 4, "Control row must sit immediately below the header for \(item.localID) (row.minY=\(rowFrame.minY), back.maxY=\(backFrame.maxY))")
                #expect(rowFrame.maxY <= viewportFrame.minY + 1, "Control row must sit above terminal output for \(item.localID)")
                #expect(findA11y(identifier: "terminal.capsule", in: window) == nil, "Keyboard controls must stay hidden while read-only")
                #expect(!collectLabels(in: window).contains { $0.contains("took this terminal back") })
                if let viewportView = viewport as? UIView {
                    #expect(viewportView.isUserInteractionEnabled, "Terminal viewport stays scrollable/selectable while read-only")
                }

                // Live controller update on the same mounted screen updates the row copy cleanly.
                seq += 1
                terminal.receive(.resized(.init(session: item.localID, seq: seq, cols: 100, rows: 30, controller: .browser("iPad Air"))), applied: AppliedMessage())
                await pump(window)
                #expect(findA11y(identifier: "terminal.controlLabel", in: window)?.accessibilityLabel == "iPad Air has control")

                // Activating the Take control button sends takeover and waits for host confirmation before removing row / restoring input.
                await connection.hold("takeControl")
                let liveButton = try #require(findA11y(identifier: "terminal.takeControl", in: window))
                #expect(liveButton.accessibilityActivate())
                for _ in 0..<200 where await connection.held == nil {
                    try await Task.sleep(for: .milliseconds(5))
                }
                #expect(await connection.held != nil, "Activating Take control must dispatch a takeControl request for \(item.localID)")
                await pump(window)
                #expect(findA11y(identifier: "terminal.controlRow", in: window) != nil)
                #expect(findA11y(identifier: "terminal.capsule", in: window) == nil)
                await connection.release()
                await terminal.drainCommands()
                guard case .takeControl(let request) = await connection.messages.last else {
                    Issue.record("Expected takeControl request for \(item.localID)")
                    return
                }
                #expect(request.session == item.localID)

                // Host confirms control: row disappears, keyboard controls return, draft stays intact.
                seq += 1
                terminal.receive(.resized(.init(session: item.localID, seq: seq, cols: 48, rows: 30, controller: .you)), applied: AppliedMessage())
                await pump(window, rounds: 8)
                #expect(findA11y(identifier: "terminal.controlRow", in: window) == nil)
                #expect(findA11y(identifier: "terminal.capsule", in: window) != nil)
                #expect(terminal.draft == "draft-\(item.localID)")
            }
        }
    }

    @Test func photoReviewActionsFit() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousKey?.makeKey()
        }
        let draft = try await PhotoTests().prepared(1)
        var pastes = 0
        let sizes: [(CGFloat, DynamicTypeSize)] = [
            (402, .large), (402, .xxLarge), (375, .large), (375, .xxxLarge), (375, .accessibility5)
        ]
        for locale in [Self.en, Self.zhHans] {
            try await AppLocale.$override.withValue(locale) {
                for (width, size) in sizes {
                    window.frame = CGRect(x: 0, y: 0, width: width, height: 667)
                    window.rootViewController = UIHostingController(rootView:
                        TerminalPhotoReview(draft: draft, sources: PhotoSources(), destination: "Mac · Shell",
                                            eligible: true, unsupported: false) { pastes += 1 }
                            .environment(\.locale, locale)
                            .environment(\.dynamicTypeSize, size)
                    )
                    await pump(window)
                    let cancel = try #require(findA11y(identifier: "terminal.photos.cancel", in: window))
                    let paste = try #require(findA11y(identifier: "terminal.photos.paste", in: window))
                    let hint = try #require(findA11y(identifier: "terminal.photos.hint", in: window))
                    let left = frame(of: cancel, in: window)
                    let right = frame(of: paste, in: window)
                    let caption = frame(of: hint, in: window)
                    #expect(paste.accessibilityLabel == AppLocale.string("Paste photos"))
                    #expect(min(left.width, left.height, right.width, right.height) >= 43.5)
                    #expect(left.minX >= 0 && left.maxX < right.minX && right.maxX <= width)
                    #expect(abs(left.midY - right.midY) < 1)
                    if !size.isAccessibilitySize { #expect(right.height <= 44.5) }
                    if size == .large {
                        #expect(caption.minX > left.maxX && caption.maxX < right.minX)
                    } else if locale == Self.en {
                        #expect(caption.maxY <= min(left.minY, right.minY))
                        let label = UIHostingController(rootView: Text("Paste photos").font(.subheadline.bold())
                            .dynamicTypeSize(min(size, .accessibility2)))
                        #expect(right.width >= label.sizeThatFits(in: window.bounds.size).width + 27)
                    }
                    #expect(paste.accessibilityActivate())
                }
            }
        }
        #expect(pastes == sizes.count * 2)
        _ = await PhotoTests().paste(draft, TestPhotoChannel(.reject))
        await pump(window)
        let retry = try #require(findA11y(identifier: "terminal.photos.paste", in: window))
        #expect(retry.accessibilityLabel == AppLocale.string("Retry"))
        #expect(retry.accessibilityActivate())
        #expect(pastes == sizes.count * 2 + 1)
        _ = await PhotoTests().paste(draft, TestPhotoChannel(.timeout))
        await pump(window)
        #expect(findA11y(identifier: "terminal.photos.paste", in: window) == nil)
        #expect(findA11y(identifier: "terminal.photos.hint", in: window) == nil)
        let cancel = try #require(findA11y(identifier: "terminal.photos.cancel", in: window))
        #expect(cancel.accessibilityActivate())
        #expect(draft.items.isEmpty)
        draft.add([PhotoInput(name: "unreadable") { nil }])
        await pump(window)
        let disabled = try #require(findA11y(identifier: "terminal.photos.paste", in: window))
        #expect(disabled.accessibilityTraits.contains(.notEnabled))
    }

    @Test func narrowScreenLongNameThemesLocalesAndLargeTextKeepActionVisible() async throws {
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(true) }

        let previousTheme = Palette.activeTheme
        defer { Palette.apply(previousTheme) }

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        let longController = Companion.Controller.browser("Alex’s Super Long Conference Room MacBook Pro 16-inch")
        let extremeWideName = String(repeating: "宽", count: 64)
        let extremeController = Companion.Controller.browser(extremeWideName)

        for theme in [TerminalThemeID.runner, .runnerLight] {
            Palette.apply(theme)
            for (locale, expectedAction, expectedSuffix, expectedExtremeLabel) in [
                (Self.en, "Take control", "has control", "\(extremeWideName) has control"),
                (Self.zhHans, "获取控制权", "持有控制权", "\(extremeWideName) 持有控制权"),
            ] {
                try await AppLocale.$override.withValue(locale) {
                    // Narrow screens (320 pt and 375 pt) at default text size stay 44 pt tall with full Take control button inside bounds.
                    for width: CGFloat in [320, 375] {
                        window.frame = CGRect(x: 0, y: 0, width: width, height: 240)
                        window.rootViewController = UIHostingController(
                            rootView: VStack(spacing: 0) {
                                TerminalControlRow(controller: longController, onTakeControl: {})
                                Spacer(minLength: 0)
                            }
                            .environment(\.locale, locale)
                            .environment(\.uiTextSize, .default)
                            .environment(\.dynamicTypeSize, .large)
                            .preferredColorScheme(theme.isLight ? .light : .dark)
                        )
                        await pump(window)

                        let row = try #require(findA11y(identifier: "terminal.controlRow", in: window))
                        let label = try #require(findA11y(identifier: "terminal.controlLabel", in: window))
                        let button = try #require(findA11y(identifier: "terminal.takeControl", in: window))
                        let rowFrame = frame(of: row, in: window)
                        let labelFrame = frame(of: label, in: window)
                        let buttonFrame = frame(of: button, in: window)

                        #expect(abs(rowFrame.height - 44) <= 1, "Expected 44 pt at default size for \(theme.rawValue) \(locale.identifier) \(width) pt, got \(rowFrame.height)")
                        #expect(label.accessibilityLabel?.hasSuffix(expectedSuffix) == true)
                        #expect(button.accessibilityLabel == expectedAction)
                        #expect(buttonFrame.minX >= labelFrame.maxX - 1, "Button must not overlap label")
                        #expect(buttonFrame.maxX <= width + 0.5 && buttonFrame.width >= 60 && buttonFrame.height >= 43.5)
                    }

                    // Realistic narrow phone (375 × 667) at XL + xxxLarge/AX1/AX5 with a 64-wide-char name caps label height,
                    // preserves the full accessible label, keeps Take control onscreen, and leaves room for terminal output.
                    window.frame = CGRect(x: 0, y: 0, width: 375, height: 667)
                    for dt: DynamicTypeSize in [.xxxLarge, .accessibility1, .accessibility5] {
                        window.rootViewController = UIHostingController(
                            rootView: VStack(spacing: 0) {
                                Color.clear.frame(height: 50)
                                TerminalControlRow(controller: extremeController, onTakeControl: {})
                                Color.black
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .accessibilityElement()
                                    .accessibilityIdentifier("test.terminalSpace")
                            }
                            .environment(\.locale, locale)
                            .environment(\.uiTextSize, .extraLarge)
                            .environment(\.dynamicTypeSize, dt)
                            .preferredColorScheme(theme.isLight ? .light : .dark)
                        )
                        await pump(window)

                        let row = try #require(findA11y(identifier: "terminal.controlRow", in: window))
                        let label = try #require(findA11y(identifier: "terminal.controlLabel", in: window))
                        let button = try #require(findA11y(identifier: "terminal.takeControl", in: window))
                        let terminalSpace = try #require(findA11y(identifier: "test.terminalSpace", in: window))
                        let rowFrame = frame(of: row, in: window)
                        let labelFrame = frame(of: label, in: window)
                        let buttonFrame = frame(of: button, in: window)
                        let terminalFrame = frame(of: terminalSpace, in: window)

                        #expect(label.accessibilityLabel == expectedExtremeLabel)
                        #expect(button.accessibilityLabel == expectedAction)
                        #expect(labelFrame.minX >= 0 && labelFrame.maxX <= 375.5)
                        #expect(buttonFrame.minX >= 0 && buttonFrame.maxX <= 375.5)
                        #expect(buttonFrame.minY >= labelFrame.maxY - 1, "Expected stacked action below label at \(dt)")
                        #expect(buttonFrame.maxY <= 667 && rowFrame.maxY <= 667, "Action must stay vertically onscreen at \(dt)")
                        #expect(buttonFrame.height >= 43.5 && buttonFrame.width >= 80)
                        #expect(terminalFrame.height >= 150, "Expected room for terminal output below control row at \(dt), got \(terminalFrame.height)")
                    }
                }
            }
        }
    }

    @Test func nonTakeoverStatesRetainBehaviorWithoutFlashingTakeControlRow() async throws {
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(true) }

        let mac = MockData.mac
        let overview = MockData.overview(for: mac)
        let connection = MockConnection(overview: overview, feeds: MockData.feeds(for: mac), features: MockConnection.features, scripted: true)
        let account = try await MockAccount([
            .init(id: mac, name: "MacBook Pro", overview: overview, feeds: [:], features: MockConnection.features)
        ]) { _ in connection }.start()
        defer { account.finish() }

        let store = account.hosts
        let host = try #require(store.computer(mac))
        let chatSession = try #require(store.session(.init(host: mac, local: "shortcuts")))
        let shellSession = try #require(store.session(.init(host: mac, local: "shell")))
        let chatTerminal = host.terminal("shortcuts")
        let shellTerminal = host.terminal("shell")

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 760)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        try await AppLocale.$override.withValue(Self.en) {
            // 1. Transient attach (attached, snapshot delivered, resized pending): no Take control row.
            chatTerminal.attach(columns: 48, rows: 30)
            await chatTerminal.drainCommands()
            window.rootViewController = UIHostingController(
                rootView: TerminalPane(session: chatSession, onResume: {}).environment(store).environment(\.locale, Self.en)
            )
            await pump(window)
            #expect(findA11y(identifier: "terminal.controlRow", in: window) == nil)
            #expect(!collectLabels(in: window).contains("Take control"))

            guard case .snapshot(var snapshot) = try CompanionFixtures.host("snapshot_final") else {
                Issue.record("Missing snapshot fixture")
                return
            }
            snapshot.session = "shortcuts"
            chatTerminal.receive(.snapshot(snapshot), applied: AppliedMessage())
            await pump(window)
            #expect(findA11y(identifier: "terminal.controlRow", in: window) == nil)

            // Confirm desktop control -> row appears; then transition across reconnect / paused / offline / revoked / stopped.
            chatTerminal.receive(.resized(.init(session: "shortcuts", seq: snapshot.seq, cols: snapshot.cols, rows: snapshot.rows, controller: .desktop)), applied: AppliedMessage())
            await pump(window)
            #expect(findA11y(identifier: "terminal.controlRow", in: window) != nil)

            // 2. Reconnecting banner.
            await connection.state(.reconnecting)
            await pump(window)
            #expect(findA11y(identifier: "terminal.controlRow", in: window) == nil)
            #expect(collectLabels(in: window).contains { $0.contains("Reconnecting to MacBook Pro") })

            // 3. Paused card.
            await connection.state(.paused)
            await pump(window)
            #expect(findA11y(identifier: "terminal.controlRow", in: window) == nil)
            let pausedLabels = collectLabels(in: window)
            #expect(pausedLabels.contains("Remote access is paused on MacBook Pro"))
            #expect(pausedLabels.contains("Try again"))

            // 4. Offline card.
            await connection.state(.offline)
            await pump(window)
            #expect(findA11y(identifier: "terminal.controlRow", in: window) == nil)
            let offlineLabels = collectLabels(in: window)
            #expect(offlineLabels.contains("Can’t reach MacBook Pro"))
            #expect(offlineLabels.contains("Try again"))

            // 5. Revoked card.
            await connection.state(.unknownDevice)
            await pump(window)
            #expect(findA11y(identifier: "terminal.controlRow", in: window) == nil)
            #expect(!collectLabels(in: window).contains("Take control"))
            #expect(!collectLabels(in: window).contains("Try again"))

            // 6. Stopped chat overlay.
            await connection.state(.connected)
            await connection.status("shortcuts", .stopped)
            await pump(window)
            #expect(findA11y(identifier: "terminal.controlRow", in: window) == nil)
            #expect(findA11y(identifier: "chat.stoppedCard", in: window) != nil)

            // 7. Closed standalone shell card.
            _ = try await attachWithController(shellTerminal, localID: "shell", controller: .desktop)
            shellTerminal.receive(.closed(.init(session: "shell", reason: WireValue(.exited))), applied: AppliedMessage())
            window.rootViewController = UIHostingController(
                rootView: TerminalPane(session: shellSession).environment(store).environment(\.locale, Self.en)
            )
            await pump(window)
            #expect(findA11y(identifier: "terminal.controlRow", in: window) == nil)
            let closedLabels = collectLabels(in: window)
            #expect(closedLabels.contains("This terminal has closed"))
            #expect(!closedLabels.contains("Take control"))
            #expect(!closedLabels.contains("Try again"))
        }
    }
}
