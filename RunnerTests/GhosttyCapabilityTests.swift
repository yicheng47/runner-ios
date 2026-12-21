import Foundation
import GhosttyTerminal
import Testing
import UIKit
@testable import Runner

@MainActor struct GhosttyCapabilityTests {
    @Test func hostManagedCallbackTiming() async throws {
        let writes = CallbackTrace()
        let session = InMemoryTerminalSession(write: { writes.append($0) }, resize: { _ in })
        let state = GhosttyRuntime.state()
        let view = UITerminalView(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        view.configuration = .init(backend: .inMemory(session))
        view.controller = state.controller
        view.delegate = state
        let window = UIWindow(frame: view.frame)
        let controller = UIViewController()
        window.rootViewController = controller
        controller.view.addSubview(view)
        window.isHidden = false
        defer {
            view.setSurfaceVisible(false)
            view.removeFromSuperview()
            view.controller = nil
            window.isHidden = true
            window.rootViewController = nil
        }
        let surface = try #require(view.surface)
        session.receive("\u{1B}[?1000h\u{1B}[?1006h")
        #expect(session.waitForPendingOutput())
        #expect(surface.isMouseCaptured)
        writes.begin()
        #expect(surface.sendKey(.arrowUp))
        writes.end()
        try await waitForWrite(writes)
        print("GHOSTTY KEY CALLBACKS: \(writes.description)")
        #expect(writes.bytes == Data("\u{1B}[A".utf8))
        writes.clear()
        writes.begin()
        surface.sendMousePos(x: 20, y: 20)
        surface.sendMouseScroll(x: 0, y: 1, mods: .init(precision: false))
        writes.end()
        try await waitForWrite(writes)
        print("GHOSTTY WHEEL CALLBACKS: \(writes.description)")
        #expect(!writes.bytes.isEmpty)
    }

    private func waitForWrite(_ writes: CallbackTrace) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while writes.bytes.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

private final class CallbackTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var inCall = false
    private var events: [(Data, Bool, Bool)] = []
    func begin() { lock.lock(); inCall = true; lock.unlock() }
    func end() { lock.lock(); inCall = false; lock.unlock() }
    func clear() { lock.lock(); events = []; lock.unlock() }
    func append(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        events.append((data, inCall, Thread.isMainThread))
    }
    var bytes: Data {
        lock.lock(); defer { lock.unlock() }
        return events.reduce(into: Data()) { $0.append($1.0) }
    }
    var description: String {
        lock.lock(); defer { lock.unlock() }
        return events.map { "bytes=\(Array($0.0)) duringCall=\($0.1) mainThread=\($0.2)" }.joined(separator: "; ")
    }
}
