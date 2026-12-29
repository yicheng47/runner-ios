import Foundation

extension Companion {
    struct Hello: Codable, Equatable, Sendable {
        var versions: [UInt32]
        var client: String
        var build: String

        static func ios(build: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0") -> Self {
            Self(versions: [1], client: "ios", build: build)
        }
    }
    struct Welcome: Codable, Equatable, Sendable {
        var version: UInt32
        var name: String
        var runnerVersion: String
        var platform: String
        var features: [String]
        // Local channel identity travels with this welcome, never on the wire.
        var channelGeneration: UInt64 = 0
        var lan: DirectEndpoint?
        var tailscale: DirectEndpoint?
        private enum CodingKeys: String, CodingKey { case version, name, runnerVersion, platform, features, lan, tailscale }
        init(
            version: UInt32,
            name: String,
            runnerVersion: String,
            platform: String,
            features: [String],
            lan: DirectEndpoint? = nil,
            tailscale: DirectEndpoint? = nil
        ) {
            self.version = version
            self.name = name
            self.runnerVersion = runnerVersion
            self.platform = platform
            self.features = features
            self.lan = lan
            self.tailscale = tailscale
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = try c.decode(UInt32.self, forKey: .version)
            name = try c.decode(String.self, forKey: .name)
            runnerVersion = try c.decode(String.self, forKey: .runnerVersion)
            platform = try c.decode(String.self, forKey: .platform)
            features = c.contains(.features) ? try c.decode([String].self, forKey: .features) : []
            lan = try c.decodeIfPresent(DirectEndpoint.self, forKey: .lan)
            tailscale = try c.decodeIfPresent(DirectEndpoint.self, forKey: .tailscale)
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(version, forKey: .version)
            try c.encode(name, forKey: .name)
            try c.encode(runnerVersion, forKey: .runnerVersion)
            try c.encode(platform, forKey: .platform)
            try c.encode(features, forKey: .features)
            try c.encodeIfPresent(lan, forKey: .lan)
            try c.encodeIfPresent(tailscale, forKey: .tailscale)
        }
        func supports(_ request: String) -> Bool { features.contains(request) }
    }
    struct Closing: Codable, Equatable, Sendable {
        var reason: WireValue<ClosingReason>
    }
    struct OverviewRequest: Codable, Equatable, Sendable { var id: UInt64 }
    struct CrewRequest: Codable, Equatable, Sendable { var id: UInt64; var crew: String }
    struct RoleRequest: Codable, Equatable, Sendable { var id: UInt64; var role: String }
    struct PingRequest: Codable, Equatable, Sendable { var id: UInt64 }
    struct Pong: Codable, Equatable, Sendable { var id: UInt64 }
    struct StartChatRequest: Codable, Equatable, Sendable {
        var id: UInt64
        @WireOptional var role: String?
        @WireOptional var runtime: String?
        @WireOptional var model: String?
        @WireOptional var effort: String?
        @WireOptional var speed: String?
        @WireOptional var project: String?
        @WireOptional var cwd: String?
        var cols: UInt16; var rows: UInt16
    }
    struct StartShellRequest: Codable, Equatable, Sendable {
        var id: UInt64
        @WireOptional var project: String?
        @WireOptional var cwd: String?
        var cols: UInt16; var rows: UInt16
    }
    struct StartMissionRequest: Codable, Equatable, Sendable {
        var id: UInt64; var crew: String
        @WireOptional var project: String?
        var title: String
        @WireOptional var goal: String?
        @WireOptional var cwd: String?
        var cols: UInt16; var rows: UInt16
    }
    struct MissionResult: Codable, Equatable, Sendable { var mission: String }
    struct FeedRequest: Codable, Equatable, Sendable {
        var id: UInt64
        var mission: String
        @WireOptional var before: String?
        var limit: UInt32
    }
    struct MissionRequest: Codable, Equatable, Sendable { var id: UInt64; var mission: String }
    struct ResumeMissionRequest: Codable, Equatable, Sendable { var id: UInt64; var mission: String; var cols: UInt16; var rows: UInt16 }
    struct LinkMissionRequest: Codable, Equatable, Sendable { var id: UInt64; var mission: String; var session: String }
    struct UnlinkMissionRequest: Codable, Equatable, Sendable { var id: UInt64; var mission: String }
    struct ResumeMissionResult: Codable, Equatable, Sendable { var mission: String; var sessions: [String] }
    struct AnswerRequest: Codable, Equatable, Sendable {
        var id: UInt64; var mission: String; var question: String; var text: String
    }
    struct QuestionRequest: Codable, Equatable, Sendable {
        var id: UInt64; var mission: String; var question: String
    }
    struct PostRequest: Codable, Equatable, Sendable {
        var id: UInt64; var mission: String; var to: [String]; var text: String
        var uploads: [String]? = nil
    }
    struct AttachRequest: Codable, Equatable, Sendable {
        var id: UInt64
        var session: String
        var cols: UInt16
        var rows: UInt16
        var control: WireValue<ControlMode>
        @WireOptional var history: UInt32?
        var resume: UInt64?
        var historyLines: UInt32 { history ?? 1_000 }
        var clampedSize: (UInt16, UInt16) { (min(512, max(20, cols)), min(256, max(8, rows))) }

        private enum CodingKeys: String, CodingKey { case id, session, cols, rows, control, history, resume }

        init(
            id: UInt64,
            session: String,
            cols: UInt16,
            rows: UInt16,
            control: WireValue<ControlMode>,
            history: UInt32? = nil,
            resume: UInt64? = nil
        ) {
            self.id = id
            self.session = session
            self.cols = cols
            self.rows = rows
            self.control = control
            self.history = history
            self.resume = resume
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(UInt64.self, forKey: .id)
            session = try c.decode(String.self, forKey: .session)
            cols = try c.decode(UInt16.self, forKey: .cols)
            rows = try c.decode(UInt16.self, forKey: .rows)
            control = try c.decode(WireValue<ControlMode>.self, forKey: .control)
            _history = try c.decode(WireOptional<UInt32>.self, forKey: .history)
            resume = try c.decodeIfPresent(UInt64.self, forKey: .resume)
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id)
            try c.encode(session, forKey: .session)
            try c.encode(cols, forKey: .cols)
            try c.encode(rows, forKey: .rows)
            try c.encode(control, forKey: .control)
            try c.encode(_history, forKey: .history)
            try c.encodeIfPresent(resume, forKey: .resume)
        }
    }
    struct InputRequest: Codable, Equatable, Sendable { var id: UInt64; var session: String; var data: TerminalBytes }
    struct ViewportRequest: Codable, Equatable, Sendable {
        var id: UInt64; var session: String; var cols: UInt16; var rows: UInt16
        var clampedSize: (UInt16, UInt16) { (min(512, max(20, cols)), min(256, max(8, rows))) }
    }
    struct SessionRequest: Codable, Equatable, Sendable { var id: UInt64; var session: String }
    struct ForkRequest: Codable, Equatable, Sendable {
        var id: UInt64; var session: String
        @WireOptional var title: String?
        var cols: UInt16; var rows: UInt16
    }
    struct ActionTarget: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable { case session, tab, mission, project }
        var kind: Kind; var id: String
    }
    struct TargetRequest: Codable, Equatable, Sendable { var id: UInt64; var target: ActionTarget }
    struct RenameRequest: Codable, Equatable, Sendable { var id: UInt64; var target: ActionTarget; var name: String }
    struct PinRequest: Codable, Equatable, Sendable { var id: UInt64; var target: ActionTarget; var pinned: Bool }
    struct MoveRequest: Codable, Equatable, Sendable {
        var id: UInt64; var target: ActionTarget
        @WireOptional var project: String?
        var order: [ActionTarget]
    }
    struct LayoutRequest: Codable, Equatable, Sendable {
        var id: UInt64; var target: ActionTarget
        @WireOptional var project: String?
        var name: String; var panes: ActionPane; var shells: [String]
    }
    indirect enum ActionPane: Codable, Equatable, Sendable {
        case leaf(String, String?)
        case split(String, WireValue<SplitDirection>, [Double], ActionPane, ActionPane)
        private enum Keys: String, CodingKey { case id, session, split, sizes, a, b }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self), id = try c.decode(String.self, forKey: .id)
            if c.contains(.split) {
                self = .split(id, try c.decode(WireValue<SplitDirection>.self, forKey: .split), try c.decode([Double].self, forKey: .sizes), try c.decode(ActionPane.self, forKey: .a), try c.decode(ActionPane.self, forKey: .b))
            } else { self = .leaf(id, try c.decodeIfPresent(String.self, forKey: .session)) }
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Keys.self)
            switch self {
            case .leaf(let id, let session): try c.encode(id, forKey: .id); try c.encode(session, forKey: .session)
            case .split(let id, let split, let sizes, let a, let b):
                try c.encode(id, forKey: .id); try c.encode(split, forKey: .split); try c.encode(sizes, forKey: .sizes)
                try c.encode(a, forKey: .a); try c.encode(b, forKey: .b)
            }
        }
        var overviewPane: Pane {
            switch self {
            case .leaf(_, let session): .leaf(session)
            case .split(_, let direction, let sizes, let a, let b): .split(direction, sizes, a.overviewPane, b.overviewPane)
            }
        }
    }
    struct SessionResult: Codable, Equatable, Sendable { var session: String }
    struct CreateProjectRequest: Codable, Equatable, Sendable { var id: UInt64; var name: String; var path: String }
    struct ProjectResult: Codable, Equatable, Sendable { var project: String }
    struct DeleteProjectRequest: Codable, Equatable, Sendable { var id: UInt64; var project: String; var force: Bool }
    struct DeleteProjectResult: Codable, Equatable, Sendable { var archivedMissions: [String]; var archivedSessions: [String] }
    struct FoldersRequest: Codable, Equatable, Sendable {
        var id: UInt64
        @WireOptional var path: String?
    }
    struct FolderPage: Codable, Equatable, Sendable {
        var path: String
        @WireOptional var parent: String?
        var folders: [String]
    }
    struct ResultMessage: Codable, Equatable, Sendable { var id: UInt64; var result: JSONValue }
    struct VersionRange: Codable, Equatable, Sendable { var min: UInt32; var max: UInt32 }
    struct ErrorMessage: Codable, Equatable, Sendable {
        @WireOptional var id: UInt64?
        var code: WireValue<ErrorCode>
        var message: String
        var versions: VersionRange?
    }

    enum ClientMessage: Codable, Equatable, Sendable, CustomStringConvertible {
        var description: String { "Companion.ClientMessage([redacted])" }
        case hello(Hello), overview(OverviewRequest), feed(FeedRequest)
        case uploadStart(UploadStartRequest)
        case uploadChunk(UploadChunkRequest)
        case uploadCancel(UploadCancelRequest)
        case terminalPasteUploads(TerminalPasteUploadsRequest)
        case attachmentFetch(AttachmentFetchRequest)
        case follow(MissionRequest), unfollow(MissionRequest), answer(AnswerRequest), post(PostRequest)
        case dismissQuestion(QuestionRequest), reopenQuestion(QuestionRequest)
        case attach(AttachRequest), input(InputRequest), takeControl(ViewportRequest), viewport(ViewportRequest), detach(SessionRequest)
        case close(SessionRequest), stop(SessionRequest), markViewed(SessionRequest), resume(ViewportRequest), restart(ViewportRequest), fork(ForkRequest)
        case rename(RenameRequest), archive(TargetRequest), pin(PinRequest)
        case stopMission(MissionRequest), resumeMission(ResumeMissionRequest), linkMission(LinkMissionRequest), unlinkMission(UnlinkMissionRequest)
        case catalog(OverviewRequest), crew(CrewRequest), role(RoleRequest), startChat(StartChatRequest), startMission(StartMissionRequest), startShell(StartShellRequest), move(MoveRequest)
        case createProject(CreateProjectRequest), deleteProject(DeleteProjectRequest), folders(FoldersRequest)
        case layout(LayoutRequest)
        case ping(PingRequest)

        private enum Keys: String, CodingKey { case type }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            switch try c.decode(String.self, forKey: .type) {
            case "hello": self = .hello(try Hello(from: decoder))
            case "overview": self = .overview(try OverviewRequest(from: decoder))
            case "ping": self = .ping(try PingRequest(from: decoder))
            case "catalog": self = .catalog(try OverviewRequest(from: decoder))
            case "crew": self = .crew(try CrewRequest(from: decoder))
            case "role": self = .role(try RoleRequest(from: decoder))
            case "startChat": self = .startChat(try StartChatRequest(from: decoder))
            case "startMission": self = .startMission(try StartMissionRequest(from: decoder))
            case "startShell": self = .startShell(try StartShellRequest(from: decoder))
            case "move": self = .move(try MoveRequest(from: decoder))
            case "createProject": self = .createProject(try CreateProjectRequest(from: decoder))
            case "deleteProject": self = .deleteProject(try DeleteProjectRequest(from: decoder))
            case "folders": self = .folders(try FoldersRequest(from: decoder))
            case "layout": self = .layout(try LayoutRequest(from: decoder))
            case "feed": self = .feed(try FeedRequest(from: decoder))
            case "follow": self = .follow(try MissionRequest(from: decoder))
            case "unfollow": self = .unfollow(try MissionRequest(from: decoder))
            case "answer": self = .answer(try AnswerRequest(from: decoder))
            case "dismissQuestion": self = .dismissQuestion(try QuestionRequest(from: decoder))
            case "reopenQuestion": self = .reopenQuestion(try QuestionRequest(from: decoder))
            case "uploadStart": self = .uploadStart(try UploadStartRequest(from: decoder))
            case "uploadChunk": self = .uploadChunk(try UploadChunkRequest(from: decoder))
            case "uploadCancel": self = .uploadCancel(try UploadCancelRequest(from: decoder))
            case "terminalPasteUploads": self = .terminalPasteUploads(try TerminalPasteUploadsRequest(from: decoder))
            case "attachmentFetch": self = .attachmentFetch(try AttachmentFetchRequest(from: decoder))
            case "post": self = .post(try PostRequest(from: decoder))
            case "attach": self = .attach(try AttachRequest(from: decoder))
            case "input": self = .input(try InputRequest(from: decoder))
            case "takeControl": self = .takeControl(try ViewportRequest(from: decoder))
            case "viewport": self = .viewport(try ViewportRequest(from: decoder))
            case "detach": self = .detach(try SessionRequest(from: decoder))
            case "stopMission": self = .stopMission(try MissionRequest(from: decoder))
            case "resumeMission": self = .resumeMission(try ResumeMissionRequest(from: decoder))
            case "linkMission": self = .linkMission(try LinkMissionRequest(from: decoder))
            case "unlinkMission": self = .unlinkMission(try UnlinkMissionRequest(from: decoder))
            case "close": self = .close(try SessionRequest(from: decoder))
            case "stop": self = .stop(try SessionRequest(from: decoder))
            case "markViewed": self = .markViewed(try SessionRequest(from: decoder))
            case "resume": self = .resume(try ViewportRequest(from: decoder))
            case "restart": self = .restart(try ViewportRequest(from: decoder))
            case "fork": self = .fork(try ForkRequest(from: decoder))
            case "rename": self = .rename(try RenameRequest(from: decoder))
            case "archive": self = .archive(try TargetRequest(from: decoder))
            case "pin": self = .pin(try PinRequest(from: decoder))
            default: throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Unsupported client request")
            }
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Keys.self)
            let type: String
            switch self {
            case .hello(let v): type = "hello"; try v.encode(to: encoder)
            case .overview(let v): type = "overview"; try v.encode(to: encoder)
            case .ping(let v): type = "ping"; try v.encode(to: encoder)
            case .catalog(let v): type = "catalog"; try v.encode(to: encoder)
            case .crew(let v): type = "crew"; try v.encode(to: encoder)
            case .role(let v): type = "role"; try v.encode(to: encoder)
            case .startChat(let v): type = "startChat"; try v.encode(to: encoder)
            case .startMission(let v): type = "startMission"; try v.encode(to: encoder)
            case .startShell(let v): type = "startShell"; try v.encode(to: encoder)
            case .move(let v): type = "move"; try v.encode(to: encoder)
            case .createProject(let v): type = "createProject"; try v.encode(to: encoder)
            case .deleteProject(let v): type = "deleteProject"; try v.encode(to: encoder)
            case .folders(let v): type = "folders"; try v.encode(to: encoder)
            case .layout(let v): type = "layout"; try v.encode(to: encoder)
            case .feed(let v): type = "feed"; try v.encode(to: encoder)
            case .follow(let v): type = "follow"; try v.encode(to: encoder)
            case .unfollow(let v): type = "unfollow"; try v.encode(to: encoder)
            case .answer(let v): type = "answer"; try v.encode(to: encoder)
            case .dismissQuestion(let v): type = "dismissQuestion"; try v.encode(to: encoder)
            case .reopenQuestion(let v): type = "reopenQuestion"; try v.encode(to: encoder)
            case .uploadStart(let v): type = "uploadStart"; try v.encode(to: encoder)
            case .uploadChunk(let v): type = "uploadChunk"; try v.encode(to: encoder)
            case .uploadCancel(let v): type = "uploadCancel"; try v.encode(to: encoder)
            case .terminalPasteUploads(let v): type = "terminalPasteUploads"; try v.encode(to: encoder)
            case .attachmentFetch(let v): type = "attachmentFetch"; try v.encode(to: encoder)
            case .post(let v): type = "post"; try v.encode(to: encoder)
            case .attach(let v): type = "attach"; try v.encode(to: encoder)
            case .input(let v): type = "input"; try v.encode(to: encoder)
            case .takeControl(let v): type = "takeControl"; try v.encode(to: encoder)
            case .viewport(let v): type = "viewport"; try v.encode(to: encoder)
            case .detach(let v): type = "detach"; try v.encode(to: encoder)
            case .stopMission(let v): type = "stopMission"; try v.encode(to: encoder)
            case .resumeMission(let v): type = "resumeMission"; try v.encode(to: encoder)
            case .linkMission(let v): type = "linkMission"; try v.encode(to: encoder)
            case .unlinkMission(let v): type = "unlinkMission"; try v.encode(to: encoder)
            case .close(let v): type = "close"; try v.encode(to: encoder)
            case .stop(let v): type = "stop"; try v.encode(to: encoder)
            case .markViewed(let v): type = "markViewed"; try v.encode(to: encoder)
            case .resume(let v): type = "resume"; try v.encode(to: encoder)
            case .restart(let v): type = "restart"; try v.encode(to: encoder)
            case .fork(let v): type = "fork"; try v.encode(to: encoder)
            case .rename(let v): type = "rename"; try v.encode(to: encoder)
            case .archive(let v): type = "archive"; try v.encode(to: encoder)
            case .pin(let v): type = "pin"; try v.encode(to: encoder)
            }
            try c.encode(type, forKey: .type)
        }
    }

    enum HostMessage: Codable, Equatable, Sendable, CustomStringConvertible {
        var description: String { "Companion.HostMessage([redacted])" }
        case welcome(Welcome), pong(Pong), result(ResultMessage), error(ErrorMessage), overview(Overview), status(StatusPush)
        case feedAppended(FeedAppended), snapshot(Snapshot), output(Output), resized(Resized), closed(Closed), closing(Closing)
        case unknown(JSONValue)

        private enum Keys: String, CodingKey { case type }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            switch try c.decode(String.self, forKey: .type) {
            case "welcome": self = .welcome(try Welcome(from: decoder))
            case "pong": self = .pong(try Pong(from: decoder))
            case "result": self = .result(try ResultMessage(from: decoder))
            case "error": self = .error(try ErrorMessage(from: decoder))
            case "overview": self = .overview(try Overview(from: decoder))
            case "status": self = .status(try StatusPush(from: decoder))
            case "feedAppended": self = .feedAppended(try FeedAppended(from: decoder))
            case "snapshot": self = .snapshot(try Snapshot(from: decoder))
            case "output": self = .output(try Output(from: decoder))
            case "resized": self = .resized(try Resized(from: decoder))
            case "closed": self = .closed(try Closed(from: decoder))
            case "closing": self = .closing(try Closing(from: decoder))
            default: self = .unknown(try JSONValue(from: decoder))
            }
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Keys.self)
            let type: String
            switch self {
            case .welcome(let v): type = "welcome"; try v.encode(to: encoder)
            case .pong(let v): type = "pong"; try v.encode(to: encoder)
            case .result(let v): type = "result"; try v.encode(to: encoder)
            case .error(let v): type = "error"; try v.encode(to: encoder)
            case .overview(let v): type = "overview"; try v.encode(to: encoder)
            case .status(let v): type = "status"; try v.encode(to: encoder)
            case .feedAppended(let v): type = "feedAppended"; try v.encode(to: encoder)
            case .snapshot(let v): type = "snapshot"; try v.encode(to: encoder)
            case .output(let v): type = "output"; try v.encode(to: encoder)
            case .resized(let v): type = "resized"; try v.encode(to: encoder)
            case .closed(let v): type = "closed"; try v.encode(to: encoder)
            case .closing(let v): type = "closing"; try v.encode(to: encoder)
            case .unknown(let v): try v.encode(to: encoder); return
            }
            try c.encode(type, forKey: .type)
        }
    }
}
