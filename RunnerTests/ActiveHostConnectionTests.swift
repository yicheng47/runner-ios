import Foundation
import Network
import Testing
@testable import Runner

@MainActor
struct ActiveHostConnectionTests {
    private let mac = MockData.mac
    private let pc = MockData.pc
    private let mini = MockData.mini
    private let studio = MockData.studio

    @Test func launchAndDirectoryPollsConnectOnlyTheOpenComputer() async throws {
        let suite = "ActiveHostLaunch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let account = try await MockAccount.sample(defaults: defaults)
        defer { account.finish() }
        let store = account.hosts

        #expect(store.openSessionsHost == mac)
        #expect(store.computer(mac)?.isRunning == true && store.computer(mac)?.state == .connected && store.computer(mac)?.overview != nil)
        #expect(store.computer(pc)?.isRunning == false && store.computer(pc)?.state == .disconnected && store.computer(pc)?.overview == nil)
        #expect(store.computer(mini)?.isRunning == false && store.computer(mini)?.state == .disconnected && store.computer(mini)?.overview == nil)
        #expect(store.computer(studio)?.isRunning == false && store.computer(studio)?.state == .disconnected && store.computer(studio)?.overview == nil)

        // Repeated directory polls and viewing another computer's detail route never connect it.
        store.path = [.settings, .settingsPage(.computers), .host(pc)]
        await store.refreshComputers()
        await store.refreshComputers()
        #expect(store.computers.filter(\.isRunning).count == 1)
        #expect(store.computer(pc)?.isRunning == false && store.computer(pc)?.overview == nil)
        #expect(await account.connection(pc).messages.isEmpty)

        // Remembering a different computer connects only that remembered computer on launch.
        let pcSuite = "ActiveHostRemembered.\(UUID().uuidString)"
        let pcDefaults = UserDefaults(suiteName: pcSuite)!
        defer { pcDefaults.removePersistentDomain(forName: pcSuite) }
        pcDefaults.set(pc.rawValue, forKey: "sessionsComputer.v1")
        let remembered = try await MockAccount.sample(defaults: pcDefaults)
        defer { remembered.finish() }
        #expect(remembered.hosts.openSessionsHost == pc)
        #expect(remembered.hosts.computer(pc)?.isRunning == true && remembered.hosts.computer(pc)?.overview != nil)
        #expect(remembered.hosts.computer(mac)?.isRunning == false && remembered.hosts.computer(mac)?.overview == nil)
    }

    @Test func switchingStopsOldComputerReleasesCachedStateDetachesTerminalsAndReconnectsFresh() async throws {
        let suite = "ActiveHostSwitch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let account = try await MockAccount.sample(defaults: defaults)
        defer { account.finish() }
        let store = account.hosts
        let macHost = try #require(store.computer(mac))
        let pcHost = try #require(store.computer(pc))

        // Populate every category of cached state on Mac: overview, feeds/feedBefore/projection, catalog/projectPaths,
        // starting transitions, locallyRead, and an attached terminal.
        for _ in 0..<200 where macHost.catalog == nil || macHost.projectPaths.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        await macHost.loadFeed("562")
        let projection = macHost.feedProjection(for: "562")
        #expect(!projection.events.isEmpty)
        // Hold markViewed so locallyRead stays populated until the computer switch releases cached state.
        await account.connection(mac).hold("markViewed")
        macHost.markRead("release")
        #expect(!macHost.isUnread("release"))
        macHost.beginStartingTransition(for: "shell", overlay: .terminal)
        #expect(macHost.startingTransitions["shell"] != nil)

        let terminal = macHost.terminal("shell")
        terminal.attach(columns: 52, rows: 36)
        for _ in 0..<200 where !terminal.canInput {
            terminal.appliedOutput(through: terminal.outputStart + terminal.output.count)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(terminal.isAttached)

        // Switch Mac -> PC: Mac stops immediately, detaches its terminal, releases cached state, and PC connects.
        store.selectSessionsHost(pc)
        #expect(store.openSessionsHost == pc)
        #expect(!macHost.isRunning && macHost.state == .disconnected)
        #expect(macHost.overview == nil)
        #expect(macHost.feeds.isEmpty && macHost.feedBefore.isEmpty)
        #expect(projection.events.isEmpty && !projection.hasEarlier)
        #expect(macHost.catalog == nil && macHost.projectPaths.isEmpty)
        #expect(macHost.startingTransitions.isEmpty)
        #expect(!macHost.hasCachedState)
        #expect(!terminal.isAttached && !terminal.canInput)
        #expect(pcHost.isRunning && store.isLoadingSessions)

        for _ in 0..<200 where pcHost.state != .connected || pcHost.overview == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!store.isLoadingSessions)
        #expect(store.sessions.allSatisfy { $0.id.host == pc })

        // Update Mac's remote overview while disconnected so returning to Mac proves a fresh load with no stale rows.
        await account.connection(mac).update { overview in
            overview.sessions["fresh-after-switch"] = MockData.session("Fresh after switch")
            overview.tabs.append(MockData.tab("fresh-after-switch", project: "runner", name: ""))
        }

        // Switch PC -> Mac: PC releases state, Mac starts from overview == nil ("Connecting…"), then loads fresh rows.
        store.selectSessionsHost(mac)
        #expect(!pcHost.isRunning && pcHost.overview == nil && pcHost.catalog == nil)
        #expect(macHost.overview == nil && store.isLoadingSessions && store.computerPillStatus(mac).text == "Connecting…")

        for _ in 0..<200 where macHost.state != .connected || macHost.overview == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(macHost.overview?.sessions["fresh-after-switch"] != nil)
        #expect(macHost.isUnread("release"), "locallyRead was released on switch")
        #expect(store.computers.filter(\.isRunning).count == 1)
    }

    @Test func rapidSwitchBackWaitsForPreviousStopBeforeRestarting() async throws {
        let suite = "ActiveHostRapidSwitch.\(UUID().uuidString)"
        let domain = "rapid-\(UUID().uuidString.lowercased())"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let keyA = Data(repeating: 1, count: 32)
        let keyB = Data(repeating: 2, count: 32)
        let pairingA = PairedComputer(privateKey: Data(repeating: 9, count: 32), publicKey: keyA, name: "Alpha", pairedAt: Date())
        let pairingB = PairedComputer(privateKey: Data(repeating: 9, count: 32), publicKey: keyB, name: "Beta", pairedAt: Date())
        try keychain.saveDeviceCredential("secret")
        try keychain.saveComputer(pairingA)
        try keychain.saveComputer(pairingB)

        let idA = HostID(rawValue: pairingA.fingerprint)
        let idB = HostID(rawValue: pairingB.fingerprint)
        MockDirectory.serve([
            AccountComputer(id: pairingA.fingerprint, relayHostID: "1", name: "Alpha", info: .init(platform: "macos"), fingerprint: pairingA.fingerprint, online: true),
            AccountComputer(id: pairingB.fingerprint, relayHostID: "2", name: "Beta", info: .init(platform: "macos"), fingerprint: pairingB.fingerprint, online: true),
        ], at: domain)

        let connA = GatedStopConnection()
        let connB = GatedStopConnection()
        let conns = [pairingA.fingerprint: connA, pairingB.fingerprint: connB]
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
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
            try? keychain.deleteComputer(fingerprint: pairingA.fingerprint)
            try? keychain.deleteComputer(fingerprint: pairingB.fingerprint)
        }

        hosts.setActive(true)
        for _ in 0..<200 where hosts.computer(idA)?.state != .connected || hosts.computer(idA)?.overview == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await connA.starts == 1)
        #expect(await connB.starts == 0)

        // 1. Hold A's stop, switch A -> B: A clears cache immediately, B shows Connecting…, and B's transport waits until A finishes closing.
        await connA.setHoldStop(true)
        hosts.selectSessionsHost(idB)
        for _ in 0..<200 where !(await connA.isStopping) { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(25))
        #expect(hosts.computer(idA)?.overview == nil && hosts.computer(idA)?.state == .disconnected)
        #expect(hosts.computer(idB)?.state == .connecting && hosts.isLoadingSessions)
        #expect(await connB.starts == 0, "B must not open a relay while A is still closing")

        // 2. Bypassed selection on A -> B -> A while A's stop is still held: B never connects, and A waits for its own stop before restarting.
        hosts.selectSessionsHost(idA)
        try await Task.sleep(for: .milliseconds(25))
        #expect(await connA.starts == 1)
        #expect(await connB.starts == 0)
        #expect(await connB.stops == 0)
        #expect(hosts.computer(idA)?.state == .connecting && hosts.isLoadingSessions)

        await connA.releaseStop()
        for _ in 0..<200 where hosts.computer(idA)?.state != .connected { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await connA.starts == 2)
        #expect(await connA.stops == 1)
        #expect(!(await connA.overlapped))
        #expect(await connB.starts == 0, "bypassed B must never open a connection")
        #expect(await connB.stops == 0)
        #expect(hosts.computer(idB)?.isRunning == false)

        // 3. Normal A -> B with A's stop held: B stays at 0 starts until A finishes closing, then B connects.
        await connA.setHoldStop(true)
        hosts.selectSessionsHost(idB)
        for _ in 0..<200 where !(await connA.isStopping) { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(25))
        #expect(await connB.starts == 0)
        await connA.releaseStop()
        for _ in 0..<200 where hosts.computer(idB)?.state != .connected { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await connA.stops == 2)
        #expect(await connB.starts == 1)
        #expect(!(await connA.overlapped))
        #expect(!(await connB.overlapped))
    }

    @Test func switchingPassesAttachedTerminalIDsToConnectionStop() async throws {
        let suite = "ActiveHostDetach.\(UUID().uuidString)"
        let domain = "detach113-\(UUID().uuidString.lowercased())"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let keyA = Data(repeating: 1, count: 32)
        let keyB = Data(repeating: 2, count: 32)
        let pairingA = PairedComputer(privateKey: Data(repeating: 9, count: 32), publicKey: keyA, name: "Alpha", pairedAt: Date())
        let pairingB = PairedComputer(privateKey: Data(repeating: 9, count: 32), publicKey: keyB, name: "Beta", pairedAt: Date())
        try keychain.saveDeviceCredential("secret")
        try keychain.saveComputer(pairingA)
        try keychain.saveComputer(pairingB)

        let idA = HostID(rawValue: pairingA.fingerprint)
        let idB = HostID(rawValue: pairingB.fingerprint)
        MockDirectory.serve([
            AccountComputer(id: pairingA.fingerprint, relayHostID: "1", name: "Alpha", info: .init(platform: "macos"), fingerprint: pairingA.fingerprint, online: true),
            AccountComputer(id: pairingB.fingerprint, relayHostID: "2", name: "Beta", info: .init(platform: "macos"), fingerprint: pairingB.fingerprint, online: true),
        ], at: domain)

        let connA = GatedStopConnection()
        let connB = GatedStopConnection()
        let conns = [pairingA.fingerprint: connA, pairingB.fingerprint: connB]
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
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
            try? keychain.deleteComputer(fingerprint: pairingA.fingerprint)
            try? keychain.deleteComputer(fingerprint: pairingB.fingerprint)
        }

        hosts.setActive(true)
        for _ in 0..<200 where hosts.computer(idA)?.state != .connected { try await Task.sleep(for: .milliseconds(5)) }
        let hostA = try #require(hosts.computer(idA))
        let terminal = hostA.terminal("s1")
        terminal.attach(columns: 52, rows: 36)
        await terminal.drainCommands()
        #expect(terminal.isAttached)

        hosts.selectSessionsHost(idB)
        for _ in 0..<200 where await connA.stops < 1 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await connA.lastDetached == ["s1"])
        #expect(!terminal.isAttached)
    }

    @Test func fallbackStartsNextOnlinePairedComputerOnForgetDirectoryRemovalAndFingerprintChange() async throws {
        let suite = "ActiveHostFallback.\(UUID().uuidString)"
        let domain = "fallback-\(UUID().uuidString.lowercased())"
        let defaults = UserDefaults(suiteName: suite)!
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
        let infoA = AccountComputer(id: pairingA.fingerprint, relayHostID: "1", name: "Alpha", info: .init(platform: "macos"), fingerprint: pairingA.fingerprint, online: true)
        let infoB = AccountComputer(id: pairingB.fingerprint, relayHostID: "2", name: "Beta", info: .init(platform: "macos"), fingerprint: pairingB.fingerprint, online: true)
        let infoC = AccountComputer(id: pairingC.fingerprint, relayHostID: "3", name: "Gamma", info: .init(platform: "macos"), fingerprint: pairingC.fingerprint, online: true)
        MockDirectory.serve([infoA, infoB, infoC], at: domain)

        let connA = GatedStopConnection()
        let connB = GatedStopConnection()
        let connC = GatedStopConnection()
        let conns = [pairingA.fingerprint: connA, pairingB.fingerprint: connB, pairingC.fingerprint: connC]
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://\(domain).test")!, session: URLSession(configuration: config)),
            keychain: keychain,
            connectionFactory: { info, _ in conns[info.id] ?? GatedStopConnection() }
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
        for _ in 0..<200 where hosts.computer(idA)?.state != .connected { try await Task.sleep(for: .milliseconds(5)) }
        #expect(hosts.openSessionsHost == idA)
        #expect(await connA.starts == 1)
        #expect(await connB.starts == 0)
        #expect(await connC.starts == 0)

        // 1. Forgetting open A stops A and starts fallback B.
        await hosts.forgetHost(idA)
        for _ in 0..<200 where hosts.computer(idB)?.state != .connected { try await Task.sleep(for: .milliseconds(5)) }
        #expect(hosts.openSessionsHost == idB)
        #expect(await connA.stops == 1)
        #expect(hosts.computer(idA)?.isRunning == false)
        #expect(await connB.starts == 1)
        #expect(await connC.starts == 0)

        // 2. Removing open B from the directory with B's stop held: selecting fallback C during the await
        // must wait until B finishes closing before opening C's transport.
        await connB.setHoldStop(true)
        MockDirectory.serve([infoA, infoC], at: domain)
        let removalRefresh = Task { await hosts.refreshComputers() }
        for _ in 0..<200 where !(await connB.isStopping) { try await Task.sleep(for: .milliseconds(5)) }
        hosts.selectSessionsHost(idC)
        try await Task.sleep(for: .milliseconds(25))
        #expect(hosts.openSessionsHost == idC)
        #expect(hosts.computer(idC)?.state == .connecting && hosts.isLoadingSessions)
        #expect(await connC.starts == 0, "fallback C must wait for removed B's stop before connecting")
        await connB.releaseStop()
        await removalRefresh.value
        for _ in 0..<200 where hosts.computer(idC)?.state != .connected { try await Task.sleep(for: .milliseconds(5)) }
        #expect(hosts.openSessionsHost == idC)
        #expect(await connB.stops == 1)
        #expect(await connC.starts == 1)
        #expect(!(await connB.overlapped))
        #expect(!(await connC.overlapped))

        // 3. Rotating open C's fingerprint stops C, cleans up its orphaned Keychain item, and clears openSessionsHost when no other paired online host exists.
        var rotatedC = infoC
        let rotatedFingerprintC = ComputerFingerprint.format(Data(repeating: 8, count: 32))
        rotatedC.id = rotatedFingerprintC
        rotatedC.fingerprint = rotatedFingerprintC
        MockDirectory.serve([infoA, rotatedC], at: domain)
        await hosts.refreshComputers()
        #expect(await connC.stops == 1)
        #expect(try keychain.computer(fingerprint: pairingC.fingerprint) == nil)
        #expect(hosts.openSessionsHost == nil)
        #expect(hosts.computers.allSatisfy { !$0.isRunning })
    }

    @Test func pathChangeAndProbeOnlyTargetOpenComputerAndWakeHintHolds() async throws {
        let suite = "ActiveHostPath.\(UUID().uuidString)"
        let domain = "path113-\(UUID().uuidString.lowercased())"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let keyA = Data(repeating: 1, count: 32)
        let keyB = Data(repeating: 2, count: 32)
        let pairingA = PairedComputer(privateKey: Data(repeating: 9, count: 32), publicKey: keyA, name: "Alpha", pairedAt: Date())
        let pairingB = PairedComputer(privateKey: Data(repeating: 9, count: 32), publicKey: keyB, name: "Beta", pairedAt: Date())
        try keychain.saveDeviceCredential("secret")
        try keychain.saveComputer(pairingA)
        try keychain.saveComputer(pairingB)

        let idA = HostID(rawValue: pairingA.fingerprint)
        let idB = HostID(rawValue: pairingB.fingerprint)
        var infoA = AccountComputer(id: pairingA.fingerprint, relayHostID: "1", name: "Alpha", info: .init(platform: "macos"), fingerprint: pairingA.fingerprint, online: true)
        let infoB = AccountComputer(id: pairingB.fingerprint, relayHostID: "2", name: "Beta", info: .init(platform: "macos"), fingerprint: pairingB.fingerprint, online: true)
        MockDirectory.serve([infoA, infoB], at: domain)

        let connA = GatedStopConnection()
        let connB = GatedStopConnection()
        let conns = [pairingA.fingerprint: connA, pairingB.fingerprint: connB]
        let pathDriver = TestPathDriver()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://\(domain).test")!, session: URLSession(configuration: config)),
            keychain: keychain,
            connectionFactory: { info, _ in conns[info.id]! },
            pathUpdates: { pathDriver.makeStream() }
        )
        defer {
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.deleteComputer(fingerprint: pairingA.fingerprint)
            try? keychain.deleteComputer(fingerprint: pairingB.fingerprint)
        }

        hosts.setActive(true)
        for _ in 0..<200 where hosts.computer(idA)?.state != .connected || !pathDriver.isActive {
            try await Task.sleep(for: .milliseconds(5))
        }

        // Baseline path + interface change: probes only A and never starts or probes B.
        pathDriver.yield(.init(available: true, interfaces: [.wifi]))
        try await Task.sleep(for: .milliseconds(20))
        pathDriver.yield(.init(available: true, interfaces: [.cellular]))
        for _ in 0..<200 where await connA.probes < 1 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await connA.probes == 1)
        #expect(await connB.starts == 0)
        #expect(await connB.probes == 0)

        // Poll reporting running open computer A offline leaves A running (spec 56 wake hint) and keeps B stopped.
        infoA.online = false
        MockDirectory.serve([infoA, infoB], at: domain)
        await hosts.refreshComputers()
        #expect(hosts.computer(idA)?.isRunning == true && hosts.computer(idA)?.state == .connected)
        #expect(await connA.stops == 0)
        #expect(hosts.computer(idB)?.isRunning == false)
        #expect(await connB.starts == 0)
    }

    @Test func pairingSecondComputerStopsItAfterwardWhilePairingFirstKeepsItOpen() async throws {
        let suite = "ActiveHostPairing.\(UUID().uuidString)"
        let domain = "pair113-\(UUID().uuidString.lowercased())"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let keyA = Data(repeating: 1, count: 32)
        let keyB = Data(repeating: 2, count: 32)
        let pairingA = PairedComputer(privateKey: Data(repeating: 9, count: 32), publicKey: keyA, name: "Alpha", pairedAt: Date())
        try keychain.saveDeviceCredential("secret")
        try keychain.saveComputer(pairingA)

        let fpB = ComputerFingerprint.format(keyB)
        let idA = HostID(rawValue: pairingA.fingerprint)
        let idB = HostID(rawValue: fpB)
        let infoA = AccountComputer(id: pairingA.fingerprint, relayHostID: "1", name: "Alpha", info: .init(platform: "macos"), fingerprint: pairingA.fingerprint, online: true)
        let infoB = AccountComputer(id: fpB, relayHostID: "2", name: "Beta", info: .init(platform: "macos"), fingerprint: fpB, online: true)
        MockDirectory.serve([infoA, infoB], at: domain)

        let connA = GatedStopConnection()
        let connB = GatedPairingConnection(publicKey: keyB)
        let conns: [String: any CompanionConnection] = [pairingA.fingerprint: connA, fpB: connB]
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://\(domain).test")!, session: URLSession(configuration: config)),
            keychain: keychain,
            connectionFactory: { info, _ in conns[info.id]! }
        )
        let linkB = PairingLink(fingerprint: fpB, secret: MockConnection.pairingSecret, name: "Beta", relayHostID: "2", origin: hosts.account.service.canonicalOrigin)
        defer {
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.deleteComputer(fingerprint: pairingA.fingerprint)
            try? keychain.deleteComputer(fingerprint: infoB.fingerprint)
        }

        hosts.setActive(true)
        for _ in 0..<200 where hosts.computer(idA)?.state != .connected { try await Task.sleep(for: .milliseconds(5)) }

        // Pairing B while A is open connects B during pairing, survives a directory poll, then stops B once paired.
        hosts.presentPairing(target: idB)
        await connB.setHoldPairCompletion(true)
        await hosts.pair(link: linkB)
        for _ in 0..<200 where !(await connB.isWaitingToCompletePair) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(hosts.activePairingRunning && hosts.computer(idA)?.isRunning == true)

        // A directory poll and probe during pairing keep B running without probing B.
        await hosts.refreshComputers()
        await hosts.probeConnections()
        #expect(hosts.activePairingRunning && hosts.computer(idA)?.isRunning == true)
        #expect(await connA.probes == 1)
        #expect(await connB.probes == 0)

        // Cancelling pairing mid-handshake stops B and leaves A untouched.
        hosts.dismissPairing()
        for _ in 0..<200 where await connB.stops < 1 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!hosts.isPaired(idB) && hosts.pairingPresentation == nil)
        #expect(!hosts.activePairingRunning && hosts.computer(idB)?.isRunning == false)
        #expect(hosts.computer(idA)?.isRunning == true && hosts.computer(idA)?.state == .connected)

        // Retry pairing B and let it complete: B saves its key, dismisses pairing, stops, and releases state while A stays connected.
        hosts.presentPairing(target: idB)
        await connB.setHoldPairCompletion(true)
        await hosts.pair(link: linkB)
        for _ in 0..<200 where !(await connB.isWaitingToCompletePair) { try await Task.sleep(for: .milliseconds(5)) }
        await connB.completePair()
        for _ in 0..<200 where await connB.stops < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(hosts.isPaired(idB))
        #expect(hosts.pairingPresentation == nil)
        #expect(hosts.openSessionsHost == idA)
        #expect(hosts.computer(idB)?.isRunning == false && hosts.computer(idB)?.state == .disconnected && hosts.computer(idB)?.overview == nil)
        #expect(hosts.computer(idA)?.isRunning == true && hosts.computer(idA)?.state == .connected)

        // Show in Sessions opens and connects B, stopping A.
        hosts.path = [.settings, .settingsPage(.computers), .host(idB)]
        hosts.showSessions(for: idB)
        for _ in 0..<200 where hosts.computer(idB)?.state != .connected || hosts.computer(idB)?.overview == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.path.isEmpty && hosts.openSessionsHost == idB)
        #expect(hosts.computer(idA)?.isRunning == false && hosts.computer(idA)?.overview == nil)

        // Pairing the first computer (when none is paired/open) makes it open and keeps it connected,
        // even if a directory poll transiently reports it offline while the handshake runs.
        await hosts.forgetHost(idA)
        await hosts.forgetHost(idB)
        #expect(hosts.openSessionsHost == nil)
        await connB.setHoldPairCompletion(true)
        await hosts.pair(link: linkB)
        for _ in 0..<200 where !(await connB.isWaitingToCompletePair) { try await Task.sleep(for: .milliseconds(5)) }
        var offlineB = infoB
        offlineB.online = false
        MockDirectory.serve([infoA, offlineB], at: domain)
        await hosts.refreshComputers()
        #expect(hosts.computer(idB)?.computer.online == false)

        await connB.completePair()
        for _ in 0..<200 where hosts.computer(idB)?.state != .connected || hosts.computer(idB)?.overview == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.isPaired(idB) && hosts.openSessionsHost == idB && hosts.sessionsHost == idB)
        #expect(hosts.computer(idB)?.isRunning == true && hosts.computer(idB)?.state == .connected)
        #expect(defaults.string(forKey: "sessionsComputer.v1") == idB.rawValue)
    }

    @Test func repairingOpenComputerKeepsItOpenWithoutSpuriouslyConnectingAnotherComputer() async throws {
        let suite = "ActiveHostRepair.\(UUID().uuidString)"
        let domain = "repair113-\(UUID().uuidString.lowercased())"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let keyA = Data(repeating: 1, count: 32)
        let keyB = Data(repeating: 2, count: 32)
        let pairingA = PairedComputer(privateKey: Data(repeating: 9, count: 32), publicKey: keyA, name: "Alpha", pairedAt: Date())
        let pairingB = PairedComputer(privateKey: Data(repeating: 9, count: 32), publicKey: keyB, name: "Beta", pairedAt: Date())
        try keychain.saveDeviceCredential("secret")
        try keychain.saveComputer(pairingA)
        try keychain.saveComputer(pairingB)

        let idA = HostID(rawValue: pairingA.fingerprint)
        let idB = HostID(rawValue: pairingB.fingerprint)
        MockDirectory.serve([
            AccountComputer(id: pairingA.fingerprint, relayHostID: "1", name: "Alpha", info: .init(platform: "macos"), fingerprint: pairingA.fingerprint, online: true),
            AccountComputer(id: pairingB.fingerprint, relayHostID: "2", name: "Beta", info: .init(platform: "macos"), fingerprint: pairingB.fingerprint, online: true),
        ], at: domain)

        let connA = GatedPairingConnection(publicKey: keyA)
        let connB = GatedStopConnection()
        let conns: [String: any CompanionConnection] = [pairingA.fingerprint: connA, pairingB.fingerprint: connB]
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://\(domain).test")!, session: URLSession(configuration: config)),
            keychain: keychain,
            connectionFactory: { info, _ in conns[info.id] ?? GatedStopConnection() }
        )
        let linkA = PairingLink(fingerprint: pairingA.fingerprint, secret: MockConnection.pairingSecret, name: "Alpha", relayHostID: "1", origin: hosts.account.service.canonicalOrigin)
        defer {
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.deleteComputer(fingerprint: pairingA.fingerprint)
            try? keychain.deleteComputer(fingerprint: pairingB.fingerprint)
        }

        hosts.setActive(true)
        for _ in 0..<200 where hosts.computer(idA)?.state != .connected || hosts.computer(idA)?.overview == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.openSessionsHost == idA)
        #expect(await connB.starts == 0)

        // 1. Merely displaying Pair again on A after .unknownDevice must not retire A or discard its dimmed overview across polls/cancel.
        await connA.deliverTerminalError(.unknownDevice)
        for _ in 0..<200 where hosts.computer(idA)?.state != .unknownDevice || hosts.computer(idA)?.isRunning == true {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.computer(idA)?.overview != nil)
        hosts.presentPairing(target: idA)
        await hosts.refreshComputers()
        #expect(hosts.openSessionsHost == idA)
        #expect(hosts.computer(idA)?.overview != nil, "displaying the sheet must not wipe A's dimmed overview on poll")
        #expect(hosts.computer(idA)?.state == .unknownDevice)
        #expect(await connB.starts == 0)

        hosts.dismissPairing()
        #expect(hosts.pairingPresentation == nil && hosts.openSessionsHost == idA)
        #expect(hosts.computer(idA)?.overview != nil, "canceling the sheet before pairing keeps A's dimmed overview")
        #expect(await connB.starts == 0)

        // 2. Submitting a repair link keeps openSessionsHost == A throughout the held handshake and across polls, without starting B.
        hosts.presentPairing(target: idA)
        await connA.setHoldPairCompletion(true)
        await hosts.pair(link: linkA)
        for _ in 0..<200 where !(await connA.isWaitingToCompletePair) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(hosts.openSessionsHost == idA, "openSessionsHost stays on A during repair so views do not persist fallback B")
        #expect(hosts.sessionsHost == idA)
        await hosts.refreshComputers()
        #expect(hosts.openSessionsHost == idA && hosts.sessionsHost == idA)
        #expect(await connB.starts == 0)

        // 3. Completing re-pair keeps A open and connected while B stays stopped.
        await connA.completePair()
        for _ in 0..<200 where hosts.computer(idA)?.state != .connected || hosts.pairingPresentation != nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.openSessionsHost == idA && hosts.sessionsHost == idA && hosts.isPaired(idA))
        #expect(hosts.computer(idA)?.isRunning == true)
        #expect(hosts.computer(idB)?.isRunning == false)
        #expect(await connB.starts == 0)

        // 4. A healthy computer goes to route review without stopping its connection.
        let stopsBeforeReview = await connA.stops
        await hosts.pair(link: linkA)
        #expect(hosts.pairingAttempt == .idle)
        #expect(hosts.pairingPresentation?.start == .link(parsed: linkA))
        #expect(await connA.stops == stopsBeforeReview)
        #expect(hosts.computer(idA)?.state == .connected && hosts.computer(idA)?.isRunning == true)

        // 5. After A is revoked again, re-pairing is allowed; polling/selecting while held must not start B or an ordinary run.
        await connA.deliverTerminalError(.unknownDevice)
        for _ in 0..<200 where hosts.computer(idA)?.state != .unknownDevice || hosts.computer(idA)?.isRunning == true {
            try await Task.sleep(for: .milliseconds(5))
        }
        await connA.setHoldPairCompletion(true)
        hosts.presentPairing(target: idA)
        await hosts.pair(link: linkA)
        for _ in 0..<200 where !(await connA.isWaitingToCompletePair) { try await Task.sleep(for: .milliseconds(5)) }
        await hosts.refreshComputers()
        hosts.selectSessionsHost(idA)
        #expect(await connA.lastSecret == PairingSecret(mode: .link, value: MockConnection.pairingSecret))
        #expect(hosts.openSessionsHost == idA)
        #expect(await connB.starts == 0)

        // 6. Rotating A's fingerprint while repairing A cleans up the orphaned key, clears repairingSessionsHost, and falls back to online paired B.
        let rotatedKeyA = Data(repeating: 7, count: 32)
        let rotatedFingerprintA = ComputerFingerprint.format(rotatedKeyA)
        let rotatedInfoA = AccountComputer(id: rotatedFingerprintA, relayHostID: "1", name: "Alpha", info: .init(platform: "macos"), fingerprint: rotatedFingerprintA, online: true)
        let infoB = AccountComputer(id: pairingB.fingerprint, relayHostID: "2", name: "Beta", info: .init(platform: "macos"), fingerprint: pairingB.fingerprint, online: true)
        MockDirectory.serve([rotatedInfoA, infoB], at: domain)
        await hosts.refreshComputers()
        for _ in 0..<200 where hosts.computer(idB)?.state != .connected { try await Task.sleep(for: .milliseconds(5)) }
        #expect(hosts.openSessionsHost == idB && hosts.sessionsHost == idB)
        #expect(!hosts.isPaired(idA))
        #expect(try keychain.computer(fingerprint: pairingA.fingerprint) == nil)
        #expect(await connB.starts == 1)
    }

    @Test func suspendKeepsOpenOverviewAndForegroundRestartsOnlyOpenComputer() async throws {
        let suite = "ActiveHostSuspend.\(UUID().uuidString)"
        let domain = "susp113-\(UUID().uuidString.lowercased())"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let keyA = Data(repeating: 1, count: 32)
        let keyB = Data(repeating: 2, count: 32)
        let pairingA = PairedComputer(privateKey: Data(repeating: 9, count: 32), publicKey: keyA, name: "Alpha", pairedAt: Date())
        let pairingB = PairedComputer(privateKey: Data(repeating: 9, count: 32), publicKey: keyB, name: "Beta", pairedAt: Date())
        try keychain.saveDeviceCredential("secret")
        try keychain.saveComputer(pairingA)
        try keychain.saveComputer(pairingB)

        let idA = HostID(rawValue: pairingA.fingerprint)
        let idB = HostID(rawValue: pairingB.fingerprint)
        MockDirectory.serve([
            AccountComputer(id: pairingA.fingerprint, relayHostID: "1", name: "Alpha", info: .init(platform: "macos"), fingerprint: pairingA.fingerprint, online: true),
            AccountComputer(id: pairingB.fingerprint, relayHostID: "2", name: "Beta", info: .init(platform: "macos"), fingerprint: pairingB.fingerprint, online: true),
        ], at: domain)

        let connA = GatedStopConnection()
        let connB = GatedStopConnection()
        let conns = [pairingA.fingerprint: connA, pairingB.fingerprint: connB]
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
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
            try? keychain.deleteComputer(fingerprint: pairingA.fingerprint)
            try? keychain.deleteComputer(fingerprint: pairingB.fingerprint)
        }

        hosts.setActive(true)
        for _ in 0..<200 where hosts.computer(idA)?.overview == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await connA.starts == 1)
        #expect(await connB.starts == 0)

        // Suspend stops A, keeps A's dimmed overview, and never touches stopped B.
        await hosts.suspend()
        #expect(hosts.computer(idA)?.isRunning == false && hosts.computer(idA)?.state == .disconnected)
        #expect(hosts.computer(idA)?.overview != nil, "background suspension retains the open computer's dimmed overview")
        #expect(await connA.stops == 1)
        #expect(await connB.stops == 0)

        // Returning to foreground restarts only A.
        hosts.setActive(true)
        for _ in 0..<200 where hosts.computer(idA)?.state != .connected { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await connA.starts == 2)
        #expect(await connB.starts == 0)
        #expect(hosts.computer(idB)?.isRunning == false)

        // Sign-out stops A and clears all computers.
        await hosts.signOut()
        #expect(await connA.stops == 2)
        #expect(await connB.stops == 0)
        #expect(hosts.computers.isEmpty && hosts.openSessionsHost == nil)
    }

    @Test func hostDetailStatusAndSessionCountFollowSpecAcrossAllStates() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let suite = "ActiveHostDetail.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let account = try await MockAccount.sample(defaults: defaults, now: now)
        defer { account.finish() }
        let store = account.hosts

        // 1. Open and connected: green dot, "Connected · relay · encrypted", session count shown.
        #expect(store.hostDetailStatus(mac, now: now) == .init(onlineDot: true, text: "Connected · relay · encrypted"))
        #expect(store.hostDetailSessionCount(mac) == MockData.overview(for: mac).sessions.count)

        // 2. Non-open online paired computer: green dot, "Online", no session count.
        #expect(!store.isOffline(pc) && store.computerStatus(pc, now: now) == "Online" && store.computerLatency(pc) == nil)
        #expect(store.hostDetailStatus(pc, now: now) == .init(onlineDot: true, text: "Online"))
        #expect(store.hostDetailSessionCount(pc) == nil)

        // 3. Non-open offline paired computer: muted dot, "Offline · seen …", no session count.
        #expect(store.isOffline(mini) && store.computerStatus(mini, now: now) == "Offline · seen 2 h ago")
        #expect(store.hostDetailStatus(mini, now: now) == .init(onlineDot: false, text: "Offline · seen 2 h ago"))
        #expect(store.hostDetailSessionCount(mini) == nil)

        // 4. Open connecting / reconnecting: muted dot, state.message.
        await account.connection(mac).state(.connecting)
        #expect(store.hostDetailStatus(mac, now: now) == .init(onlineDot: false, text: "Connecting · Relay"))
        await account.connection(mac).state(.reconnecting)
        #expect(store.hostDetailStatus(mac, now: now) == .init(onlineDot: false, text: "Reconnecting"))

        // 5. All terminal error states show muted dot and state.message.
        let terminalStates: [ConnectionState] = [.unknownDevice, .badHandshake, .keyMismatch, .unsupportedVersion, .signedOut, .notFound, .noPin, .pinLocked, .wrongPin]
        for state in terminalStates {
            await account.connection(mac).state(state)
            #expect(store.hostDetailStatus(mac, now: now) == .init(onlineDot: false, text: state.message))
        }

        // 6. Switching away from a host with .unknownDevice releases cached state but preserves .unknownDevice for HostDetailView / Pair again.
        await account.connection(mac).state(.unknownDevice)
        store.selectSessionsHost(pc)
        for _ in 0..<200 where store.computer(pc)?.overview == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(store.computer(mac)?.overview == nil)
        #expect(store.computer(mac)?.state == .unknownDevice)
        #expect(store.hostDetailStatus(mac, now: now) == .init(onlineDot: false, text: ConnectionState.unknownDevice.message))
        #expect(store.hostDetailSessionCount(mac) == nil)
        #expect(store.hostDetailStatus(pc, now: now) == .init(onlineDot: true, text: "Connected · relay · encrypted"))
        #expect(store.hostDetailSessionCount(pc) == MockData.overview(for: pc).sessions.count)
    }
}

private actor GatedStopConnection: CompanionConnection {
    var starts = 0
    var stops = 0
    var probes = 0
    var lastDetached: [String] = []
    var overlapped = false
    private var running = false
    private var stopped = false
    private var holdStop = false
    private var stopping = false
    private var stopGate: CheckedContinuation<Void, Never>?
    private var lifetime: CheckedContinuation<Void, Never>?

    var isStopping: Bool { stopping }
    func setHoldStop(_ value: Bool) { holdStop = value }
    func releaseStop() {
        holdStop = false
        stopGate?.resume()
        stopGate = nil
    }

    func run(secret: PairingSecret?, pairing: PairedComputer?, name: String, fingerprint: String, deliver: @escaping @Sendable (HostEvent) async -> Void) async {
        if running || stopping { overlapped = true }
        running = true
        stopped = false
        starts += 1
        await deliver(.state(.connected))
        if !stopped {
            await withCheckedContinuation { lifetime = $0 }
        }
        running = false
    }

    func request(_ make: @Sendable (UInt64) -> Companion.ClientMessage) async throws -> JSONValue {
        if case .overview = make(1), case .result(let result) = try CompanionFixtures.host("result_overview") {
            return result.result
        }
        return .object([:])
    }

    func probe() async { probes += 1 }

    func stop(detaching: [String]) async {
        stops += 1
        lastDetached = detaching
        stopped = true
        stopping = true
        if holdStop {
            await withCheckedContinuation { stopGate = $0 }
        }
        lifetime?.resume()
        lifetime = nil
        stopping = false
    }
}

private actor GatedPairingConnection: CompanionConnection {
    private let publicKey: Data
    var starts = 0
    var stops = 0
    var probes = 0
    var lastSecret: PairingSecret?
    private var holdPairCompletion = false
    private var waitingToCompletePair = false
    private var holdStop = false
    private var stopping = false
    private var deliver: (@Sendable (HostEvent) async -> Void)?
    private var pairGate: CheckedContinuation<Void, Never>?
    private var stopGate: CheckedContinuation<Void, Never>?
    private var lifetime: CheckedContinuation<Void, Never>?
    private var stopped = false

    init(publicKey: Data) { self.publicKey = publicKey }
    var isWaitingToCompletePair: Bool { waitingToCompletePair }
    var isStopping: Bool { stopping }
    func setHoldPairCompletion(_ value: Bool) { holdPairCompletion = value }
    func setHoldStop(_ value: Bool) { holdStop = value }
    func releaseStop() {
        holdStop = false
        stopGate?.resume()
        stopGate = nil
    }
    func completePair() {
        holdPairCompletion = false
        pairGate?.resume()
        pairGate = nil
    }
    func deliverTerminalError(_ state: ConnectionState) async {
        stopped = true
        await deliver?(.state(state))
        lifetime?.resume()
        lifetime = nil
    }

    func probe() async { probes += 1 }

    func run(secret: PairingSecret?, pairing: PairedComputer?, name: String, fingerprint: String, deliver: @escaping @Sendable (HostEvent) async -> Void) async {
        stopped = false
        lastSecret = secret
        self.deliver = deliver
        starts += 1
        if secret != nil {
            if holdPairCompletion {
                waitingToCompletePair = true
                await withCheckedContinuation { pairGate = $0 }
                waitingToCompletePair = false
                if stopped { return }
            }
            let welcome = Companion.Welcome(version: 1, name: "", runnerVersion: "0.18.0", platform: "macos", features: MockConnection.features)
            await deliver(.paired(PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: publicKey, name: "", pairedAt: Date()), welcome))
        }
        if stopped { return }
        await deliver(.state(.connected))
        if stopped { return }
        await withCheckedContinuation { lifetime = $0 }
    }

    func request(_ make: @Sendable (UInt64) -> Companion.ClientMessage) async throws -> JSONValue {
        if case .overview = make(1), case .result(let result) = try CompanionFixtures.host("result_overview") {
            return result.result
        }
        return .object([:])
    }

    func stop(detaching: [String]) async {
        stops += 1
        stopped = true
        stopping = true
        if holdStop {
            await withCheckedContinuation { stopGate = $0 }
        }
        pairGate?.resume()
        pairGate = nil
        lifetime?.resume()
        lifetime = nil
        stopping = false
    }
}

private final class TestPathDriver: @unchecked Sendable {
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
