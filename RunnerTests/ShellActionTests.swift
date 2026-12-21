import Foundation
import Testing
@testable import Runner

private func shellConnection(features: [String] = ["rename", "pin", "close"], shellInPane: Bool = false) -> MockConnection {
    var overview = MockData.overview(for: MockData.mac)
    if shellInPane, let index = overview.tabs.firstIndex(where: { $0.id == "shell" }) {
        overview.tabs[index].id = "pane-shell-tab"
        overview.tabs[index].panes = .leaf("shell"); overview.tabs[index].shells = []
        if let node = overview.sidebar?.firstIndex(where: { $0.kind.rawValue == "tab" && $0.id == "shell" }) { overview.sidebar?[node].id = "pane-shell-tab" }
    } else if let index = overview.tabs.firstIndex(where: { $0.id == "shell" }) {
        overview.tabs[index].panes = .leaf(nil); overview.tabs[index].shells = ["shell"]
    }
    return MockConnection(overview: overview, features: features, scripted: true)
}
private let closeRefused = ServiceFailure(code: "failed", message: "Cannot close this shell.")

@MainActor struct ShellActionTests {
    private func started(_ connection: any CompanionConnection) async throws -> HostStore {
        let host = HostStore(computer: .init(id: "host", name: "Mac", info: .init(), fingerprint: "mock", online: true), pairing: nil, connection: connection)
        host.start()
        for _ in 0..<200 where host.overview == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(host.overview != nil)
        return host
    }
    @Test func capabilitiesSessionKindTabAndConnectionGateDispatch() async throws {
        let connection = shellConnection(features: ["close"]), host = try await started(connection)
        for action in [HostStore.ShellAction.rename, .pin] {
            #expect(!host.supportsShell(action, session: "shell"))
            await host.actOnShell(action, session: "shell")
        }
        #expect(!host.supportsShell(.close, session: "shortcuts"))
        await host.actOnShell(.close, session: "shortcuts")
        #expect(host.supportsShell(.close, session: "shell"))
        await connection.state(.reconnecting); await connection.state(.connected)
        #expect(!host.supportsShell(.close, session: "shell"))
        await host.actOnShell(.close, session: "shell")
        #expect(await connection.messages.allSatisfy { $0.requestName == "overview" })
        await host.stop()
    }
    @Test(arguments: [false, true]) func requestsUseSessionAndTabTargetsAndWaitForPushedRemoval(shellInPane: Bool) async throws {
        let connection = shellConnection(shellInPane: shellInPane), host = try await started(connection)
        let before = host.overview
        await host.actOnShell(.rename, session: "shell", name: "Build")
        await host.actOnShell(.pin, session: "shell")
        await host.actOnShell(.close, session: "shell")
        #expect(host.overview == before)
        let requests = await connection.messages
        guard case .rename(let rename) = requests[1], case .pin(let pin) = requests[2], case .close(let close) = requests[3] else {
            Issue.record("Missing shell actions"); return
        }
        #expect(rename.target == .init(kind: .session, id: "shell") && rename.name == "Build")
        #expect(pin.target == .init(kind: .tab, id: shellInPane ? "pane-shell-tab" : "shell") && pin.pinned)
        #expect(close.session == "shell")
        await connection.update { $0.tabs.removeAll { $0.shells.contains("shell") || $0.panes.sessionIDs.contains("shell") } }
        #expect(!host.supportsShell(.pin, session: "shell"))
        await host.actOnShell(.pin, session: "shell")
        #expect(await connection.messages.count == 4)
        await connection.update { $0.sessions.removeValue(forKey: "shell") }
        #expect(host.overview?.sessions["shell"] == nil)
        await host.stop()
    }
    @Test func duplicateCloseIsBlockedAndFailureStaysOnShell() async throws {
        let connection = shellConnection(), host = try await started(connection)
        await connection.hold("close")
        let action = Task { await host.actOnShell(.close, session: "shell") }
        for _ in 0..<200 where await connection.held == nil { await Task.yield() }
        await host.actOnShell(.close, session: "shell")
        #expect(await connection.messages.filter { $0.requestName == "close" }.count == 1)
        await connection.release(failure: closeRefused); await action.value
        #expect(host.shellErrors["shell"] == "Cannot close this shell.")
        #expect(host.error == nil && host.actingOnShell.isEmpty && host.overview?.sessions["shell"] != nil)
        await connection.hold("close")
        let stale = Task { await host.actOnShell(.close, session: "shell") }
        for _ in 0..<200 where await connection.held == nil { await Task.yield() }
        await connection.state(.reconnecting); await connection.state(.connected)
        await connection.release(failure: closeRefused); await stale.value
        #expect(host.shellErrors["shell"] == nil)
        await host.stop()
    }
    @Test func mockClosesRunningAndStoppedShellsButRejectsChats() async throws {
        let connection = MockConnection(overview: MockData.overview(for: MockData.mac))
        let host = try await started(connection)
        for session in ["shell", "old-shell"] {
            await host.actOnShell(.close, session: session)
            #expect(host.overview?.sessions[session] == nil)
            #expect(host.shellTab(session) == nil)
        }
        do {
            _ = try await connection.request { .close(.init(id: $0, session: "shortcuts")) }
            Issue.record("Chat close must be rejected")
        } catch let failure as ServiceFailure { #expect(failure.code == "failed") }
        #expect(host.overview?.sessions["shortcuts"] != nil)
        await host.stop()
    }
}
