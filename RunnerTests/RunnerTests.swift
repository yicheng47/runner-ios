import Foundation
import Testing
import UIKit
import SwiftUI
@testable import Runner

@MainActor struct RunnerTests {
    private func store() -> Hosts {
        let suite = "RunnerTests.\(UUID().uuidString)"
        return Hosts(defaults: UserDefaults(suiteName: suite)!, keychain: KeychainStore(service: suite))
    }
    @Test func startsSignedOutAndSignedInLoadsTheAccountsComputers() async throws {
        let signedOut = store()
        #expect(!signedOut.hasContent && signedOut.hosts.isEmpty)
        let account = try await MockAccount.sample(), store = account.hosts
        defer { account.finish() }
        #expect(store.hasContent && store.hosts.count == 4)
        #expect(store.sessions.count == MockData.overview(for: MockData.mac).sessions.count)
        await store.signOut()
        #expect(!store.hasContent && store.hosts.isEmpty)
    }
    @Test func launchScreenUsesTheApprovedMarkAndAdaptiveBackground() throws {
        #expect(Bundle.main.infoDictionary?["UIUserInterfaceStyle"] == nil)
        let launch = try #require(Bundle.main.infoDictionary?["UILaunchScreen"] as? [String: Any])
        #expect(launch["UIColorName"] as? String == "LaunchBackground")
        #expect(launch["UIImageName"] as? String == "LaunchMark")
        #expect(launch["UIImageRespectsSafeAreaInsets"] as? Bool == false)
        let background = try #require(UIColor(named: "LaunchBackground"))
        for (style, expected): (UIUserInterfaceStyle, [CGFloat]) in [(.light, [226, 228, 233]), (.dark, [28, 29, 35])] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
            #expect(background.resolvedColor(with: traits).getRed(&red, green: &green, blue: &blue, alpha: &alpha))
            #expect(zip([red, green, blue], expected).allSatisfy { abs($0 * 255 - $1) < 0.1 } && alpha == 1)

            let mark = try #require(UIImage(named: "LaunchMark", in: .main, compatibleWith: traits))
            #expect(mark.size == CGSize(width: 276, height: 152))
            let image = try #require(mark.cgImage)
            let palette = (style == .light ? TerminalThemeID.runnerLight : .runner).ui
            var pixels = [UInt32](repeating: 0, count: image.width * image.height)
            try pixels.withUnsafeMutableBytes { storage in
                let context = try #require(CGContext(
                    data: storage.baseAddress, width: image.width, height: image.height,
                    bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                ))
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            #expect(pixels.contains(0xFF000000 | UInt32(palette.accent)), "Lead chevron")
            #expect(pixels.contains(0xFF000000 | UInt32(palette.secondary)), "Slogan")
        }
    }
    @Test(.serialized, arguments: [false, true])
    func signedInLoadingBackgroundFollowsWindowAndToolbarStaysAtTop(_ dark: Bool) async throws {
        let suite = "RunnerLoadingLayout.\(UUID().uuidString)", keychain = KeychainStore(service: suite)
        try keychain.saveDeviceCredential("mock")
        defer { try? keychain.deleteDeviceCredential() }
        let store = Hosts(defaults: UserDefaults(suiteName: suite)!, keychain: keychain)
        #expect(store.isLoadingDirectory && store.pairedHosts.isEmpty && !store.needsPairing && store.hasContent)
        let controller = UIHostingController(rootView: ContentView().environment(store))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        window.rootViewController = controller; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previousWindow?.makeKey() }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        func snapshot() -> UIImage {
            UIGraphicsImageRenderer(size: window.bounds.size, format: format).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
        }
        let image = snapshot()
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("sessions-loading-\(UUID().uuidString)-\(dark ? "dark" : "light").png")
        try #require(image.pngData()).write(to: path)
        print("Signed-in loading render: \(path.path)")
        let cgImage = try #require(image.cgImage), width = cgImage.width, height = cgImage.height
        func imagePixels(_ image: CGImage) throws -> [UInt8] {
            var values = [UInt8](repeating: 0, count: width * height * 4)
            try values.withUnsafeMutableBytes { storage in
                let context = try #require(CGContext(data: storage.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
            return values
        }
        let pixels = try imagePixels(cgImage)
        let expected = dark ? [28, 29, 35] : [226, 228, 233]
        for y in [height / 3, height * 2 / 3] {
            for x in [8, width - 9] {
                let offset = (y * width + x) * 4
                let actual = pixels[offset..<offset + 3].map(Int.init)
                #expect(zip(actual, expected).allSatisfy { abs($0 - $1) <= 1 }, "Background at (\(x), \(y)): \(actual), expected \(expected)")
            }
        }
        func toolbarTop(_ values: [UInt8]) -> Int? {
            (0..<height / 2).first { y in
                (24..<140).contains { x in
                    let offset = (y * width + x) * 4
                    return values[offset..<offset + 3].allSatisfy { dark ? $0 > 100 : $0 < 150 }
                }
            }
        }
        let loadingTop = try #require(toolbarTop(pixels))
        let loaded = try await MockAccount.sample()
        defer { loaded.finish() }
        let loadedController = UIHostingController(rootView: ContentView().environment(loaded.hosts))
        window.rootViewController = loadedController
        loadedController.view.setNeedsLayout(); loadedController.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        #expect(loaded.hosts.effectiveTheme == (dark ? .runner : .runnerLight))
        let loadedPixels = try imagePixels(#require(snapshot().cgImage))
        let loadedTop = try #require(toolbarTop(loadedPixels))
        #expect(abs(loadingTop - loadedTop) <= 8, "Loading and loaded toolbar glyphs must stay at the same top position")
    }
    @Test func needsYouCountsPerComputerOfflineRetentionAndScopedIDs() async throws {
        let account = try await MockAccount.sample(), store = account.hosts
        defer { account.finish() }
        let mac = MockData.mac, pc = MockData.pc, mini = MockData.mini
        #expect(store.needsYouCount(mac) == 3 && store.needsYouCount(pc) == 0 && store.needsYouCount(mini) == 0)
        #expect(store.projects.filter { $0.name == "runner" }.count == 1)
        #expect(Set(store.projects.map(\.id)).count == store.projects.count)
        #expect(Set(store.sessions.map(\.id)).count == store.sessions.count)
        // The open computer retains its dimmed overview across a drop.
        await account.connection(mac).state(.offline)
        #expect(store.needsYouCount(mac) == 3 && !store.canAct(on: mac))
        // Switching to another computer releases the old computer's cached state and connects the new one.
        store.showSessions(for: pc)
        for _ in 0..<200 where store.computer(pc)?.overview == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(store.needsYouCount(mac) == 0 && store.computer(mac)?.overview == nil)
        #expect(store.projects.contains { $0.id == ProjectID(host: pc, local: "runner") })
        #expect(store.sessions.allSatisfy { $0.id.host == pc })
        store.showSessions(for: mini)
        #expect(store.computer(pc)?.overview == nil && !store.canAct(on: mini))
        store.showSessions(for: mac)
        for _ in 0..<200 where store.computer(mac)?.overview == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(store.needsYouCount(mac) == 3 && store.canAct(on: mac))
    }
    @Test func filtersAnswerPostAndFollowUseTheProtocol() async throws {
        let account = try await MockAccount.sample(), store = account.hosts
        defer { account.finish() }
        let question = try #require(store.questions.first)
        let host = try #require(store.computer(question.id.host))
        await host.loadFeed(question.missionID.local)
        let count = store.feeds[question.missionID]?.count ?? 0
        #expect(await store.answer(question.id, choice: "Ship alone"))
        #expect(!((await store.answer(question.id, choice: "Wait for Phase 2"))))
        #expect(store.openQuestion(for: question.missionID) == nil)
        #expect(store.needsYouCount(question.id.host) == 2)
        #expect(store.feeds[question.missionID]?.count == count + 1)
        let reply = try #require(store.feeds[question.missionID]?.last)
        #expect(reply.sender == "you" && reply.text == "Ship alone" && reply.ask == nil)
        let mission = try #require(store.mission(question.missionID))
        #expect(!(await store.post(to: mission.id, text: " \n", recipient: nil)))
        #expect(await store.post(to: mission.id, text: "@coder carry on", recipient: nil))
        #expect(store.feeds[mission.id]?.last?.recipient == nil)
        let coder = try #require(mission.slots.first { $0.handle == "coder" })
        #expect(await store.post(to: mission.id, text: "continue", recipient: coder.id))
        #expect(store.feeds[mission.id]?.last?.recipient == coder.id)
        host.unfollow(mission.id.local)
    }
    @Test func sessionsLoadOnlyWhileAPairedComputerAwaitsItsFirstOverview() async throws {
        let id = MockData.mac, pairing = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: MockData.macKey, name: "Mac", pairedAt: Date())
        let account = try MockAccount([.init(id: id, name: "Mac", online: false)]) { _ in MockConnection(connects: false) }
        defer { account.finish() }
        try await account.start()
        let store = account.hosts, host = try #require(store.computer(id)), connection = account.connection(id)
        await host.stop(); host.forget()
        host.start()
        for _ in 0..<200 where await connection.hasClient == false { try await Task.sleep(for: .milliseconds(5)) }
        #expect(host.state == .connecting && !store.isLoadingSessions, "a computer that isn't paired doesn't hold the list")
        await connection.event(.paired(pairing, nil))
        store.selectSessionsHost(id)
        #expect(store.isLoadingSessions)
        await connection.state(.reconnecting)
        #expect(!store.isLoadingSessions)
        host.applyOverview(MockData.empty)
        #expect(!store.isLoadingSessions)
        host.forget(); await connection.event(.paired(pairing, nil))
        for state: ConnectionState in [.offline, .signedOut, .badHandshake, .unsupportedVersion, .disconnected] {
            await connection.state(state)
            #expect(!store.isLoadingSessions)
        }
        await connection.state(.connecting)
        #expect(store.isLoadingSessions)
        await store.signOut()
        #expect(!store.isLoadingSessions)
    }
    @Test func preferencesPersistAndForgetLeavesDirectoryComputer() async throws {
        let suite = "RunnerTests.\(UUID().uuidString)", defaults = UserDefaults(suiteName: "RunnerPrefs.\(UUID().uuidString)")!
        let plain = Hosts(defaults: defaults, keychain: KeychainStore(service: suite))
        plain.preferences.fontSize = 16
        let restored = Hosts(defaults: defaults, keychain: KeychainStore(service: suite))
        #expect(restored.preferences == plain.preferences)
        #expect(restored.hosts.isEmpty)
        let account = try await MockAccount.sample(defaults: defaults), store = account.hosts
        defer { account.finish() }
        let id = MockData.mac
        store.showSessions(for: id)
        await store.forgetHost(id)
        #expect(store.host(id) != nil && !store.isPaired(id))
        #expect(!store.sessions.contains { $0.id.host == id })
        #expect(store.sessionsHost == nil)
    }
    @Test func oldMacWidthPreferenceKeepsOtherSettings() throws {
        let suite = "RunnerLegacyPrefs.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data(#"{"width":"Mac size","typing":"Live","keyRow":false,"fontSize":16,"appearance":"Dark"}"#.utf8), forKey: "terminalPreferences.v1")
        let store = Hosts(defaults: defaults, keychain: KeychainStore(service: suite))
        #expect(store.preferences == TerminalPreferences(theme: .runnerLight, fontSize: 16))
        let encoded = try JSONEncoder().encode(store.preferences)
        let json = String(decoding: encoded, as: UTF8.self)
        #expect(!json.contains("width"))
        #expect(!json.contains("keyRow"))
        #expect(!json.contains("appearance"))
    }
    @Test func terminalControlsInputAndRendererCredit() async throws {
        let connection = MockConnection(scripted: true)
        let terminal = TerminalSession(id: "s", connection: connection)
        let renderer = UUID()
        terminal.registerRenderer(renderer)
        terminal.setRendererLive(renderer, live: true)
        terminal.connectionChanged(.connected); terminal.attach(columns: 52, rows: 36)
        await terminal.drainCommands()
        terminal.send([97], allowed: true)
        await connection.expectInputs([], from: terminal)
        let snapshot = try CompanionFixtures.host("snapshot_final")
        let receipt = AppliedMessage()
        terminal.receive(snapshot, applied: receipt)
        #expect(!(await receipt.isApplied))
        let resized = Companion.HostMessage.resized(.init(session: "s", seq: 10, cols: 100, rows: 30, controller: .you))
        terminal.receive(resized, applied: AppliedMessage())
        terminal.compose("你好", allowed: true)
        terminal.send([127], allowed: true)
        terminal.send(TerminalInputModifiers(control: true).apply(to: [99]), allowed: true)
        let typed = ["你好\r", "\u{7F}", "\u{03}"]
        await connection.expectInputs(typed, from: terminal)
        terminal.appliedOutput(through: terminal.output.count)
        await receipt.wait()
        #expect(await receipt.isApplied)
        terminal.receive(.resized(.init(session: "s", seq: 11, cols: 100, rows: 30, controller: .desktop)), applied: AppliedMessage())
        terminal.send([98], allowed: true)
        await connection.expectInputs(typed, from: terminal)
        terminal.connectionChanged(.reconnecting); terminal.send([99], allowed: true)
        await connection.expectInputs(typed, from: terminal)
        #expect(terminal.latestQueuedInputWriteID == 3)
        terminal.detach(); await terminal.drainCommands()
        #expect(!terminal.isAttached)
    }
    @Test(arguments: ["timeout", "failed"])
    func failedOrTimedOutAttachCleansUpAndAllowsRetry(_ code: String) async throws {
        let failure = ServiceFailure(code: code, message: "Attach failed")
        let connection = MockConnection(scripted: true, failure: failure)
        let terminal = TerminalSession(id: "s", connection: connection)
        terminal.connectionChanged(.connected)
        terminal.attach(columns: 52, rows: 36)
        await terminal.drainCommands()
        #expect(!terminal.isAttached)
        #expect(terminal.controller == .none)
        #expect(terminal.error == failure.localizedDescription)
        let lateReceipt = AppliedMessage()
        terminal.receive(try CompanionFixtures.host("snapshot_final"), applied: lateReceipt)
        await lateReceipt.wait()
        #expect(await lateReceipt.isApplied)

        await connection.setFailure(nil)
        terminal.attach(columns: 60, rows: 24)
        await terminal.drainCommands()
        #expect(terminal.isAttached)
        #expect(terminal.error == nil)
        let requests = await connection.messages
        #expect(requests.filter { if case .attach = $0 { true } else { false } }.count == 2)
    }
    @Test func terminalInputIsQueuedWithoutWaitingForEachReply() async throws {
        let connection = UnansweredInputConnection()
        let terminal = TerminalSession(id: "s", connection: connection)
        terminal.connectionChanged(.connected); terminal.attach(columns: 52, rows: 36)
        await terminal.drainCommands()
        terminal.receive(try CompanionFixtures.host("snapshot_final"), applied: AppliedMessage())
        terminal.receive(.resized(.init(session: "s", seq: 10, cols: 100, rows: 30, controller: .you)), applied: AppliedMessage())
        for byte: UInt8 in [97, 98, 99] { terminal.send([byte], allowed: true) }
        await terminal.drainCommands()
        let inputs = await connection.messages.compactMap { if case .input(let request) = $0 { request.data.data } else { nil as Data? } }
        #expect(inputs == [Data([97]), Data([98]), Data([99])])
    }
    @Test func newStatusMakesLocallyReadSessionUnreadAgain() throws {
        let id = MockData.mac
        var overview = MockData.overview(for: id)
        let computer = AccountComputer(id: id.rawValue, name: "Mac", info: .init(), fingerprint: "mock", online: true)
        let store = HostStore(computer: computer, pairing: nil, connection: MockConnection(scripted: true))
        store.applyOverview(overview); store.markRead("release")
        #expect(!store.isUnread("release"))
        store.applyOverview(overview)
        #expect(!store.isUnread("release"))
        overview.sessions["release"]?.status = WireValue(.working); store.applyOverview(overview)
        overview.sessions["release"]?.status = WireValue(.idle); store.applyOverview(overview)
        #expect(store.isUnread("release"))
    }
    @Test func hardwareAndIMEKeepNativeEditingBoundary() {
        let field = TerminalKeyboardResponder()
        var keys = 0
        field.onKey = { _, _ in keys += 1 }
        let key = UIKeyCommand(input: "c", modifierFlags: .control, action: #selector(TerminalKeyboardResponder.forwardKey(_:)))
        field.forwardKey(key); #expect(keys == 0)
        field.inputAllowed = true; field.forwardKey(key); #expect(keys == 1)
        field.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
        field.forwardKey(key); #expect(keys == 1)
        field.unmarkText(); field.inputAllowed = false; field.forwardKey(key); #expect(keys == 1)
    }

}
private actor UnansweredInputConnection: CompanionConnection {
    var messages: [Companion.ClientMessage] = []
    func run(secret: PairingSecret?, pairing: PairedComputer?, name: String, fingerprint: String, deliver: @escaping @Sendable (HostEvent) async -> Void) async {}
    func request(_ make: @Sendable (UInt64) -> Companion.ClientMessage) async throws -> JSONValue { try await submit(make).value }
    func submit(_ make: @Sendable (UInt64) -> Companion.ClientMessage) async -> Task<JSONValue, Error> {
        let message = make(UInt64(messages.count + 1)); messages.append(message)
        guard message.requestName == "input" else { return Task { .object([:]) } }
        return Task { try await Task.sleep(for: .seconds(60)); return .object([:]) }
    }
    func stop(detaching: [String]) {}
}
