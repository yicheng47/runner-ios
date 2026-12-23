import Darwin
import Foundation
import os
import QuartzCore
import SwiftUI
import Testing
import UIKit
@testable import Runner

private struct MemorySnapshot: Sendable {
    let physFootprintBytes: UInt64
    let residentBytes: UInt64

    var physFootprintMiB: Double { Double(physFootprintBytes) / 1_048_576.0 }
    var residentMiB: Double { Double(residentBytes) / 1_048_576.0 }

    static func current() -> MemorySnapshot {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return MemorySnapshot(physFootprintBytes: 0, residentBytes: 0) }
        return MemorySnapshot(physFootprintBytes: info.phys_footprint, residentBytes: info.resident_size)
    }
}

private func threadCPUMs(for thread: mach_port_t) -> Double {
    var info = thread_basic_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
            thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), intPtr, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return 0 }
    let userMs = Double(info.user_time.seconds) * 1_000.0 + Double(info.user_time.microseconds) / 1_000.0
    let sysMs = Double(info.system_time.seconds) * 1_000.0 + Double(info.system_time.microseconds) / 1_000.0
    return userMs + sysMs
}

private func currentMainThreadCPUMs() -> Double {
    threadCPUMs(for: pthread_mach_thread_np(pthread_self()))
}

private func pumpMainRunLoopOnce(seconds: CFTimeInterval = 0.002) {
    _ = CFRunLoopRunInMode(.defaultMode, seconds, true)
}

private func durationMs(_ duration: Duration) -> Double {
    let c = duration.components
    return Double(c.seconds) * 1_000.0 + Double(c.attoseconds) / 1_000_000_000_000_000.0
}

private struct SampleStats: Sendable {
    let count: Int
    let median: Double
    let p95: Double
    let min: Double
    let max: Double
    let mean: Double
    let iqr: Double

    init(_ samples: [Double]) {
        let sorted = samples.sorted()
        count = sorted.count
        guard !sorted.isEmpty else {
            median = 0; p95 = 0; min = 0; max = 0; mean = 0; iqr = 0
            return
        }
        min = sorted.first!
        max = sorted.last!
        mean = sorted.reduce(0, +) / Double(sorted.count)
        median = Self.percentile(sorted, 0.50)
        p95 = Self.percentile(sorted, 0.95)
        iqr = Self.percentile(sorted, 0.75) - Self.percentile(sorted, 0.25)
    }

    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard sorted.count > 1 else { return sorted[0] }
        let idx = p * Double(sorted.count - 1)
        let lo = Int(floor(idx))
        let hi = Int(ceil(idx))
        if lo == hi { return sorted[lo] }
        let frac = idx - Double(lo)
        return sorted[lo] + (sorted[hi] - sorted[lo]) * frac
    }

    var formatted: String {
        String(format: "med=%.3f p95=%.3f iqr=%.3f min=%.3f max=%.3f (n=%d)", median, p95, iqr, min, max, count)
    }
}

private enum SyntheticFeedBuilder {
    private struct WireEntry: Encodable {
        let id: String
        let ts: String
        let from: String
        let to: [String]
        let kind: String
        let text: String?
        let question: String?
        let prompt: String?
        let choices: [String]?
        let signal: String?
        let payload: JSONValue?
    }

    static func timestamp(for index: Int) -> String {
        let dayOffset = index / 86_400
        let secOfDay = index % 86_400
        let hour = secOfDay / 3_600
        let minute = (secOfDay % 3_600) / 60
        let second = secOfDay % 60
        let day = 1 + dayOffset
        return String(format: "2026-11-%02dT%02d:%02d:%02dZ", day, hour, minute, second)
    }

    static func makeEntries(range: Range<Int>, openAskIndex: Int? = nil) throws -> [Companion.FeedEntry] {
        var wire: [WireEntry] = []
        wire.reserveCapacity(range.count)
        for i in range {
            let id = String(format: "e%06d", i)
            let ts = timestamp(for: i)
            if let openAskIndex, i == openAskIndex {
                wire.append(WireEntry(
                    id: id, ts: ts, from: "lead", to: ["human"], kind: "ask",
                    text: nil, question: "open-ask-\(i)",
                    prompt: "Should we keep `mergeFeed` unchanged for **\(i)** entries?",
                    choices: ["Keep full merge", "Add append fast path"],
                    signal: nil, payload: nil
                ))
            } else if i % 20 == 5 {
                wire.append(WireEntry(
                    id: id, ts: ts, from: "lead", to: ["human"], kind: "ask",
                    text: nil, question: "hist-ask-\(i)",
                    prompt: "Approve step **\(i)** with `make test`?",
                    choices: ["Approve", "Revise"],
                    signal: nil, payload: nil
                ))
            } else if i % 20 == 7 && i >= 2 {
                wire.append(WireEntry(
                    id: id, ts: ts, from: "human", to: [], kind: "answer",
                    text: "Approve", question: "hist-ask-\(i - 2)",
                    prompt: nil, choices: nil, signal: nil, payload: nil
                ))
            } else if i % 20 == 12 {
                wire.append(WireEntry(
                    id: id, ts: ts, from: "coder", to: ["lead"], kind: "signal",
                    text: nil, question: nil, prompt: nil, choices: nil,
                    signal: "checkpoint", payload: .object(["message": .string("Completed pass \(i)")])
                ))
            } else if i % 40 == 0 {
                let text = """
                ### Checkpoint \(i)
                Updated `HostStore.mergeFeed` and ran focused checks.
                ```swift
                let count = entries.count // \(i)
                assert(count > 0)
                ```
                """
                wire.append(WireEntry(
                    id: id, ts: ts, from: "coder", to: ["reviewer"], kind: "message",
                    text: text, question: nil, prompt: nil, choices: nil, signal: nil, payload: nil
                ))
            } else if i % 40 == 20 {
                let text = """
                Summary at entry **\(i)** (https://example.com/run/\(i)):
                | Stage | Count | Status |
                | :--- | ---: | :---: |
                | Store | \(i) | ok |
                | View | \(i + 1) | ok |
                """
                wire.append(WireEntry(
                    id: id, ts: ts, from: "reviewer", to: ["coder"], kind: "message",
                    text: text, question: nil, prompt: nil, choices: nil, signal: nil, payload: nil
                ))
            } else {
                let senders = ["coder", "lead", "reviewer", "human"]
                let sender = senders[i % senders.count]
                let to: [String] = (i % 3 == 0) ? ["lead"] : (i % 5 == 0 ? ["coder"] : [])
                let body = (i % 4 == 0)
                    ? "Entry \(i): checked `HostStore` projection and verified layout bounds.\nSecond line of synthetic entry \(i) with realistic wrapping length across the phone viewport."
                    : "Entry \(i): concise progress note from \(sender) on mission feed profiling."
                wire.append(WireEntry(
                    id: id, ts: ts, from: sender, to: to, kind: "message",
                    text: body, question: nil, prompt: nil, choices: nil, signal: nil, payload: nil
                ))
            }
        }
        let data = try JSONEncoder().encode(wire)
        return try JSONDecoder().decode([Companion.FeedEntry].self, from: data)
    }

    static func encodeJSONValue<T: Encodable>(_ value: T) throws -> JSONValue {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }
}

private final class FeedBenchmarkConnection: CompanionConnection, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var deliver: (@Sendable (HostEvent) async -> Void)?
        var lifetime: CheckedContinuation<Void, Never>?
        var stopped = false
        var overviewJSON: JSONValue = .null
        var catalogJSON: JSONValue = .null
        var initialPageJSON: JSONValue = .null
        var olderPagesJSON: [String: JSONValue] = [:]
        var lastFeedRequestReturnInstant: ContinuousClock.Instant?
        var unfollowedMissions: [String] = []
    }

    init(
        overview: Companion.Overview,
        initialPage: Companion.FeedPage,
        olderPages: [String: Companion.FeedPage] = [:]
    ) throws {
        let overviewJSON = try SyntheticFeedBuilder.encodeJSONValue(overview)
        let catalog = Companion.Catalog(
            roles: [],
            runtimes: [],
            accounts: [.init(id: "default", name: "Default")],
            activeAccount: "default",
            crews: [],
            projects: overview.projects.map { .init(id: $0.id, name: $0.name, path: "/Users/demo/repos/\($0.name)") },
            recentFolders: []
        )
        let catalogJSON = try SyntheticFeedBuilder.encodeJSONValue(catalog)
        let initialPageJSON = try SyntheticFeedBuilder.encodeJSONValue(initialPage)
        var encodedOlder: [String: JSONValue] = [:]
        encodedOlder.reserveCapacity(olderPages.count)
        for (cursor, page) in olderPages {
            encodedOlder[cursor] = try SyntheticFeedBuilder.encodeJSONValue(page)
        }
        let encodedOlderSnapshot = encodedOlder
        lock.withLock {
            $0.overviewJSON = overviewJSON
            $0.catalogJSON = catalogJSON
            $0.initialPageJSON = initialPageJSON
            $0.olderPagesJSON = encodedOlderSnapshot
        }
    }

    func setPages(initialPage: Companion.FeedPage, olderPages: [String: Companion.FeedPage]) throws {
        let initialJSON = try SyntheticFeedBuilder.encodeJSONValue(initialPage)
        var encodedOlder: [String: JSONValue] = [:]
        encodedOlder.reserveCapacity(olderPages.count)
        for (cursor, page) in olderPages {
            encodedOlder[cursor] = try SyntheticFeedBuilder.encodeJSONValue(page)
        }
        let encodedOlderSnapshot = encodedOlder
        lock.withLock {
            $0.initialPageJSON = initialJSON
            $0.olderPagesJSON = encodedOlderSnapshot
        }
    }

    var lastFeedRequestReturnInstant: ContinuousClock.Instant? {
        lock.withLock { $0.lastFeedRequestReturnInstant }
    }

    func didUnfollow(_ mission: String) -> Bool {
        lock.withLock { $0.unfollowedMissions.contains(mission) }
    }

    func run(
        secret: PairingSecret?,
        pairing: PairedComputer?,
        name: String,
        fingerprint: String,
        deliver: @escaping @Sendable (HostEvent) async -> Void
    ) async {
        lock.withLock {
            $0.deliver = deliver
            $0.stopped = false
        }
        let welcome = Companion.Welcome(
            version: 1,
            name: "Mac",
            runnerVersion: "0.24.0",
            platform: "macos",
            features: MockConnection.features
        )
        await deliver(.route(.relay, nil))
        await deliver(.state(.connected))
        let applied = AppliedMessage()
        await deliver(.message(.welcome(welcome), applied))
        await applied.wait()

        let alreadyStopped = lock.withLock { $0.stopped }
        guard !alreadyStopped else { return }
        await withCheckedContinuation { continuation in
            let resumeImmediately = lock.withLock { state -> Bool in
                if state.stopped { return true }
                state.lifetime = continuation
                return false
            }
            if resumeImmediately { continuation.resume() }
        }
    }

    func stop(detaching: [String]) async {
        let continuation = lock.withLock { state -> CheckedContinuation<Void, Never>? in
            state.stopped = true
            state.deliver = nil
            let c = state.lifetime
            state.lifetime = nil
            return c
        }
        continuation?.resume()
    }

    func request(_ make: @Sendable (UInt64) -> Companion.ClientMessage) async throws -> JSONValue {
        let message = make(1)
        switch message {
        case .overview:
            return lock.withLock { $0.overviewJSON }
        case .catalog:
            return lock.withLock { $0.catalogJSON }
        case .follow, .markViewed:
            return .object([:])
        case .unfollow(let req):
            lock.withLock { $0.unfollowedMissions.append(req.mission) }
            return .object([:])
        case .feed(let req):
            let payload: JSONValue = lock.withLock { state in
                state.lastFeedRequestReturnInstant = ContinuousClock.now
                if let before = req.before {
                    return state.olderPagesJSON[before] ?? .object(["entries": .array([]), "before": .null])
                }
                return state.initialPageJSON
            }
            return payload
        default:
            return .object([:])
        }
    }

    struct AppliedCapture: Sendable {
        let instant: ContinuousClock.Instant
        let mainThreadCPUMs: Double
    }

    @MainActor
    @discardableResult
    func deliverFeedAppended(
        mission: String,
        entries: [Companion.FeedEntry]
    ) async -> AppliedCapture {
        let mainThread = pthread_mach_thread_np(pthread_self())
        guard let deliver = lock.withLock({ $0.deliver }) else {
            return AppliedCapture(instant: ContinuousClock.now, mainThreadCPUMs: threadCPUMs(for: mainThread))
        }
        let captured = OSAllocatedUnfairLock<AppliedCapture?>(initialState: nil)
        let applied = AppliedMessage {
            captured.withLock {
                $0 = AppliedCapture(instant: ContinuousClock.now, mainThreadCPUMs: threadCPUMs(for: mainThread))
            }
        }
        await deliver(.message(.feedAppended(.init(mission: mission, entries: entries)), applied))
        return captured.withLock { $0 } ?? AppliedCapture(instant: ContinuousClock.now, mainThreadCPUMs: threadCPUMs(for: mainThread))
    }
}

@Suite(.serialized)
@MainActor
struct MissionFeedPerformanceTests {
    private let mac = MockData.mac
    private var missionID: MissionID { MissionID(host: mac, local: "562") }

    private struct ProfileConfig {
        let fullMode: Bool
        let sizes: [Int]
        let storeSingleWarmups: Int
        let storeSingleReps: Int
        let storeBurstWarmups: Int
        let storeBurstReps: Int
        let storeOlderWarmups: Int
        let storeOlderReps: Int
        let uiSingleWarmups: Int
        let uiSingleReps: Int
        let uiBurstWarmups: Int
        let uiBurstReps: Int
        let uiOlderWarmups: Int
        let uiOlderReps: Int

        static func fromEnvironment() -> ProfileConfig {
            let env = ProcessInfo.processInfo.environment
            let full = env["FEED_PROFILE"] == "1"
            if !full {
                return ProfileConfig(
                    fullMode: false,
                    sizes: [100],
                    storeSingleWarmups: 1,
                    storeSingleReps: 2,
                    storeBurstWarmups: 1,
                    storeBurstReps: 1,
                    storeOlderWarmups: 1,
                    storeOlderReps: 1,
                    uiSingleWarmups: 1,
                    uiSingleReps: 2,
                    uiBurstWarmups: 1,
                    uiBurstReps: 1,
                    uiOlderWarmups: 1,
                    uiOlderReps: 1
                )
            }
            let parsedSizes: [Int]
            if let raw = env["FEED_PROFILE_SIZES"], !raw.isEmpty {
                let ints = raw.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }.filter { $0 >= 100 }
                parsedSizes = ints.isEmpty ? [100, 1_000, 5_000, 10_000] : ints
            } else {
                parsedSizes = [100, 1_000, 5_000, 10_000]
            }
            return ProfileConfig(
                fullMode: true,
                sizes: parsedSizes,
                storeSingleWarmups: 5,
                storeSingleReps: 30,
                storeBurstWarmups: 3,
                storeBurstReps: 10,
                storeOlderWarmups: 3,
                storeOlderReps: 10,
                uiSingleWarmups: 3,
                uiSingleReps: 12,
                uiBurstWarmups: 2,
                uiBurstReps: 5,
                uiOlderWarmups: 2,
                uiOlderReps: 5
            )
        }
    }

    private func makeBenchmarkHosts(
        overview: Companion.Overview,
        connection: FeedBenchmarkConnection
    ) async throws -> (Hosts, HostStore, () -> Void) {
        let name = "perf-\(UUID().uuidString.lowercased())"
        let keychain = KeychainStore(service: name)
        try keychain.saveDeviceCredential("mock")
        let publicKey = MockData.macKey
        let fingerprint = ComputerFingerprint.format(publicKey)
        let computer = AccountComputer(
            id: fingerprint,
            relayHostID: "1",
            name: "Mac",
            info: .init(platform: "macos", runnerVersion: "0.24.0"),
            fingerprint: fingerprint,
            online: true
        )
        try keychain.saveComputer(PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: publicKey, name: "Mac", pairedAt: Date()))
        MockDirectory.serve([computer], at: name)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let session = URLSession(configuration: config)
        let defaults = UserDefaults(suiteName: name)!
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://\(name).test")!, session: session),
            keychain: keychain,
            connectionFactory: { _, _ in connection }
        )
        hosts.setActive(true)
        for _ in 0..<400 {
            if let host = hosts.computer(mac), host.overview != nil, host.state == .connected, !host.features.isEmpty {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        let host = try #require(hosts.computer(mac))
        try #require(host.overview != nil && host.state == .connected)
        let cleanup = {
            host.forget()
            hosts.setActive(false)
            session.invalidateAndCancel()
            try? keychain.deleteDeviceCredential()
            try? keychain.savePendingSignOuts([])
            try? keychain.deleteComputer(fingerprint: fingerprint)
            MockDirectory.remove(name)
        }
        return (hosts, host, cleanup)
    }

    private func findFeedTableView(in view: UIView) -> UITableView? {
        if let tv = view as? UITableView, tv.accessibilityIdentifier == "mission.feed" {
            return tv
        }
        for sub in view.subviews {
            if let found = findFeedTableView(in: sub) { return found }
        }
        return nil
    }

    private struct UIFlushMetrics {
        let wallMs: Double
        let cpuMs: Double
        let passes: Int
        let usedRunLoop: Bool
    }

    private func flushHostedUI(
        window: UIWindow,
        until condition: () -> Bool
    ) throws -> UIFlushMetrics {
        let t0 = ContinuousClock.now
        let cpu0 = currentMainThreadCPUMs()
        var passes = 0
        var usedRunLoop = false

        window.setNeedsLayout()
        window.layoutIfNeeded()
        CATransaction.flush()
        passes += 1

        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() && ContinuousClock.now < deadline {
            usedRunLoop = true
            pumpMainRunLoopOnce(seconds: 0.002)
            CATransaction.flush()
            window.layoutIfNeeded()
            passes += 1
        }
        window.layoutIfNeeded()
        CATransaction.flush()

        let wallMs = durationMs(ContinuousClock.now - t0)
        let cpuMs = max(0, currentMainThreadCPUMs() - cpu0)
        try #require(condition(), "Hosted UI completion signal did not fire within timeout")
        return UIFlushMetrics(wallMs: wallMs, cpuMs: cpuMs, passes: passes, usedRunLoop: usedRunLoop)
    }

    private func hostMissionWindow(
        hosts: Hosts,
        host: HostStore,
        expectedInitialCount: Int
    ) async throws -> (UIWindow, UITableView, () -> Void) {
        let controller = UIHostingController(rootView: ContentView().environment(hosts))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let bounds = scene.coordinateSpace.bounds
        window.frame = bounds.width > 0 ? bounds : CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        CATransaction.flush()

        hosts.path.append(.mission(missionID))
        let navDeadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < navDeadline {
            let expectedRows = host.feedProjection(for: "562").events.count + (host.feedBefore["562"] != nil ? 1 : 0)
            if let nav = SwipeBackDelegate.shared.navigation,
               nav.viewControllers.count == 2,
               nav.transitionCoordinator == nil,
               host.feeds["562"]?.count == expectedInitialCount,
               let tv = findFeedTableView(in: window),
               tv.numberOfRows(inSection: 0) >= expectedRows {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
            window.layoutIfNeeded()
        }
        // Let initial navigation transition settle before any timed measurement starts.
        try await Task.sleep(for: .milliseconds(200))
        window.layoutIfNeeded()
        CATransaction.flush()

        let tableView = try #require(findFeedTableView(in: window))
        try #require(host.feeds["562"]?.count == expectedInitialCount)
        let teardown = {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }
        return (window, tableView, teardown)
    }

    private func makeOverview(openAskIndex: Int) -> Companion.Overview {
        var overview = MockData.overview(for: mac)
        overview.missions[0].asks = [
            Companion.Ask(
                question: "open-ask-\(openAskIndex)",
                from: "lead",
                prompt: "Should we keep `mergeFeed` unchanged for **\(openAskIndex)** entries?",
                choices: ["Keep full merge", "Add append fast path"]
            )
        ]
        return overview
    }

    @Test func missionFeedProfileWorkload() async throws {
        let cfg = ProfileConfig.fromEnvironment()
        var isDebugOpt = false
        assert({ isDebugOpt = true; return true }())
        let optLabel = isDebugOpt ? "unoptimized (-Onone)" : "optimized (-O)"
        let envLabel = ProcessInfo.processInfo.environment["FEED_PROFILE_LABEL"]
        let buildConfig = envLabel.map { "\($0) [\(optLabel)]" } ?? optLabel
        let sceneBounds = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first?.coordinateSpace.bounds ?? .zero
        print("=== FEED PROFILE START ===")
        print("mode=\(cfg.fullMode ? "FULL" : "SMOKE") build=\(buildConfig) window=\(Int(sceneBounds.width))x\(Int(sceneBounds.height)) sizes=\(cfg.sizes)")

        for size in cfg.sizes {
            try await runSizeProfile(size: size, cfg: cfg)
        }
        print("=== FEED PROFILE END ===")
    }

    private func runSizeProfile(size: Int, cfg: ProfileConfig) async throws {
        let olderPageSize = 100
        let burstCount = 20
        let totalStoreSingleExtras = cfg.storeSingleWarmups + cfg.storeSingleReps + 5
        let totalBurstExtras = (cfg.storeBurstWarmups + cfg.storeBurstReps) * burstCount * 2 + 5
        let totalUIExtras = (cfg.uiSingleWarmups + cfg.uiSingleReps) * 2 + (cfg.uiBurstWarmups + cfg.uiBurstReps) * burstCount * 3 + 50
        let maxExtras = max(totalStoreSingleExtras, totalBurstExtras, totalUIExtras)

        // Let any prior size's autoreleased UI/window resources settle before sampling memory baseline.
        try await Task.sleep(for: .milliseconds(150))
        let memBeforeDataset = MemorySnapshot.current()
        // Indices [0 ..< olderPageSize] = older page; [olderPageSize ..< olderPageSize + size] = initial N entries;
        // [olderPageSize + size ..< ...] = live append pool.
        // Place the open ask inside initialPage (first 100 of baseEntries) so loadFeed does not auto-consume olderPage during setup.
        let openAskIndex = olderPageSize + 60
        let allEntries = try SyntheticFeedBuilder.makeEntries(
            range: 0 ..< (olderPageSize + size + maxExtras),
            openAskIndex: openAskIndex
        )
        let olderEntries = Array(allEntries[0 ..< olderPageSize])
        let baseEntries = Array(allEntries[olderPageSize ..< (olderPageSize + size)])
        let livePool = Array(allEntries[(olderPageSize + size)...])
        let olderCursor = baseEntries[0].id
        let olderPage = Companion.FeedPage(entries: olderEntries, before: nil)
        let olderPageJSON = try SyntheticFeedBuilder.encodeJSONValue(olderPage)
        let overview = makeOverview(openAskIndex: openAskIndex)
        let memAfterDataset = MemorySnapshot.current()

        // 0. Standalone JSONValue -> FeedPage decode cost for 100-entry older page.
        var decodeSamples: [Double] = []
        for rep in 0 ..< (cfg.storeOlderWarmups + cfg.storeOlderReps) {
            let t0 = ContinuousClock.now
            _ = try olderPageJSON.decode(Companion.FeedPage.self)
            let dt = durationMs(ContinuousClock.now - t0)
            if rep >= cfg.storeOlderWarmups { decodeSamples.append(dt) }
        }
        print("[N=\(size)] older_page_json_decode_100: \(SampleStats(decodeSamples).formatted)")

        // 1. Store-only & Store+Projection single live append (1 entry), bursts and older-page load.
        let initialPage = Companion.FeedPage(entries: Array(baseEntries.prefix(100)), before: olderCursor)
        do {
            // 1a. Store merge WITHOUT cached projection (unprojected mission), isolated in its own scope.
            let conn = try FeedBenchmarkConnection(overview: overview, initialPage: initialPage, olderPages: [olderCursor: olderPage])
            let (_, host, cleanup) = try await makeBenchmarkHosts(overview: overview, connection: conn)
            defer { cleanup() }

            await host.loadFeed("562")
            if size > 100 {
                await conn.deliverFeedAppended(mission: "562", entries: Array(baseEntries.dropFirst(100)))
            }
            try #require(host.feeds["562"]?.count == size)

            var storeOnlyTotalWall: [Double] = []
            var storeOnlyTotalCPU: [Double] = []
            var poolCursor = 0
            for rep in 0 ..< (cfg.storeSingleWarmups + cfg.storeSingleReps) {
                let nextEntry = livePool[poolCursor]; poolCursor += 1
                let t0 = ContinuousClock.now
                let cpu0 = currentMainThreadCPUMs()
                let applied = await conn.deliverFeedAppended(mission: "562", entries: [nextEntry])
                if rep >= cfg.storeSingleWarmups {
                    storeOnlyTotalWall.append(durationMs(applied.instant - t0))
                    storeOnlyTotalCPU.append(max(0, applied.mainThreadCPUMs - cpu0))
                }
            }
            print("[N=\(size)] store_only_1_entry_total_wall: \(SampleStats(storeOnlyTotalWall).formatted)")
            print("[N=\(size)] store_only_1_entry_total_cpu: \(SampleStats(storeOnlyTotalCPU).formatted)")
        }

        do {
            // 1b. Fresh single store at exact N with cached projection (store and proj memory sampled on one store).
            let conn2 = try FeedBenchmarkConnection(overview: overview, initialPage: initialPage, olderPages: [olderCursor: olderPage])
            let (_, host2, cleanup2) = try await makeBenchmarkHosts(overview: overview, connection: conn2)
            defer { cleanup2() }
            await host2.loadFeed("562")
            if size > 100 {
                await conn2.deliverFeedAppended(mission: "562", entries: Array(baseEntries.dropFirst(100)))
            }
            try #require(host2.feeds["562"]?.count == size)
            let memAfterStore = MemorySnapshot.current()

            let projection = host2.feedProjection(for: "562")
            let baseProjectedCount = projection.events.count
            try #require(baseProjectedCount > 0 && baseProjectedCount <= size)
            let memAfterProjection = MemorySnapshot.current()

            var dataTotalWall: [Double] = []
            var dataTotalCPU: [Double] = []
            var poolCursor = 0
            for rep in 0 ..< (cfg.storeSingleWarmups + cfg.storeSingleReps) {
                let nextEntry = livePool[poolCursor]; poolCursor += 1
                let t0 = ContinuousClock.now
                let cpu0 = currentMainThreadCPUMs()
                let applied = await conn2.deliverFeedAppended(mission: "562", entries: [nextEntry])
                if rep >= cfg.storeSingleWarmups {
                    dataTotalWall.append(durationMs(applied.instant - t0))
                    dataTotalCPU.append(max(0, applied.mainThreadCPUMs - cpu0))
                }
            }
            print("[N=\(size)] data_1_entry_total_wall: \(SampleStats(dataTotalWall).formatted)")
            print("[N=\(size)] data_1_entry_total_cpu: \(SampleStats(dataTotalCPU).formatted)")

            // 1c. Store + projection bursts: 20x1 sequential and 1x20 batched.
            var burst20x1Ms: [Double] = []
            var burst1x20Ms: [Double] = []
            for rep in 0 ..< (cfg.storeBurstWarmups + cfg.storeBurstReps) {
                let cSeq = try FeedBenchmarkConnection(overview: overview, initialPage: initialPage, olderPages: [olderCursor: olderPage])
                let (_, hSeq, cleanSeq) = try await makeBenchmarkHosts(overview: overview, connection: cSeq)
                await hSeq.loadFeed("562")
                if size > 100 { await cSeq.deliverFeedAppended(mission: "562", entries: Array(baseEntries.dropFirst(100))) }
                _ = hSeq.feedProjection(for: "562")
                let t0 = ContinuousClock.now
                for b in 0 ..< burstCount {
                    await cSeq.deliverFeedAppended(mission: "562", entries: [livePool[b]])
                }
                let dtSeq = durationMs(ContinuousClock.now - t0)
                try #require(hSeq.feeds["562"]?.count == size + burstCount)
                cleanSeq()

                let cBat = try FeedBenchmarkConnection(overview: overview, initialPage: initialPage, olderPages: [olderCursor: olderPage])
                let (_, hBat, cleanBat) = try await makeBenchmarkHosts(overview: overview, connection: cBat)
                await hBat.loadFeed("562")
                if size > 100 { await cBat.deliverFeedAppended(mission: "562", entries: Array(baseEntries.dropFirst(100))) }
                _ = hBat.feedProjection(for: "562")
                let batchSlice = Array(livePool[0 ..< burstCount])
                let t1 = ContinuousClock.now
                await cBat.deliverFeedAppended(mission: "562", entries: batchSlice)
                let dtBat = durationMs(ContinuousClock.now - t1)
                try #require(hBat.feeds["562"]?.count == size + burstCount)
                cleanBat()

                if rep >= cfg.storeBurstWarmups {
                    burst20x1Ms.append(dtSeq)
                    burst1x20Ms.append(dtBat)
                }
            }
            print("[N=\(size)] data_burst_20x1_wall: \(SampleStats(burst20x1Ms).formatted)")
            print("[N=\(size)] data_burst_1x20_wall: \(SampleStats(burst1x20Ms).formatted)")

            // 1d. Store + projection olderFeed (100 entries prepended at exact N).
            var olderDataTotalMs: [Double] = []
            for rep in 0 ..< (cfg.storeOlderWarmups + cfg.storeOlderReps) {
                let cOld = try FeedBenchmarkConnection(overview: overview, initialPage: initialPage, olderPages: [olderCursor: olderPage])
                let (_, hOld, cleanOld) = try await makeBenchmarkHosts(overview: overview, connection: cOld)
                await hOld.loadFeed("562")
                if size > 100 { await cOld.deliverFeedAppended(mission: "562", entries: Array(baseEntries.dropFirst(100))) }
                let pOld = hOld.feedProjection(for: "562")
                try #require(pOld.events.count == baseProjectedCount)

                await hOld.olderFeed("562")
                let tDone = ContinuousClock.now
                try #require(hOld.feeds["562"]?.count == size + olderPageSize)
                try #require(pOld.events.count > baseProjectedCount)
                let reqRet = try #require(cOld.lastFeedRequestReturnInstant)
                if rep >= cfg.storeOlderWarmups {
                    olderDataTotalMs.append(durationMs(tDone - reqRet))
                }
                cleanOld()
            }
            print("[N=\(size)] data_older_page_100_total_wall: \(SampleStats(olderDataTotalMs).formatted)")

            print(String(
                format: "[N=%d] mem_store_stage physMiB: before=%.2f dataset=%.2f(+%.2f) store=%.2f(+%.2f) proj=%.2f(+%.2f) | rssMiB: before=%.2f proj=%.2f",
                size,
                memBeforeDataset.physFootprintMiB,
                memAfterDataset.physFootprintMiB, memAfterDataset.physFootprintMiB - memBeforeDataset.physFootprintMiB,
                memAfterStore.physFootprintMiB, memAfterStore.physFootprintMiB - memAfterDataset.physFootprintMiB,
                memAfterProjection.physFootprintMiB, memAfterProjection.physFootprintMiB - memAfterStore.physFootprintMiB,
                memBeforeDataset.residentMiB, memAfterProjection.residentMiB
            ))
        }

        // 2. Hosted SwiftUI + UIKit MissionView measurements.
        do {
            let initialPage = Companion.FeedPage(entries: Array(baseEntries.prefix(100)), before: olderCursor)
            let conn = try FeedBenchmarkConnection(overview: overview, initialPage: initialPage, olderPages: [olderCursor: olderPage])
            let (hosts, host, cleanup) = try await makeBenchmarkHosts(overview: overview, connection: conn)
            defer { cleanup() }

            // Pre-seed the feed before opening MissionView so initial load renders the full N-entry history.
            await host.loadFeed("562")
            if size > 100 {
                await conn.deliverFeedAppended(mission: "562", entries: Array(baseEntries.dropFirst(100)))
            }
            try #require(host.feeds["562"]?.count == size)

            let (window, tableView, teardownWindow) = try await hostMissionWindow(
                hosts: hosts,
                host: host,
                expectedInitialCount: size
            )
            defer { teardownWindow() }
            let projection = host.feedProjection(for: "562")
            let hasEarlierRow = host.feedBefore["562"] != nil ? 1 : 0
            try #require(tableView.numberOfRows(inSection: 0) == projection.events.count + hasEarlierRow)
            let memHostedReady = MemorySnapshot.current()

            // 2a. Hosted 1-entry live append while SCROLLED UP (no scroll animation).
            // Anchor on a mid/upper row centered in the viewport so adjacent rows above it are already realized and self-sized before timing.
            let scrolledUpAnchorRow = max(hasEarlierRow + 5, (projection.events.count / 2) + hasEarlierRow)
            let scrolledUpAnchorPath = IndexPath(row: scrolledUpAnchorRow, section: 0)
            for _ in 0..<2 {
                tableView.scrollToRow(at: scrolledUpAnchorPath, at: .middle, animated: false)
                tableView.delegate?.scrollViewDidScroll?(tableView)
                window.layoutIfNeeded()
                CATransaction.flush()
            }
            try await Task.sleep(for: .milliseconds(150))
            window.layoutIfNeeded()
            CATransaction.flush()

            var uiUpDataWall: [Double] = []
            var uiUpUIWall: [Double] = []
            var uiUpTotalWall: [Double] = []
            var uiUpTotalCPU: [Double] = []
            var uiUpDataCPU: [Double] = []
            var uiUpUICPU: [Double] = []
            var uiUpRunLoopCount = 0
            var poolCursor = 0
            var expectedRawCount = size
            for rep in 0 ..< (cfg.uiSingleWarmups + cfg.uiSingleReps) {
                let nextEntry = livePool[poolCursor]; poolCursor += 1
                expectedRawCount += 1
                let anchorScreenYBefore = tableView.rectForRow(at: scrolledUpAnchorPath).minY - tableView.contentOffset.y

                let t0 = ContinuousClock.now
                let cpu0 = currentMainThreadCPUMs()
                let applied = await conn.deliverFeedAppended(mission: "562", entries: [nextEntry])
                let expectedRows = projection.events.count + hasEarlierRow
                let flush = try flushHostedUI(window: window) {
                    tableView.numberOfRows(inSection: 0) == expectedRows
                }
                let tEnd = ContinuousClock.now
                let cpuEnd = currentMainThreadCPUMs()

                let anchorScreenYAfter = tableView.rectForRow(at: scrolledUpAnchorPath).minY - tableView.contentOffset.y
                let maxYNow = max(-tableView.adjustedContentInset.top, tableView.contentSize.height + tableView.adjustedContentInset.bottom - tableView.bounds.height)
                if rep >= cfg.uiSingleWarmups {
                    try #require(abs(anchorScreenYAfter - anchorScreenYBefore) < 2, "Scrolled-up live append moved anchor row (rep=\(rep)): before=\(anchorScreenYBefore) after=\(anchorScreenYAfter)")
                }
                try #require(maxYNow - tableView.contentOffset.y > tableView.bounds.height, "Scrolled-up live append snapped toward bottom (rep=\(rep)): offset=\(tableView.contentOffset.y) maxY=\(maxYNow)")
                if rep >= cfg.uiSingleWarmups {
                    let dataWall = durationMs(applied.instant - t0)
                    let totalWall = durationMs(tEnd - t0)
                    let uiWall = max(0, durationMs(tEnd - applied.instant))
                    let totalCPU = max(0, cpuEnd - cpu0)
                    let dataCPU = max(0, applied.mainThreadCPUMs - cpu0)
                    let uiCPU = max(0, totalCPU - dataCPU)
                    uiUpDataWall.append(dataWall)
                    uiUpUIWall.append(uiWall)
                    uiUpTotalWall.append(totalWall)
                    uiUpTotalCPU.append(totalCPU)
                    uiUpDataCPU.append(dataCPU)
                    uiUpUICPU.append(uiCPU)
                    if flush.usedRunLoop { uiUpRunLoopCount += 1 }
                }
            }
            print("[N=\(size)] hosted_scrolled_up_1_entry_data_wall: \(SampleStats(uiUpDataWall).formatted)")
            print("[N=\(size)] hosted_scrolled_up_1_entry_ui_wall: \(SampleStats(uiUpUIWall).formatted) runLoop=\(uiUpRunLoopCount)/\(cfg.uiSingleReps)")
            print("[N=\(size)] hosted_scrolled_up_1_entry_total_wall: \(SampleStats(uiUpTotalWall).formatted)")
            print("[N=\(size)] hosted_scrolled_up_1_entry_data_cpu: \(SampleStats(uiUpDataCPU).formatted)")
            print("[N=\(size)] hosted_scrolled_up_1_entry_ui_cpu: \(SampleStats(uiUpUICPU).formatted)")
            print("[N=\(size)] hosted_scrolled_up_1_entry_total_cpu: \(SampleStats(uiUpTotalCPU).formatted)")

            // 2b. Hosted 1-entry live append while PINNED AT BOTTOM (follow).
            // Scroll cleanly to bottom first (untimed).
            let bottomRow = IndexPath(row: projection.events.count + hasEarlierRow - 1, section: 0)
            tableView.scrollToRow(at: bottomRow, at: .bottom, animated: false)
            tableView.layoutIfNeeded()
            let maxYBottom = max(-tableView.adjustedContentInset.top, tableView.contentSize.height + tableView.adjustedContentInset.bottom - tableView.bounds.height)
            tableView.setContentOffset(CGPoint(x: 0, y: maxYBottom), animated: false)
            tableView.delegate?.scrollViewDidScroll?(tableView)
            window.layoutIfNeeded()
            CATransaction.flush()
            try await Task.sleep(for: .milliseconds(50))

            var uiBotDataWall: [Double] = []
            var uiBotDataCPU: [Double] = []
            var uiBotCommitWall: [Double] = []
            var uiBotCommitTotalWall: [Double] = []
            var uiBotCommitCPU: [Double] = []
            var uiBotSettleCPU: [Double] = []
            for rep in 0 ..< (cfg.uiSingleWarmups + cfg.uiSingleReps) {
                let nextEntry = livePool[poolCursor]; poolCursor += 1
                expectedRawCount += 1

                let t0 = ContinuousClock.now
                let cpu0 = currentMainThreadCPUMs()
                let applied = await conn.deliverFeedAppended(mission: "562", entries: [nextEntry])
                let expectedRows = projection.events.count + hasEarlierRow
                let newLastIndexPath = IndexPath(row: expectedRows - 1, section: 0)
                _ = try flushHostedUI(window: window) {
                    tableView.numberOfRows(inSection: 0) == expectedRows
                }
                let tCommitEnd = ContinuousClock.now
                let cpuCommitEnd = currentMainThreadCPUMs()

                // Measure main-thread CPU to realize, display and settle bottom-follow on the newly appended row without counting animation wall sleep.
                let settleDeadline = ContinuousClock.now + .seconds(2)
                var settled = false
                while ContinuousClock.now < settleDeadline {
                    let maxY = max(-tableView.adjustedContentInset.top, tableView.contentSize.height + tableView.adjustedContentInset.bottom - tableView.bounds.height)
                    let visible = (tableView.indexPathsForVisibleRows ?? []).contains(newLastIndexPath)
                        && tableView.cellForRow(at: newLastIndexPath) != nil
                    if visible && abs(tableView.contentOffset.y - maxY) < 4 {
                        settled = true
                        break
                    }
                    pumpMainRunLoopOnce(seconds: 0.005)
                    window.layoutIfNeeded()
                }
                let cpuSettleEnd = currentMainThreadCPUMs()
                let finalMaxY = max(-tableView.adjustedContentInset.top, tableView.contentSize.height + tableView.adjustedContentInset.bottom - tableView.bounds.height)
                let finalVisible = (tableView.indexPathsForVisibleRows ?? []).contains(newLastIndexPath)
                    && tableView.cellForRow(at: newLastIndexPath) != nil
                try #require(
                    settled && finalVisible && abs(tableView.contentOffset.y - finalMaxY) < 40,
                    "Bottom-follow did not settle with visible last row (rep=\(rep)): settled=\(settled) visible=\(finalVisible) offset=\(tableView.contentOffset.y) maxY=\(finalMaxY)"
                )
                if rep >= cfg.uiSingleWarmups {
                    let dataWall = durationMs(applied.instant - t0)
                    let dataCPU = max(0, applied.mainThreadCPUMs - cpu0)
                    let commitUIWall = max(0, durationMs(tCommitEnd - applied.instant))
                    let commitTotalWall = durationMs(tCommitEnd - t0)
                    let commitUICPU = max(0, (cpuCommitEnd - cpu0) - dataCPU)
                    let settleUICPU = max(0, (cpuSettleEnd - cpu0) - dataCPU)
                    uiBotDataWall.append(dataWall)
                    uiBotDataCPU.append(dataCPU)
                    uiBotCommitWall.append(commitUIWall)
                    uiBotCommitTotalWall.append(commitTotalWall)
                    uiBotCommitCPU.append(commitUICPU)
                    uiBotSettleCPU.append(settleUICPU)
                }
                // Untimed drain so the previous rep's animated follow finishes completely before the next rep starts.
                try await Task.sleep(for: .milliseconds(80))
                window.layoutIfNeeded()
                CATransaction.flush()
            }
            print("[N=\(size)] hosted_bottom_1_entry_data_wall: \(SampleStats(uiBotDataWall).formatted)")
            print("[N=\(size)] hosted_bottom_1_entry_data_cpu: \(SampleStats(uiBotDataCPU).formatted)")
            print("[N=\(size)] hosted_bottom_1_entry_ui_commit_wall: \(SampleStats(uiBotCommitWall).formatted)")
            print("[N=\(size)] hosted_bottom_1_entry_commit_total_wall: \(SampleStats(uiBotCommitTotalWall).formatted)")
            print("[N=\(size)] hosted_bottom_1_entry_ui_commit_cpu: \(SampleStats(uiBotCommitCPU).formatted)")
            print("[N=\(size)] hosted_bottom_1_entry_ui_settle_cpu: \(SampleStats(uiBotSettleCPU).formatted)")

            // 2c. Hosted bursts (scrolled up): 20x1 sequential, 20x1 per-update, and 1x20 batched.
            let burstAnchorPath = IndexPath(row: scrolledUpAnchorRow, section: 0)
            tableView.scrollToRow(at: burstAnchorPath, at: .top, animated: false)
            tableView.delegate?.scrollViewDidScroll?(tableView)
            window.layoutIfNeeded()
            CATransaction.flush()
            try await Task.sleep(for: .milliseconds(100))

            var burstSeqDataWall: [Double] = []
            var burstSeqUIWall: [Double] = []
            var burstSeqTotalCPU: [Double] = []
            var burstPerUpdateDataWall: [Double] = []
            var burstPerUpdateUIWall: [Double] = []
            var burstPerUpdateTotalCPU: [Double] = []
            var burstBatchedDataWall: [Double] = []
            var burstBatchedUIWall: [Double] = []
            var burstBatchedTotalCPU: [Double] = []

            for rep in 0 ..< (cfg.uiBurstWarmups + cfg.uiBurstReps) {
                // 20x1 sequential pushes (each yields at AppliedMessage.applied(), followed by final UI flush)
                let tSeq0 = ContinuousClock.now
                let cpuSeq0 = currentMainThreadCPUMs()
                var seqDataSum = 0.0
                for _ in 0 ..< burstCount {
                    let e = livePool[poolCursor]; poolCursor += 1
                    expectedRawCount += 1
                    let td0 = ContinuousClock.now
                    let applied = await conn.deliverFeedAppended(mission: "562", entries: [e])
                    seqDataSum += durationMs(applied.instant - td0)
                }
                _ = try flushHostedUI(window: window) {
                    tableView.numberOfRows(inSection: 0) == projection.events.count + hasEarlierRow
                }
                let seqTotalWall = durationMs(ContinuousClock.now - tSeq0)
                let seqTotalCPU = max(0, currentMainThreadCPUMs() - cpuSeq0)
                if rep >= cfg.uiBurstWarmups {
                    burstSeqDataWall.append(seqDataSum)
                    burstSeqUIWall.append(max(0, seqTotalWall - seqDataSum))
                    burstSeqTotalCPU.append(seqTotalCPU)
                }

                // 20x1 per-update (explicit UI layout flush after each single entry)
                let tPF0 = ContinuousClock.now
                let cpuPF0 = currentMainThreadCPUMs()
                var pfDataSum = 0.0
                for _ in 0 ..< burstCount {
                    let e = livePool[poolCursor]; poolCursor += 1
                    expectedRawCount += 1
                    let td0 = ContinuousClock.now
                    let applied = await conn.deliverFeedAppended(mission: "562", entries: [e])
                    pfDataSum += durationMs(applied.instant - td0)
                    _ = try flushHostedUI(window: window) {
                        tableView.numberOfRows(inSection: 0) == projection.events.count + hasEarlierRow
                    }
                }
                let pfTotalWall = durationMs(ContinuousClock.now - tPF0)
                let pfTotalCPU = max(0, currentMainThreadCPUMs() - cpuPF0)
                if rep >= cfg.uiBurstWarmups {
                    burstPerUpdateDataWall.append(pfDataSum)
                    burstPerUpdateUIWall.append(max(0, pfTotalWall - pfDataSum))
                    burstPerUpdateTotalCPU.append(pfTotalCPU)
                }

                // 1x20 batched (single push with 20 entries, single UI commit)
                let batch = Array(livePool[poolCursor ..< (poolCursor + burstCount)])
                poolCursor += burstCount
                expectedRawCount += burstCount
                let tb0 = ContinuousClock.now
                let cpuBat0 = currentMainThreadCPUMs()
                let batApplied = await conn.deliverFeedAppended(mission: "562", entries: batch)
                _ = try flushHostedUI(window: window) {
                    tableView.numberOfRows(inSection: 0) == projection.events.count + hasEarlierRow
                }
                let batEnd = ContinuousClock.now
                let batCPU = max(0, currentMainThreadCPUMs() - cpuBat0)
                if rep >= cfg.uiBurstWarmups {
                    burstBatchedDataWall.append(durationMs(batApplied.instant - tb0))
                    burstBatchedUIWall.append(max(0, durationMs(batEnd - batApplied.instant)))
                    burstBatchedTotalCPU.append(batCPU)
                }
            }
            print("[N=\(size)] hosted_burst_20x1_seq_data_wall: \(SampleStats(burstSeqDataWall).formatted)")
            print("[N=\(size)] hosted_burst_20x1_seq_ui_wall: \(SampleStats(burstSeqUIWall).formatted)")
            print("[N=\(size)] hosted_burst_20x1_seq_total_cpu: \(SampleStats(burstSeqTotalCPU).formatted)")
            print("[N=\(size)] hosted_burst_20x1_perupdate_data_wall: \(SampleStats(burstPerUpdateDataWall).formatted)")
            print("[N=\(size)] hosted_burst_20x1_perupdate_ui_wall: \(SampleStats(burstPerUpdateUIWall).formatted)")
            print("[N=\(size)] hosted_burst_20x1_perupdate_total_cpu: \(SampleStats(burstPerUpdateTotalCPU).formatted)")
            print("[N=\(size)] hosted_burst_1x20_batched_data_wall: \(SampleStats(burstBatchedDataWall).formatted)")
            print("[N=\(size)] hosted_burst_1x20_batched_ui_wall: \(SampleStats(burstBatchedUIWall).formatted)")
            print("[N=\(size)] hosted_burst_1x20_batched_total_cpu: \(SampleStats(burstBatchedTotalCPU).formatted)")

            let memAfterBursts = MemorySnapshot.current()
            // Unfollow check: pop the mission screen, confirm .unfollow arrived, and confirm feed history is retained in HostStore.
            hosts.path.removeAll()
            let unfollowDeadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < unfollowDeadline {
                let popped = SwipeBackDelegate.shared.navigation.map {
                    $0.viewControllers.count == 1 && $0.transitionCoordinator == nil
                } ?? false
                if popped && conn.didUnfollow("562") {
                    break
                }
                try await Task.sleep(for: .milliseconds(25))
                window.layoutIfNeeded()
            }
            window.layoutIfNeeded()
            try #require(conn.didUnfollow("562"), "Leaving mission did not emit .unfollow before afterUnfollow sample")
            try #require(host.feeds["562"]?.count == expectedRawCount)
            let memAfterUnfollow = MemorySnapshot.current()
            print(String(
                format: "[N=%d] mem_hosted_stage physMiB: hostedReady=%.2f afterBursts=%.2f afterUnfollow=%.2f | rssMiB: hostedReady=%.2f afterUnfollow=%.2f",
                size,
                memHostedReady.physFootprintMiB,
                memAfterBursts.physFootprintMiB,
                memAfterUnfollow.physFootprintMiB,
                memHostedReady.residentMiB,
                memAfterUnfollow.residentMiB
            ))
        }

        // 3. Hosted older-page prepend (100 entries) at exact size N while scrolled to top beneath "Load earlier messages".
        do {
            let initialPage = Companion.FeedPage(entries: Array(baseEntries.prefix(100)), before: olderCursor)
            var olderUIData: [Double] = []
            var olderUIWall: [Double] = []
            var olderUICPU: [Double] = []

            for rep in 0 ..< (cfg.uiOlderWarmups + cfg.uiOlderReps) {
                let conn = try FeedBenchmarkConnection(overview: overview, initialPage: initialPage, olderPages: [olderCursor: olderPage])
                let (hosts, host, cleanup) = try await makeBenchmarkHosts(overview: overview, connection: conn)
                await host.loadFeed("562")
                if size > 100 {
                    await conn.deliverFeedAppended(mission: "562", entries: Array(baseEntries.dropFirst(100)))
                }
                let (window, tableView, teardownWindow) = try await hostMissionWindow(
                    hosts: hosts,
                    host: host,
                    expectedInitialCount: size
                )

                let projection = host.feedProjection(for: "562")
                let projectedBefore = projection.events.count
                // Scroll to visual top so row 1 (first loaded entry beneath Load earlier) is anchored.
                tableView.setContentOffset(CGPoint(x: 0, y: -tableView.adjustedContentInset.top), animated: false)
                tableView.delegate?.scrollViewDidScroll?(tableView)
                window.layoutIfNeeded()
                CATransaction.flush()
                try await Task.sleep(for: .milliseconds(40))
                let anchorBefore = tableView.rectForRow(at: IndexPath(row: 1, section: 0)).minY - tableView.contentOffset.y

                await host.olderFeed("562")
                let tDataDone = ContinuousClock.now
                let reqRet = try #require(conn.lastFeedRequestReturnInstant)
                let dataMs = durationMs(tDataDone - reqRet)
                // After olderFeed with before == nil, the Load earlier row disappears, so total rows = projected count.
                let expectedRowsAfter = projection.events.count
                let prependedRows = expectedRowsAfter - projectedBefore
                let flush = try flushHostedUI(window: window) {
                    tableView.numberOfRows(inSection: 0) == expectedRowsAfter
                }
                let anchorAfter = tableView.rectForRow(at: IndexPath(row: prependedRows, section: 0)).minY - tableView.contentOffset.y
                try #require(abs(anchorAfter - anchorBefore) < 8, "Older-page prepend anchor drifted: before=\(anchorBefore) after=\(anchorAfter)")

                if rep >= cfg.uiOlderWarmups {
                    olderUIData.append(dataMs)
                    olderUIWall.append(flush.wallMs)
                    olderUICPU.append(flush.cpuMs)
                }

                teardownWindow()
                cleanup()
            }
            print("[N=\(size)] hosted_older_page_100_data: \(SampleStats(olderUIData).formatted)")
            print("[N=\(size)] hosted_older_page_100_ui_wall: \(SampleStats(olderUIWall).formatted)")
            print("[N=\(size)] hosted_older_page_100_ui_cpu: \(SampleStats(olderUICPU).formatted)")
        }
    }
}

// MARK: - Candidate correctness tests

@Suite(.serialized)
@MainActor
struct MissionFeedFastPathTests {
    private let mac = MockData.mac
    private var id: MissionID { MissionID(host: mac, local: "562") }

    private func started(
        asks: [Companion.Ask] = [],
        feeds: [String: Companion.FeedPage] = [:]
    ) async throws -> MockAccount {
        var overview = MockData.overview(for: mac)
        overview.missions[0].asks = asks
        return try await MockAccount([.init(id: mac, name: "Mac", overview: overview, feeds: feeds, features: MockConnection.features)]) {
            MockConnection(overview: $0.overview, feeds: $0.feeds, features: $0.features)
        }.start()
    }

    private func makeEntry(
        _ id: String,
        kind: String,
        text: String,
        from: String,
        question: String = "q1",
        to: [String] = [],
        choices: [String]? = ["Yes", "No"],
        ts: String
    ) throws -> Companion.FeedEntry {
        var fields: [String: JSONValue] = [
            "id": .string(id),
            "ts": .string(ts),
            "from": .string(from),
            "to": .array(to.map { .string($0) }),
            "kind": .string(kind)
        ]
        switch kind {
        case "ask":
            fields["question"] = .string(question)
            fields["prompt"] = .string(text)
            fields["choices"] = choices.map { .array($0.map { .string($0) }) } ?? .null
        case "answer":
            fields["question"] = .string(question)
            fields["text"] = .string(text)
        case "signal":
            fields["signal"] = .string(text)
            fields["payload"] = .object(["message": .string("Signal \(id)")])
        default:
            fields["text"] = .string(text)
        }
        return try JSONValue.object(fields).decode(Companion.FeedEntry.self)
    }

    @Test func strictlyOrderedAppendsUseFastPathWhileSameTimeOutOfOrderDuplicatesAndCorrectionsFallBackToFullMerge() async throws {
        let account = try await started()
        defer { account.finish() }
        let hosts = account.hosts
        let host = try #require(hosts.computer(mac))
        let connection = account.connection(mac)

        // Seed initial two entries (full merge).
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try makeEntry("e001", kind: "message", text: "First", from: "lead", ts: "2026-11-11T07:00:00Z"),
            try makeEntry("e002", kind: "message", text: "Second", from: "coder", ts: "2026-11-11T07:01:00Z")
        ])))
        let projection = host.feedProjection(for: "562")
        #expect(projection.events.map(\.id.local) == ["e001", "e002"])
        let initialFullVersion = projection.fullRebuildVersion

        // 1. Strictly ordered single append (later timestamp) takes fast path without full rebuild.
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try makeEntry("e003", kind: "message", text: "Third", from: "reviewer", to: ["coder"], ts: "2026-11-11T07:02:00Z")
        ])))
        #expect(projection.events.map(\.id.local) == ["e001", "e002", "e003"])
        #expect(projection.events.last?.recipient?.local == "562-coder")
        #expect(projection.fullRebuildVersion == initialFullVersion)

        // 2. Strictly ordered same-timestamp append where id > last.id takes fast path.
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try makeEntry("e004", kind: "signal", text: "checkpoint", from: "coder", ts: "2026-11-11T07:02:00Z"),
            try makeEntry("e005", kind: "message", text: "Fifth", from: "human", ts: "2026-11-11T07:02:00Z")
        ])))
        #expect(projection.events.map(\.id.local) == ["e001", "e002", "e003", "e004", "e005"])
        #expect(projection.events[3].kind == "SIGNAL")
        #expect(projection.events[4].sender == "you")
        #expect(projection.fullRebuildVersion == initialFullVersion)

        // 3. Same-timestamp entry where id < last.id falls back to full merge and inserts in exact order.
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try makeEntry("e003b", kind: "message", text: "Tie-break before e004", from: "lead", ts: "2026-11-11T07:02:00Z")
        ])))
        #expect(projection.events.map(\.id.local) == ["e001", "e002", "e003", "e003b", "e004", "e005"])
        #expect(projection.fullRebuildVersion == initialFullVersion + 1)

        // 4. Exact duplicate is a no-op with zero extra rebuilds.
        let beforeDupRebuilds = projection.rebuildCount
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try makeEntry("e005", kind: "message", text: "Fifth", from: "human", ts: "2026-11-11T07:02:00Z")
        ])))
        #expect(projection.rebuildCount == beforeDupRebuilds)
        #expect(projection.events.count == 6)

        // 5. Correction with duplicate ID AND a NEWER timestamp must fall back to full merge (no duplicate ID!).
        let beforeCorrectionFull = projection.fullRebuildVersion
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try makeEntry("e001", kind: "message", text: "First corrected & moved", from: "lead", ts: "2026-11-11T09:00:00Z")
        ])))
        #expect(projection.fullRebuildVersion == beforeCorrectionFull + 1)
        #expect(projection.events.map(\.id.local) == ["e002", "e003", "e003b", "e004", "e005", "e001"])
        #expect(projection.events.last?.text == "First corrected & moved")
        #expect(Set(projection.events.map(\.id.local)).count == projection.events.count)

        // 6. Duplicate ID within a single incoming batch (with ascending timestamps) falls back to full merge (last wins).
        let beforeBatchDupFull = projection.fullRebuildVersion
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try makeEntry("e010", kind: "message", text: "Initial e010", from: "coder", ts: "2026-11-11T09:01:00Z"),
            try makeEntry("e010", kind: "message", text: "Revised e010", from: "coder", ts: "2026-11-11T09:02:00Z")
        ])))
        #expect(projection.fullRebuildVersion == beforeBatchDupFull + 1)
        #expect(projection.events.filter { $0.id.local == "e010" }.count == 1)
        #expect(projection.events.last?.text == "Revised e010")

        // 7. Out-of-order incoming batch falls back to full merge and sorts properly.
        let beforeOOFull = projection.fullRebuildVersion
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try makeEntry("e012", kind: "message", text: "Twelve", from: "coder", ts: "2026-11-11T09:04:00Z"),
            try makeEntry("e011", kind: "message", text: "Eleven", from: "coder", ts: "2026-11-11T09:03:00Z")
        ])))
        #expect(projection.fullRebuildVersion == beforeOOFull + 1)
        #expect(projection.events.suffix(2).map(\.id.local) == ["e011", "e012"])

        // 8. Subsequent strictly ordered message resumes fast path cleanly after full merges.
        let afterOOFull = projection.fullRebuildVersion
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try makeEntry("e013", kind: "message", text: "Thirteen", from: "lead", ts: "2026-11-11T09:05:00Z")
        ])))
        #expect(projection.fullRebuildVersion == afterOOFull)
        #expect(projection.events.last?.id.local == "e013")
        #expect(hosts.feed(for: id) == projection.events)
    }

    @Test func askAndAnswerPairingWorksAcrossPagesOutOfOrderAndLiveAppends() async throws {
        // Older page (indices 0..<100) contains:
        // - e040: historical ask q-cross-hist (answered later on page 1 at e140!)
        // - e050: open ask q-cross-open (still open in overview)
        var allEntries: [Companion.FeedEntry] = []
        for i in 0 ..< 160 {
            let ts = String(format: "2026-11-11T07:%02d:%02dZ", i / 60, i % 60)
            let eid = String(format: "e%03d", i)
            if i == 40 {
                allEntries.append(try makeEntry(eid, kind: "ask", text: "Historical cross-page ask?", from: "reviewer", question: "q-cross-hist", choices: ["Keep", "Drop"], ts: ts))
            } else if i == 50 {
                allEntries.append(try makeEntry(eid, kind: "ask", text: "Open cross-page ask?", from: "lead", question: "q-cross-open", choices: ["Ship", "Wait"], ts: ts))
            } else if i == 140 {
                allEntries.append(try makeEntry(eid, kind: "answer", text: "Keep", from: "human", question: "q-cross-hist", ts: ts))
            } else {
                allEntries.append(try makeEntry(eid, kind: "message", text: "Msg \(i)", from: "coder", ts: ts))
            }
        }

        // First load WITHOUT q-cross-open in overview so only page 1 (e060..e159) loads initially.
        let account = try await started(asks: [], feeds: ["562": .init(entries: allEntries, before: nil)])
        defer { account.finish() }
        let host = try #require(account.hosts.computer(mac))
        let connection = account.connection(mac)

        await host.loadFeed("562")
        let projection = host.feedProjection(for: "562")
        #expect(projection.events.count == 100)
        #expect(host.feedBefore["562"] == "e060")
        // Before paging back, e140's answer has no known asker yet.
        let answerBeforePage = try #require(projection.events.first { $0.id.local == "e140" })
        #expect(answerBeforePage.sender == "you" && answerBeforePage.recipient == nil)

        // Append a strictly ordered live message (fast path), then open q-cross-open in overview and page back.
        let fullBeforeLive = projection.fullRebuildVersion
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try makeEntry("e160", kind: "message", text: "Live before page", from: "coder", ts: "2026-11-11T08:00:00Z")
        ])))
        #expect(projection.fullRebuildVersion == fullBeforeLive)

        await connection.update { $0.missions[0].asks = [.init(question: "q-cross-open", from: "lead", prompt: "Open cross-page ask?", choices: ["Ship", "Wait"])] }
        #expect(projection.pendingQuestions.map(\.id.local) == ["q-cross-open"])
        #expect(projection.pendingQuestions.first?.isOffPage == true)
        await host.olderFeed("562")
        // e140 folds into e040 once e040 loads, suppressing the duplicate standalone answer row (161 raw -> 160 projected).
        #expect(host.feeds["562"]?.count == 161)
        #expect(projection.events.count == 160)
        #expect(host.feedBefore["562"] == nil)

        // Cross-page historical ask (e040) and its page-1 answer (e140) are now folded into one Answered row.
        let histAsk = try #require(projection.events.first { $0.id.local == "e040" })
        #expect(histAsk.sender == "reviewer" && histAsk.ask?.open == false && histAsk.ask?.answer == "Keep")
        #expect(projection.events.first { $0.id.local == "e140" } == nil)

        // Open cross-page ask (e050) is open and present in openAsks + openAskIDs + pendingQuestions.
        let openAsk = try #require(projection.events.first { $0.id.local == "e050" })
        #expect(openAsk.ask?.open == true && openAsk.sender == "lead")
        #expect(projection.openAskIDs == [openAsk.id])
        #expect(projection.openAsks.map(\.id) == [openAsk.id])
        #expect(projection.pendingQuestions.first?.feedEventID == openAsk.id)

        // Live strictly-ordered answer folds into e050 in place without emitting a duplicate answer row.
        let fullBeforeAnswer = projection.fullRebuildVersion
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try makeEntry("e161", kind: "answer", text: "Ship", from: "human", question: "q-cross-open", ts: "2026-11-11T08:01:00Z")
        ])))
        #expect(projection.fullRebuildVersion == fullBeforeAnswer + 1)
        let closedAsk = try #require(projection.events.first { $0.id.local == "e050" })
        #expect(closedAsk.ask?.open == false && closedAsk.ask?.answer == "Ship")
        #expect(projection.openAsks.isEmpty && projection.openAskIDs.isEmpty && projection.pendingQuestions.isEmpty)
        #expect(projection.events.first { $0.id.local == "e161" } == nil)

        // Live questionUpdate also disables the tail-append fast path.
        let fullBeforeUpdate = projection.fullRebuildVersion
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try JSONValue.object([
                "id": .string("e162"), "ts": .string("2026-11-11T08:02:00Z"), "from": .string("human"), "to": .array([]),
                "kind": .string("questionUpdate"), "question": .string("q-cross-open"), "status": .string("dismissed")
            ]).decode(Companion.FeedEntry.self)
        ])))
        #expect(projection.fullRebuildVersion == fullBeforeUpdate + 1)
    }

    @Test func seedForInPlaceRepairPreservesEntryIDsAndForgetClearsState() async throws {
        let account = try await started()
        defer { account.finish() }
        let host = try #require(account.hosts.computer(mac))
        let connection = account.connection(mac)

        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try makeEntry("e001", kind: "message", text: "Original", from: "lead", ts: "2026-11-11T07:00:00Z"),
            try makeEntry("e002", kind: "message", text: "Second", from: "coder", ts: "2026-11-11T07:01:00Z")
        ])))

        // Repair a fresh HostStore from `host` and verify duplicate-ID correction with newer ts still deduplicates.
        let repairedConn = MockConnection(overview: MockData.overview(for: mac))
        let repaired = HostStore(computer: host.computer, pairing: host.pairing, connection: repairedConn)
        repaired.seedForInPlaceRepair(from: host)
        repaired.start()
        defer { repaired.retire() }
        for _ in 0..<200 where repaired.state != .connected { try await Task.sleep(for: .milliseconds(5)) }

        await repairedConn.push(.feedAppended(.init(mission: "562", entries: [
            try makeEntry("e001", kind: "message", text: "Corrected on repaired store", from: "lead", ts: "2026-11-11T09:00:00Z")
        ])))
        let repairedFeed = try #require(repaired.feeds["562"])
        #expect(repairedFeed.count == 2)
        #expect(repairedFeed.map(\.id) == ["e002", "e001"])
        #expect(repairedFeed.last?.content == .message("Corrected on repaired store"))

        let projection = host.feedProjection(for: "562")
        #expect(projection.events.count == 2)
        host.forget()
        #expect(!host.hasCachedState)
        #expect(projection.events.isEmpty && projection.openAsks.isEmpty && projection.openAskIDs.isEmpty)
    }

    @Test func hostedFeedPreservesAnchorsBottomFollowAskJumpReconnectAndUnfollowReopenWithFastPath() async throws {
        var allEntries: [Companion.FeedEntry] = []
        for i in 0 ..< 220 {
            let ts = String(format: "2026-11-11T07:%02d:%02dZ", i / 60, i % 60)
            let eid = String(format: "e%03d", i)
            if i == 135 {
                allEntries.append(try makeEntry(eid, kind: "ask", text: "Hosted jump ask?", from: "lead", question: "q-hosted-jump", choices: ["Go", "Stop"], ts: ts))
            } else {
                allEntries.append(try makeEntry(eid, kind: "message", text: "Row \(i)\nSecond line of row \(i).", from: i % 2 == 0 ? "coder" : "lead", ts: ts))
            }
        }

        let openAsk = Companion.Ask(question: "q-hosted-jump", from: "lead", prompt: "Hosted jump ask?", choices: ["Go", "Stop"])
        let account = try await started(asks: [openAsk], feeds: ["562": .init(entries: allEntries, before: nil)])
        defer { account.finish() }
        let store = account.hosts
        let host = try #require(store.computer(mac))
        let connection = account.connection(mac)

        let controller = UIHostingController(rootView: ContentView().environment(store))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prev = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; prev?.makeKey() }
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(120))

        func findTableView(_ view: UIView) -> UITableView? {
            if let tv = view as? UITableView, tv.accessibilityIdentifier == "mission.feed" { return tv }
            for sub in view.subviews { if let found = findTableView(sub) { return found } }
            return nil
        }

        func findA11y(identifier: String, in root: Any) -> NSObject? {
            var visited: Set<ObjectIdentifier> = []
            func walk(_ node: Any) -> NSObject? {
                let obj = node as AnyObject
                guard visited.insert(ObjectIdentifier(obj)).inserted else { return nil }
                if let el = node as? NSObject {
                    if let id = el.value(forKey: "accessibilityIdentifier") as? String, id == identifier { return el }
                    if let children = el.accessibilityElements {
                        for c in children { if let f = walk(c) { return f } }
                    } else {
                        let count = el.accessibilityElementCount()
                        if count != NSNotFound && count > 0 {
                            for idx in 0 ..< count {
                                if let c = el.accessibilityElement(at: idx), let f = walk(c) { return f }
                            }
                        }
                    }
                }
                if let v = node as? UIView {
                    for s in v.subviews { if let f = walk(s) { return f } }
                }
                return nil
            }
            return walk(root)
        }

        // Open mission (initial page: e120..e219 with before="e120").
        store.path.append(.mission(id))
        for _ in 0..<80 {
            if let nav = SwipeBackDelegate.shared.navigation,
               nav.viewControllers.count == 2,
               nav.transitionCoordinator == nil,
               host.feeds["562"]?.count == 100,
               findTableView(window)?.numberOfRows(inSection: 0) == 101 {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
            window.layoutIfNeeded()
        }
        try await Task.sleep(for: .milliseconds(200))
        window.layoutIfNeeded()

        let tableView = try #require(findTableView(window))
        let projection = host.feedProjection(for: "562")
        #expect(tableView.numberOfRows(inSection: 0) == 101)

        // 1. Live strictly-ordered append while pinned at bottom follows without full rebuild.
        let fullBeforeBottom = projection.fullRebuildVersion
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try makeEntry("e220", kind: "message", text: "Bottom follow live", from: "coder", ts: "2026-11-11T08:00:00Z")
        ])))
        try await Task.sleep(for: .milliseconds(350))
        window.layoutIfNeeded()
        #expect(projection.fullRebuildVersion == fullBeforeBottom)
        #expect(tableView.numberOfRows(inSection: 0) == 102)
        let maxYAfterBottom = max(-tableView.adjustedContentInset.top, tableView.contentSize.height + tableView.adjustedContentInset.bottom - tableView.bounds.height)
        #expect(abs(tableView.contentOffset.y - maxYAfterBottom) < 40)

        // 2. Scroll up to middle row; strictly-ordered live append holds anchor without snapping.
        let anchorPath = IndexPath(row: 60, section: 0)
        tableView.scrollToRow(at: anchorPath, at: .middle, animated: false)
        tableView.delegate?.scrollViewDidScroll?(tableView)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        window.layoutIfNeeded()
        let anchorBeforeAppend = tableView.rectForRow(at: anchorPath).minY - tableView.contentOffset.y

        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try makeEntry("e221", kind: "message", text: "Scrolled-up live", from: "coder", ts: "2026-11-11T08:01:00Z")
        ])))
        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()
        #expect(projection.fullRebuildVersion == fullBeforeBottom)
        #expect(tableView.numberOfRows(inSection: 0) == 103)
        let anchorAfterAppend = tableView.rectForRow(at: anchorPath).minY - tableView.contentOffset.y
        #expect(abs(anchorAfterAppend - anchorBeforeAppend) < 2)

        // 3. Jump pill brings off-screen open ask (e135) into viewport and hides pill.
        let jumpPill = try #require(findA11y(identifier: "mission.askJump", in: window))
        #expect(jumpPill.accessibilityActivate())
        try await Task.sleep(for: .milliseconds(500))
        window.layoutIfNeeded()
        let askCard = try #require(findA11y(identifier: "mission.ask", in: window))
        let askFrame = window.convert(askCard.accessibilityFrame, from: nil)
        let viewport = tableView.convert(
            CGRect(x: tableView.contentOffset.x, y: tableView.contentOffset.y + tableView.adjustedContentInset.top, width: tableView.bounds.width, height: tableView.bounds.height - tableView.adjustedContentInset.top - tableView.adjustedContentInset.bottom),
            to: window
        )
        #expect(viewport.intersects(askFrame))
        #expect(findA11y(identifier: "mission.askJump", in: window) == nil)

        // 4. Older page prepend while scrolled near top preserves row anchor and loads earlier entries.
        tableView.scrollToRow(at: IndexPath(row: 1, section: 0), at: .top, animated: false)
        tableView.delegate?.scrollViewDidScroll?(tableView)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        let firstRowBeforePrepend = tableView.rectForRow(at: IndexPath(row: 1, section: 0)).minY - tableView.contentOffset.y
        await host.olderFeed("562")
        try await Task.sleep(for: .milliseconds(300))
        window.layoutIfNeeded()
        #expect(host.feeds["562"]?.count == 202)
        // Row 1 (e120) moved down by 100 prepended entries; before is still "e020" so Load earlier stays at row 0 -> e120 is now row 101.
        let firstRowAfterPrepend = tableView.rectForRow(at: IndexPath(row: 101, section: 0)).minY - tableView.contentOffset.y
        #expect(abs(firstRowAfterPrepend - firstRowBeforePrepend) < 8)

        // 5. Reconnect recovery (#150) reloads overview + followed feed cleanly without duplicating rows.
        let feedRequestsBeforeReconnect = await connection.messages.filter {
            if case .feed(let req) = $0 { return req.mission == "562" && req.before == nil }
            return false
        }.count
        await connection.state(.reconnecting)
        try await Task.sleep(for: .milliseconds(100))
        await connection.state(.connected)
        await connection.push(.welcome(.init(version: 1, name: "Mac", runnerVersion: "0.24.0", platform: "macos", features: MockConnection.features)))
        let reconnectDeadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < reconnectDeadline {
            let count = await connection.messages.filter {
                if case .feed(let req) = $0 { return req.mission == "562" && req.before == nil }
                return false
            }.count
            if count > feedRequestsBeforeReconnect { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        try await Task.sleep(for: .milliseconds(100))
        window.layoutIfNeeded()
        let feedRequestsAfterReconnect = await connection.messages.filter {
            if case .feed(let req) = $0 { return req.mission == "562" && req.before == nil }
            return false
        }.count
        #expect(feedRequestsAfterReconnect > feedRequestsBeforeReconnect)
        #expect(host.feeds["562"]?.count == 202)
        #expect(Set((host.feeds["562"] ?? []).map(\.id)).count == 202)

        // 6. Unfollow (leave screen) retains feed history, and reopening renders retained history + accepts live append.
        store.path.removeAll()
        for _ in 0..<80 {
            if let nav = SwipeBackDelegate.shared.navigation, nav.viewControllers.count == 1, nav.transitionCoordinator == nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(150))
        #expect(host.feeds["562"]?.count == 202)
        let sawUnfollow = await connection.messages.contains {
            if case .unfollow(let req) = $0 { return req.mission == "562" }
            return false
        }
        #expect(sawUnfollow)

        store.path.append(.mission(id))
        for _ in 0..<80 {
            if let nav = SwipeBackDelegate.shared.navigation,
               nav.viewControllers.count == 2,
               nav.transitionCoordinator == nil,
               findTableView(window)?.numberOfRows(inSection: 0) == 203 {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
            window.layoutIfNeeded()
        }
        try await Task.sleep(for: .milliseconds(200))
        window.layoutIfNeeded()
        let reopenedTable = try #require(findTableView(window))
        #expect(reopenedTable.numberOfRows(inSection: 0) == 203)

        let fullBeforeReopenLive = projection.fullRebuildVersion
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try makeEntry("e222", kind: "message", text: "After reopen live", from: "coder", ts: "2026-11-11T08:02:00Z")
        ])))
        try await Task.sleep(for: .milliseconds(300))
        window.layoutIfNeeded()
        #expect(projection.fullRebuildVersion == fullBeforeReopenLive)
        #expect(reopenedTable.numberOfRows(inSection: 0) == 204)

        // 7. Correction to an existing entry ID falls back to full rebuild without duplicating rows.
        await connection.push(.feedAppended(.init(mission: "562", entries: [
            try makeEntry("e222", kind: "message", text: "After reopen corrected", from: "coder", ts: "2026-11-11T08:02:00Z")
        ])))
        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()
        #expect(projection.fullRebuildVersion == fullBeforeReopenLive + 1)
        #expect(projection.events.last?.text == "After reopen corrected")
        #expect(reopenedTable.numberOfRows(inSection: 0) == 204)
    }
}
