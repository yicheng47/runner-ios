import Foundation
import Testing
@testable import Runner

private func missionConnection(features: [String] = MockConnection.features) -> MockConnection {
    MockConnection(overview: MockData.overview(for: MockData.mac), features: features, scripted: true)
}

@MainActor struct MissionActionTests {
    private func started(_ connection: any CompanionConnection) async throws -> HostStore {
        let host = HostStore(computer: .init(id: "host", name: "Mac", info: .init(), fingerprint: "mock", online: true), pairing: nil, connection: connection)
        host.start()
        for _ in 0..<200 where host.overview == nil || host.features.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(host.overview != nil)
        return host
    }
    @Test func missionAndSlotCapabilitiesAreIndependentAndExpire() async throws {
        let connection = missionConnection(features: ["stopMission", "rename"]), host = try await started(connection)
        #expect(host.supports(.stopAll, mission: "562"))
        #expect(!host.supports(.stop, mission: "562", session: "562-coder"))
        #expect(!host.supports(.resumeAll, mission: "562"))
        #expect(!(await host.actOnMission(.resumeAll, mission: "562", columns: 48, rows: 31)))
        #expect(!(await host.actOnMission(.stop, mission: "562", session: "562-coder")))
        #expect(!(await host.actOnMission(.rename, mission: "missing", name: "New")))
        await connection.state(.reconnecting); await connection.state(.connected)
        #expect(!host.supports(.stopAll, mission: "562"))
        #expect(!(await host.actOnMission(.stopAll, mission: "562")))
        #expect(await connection.messages.allSatisfy { $0.requestName == "overview" })
        await host.stop()
    }
    @Test func missionStopAndResumeFollowTheCurrentOverview() async throws {
        let connection = missionConnection(), host = try await started(connection)
        #expect(!(await host.actOnMission(.resumeAll, mission: "562", columns: 47, rows: 29)))
        #expect(!(await host.actOnMission(.resume, mission: "562", session: "562-coder")))
        await connection.state(.reconnecting)
        await connection.failNextOverview(.init(code: "failed", message: "Timed out"))
        await connection.state(.connected)
        await connection.push(.welcome(.init(version: 1, name: "Mac", runnerVersion: "0.18.0", platform: "macos", features: MockConnection.features)))
        for _ in 0..<200 where host.error == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(host.supports(.stopAll, mission: "562") && !host.overviewCurrent)
        #expect(!(await host.actOnMission(.stopAll, mission: "562")))
        #expect(!(await host.actOnMission(.stop, mission: "562", session: "562-coder")))

        await connection.update { overview in
            for id in ["562-lead", "562-coder", "562-reviewer"] { overview.sessions[id]?.status = WireValue(.stopped) }
        }
        #expect(host.missionStopped("562") && host.missionResumeButton("562") == .enabled)
        #expect(!(await host.actOnMission(.stopAll, mission: "562")))
        #expect(!(await host.actOnMission(.stop, mission: "562", session: "562-coder")))
        #expect(await host.actOnMission(.resume, mission: "562", session: "562-coder"))
        #expect(await host.actOnMission(.resumeAll, mission: "562", columns: 47, rows: 29))
        #expect(await connection.messages.map(\.requestName).filter { ["stop", "resume", "stopMission", "resumeMission"].contains($0) } == ["resume", "resumeMission"])
        await host.stop()
    }
    @Test func stopAndResumeAllWaitForPushesAndCountIdleAndWaitingSlots() async throws {
        let connection = missionConnection(), host = try await started(connection)
        #expect(host.runningSlots("562") == 3)
        #expect(await host.actOnMission(.stopAll, mission: "562"))
        #expect(!host.missionStopped("562"))
        for id in ["562-lead", "562-coder", "562-reviewer"] { await connection.status(id, .stopped) }
        #expect(host.missionStopped("562") && host.mission("562")?.state.effective == .running)
        #expect(!(await host.actOnMission(.resumeAll, mission: "562")))
        #expect(await host.actOnMission(.resumeAll, mission: "562", columns: 47, rows: 29))
        #expect(host.missionStopped("562"))
        guard case .resumeMission(let resume) = await connection.messages.last else { Issue.record("Expected resumeMission"); return }
        #expect(resume.mission == "562" && resume.cols == 47 && resume.rows == 29)
        await connection.status("562-coder", .starting)
        #expect(host.runningSlots("562") == 1 && !host.missionStopped("562"))
        await connection.status("562-coder", .error)
        #expect(host.runningSlots("562") == 0)
        #expect(await connection.messages.allSatisfy { $0.requestName != "attach" })
        await host.stop()
    }
    @Test func selectedAgentRetainsOutputAndReattachesOnlyAfterRunningPush() async throws {
        let connection = missionConnection(), host = try await started(connection)
        let terminal = host.terminal("562-coder")
        terminal.attach(columns: 46, rows: 30); await terminal.drainCommands()
        guard case .snapshot(var snapshot) = try CompanionFixtures.host("snapshot_final") else { Issue.record("Expected snapshot"); return }
        snapshot.session = "562-coder"; snapshot.data = .init(Data("Retained mission work\r\n".utf8))
        terminal.receive(.snapshot(snapshot), applied: AppliedMessage())
        terminal.receive(.resized(.init(session: snapshot.session, seq: snapshot.seq, cols: snapshot.cols, rows: snapshot.rows, controller: .you)), applied: AppliedMessage())
        let replay = terminal.replay
        #expect(terminal.canInput)
        #expect(await host.actOnMission(.stop, mission: "562", session: "562-coder"))
        #expect(terminal.canInput)
        await connection.status("562-coder", .stopped)
        #expect(terminal.closed && !terminal.canInput && !terminal.canTakeControl && terminal.replay == replay)
        terminal.attach(columns: 49, rows: 32); await terminal.drainCommands()
        #expect(await host.actOnMission(.resume, mission: "562", session: "562-coder"))
        #expect(!terminal.isAttached && terminal.closed)
        await connection.status("562-coder", .working); await terminal.drainCommands()
        let messages = await connection.messages
        guard case .resume(let resume) = messages.first(where: { $0.requestName == "resume" }), case .attach(let attach) = messages.last else { Issue.record("Expected resume and attach"); return }
        #expect(resume.cols == 49 && resume.rows == 32 && attach.cols == 49 && attach.rows == 32)
        #expect(attach.control.effective == .take && terminal.replay == replay)
        #expect(host.runningSlots("562") == 3)
        await connection.state(.reconnecting); await connection.state(.connected)
        #expect(!terminal.canInput)
        await connection.push(.overview(await connection.overview)); await terminal.drainCommands()
        #expect(terminal.isAttached)
        await host.stop()
    }
    @Test func targetKindsAndChangedMemberIDsFollowTheOverview() async throws {
        let connection = missionConnection(), host = try await started(connection)
        let before = host.overview
        for action in [HostStore.MissionAction.rename, .pin] { #expect(await host.actOnMission(action, mission: "562", name: "Renamed")) }
        #expect(host.overview == before)
        let messages = await connection.messages
        guard case .rename(let rename) = messages.first(where: { $0.requestName == "rename" }), case .pin(let pin) = messages.first(where: { $0.requestName == "pin" }) else { Issue.record("Expected mission actions"); return }
        #expect(rename.target == .init(kind: .mission, id: "562") && rename.name == "Renamed")
        #expect(pin.target == rename.target && !pin.pinned)
        #expect(!host.supports(.stop, mission: "562", session: "701-coder"))
        #expect(!host.supports(.stop, mission: "562", session: "shortcuts"))
        await connection.update { overview in
            overview.sessions["new-coder"] = overview.sessions.removeValue(forKey: "562-coder")
            let index = overview.missions.firstIndex { $0.id == "562" }!
            let member = overview.missions[index].members.firstIndex { $0.handle == "coder" }!
            overview.missions[index].members[member].session = "new-coder"
        }
        #expect(!host.supports(.stop, mission: "562", session: "562-coder"))
        #expect(host.supports(.stop, mission: "562", session: "new-coder"))
        #expect(await host.actOnMission(.stop, mission: "562", session: "new-coder"))
        guard case .stop(let stop) = await connection.messages.last else { Issue.record("Expected new session target"); return }
        #expect(stop.session == "new-coder")
        let beforeArchive = host.overview
        #expect(await host.actOnMission(.archive, mission: "562"))
        #expect(host.overview == beforeArchive)
        guard case .archive(let archive) = await connection.messages.last else { Issue.record("Expected archive action"); return }
        #expect(archive.target == rename.target)
        await host.stop()
    }
    @Test func duplicateMissionAndSlotActionsShareAGuardAndErrorsStayLocal() async throws {
        let connection = missionConnection(), host = try await started(connection)
        await connection.hold("stopMission")
        let action = Task { await host.actOnMission(.stopAll, mission: "562") }
        for _ in 0..<200 where await connection.held == nil { await Task.yield() }
        #expect(!(await host.actOnMission(.stop, mission: "562", session: "562-coder")))
        #expect(!(await host.actOnMission(.stopAll, mission: "562")))
        await connection.release(failure: .init(code: "failed", message: "The host could not stop this mission."))
        #expect(!(await action.value))
        #expect(host.missionErrors["562"] == "The host could not stop this mission.")
        #expect(host.error == nil && host.chatErrors.isEmpty && host.actingOnMission.isEmpty)
        await connection.hold("stopMission")
        let stale = Task { await host.actOnMission(.stopAll, mission: "562") }
        for _ in 0..<200 where await connection.held == nil { await Task.yield() }
        await connection.state(.reconnecting)
        await connection.release(failure: .init(code: "failed", message: "Obsolete failure"))
        #expect(!(await stale.value))
        #expect(host.missionErrors["562"] == nil)
        await host.stop()
    }
    @Test func mockStopKeepsFeedAndMissionAndResumeSkipsLiveMembers() async throws {
        let overview = MockData.overview(for: MockData.mac)
        let connection = MockConnection(overview: overview, feeds: ["562": .init(entries: [], before: nil)]), host = try await started(connection)
        #expect(await host.post(mission: "562", text: "Retained event", to: []))
        await host.loadFeed("562")
        let feed = host.feeds["562"]
        #expect(await host.actOnMission(.stopAll, mission: "562"))
        #expect(host.missionStopped("562") && host.mission("562")?.state.effective == .running)
        #expect(host.feeds["562"] == feed && host.runningSlots("701") == 3)
        #expect(await host.actOnMission(.resume, mission: "562", session: "562-coder"))
        let result = try await connection.request { .resumeMission(.init(id: $0, mission: "562", cols: 47, rows: 30)) }.decode(Companion.ResumeMissionResult.self)
        #expect(Set(result.sessions) == ["562-lead", "562-reviewer"] && host.runningSlots("562") == 3)
        #expect(await host.actOnMission(.archive, mission: "562"))
        #expect(host.mission("562") == nil && host.overview?.sessions["562-coder"] == nil)
        #expect(host.mission("701") != nil && host.overview?.sessions["shortcuts"] != nil)
        await host.stop()
    }
    @Test func archiveTracksArchivingMissionUntilOverviewRemovalAndClearsOnErrorOrDisconnect() async throws {
        let connection = missionConnection(), host = try await started(connection)
        let row = try #require(host.sidebarRows.first { $0.kind == .mission && $0.localID == "562" })
        let sibling = try #require(host.sidebarRows.first { $0.kind == .mission && $0.localID == "701" })
        let listFrame = CGRect(x: 0, y: 0, width: 360, height: 600)
        let rowFrames: [String: CGRect] = [
            row.id: CGRect(x: 0, y: 40, width: 360, height: 52),
            sibling.id: CGRect(x: 0, y: 120, width: 360, height: 52)
        ]

        await connection.hold("archive")
        let failed = Task { await host.actOnMission(.archive, mission: "562") }
        for _ in 0..<200 where await connection.held == nil { await Task.yield() }
        #expect(host.archivingMissions.contains("562"))
        #expect(host.isArchiving(row))
        #expect(!host.canDragMission("562"))
        #expect(host.resolveTouchedMission(at: CGPoint(x: 100, y: 60), listFrame: listFrame, rowFrames: rowFrames) == nil)
        #expect(host.resolveTouchedMission(at: CGPoint(x: 100, y: 140), listFrame: listFrame, rowFrames: rowFrames)?.missionID == "701")
        #expect(host.missionResumeButton("562") == .disabled)
        #expect(host.missionResumeButton("562", session: "562-coder") == .disabled)
        #expect(!(await host.actOnMission(.archive, mission: "562")))
        #expect(await connection.messages.filter { $0.requestName == "archive" }.count == 1)

        await connection.release(failure: .init(code: "failed", message: "Archive refused"))
        #expect(!(await failed.value))
        #expect(host.archivingMissions.isEmpty)
        #expect(!host.isArchiving(row))
        #expect(host.missionErrors["562"] == "Archive refused")

        #expect(await host.actOnMission(.archive, mission: "562"))
        #expect(host.archivingMissions.contains("562"))
        #expect(host.isArchiving(row))

        // Follow-up mission actions stay suppressed while awaiting overview removal.
        let countAfterArchive = await connection.messages.count
        #expect(!(await host.actOnMission(.stopAll, mission: "562")))
        #expect(!(await host.actOnMission(.rename, mission: "562", name: "Ignored")))
        #expect(!(await host.actOnMission(.pin, mission: "562")))
        #expect(!(await host.actOnMission(.stop, mission: "562", session: "562-coder")))
        #expect(await connection.messages.count == countAfterArchive)

        await connection.update { $0.missions.removeAll { $0.id == "562" } }
        #expect(host.archivingMissions.isEmpty)

        // Collapsed project summary stays unchanged while a mission inside that project archives.
        let summaryBefore = host.projectSummary("runner")
        #expect(await host.actOnMission(.archive, mission: "701"))
        #expect(host.archivingMissions.contains("701"))
        #expect(host.projectSummary("runner") == summaryBefore)
        await connection.state(.reconnecting)
        #expect(host.archivingMissions.isEmpty)
        await host.stop()
    }
    @Test func archivingMissionDisablesComposerPostAnswerAndClearsOnStop() async throws {
        let mac = MockData.mac
        let connection = MockConnection(overview: MockData.overview(for: mac), features: MockConnection.features, scripted: true)
        let account = try await MockAccount([
            .init(id: mac, name: "Mac", overview: MockData.overview(for: mac), feeds: [:], features: MockConnection.features)
        ]) { _ in connection }.start()
        defer { account.finish() }

        let host = try #require(account.hosts.computer(mac))
        let missionID = MissionID(host: mac, local: "562")
        let questionID = try #require(account.hosts.openQuestion(for: missionID)?.id)
        let composer = MissionComposer()
        composer.message = "Status check"
        composer.answer = "Proceed"
        #expect(composer.canSend(in: account.hosts, mission: missionID))

        #expect(await host.actOnMission(.archive, mission: "562"))
        #expect(host.archivingMissions.contains("562"))
        #expect(!composer.canSend(in: account.hosts, mission: missionID))
        #expect(!(await account.hosts.post(to: missionID, text: "Status check", recipient: nil)))
        #expect(!(await account.hosts.answer(questionID, choice: "Yes")))

        await host.stop()
        #expect(host.archivingMissions.isEmpty)
    }
}
