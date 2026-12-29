import Foundation
import Testing
@testable import Runner

private final class FixtureBundle: NSObject {}

enum CompanionFixtures {
    static let directory = Bundle(for: FixtureBundle.self).resourceURL!.appendingPathComponent("Fixtures/companion")
    static func data(_ name: String) throws -> Data { try Data(contentsOf: directory.appendingPathComponent(name + ".json")) }
    static func value(_ name: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: data(name)) }
    static func host(_ name: String) throws -> Companion.HostMessage { try JSONDecoder().decode(Companion.HostMessage.self, from: data(name)) }
    static func client(_ name: String) throws -> Companion.ClientMessage { try JSONDecoder().decode(Companion.ClientMessage.self, from: data(name)) }
    static func json<T: Encodable>(_ value: T) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value)) }
}

struct CompanionContractTests {
    private let requests: Set<String> = Set("""
    hello overview_request feed_request follow unfollow answer post post_everyone attach attach_if_free
    input take_control viewport detach ping v1_without_later_fields unknown_control
    close stop mark_viewed resume restart fork rename archive pin stop_mission resume_mission link_mission unlink_mission
    catalog crew role start_chat start_chat_role start_chat_minimal start_mission start_shell move layout layout_split unknown_field_start_chat
    create_project delete_project folders
    upload_start upload_start_unbound upload_chunk upload_cancel terminal_paste_uploads post_uploads attachment_fetch
    """.split(whereSeparator: \.isWhitespace).map(String.init))
    private let compatibility = ["start_chat_minimal": "start_chat", "unknown_field_start_chat": "start_chat", "unknown_field": "hello", "unknown_field_status_id": "status",
                                 "unknown_fields_resized_you": "resized", "unknown_fields_resized_desktop": "resized_desktop",
                                 "unknown_fields_resized_browser": "resized_browser", "unknown_fields_resized_none": "resized_none"]

    @Test func everyCopiedGoldenRoundTrips() throws {
        let files = try FileManager.default.contentsOfDirectory(at: CompanionFixtures.directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" && !["channel", "cpace-b3"].contains($0.deletingPathExtension().lastPathComponent) }
        #expect(files.count == 113)
        for file in files {
            let name = file.deletingPathExtension().lastPathComponent
            let baseline = compatibility[name] ?? name
            let actual: JSONValue
            if requests.contains(name) || name == "unknown_field" {
                actual = try CompanionFixtures.json(CompanionFixtures.client(name))
            } else {
                actual = try CompanionFixtures.json(CompanionFixtures.host(name))
            }
            #expect(actual == (try CompanionFixtures.value(baseline)), "\(name)")
        }
    }

    @Test func resultBodiesUseTypedOverviewAndFeed() throws {
        for name in ["result_overview", "result_feed", "result_feed_start", "result_catalog", "result_crew", "result_role", "result_mission", "result_project", "result_delete_project", "result_folders"] {
            guard case .result(let message) = try CompanionFixtures.host(name) else { Issue.record("Expected result"); continue }
            if name == "result_overview" {
                let overview = try message.result.decode(Companion.Overview.self)
                #expect(try CompanionFixtures.json(overview) == message.result)
                #expect(overview.tabs.count == 1)
            } else if name == "result_catalog" {
                let catalog = try message.result.decode(Companion.Catalog.self)
                #expect(try CompanionFixtures.json(catalog) == message.result)
                #expect(catalog.runtimes[0].available && catalog.projects[0].path == "C:\\work\\runner")
            } else if name == "result_crew" {
                let crew = try message.result.decode(Companion.CrewDetail.self)
                #expect(try CompanionFixtures.json(crew) == message.result)
                #expect(crew.id == "crew-1" && crew.name == "Duo" && crew.conventions == "Review before committing.")
                #expect(crew.slots.count == 2 && crew.slots[0].lead && crew.slots[0].runtime == nil)
                #expect(crew.slots[1].handle == "reviewer" && crew.slots[1].runtime == "codex" && crew.slots[1].model == "gpt-6.1" && crew.slots[1].effort == "high" && crew.slots[1].speed == "fast")
            } else if name == "result_role" {
                let role = try message.result.decode(Companion.RoleDetail.self)
                #expect(try CompanionFixtures.json(role) == message.result)
                #expect(role.id == "role-1" && role.handle == "coder" && role.name == "Coder" && role.runtime == "codex")
                #expect(role.command == "codex" && role.args == ["--ask-for-approval", "on-request", "--sandbox", "workspace-write"])
                #expect(role.workingDir == "C:\\work\\runner" && role.systemPrompt == "Implement the requested change.")
                #expect(role.model == "gpt-6.1" && role.effort == "high" && role.speed == "fast" && role.permissionMode?.effective == .auto)
            } else if name == "result_mission" {
                #expect(try CompanionFixtures.json(message.result.decode(Companion.MissionResult.self)) == message.result)
            } else if name == "result_project" {
                let project = try message.result.decode(Companion.ProjectResult.self)
                #expect(project.project == "project-a")
                #expect(try CompanionFixtures.json(project) == message.result)
            } else if name == "result_delete_project" {
                let deleted = try message.result.decode(Companion.DeleteProjectResult.self)
                #expect(deleted == .init(archivedMissions: ["mission-a"], archivedSessions: ["session-a"]))
                #expect(try CompanionFixtures.json(deleted) == message.result)
            } else if name == "result_folders" {
                let folders = try message.result.decode(Companion.FolderPage.self)
                #expect(folders == .init(path: "C:\\work", parent: "C:\\", folders: ["runner"]))
                #expect(try CompanionFixtures.json(folders) == message.result)
            } else {
                let page = try message.result.decode(Companion.FeedPage.self)
                #expect(try CompanionFixtures.json(page) == message.result)
            }
        }
    }
    @Test func chatResultAndOptionalForkTitleMatchTheContract() throws {
        guard case .result(let result) = try CompanionFixtures.host("result_session") else { Issue.record("Expected session result"); return }
        #expect(try result.result.decode(Companion.SessionResult.self).session == "session-a")
        let missingTitle = Data(#"{"type":"fork","id":42,"session":"session-a","cols":48,"rows":32}"#.utf8)
        guard case .fork(let request) = try JSONDecoder().decode(Companion.ClientMessage.self, from: missingTitle) else { Issue.record("Expected fork"); return }
        #expect(request.title == nil && request.cols == 48 && request.rows == 32)
    }

    @Test func resumeMissionResultContainsIdentifiersOnly() throws {
        guard case .result(let message) = try CompanionFixtures.host("result_resume_mission") else { Issue.record("Expected mission result"); return }
        let result = try message.result.decode(Companion.ResumeMissionResult.self)
        #expect(result.mission == "mission-a")
        #expect(try CompanionFixtures.json(result) == message.result)
    }

    @Test func futureValuesHaveDocumentedEffectiveValues() throws {
        guard case .status(let status) = try CompanionFixtures.host("unknown_status"),
              case .status(let reason) = try CompanionFixtures.host("unknown_reason"),
              case .attach(let attach) = try CompanionFixtures.client("unknown_control"),
              case .resized(let resized) = try CompanionFixtures.host("unknown_controller"),
              case .closed(let closed) = try CompanionFixtures.host("unknown_closed_reason"),
              case .error(let error) = try CompanionFixtures.host("unknown_error_code"),
              case .overview(let overview) = try CompanionFixtures.host("unknown_overview_enums"),
              case .overview(let sidebar) = try CompanionFixtures.host("unknown_sidebar_kind"),
              case .overview(let panes) = try CompanionFixtures.host("unknown_pane") else {
            Issue.record("Expected known message envelopes"); return
        }
        #expect(status.status.effective == .idle)
        #expect(reason.reason?.effective == .unknown)
        #expect(attach.control.effective == .ifFree)
        #expect(resized.controller.effective == .none)
        #expect(closed.reason.effective == .unknown)
        #expect(error.code.effective == .failed)
        #expect(error.message == "A future host error.")
        #expect(overview.missions[0].state.effective == .stopped)
        #expect(overview.sessions["01M60000000000000000000000"]?.kind.effective == .chat)
        if case .split(let direction, _, _, _) = overview.tabs[0].panes { #expect(direction.effective == .row) }
        else { Issue.record("Expected split") }
        #expect(sidebar.sidebar?.last?.kind.effective == .tab)
        #expect(panes.tabs[0].panes.effective == .leaf(nil))
        for name in ["unknown_push", "unknown_push_string_id"] {
            guard case .unknown = try CompanionFixtures.host(name) else { Issue.record("Unknown push was not retained"); continue }
        }
        guard case .feedAppended(let feed) = try CompanionFixtures.host("unknown_feed_kind"),
              case .unknown = feed.entries[0].content else { Issue.record("Unknown feed kind was not retained"); return }
    }

    @Test func missingNullDefaultsAndHelloConstruction() throws {
        let hello = Companion.Hello.ios(build: "test-version")
        #expect(hello.client == "ios" && hello.build == "test-version" && hello.versions == [1])
        #expect(Companion.Hello.ios().build == Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
        let decoder = JSONDecoder()
        let attach = try decoder.decode(Companion.ClientMessage.self, from: Data("""
        {"type":"attach","id":18446744073709551615,"session":"s","cols":0,"rows":65535,"control":"ifFree"}
        """.utf8))
        guard case .attach(let body) = attach else { Issue.record("Expected attach"); return }
        #expect(body.id == UInt64.max && body.history == nil && body.historyLines == 1_000)
        #expect(body.clampedSize.0 == 20 && body.clampedSize.1 == 256)
        let welcome = try decoder.decode(Companion.Welcome.self, from: Data("""
        {"version":1,"name":"Mac","runnerVersion":"0.18.0","platform":"macos"}
        """.utf8))
        #expect(!welcome.supports("approve") && welcome.features.isEmpty)
        let session = try decoder.decode(Companion.Session.self, from: Data("""
        {"kind":"chat","title":"Chat","status":"idle","unread":false}
        """.utf8))
        #expect(session.cwd == nil && session.runtime == nil && session.reason == nil)
        #expect(try CompanionFixtures.json(session) == .object(["kind": .string("chat"), "title": .string("Chat"),
                                                               "status": .string("idle"), "unread": .bool(false),
                                                               "reason": .null, "runtime": .null, "cwd": .null]))
        var snapshot = try JSONSerialization.jsonObject(with: CompanionFixtures.data("snapshot_rep_unfinished")) as! [String: Any]
        snapshot.removeValue(forKey: "precedingChar"); snapshot.removeValue(forKey: "unfinishedLen")
        let old = try decoder.decode(Companion.Snapshot.self, from: JSONSerialization.data(withJSONObject: snapshot))
        #expect(old.precedingChar == nil && old.unfinishedLen == 0)
        snapshot["precedingChar"] = "two"
        #expect(throws: (any Error).self) { try decoder.decode(Companion.Snapshot.self, from: JSONSerialization.data(withJSONObject: snapshot)) }
    }

    @Test func sessionRoleHandleRoundTripsAndIsOmittedForOlderHosts() throws {
        guard case .overview(let overview) = try CompanionFixtures.host("overview_without_sidebar") else {
            Issue.record("Expected overview"); return
        }
        let chat = try #require(overview.sessions.values.first { $0.kind.effective == .chat })
        #expect(chat.roleHandle == nil)
        guard case .object(var fields) = try CompanionFixtures.json(chat) else {
            Issue.record("Expected session object"); return
        }
        #expect(fields["roleHandle"] == nil)
        fields["roleHandle"] = .null
        #expect(try JSONValue.object(fields).decode(Companion.Session.self) == chat)

        fields["roleHandle"] = .string(" architect ")
        let roleChat = try JSONValue.object(fields).decode(Companion.Session.self)
        #expect(roleChat.roleHandle == " architect ")
        #expect(try CompanionFixtures.json(roleChat) == .object(fields))
    }

    @Test func malformedKnownMessagesAndInvalidBase64Fail() throws {
        for text in ["{\"type\":\"snapshot\"}", "{\"type\":\"result\",\"id\":\"bad\",\"result\":null}", "[]"] {
            #expect(throws: (any Error).self) { try JSONDecoder().decode(Companion.HostMessage.self, from: Data(text.utf8)) }
        }
        for text in ["AP_7Cg==", "AP/7Cg", "!", "AB=="] {
            #expect(throws: (any Error).self) { try JSONDecoder().decode(Companion.TerminalBytes.self, from: JSONEncoder().encode(text)) }
        }
        let bytes = Companion.TerminalBytes(Data([0, 255, 251, 10]))
        #expect(try CompanionFixtures.json(bytes) == .string("AP/7Cg=="))
        for text in ["null", "\"futureController\"", "[]", "{\"kind\":\"browser\"}"] {
            let controller = try JSONDecoder().decode(Companion.Controller.self, from: Data(text.utf8))
            #expect(controller.effective == .none)
        }
        for text in [String(describing: try CompanionFixtures.client("post")), String(describing: try CompanionFixtures.host("result_feed"))] {
            #expect(text.hasSuffix("([redacted])"))
        }
    }

    @Test(arguments: ["null", "\"future\"", "[]", "{\"kind\":\"future\",\"extra\":[1,null]}"])
    func unknownPaneAndControllerValuesRoundTrip(text: String) throws {
        let decoder = JSONDecoder()
        let data = Data(text.utf8)
        let expected = try decoder.decode(JSONValue.self, from: data)
        let pane = try decoder.decode(Companion.Pane.self, from: data)
        let controller = try decoder.decode(Companion.Controller.self, from: data)
        #expect(pane.effective == .leaf(nil))
        #expect(controller.effective == .none)
        #expect(try CompanionFixtures.json(pane) == expected)
        #expect(try CompanionFixtures.json(controller) == expected)

        let raw = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
        var resized = try JSONSerialization.jsonObject(with: CompanionFixtures.data("resized")) as! [String: Any]
        resized["controller"] = raw
        var overview = try JSONSerialization.jsonObject(with: CompanionFixtures.data("overview_push")) as! [String: Any]
        var tabs = overview["tabs"] as! [[String: Any]]
        tabs[0]["panes"] = raw
        overview["tabs"] = tabs
        for object in [resized, overview] {
            let bytes = try JSONSerialization.data(withJSONObject: object)
            let host = try decoder.decode(Companion.HostMessage.self, from: bytes)
            #expect(try CompanionFixtures.json(host) == decoder.decode(JSONValue.self, from: bytes))
            let encoded = try JSONEncoder().encode(host)
            #expect(try decoder.decode(Companion.HostMessage.self, from: encoded) == host)
        }
    }

    @Test func checkoutWireShapesRoundTripDefaultAndRejectMissingStatus() throws {
        let decoder = JSONDecoder()

        let main = Companion.Checkout.git(.init(
            top: "/Users/dev/repo",
            mainCheckout: "/Users/dev/repo",
            kind: WireValue(.main),
            managed: false,
            branch: "main",
            commit: "abc1234"
        ))
        let mainJSON = try CompanionFixtures.json(main)
        #expect(mainJSON == .object([
            "status": .string("git"),
            "top": .string("/Users/dev/repo"),
            "mainCheckout": .string("/Users/dev/repo"),
            "kind": .string("main"),
            "managed": .bool(false),
            "branch": .string("main"),
            "commit": .string("abc1234")
        ]))
        #expect(try mainJSON.decode(Companion.Checkout.self) == main)

        let linked = Companion.Checkout.git(.init(
            top: #"C:\Users\dev\repo\.worktrees\feat-win"#,
            mainCheckout: #"C:\Users\dev\repo"#,
            kind: WireValue(.linked),
            managed: true,
            branch: "feat/win",
            commit: "deadbee",
            autoBase: "origin/main"
        ))
        let linkedJSON = try CompanionFixtures.json(linked)
        #expect(try linkedJSON.decode(Companion.Checkout.self) == linked)
        #expect(linkedJSON == .object([
            "status": .string("git"),
            "top": .string(#"C:\Users\dev\repo\.worktrees\feat-win"#),
            "mainCheckout": .string(#"C:\Users\dev\repo"#),
            "kind": .string("linked"),
            "managed": .bool(true),
            "branch": .string("feat/win"),
            "commit": .string("deadbee"),
            "autoBase": .string("origin/main")
        ]))

        let detached = Companion.Checkout.git(.init(
            top: "/Users/dev/repo/.worktrees/exp",
            mainCheckout: "/Users/dev/repo",
            kind: WireValue(.linked),
            managed: true,
            branch: nil,
            commit: "c0ffee9"
        ))
        let detachedJSON = try CompanionFixtures.json(detached)
        #expect(detachedJSON == .object([
            "status": .string("git"),
            "top": .string("/Users/dev/repo/.worktrees/exp"),
            "mainCheckout": .string("/Users/dev/repo"),
            "kind": .string("linked"),
            "managed": .bool(true),
            "commit": .string("c0ffee9")
        ]))
        #expect(try detachedJSON.decode(Companion.Checkout.self) == detached)

        let missing = Companion.Checkout.git(.init(
            top: "/Users/dev/repo/.worktrees/feat-ambig",
            mainCheckout: "/Users/dev/repo",
            kind: WireValue(.linked),
            managed: true,
            missing: true,
            missingBranch: WireValue(.ambiguous),
            candidateBranches: ["feat/a", "feat-a"]
        ))
        let missingJSON = try CompanionFixtures.json(missing)
        #expect(missingJSON == .object([
            "status": .string("git"),
            "top": .string("/Users/dev/repo/.worktrees/feat-ambig"),
            "mainCheckout": .string("/Users/dev/repo"),
            "kind": .string("linked"),
            "managed": .bool(true),
            "missing": .bool(true),
            "missingBranch": .string("ambiguous"),
            "candidateBranches": .array([.string("feat/a"), .string("feat-a")])
        ]))
        #expect(try missingJSON.decode(Companion.Checkout.self) == missing)

        let plainMinimal = try decoder.decode(Companion.Checkout.self, from: Data(#"{"status":"plain"}"#.utf8))
        #expect(plainMinimal == .plain(missing: false))
        #expect(try CompanionFixtures.json(plainMinimal) == .object(["status": .string("plain"), "missing": .bool(false)]))
        let plainMissing = try decoder.decode(Companion.Checkout.self, from: Data(#"{"status":"plain","missing":true}"#.utf8))
        #expect(plainMissing == .plain(missing: true))
        #expect(try CompanionFixtures.json(plainMissing) == .object(["status": .string("plain"), "missing": .bool(true)]))

        let unknownStatus = try decoder.decode(Companion.Checkout.self, from: Data(#"{"status":"futureWorkspace","futureField":42}"#.utf8))
        guard case .unknown = unknownStatus else { Issue.record("Expected unknown checkout"); return }
        #expect(try CompanionFixtures.json(unknownStatus) == .object(["status": .string("futureWorkspace"), "futureField": .integer(42)]))

        let unknownEnums = try decoder.decode(Companion.Checkout.self, from: Data(#"{"status":"git","top":"/tmp/x","mainCheckout":"/tmp/x","kind":"futureKind","managed":false,"missingBranch":"futureBranchState"}"#.utf8))
        guard case .git(let git) = unknownEnums else { Issue.record("Expected git checkout"); return }
        #expect(git.kind.rawValue == "futureKind" && git.kind.effective == .main)
        #expect(git.missingBranch?.rawValue == "futureBranchState" && git.missingBranch?.effective == .gone)
        #expect(!git.missing && git.candidateBranches.isEmpty)
        #expect(try CompanionFixtures.json(unknownEnums) == .object([
            "status": .string("git"),
            "top": .string("/tmp/x"),
            "mainCheckout": .string("/tmp/x"),
            "kind": .string("futureKind"),
            "managed": .bool(false),
            "missingBranch": .string("futureBranchState")
        ]))

        for malformed in ["{}", #"{"status":null}"#, #"{"status":42}"#, "[]", #""git""#, #"{"status":"git","top":"/tmp/x"}"#] {
            #expect(throws: (any Error).self) {
                try decoder.decode(Companion.Checkout.self, from: Data(malformed.utf8))
            }
        }
    }

    @Test func sessionAndMissionDecodeWithAndWithoutCheckoutAndMissionCwd() throws {
        let decoder = JSONDecoder()

        let legacySession = try decoder.decode(Companion.Session.self, from: Data(#"{"kind":"chat","title":"Old","runtime":"codex","cwd":"/Users/dev/repo","status":"idle","reason":null,"unread":false}"#.utf8))
        #expect(legacySession.checkout == nil)
        let legacySessionJSON = try CompanionFixtures.json(legacySession)
        guard case .object(let legacySessionFields) = legacySessionJSON else { Issue.record("Expected object"); return }
        #expect(legacySessionFields["checkout"] == nil)

        let checkout = Companion.Checkout.git(.init(
            top: "/Users/dev/repo/.worktrees/feat-85",
            mainCheckout: "/Users/dev/repo",
            kind: WireValue(.linked),
            managed: true,
            branch: "feat/85",
            commit: "1234abc"
        ))
        var updatedSession = legacySession
        updatedSession.checkout = checkout
        let sessionJSON = try CompanionFixtures.json(updatedSession)
        #expect(try sessionJSON.decode(Companion.Session.self) == updatedSession)

        let legacyMission = try decoder.decode(Companion.Mission.self, from: Data(#"{"id":"m1","project":"p1","title":"Old","crew":"trio","state":"running","pinned":false,"members":[],"asks":[],"shells":[]}"#.utf8))
        #expect(legacyMission.cwd == nil && legacyMission.checkout == nil)
        let legacyMissionJSON = try CompanionFixtures.json(legacyMission)
        guard case .object(let legacyMissionFields) = legacyMissionJSON else { Issue.record("Expected object"); return }
        #expect(legacyMissionFields["cwd"] == nil && legacyMissionFields["checkout"] == nil)

        var updatedMission = legacyMission
        updatedMission.cwd = "/Users/dev/repo/.worktrees/feat-85"
        updatedMission.checkout = checkout
        let missionJSON = try CompanionFixtures.json(updatedMission)
        #expect(try missionJSON.decode(Companion.Mission.self) == updatedMission)
    }

    @Test func crewAndRoleRequestsAndDetailsHandleOptionalNullsAndFuturePermissionModes() throws {
        let decoder = JSONDecoder()
        guard case .crew(let crewReq) = try CompanionFixtures.client("crew"),
              case .role(let roleReq) = try CompanionFixtures.client("role") else {
            Issue.record("Expected crew and role client requests")
            return
        }
        #expect(crewReq == .init(id: 42, crew: "crew-1"))
        #expect(roleReq == .init(id: 42, role: "role-1"))
        #expect(Companion.ClientMessage.crew(crewReq).requestName == "crew")
        #expect(Companion.ClientMessage.role(roleReq).requestName == "role")

        let minimalCrew = try decoder.decode(Companion.CrewDetail.self, from: Data(#"{"id":"c1","name":"Solo","slots":[{"id":"s1","handle":"ops","role":"r1","lead":true}]}"#.utf8))
        #expect(minimalCrew.conventions == nil && minimalCrew.slots[0].runtime == nil && minimalCrew.slots[0].model == nil && minimalCrew.slots[0].effort == nil && minimalCrew.slots[0].speed == nil)

        let futureRole = try decoder.decode(Companion.RoleDetail.self, from: Data(#"{"id":"r1","handle":"ops","name":"Ops","runtime":"claude","command":"claude","args":[],"permissionMode":"futureApproval"}"#.utf8))
        #expect(futureRole.workingDir == nil && futureRole.systemPrompt == nil && futureRole.model == nil && futureRole.effort == nil && futureRole.speed == nil)
        #expect(futureRole.permissionMode?.rawValue == "futureApproval" && futureRole.permissionMode?.effective == .default)
        #expect(TeamCatalog.permissionModeLabel(futureRole.permissionMode) == "futureApproval")
    }

    @Test func markViewedGoldenRoundTripsAndNamesTheRequest() throws {
        guard case .markViewed(let request) = try CompanionFixtures.client("mark_viewed") else {
            Issue.record("Expected markViewed client request")
            return
        }
        #expect(request == .init(id: 42, session: "session"))
        #expect(Companion.ClientMessage.markViewed(request).requestName == "markViewed")
        #expect(try CompanionFixtures.json(Companion.ClientMessage.markViewed(request)) == (try CompanionFixtures.value("mark_viewed")))
    }

    @Test func feedGoalAnswerNoteQuestionLifecycleAndRequestsMatchWireContract() throws {
        let decoder = JSONDecoder()

        // FeedPage.goal is omitted when nil and round-trips when present.
        let pageWithoutGoal = try decoder.decode(Companion.FeedPage.self, from: Data(#"{"entries":[],"before":null}"#.utf8))
        #expect(pageWithoutGoal.goal == nil)
        #expect(try CompanionFixtures.json(pageWithoutGoal) == .object(["entries": .array([]), "before": .null]))

        let pageWithGoal = try decoder.decode(Companion.FeedPage.self, from: Data(#"{"goal":"Ship #10 cleanly.","entries":[],"before":"c1"}"#.utf8))
        #expect(pageWithGoal.goal == "Ship #10 cleanly.")
        #expect(try CompanionFixtures.json(pageWithGoal) == .object(["goal": .string("Ship #10 cleanly."), "entries": .array([]), "before": .string("c1")]))

        // FeedContent.Answer.note is omitted when nil and round-trips when present.
        let answerNoNote = try decoder.decode(Companion.FeedEntry.self, from: Data(#"{"id":"a1","ts":"2026-12-23T01:00:00Z","from":"human","to":[],"kind":"answer","question":"q1","text":"Yes"}"#.utf8))
        #expect(answerNoNote.content == .answer(question: "q1", text: "Yes", note: nil))
        #expect(try CompanionFixtures.json(answerNoNote) == .object([
            "id": .string("a1"), "ts": .string("2026-12-23T01:00:00Z"), "from": .string("human"), "to": .array([]),
            "kind": .string("answer"), "question": .string("q1"), "text": .string("Yes")
        ]))

        let answerWithNote = try decoder.decode(Companion.FeedEntry.self, from: Data(#"{"id":"a2","ts":"2026-12-23T01:01:00Z","from":"human","to":[],"kind":"answer","question":"q1","text":"Yes","note":"Only on Friday"}"#.utf8))
        #expect(answerWithNote.content == .answer(question: "q1", text: "Yes", note: "Only on Friday"))
        #expect(try CompanionFixtures.json(answerWithNote) == .object([
            "id": .string("a2"), "ts": .string("2026-12-23T01:01:00Z"), "from": .string("human"), "to": .array([]),
            "kind": .string("answer"), "question": .string("q1"), "text": .string("Yes"), "note": .string("Only on Friday")
        ]))

        // FeedContent.Ask optional replaces/reason/outcome are omitted when nil while choices stays nullable.
        let bareAsk = try decoder.decode(Companion.FeedEntry.self, from: Data(#"{"id":"k0","ts":"2026-12-23T01:02:00Z","from":"qa","to":[],"kind":"ask","question":"q0","prompt":"Free?","choices":null}"#.utf8))
        #expect(bareAsk.content == .ask(question: "q0", prompt: "Free?", choices: nil, replaces: nil, reason: nil, outcome: nil))
        #expect(try CompanionFixtures.json(bareAsk) == .object([
            "id": .string("k0"), "ts": .string("2026-12-23T01:02:00Z"), "from": .string("qa"), "to": .array([]),
            "kind": .string("ask"), "question": .string("q0"), "prompt": .string("Free?"), "choices": .null
        ]))

        // QuestionOutcome variants + .unknown forward-compatibility fallback.
        let outcomeCases: [(String, Companion.QuestionOutcome)] = [
            (#"{"kind":"answered","choice":"Approve"}"#, .answered(choice: "Approve", note: nil)),
            (#"{"kind":"answered","choice":"Approve","note":"After QA"}"#, .answered(choice: "Approve", note: "After QA")),
            (#"{"kind":"dismissed"}"#, .dismissed),
            (#"{"kind":"withdrawn","reason":"No longer blocked"}"#, .withdrawn(reason: "No longer blocked")),
            (#"{"kind":"replaced","replacement":"q2","reason":"Narrowed scope"}"#, .replaced(replacement: "q2", reason: "Narrowed scope")),
            (#"{"kind":"expired","at":"2026-12-23T02:00:00Z"}"#, .unknown(.object(["kind": .string("expired"), "at": .string("2026-12-23T02:00:00Z")])))
        ]
        for (raw, expected) in outcomeCases {
            let decoded = try decoder.decode(Companion.QuestionOutcome.self, from: Data(raw.utf8))
            #expect(decoded == expected)
            let expectedJSON = try decoder.decode(JSONValue.self, from: Data(raw.utf8))
            #expect(try CompanionFixtures.json(decoded) == expectedJSON)
        }

        let replacingAsk = try decoder.decode(Companion.FeedEntry.self, from: Data(#"{"id":"k2","ts":"2026-12-23T01:03:00Z","from":"qa","to":[],"kind":"ask","question":"q2","prompt":"Updated?","choices":["A","B"],"replaces":"q1","reason":"Narrowed","outcome":{"kind":"answered","choice":"A","note":"Ship"}}"#.utf8))
        #expect(replacingAsk.content == .ask(
            question: "q2",
            prompt: "Updated?",
            choices: ["A", "B"],
            replaces: "q1",
            reason: "Narrowed",
            outcome: .answered(choice: "A", note: "Ship")
        ))
        #expect(try CompanionFixtures.json(replacingAsk) == .object([
            "id": .string("k2"), "ts": .string("2026-12-23T01:03:00Z"), "from": .string("qa"), "to": .array([]),
            "kind": .string("ask"), "question": .string("q2"), "prompt": .string("Updated?"),
            "choices": .array([.string("A"), .string("B")]), "replaces": .string("q1"), "reason": .string("Narrowed"),
            "outcome": .object(["kind": .string("answered"), "choice": .string("A"), "note": .string("Ship")])
        ]))

        // FeedContent.QuestionUpdate known statuses + unknown status fallback.
        let dismissedUpdate = try decoder.decode(Companion.FeedEntry.self, from: Data(#"{"id":"u1","ts":"2026-12-23T01:04:00Z","from":"human","to":[],"kind":"questionUpdate","question":"q1","status":"dismissed","asker":"qa","prompt":"Install?"}"#.utf8))
        #expect(dismissedUpdate.content == .questionUpdate(question: "q1", status: WireValue(.dismissed), reason: nil, asker: "qa", prompt: "Install?"))
        #expect(try CompanionFixtures.json(dismissedUpdate) == .object([
            "id": .string("u1"), "ts": .string("2026-12-23T01:04:00Z"), "from": .string("human"), "to": .array([]),
            "kind": .string("questionUpdate"), "question": .string("q1"), "status": .string("dismissed"),
            "asker": .string("qa"), "prompt": .string("Install?")
        ]))

        let withdrawnUpdate = try decoder.decode(Companion.FeedEntry.self, from: Data(#"{"id":"u2","ts":"2026-12-23T01:05:00Z","from":"qa","to":[],"kind":"questionUpdate","question":"q1","status":"withdrawn","reason":"Cached"}"#.utf8))
        #expect(withdrawnUpdate.content == .questionUpdate(question: "q1", status: WireValue(.withdrawn), reason: "Cached", asker: nil, prompt: nil))
        #expect(try CompanionFixtures.json(withdrawnUpdate) == .object([
            "id": .string("u2"), "ts": .string("2026-12-23T01:05:00Z"), "from": .string("qa"), "to": .array([]),
            "kind": .string("questionUpdate"), "question": .string("q1"), "status": .string("withdrawn"), "reason": .string("Cached")
        ]))

        let futureUpdate = try decoder.decode(Companion.FeedEntry.self, from: Data(#"{"id":"u3","ts":"2026-12-23T01:06:00Z","from":"human","to":[],"kind":"questionUpdate","question":"q1","status":"snoozed"}"#.utf8))
        if case .questionUpdate(let q, let status, let reason, let asker, let prompt) = futureUpdate.content {
            #expect(q == "q1" && status.rawValue == "snoozed" && status.effective == .unknown)
            #expect(reason == nil && asker == nil && prompt == nil)
        } else {
            Issue.record("Expected questionUpdate for unknown status")
        }
        #expect(try CompanionFixtures.json(futureUpdate) == .object([
            "id": .string("u3"), "ts": .string("2026-12-23T01:06:00Z"), "from": .string("human"), "to": .array([]),
            "kind": .string("questionUpdate"), "question": .string("q1"), "status": .string("snoozed")
        ]))

        // dismissQuestion & reopenQuestion client requests.
        let dismissReq = Companion.ClientMessage.dismissQuestion(.init(id: 71, mission: "m1", question: "q1"))
        let reopenReq = Companion.ClientMessage.reopenQuestion(.init(id: 72, mission: "m1", question: "q1"))
        #expect(dismissReq.requestName == "dismissQuestion")
        #expect(reopenReq.requestName == "reopenQuestion")
        let dismissJSON = try CompanionFixtures.json(dismissReq)
        let reopenJSON = try CompanionFixtures.json(reopenReq)
        #expect(dismissJSON == .object(["type": .string("dismissQuestion"), "id": .integer(71), "mission": .string("m1"), "question": .string("q1")]))
        #expect(reopenJSON == .object(["type": .string("reopenQuestion"), "id": .integer(72), "mission": .string("m1"), "question": .string("q1")]))
        #expect(try dismissJSON.decode(Companion.ClientMessage.self) == dismissReq)
        #expect(try reopenJSON.decode(Companion.ClientMessage.self) == reopenReq)
    }
}

extension CompanionContractTests {
    @Test func photoFeaturesAndTypedResults() throws {
        let cases: [(Set<String>, Set<String>)] = [
            (["post"], ["post"]),
            (["upload", "terminalPasteUploads"], ["upload_start", "upload_cancel", "upload_chunk", "terminal_paste_uploads"]),
            (["postAttachments"], ["attachment_fetch"]),
            (["postAttachments", "post", "upload"], ["post", "post_uploads", "attachment_fetch", "upload_start", "upload_cancel", "upload_chunk"]),
            (["postAttachments", "post", "upload", "terminalPasteUploads"], ["post", "post_uploads", "attachment_fetch", "upload_start", "upload_cancel", "upload_chunk", "terminal_paste_uploads"])
        ]
        for (features, allowed) in cases {
            for name in cases.last!.1 {
                let message = try CompanionFixtures.client(name)
                #expect(message.supported(by: features) == allowed.contains(name))
                #expect(message.uploadTimeout == (name != "attachment_fetch" && name != "post"))
            }
        }
        func roundTrip<T: Codable>(_ name: String, _ type: T.Type) throws {
            guard case .result(let message) = try CompanionFixtures.host(name) else { Issue.record("Missing result"); return }
            #expect(try CompanionFixtures.json(message.result.decode(type)) == message.result)
        }
        try roundTrip("result_upload_start", Companion.UploadStartResult.self)
        try roundTrip("result_terminal_paste_uploads", Companion.TerminalPasteUploadsResult.self)
        try roundTrip("result_attachment_fetch", Companion.AttachmentFetchResult.self)
    }
}
