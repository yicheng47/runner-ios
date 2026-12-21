import Darwin
import Foundation
import GhosttyTerminal
import os
import QuartzCore
import SwiftUI
import Testing
import UIKit
@testable import Runner

private struct ReplayMemorySample: Sendable {
    let physFootprintBytes: UInt64
    let residentBytes: UInt64
    let internalBytes: UInt64
    let compressedBytes: UInt64

    var physMiB: Double { Double(physFootprintBytes) / 1_048_576.0 }
    var rssMiB: Double { Double(residentBytes) / 1_048_576.0 }
    var internalMiB: Double { Double(internalBytes) / 1_048_576.0 }
    var compressedMiB: Double { Double(compressedBytes) / 1_048_576.0 }

    static func current() -> ReplayMemorySample {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else {
            return ReplayMemorySample(physFootprintBytes: 0, residentBytes: 0, internalBytes: 0, compressedBytes: 0)
        }
        return ReplayMemorySample(
            physFootprintBytes: info.phys_footprint,
            residentBytes: info.resident_size,
            internalBytes: info.`internal`,
            compressedBytes: info.compressed
        )
    }
}

private func pumpMainRunLoopOnce(seconds: CFTimeInterval = 0.005) {
    _ = CFRunLoopRunInMode(.defaultMode, seconds, true)
}

@MainActor
private final class WeakBox<T: AnyObject> {
    weak var value: T?
    init(_ value: T) { self.value = value }
}

private enum SyntheticTerminalPayload {
    static let snapshotChunkBytes = 32 * 1024
    static let outputChunkBytes = 8 * 1024

    /// Builds a deterministic, non-zero, valid UTF-8/VT100 terminal byte chunk unique to `(sessionIndex, chunkIndex)`.
    /// Scoped per call so the caller can drop the temporary `Data` immediately after delivery.
    static func makeChunk(sessionIndex: Int, chunkIndex: Int, byteCount: Int) -> Data {
        guard byteCount > 0 else { return Data() }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(byteCount)
        var line = 0
        while bytes.count < byteCount {
            let available = byteCount - bytes.count
            let color = 31 + ((sessionIndex + chunkIndex + line) % 6)
            let prefix = "\u{1B}[\(color)m[s\(String(format: "%02d", sessionIndex)):c\(String(format: "%03d", chunkIndex)):l\(String(format: "%04d", line))]\u{1B}[0m "
            let prefixBytes = Array(prefix.utf8)
            if available <= prefixBytes.count + 2 {
                if available >= 2 {
                    let fill = available - 2
                    for offset in 0..<fill {
                        bytes.append(UInt8(65 + ((sessionIndex + chunkIndex + line + offset) % 26)))
                    }
                    bytes.append(13) // \r
                    bytes.append(10) // \n
                } else {
                    bytes.append(10) // \n
                }
                break
            }
            bytes.append(contentsOf: prefixBytes)
            let remaining = byteCount - bytes.count
            let bodyLen = min(48, remaining - 2)
            let bodyChar = UInt8(65 + ((sessionIndex * 7 + chunkIndex * 3 + line) % 26))
            for offset in 0..<bodyLen {
                let c = UInt8(65 + ((Int(bodyChar - 65) + offset) % 26))
                bytes.append(c)
            }
            bytes.append(13) // \r
            bytes.append(10) // \n
            line += 1
        }
        return Data(bytes)
    }

    static func makeSnapshot(session: String, seq: UInt64, cols: UInt16, rows: UInt16, data: Data, more: Bool) throws -> Companion.Snapshot {
        // Construct via JSONValue using Companion.Snapshot's Decodable conformance without retaining any shared template buffer.
        let json: JSONValue = .object([
            "session": .string(session),
            "seq": .unsigned(seq),
            "cols": .unsigned(UInt64(cols)),
            "rows": .unsigned(UInt64(rows)),
            "data": .string(data.base64EncodedString()),
            "more": .bool(more),
            "unfinishedLen": .unsigned(0)
        ])
        return try json.decode(Companion.Snapshot.self)
    }
}

/// Zero-transcript-retention connection used for memory profiling: it never retains terminal output in mock storage,
/// ensuring all retained terminal bytes belong solely to `HostStore`, `TerminalSession` and `GhosttyTerminalView`.
private actor ReplayBenchmarkConnection: CompanionConnection {
    private var overview: Companion.Overview
    private let features: [String]
    private var deliver: (@Sendable (HostEvent) async -> Void)?
    private var lifetime: CheckedContinuation<Void, Never>?
    private var stopped = false
    private var generation = 0
    private var nextID: UInt64 = 1
    private var seqBySession: [String: UInt64] = [:]

    init(overview: Companion.Overview, features: [String] = MockConnection.features + ["terminalResume"]) {
        self.overview = overview
        self.features = features
    }

    func run(
        secret: PairingSecret?,
        pairing: PairedComputer?,
        name: String,
        fingerprint: String,
        deliver: @escaping @Sendable (HostEvent) async -> Void
    ) async {
        generation += 1
        let token = generation
        stopped = false
        self.deliver = deliver
        let welcome = Companion.Welcome(
            version: 1,
            name: "Bench Mac",
            runnerVersion: "0.24.0",
            platform: "macos",
            features: features
        )
        await deliver(.route(.relay, nil))
        guard !stopped, token == generation else { return }
        await deliver(.state(.connected))
        guard !stopped, token == generation else { return }
        await push(.welcome(welcome), token: token)
        guard !stopped, token == generation else { return }
        await withCheckedContinuation { lifetime = $0 }
    }

    func stop(detaching: [String]) async {
        generation += 1
        stopped = true
        deliver = nil
        lifetime?.resume()
        lifetime = nil
    }

    func request(_ make: @Sendable (UInt64) -> Companion.ClientMessage) async throws -> JSONValue {
        let id = nextID
        nextID += 1
        let message = make(id)
        let token = generation
        guard !stopped, deliver != nil else { throw RouteFailure(state: .disconnected) }
        switch message {
        case .overview:
            return try CompanionFixtures.json(overview)
        case .catalog:
            let catalog = Companion.Catalog(
                roles: [],
                runtimes: [],
                accounts: [],
                activeAccount: "default",
                crews: [],
                projects: overview.projects.map { .init(id: $0.id, name: $0.name, path: "/Users/demo/\($0.id)") },
                recentFolders: []
            )
            return try CompanionFixtures.json(catalog)
        case .attach(let req):
            if overview.sessions[req.session]?.status.effective == .stopped {
                throw ServiceFailure(code: "notRunning", message: "The session has no live terminal.")
            }
            return req.resume != nil ? .object(["resumed": .bool(true)]) : .object([:])
        case .stop(let req):
            overview.sessions[req.session]?.status = WireValue(.stopped)
            overview.sessions[req.session]?.reason = nil
            await push(.closed(.init(session: req.session, reason: WireValue(.stopped))), token: token)
            await push(.overview(overview), token: token)
            return .object([:])
        case .resume(let req):
            overview.sessions[req.session]?.status = WireValue(.working)
            overview.sessions[req.session]?.reason = nil
            await push(.overview(overview), token: token)
            return try CompanionFixtures.json(Companion.SessionResult(session: req.session))
        case .close(let req):
            overview.sessions.removeValue(forKey: req.session)
            for idx in overview.tabs.indices {
                overview.tabs[idx].shells.removeAll { $0 == req.session }
                if let pruned = overview.tabs[idx].panes.pruning(req.session) {
                    overview.tabs[idx].panes = pruned
                } else {
                    overview.tabs[idx].panes = .leaf(nil)
                }
            }
            overview.tabs.removeAll { $0.panes.sessionIDs.isEmpty && $0.shells.isEmpty }
            await push(.closed(.init(session: req.session, reason: WireValue(.exited))), token: token)
            await push(.overview(overview), token: token)
            return .object([:])
        case .archive(let req):
            var sessionsToRemove: [String] = []
            if req.target.kind == .mission {
                if let mission = overview.missions.first(where: { $0.id == req.target.id }) {
                    sessionsToRemove = mission.members.map(\.session) + mission.shells
                }
                overview.missions.removeAll { $0.id == req.target.id }
            } else {
                sessionsToRemove = [req.target.id]
            }
            for s in sessionsToRemove {
                overview.sessions.removeValue(forKey: s)
                for idx in overview.tabs.indices {
                    if let pruned = overview.tabs[idx].panes.pruning(s) {
                        overview.tabs[idx].panes = pruned
                    } else {
                        overview.tabs[idx].panes = .leaf(nil)
                    }
                }
                await push(.closed(.init(session: s, reason: WireValue(.archived))), token: token)
            }
            overview.tabs.removeAll { $0.panes.sessionIDs.isEmpty && $0.shells.isEmpty }
            await push(.overview(overview), token: token)
            return .object([:])
        case .detach, .viewport, .takeControl, .input, .markViewed, .follow, .unfollow:
            return .object([:])
        default:
            return .object([:])
        }
    }

    func removeSessionsFromOverviewOnly(_ sessionIDs: [String]) async {
        let token = generation
        let idSet = Set(sessionIDs)
        for id in sessionIDs {
            overview.sessions.removeValue(forKey: id)
        }
        for idx in overview.tabs.indices {
            overview.tabs[idx].shells.removeAll { idSet.contains($0) }
            for id in sessionIDs {
                if let pruned = overview.tabs[idx].panes.pruning(id) {
                    overview.tabs[idx].panes = pruned
                } else {
                    overview.tabs[idx].panes = .leaf(nil)
                }
            }
        }
        overview.tabs.removeAll { $0.panes.sessionIDs.isEmpty && $0.shells.isEmpty }
        overview.missions.removeAll { mission in
            mission.members.allSatisfy { idSet.contains($0.session) }
        }
        await push(.overview(overview), token: token)
    }

    /// Streams synthetic snapshot chunks + incremental output chunks directly into `HostStore` without storing them in the mock.
    /// Does NOT wait on `applied.wait()` when `awaitApplied` is false, allowing measurement BEFORE output consumption.
    func deliverSyntheticPayload(
        session: String,
        sessionIndex: Int,
        snapshotBytes: Int,
        outputBytes: Int,
        cols: UInt16 = 80,
        rows: UInt16 = 24,
        controller: Companion.Controller = .you,
        awaitApplied: Bool = false
    ) async throws {
        guard let deliver, !stopped else { return }
        var seq = (seqBySession[session] ?? 0) + 1
        seqBySession[session] = seq

        // Deliver snapshot in 32 KiB chunks.
        let snapTotal = max(1, snapshotBytes)
        var sent = 0
        var chunkIndex = 0
        while sent < snapTotal {
            let size = min(SyntheticTerminalPayload.snapshotChunkBytes, snapTotal - sent)
            let more = (sent + size) < snapTotal
            let snapshot: Companion.Snapshot = try autoreleasepool {
                let data = SyntheticTerminalPayload.makeChunk(sessionIndex: sessionIndex, chunkIndex: chunkIndex, byteCount: size)
                return try SyntheticTerminalPayload.makeSnapshot(session: session, seq: seq, cols: cols, rows: rows, data: data, more: more)
            }
            let applied = AppliedMessage()
            await deliver(.message(.snapshot(snapshot), applied))
            if awaitApplied { await applied.wait() }
            sent += size
            chunkIndex += 1
        }
        let resizeApplied = AppliedMessage()
        await deliver(.message(.resized(.init(session: session, seq: seq, cols: cols, rows: rows, controller: controller)), resizeApplied))
        if awaitApplied { await resizeApplied.wait() }

        // Deliver incremental output in 8 KiB chunks.
        var outSent = 0
        while outSent < outputBytes {
            let size = min(SyntheticTerminalPayload.outputChunkBytes, outputBytes - outSent)
            seq += 1
            seqBySession[session] = seq
            let message: Companion.HostMessage = autoreleasepool {
                let data = SyntheticTerminalPayload.makeChunk(sessionIndex: sessionIndex, chunkIndex: chunkIndex, byteCount: size)
                return .output(.init(session: session, seq: seq, data: .init(data)))
            }
            let applied = AppliedMessage()
            await deliver(.message(message, applied))
            if awaitApplied { await applied.wait() }
            outSent += size
            chunkIndex += 1
        }
    }

    func pushClosed(session: String, reason: Companion.ClosedReason) async {
        await push(.closed(.init(session: session, reason: WireValue(reason))), token: generation)
    }

    private func push(_ message: Companion.HostMessage, token: Int) async {
        guard token == generation, !stopped, let deliver else { return }
        let applied = AppliedMessage()
        await deliver(.message(message, applied))
        await applied.wait()
    }
}

@MainActor
private final class RenderedTerminalRig {
    let coordinator: GhosttyTerminalView.Coordinator
    let viewport: GhosttyViewport
    private let window: UIWindow
    private var service: TerminalSession?

    init(service: TerminalSession, visible: Bool) {
        self.service = service
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 640))
        self.window = window
        let coordinator = GhosttyTerminalView.Coordinator(service: service)
        self.coordinator = coordinator
        let viewport = coordinator.makeViewport(fontSize: 12)
        self.viewport = viewport
        viewport.frame = window.bounds
        let vc = UIViewController()
        window.rootViewController = vc
        vc.view.addSubview(viewport)
        coordinator.update(fontSize: 12, visible: visible, onGrid: { _ in })
        window.isHidden = false
        viewport.setNeedsLayout()
        viewport.layoutIfNeeded()
    }

    func setVisible(_ visible: Bool) {
        coordinator.update(fontSize: 12, visible: visible, onGrid: { _ in })
    }

    func flush(timeout: Duration = .seconds(5)) async {
        guard let service else { return }
        let deadline = ContinuousClock.now + timeout
        repeat {
            coordinator.applyOutput()
            try? await Task.sleep(for: .milliseconds(10))
            if service.output.isEmpty, coordinator.revision == service.revision, coordinator.session.readViewportText() != nil {
                break
            }
        } while ContinuousClock.now < deadline
    }

    var text: String { coordinator.session.readViewportText() ?? "" }

    func close(detaching: Bool = false) async {
        coordinator.close()
        viewport.removeFromSuperview()
        window.isHidden = true
        window.rootViewController = nil
        if detaching, let service {
            service.detach()
            await service.drainCommands()
        }
        service = nil
    }
}

private enum SessionCategory: String, CaseIterable {
    case activeAttached = "active_attached"
    case splitPane = "split_pane"
    case missionTab = "mission_tab"
    case activeDetached = "active_detached"
    case stoppedResumable = "stopped_resumable"
    case permanentlyClosed = "permanently_closed"
}

@MainActor
private final class ReplayMetricsTracker {
    private var sessions: [(id: String, category: SessionCategory, box: WeakBox<TerminalSession>)] = []
    private var renderers: [WeakBox<GhosttyTerminalView.Coordinator>] = []

    func track(_ session: TerminalSession, category: SessionCategory) {
        if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[idx] = (session.id, category, WeakBox(session))
        } else {
            sessions.append((session.id, category, WeakBox(session)))
        }
    }

    func liveSession(_ id: String) -> TerminalSession? {
        sessions.first(where: { $0.id == id })?.box.value
    }

    func setCategory(_ id: String, to category: SessionCategory) {
        if let idx = sessions.firstIndex(where: { $0.id == id }) {
            sessions[idx].category = category
        }
    }

    func trackRenderer(_ coordinator: GhosttyTerminalView.Coordinator) {
        renderers.append(WeakBox(coordinator))
    }

    struct Snapshot {
        let stage: String
        let aliveSessions: Int
        let aliveRenderers: Int
        let byCategory: [SessionCategory: Int]
        let replayLogicalBytes: Int
        let replayCapacityBytes: Int
        let outputLogicalBytes: Int
        let outputCapacityBytes: Int
        let memory: ReplayMemorySample
    }

    func settleAndSample(stage: String) async -> Snapshot {
        for _ in 0..<3 {
            await Task.yield()
            pumpMainRunLoopOnce()
        }
        var aliveSessions = 0
        var byCategory: [SessionCategory: Int] = [:]
        var replayLogical = 0
        var replayCapacity = 0
        var outputLogical = 0
        var outputCapacity = 0
        for item in sessions {
            guard let s = item.box.value else { continue }
            aliveSessions += 1
            byCategory[item.category, default: 0] += 1
            replayLogical += s.replay.count
            replayCapacity += s.replay.capacity
            outputLogical += s.output.count
            outputCapacity += s.output.capacity
        }
        let aliveRenderers = renderers.reduce(0) { $0 + ($1.value != nil ? 1 : 0) }
        let memory = ReplayMemorySample.current()
        return Snapshot(
            stage: stage,
            aliveSessions: aliveSessions,
            aliveRenderers: aliveRenderers,
            byCategory: byCategory,
            replayLogicalBytes: replayLogical,
            replayCapacityBytes: replayCapacity,
            outputLogicalBytes: outputLogical,
            outputCapacityBytes: outputCapacity,
            memory: memory
        )
    }

    static func formatLine(_ s: Snapshot, baseline: Snapshot, label: String) -> String {
        let dPhys = s.memory.physMiB - baseline.memory.physMiB
        let dRss = s.memory.rssMiB - baseline.memory.rssMiB
        let replayMiB = Double(s.replayLogicalBytes) / 1_048_576.0
        let replayCapMiB = Double(s.replayCapacityBytes) / 1_048_576.0
        let outMiB = Double(s.outputLogicalBytes) / 1_048_576.0
        let outCapMiB = Double(s.outputCapacityBytes) / 1_048_576.0
        let cats = SessionCategory.allCases.compactMap { cat -> String? in
            let count = s.byCategory[cat] ?? 0
            return count > 0 ? "\(cat.rawValue)=\(count)" : nil
        }.joined(separator: ",")
        return String(
            format: "[REPLAY_MEM] label=%@ stage=%@ alive=%d renderers=%d replay_logical=%.2fMiB(%dB) replay_cap=%.2fMiB(%dB) output_logical=%.2fMiB(%dB) output_cap=%.2fMiB(%dB) phys=%.2fMiB(d=%+.2f) rss=%.2fMiB(d=%+.2f) internal=%.2fMiB compressed=%.2fMiB cats=[%@]",
            label, s.stage, s.aliveSessions, s.aliveRenderers,
            replayMiB, s.replayLogicalBytes, replayCapMiB, s.replayCapacityBytes,
            outMiB, s.outputLogicalBytes, outCapMiB, s.outputCapacityBytes,
            s.memory.physMiB, dPhys, s.memory.rssMiB, dRss,
            s.memory.internalMiB, s.memory.compressedMiB,
            cats
        )
    }
}

@Suite(.serialized)
@MainActor
struct TerminalReplayMemoryTests {
    private static func env(_ key: String) -> String? {
        let env = ProcessInfo.processInfo.environment
        return env[key] ?? env["TEST_RUNNER_\(key)"]
    }

    private static var isProfilingEnabled: Bool {
        env("REPLAY_PROFILE") == "1"
    }

    private static var selectedScenario: String {
        env("REPLAY_SCENARIO") ?? "all"
    }

    private static var profileLabel: String {
        env("REPLAY_LABEL") ?? "default"
    }

    private static var renderedPayloadKiB: Int {
        Int(env("REPLAY_RENDERED_KIB") ?? "") ?? 512
    }

    private static var isOptimizedBuild: Bool {
        var debugAssertsEnabled = false
        assert({ debugAssertsEnabled = true; return true }())
        return !debugAssertsEnabled
    }

    private func waitUntil(timeout: Duration = .seconds(3), _ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await condition(), "Timed out waiting for condition")
    }

    private func makeTwoHostEnvironment(
        overviewA: Companion.Overview,
        overviewB: Companion.Overview
    ) async throws -> (
        hosts: Hosts,
        hostA: HostStore,
        hostB: HostStore,
        connA: ReplayBenchmarkConnection,
        connB: ReplayBenchmarkConnection,
        idA: HostID,
        idB: HostID,
        cleanup: @MainActor () -> Void
    ) {
        let suite = "ReplayMem.\(UUID().uuidString)"
        let domain = "replaymem-\(UUID().uuidString.lowercased())"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let pairingA = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: MockData.macKey, name: "Host A", pairedAt: Date())
        let pairingB = PairedComputer(privateKey: Data(repeating: 2, count: 32), publicKey: MockData.pcKey, name: "Host B", pairedAt: Date())
        try keychain.saveDeviceCredential("secret")
        try keychain.saveComputer(pairingA)
        try keychain.saveComputer(pairingB)

        let idA = MockData.mac
        let idB = MockData.pc
        MockDirectory.serve([
            AccountComputer(id: idA.rawValue, relayHostID: "1", name: "Host A", info: .init(platform: "macos"), fingerprint: idA.rawValue, online: true),
            AccountComputer(id: idB.rawValue, relayHostID: "2", name: "Host B", info: .init(platform: "macos"), fingerprint: idB.rawValue, online: true),
        ], at: domain)

        let connA = ReplayBenchmarkConnection(overview: overviewA)
        let connB = ReplayBenchmarkConnection(overview: overviewB)
        let conns: [String: ReplayBenchmarkConnection] = [idA.rawValue: connA, idB.rawValue: connB]
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://\(domain).test")!, session: URLSession(configuration: config)),
            keychain: keychain,
            connectionFactory: { info, _ in conns[info.id]! }
        )
        hosts.setActive(true)
        try await waitUntil {
            hosts.computer(idA)?.state == .connected && hosts.computer(idA)?.overview != nil
        }
        let hostA = try #require(hosts.computer(idA))
        let hostB = try #require(hosts.computer(idB))
        let cleanup: @MainActor () -> Void = {
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.deleteComputer(fingerprint: idA.rawValue)
            try? keychain.deleteComputer(fingerprint: idB.rawValue)
        }
        return (hosts, hostA, hostB, connA, connB, idA, idB, cleanup)
    }

    private func buildStoreMatrixOverview(
        activeCount: Int,
        stoppedCount: Int,
        closeShellCount: Int,
        archiveChatCount: Int,
        archiveMissionSlots: Int,
        remoteClosedCount: Int
    ) -> (
        overview: Companion.Overview,
        activeIDs: [String],
        stoppedIDs: [String],
        closeShellIDs: [String],
        archiveChatIDs: [String],
        archiveMissionIDs: [String],
        remoteClosedIDs: [String]
    ) {
        var sessions: [String: Companion.Session] = [:]
        var tabs: [Companion.Tab] = []
        var missions: [Companion.Mission] = []
        var activeIDs: [String] = []
        var stoppedIDs: [String] = []
        var closeShellIDs: [String] = []
        var archiveChatIDs: [String] = []
        var archiveMissionIDs: [String] = []
        var remoteClosedIDs: [String] = []

        for i in 0..<activeCount {
            let id = String(format: "active-%02d", i)
            activeIDs.append(id)
            sessions[id] = MockData.session("Active \(i)", kind: .chat, status: .idle)
            tabs.append(MockData.tab(id, project: "proj", name: ""))
        }
        for i in 0..<stoppedCount {
            let id = String(format: "stop-%02d", i)
            stoppedIDs.append(id)
            sessions[id] = MockData.session("Stoppable \(i)", kind: .chat, status: .working)
            tabs.append(MockData.tab(id, project: "proj", name: ""))
        }
        for i in 0..<closeShellCount {
            let id = String(format: "shell-close-%02d", i)
            closeShellIDs.append(id)
            sessions[id] = MockData.session("Shell \(i)", kind: .shell, status: .working)
            tabs.append(MockData.tab(id, project: "proj", name: ""))
        }
        for i in 0..<archiveChatCount {
            let id = String(format: "chat-arch-%02d", i)
            archiveChatIDs.append(id)
            sessions[id] = MockData.session("Archive \(i)", kind: .chat, status: .idle)
            tabs.append(MockData.tab(id, project: "proj", name: ""))
        }
        if archiveMissionSlots > 0 {
            var members: [Companion.Member] = []
            for i in 0..<archiveMissionSlots {
                let id = String(format: "march-slot-%02d", i)
                archiveMissionIDs.append(id)
                sessions[id] = MockData.session("@slot\(i)", kind: .agent, runtime: "codex", status: .idle)
                members.append(.init(handle: "slot\(i)", session: id, lead: i == 0))
            }
            missions.append(.init(id: "m-arch", project: "proj", title: "Archived Mission", crew: "trio", state: WireValue(.running), pinned: false, members: members, asks: [], shells: []))
        }
        for i in 0..<remoteClosedCount {
            let id = String(format: "remote-closed-%02d", i)
            remoteClosedIDs.append(id)
            sessions[id] = MockData.session("Remote \(i)", kind: .shell, status: .working)
            tabs.append(MockData.tab(id, project: "proj", name: ""))
        }
        let overview = MockData.overview(projects: ["proj"], missions: missions, tabs: tabs, sessions: sessions)
        return (overview, activeIDs, stoppedIDs, closeShellIDs, archiveChatIDs, archiveMissionIDs, remoteClosedIDs)
    }

    private func openAndPopulateStoreSession(
        host: HostStore,
        conn: ReplayBenchmarkConnection,
        id: String,
        sessionIndex: Int,
        snapshotBytes: Int,
        outputBytes: Int,
        tracker: ReplayMetricsTracker,
        category: SessionCategory
    ) async throws {
        let terminal = host.terminal(id)
        tracker.track(terminal, category: category)
        terminal.attach(columns: 80, rows: 24)
        await terminal.drainCommands()
        try await conn.deliverSyntheticPayload(
            session: id,
            sessionIndex: sessionIndex,
            snapshotBytes: snapshotBytes,
            outputBytes: outputBytes,
            awaitApplied: false
        )
    }

    private func consumeStoreSession(tracker: ReplayMetricsTracker, id: String) {
        guard let terminal = tracker.liveSession(id) else { return }
        terminal.appliedOutput(through: terminal.outputStart + terminal.output.count)
    }

    private func detachStoreSession(tracker: ReplayMetricsTracker, id: String) async {
        guard let terminal = tracker.liveSession(id) else { return }
        terminal.detach()
        await terminal.drainCommands()
    }

    private func runStoreWorkload(
        name: String,
        activeCount: Int,
        stoppedCount: Int,
        closeShellCount: Int,
        archiveChatCount: Int,
        archiveMissionSlots: Int,
        remoteClosedCount: Int,
        payloadBytesPerSession: Int
    ) async throws {
        let snapshotBytes = (payloadBytesPerSession * 3) / 4
        let outputBytes = payloadBytesPerSession - snapshotBytes

        let matrixA = buildStoreMatrixOverview(
            activeCount: activeCount,
            stoppedCount: stoppedCount,
            closeShellCount: closeShellCount,
            archiveChatCount: archiveChatCount,
            archiveMissionSlots: archiveMissionSlots,
            remoteClosedCount: remoteClosedCount
        )
        let totalCount = activeCount + stoppedCount + closeShellCount + archiveChatCount + archiveMissionSlots + remoteClosedCount
        let matrixB = buildStoreMatrixOverview(
            activeCount: totalCount,
            stoppedCount: 0,
            closeShellCount: 0,
            archiveChatCount: 0,
            archiveMissionSlots: 0,
            remoteClosedCount: 0
        )

        let env = try await makeTwoHostEnvironment(overviewA: matrixA.overview, overviewB: matrixB.overview)
        defer { env.cleanup() }

        let tracker = ReplayMetricsTracker()
        let label = "\(Self.profileLabel):\(name):opt=\(Self.isOptimizedBuild)"
        let allIDs = matrixA.activeIDs + matrixA.stoppedIDs + matrixA.closeShellIDs + matrixA.archiveChatIDs + matrixA.archiveMissionIDs + matrixA.remoteClosedIDs

        let s0 = await tracker.settleAndSample(stage: "00_baseline")
        print(ReplayMetricsTracker.formatLine(s0, baseline: s0, label: label))

        // Stage 1: Open all N terminals and deliver snapshot + incremental output BEFORE consumption.
        for (idx, id) in allIDs.enumerated() {
            try await openAndPopulateStoreSession(
                host: env.hostA,
                conn: env.connA,
                id: id,
                sessionIndex: idx,
                snapshotBytes: snapshotBytes,
                outputBytes: outputBytes,
                tracker: tracker,
                category: .activeAttached
            )
        }
        let s1 = await tracker.settleAndSample(stage: "01_open_unconsumed")
        print(ReplayMetricsTracker.formatLine(s1, baseline: s0, label: label))
        #expect(s1.aliveSessions == allIDs.count)
        #expect(s1.replayLogicalBytes == allIDs.count * payloadBytesPerSession)
        #expect(s1.outputLogicalBytes == allIDs.count * payloadBytesPerSession)

        // Stage 2: Consume output on every session (`appliedOutput(through:)`).
        for id in allIDs {
            consumeStoreSession(tracker: tracker, id: id)
        }
        let s2 = await tracker.settleAndSample(stage: "02_after_consumed")
        print(ReplayMetricsTracker.formatLine(s2, baseline: s0, label: label))
        #expect(s2.outputLogicalBytes == 0)
        #expect(s2.replayLogicalBytes == allIDs.count * payloadBytesPerSession)

        // Stage 3: Detach all terminals (user navigated away from each).
        for id in allIDs {
            await detachStoreSession(tracker: tracker, id: id)
            tracker.setCategory(id, to: .activeDetached)
        }
        let s3 = await tracker.settleAndSample(stage: "03_after_detach")
        print(ReplayMetricsTracker.formatLine(s3, baseline: s0, label: label))

        // Stage 4: Revisit active subset (reattach -> fresh snapshot + output -> consume -> detach).
        for (idx, id) in matrixA.activeIDs.enumerated() {
            try await openAndPopulateStoreSession(
                host: env.hostA,
                conn: env.connA,
                id: id,
                sessionIndex: 1000 + idx,
                snapshotBytes: snapshotBytes,
                outputBytes: outputBytes,
                tracker: tracker,
                category: .activeAttached
            )
            consumeStoreSession(tracker: tracker, id: id)
            await detachStoreSession(tracker: tracker, id: id)
            tracker.setCategory(id, to: .activeDetached)
        }
        let s4 = await tracker.settleAndSample(stage: "04_after_revisit_active")
        print(ReplayMetricsTracker.formatLine(s4, baseline: s0, label: label))
        #expect(s4.replayLogicalBytes == allIDs.count * payloadBytesPerSession)

        // Stage 5: Stop resumable chats (remain in overview, retain replay for scrollback/resume).
        for id in matrixA.stoppedIDs {
            _ = await env.hostA.actOnChat(.stop, session: id)
            tracker.setCategory(id, to: .stoppedResumable)
        }
        let s5 = await tracker.settleAndSample(stage: "05_after_stop_resumable")
        print(ReplayMetricsTracker.formatLine(s5, baseline: s0, label: label))
        for id in matrixA.stoppedIDs {
            #expect(env.hostA.sessionStopped(id))
            #expect(env.hostA.overview?.sessions[id] != nil)
        }

        // Stage 6: Permanently close shells, archive chats, archive a mission, and remove detached sessions remotely.
        for id in matrixA.closeShellIDs {
            await env.hostA.actOnShell(.close, session: id)
            tracker.setCategory(id, to: .permanentlyClosed)
        }
        for id in matrixA.archiveChatIDs {
            _ = await env.hostA.actOnChat(.archive, session: id)
            tracker.setCategory(id, to: .permanentlyClosed)
        }
        if !matrixA.archiveMissionIDs.isEmpty {
            _ = await env.hostA.actOnMission(.archive, mission: "m-arch")
            for id in matrixA.archiveMissionIDs {
                tracker.setCategory(id, to: .permanentlyClosed)
            }
        }
        await env.connA.removeSessionsFromOverviewOnly(matrixA.remoteClosedIDs)
        for id in matrixA.remoteClosedIDs {
            tracker.setCategory(id, to: .permanentlyClosed)
        }
        let s6 = await tracker.settleAndSample(stage: "06_after_permanent_close")
        print(ReplayMetricsTracker.formatLine(s6, baseline: s0, label: label))
        for id in matrixA.closeShellIDs + matrixA.archiveChatIDs + matrixA.archiveMissionIDs + matrixA.remoteClosedIDs {
            #expect(env.hostA.overview?.sessions[id] == nil)
        }

        // Stage 7: Switch to Host B -> Host A retires & releases all cached state.
        env.hosts.selectSessionsHost(env.idB)
        try await waitUntil {
            !env.hostA.isRunning && !env.hostA.hasCachedState && env.hostB.state == .connected && env.hostB.overview != nil
        }
        let s7 = await tracker.settleAndSample(stage: "07_after_host_switch")
        print(ReplayMetricsTracker.formatLine(s7, baseline: s0, label: label))
        #expect(s7.aliveSessions == 0)
        #expect(s7.replayLogicalBytes == 0)
        #expect(s7.outputLogicalBytes == 0)

        // Stage 8: Wave 2 on Host B (same total count & payload) to observe allocator reuse vs growth.
        let trackerB = ReplayMetricsTracker()
        for (idx, id) in matrixB.activeIDs.enumerated() {
            try await openAndPopulateStoreSession(
                host: env.hostB,
                conn: env.connB,
                id: id,
                sessionIndex: 2000 + idx,
                snapshotBytes: snapshotBytes,
                outputBytes: outputBytes,
                tracker: trackerB,
                category: .activeAttached
            )
            consumeStoreSession(tracker: trackerB, id: id)
            await detachStoreSession(tracker: trackerB, id: id)
            trackerB.setCategory(id, to: .activeDetached)
        }
        let s8 = await trackerB.settleAndSample(stage: "08_after_wave2_hostB")
        print(ReplayMetricsTracker.formatLine(s8, baseline: s0, label: label))
    }

    private func runCapProgressionWorkload() async throws {
        let matrix = buildStoreMatrixOverview(
            activeCount: 1, stoppedCount: 0, closeShellCount: 0, archiveChatCount: 0, archiveMissionSlots: 0, remoteClosedCount: 0
        )
        let env = try await makeTwoHostEnvironment(overviewA: matrix.overview, overviewB: MockData.empty)
        defer { env.cleanup() }
        let tracker = ReplayMetricsTracker()
        let label = "\(Self.profileLabel):cap:opt=\(Self.isOptimizedBuild)"
        let s0 = await tracker.settleAndSample(stage: "00_baseline")
        print(ReplayMetricsTracker.formatLine(s0, baseline: s0, label: label))

        let id = matrix.activeIDs[0]
        func openOne() async {
            let t = env.hostA.terminal(id)
            tracker.track(t, category: .activeAttached)
            t.attach(columns: 80, rows: 24)
            await t.drainCommands()
        }
        await openOne()

        // 1 MiB snapshot, unconsumed -> consumed
        try await env.connA.deliverSyntheticPayload(session: id, sessionIndex: 1, snapshotBytes: 1 * 1024 * 1024, outputBytes: 0, awaitApplied: false)
        let s1 = await tracker.settleAndSample(stage: "01_1MiB_unconsumed")
        print(ReplayMetricsTracker.formatLine(s1, baseline: s0, label: label))

        consumeStoreSession(tracker: tracker, id: id)
        let s2 = await tracker.settleAndSample(stage: "02_1MiB_consumed")
        print(ReplayMetricsTracker.formatLine(s2, baseline: s0, label: label))

        // Grow incrementally to 8 MiB, 16 MiB, 32 MiB via .output chunks (consumed after each step)
        var seq: UInt64 = 1
        func appendOutput(megabytes: Int, consume: Bool) async {
            let total = megabytes * 1024 * 1024
            var sent = 0
            var c = 0
            while sent < total {
                let sz = min(32 * 1024, total - sent)
                seq += 1
                let chunk: Companion.Output = autoreleasepool {
                    .init(session: id, seq: seq, data: .init(SyntheticTerminalPayload.makeChunk(sessionIndex: 1, chunkIndex: c, byteCount: sz)))
                }
                env.hostA.terminal(id).receive(.output(chunk), applied: AppliedMessage())
                if consume {
                    consumeStoreSession(tracker: tracker, id: id)
                }
                sent += sz
                c += 1
            }
        }

        await appendOutput(megabytes: 7, consume: true)
        let s3 = await tracker.settleAndSample(stage: "03_8MiB_consumed")
        print(ReplayMetricsTracker.formatLine(s3, baseline: s0, label: label))

        await appendOutput(megabytes: 8, consume: true)
        let s4 = await tracker.settleAndSample(stage: "04_16MiB_consumed")
        print(ReplayMetricsTracker.formatLine(s4, baseline: s0, label: label))

        await appendOutput(megabytes: 16, consume: true)
        let s5 = await tracker.settleAndSample(stage: "05_32MiB_at_cap")
        print(ReplayMetricsTracker.formatLine(s5, baseline: s0, label: label))
        #expect(s5.replayLogicalBytes == 32 * 1024 * 1024)

        // One more chunk exceeds the 32 MiB cap and triggers resync -> replacement 64 KiB snapshot.
        seq += 1
        let overflow = Companion.Output(session: id, seq: seq, data: .init(Data(repeating: 65, count: 1024)))
        env.hostA.terminal(id).receive(.output(overflow), applied: AppliedMessage())
        await env.hostA.terminal(id).drainCommands()
        try await env.connA.deliverSyntheticPayload(session: id, sessionIndex: 2, snapshotBytes: 64 * 1024, outputBytes: 0, awaitApplied: false)
        consumeStoreSession(tracker: tracker, id: id)
        let s6 = await tracker.settleAndSample(stage: "06_after_cap_resync_64KiB")
        print(ReplayMetricsTracker.formatLine(s6, baseline: s0, label: label))
        #expect(s6.replayLogicalBytes == 64 * 1024)
    }

    private func runRenderedWorkload(payloadBytesPerSession: Int, splitCount: Int = 4, missionSlots: Int = 4, standaloneCount: Int = 4, stoppedCount: Int = 2, closeAttachedCount: Int = 2, closeDetachedCount: Int = 2, archiveAttachedCount: Int = 2, archiveDetachedCount: Int = 2) async throws {
        let snapshotBytes = (payloadBytesPerSession * 3) / 4
        let outputBytes = payloadBytesPerSession - snapshotBytes

        var sessions: [String: Companion.Session] = [:]
        var tabs: [Companion.Tab] = []
        var missions: [Companion.Mission] = []

        // 1. Split tab with `splitCount` panes.
        let splitIDs = (0..<splitCount).map { "split-\($0)" }
        for id in splitIDs {
            sessions[id] = MockData.session("Split \(id)", kind: .chat, status: .idle)
        }
        var paneTree = Companion.Pane.leaf(splitIDs[0])
        for id in splitIDs.dropFirst() {
            paneTree = .split(WireValue(.row), [0.5, 0.5], paneTree, .leaf(id))
        }
        tabs.append(MockData.tab("tab-split", project: "proj", name: "Split Work", panes: paneTree))

        // 2. Mission with `missionSlots` agent tabs.
        let missionSlotIDs = (0..<missionSlots).map { "m1-slot-\($0)" }
        let members = missionSlotIDs.enumerated().map { idx, id -> Companion.Member in
            sessions[id] = MockData.session("@agent\(idx)", kind: .agent, runtime: "codex", status: .working)
            return Companion.Member(handle: "agent\(idx)", session: id, lead: idx == 0)
        }
        missions.append(.init(id: "m1", project: "proj", title: "Bench Mission", crew: "trio", state: WireValue(.running), pinned: false, members: members, asks: [], shells: []))

        // 3. Standalone active sessions.
        let standaloneIDs = (0..<standaloneCount).map { "solo-\($0)" }
        for id in standaloneIDs {
            sessions[id] = MockData.session("Solo \(id)", kind: .chat, status: .idle)
            tabs.append(MockData.tab(id, project: "proj", name: ""))
        }

        // 4. Stopped resumable chats.
        let stoppedIDs = (0..<stoppedCount).map { "stop-\($0)" }
        for id in stoppedIDs {
            sessions[id] = MockData.session("Stopped \(id)", kind: .chat, status: .working)
            tabs.append(MockData.tab(id, project: "proj", name: ""))
        }

        // 5. Permanently closed sessions (shells closed & chats archived, half while mounted, half while detached).
        let closeAttachedIDs = (0..<closeAttachedCount).map { "close-att-\($0)" }
        let closeDetachedIDs = (0..<closeDetachedCount).map { "close-det-\($0)" }
        let archiveAttachedIDs = (0..<archiveAttachedCount).map { "arch-att-\($0)" }
        let archiveDetachedIDs = (0..<archiveDetachedCount).map { "arch-det-\($0)" }
        for id in closeAttachedIDs + closeDetachedIDs {
            sessions[id] = MockData.session("Shell \(id)", kind: .shell, status: .working)
            tabs.append(MockData.tab(id, project: "proj", name: ""))
        }
        for id in archiveAttachedIDs + archiveDetachedIDs {
            sessions[id] = MockData.session("Chat \(id)", kind: .chat, status: .idle)
            tabs.append(MockData.tab(id, project: "proj", name: ""))
        }

        let overviewA = MockData.overview(projects: ["proj"], missions: missions, tabs: tabs, sessions: sessions)
        let env = try await makeTwoHostEnvironment(overviewA: overviewA, overviewB: MockData.empty)
        defer { env.cleanup() }

        let tracker = ReplayMetricsTracker()
        let label = "\(Self.profileLabel):rendered_\(payloadBytesPerSession / 1024)KiB:opt=\(Self.isOptimizedBuild)"
        var nextIdx = 0

        let s0 = await tracker.settleAndSample(stage: "00_baseline")
        print(ReplayMetricsTracker.formatLine(s0, baseline: s0, label: label))

        // Helper to mount a single Ghostty rig, attach, stream payload, flush Ghostty parse & credit.
        func mountAndRender(id: String, visible: Bool, category: SessionCategory) async throws -> RenderedTerminalRig {
            let terminal = env.hostA.terminal(id)
            tracker.track(terminal, category: category)
            let rig = RenderedTerminalRig(service: terminal, visible: visible)
            tracker.trackRenderer(rig.coordinator)
            terminal.attach(columns: 80, rows: 24)
            await terminal.drainCommands()
            try await env.connA.deliverSyntheticPayload(
                session: id,
                sessionIndex: nextIdx,
                snapshotBytes: snapshotBytes,
                outputBytes: outputBytes,
                awaitApplied: false
            )
            nextIdx += 1
            await rig.flush()
            #expect(terminal.output.isEmpty, "Ghostty renderer must consume & acknowledge queued output")
            return rig
        }

        // Stage 1 & 2: Split panes — switch sequentially (only 1 renderer mounted at a time, mirroring TabSessionView.id(session.id)).
        var currentSplitRig: RenderedTerminalRig?
        let splitViewToken = UUID()
        for (idx, id) in splitIDs.enumerated() {
            if let oldRig = currentSplitRig {
                env.hostA.endViewing(token: splitViewToken)
                await oldRig.close(detaching: true)
                currentSplitRig = nil
                let prevID = splitIDs[idx - 1]
                tracker.setCategory(prevID, to: .activeDetached)
            }
            env.hostA.beginViewing(id, token: splitViewToken)
            currentSplitRig = try await mountAndRender(id: id, visible: true, category: .splitPane)
        }
        let s1 = await tracker.settleAndSample(stage: "01_split_panes_1_mounted")
        print(ReplayMetricsTracker.formatLine(s1, baseline: s0, label: label))
        #expect(s1.aliveRenderers == 1)

        // Leave split tab.
        env.hostA.endViewing(token: splitViewToken)
        if let oldRig = currentSplitRig {
            await oldRig.close(detaching: true)
            currentSplitRig = nil
        }
        if let lastSplit = splitIDs.last {
            tracker.setCategory(lastSplit, to: .activeDetached)
        }
        let s2 = await tracker.settleAndSample(stage: "02_split_panes_left")
        print(ReplayMetricsTracker.formatLine(s2, baseline: s0, label: label))
        #expect(s2.aliveRenderers == 0)

        // Stage 3: Mission tabs — open all slots so all stay simultaneously mounted (1 visible, N-1 hidden), mirroring MissionView.
        var missionRigs: [String: RenderedTerminalRig] = [:]
        let missionViewToken = UUID()
        for id in missionSlotIDs {
            for (otherID, otherRig) in missionRigs where otherID != id {
                otherRig.setVisible(false)
            }
            env.hostA.beginViewing(id, token: missionViewToken)
            missionRigs[id] = try await mountAndRender(id: id, visible: true, category: .missionTab)
        }
        let s3 = await tracker.settleAndSample(stage: "03_mission_tabs_mounted")
        print(ReplayMetricsTracker.formatLine(s3, baseline: s0, label: label))
        #expect(s3.aliveRenderers == missionSlots)

        // Stage 4: Leave mission — dismantle all mission Ghostty renderers and detach all mission sessions.
        env.hostA.endViewing(token: missionViewToken)
        for id in missionSlotIDs {
            if let rig = missionRigs.removeValue(forKey: id) {
                await rig.close(detaching: true)
            }
            tracker.setCategory(id, to: .activeDetached)
        }
        let s4 = await tracker.settleAndSample(stage: "04_mission_left")
        print(ReplayMetricsTracker.formatLine(s4, baseline: s0, label: label))
        #expect(s4.aliveRenderers == 0)

        // Stage 5: Visit standalone active & stopped resumable chats (revisit a stopped chat to verify scrollback renders).
        for id in standaloneIDs {
            let token = UUID()
            env.hostA.beginViewing(id, token: token)
            let rig = try await mountAndRender(id: id, visible: true, category: .activeAttached)
            env.hostA.endViewing(token: token)
            await rig.close(detaching: true)
            tracker.setCategory(id, to: .activeDetached)
        }
        for id in stoppedIDs {
            let token = UUID()
            env.hostA.beginViewing(id, token: token)
            let rig = try await mountAndRender(id: id, visible: true, category: .activeAttached)
            _ = await env.hostA.actOnChat(.stop, session: id)
            tracker.setCategory(id, to: .stoppedResumable)
            env.hostA.endViewing(token: token)
            await rig.close(detaching: true)
        }
        // Revisit first stopped chat in a fresh Ghostty renderer — must still render retained replay!
        if let firstStopped = stoppedIDs.first {
            let t = env.hostA.terminal(firstStopped)
            let revisitRig = RenderedTerminalRig(service: t, visible: true)
            await revisitRig.flush()
            #expect(!revisitRig.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Stopped chat must render retained scrollback on revisit")
            await revisitRig.close(detaching: true)
        }
        let s5 = await tracker.settleAndSample(stage: "05_standalone_and_stopped")
        print(ReplayMetricsTracker.formatLine(s5, baseline: s0, label: label))

        // Stage 6: Visit and permanently close/archive shells and chats (half while mounted then dismissed, half while detached).
        for id in closeAttachedIDs {
            let token = UUID()
            env.hostA.beginViewing(id, token: token)
            let rig = try await mountAndRender(id: id, visible: true, category: .activeAttached)
            await env.hostA.actOnShell(.close, session: id)
            tracker.setCategory(id, to: .permanentlyClosed)
            // Mirrors ShellTerminalView.onChange(store.session(id) == nil) -> dismiss() -> onDisappear.
            env.hostA.endViewing(token: token)
            await rig.close(detaching: true)
        }
        for id in closeDetachedIDs {
            let token = UUID()
            env.hostA.beginViewing(id, token: token)
            let rig = try await mountAndRender(id: id, visible: true, category: .activeAttached)
            env.hostA.endViewing(token: token)
            await rig.close(detaching: true)
            await env.hostA.actOnShell(.close, session: id)
            tracker.setCategory(id, to: .permanentlyClosed)
        }
        for id in archiveAttachedIDs {
            let token = UUID()
            env.hostA.beginViewing(id, token: token)
            let rig = try await mountAndRender(id: id, visible: true, category: .activeAttached)
            _ = await env.hostA.actOnChat(.archive, session: id)
            tracker.setCategory(id, to: .permanentlyClosed)
            // Mirrors ChatSessionView.onChange(store.session(id) == nil) -> dismiss() -> onDisappear.
            env.hostA.endViewing(token: token)
            await rig.close(detaching: true)
        }
        for id in archiveDetachedIDs {
            let token = UUID()
            env.hostA.beginViewing(id, token: token)
            let rig = try await mountAndRender(id: id, visible: true, category: .activeAttached)
            env.hostA.endViewing(token: token)
            await rig.close(detaching: true)
            _ = await env.hostA.actOnChat(.archive, session: id)
            tracker.setCategory(id, to: .permanentlyClosed)
        }
        let s6 = await tracker.settleAndSample(stage: "06_permanent_closed")
        print(ReplayMetricsTracker.formatLine(s6, baseline: s0, label: label))

        // Stage 7: Switch host to B -> Host A releases all cached state.
        env.hosts.selectSessionsHost(env.idB)
        try await waitUntil {
            !env.hostA.isRunning && !env.hostA.hasCachedState && env.hostB.state == .connected && env.hostB.overview != nil
        }
        let s7 = await tracker.settleAndSample(stage: "07_after_host_switch")
        print(ReplayMetricsTracker.formatLine(s7, baseline: s0, label: label))
        #expect(s7.aliveSessions == 0)
        #expect(s7.aliveRenderers == 0)
        #expect(s7.replayLogicalBytes == 0)
    }

    @Test func syntheticPayloadBoundarySizesMatchExactLengthAndValidUTF8() {
        let sizes = Array(0...200) + [4096, 8192, 12288, 16384, 32767, 32768, 32769, 65536]
        for (sessionIdx, chunkIdx) in [(0, 0), (99, 999), (1000, 10000)] {
            for size in sizes {
                let data = SyntheticTerminalPayload.makeChunk(sessionIndex: sessionIdx, chunkIndex: chunkIdx, byteCount: size)
                #expect(data.count == size, "Expected exact \(size) bytes for (\(sessionIdx),\(chunkIdx))")
                #expect(String(data: data, encoding: .utf8) != nil)
            }
        }
    }

    @Test func terminalReplayMemorySmokeOrProfile() async throws {
        if !Self.isProfilingEnabled {
            // Fast, lightweight default smoke pass for routine `make test` with zero thresholds.
            try await runStoreWorkload(
                name: "smoke_store",
                activeCount: 1,
                stoppedCount: 1,
                closeShellCount: 1,
                archiveChatCount: 1,
                archiveMissionSlots: 1,
                remoteClosedCount: 1,
                payloadBytesPerSession: 16 * 1024
            )
            try await runRenderedWorkload(
                payloadBytesPerSession: 16 * 1024,
                splitCount: 2,
                missionSlots: 2,
                standaloneCount: 1,
                stoppedCount: 1,
                closeAttachedCount: 1,
                closeDetachedCount: 1,
                archiveAttachedCount: 1,
                archiveDetachedCount: 1
            )
            return
        }

        let scenario = Self.selectedScenario
        if scenario == "all" || scenario == "store_small" {
            // 10 sessions × 256 KiB = 2.50 MiB logical replay (6 permanently closed)
            try await runStoreWorkload(
                name: "store_10x256KiB",
                activeCount: 2,
                stoppedCount: 2,
                closeShellCount: 2,
                archiveChatCount: 1,
                archiveMissionSlots: 2,
                remoteClosedCount: 1,
                payloadBytesPerSession: 256 * 1024
            )
        }
        if scenario == "all" || scenario == "store_medium" {
            // 20 sessions × 1 MiB = 20.00 MiB logical replay (12 permanently closed)
            try await runStoreWorkload(
                name: "store_20x1MiB",
                activeCount: 4,
                stoppedCount: 4,
                closeShellCount: 3,
                archiveChatCount: 3,
                archiveMissionSlots: 3,
                remoteClosedCount: 3,
                payloadBytesPerSession: 1 * 1024 * 1024
            )
        }
        if scenario == "all" || scenario == "store_large" {
            // 30 sessions × 2 MiB = 60.00 MiB logical replay (18 permanently closed)
            try await runStoreWorkload(
                name: "store_30x2MiB",
                activeCount: 6,
                stoppedCount: 6,
                closeShellCount: 5,
                archiveChatCount: 5,
                archiveMissionSlots: 4,
                remoteClosedCount: 4,
                payloadBytesPerSession: 2 * 1024 * 1024
            )
        }
        if scenario == "all" || scenario == "cap" {
            try await runCapProgressionWorkload()
        }
        if scenario == "all" || scenario == "rendered" {
            try await runRenderedWorkload(payloadBytesPerSession: Self.renderedPayloadKiB * 1024)
        }
    }
}

// MARK: - Candidate lifecycle and retention tests

@Suite(.serialized)
@MainActor
struct TerminalReplayRetentionTests {
    private func waitUntil(timeout: Duration = .seconds(3), _ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await condition(), "Timed out waiting for condition")
    }

    private func startedHost(
        overview: Companion.Overview,
        features: [String] = MockConnection.features + ["terminalResume"],
        scripted: Bool = false
    ) async throws -> (host: HostStore, connection: MockConnection) {
        let connection = MockConnection(overview: overview, features: features, scripted: scripted)
        let host = HostStore(
            computer: .init(id: MockData.mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: MockData.mac.rawValue, online: true),
            pairing: PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: MockData.macKey, name: "MacBook Pro", pairedAt: Date()),
            connection: connection
        )
        host.start()
        try await waitUntil { host.state == .connected && host.overview != nil && host.features == Set(features) }
        return (host, connection)
    }

    private func deliverSnapshotAndOutput(
        to terminal: TerminalSession,
        session: String,
        snapshotText: String,
        outputText: String? = nil,
        seq: UInt64 = 1,
        cols: UInt16 = 80,
        rows: UInt16 = 24,
        controller: Companion.Controller = .you,
        snapshotReceipt: AppliedMessage = AppliedMessage(),
        outputReceipt: AppliedMessage = AppliedMessage()
    ) throws {
        let snapshot = try SyntheticTerminalPayload.makeSnapshot(
            session: session,
            seq: seq,
            cols: cols,
            rows: rows,
            data: Data(snapshotText.utf8),
            more: false
        )
        terminal.receive(.snapshot(snapshot), applied: snapshotReceipt)
        terminal.receive(.resized(.init(session: session, seq: seq, cols: cols, rows: rows, controller: controller)), applied: AppliedMessage())
        if let outputText {
            terminal.receive(.output(.init(session: session, seq: seq + 1, data: .init(Data(outputText.utf8)))), applied: outputReceipt)
        }
    }

    @Test func appliedOutputReleasesCapacityOnCompleteDrainWhilePreservingPartialConsumptionAndReceipts() async throws {
        let connection = MockConnection(scripted: true)
        let terminal = TerminalSession(id: "s1", connection: connection)
        terminal.connectionChanged(.connected)
        terminal.attach(columns: 80, rows: 24)
        await terminal.drainCommands()

        let owner = UUID()
        terminal.registerRenderer(owner)
        terminal.setRendererLive(owner, live: true)

        let snapBytes = SyntheticTerminalPayload.makeChunk(sessionIndex: 1, chunkIndex: 0, byteCount: 256 * 1024)
        let outBytes = SyntheticTerminalPayload.makeChunk(sessionIndex: 1, chunkIndex: 1, byteCount: 64 * 1024)
        let snapReceipt = AppliedMessage()
        let outReceipt = AppliedMessage()

        let snapshot = try SyntheticTerminalPayload.makeSnapshot(session: "s1", seq: 1, cols: 80, rows: 24, data: snapBytes, more: false)
        terminal.receive(.snapshot(snapshot), applied: snapReceipt)
        terminal.receive(.resized(.init(session: "s1", seq: 1, cols: 80, rows: 24, controller: .you)), applied: AppliedMessage())
        terminal.receive(.output(.init(session: "s1", seq: 2, data: .init(outBytes))), applied: outReceipt)

        #expect(terminal.output.count == 320 * 1024)
        #expect(terminal.output.capacity >= 320 * 1024)
        #expect(terminal.replay.count == 320 * 1024)
        #expect(!(await snapReceipt.isApplied))
        #expect(!(await outReceipt.isApplied))

        // Partial drain: snapshot acknowledged, incremental output still queued and receipt still held.
        terminal.appliedOutput(through: 256 * 1024)
        try await waitUntil { await snapReceipt.isApplied }
        #expect(!(await outReceipt.isApplied))
        #expect(terminal.outputStart == 256 * 1024)
        #expect(terminal.output.count == 64 * 1024)
        #expect(terminal.output == Array(outBytes))
        #expect(terminal.replay.count == 320 * 1024)

        // Complete drain: remaining receipt resolves, output empties AND releases peak backing capacity.
        terminal.appliedOutput(through: 320 * 1024)
        try await waitUntil { await outReceipt.isApplied }
        #expect(terminal.outputStart == 320 * 1024)
        #expect(terminal.output.isEmpty)
        #expect(terminal.output.capacity == 0)
        #expect(terminal.replay.count == 320 * 1024)

        // Subsequent small chunk arrives cleanly at offset 320 KiB and drains back to zero capacity.
        let tailReceipt = AppliedMessage()
        let tail = Data("FRESH-TAIL\r\n".utf8)
        terminal.receive(.output(.init(session: "s1", seq: 3, data: .init(tail))), applied: tailReceipt)
        #expect(terminal.output == Array(tail))
        #expect(terminal.replay.suffix(tail.count).elementsEqual(tail))
        terminal.appliedOutput(through: 320 * 1024 + tail.count)
        try await waitUntil { await tailReceipt.isApplied }
        #expect(terminal.output.isEmpty && terminal.output.capacity == 0)
        #expect(terminal.outputStart == 320 * 1024 + tail.count)
    }

    @Test func distinguishesDetachStopTransientMissingOverviewAndPermanentClose() async throws {
        var overview = MockData.overview(for: MockData.mac)
        overview.sessions["transient-chat"] = MockData.session("Transient Chat", kind: .chat, status: .idle)
        overview.tabs.append(MockData.tab("transient-chat", project: "runner", name: ""))
        overview.sessions["transient-stopped"] = MockData.session("Transient Stopped", kind: .chat, status: .stopped)
        overview.tabs.append(MockData.tab("transient-stopped", project: "runner", name: ""))
        overview.sessions["exited-resumable-chat"] = MockData.session("Exited Resumable Chat", kind: .chat, status: .working)
        overview.tabs.append(MockData.tab("exited-resumable-chat", project: "runner", name: ""))
        overview.sessions["exited-crashed-agent"] = MockData.session("Exited Crashed Agent", kind: .agent, status: .working)
        overview.tabs.append(MockData.tab("exited-crashed-agent", project: "runner", name: ""))
        overview.sessions["exited-still-listed"] = MockData.session("Exited Listed Shell", kind: .shell, status: .working)
        overview.tabs.append(MockData.tab("exited-still-listed", project: "runner", name: ""))

        let (host, conn) = try await startedHost(overview: overview, scripted: true)
        defer { Task { await host.stop() } }

        func seedDetached(_ id: String, draft: String, text: String, cols: Int = 64, rows: Int = 28) async throws -> WeakBox<TerminalSession> {
            let terminal = host.terminal(id)
            let box = WeakBox(terminal)
            terminal.attach(columns: cols, rows: rows)
            await terminal.drainCommands()
            try deliverSnapshotAndOutput(to: terminal, session: id, snapshotText: text, cols: UInt16(cols), rows: UInt16(rows))
            terminal.appliedOutput(through: terminal.outputStart + terminal.output.count)
            terminal.draft = draft
            terminal.detach()
            await terminal.drainCommands()
            return box
        }

        // 1. Active detached terminal stays retained with replay, draft and desired size.
        let activeBox = try await seedDetached("shortcuts", draft: "draft-active", text: "ACTIVE-SCROLLBACK\r\n")
        #expect(activeBox.value != nil)
        #expect(activeBox.value?.output.capacity == 0)

        // 2. Stopped resumable chat retains replay and reattaches on resume.
        let stoppedBox = try await seedDetached("release", draft: "draft-stopped", text: "STOPPED-HISTORY\r\n")
        await conn.push(.closed(.init(session: "release", reason: WireValue(.stopped))))
        await conn.status("release", .stopped)
        #expect(stoppedBox.value != nil && stoppedBox.value?.closed == true)
        #expect(String(bytes: stoppedBox.value?.replay ?? [], encoding: .utf8) == "STOPPED-HISTORY\r\n")
        // Render stopped chat in Ghostty to verify history still paints while stopped.
        if let stoppedTerminal = stoppedBox.value {
            let rig = RenderedTerminalRig(service: stoppedTerminal, visible: true)
            await rig.flush()
            #expect(rig.text.contains("STOPPED-HISTORY"))
            await rig.close(detaching: true)
        }
        #expect(stoppedBox.value != nil, "Stopped chat must survive leaving after revisit")
        // Resume reattaches the same session.
        let resumedTerminal = try #require(stoppedBox.value)
        resumedTerminal.attach(columns: 64, rows: 28)
        await conn.status("release", .working)
        await resumedTerminal.drainCommands()
        #expect(!resumedTerminal.closed && resumedTerminal.isAttached)
        resumedTerminal.detach()
        await resumedTerminal.drainCommands()

        // 3. Transient missing overview entry (no permanent-close proof) MUST NOT evict active OR stopped sessions.
        let transientActiveBox = try await seedDetached("transient-chat", draft: "keep-draft", text: "TRANSIENT-ACTIVE\r\n")
        let transientStoppedBox = WeakBox(host.terminal("transient-stopped"))
        if let t = transientStoppedBox.value {
            // Seed history before it stopped by toggling status briefly.
            await conn.status("transient-stopped", .working)
            t.attach(columns: 60, rows: 22)
            await t.drainCommands()
            try deliverSnapshotAndOutput(to: t, session: "transient-stopped", snapshotText: "TRANSIENT-STOPPED-HIST\r\n")
            t.appliedOutput(through: t.outputStart + t.output.count)
            t.draft = "keep-stopped-draft"
            await conn.status("transient-stopped", .stopped)
            t.detach()
            await t.drainCommands()
        }
        let savedActiveSession = try #require(overview.sessions["transient-chat"])
        let savedStoppedSession = try #require(overview.sessions["transient-stopped"])
        await conn.update { ov in
            ov.sessions.removeValue(forKey: "transient-chat")
            ov.sessions.removeValue(forKey: "transient-stopped")
        }
        #expect(transientActiveBox.value != nil, "Transient overview omission must not evict active detached session")
        #expect(transientStoppedBox.value != nil, "Transient overview omission must not evict stopped session")
        // Restore both in next overview: exact same TerminalSession identity, replay and draft survive.
        await conn.update { ov in
            ov.sessions["transient-chat"] = savedActiveSession
            ov.sessions["transient-stopped"] = savedStoppedSession
        }
        #expect(host.terminal("transient-chat") === transientActiveBox.value)
        #expect(host.terminal("transient-chat").draft == "keep-draft")
        #expect(String(bytes: host.terminal("transient-chat").replay, encoding: .utf8) == "TRANSIENT-ACTIVE\r\n")
        #expect(host.terminal("transient-stopped") === transientStoppedBox.value)
        #expect(host.terminal("transient-stopped").draft == "keep-stopped-draft")
        #expect(String(bytes: host.terminal("transient-stopped").replay, encoding: .utf8) == "TRANSIENT-STOPPED-HIST\r\n")

        // 3b. Natural process exit (.closed(.exited)) on resumable chat / mission agent -> stopped/error -> detach -> transient omitted/restored overview MUST keep the exact terminal, replay, draft and viewport.
        let exitedChatBox = try await seedDetached("exited-resumable-chat", draft: "draft-exited-chat", text: "RESUMABLE-CHAT-EXIT\r\n", cols: 66, rows: 26)
        await conn.push(.closed(.init(session: "exited-resumable-chat", reason: WireValue(.exited))))
        await conn.status("exited-resumable-chat", .stopped)
        let exitedAgentBox = try await seedDetached("exited-crashed-agent", draft: "draft-crashed-agent", text: "CRASHED-AGENT-EXIT\r\n", cols: 70, rows: 30)
        await conn.push(.closed(.init(session: "exited-crashed-agent", reason: WireValue(.exited))))
        await conn.status("exited-crashed-agent", .error)
        let savedExitedChat = try #require(host.overview?.sessions["exited-resumable-chat"])
        let savedExitedAgent = try #require(host.overview?.sessions["exited-crashed-agent"])
        await conn.update { ov in
            ov.sessions.removeValue(forKey: "exited-resumable-chat")
            ov.sessions.removeValue(forKey: "exited-crashed-agent")
        }
        #expect(exitedChatBox.value != nil, "Natural .exited on a resumable chat must not prune on transient overview omission")
        #expect(exitedAgentBox.value != nil, "Natural .exited on a crashed agent must not prune on transient overview omission")
        await conn.update { ov in
            ov.sessions["exited-resumable-chat"] = savedExitedChat
            ov.sessions["exited-crashed-agent"] = savedExitedAgent
        }
        #expect(host.terminal("exited-resumable-chat") === exitedChatBox.value)
        #expect(host.terminal("exited-resumable-chat").draft == "draft-exited-chat")
        #expect(host.terminal("exited-resumable-chat").desiredColumns == 66 && host.terminal("exited-resumable-chat").desiredRows == 26)
        #expect(String(bytes: host.terminal("exited-resumable-chat").replay, encoding: .utf8) == "RESUMABLE-CHAT-EXIT\r\n")
        #expect(host.terminal("exited-crashed-agent") === exitedAgentBox.value)
        #expect(host.terminal("exited-crashed-agent").draft == "draft-crashed-agent")
        #expect(host.terminal("exited-crashed-agent").desiredColumns == 70 && host.terminal("exited-crashed-agent").desiredRows == 30)
        #expect(String(bytes: host.terminal("exited-crashed-agent").replay, encoding: .utf8) == "CRASHED-AGENT-EXIT\r\n")

        // 4. Positively identified shell receiving .closed(.exited) stays retained while listed in overview and prunes once overview removes it.
        let exitedListedBox = try await seedDetached("exited-still-listed", draft: "", text: "EXITED-OUTPUT\r\n")
        await conn.push(.closed(.init(session: "exited-still-listed", reason: WireValue(.exited))))
        #expect(exitedListedBox.value != nil, "Exited shell still present in overview stays readable")
        await conn.update { ov in
            ov.sessions.removeValue(forKey: "exited-still-listed")
            ov.tabs.removeAll { $0.id == "exited-still-listed" }
        }
        #expect(exitedListedBox.value == nil, "Exited shell prunes once removed from overview and unreferenced")

        // 5. Failed close/archive RPC never marks a session permanently closed.
        let refusedShellBox = try await seedDetached("shell", draft: "", text: "SHELL-KEEP\r\n")
        await conn.setFailure(ServiceFailure(code: "failed", message: "Refused"))
        await host.actOnShell(.close, session: "shell")
        #expect(host.shellErrors["shell"] == "Refused")
        await conn.setFailure(nil)
        await conn.update { $0.sessions.removeValue(forKey: "shell") }
        #expect(refusedShellBox.value != nil, "Refused close RPC must not mark terminal permanently closed")

        // Restore shell, then succeed with RPC-reply-before-overview-push order: prunes only when overview removes it.
        let savedShellSession = try #require(overview.sessions["shell"])
        await conn.update { $0.sessions["shell"] = savedShellSession }
        await host.actOnShell(.close, session: "shell")
        #expect(refusedShellBox.value != nil, "Must stay alive until overview confirms removal")
        await conn.update { $0.sessions.removeValue(forKey: "shell") }
        #expect(refusedShellBox.value == nil, "Prunes immediately once overview confirms shell removal")

        // 6. Sidebar actions on a never-opened chat do not lazily allocate a phantom TerminalSession (paneGrid stays uncached 80x24 instead of TerminalSession default 52x36).
        #expect(host.paneGrid(for: "draft-email") == TerminalGrid(columns: 80, rows: 24))
        _ = await host.actOnChat(.rename, session: "draft-email", name: "Renamed")
        #expect(host.paneGrid(for: "draft-email") == TerminalGrid(columns: 80, rows: 24))
        _ = await host.actOnChat(.archive, session: "draft-email")
        #expect(host.paneGrid(for: "draft-email") == TerminalGrid(columns: 80, rows: 24))
        await conn.update { $0.sessions.removeValue(forKey: "draft-email") }
        #expect(host.paneGrid(for: "draft-email") == TerminalGrid(columns: 80, rows: 24))
    }

    @Test func unopenedStoppedChatResumeSurvivesTransientOverviewOmissionAndClearsOnLiveStatus() async throws {
        var overview = MockData.overview(for: MockData.mac)
        overview.sessions["unopened-stopped"] = MockData.session("Unopened Stopped", kind: .chat, status: .stopped)
        overview.tabs.append(MockData.tab("unopened-stopped", project: "runner", name: ""))
        overview.sessions["unopened-stopped-archive"] = MockData.session("Unopened Stopped Archive", kind: .chat, status: .stopped)
        overview.tabs.append(MockData.tab("unopened-stopped-archive", project: "runner", name: ""))

        let (host, conn) = try await startedHost(overview: overview, scripted: true)
        defer { Task { await host.stop() } }

        // Rename and resume on an unopened stopped chat must not instantiate a phantom TerminalSession.
        #expect(host.paneGrid(for: "unopened-stopped") == TerminalGrid(columns: 80, rows: 24))
        #expect(!host.isTerminalClosed("unopened-stopped"))
        _ = await host.actOnChat(.rename, session: "unopened-stopped", name: "Renamed")
        #expect(host.paneGrid(for: "unopened-stopped") == TerminalGrid(columns: 80, rows: 24))
        #expect(!host.isTerminalClosed("unopened-stopped"))

        #expect(await host.actOnChat(.resume, session: "unopened-stopped") == "unopened-stopped")
        #expect(host.paneGrid(for: "unopened-stopped") == TerminalGrid(columns: 80, rows: 24))
        #expect(!host.isTerminalClosed("unopened-stopped"))
        #expect(host.resumingChats.contains("unopened-stopped"))
        #expect(host.stoppedChatOverlay("unopened-stopped") == .resuming)

        // Transient omission from overview must preserve pending resume state.
        let savedStopped = try #require(host.overview?.sessions["unopened-stopped"])
        await conn.update { $0.sessions.removeValue(forKey: "unopened-stopped") }
        #expect(host.resumingChats.contains("unopened-stopped"))

        // Restoring the still-stopped row keeps the .resuming overlay rather than showing the enabled Resume card again.
        await conn.update { $0.sessions["unopened-stopped"] = savedStopped }
        #expect(host.resumingChats.contains("unopened-stopped"))
        #expect(host.stoppedChatOverlay("unopened-stopped") == .resuming)

        // Positive live status clears resumingChats even though no TerminalSession was ever created.
        await conn.status("unopened-stopped", .working)
        #expect(host.stoppedChatOverlay("unopened-stopped") == nil)
        #expect(!host.resumingChats.contains("unopened-stopped"))
        #expect(host.paneGrid(for: "unopened-stopped") == TerminalGrid(columns: 80, rows: 24))

        // Explicit permanent removal (.closed(.archived)) also clears a pending resume on an unopened chat.
        #expect(await host.actOnChat(.resume, session: "unopened-stopped-archive") == "unopened-stopped-archive")
        #expect(host.resumingChats.contains("unopened-stopped-archive"))
        await conn.push(.closed(.init(session: "unopened-stopped-archive", reason: WireValue(.archived))))
        #expect(!host.resumingChats.contains("unopened-stopped-archive"))
    }

    @Test func permanentCloseWaitsForAllViewTeardownOrdersAndPrunesOnLastReferenceRelease() async throws {
        // Exercise all three teardown orders when a mounted rendered terminal closes:
        // (0) endViewing -> detach -> renderer.close
        // (1) renderer.close -> detach -> endViewing
        // (2) detach -> endViewing -> renderer.close
        for order in 0..<3 {
            let overview = MockData.overview(for: MockData.mac)
            let (host, _) = try await startedHost(overview: overview, scripted: false)
            defer { Task { await host.stop() } }

            let token = UUID()
            host.beginViewing("shell", token: token)
            var rig: RenderedTerminalRig?
            let box: WeakBox<TerminalSession>
            do {
                let terminal = host.terminal("shell")
                box = WeakBox(terminal)
                rig = RenderedTerminalRig(service: terminal, visible: true)
                terminal.attach(columns: 80, rows: 24)
                await terminal.drainCommands()
                try deliverSnapshotAndOutput(to: terminal, session: "shell", snapshotText: "MOUNTED-FINAL-LINE\r\n")
                await rig?.flush()
                #expect(rig?.text.contains("MOUNTED-FINAL-LINE") == true)
            }

            // Close shell while mounted & rendered (MockConnection pushes .closed(.exited) + overview without "shell").
            await host.actOnShell(.close, session: "shell")
            #expect(host.overview?.sessions["shell"] == nil)
            #expect(box.value != nil, "Order \(order): must stay alive while mounted and viewed")
            #expect(rig?.text.contains("MOUNTED-FINAL-LINE") == true)

            switch order {
            case 0:
                host.endViewing(token: token)
                #expect(host.terminal("shell") === box.value)
                box.value?.detach()
                #expect(host.terminal("shell") === box.value, "HostStore must keep retaining session while renderer is still mounted")
                await rig?.close(detaching: false)
                rig = nil
            case 1:
                await rig?.close(detaching: false)
                rig = nil
                #expect(host.terminal("shell") === box.value, "HostStore must keep retaining session while wantsAttachment and viewedSessions hold references")
                box.value?.detach()
                #expect(host.terminal("shell") === box.value, "HostStore must keep retaining session until endViewing runs")
                host.endViewing(token: token)
            default:
                box.value?.detach()
                #expect(host.terminal("shell") === box.value)
                host.endViewing(token: token)
                #expect(host.terminal("shell") === box.value, "HostStore must keep retaining session until renderer dismantles")
                await rig?.close(detaching: false)
                rig = nil
            }

            #expect(box.value == nil, "Order \(order): must prune and deallocate once final reference releases")
        }
    }

    @Test func splitPaneArchiveMissionArchiveAndDeleteProjectPruneOnlyClosedTerminals() async throws {
        var overview = MockData.overview(for: MockData.mac)
        overview.sessions["quill-moved-shell"] = MockData.session("Moved Shell", kind: .shell, status: .working)
        overview.tabs.append(MockData.tab("quill-moved-shell", project: "quill", name: "Moved Shell"))
        let (host, conn) = try await startedHost(overview: overview, scripted: false)
        defer { Task { await host.stop() } }

        func seedDetached(_ id: String, text: String) async throws -> WeakBox<TerminalSession> {
            let terminal = host.terminal(id)
            let box = WeakBox(terminal)
            terminal.attach(columns: 72, rows: 24)
            await terminal.drainCommands()
            try deliverSnapshotAndOutput(to: terminal, session: id, snapshotText: text, cols: 72, rows: 24)
            terminal.appliedOutput(through: terminal.outputStart + terminal.output.count)
            terminal.draft = "draft-\(id)"
            terminal.detach()
            await terminal.drainCommands()
            return box
        }

        // Split tab "quill-index" has panes ["quill-index", "quill-notes"] + drawer shell "quill-shell".
        let paneA = try await seedDetached("quill-index", text: "PANE-A\r\n")
        let paneB = try await seedDetached("quill-notes", text: "PANE-B\r\n")
        let drawer = try await seedDetached("quill-shell", text: "DRAWER\r\n")
        let movedShell = try await seedDetached("quill-moved-shell", text: "MOVED-SHELL\r\n")

        // Archive only paneA: paneA prunes immediately, sibling paneB and drawer keep identity, replay and draft.
        _ = await host.actOnChat(.archive, session: "quill-index")
        #expect(paneA.value == nil)
        #expect(paneB.value != nil && paneB.value?.draft == "draft-quill-notes")
        #expect(drawer.value != nil && drawer.value?.draft == "draft-quill-shell")

        // Mission "562" slots vs mission "701" slots.
        let m562Lead = try await seedDetached("562-lead", text: "M562-LEAD\r\n")
        let m562Coder = try await seedDetached("562-coder", text: "M562-CODER\r\n")
        let m701Lead = try await seedDetached("701-lead", text: "M701-LEAD\r\n")
        #expect(await host.actOnMission(.archive, mission: "562"))
        #expect(m562Lead.value == nil && m562Coder.value == nil)
        #expect(m701Lead.value != nil && m701Lead.value?.draft == "draft-701-lead")

        // Concurrently move "quill-moved-shell" into "runner" right before deleteProject("quill") executes on the host.
        await conn.beforeNextDelete { ov in
            if let idx = ov.tabs.firstIndex(where: { $0.id == "quill-moved-shell" }) {
                ov.tabs[idx].project = "runner"
            }
            if let idx = ov.sidebar?.firstIndex(where: { $0.kind.rawValue == "tab" && $0.id == "quill-moved-shell" }) {
                ov.sidebar?[idx].parent = "runner"
            }
        }
        // Delete project "quill" (force: true) archives remaining paneB and closes drawer shell, pruning both while keeping "701-lead" and "quill-moved-shell".
        let outcome = await host.deleteProject("quill", force: true)
        guard case .deleted = outcome else {
            Issue.record("Expected deleteProject(.quill) to succeed, got \(outcome)")
            return
        }
        #expect(paneB.value == nil && drawer.value == nil)
        #expect(m701Lead.value != nil)
        #expect(movedShell.value != nil && movedShell.value?.draft == "draft-quill-moved-shell")
        // Verify movedShell was NOT tainted as permanently closed even if a later overview transiently omits it.
        await conn.update { $0.sessions.removeValue(forKey: "quill-moved-shell") }
        #expect(movedShell.value != nil, "Concurrently moved shell must not be tainted as permanently closed by deleteProject")
    }

    @Test func reconnectAndRouteSwitchPreserveResumeOrderScrollbackViewportAndSingleInputWhileClosedSiblingsStayPruned() async throws {
        var overview = MockData.overview(for: MockData.mac)
        let features = MockConnection.features + ["terminalResume"]
        let conn = MockConnection(overview: overview, features: features, scripted: true)
        let host = HostStore(
            computer: .init(id: MockData.mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: MockData.mac.rawValue, online: true),
            pairing: PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: MockData.macKey, name: "MacBook Pro", pairedAt: Date()),
            connection: conn
        )
        host.start()
        try await waitUntil { host.state == .connected && host.overview != nil && host.features == Set(features) }
        defer { Task { await host.stop() } }

        // Open and close a sibling shell so it gets pruned.
        let closedBox: WeakBox<TerminalSession>
        do {
            let sibling = host.terminal("home-shell")
            closedBox = WeakBox(sibling)
            sibling.attach(columns: 60, rows: 20)
            await sibling.drainCommands()
            try deliverSnapshotAndOutput(to: sibling, session: "home-shell", snapshotText: "BYE\r\n", cols: 60, rows: 20)
            sibling.appliedOutput(through: sibling.outputStart + sibling.output.count)
            sibling.detach()
            await sibling.drainCommands()
        }
        await host.actOnShell(.close, session: "home-shell")
        await conn.update { ov in
            ov.sessions.removeValue(forKey: "home-shell")
            ov.tabs.removeAll { $0.id == "home-shell" }
        }
        #expect(closedBox.value == nil)

        // Mount an active terminal in Ghostty, consume output, follow a mission feed, and verify #145 + #150 across route switch and reconnect.
        await host.loadFeed("562")
        let active = host.terminal("shell")
        let rig = RenderedTerminalRig(service: active, visible: true)
        active.attach(columns: 60, rows: 20)
        await active.drainCommands()
        try deliverSnapshotAndOutput(to: active, session: "shell", snapshotText: "PRIOR-LINE\r\n", outputText: "RX 1\r\n", seq: 10, cols: 60, rows: 20)
        await rig.flush()
        #expect(active.output.isEmpty && active.output.capacity == 0)
        #expect(rig.text.contains("PRIOR-LINE") && rig.text.contains("RX 1"))
        let revisionBefore = active.revision
        let replayCountBefore = active.replay.count

        // Send one input before route switch; verify no replay after switch (#145).
        active.compose("cmd-1", allowed: true)
        await active.drainCommands()
        await conn.expectInputs(["cmd-1\r"], from: active)

        // Route switch with resize queued while paused: resumes at seq 11 without losing scrollback or duplicating input.
        await conn.event(.routeSwitching)
        #expect(!active.canInput && active.inputPaused)
        active.compose("dropped-while-switching", allowed: true)
        active.attach(columns: 68, rows: 24)
        let upgraded = Companion.Welcome(version: 1, name: "Mac", runnerVersion: "0.24.0", platform: "macos", features: features)
        await conn.event(.routeSwitched(.lan, DirectEndpoint(address: "192.168.1.5", port: 41920), upgraded))
        try await waitUntil {
            let attaches = await conn.messages.compactMap { msg -> Companion.AttachRequest? in
                if case .attach(let req) = msg { return req }
                return nil
            }
            return attaches.contains { $0.session == "shell" && $0.resume == 11 }
        }
        let messagesAfterRouteSwitch = await conn.messages
        let attaches = messagesAfterRouteSwitch.compactMap { msg -> Companion.AttachRequest? in
            if case .attach(let req) = msg { return req }
            return nil
        }
        #expect(attaches.filter { $0.session == "home-shell" }.count == 1, "Pruned closed sibling must never reattach on route switch")
        let routeResumeAttach = try #require(attaches.last { $0.session == "shell" })
        #expect(routeResumeAttach.resume == 11 && routeResumeAttach.cols == 68 && routeResumeAttach.rows == 24)
        #expect(active.revision == revisionBefore && active.replay.count == replayCountBefore)
        #expect(rig.text.contains("PRIOR-LINE"))

        // Deliver replacement snapshot after non-resumed scripted reply + verify fresh input delivers exactly once.
        try deliverSnapshotAndOutput(to: active, session: "shell", snapshotText: "PRIOR-LINE\r\nRX 1\r\n", seq: 12, cols: 68, rows: 24)
        await rig.flush()
        #expect(active.canInput && active.output.capacity == 0)
        active.compose("cmd-2", allowed: true)
        await active.drainCommands()
        await conn.expectInputs(["cmd-1\r", "cmd-2\r"], from: active)

        // Reconnect: verify #150 recovery order (resume attach before overview before follow/feed) and no reattach for pruned sibling.
        let countBeforeReconnect = await conn.messages.count
        await conn.state(.reconnecting)
        await conn.state(.connected)
        try await waitUntil {
            let tail = Array((await conn.messages).dropFirst(countBeforeReconnect))
            return tail.contains { if case .feed(let req) = $0 { return req.mission == "562" }; return false }
        }
        let reconnectTail = Array((await conn.messages).dropFirst(countBeforeReconnect))
        let resumeIdx = try #require(reconnectTail.firstIndex {
            if case .attach(let req) = $0 { return req.session == "shell" && req.resume == 12 }
            return false
        })
        let overviewIdx = try #require(reconnectTail.firstIndex { if case .overview = $0 { return true }; return false })
        let followIdx = try #require(reconnectTail.firstIndex { if case .follow(let req) = $0 { return req.mission == "562" }; return false })
        let feedIdx = try #require(reconnectTail.firstIndex { if case .feed(let req) = $0 { return req.mission == "562" }; return false })
        #expect(resumeIdx < overviewIdx && overviewIdx < followIdx && followIdx < feedIdx)
        #expect(!reconnectTail.contains { if case .attach(let req) = $0 { return req.session == "home-shell" }; return false })

        // Deliver fresh output after reconnect and confirm third input still delivers exactly once.
        try deliverSnapshotAndOutput(to: active, session: "shell", snapshotText: "PRIOR-LINE\r\nRX 1\r\n", outputText: "RX 2\r\n", seq: 13, cols: 68, rows: 24)
        await rig.flush()
        #expect(rig.text.contains("RX 2") && active.output.capacity == 0)
        active.compose("cmd-3", allowed: true)
        await active.drainCommands()
        await conn.expectInputs(["cmd-1\r", "cmd-2\r", "cmd-3\r"], from: active)

        overview = host.overview ?? overview
        #expect(overview.sessions["home-shell"] == nil)
        await rig.close(detaching: true)
        await host.stop()
    }
}
