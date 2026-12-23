import CryptoKit
import Foundation
import Network
import SwiftUI
import Testing
@testable import Runner

@MainActor
struct RelayStabilityTests {
    @Test func directoryOnlineActsAsWakeHintWithoutStoppingRunningHosts() async throws {
        let suite = "RunnerWakeHint.\(UUID().uuidString)"
        let domain = "wake-\(UUID().uuidString.lowercased())"
        let keychain = KeychainStore(service: suite)
        let keyA = Data(repeating: 1, count: 32)
        let keyB = Data(repeating: 2, count: 32)
        let keyC = Data(repeating: 3, count: 32)
        let pairingA = PairedComputer(privateKey: Data(repeating: 9, count: 32), publicKey: keyA, name: "Alpha", pairedAt: Date())
        let pairingB = PairedComputer(privateKey: Data(repeating: 9, count: 32), publicKey: keyB, name: "Beta", pairedAt: Date())
        let pairingC = PairedComputer(privateKey: Data(repeating: 9, count: 32), publicKey: keyC, name: "Gamma", pairedAt: Date())
        try keychain.saveDeviceCredential("secret")
        try keychain.saveComputer(pairingA)
        try keychain.saveComputer(pairingB)
        try keychain.saveComputer(pairingC)

        let idA = HostID(rawValue: pairingA.fingerprint)
        let idB = HostID(rawValue: pairingB.fingerprint)
        let idC = HostID(rawValue: pairingC.fingerprint)
        var hostA = AccountComputer(id: pairingA.fingerprint, relayHostID: "1", name: "Alpha", info: .init(platform: "macos", runnerVersion: "0.18.0"), fingerprint: pairingA.fingerprint, online: true)
        var hostB = AccountComputer(id: pairingB.fingerprint, relayHostID: "2", name: "Beta", info: .init(platform: "macos", runnerVersion: "0.18.0"), fingerprint: pairingB.fingerprint, online: false)
        let hostC = AccountComputer(id: pairingC.fingerprint, relayHostID: "3", name: "Gamma", info: .init(platform: "macos", runnerVersion: "0.18.0"), fingerprint: pairingC.fingerprint, online: true)
        MockDirectory.serve([hostA, hostB, hostC], at: domain)

        let connA = SpyConnection()
        let connB = SpyConnection()
        let connC = SpyConnection(terminalFailure: .signedOut)
        let conns = [pairingA.fingerprint: connA, pairingB.fingerprint: connB, pairingC.fingerprint: connC]

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let defaults = UserDefaults(suiteName: suite)!
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://\(domain).test")!, session: URLSession(configuration: config)),
            keychain: keychain,
            connectionFactory: { info, _ in conns[info.id] ?? SpyConnection() }
        )
        defer {
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.deleteComputer(fingerprint: pairingA.fingerprint)
            try? keychain.deleteComputer(fingerprint: pairingB.fingerprint)
            try? keychain.deleteComputer(fingerprint: pairingC.fingerprint)
        }

        hosts.setActive(true)
        for _ in 0..<200 where hosts.computer(idA)?.state != .connected {
            try await Task.sleep(for: .milliseconds(5))
        }
        // Only the open computer (A) starts; offline B and non-open online C stay stopped.
        #expect(hosts.openSessionsHost == idA)
        #expect(hosts.computer(idA)?.isRunning == true)
        #expect(await connA.starts == 1)
        #expect(await connA.stops == 0)
        #expect(hosts.computer(idB)?.isRunning == false)
        #expect(await connB.starts == 0)
        #expect(hosts.computer(idC)?.isRunning == false)
        #expect(await connC.starts == 0)

        // Subsequent directory poll reports A offline and B online: open A stays running (wake hint), non-open B stays stopped.
        hostA.online = false
        hostB.online = true
        MockDirectory.serve([hostA, hostB, hostC], at: domain)
        await hosts.refreshComputers()

        #expect(hosts.computer(idA)?.isRunning == true)
        #expect(hosts.computer(idA)?.state == .connected)
        #expect(await connA.stops == 0)
        #expect(hosts.computer(idB)?.isRunning == false)
        #expect(await connB.starts == 0)

        // Switching to C stops A and runs C; C's non-retriable 4401/.signedOut stops C and subsequent polls do not restart it.
        hosts.selectSessionsHost(idC)
        for _ in 0..<200 {
            if await connA.stops >= 1, hosts.computer(idC)?.state == .signedOut, hosts.computer(idC)?.isRunning == false { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await connA.stops == 1)
        #expect(hosts.computer(idC)?.state == .signedOut)
        #expect(hosts.computer(idC)?.isRunning == false)
        await hosts.refreshComputers()
        #expect(await connC.starts == 1)

        // Switching to B connects B; removing B from the directory tears B down while keeping its local paired row offline.
        hosts.selectSessionsHost(idB)
        for _ in 0..<200 where hosts.computer(idB)?.state != .connected {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await connB.starts == 1)
        MockDirectory.serve([hostA, hostC], at: domain)
        await hosts.refreshComputers()
        #expect(await connB.stops == 1)

        // Re-open online A and verify rotating A's fingerprint still tears down the previous A instance.
        hostA.online = true
        MockDirectory.serve([hostA, hostC], at: domain)
        await hosts.refreshComputers()
        hosts.selectSessionsHost(idA)
        for _ in 0..<200 where hosts.computer(idA)?.state != .connected {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await connA.starts == 2)
        var rotatedA = hostA
        let rotatedFpA = ComputerFingerprint.format(Data(repeating: 7, count: 32))
        rotatedA.id = rotatedFpA
        rotatedA.fingerprint = rotatedFpA
        MockDirectory.serve([rotatedA], at: domain)
        await hosts.refreshComputers()
        #expect(await connA.stops == 2)
    }

    @Test func directoryWakeHintRunsOnlyTheSingleOpenComputerAcrossManyOnlineHosts() async throws {
        let suite = "RunnerCap.\(UUID().uuidString)"
        let domain = "cap-\(UUID().uuidString.lowercased())"
        let keychain = KeychainStore(service: suite)
        try keychain.saveDeviceCredential("secret")

        var directory: [AccountComputer] = []
        var conns: [String: SpyConnection] = [:]
        var fingerprints: [String] = []
        for index in 0..<34 {
            let publicKey = Data((0..<32).map { UInt8(($0 + index) & 0xff) })
            let pairing = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: publicKey, name: "Host-\(index)", pairedAt: Date())
            try keychain.saveComputer(pairing)
            fingerprints.append(pairing.fingerprint)
            let online = index < 32
            let info = AccountComputer(id: pairing.fingerprint, relayHostID: String(index + 1), name: "Host-\(index)", info: .init(platform: "macos", runnerVersion: "0.18.0"), fingerprint: pairing.fingerprint, online: online)
            directory.append(info)
            conns[info.id] = SpyConnection()
        }
        MockDirectory.serve(directory, at: domain)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let defaults = UserDefaults(suiteName: suite)!
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://\(domain).test")!, session: URLSession(configuration: config)),
            keychain: keychain,
            connectionFactory: { info, _ in conns[info.id]! }
        )
        defer {
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            for fp in fingerprints { try? keychain.deleteComputer(fingerprint: fp) }
        }

        let firstID = HostID(rawValue: fingerprints[0])
        hosts.setActive(true)
        for _ in 0..<300 where hosts.computer(firstID)?.state != .connected {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.openSessionsHost == firstID)
        #expect(hosts.computers.filter(\.isRunning).count == 1)
        #expect(hosts.computer(firstID)?.isRunning == true)

        // All 32 hosts appear offline in directory while #32/#33 appear online: open h-0 stays running, none of the others start.
        for i in 0..<32 { directory[i].online = false }
        directory[32].online = true
        directory[33].online = true
        MockDirectory.serve(directory, at: domain)
        await hosts.refreshComputers()

        #expect(hosts.computers.filter(\.isRunning).count == 1)
        #expect(hosts.computer(firstID)?.isRunning == true)
        #expect(hosts.computer(HostID(rawValue: fingerprints[32]))?.isRunning == false)
        #expect(hosts.computer(HostID(rawValue: fingerprints[33]))?.isRunning == false)
    }

    @Test func agentTerminalReattachesWhenOverviewFailsAndRespectsHeldControl() async throws {
        let overview = Companion.Overview(
            projects: [],
            tabs: [.init(id: "tab", project: nil, name: "Chat", pinned: false, panes: .leaf("chat"), shells: [])],
            missions: [],
            sessions: ["chat": .init(kind: WireValue(.chat), title: "Chat", runtime: "codex", cwd: nil, status: WireValue(.working), reason: nil, unread: false)],
            sidebar: nil
        )
        let connection = OverviewGateConnection(overview: overview)
        let host = HostStore(computer: .init(id: "host", name: "Mac", info: .init(), fingerprint: "mock", online: true), pairing: nil, connection: connection)
        host.start()
        for _ in 0..<200 where host.overview == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await connection.overviewAttempts == 1)

        let terminal = host.terminal("chat")
        terminal.attach(columns: 44, rows: 30)
        await terminal.drainCommands()

        guard case .snapshot(var snapshot) = try CompanionFixtures.host("snapshot_final") else {
            Issue.record("Missing snapshot fixture"); return
        }
        snapshot.session = "chat"
        terminal.receive(.snapshot(snapshot), applied: AppliedMessage())
        terminal.receive(.resized(.init(session: "chat", seq: snapshot.seq, cols: snapshot.cols, rows: snapshot.rows, controller: .desktop)), applied: AppliedMessage())
        #expect(!terminal.canInput && terminal.canTakeControl)

        // Hold refreshOverview() across disconnect -> reconnect while only viewing:
        // terminal must reattach immediately with .ifFree while overview remains held.
        await connection.setHoldOverview(true)
        await connection.sendState(.reconnecting)
        await connection.sendState(.connected)
        for _ in 0..<200 {
            if await connection.heldOverviewCount >= 1, (await connection.attaches.count) >= 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        await terminal.drainCommands()
        #expect(await connection.heldOverviewCount == 1)
        let attaches1 = await connection.attaches
        #expect(attaches1.count == 2)
        #expect(attaches1.last?.control.effective == .ifFree)

        // Fail the held overview request (simulating timeout/error) before proceeding.
        let overviewFailure = ServiceFailure(code: "timeout", message: "Overview timed out")
        try await connection.releaseHeldOverviews(throwing: overviewFailure)
        for _ in 0..<200 where host.error == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await connection.heldOverviewCount == 0)
        #expect(host.error == overviewFailure.localizedDescription)

        // Detach and re-attach manually after the failed overview: manual attach sends .take.
        terminal.detach()
        await terminal.drainCommands()
        terminal.attach(columns: 44, rows: 30)
        await terminal.drainCommands()
        let attaches2 = await connection.attaches
        #expect(attaches2.count == 3)
        #expect(attaches2.last?.control.effective == .take)

        // Once the phone holds control (.you), automatic reconnect sends .take even when overview is held/failing.
        terminal.receive(.snapshot(snapshot), applied: AppliedMessage())
        terminal.receive(.resized(.init(session: "chat", seq: snapshot.seq, cols: snapshot.cols, rows: snapshot.rows, controller: .you)), applied: AppliedMessage())
        await connection.sendState(.reconnecting)
        await connection.sendState(.connected)
        for _ in 0..<200 {
            if await connection.heldOverviewCount >= 1, (await connection.attaches.count) >= 4 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        await terminal.drainCommands()
        #expect(await connection.heldOverviewCount == 1)
        let attaches3 = await connection.attaches
        #expect(attaches3.count == 4)
        #expect(attaches3.last?.control.effective == .take)

        await connection.setHoldOverview(false)
        try await connection.releaseHeldOverviews(throwing: ServiceFailure(code: "timeout", message: "Overview timed out"))
        #expect(await connection.heldOverviewCount == 0)

        // A stopped session still waits until sessionStatus(stopped: false) rather than blindly attaching on reconnect.
        await connection.sendStatus("chat", .stopped)
        await connection.sendState(.reconnecting)
        await connection.sendState(.connected)
        for _ in 0..<200 where await connection.overviewAttempts < 4 { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(40))
        #expect((await connection.attaches.count) == 4)

        await host.stop()
    }

    @Test func manualInitialAttachAndReopenWhileDisconnectedTakeControlWhileViewingUsesIfFree() async throws {
        let overview = Companion.Overview(
            projects: [],
            tabs: [.init(id: "tab", project: nil, name: "Chat", pinned: false, panes: .leaf("chat"), shells: [])],
            missions: [],
            sessions: ["chat": .init(kind: WireValue(.chat), title: "Chat", runtime: "codex", cwd: nil, status: WireValue(.working), reason: nil, unread: false)],
            sidebar: nil
        )
        let connection = OverviewGateConnection(overview: overview)
        let host = HostStore(computer: .init(id: "host", name: "Mac", info: .init(), fingerprint: "mock", online: true), pairing: nil, connection: connection)
        let terminal = host.terminal("chat")

        // Opening a terminal before the host first connects preserves manual .take intent
        // across pre-connect geometry updates.
        terminal.connectionChanged(.connecting)
        terminal.attach(columns: 44, rows: 30)
        terminal.attach(columns: 48, rows: 32)
        #expect((await connection.attaches.count) == 0)

        host.start()
        for _ in 0..<200 where (await connection.attaches.count) < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        await terminal.drainCommands()
        #expect(await connection.attaches.last?.control.effective == .take)

        // Desktop currently holds control: phone is only viewing (heldControl == false).
        guard case .snapshot(var snapshot) = try CompanionFixtures.host("snapshot_final") else {
            Issue.record("Missing snapshot fixture"); return
        }
        snapshot.session = "chat"
        terminal.receive(.snapshot(snapshot), applied: AppliedMessage())
        terminal.receive(.resized(.init(session: "chat", seq: snapshot.seq, cols: snapshot.cols, rows: snapshot.rows, controller: .desktop)), applied: AppliedMessage())
        #expect(!terminal.canInput && terminal.canTakeControl)

        // Reconnect while already viewing (even with a layout attach while disconnected) keeps .ifFree.
        await connection.sendState(.reconnecting)
        terminal.attach(columns: 48, rows: 34)
        await connection.sendState(.connected)
        for _ in 0..<200 where (await connection.attaches.count) < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        await terminal.drainCommands()
        #expect(await connection.attaches.last?.control.effective == .ifFree)

        // Detach then manually reopen while disconnected -> next connected attach sends .take.
        terminal.detach()
        await terminal.drainCommands()
        await connection.sendState(.reconnecting)
        terminal.attach(columns: 48, rows: 34)
        await connection.sendState(.connected)
        for _ in 0..<200 where (await connection.attaches.count) < 3 {
            try await Task.sleep(for: .milliseconds(5))
        }
        await terminal.drainCommands()
        #expect(await connection.attaches.count == 3)
        #expect(await connection.attaches.last?.control.effective == .take)

        await host.stop()
    }

    @Test func relay4409ExitsHostStoreToOfflineUntilDirectoryLaterReportsOnline() async throws {
        let suite = "RunnerRelay4409.\(UUID().uuidString)"
        let domain = "wake4409-\(UUID().uuidString.lowercased())"
        let keychain = KeychainStore(service: suite)
        let keyA = Data(repeating: 1, count: 32)
        let keyB = Data(repeating: 2, count: 32)
        let pairingA = PairedComputer(privateKey: Data(repeating: 9, count: 32), publicKey: keyA, name: "Alpha", pairedAt: Date())
        let pairingB = PairedComputer(privateKey: Data(repeating: 9, count: 32), publicKey: keyB, name: "Beta", pairedAt: Date())
        try keychain.saveDeviceCredential("secret")
        try keychain.saveComputer(pairingA)
        try keychain.saveComputer(pairingB)

        let serverAttempts = LockedCounter()
        let server = try WebSocketLoopbackServer { attempt, conn, key in
            _ = serverAttempts.increment()
            let closeCode: UInt16 = attempt == 0 ? 4409 : 4401
            WebSocketLoopbackServer.sendUpgrade(conn, key: key) {
                var frame = Data([0x88, 0x02])
                var be = closeCode.bigEndian
                frame.append(Data(bytes: &be, count: 2))
                conn.send(content: frame, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
            }
        }

        let idB = HostID(rawValue: pairingB.fingerprint)
        var hostA = AccountComputer(id: pairingA.fingerprint, relayHostID: "1", name: "Alpha", info: .init(platform: "macos", runnerVersion: "0.18.0"), fingerprint: pairingA.fingerprint, online: true)
        var hostB = AccountComputer(id: pairingB.fingerprint, relayHostID: "2", name: "Beta", info: .init(platform: "macos", runnerVersion: "0.18.0"), fingerprint: pairingB.fingerprint, online: true)
        MockDirectory.serve([hostB, hostA], at: domain)

        let connA = SpyConnection()
        let routeB = RelayRoute(url: server.url, host: "2", credential: "secret")
        let clientB = HostClient(route: routeB, requestTimeout: 5, livenessTimeout: 5, pingInterval: 10)
        let conns: [String: any CompanionConnection] = [pairingA.fingerprint: connA, pairingB.fingerprint: clientB]

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let defaults = UserDefaults(suiteName: suite)!
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://\(domain).test")!, session: URLSession(configuration: config)),
            keychain: keychain,
            connectionFactory: { info, _ in conns[info.id]! }
        )
        defer {
            hosts.setActive(false)
            server.stop()
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.deleteComputer(fingerprint: pairingA.fingerprint)
            try? keychain.deleteComputer(fingerprint: pairingB.fingerprint)
        }

        hosts.setActive(true)
        for _ in 0..<300 {
            if let b = hosts.computer(idB),
               b.state == .offline, !b.isRunning { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        // WebSocket 4409 is non-retriable: open HostStore B exits to .offline with runTask cleared, while non-open A never starts.
        #expect(hosts.openSessionsHost == idB)
        #expect(hosts.computer(idB)?.state == .offline)
        #expect(hosts.computer(idB)?.isRunning == false)
        #expect(serverAttempts.current == 1)
        #expect(await connA.starts == 0)

        // When directory reports offline, exited open host B stays idle and non-open A stays stopped.
        hostA.online = false
        hostB.online = false
        MockDirectory.serve([hostB, hostA], at: domain)
        await hosts.refreshComputers()
        try await Task.sleep(for: .milliseconds(50))
        #expect(hosts.computer(idB)?.isRunning == false)
        #expect(serverAttempts.current == 1)
        #expect(await connA.starts == 0)

        // Later when directory reports B online again, Hosts wakes open HostStore B -> HostClient connects with a fresh session.
        hostB.online = true
        MockDirectory.serve([hostB, hostA], at: domain)
        await hosts.refreshComputers()
        for _ in 0..<300 {
            if serverAttempts.current >= 2, hosts.computer(idB)?.isRunning == false { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(serverAttempts.current == 2)
        #expect(hosts.computer(idB)?.state == .signedOut)
        #expect(hosts.computer(idB)?.isRunning == false)
        #expect(await connA.starts == 0)
    }

    @Test func terminalResyncUsesHeldControlWhenViewingVsControlling() async throws {
        let connection = MockConnection(scripted: true)
        let terminal = TerminalSession(id: "s", connection: connection)
        terminal.connectionChanged(.connected)
        terminal.attach(columns: 50, rows: 30)
        await terminal.drainCommands()

        guard case .snapshot(var snapshot) = try CompanionFixtures.host("snapshot_final") else {
            Issue.record("Missing snapshot fixture"); return
        }
        terminal.receive(.snapshot(snapshot), applied: AppliedMessage())
        terminal.receive(.resized(.init(session: "s", seq: snapshot.seq, cols: snapshot.cols, rows: snapshot.rows, controller: .desktop)), applied: AppliedMessage())

        // Sequence jump while desktop holds control triggers resync with .ifFree.
        terminal.receive(.output(.init(session: "s", seq: snapshot.seq + 5, data: .init(Data("x".utf8)))), applied: AppliedMessage())
        await terminal.drainCommands()
        let attaches = await connection.messages.compactMap { if case .attach(let r) = $0 { r } else { nil } }
        #expect(attaches.count == 2)
        #expect(attaches.last?.control.effective == .ifFree)

        // Manual initial snapshot mid-stream resync before receiving resized preserves .take.
        terminal.detach()
        await terminal.drainCommands()
        terminal.attach(columns: 50, rows: 30)
        await terminal.drainCommands()
        snapshot.more = true
        terminal.receive(.snapshot(snapshot), applied: AppliedMessage())
        snapshot.seq += 99
        terminal.receive(.snapshot(snapshot), applied: AppliedMessage())
        await terminal.drainCommands()
        let afterInitialResync = await connection.messages.compactMap { if case .attach(let r) = $0 { r } else { nil } }
        #expect(afterInitialResync.last?.control.effective == .take)
    }

    @Test func networkPathMonitorDebouncesRedundantUpdatesAndProbesMeaningfulChanges() async throws {
        let suite = "RunnerPath.\(UUID().uuidString)"
        let domain = "path-\(UUID().uuidString.lowercased())"
        let keychain = KeychainStore(service: suite)
        let publicKey = Data(repeating: 4, count: 32)
        let pairing = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: publicKey, name: "Mac", pairedAt: Date())
        try keychain.saveDeviceCredential("secret")
        try keychain.saveComputer(pairing)
        MockDirectory.serve([AccountComputer(id: pairing.fingerprint, relayHostID: "1", name: "Mac", info: .init(platform: "macos"), fingerprint: pairing.fingerprint, online: true)], at: domain)

        let conn = SpyConnection()
        let pathDriver = PathStreamDriver()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let defaults = UserDefaults(suiteName: suite)!
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://\(domain).test")!, session: URLSession(configuration: config)),
            keychain: keychain,
            connectionFactory: { _, _ in conn },
            pathUpdates: { pathDriver.makeStream() }
        )
        defer {
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.deleteComputer(fingerprint: pairing.fingerprint)
        }

        hosts.setActive(true)
        for _ in 0..<200 where hosts.computers.first?.state != .connected || !(pathDriver.isActive) {
            try await Task.sleep(for: .milliseconds(5))
        }

        // Initial baseline + redundant identical update trigger 0 probes.
        pathDriver.yield(.init(available: true, interfaces: [.wifi]))
        try await Task.sleep(for: .milliseconds(25))
        pathDriver.yield(.init(available: true, interfaces: [.wifi]))
        try await Task.sleep(for: .milliseconds(25))
        #expect(await conn.probes == 0)

        // Switching interface wifi -> cellular triggers 1 immediate probe.
        pathDriver.yield(.init(available: true, interfaces: [.cellular]))
        for _ in 0..<200 where (await conn.probes) < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await conn.probes == 1)

        // Identical cellular repeat triggers 0 additional probes.
        pathDriver.yield(.init(available: true, interfaces: [.cellular]))
        try await Task.sleep(for: .milliseconds(25))
        #expect(await conn.probes == 1)

        // Losing availability and regaining wifi each trigger 1 probe.
        pathDriver.yield(.init(available: false, interfaces: []))
        for _ in 0..<200 where (await conn.probes) < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        pathDriver.yield(.init(available: true, interfaces: [.wifi]))
        for _ in 0..<200 where (await conn.probes) < 3 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await conn.probes == 3)

        // Deactivating cancels the monitor stream and ignores subsequent path events.
        await hosts.suspend()
        for _ in 0..<200 where pathDriver.isActive {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!pathDriver.isActive)
    }

    @Test func sceneLifecycleClosesCleanlyOnBackgroundWithoutFlappingOnInactiveInterruptions() async throws {
        let suite = "RunnerScene.\(UUID().uuidString)"
        let domain = "scene-\(UUID().uuidString.lowercased())"
        let keychain = KeychainStore(service: suite)
        let publicKey = Data(repeating: 5, count: 32)
        let pairing = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: publicKey, name: "Mac", pairedAt: Date())
        try keychain.saveDeviceCredential("secret")
        try keychain.saveComputer(pairing)
        MockDirectory.serve([AccountComputer(id: pairing.fingerprint, relayHostID: "1", name: "Mac", info: .init(platform: "macos"), fingerprint: pairing.fingerprint, online: true)], at: domain)

        let conn = SpyConnection()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let defaults = UserDefaults(suiteName: suite)!
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://\(domain).test")!, session: URLSession(configuration: config)),
            keychain: keychain,
            connectionFactory: { _, _ in conn }
        )
        defer {
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.deleteComputer(fingerprint: pairing.fingerprint)
        }

        let grace = BackgroundGrace()
        defer { grace.end() }
        var lifecycle = SceneLifecycle()

        lifecycle.handleChange(from: .inactive, to: .active, store: hosts, grace: grace)
        for _ in 0..<200 where hosts.computers.first?.state != .connected {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await conn.probes == 0)
        #expect(await conn.starts == 1)

        // Attach a live terminal to verify background clean close never sends ClientMessage::Detach.
        let host = try #require(hosts.computers.first)
        let terminal = host.terminal("s1")
        terminal.attach(columns: 52, rows: 36)
        await terminal.drainCommands()
        #expect(terminal.isAttached)

        // Control Center / OS sheet transition (.active -> .inactive -> .active): idempotent, no restart or probe.
        lifecycle.handleChange(from: .active, to: .inactive, store: hosts, grace: grace)
        lifecycle.handleChange(from: .inactive, to: .active, store: hosts, grace: grace)
        try await Task.sleep(for: .milliseconds(30))
        #expect(await conn.starts == 1)
        #expect(await conn.stops == 0)
        #expect(await conn.probes == 0)
        #expect(hosts.active && host.state == .connected && terminal.isAttached)

        // Going to .background suspends immediately via clean close without Detach, then releases the background task.
        lifecycle.handleChange(from: .active, to: .inactive, store: hosts, grace: grace)
        lifecycle.handleChange(from: .inactive, to: .background, store: hosts, grace: grace)
        #expect(!hosts.active)
        #expect(!host.isRunning && host.state == .disconnected)
        for _ in 0..<200 where (await conn.stops) < 1 || grace.isActive {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await conn.stops == 1)
        #expect(!grace.isActive)
        let stopRecord = try #require(await conn.stopCalls.last)
        #expect(stopRecord.cleanClose)
        #expect(stopRecord.detaching.isEmpty, "Background clean close must not send ClientMessage::Detach")

        // Returning (.background -> .inactive -> .active) reconnects cleanly.
        lifecycle.handleChange(from: .background, to: .inactive, store: hosts, grace: grace)
        lifecycle.handleChange(from: .inactive, to: .active, store: hosts, grace: grace)
        for _ in 0..<200 where (await conn.starts) < 2 || host.state != .connected {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.active)
        #expect(await conn.starts == 2)
        #expect(await conn.stops == 1)
        #expect(host.state == .connected)
    }

    @Test func rapidBackgroundToActiveReturnDoesNotRaceInFlightCleanCloseOrLeaveHostDisconnected() async throws {
        let suite = "RunnerRapidReturn.\(UUID().uuidString)"
        let domain = "rapid-\(UUID().uuidString.lowercased())"
        let keychain = KeychainStore(service: suite)
        let publicKey = Data(repeating: 6, count: 32)
        let pairing = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: publicKey, name: "Mac", pairedAt: Date())
        try keychain.saveDeviceCredential("secret")
        try keychain.saveComputer(pairing)
        MockDirectory.serve([AccountComputer(id: pairing.fingerprint, relayHostID: "1", name: "Mac", info: .init(platform: "macos"), fingerprint: pairing.fingerprint, online: true)], at: domain)

        let conn = SpyConnection()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let defaults = UserDefaults(suiteName: suite)!
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://\(domain).test")!, session: URLSession(configuration: config)),
            keychain: keychain,
            connectionFactory: { _, _ in conn }
        )
        defer {
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.deleteComputer(fingerprint: pairing.fingerprint)
        }

        let grace = BackgroundGrace(teardownBudget: .milliseconds(80))
        defer { grace.end() }
        var lifecycle = SceneLifecycle()

        lifecycle.handleChange(from: .inactive, to: .active, store: hosts, grace: grace)
        for _ in 0..<200 where hosts.computers.first?.state != .connected {
            try await Task.sleep(for: .milliseconds(5))
        }
        let host = try #require(hosts.computers.first)

        // Hold clean-close teardown in flight, then immediately return .background -> .inactive -> .active.
        let gate1 = AsyncGate()
        await conn.holdNextStop(until: gate1)
        lifecycle.handleChange(from: .active, to: .inactive, store: hosts, grace: grace)
        lifecycle.handleChange(from: .inactive, to: .background, store: hosts, grace: grace)
        for _ in 0..<200 where (await conn.stops) < 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!hosts.active && grace.isActive)

        lifecycle.handleChange(from: .background, to: .inactive, store: hosts, grace: grace)
        lifecycle.handleChange(from: .inactive, to: .active, store: hosts, grace: grace)
        #expect(hosts.active && !grace.isActive)
        try await Task.sleep(for: .milliseconds(30))
        #expect(await conn.starts == 1, "Reconnect waits for in-flight clean close before opening replacement connection")

        await gate1.release()
        for _ in 0..<200 where (await conn.starts) < 2 || host.state != .connected {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.active && host.state == .connected)
        #expect(await conn.starts == 2)
        #expect(await conn.stops == 1)

        // Second cycle: teardown exceeds BackgroundGrace budget, grace ends cleanly without sticking host offline on return.
        let gate2 = AsyncGate()
        await conn.holdNextStop(until: gate2)
        lifecycle.handleChange(from: .active, to: .background, store: hosts, grace: grace)
        for _ in 0..<200 where (await conn.stops) < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        for _ in 0..<200 where grace.isActive {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!grace.isActive, "Short teardown budget releases background task even when close stalls")

        lifecycle.handleChange(from: .background, to: .active, store: hosts, grace: grace)
        await gate2.release()
        for _ in 0..<200 where (await conn.starts) < 3 || host.state != .connected {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.active && host.state == .connected)
        #expect(await conn.starts == 3)
        #expect(await conn.stops == 2)
    }

    @Test func cancellingDirectProbeClosesSocketDuringHandshake() async throws {
        let accepted = AsyncGate()
        let closed = AsyncGate()
        let server = try WebSocketLoopbackServer { _, conn, key in
            WebSocketLoopbackServer.sendUpgrade(conn, key: key, subprotocol: false) {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                    guard data != nil else { return }
                    Task { await accepted.release() }
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, complete, error in
                        if complete || error != nil { Task { await closed.release() } }
                    }
                }
            }
        }
        defer { server.stop() }
        let endpoint = DirectEndpoint(address: "127.0.0.1", port: try #require(UInt16(exactly: server.url.port ?? 0)))
        let pairing = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: MockData.macKey, name: "Mac", pairedAt: Date())
        let task = Task { await DirectRoute.probeReachability(endpoint: endpoint, pairing: pairing) }
        #expect(await accepted.wait(timeout: .seconds(1)))
        task.cancel()
        #expect(await closed.wait(timeout: .seconds(1)))
        _ = await task.value
    }

    @Test func relayRouteReusesSessionHonors429RetryAfterAndPreservesEarlyCloseCodes() async throws {
        // 1) HTTP 429 on first upgrade returns .reconnecting with Retry-After, then attempt #2 reuses the same URLSession.
        let attempts = LockedCounter()
        let server = try WebSocketLoopbackServer { attempt, conn, key in
            attempts.increment()
            if attempt == 0 {
                let response = "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 4\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(response.utf8), completion: .contentProcessed { _ in conn.cancel() })
            } else {
                WebSocketLoopbackServer.sendUpgrade(conn, key: key)
            }
        }
        defer { server.stop() }

        let route = RelayRoute(url: server.url, host: "host-1", credential: "tok")
        do {
            try await route.open()
            Issue.record("Expected HTTP 429 RouteFailure")
        } catch let failure as RouteFailure {
            #expect(failure.state == .reconnecting)
            #expect(failure.retryAfter == 4)
        }
        #expect(await route.sessionGeneration == 1)
        await route.close()
        #expect(await route.hasActiveSession)

        try await route.open()
        #expect(await route.sessionGeneration == 1, "Reconnect attempt reuses the single URLSession")
        await route.shutdown()
        #expect(!(await route.hasActiveSession))

        // 2) Early server WebSocket close codes right after upgrade (4409, 4401, 4404, 4429) must be preserved
        // even when concurrent send() fails.
        for (code, expectedState) in [(4409, ConnectionState.offline), (4401, .signedOut), (4404, .notFound), (4426, .unsupportedVersion), (4429, .tooManyChannels)] {
            let closeServer = try WebSocketLoopbackServer { _, conn, key in
                WebSocketLoopbackServer.sendUpgrade(conn, key: key) {
                    var frame = Data([0x88, 0x02])
                    var be = UInt16(code).bigEndian
                    frame.append(Data(bytes: &be, count: 2))
                    conn.send(content: frame, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
                }
            }
            defer { closeServer.stop() }

            let closeRoute = RelayRoute(url: closeServer.url, host: "host-1", credential: "tok")
            do {
                try await closeRoute.open()
                // Race send() against the immediate close frame so delegate close code must be preserved.
                for _ in 0..<4 {
                    try await closeRoute.send(Data(repeating: 0xab, count: 64))
                    try await Task.sleep(for: .milliseconds(5))
                }
                _ = try await closeRoute.receive()
                Issue.record("Expected close code \(code) RouteFailure")
            } catch let failure as RouteFailure {
                #expect(failure.state == expectedState, "Close code \(code) got \(failure.state) instead of \(expectedState)")
            }
            await closeRoute.shutdown()
        }
    }
}

private actor SpyConnection: CompanionConnection {
    struct StopCall: Equatable, Sendable {
        let detaching: [String]
        let cleanClose: Bool
    }

    var starts = 0
    var stops = 0
    var probes = 0
    var stopCalls: [StopCall] = []
    private var stopGate: AsyncGate?
    private let terminalFailure: ConnectionState?
    private var lifetime: CheckedContinuation<Void, Never>?

    init(terminalFailure: ConnectionState? = nil) {
        self.terminalFailure = terminalFailure
    }

    func holdNextStop(until gate: AsyncGate) {
        stopGate = gate
    }

    func run(secret: PairingSecret?, pairing: PairedComputer?, name: String, fingerprint: String, deliver: @escaping @Sendable (HostEvent) async -> Void) async {
        starts += 1
        if let terminalFailure {
            await deliver(.state(terminalFailure))
            return
        }
        await deliver(.state(.connected))
        await withCheckedContinuation { lifetime = $0 }
    }

    func request(_ make: @Sendable (UInt64) -> Companion.ClientMessage) async throws -> JSONValue {
        if case .overview = make(1), case .result(let result) = try CompanionFixtures.host("result_overview") {
            return result.result
        }
        return .object([:])
    }

    func probe() async {
        probes += 1
    }

    func stop(detaching: [String]) async {
        await stop(detaching: detaching, cleanClose: false)
    }

    func stop(detaching: [String], cleanClose: Bool) async {
        stops += 1
        stopCalls.append(StopCall(detaching: detaching, cleanClose: cleanClose))
        if let gate = stopGate {
            stopGate = nil
            _ = await gate.wait(timeout: .seconds(5))
        }
        lifetime?.resume()
        lifetime = nil
    }
}

final class PathStreamDriver: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<NetworkPathSnapshot>.Continuation?
    private(set) var isActive = false

    func makeStream() -> AsyncStream<NetworkPathSnapshot> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            lock.withLock {
                self.continuation = continuation
                self.isActive = true
            }
            continuation.onTermination = { [weak self] _ in
                self?.lock.withLock {
                    self?.continuation = nil
                    self?.isActive = false
                }
            }
        }
    }

    func yield(_ snapshot: NetworkPathSnapshot) {
        lock.withLock { continuation }?.yield(snapshot)
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var current: Int { lock.withLock { value } }
    @discardableResult func increment() -> Int {
        lock.withLock {
            let current = value
            value += 1
            return current
        }
    }
}

private actor OverviewGateConnection: CompanionConnection {
    private var overview: Companion.Overview
    private var deliver: (@Sendable (HostEvent) async -> Void)?
    private var lifetime: CheckedContinuation<Void, Never>?
    private var nextID: UInt64 = 1
    private var holdOverview = false
    private var heldOverviews: [CheckedContinuation<JSONValue, Error>] = []
    private(set) var overviewAttempts = 0
    private(set) var attaches: [Companion.AttachRequest] = []

    var heldOverviewCount: Int { heldOverviews.count }

    init(overview: Companion.Overview) {
        self.overview = overview
    }

    func setHoldOverview(_ hold: Bool) {
        holdOverview = hold
    }

    func releaseHeldOverviews(throwing error: Error? = nil) throws {
        let waiters = heldOverviews
        heldOverviews.removeAll()
        if let error {
            for waiter in waiters { waiter.resume(throwing: error) }
        } else {
            let encoded = try encodeOverview()
            for waiter in waiters { waiter.resume(returning: encoded) }
        }
    }

    func run(secret: PairingSecret?, pairing: PairedComputer?, name: String, fingerprint: String, deliver: @escaping @Sendable (HostEvent) async -> Void) async {
        self.deliver = deliver
        await deliver(.state(.connected))
        await withCheckedContinuation { lifetime = $0 }
    }

    func sendState(_ state: ConnectionState) async {
        if state != .connected {
            let waiters = heldOverviews
            heldOverviews.removeAll()
            for waiter in waiters { waiter.resume(throwing: RouteFailure(state: state)) }
        }
        await deliver?(.state(state))
    }

    func sendStatus(_ session: String, _ status: Companion.Status) async {
        overview.sessions[session]?.status = WireValue(status)
        await deliver?(.message(.status(.init(session: session, status: WireValue(status), reason: nil, unread: false)), AppliedMessage()))
    }

    func request(_ make: @Sendable (UInt64) -> Companion.ClientMessage) async throws -> JSONValue {
        let id = nextID; nextID += 1
        let message = make(id)
        if case .attach(let attach) = message { attaches.append(attach) }
        if case .overview = message {
            overviewAttempts += 1
            if holdOverview {
                return try await withCheckedThrowingContinuation { heldOverviews.append($0) }
            }
            return try encodeOverview()
        }
        return .null
    }

    func submit(_ make: @Sendable (UInt64) -> Companion.ClientMessage) async -> Task<JSONValue, Error> {
        let id = nextID; nextID += 1
        let message = make(id)
        if case .attach(let attach) = message { attaches.append(attach) }
        return Task {
            if case .overview = message {
                return try await self.request { _ in message }
            }
            return .null
        }
    }

    func stop(detaching: [String]) async {
        let waiters = heldOverviews
        heldOverviews.removeAll()
        for waiter in waiters { waiter.resume(throwing: RouteFailure(state: .disconnected)) }
        lifetime?.resume()
        lifetime = nil
    }

    private func encodeOverview() throws -> JSONValue {
        let data = try JSONEncoder().encode(overview)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }
}

private final class WebSocketLoopbackServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "RelayLoopbackServer")
    private let lock = NSLock()
    private var attempt = 0
    private var connections: [NWConnection] = []
    private(set) var url = URL(string: "ws://127.0.0.1:0/relay/client")!

    init(handler: @escaping @Sendable (Int, NWConnection, String) -> Void) throws {
        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
            else if case .failed = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] conn in
            guard let self else { conn.cancel(); return }
            let currentAttempt = self.lock.withLock { () -> Int in
                let current = self.attempt
                self.attempt += 1
                self.connections.append(conn)
                return current
            }
            conn.start(queue: self.queue)
            Self.readHeaders(conn, buffer: Data()) { key in
                handler(currentAttempt, conn, key)
            }
        }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        let port = listener.port?.rawValue ?? 0
        self.url = URL(string: "ws://127.0.0.1:\(port)/relay/client")!
    }

    func stop() {
        listener.cancel()
        let active = lock.withLock { () -> [NWConnection] in
            let list = connections
            connections.removeAll()
            return list
        }
        for conn in active { conn.cancel() }
    }

    static func sendUpgrade(_ conn: NWConnection, key: String, subprotocol: Bool = true, then: (@Sendable () -> Void)? = nil) {
        let magic = key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let accept = Data(Insecure.SHA1.hash(data: Data(magic.utf8))).base64EncodedString()
        let protocolHeader = subprotocol ? "Sec-WebSocket-Protocol: runner-client.v1\r\n" : ""
        let response = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\(protocolHeader)\r\n"
        conn.send(content: Data(response.utf8), completion: .contentProcessed { _ in
            then?()
        })
    }

    private static func readHeaders(_ conn: NWConnection, buffer: Data, completion: @escaping @Sendable (String) -> Void) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, isComplete, _ in
            var next = buffer
            if let data { next.append(data) }
            if let text = String(data: next, encoding: .utf8), let end = text.range(of: "\r\n\r\n") {
                let headerBlock = String(text[..<end.lowerBound])
                var key = ""
                for line in headerBlock.split(separator: "\r\n") {
                    let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    if parts.count == 2 && parts[0].lowercased() == "sec-websocket-key" {
                        key = parts[1]
                    }
                }
                completion(key)
                return
            }
            if isComplete || next.count > 65_536 {
                completion("")
                return
            }
            readHeaders(conn, buffer: next, completion: completion)
        }
    }
}
