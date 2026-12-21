import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Runner

@Suite(.serialized)
@MainActor
struct StartingPillTests {
    private let mac = MockData.mac

    private func started(_ overview: Companion.Overview, features: [String] = MockConnection.features) async throws -> (HostStore, MockConnection) {
        let connection = MockConnection(overview: overview, features: features, scripted: true)
        let host = HostStore(
            computer: .init(id: mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true),
            pairing: nil,
            connection: connection
        )
        host.start()
        for _ in 0..<200 where host.overview == nil || host.features.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(host.overview != nil)
        return (host, connection)
    }

    @Test func startingOverlaySelectsLabelsBySessionKindAndClearsPastStarting() async throws {
        var overview = MockData.overview(for: mac)
        overview.sessions["shortcuts"]?.status = WireValue(.starting)
        overview.sessions["shell"]?.status = WireValue(.starting)
        overview.sessions["562-coder"]?.status = WireValue(.starting)

        let (host, connection) = try await started(overview)
        defer { Task { await host.stop() } }

        #expect(host.startingOverlay("shortcuts") == .chat)
        #expect(host.startingOverlay("shortcuts")?.label == "Starting chat…")
        #expect(host.startingOverlay("shortcuts")?.accessibilityLabel == "Starting chat")

        #expect(host.startingOverlay("562-coder") == .chat)
        #expect(host.startingOverlay("562-coder")?.label == "Starting chat…")
        #expect(host.startingOverlay("562-coder")?.accessibilityLabel == "Starting chat")

        #expect(host.startingOverlay("shell") == .terminal)
        #expect(host.startingOverlay("shell")?.label == "Starting terminal…")
        #expect(host.startingOverlay("shell")?.accessibilityLabel == "Starting terminal")

        #expect(host.startingOverlay("missing") == nil)

        for next in [Companion.Status.working, .idle, .needsYou, .stopped, .error] {
            await connection.status("shortcuts", .starting)
            #expect(host.startingOverlay("shortcuts") == .chat)
            await connection.status("shortcuts", next)
            #expect(host.startingOverlay("shortcuts") == nil, "Starting pill must clear immediately on \(next)")
        }

        await connection.status("shell", .idle)
        #expect(host.startingOverlay("shell") == nil)
        await connection.status("562-coder", .working)
        #expect(host.startingOverlay("562-coder") == nil)
    }

    @Test func startingOverlayRespectsArchivingAndStoppedPrecedence() async throws {
        var overview = MockData.overview(for: mac)
        overview.sessions["shortcuts"]?.status = WireValue(.starting)
        overview.sessions["562-coder"]?.status = WireValue(.starting)

        let (host, connection) = try await started(overview)
        defer { Task { await host.stop() } }

        // Archiving a starting chat supersedes Starting immediately.
        #expect(host.startingOverlay("shortcuts") == .chat)
        await connection.hold("archive")
        let chatArchive = Task { await host.actOnChat(.archive, session: "shortcuts") }
        for _ in 0..<200 where !host.archivingChats.contains("shortcuts") { await Task.yield() }
        #expect(host.startingOverlay("shortcuts") == nil)
        await connection.release(failure: ServiceFailure(code: "failed", message: "Archive refused"))
        _ = await chatArchive.value
        #expect(host.startingOverlay("shortcuts") == .chat)

        // Archiving a mission supersedes Starting on its starting slot immediately.
        #expect(host.startingOverlay("562-coder") == .chat)
        await connection.hold("archive")
        let missionArchive = Task { await host.actOnMission(.archive, mission: "562") }
        for _ in 0..<200 where !host.archivingMissions.contains("562") { await Task.yield() }
        #expect(host.startingOverlay("562-coder") == nil)
        await connection.release(failure: ServiceFailure(code: "failed", message: "Archive refused"))
        _ = await missionArchive.value
        #expect(host.startingOverlay("562-coder") == .chat)

        // Stopping a starting chat switches immediately from Starting to Stopped / Resuming.
        await connection.status("shortcuts", .stopped)
        #expect(host.startingOverlay("shortcuts") == nil)
        #expect(host.stoppedChatOverlay("shortcuts") == .card(.enabled))

        _ = await host.actOnChat(.resume, session: "shortcuts")
        #expect(host.stoppedChatOverlay("shortcuts") == .resuming)
        #expect(host.startingOverlay("shortcuts") == nil)
    }

    @Test func startingMapsToWorkingOnRowsRollupsSwitchersAndHeadersWhileScopedPerSplitPane() async throws {
        var overview = MockData.overview(for: mac)
        overview.sessions["draft-email"]?.status = WireValue(.starting)
        overview.sessions["web-preview"]?.status = WireValue(.idle)
        overview.sessions["quill-index"]?.status = WireValue(.working)
        overview.sessions["quill-notes"]?.status = WireValue(.idle)
        overview.sessions["quill-shell"]?.status = WireValue(.starting)
        overview.sessions["shell"]?.status = WireValue(.starting)
        overview.sessions["562-coder"]?.status = WireValue(.starting)
        let missionIdx = try #require(overview.missions.firstIndex { $0.id == "562" })
        overview.missions[missionIdx].asks = []
        overview.sessions["562-lead"]?.status = WireValue(.idle)
        overview.sessions["562-reviewer"]?.status = WireValue(.idle)

        let account = try await MockAccount([
            .init(id: mac, name: "MacBook Pro", overview: overview, features: MockConnection.features)
        ]) {
            MockConnection(overview: $0.overview, feeds: $0.feeds, features: $0.features, scripted: true)
        }.start()
        defer { account.finish() }

        let store = account.hosts
        let host = try #require(store.computer(mac))

        // Sessions rows map starting to working and stay un-dimmed.
        let chatRow = try #require(host.sidebarRows.first { $0.localID == "draft-email" })
        #expect(chatRow.glyph == .working && !chatRow.dimmed && chatRow.section == .working)
        let shellRow = try #require(host.sidebarRows.first { $0.localID == "shell" })
        #expect(shellRow.glyph == .working && !shellRow.dimmed && shellRow.section == .working)

        // Collapsed project rollup maps starting to working.
        #expect(host.projectSummary("runner-web") == .init(count: 2, state: .working, glyph: .working))

        // Headers map starting to working and stay un-dimmed.
        #expect(host.headerGlyph("draft-email") == .working)
        #expect(host.headerGlyph("shell") == .working)
        #expect(host.headerGlyph("quill-shell") == .working)
        let slotHeader = host.missionHeader("562", session: "562-coder")
        #expect(slotHeader.glyph == .working && !slotHeader.dimmed)
        let feedHeader = host.missionHeader("562")
        #expect(feedHeader.glyph == .working && !feedHeader.dimmed)

        // Split-tab switcher and per-pane starting scoping.
        #expect(host.paneState("quill-shell") == "Working")
        #expect(host.paneIndicator("quill-shell", selected: "quill-index") == .status(.working))
        #expect(host.startingOverlay("quill-index") == nil)
        #expect(host.startingOverlay("quill-notes") == nil)
        #expect(host.startingOverlay("quill-shell") == .terminal)

        // DemoSession.state continues folding starting into working for chat, agent, and shell.
        #expect(store.session(.init(host: mac, local: "draft-email"))?.state.isWorking == true)
        #expect(store.session(.init(host: mac, local: "shell"))?.state.isWorking == true)
        #expect(store.session(.init(host: mac, local: "562-coder"))?.state.isWorking == true)
    }

    @Test func spinnerRotationCurveReduceMotionAndAdaptiveInfoTintMatchSpec() throws {
        defer { Palette.apply(.runner) }

        #expect(WorkingSpinnerView.cycleDuration == 0.9)
        #expect(abs(WorkingSpinnerView.rotationDegrees(elapsed: -0.1) - 0) < 0.001)
        #expect(abs(WorkingSpinnerView.rotationDegrees(elapsed: 0.0) - 0) < 0.001)
        #expect(abs(WorkingSpinnerView.rotationDegrees(elapsed: 0.225) - 90) < 0.001)
        #expect(abs(WorkingSpinnerView.rotationDegrees(elapsed: 0.45) - 180) < 0.001)
        #expect(abs(WorkingSpinnerView.rotationDegrees(elapsed: 0.9) - 0) < 0.001)

        // Under Reduce Motion, spinner holds static at 0 degrees at every timestamp.
        for t in [0.0, 0.225, 0.45, 0.675, 1.35] {
            #expect(WorkingSpinnerView.rotationDegrees(elapsed: t, reduceMotion: true) == 0)
        }

        // Info token resolves to #39E5FF (Dark Runner), #0A8FB3 (Light Runner), #74C7EC (Catppuccin Mocha).
        func resolvedRGB(theme: TerminalThemeID, style: UIUserInterfaceStyle) -> (UInt8, UInt8, UInt8) {
            let color = UIColor(Color(hex: theme.ui.info))
                .resolvedColor(with: UITraitCollection(userInterfaceStyle: style))
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            color.getRed(&r, green: &g, blue: &b, alpha: &a)
            return (UInt8((r * 255).rounded()), UInt8((g * 255).rounded()), UInt8((b * 255).rounded()))
        }
        #expect(resolvedRGB(theme: .runner, style: .dark) == (0x39, 0xE5, 0xFF))
        #expect(resolvedRGB(theme: .runnerLight, style: .light) == (0x0A, 0x8F, 0xB3))
        #expect(resolvedRGB(theme: .catppuccinMocha, style: .dark) == (0x74, 0xC7, 0xEC))
        #expect(resolvedRGB(theme: .catppuccinMocha, style: .light) == (0x74, 0xC7, 0xEC))

        // Real Starting and Resuming pills tint their leading spinner Palette.info (not neutral secondary gray) across themes.
        func renderedPixels<V: View>(_ view: V, scheme: ColorScheme) throws -> (width: Int, height: Int, bytes: [UInt8]) {
            let renderer = ImageRenderer(
                content: view
                    .environment(\.colorScheme, scheme)
                    .environment(\.uiTextSize, .default)
                    .environment(\.dynamicTypeSize, .large)
            )
            renderer.scale = 1
            let image = try #require(renderer.cgImage)
            var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
            try bytes.withUnsafeMutableBytes { buffer in
                let ctx = try #require(CGContext(
                    data: buffer.baseAddress,
                    width: image.width,
                    height: image.height,
                    bitsPerComponent: 8,
                    bytesPerRow: image.width * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                ))
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            return (image.width, image.height, bytes)
        }

        func countInfoBlueSpinnerPixels(in rendered: (width: Int, height: Int, bytes: [UInt8]), xRange: Range<Int>, yRange: Range<Int>) -> Int {
            var count = 0
            for y in yRange where y >= 0 && y < rendered.height {
                for x in xRange where x >= 0 && x < rendered.width {
                    let idx = (y * rendered.width + x) * 4
                    let r = Int(rendered.bytes[idx])
                    let g = Int(rendered.bytes[idx + 1])
                    let b = Int(rendered.bytes[idx + 2])
                    let a = Int(rendered.bytes[idx + 3])
                    // Strictly distinguishes info cyan/sky (#39E5FF / #0A8FB3 / #74C7EC) from neutral secondary gray (#9A9BA5 / #555863 / #A6ADC8).
                    if a > 80 && (b - r) >= 45 && (g - r) >= 35 {
                        count += 1
                    }
                }
            }
            return count
        }

        for (theme, scheme) in [(TerminalThemeID.runner, ColorScheme.dark), (.runnerLight, .light), (.catppuccinMocha, .dark)] {
            Palette.apply(theme)
            let startingPill = try renderedPixels(
                SessionTransitionPill(title: "Starting chat…", accessibilityLabel: "Starting chat", identifier: "session.starting"),
                scheme: scheme
            )
            let resumingPill = try renderedPixels(
                SessionTransitionPill(title: "Resuming…", identifier: "chat.resuming"),
                scheme: scheme
            )
            #expect(startingPill.height == resumingPill.height, "Starting and Resuming share the same capsule height")
            // Leading 18 pt spinner sits at x = 16..<34 (before the 10 pt gap and label starting at x = 44); exclude 2 pt top/bottom capsule stroke.
            let startingSpinnerCount = countInfoBlueSpinnerPixels(
                in: startingPill,
                xRange: 16..<34,
                yRange: 6..<(startingPill.height - 6)
            )
            let resumingSpinnerCount = countInfoBlueSpinnerPixels(
                in: resumingPill,
                xRange: 16..<34,
                yRange: 6..<(resumingPill.height - 6)
            )
            #expect(startingSpinnerCount > 10, "Expected info-blue spinner inside Starting pill for \(theme.rawValue)/\(scheme), got \(startingSpinnerCount)")
            #expect(resumingSpinnerCount > 10, "Expected info-blue spinner inside Resuming pill for \(theme.rawValue)/\(scheme), got \(resumingSpinnerCount)")

            // Also verify StoppedChatOverlayView(.resuming) renders the shared info-blue spinner rather than an untinted glyph.
            let resumingOverlay = try renderedPixels(
                StoppedChatOverlayView(state: .resuming, scrimColor: theme.backgroundColor, resume: {})
                    .frame(width: 240, height: 80),
                scheme: scheme
            )
            let pillLeft = (240 - resumingPill.width) / 2
            let pillTop = (80 - resumingPill.height) / 2
            let overlaySpinnerCount = countInfoBlueSpinnerPixels(
                in: resumingOverlay,
                xRange: (pillLeft + 16)..<(pillLeft + 34),
                yRange: (pillTop + 6)..<(pillTop + resumingPill.height - 6)
            )
            #expect(overlaySpinnerCount > 10, "Expected info-blue spinner inside StoppedChatOverlayView(.resuming) for \(theme.rawValue)/\(scheme), got \(overlaySpinnerCount)")
        }
    }

    @Test func startingTransitionPolicyMatchesDesktopFirstPaintIdleBackstopTuiGuardAndTimeout() {
        // Immediate settle on first visible paint even at 20 ms.
        #expect(StartingTransitionPolicy.shouldSettle(
            elapsed: .milliseconds(20),
            firstPaintSeen: true,
            tuiReadySeen: true,
            outputSeen: true,
            outputIdleFor: .zero
        ))
        // Cold silence stays up at 1 s and 2.5 s.
        #expect(!StartingTransitionPolicy.shouldSettle(
            elapsed: .seconds(1),
            firstPaintSeen: false,
            tuiReadySeen: false,
            outputSeen: false,
            outputIdleFor: nil
        ))
        #expect(!StartingTransitionPolicy.shouldSettle(
            elapsed: .milliseconds(2500),
            firstPaintSeen: false,
            tuiReadySeen: false,
            outputSeen: false,
            outputIdleFor: nil
        ))
        // Non-TUI output idle backstop requires elapsed >= 1 s and outputIdleFor >= 400 ms.
        #expect(!StartingTransitionPolicy.shouldSettle(
            elapsed: .milliseconds(900),
            firstPaintSeen: false,
            tuiReadySeen: false,
            outputSeen: true,
            outputIdleFor: .milliseconds(500)
        ))
        #expect(!StartingTransitionPolicy.shouldSettle(
            elapsed: .seconds(1),
            firstPaintSeen: false,
            tuiReadySeen: false,
            outputSeen: true,
            outputIdleFor: .milliseconds(250)
        ))
        #expect(!StartingTransitionPolicy.shouldSettle(
            elapsed: .seconds(1),
            firstPaintSeen: false,
            tuiReadySeen: false,
            outputSeen: true,
            outputIdleFor: nil
        ))
        #expect(StartingTransitionPolicy.shouldSettle(
            elapsed: .seconds(1),
            firstPaintSeen: false,
            tuiReadySeen: false,
            outputSeen: true,
            outputIdleFor: .milliseconds(400)
        ))
        // Fullscreen TUI taking the screen without painting yet must suppress the idle backstop.
        #expect(!StartingTransitionPolicy.shouldSettle(
            elapsed: .milliseconds(1500),
            firstPaintSeen: false,
            tuiReadySeen: true,
            outputSeen: true,
            outputIdleFor: .milliseconds(1200)
        ))
        #expect(StartingTransitionPolicy.shouldSettle(
            elapsed: .milliseconds(1800),
            firstPaintSeen: true,
            tuiReadySeen: true,
            outputSeen: true,
            outputIdleFor: .zero
        ))
        // 10 s hard timeout settles even with silent TUI or zero output.
        #expect(StartingTransitionPolicy.shouldSettle(
            elapsed: StartingTransitionPolicy.hardTimeout,
            firstPaintSeen: false,
            tuiReadySeen: true,
            outputSeen: true,
            outputIdleFor: .seconds(9)
        ))
        #expect(StartingTransitionPolicy.shouldSettle(
            elapsed: StartingTransitionPolicy.hardTimeout,
            firstPaintSeen: false,
            tuiReadySeen: false,
            outputSeen: false,
            outputIdleFor: nil
        ))
    }

    @Test func terminalActivityTrackerTracksOutputAndTuiModesWithoutInferringPaint() {
        var tracker = TerminalActivityTracker()
        let t0 = ContinuousClock.now

        // 1. Empty runnerd snapshot boilerplate (\x1bc, alt-screen cursor round-trip ?1049h...?1049l, ?25h, CUP 1;1) must stay inactive.
        let emptySnapshot = Array("\u{1B}c\u{1B}[?1049h\u{1B}[1;1H\u{1B}7\u{1B}[?1049l\u{1B}[1;1H\u{1B}[?2004l\u{1B}[?25h\u{1B}[1;1H".utf8)
        let afterEmpty = tracker.applySnapshot(seq: 1, bytes: emptySnapshot, split: emptySnapshot.count, now: t0)
        #expect(afterEmpty.lastSeq == 1)
        #expect(afterEmpty.lastOutputSeq == 0)
        #expect(afterEmpty.tuiReadySeq == 0)
        #expect(afterEmpty.lastPaintSeq == 0)

        // 2. Resize-only frame advances lastSeq without advancing output, tuiReady, or paint.
        let afterResize = tracker.applyResized(seq: 2)
        #expect(afterResize.lastSeq == 2)
        #expect(afterResize.lastOutputSeq == 0)
        #expect(afterResize.lastPaintSeq == 0)

        // 3. TUI mode setup + cursor hide + alt-screen clear advances tuiReadySeq and lastOutputSeq; lastPaintSeq stays 0 until Ghostty confirms paint.
        let tuiSetup = Array("\u{1B}[?1049h\u{1B}[?2004h\u{1B}[?25l\u{1B}[2J\u{1B}]0;Claude Code\u{07}   \r\n".utf8)
        let afterSetup = tracker.applyOutput(seq: 3, bytes: tuiSetup, now: t0 + .milliseconds(250))
        #expect(afterSetup.lastOutputSeq == 3)
        #expect(afterSetup.tuiReadySeq == 3)
        #expect(afterSetup.lastPaintSeq == 0)
        #expect(!StartingTransitionPolicy.evaluateSettle(
            baselineSeq: 0,
            elapsed: .seconds(2),
            activity: afterSetup,
            now: t0 + .seconds(2)
        ))

        // 4. Plain printable output updates output cadence without inferring lastPaintSeq ahead of Ghostty's viewport check.
        let textChunk = Array("Booting...\r\n".utf8)
        let afterText = tracker.applyOutput(seq: 4, bytes: textChunk, now: t0 + .milliseconds(600))
        #expect(afterText.lastOutputSeq == 4)
        #expect(afterText.lastPaintSeq == 0)

        // 5. Snapshot with TUI alt-screen + hidden cursor keeps tuiReadySeq == seq and lastPaintSeq == 0.
        var altTracker = TerminalActivityTracker()
        let altBlankSnapshot = Array("\u{1B}cPrimary prompt\u{1B}[?1049h\u{1B}[?25l\u{1B}[1;1H".utf8)
        let altState = altTracker.applySnapshot(seq: 7, bytes: altBlankSnapshot, split: altBlankSnapshot.count, now: t0)
        #expect(altState.lastOutputSeq == 7)
        #expect(altState.tuiReadySeq == 7)
        #expect(altState.lastPaintSeq == 0)

        // 6. Huge cursor coordinates and deep Kitty keyboard pushes clamp safely without overflow or unbounded growth.
        var boundedTracker = TerminalActivityTracker()
        let extremeParams = "\u{1B}[9999999999999999999;9999999999999999999H\n"
            + String(repeating: "\u{1B}[>1u", count: 120)
            + "ok"
        let afterExtreme = boundedTracker.applyOutput(seq: 1, bytes: extremeParams.utf8, columns: 80, rows: 24, now: t0)
        #expect(afterExtreme.lastOutputSeq == 1)
        #expect(afterExtreme.tuiReadySeq == 1)
        #expect(afterExtreme.lastPaintSeq == 0)

        // 7. Visible text helper distinguishes whitespace/control-only viewports from painted glyphs.
        #expect(!TerminalActivityTracker.hasVisibleText("   \n\t\r\n  "))
        #expect(TerminalActivityTracker.hasVisibleText("  \nPrompt > "))
    }

    @Test func clientSideStartingTransitionsCoverStartSplitMissionAndClearRules() async throws {
        let overview = MockData.overview(for: mac)
        let connection = MockConnection(overview: overview, features: MockConnection.features)
        let account = try await MockAccount([
            .init(id: mac, name: "MacBook Pro", overview: overview, features: MockConnection.features)
        ]) { _ in connection }.start()
        defer { account.finish() }

        let store = account.hosts
        let host = try #require(store.computer(mac))
        let grid = TerminalGrid(columns: 80, rows: 24)

        // 0. Ordinary running sessions without a Starting transition never enable startup activity tracking.
        let existingTerminal = host.terminal("shortcuts")
        #expect(!existingTerminal.tracksStartupActivity)
        existingTerminal.attach(columns: 80, rows: 24)
        await existingTerminal.drainCommands()
        await connection.push(.output(.init(session: "shortcuts", seq: 2, data: .init(Data("ordinary output".utf8)))))
        #expect(existingTerminal.outputActivity == TerminalOutputActivity())
        existingTerminal.detach()

        // 1. Starting a standalone chat arms client-side Starting even though the host immediately reports .working.
        let chatDest = try await host.start(NewSessionDraft(kind: .chat, runtime: "claude", project: "runner"), grid: grid)
        guard case .terminal(let chatSessionID) = chatDest else {
            Issue.record("Expected terminal destination for new chat")
            return
        }
        #expect(host.overview?.sessions[chatSessionID.local]?.status.effective == .working)
        #expect(host.startingOverlay(chatSessionID.local) == .chat)

        // Start with an empty initial snapshot on attach, with a live renderer holding commits until appliedOutput(through:).
        await connection.setTranscript(chatSessionID.local, Data())
        let chatTerminal = host.terminal(chatSessionID.local)
        #expect(chatTerminal.tracksStartupActivity)
        let rendererID = UUID()
        chatTerminal.registerRenderer(rendererID)
        chatTerminal.setRendererLive(rendererID, live: true)
        chatTerminal.attach(columns: 80, rows: 24)
        for _ in 0..<200 where chatTerminal.revision == 0 { await Task.yield() }
        chatTerminal.appliedOutput(through: chatTerminal.outputStart + chatTerminal.output.count, viewportHasVisiblePaint: false)
        await chatTerminal.drainCommands()
        #expect(host.startingOverlay(chatSessionID.local) == .chat)

        // TUI mode-only chunk keeps Starting visible even after renderer applies it.
        let modePush = Task {
            await connection.push(.output(.init(session: chatSessionID.local, seq: 2, data: .init(Data("\u{1B}[?1049h\u{1B}[?25l".utf8)))))
        }
        for _ in 0..<200 where chatTerminal.output.isEmpty { await Task.yield() }
        chatTerminal.appliedOutput(through: chatTerminal.outputStart + chatTerminal.output.count, viewportHasVisiblePaint: false)
        await modePush.value
        #expect(host.startingOverlay(chatSessionID.local) == .chat)

        // First real painted frame stays up until appliedOutput commits; a subsequent empty output chunk must NOT publish it early.
        let paintPush = Task {
            await connection.push(.output(.init(session: chatSessionID.local, seq: 3, data: .init(Data("\u{1B}[1;1HReady".utf8)))))
        }
        for _ in 0..<200 where chatTerminal.output.isEmpty { await Task.yield() }
        let emptyPush = Task {
            await connection.push(.output(.init(session: chatSessionID.local, seq: 4, data: .init(Data()))))
        }
        try await Task.sleep(for: .milliseconds(25))
        #expect(host.startingOverlay(chatSessionID.local) == .chat, "Empty output chunk must not commit earlier pending paint before renderer barrier")
        chatTerminal.appliedOutput(through: chatTerminal.outputStart + chatTerminal.output.count, viewportHasVisiblePaint: true)
        await paintPush.value
        await emptyPush.value
        #expect(host.startingOverlay(chatSessionID.local) == nil)
        #expect(!chatTerminal.tracksStartupActivity, "Startup tracking must tear down as soon as Starting clears")
        chatTerminal.detach()

        // 2. Starting a terminal in a split tab scopes Starting strictly to the new pane, not its sibling.
        let splitTab = try #require(host.overview?.tabs.first { $0.id == "shortcuts" })
        let splitDest = try await host.startShellInSplit(tab: splitTab, beside: "shortcuts", fallbackGrid: grid)
        guard case .terminal(let splitShellID) = splitDest else {
            Issue.record("Expected terminal destination for split shell")
            return
        }
        #expect(host.startingOverlay(splitShellID.local) == .terminal)
        #expect(host.startingOverlay("shortcuts") == nil)

        // Non-TUI output-idle backstop settles at elapsed >= 1 s with idle >= 400 ms.
        await connection.setTranscript(splitShellID.local, Data())
        let splitTerminal = host.terminal(splitShellID.local)
        splitTerminal.attach(columns: 80, rows: 24)
        await splitTerminal.drainCommands()
        let baseNow = ContinuousClock.now
        await connection.push(.output(.init(session: splitShellID.local, seq: 2, data: .init(Data("\u{1B}]0;zsh\u{07}".utf8)))))
        host.evaluateStartingTransition(for: splitShellID.local, now: baseNow + .milliseconds(800))
        #expect(host.startingOverlay(splitShellID.local) == .terminal)
        host.evaluateStartingTransition(for: splitShellID.local, now: baseNow + .milliseconds(1500))
        #expect(host.startingOverlay(splitShellID.local) == nil)
        #expect(!splitTerminal.tracksStartupActivity)
        splitTerminal.detach()

        // 3. Starting a mission arms Starting chat on every member slot and clears on hard timeout or stop.
        let missionDest = try await host.start(
            NewSessionDraft(kind: .mission, crew: "trio", title: "Launch check", goal: "Verify slots", project: "runner"),
            grid: grid
        )
        guard case .mission(let missionID) = missionDest else {
            Issue.record("Expected mission destination")
            return
        }
        let mission = try #require(host.mission(missionID.local))
        #expect(!mission.members.isEmpty)
        for member in mission.members {
            #expect(host.startingOverlay(member.session) == .chat)
        }
        // Hard timeout (10 s) settles an unattached slot cleanly.
        let firstSlot = try #require(mission.members.first?.session)
        host.evaluateStartingTransition(for: firstSlot, now: ContinuousClock.now + StartingTransitionPolicy.hardTimeout + .milliseconds(50))
        #expect(host.startingOverlay(firstSlot) == nil)

        // Stopping a starting slot clears Starting immediately so Stopped wins.
        if let secondSlot = mission.members.dropFirst().first?.session {
            #expect(host.startingOverlay(secondSlot) == .chat)
            await connection.status(secondSlot, .stopped)
            #expect(host.startingOverlay(secondSlot) == nil)
        }

        // 4. Starting a chat and disconnecting clears all client-side Starting transitions.
        let disconnectDest = try await host.start(NewSessionDraft(kind: .chat, runtime: "codex", project: "runner"), grid: grid)
        guard case .terminal(let disconnectChatID) = disconnectDest else {
            Issue.record("Expected terminal destination")
            return
        }
        #expect(host.startingOverlay(disconnectChatID.local) == .chat)
        await connection.state(.reconnecting)
        #expect(host.startingOverlay(disconnectChatID.local) == nil)
    }

    @Test func rawHostStartingRespectsDisconnectAndTerminalClosedAndDeferredMissionOverview() async throws {
        var overview = MockData.overview(for: mac)
        overview.sessions["shortcuts"]?.status = WireValue(.starting)
        overview.sessions["shell"]?.status = WireValue(.starting)

        let connection = MockConnection(overview: overview, features: MockConnection.features, scripted: true)
        let account = try await MockAccount([
            .init(id: mac, name: "MacBook Pro", overview: overview, features: MockConnection.features)
        ]) { _ in connection }.start()
        defer { account.finish() }

        let store = account.hosts
        let host = try #require(store.computer(mac))

        // 1. Raw host .starting shows while connected, clears immediately on disconnect (reconnecting/disconnected), and returns if reconnected while still .starting.
        #expect(host.startingOverlay("shortcuts") == .chat)
        #expect(host.startingOverlay("shell") == .terminal)
        await connection.state(.reconnecting)
        #expect(host.startingOverlay("shortcuts") == nil)
        #expect(host.startingOverlay("shell") == nil)
        await connection.state(.disconnected)
        #expect(host.startingOverlay("shortcuts") == nil)
        await connection.state(.connected)
        await connection.push(.welcome(.init(version: 1, name: "Mac", runnerVersion: "0.18.0", platform: "macos", features: MockConnection.features)))
        #expect(host.startingOverlay("shortcuts") == .chat)

        // 2. Terminal .closed event clears raw host .starting even before overview updates.
        let shellTerminal = host.terminal("shell")
        shellTerminal.attach(columns: 80, rows: 24)
        await shellTerminal.drainCommands()
        await connection.push(.closed(.init(session: "shell", reason: WireValue(.exited))))
        #expect(host.overview?.sessions["shell"]?.status.effective == .starting)
        #expect(host.startingOverlay("shell") == nil)

        // 3. Deferred mission overview arrival: startMission returns an ID not yet in overview, then later overview arms all member slots.
        let grid = TerminalGrid(columns: 80, rows: 24)
        let deferredDest = try await host.start(
            NewSessionDraft(kind: .mission, crew: "trio", title: "Deferred", goal: "Wait for overview", project: "runner"),
            grid: grid
        )
        guard case .mission(let deferredMissionID) = deferredDest else {
            Issue.record("Expected deferred mission destination")
            return
        }
        #expect(host.mission(deferredMissionID.local) == nil)

        // Also register an already-expired deferred mission to verify stale pending missions do not arm after hardTimeout.
        host.beginMissionStartingTransitions(
            for: "expired-deferred-mission",
            startedAt: ContinuousClock.now - StartingTransitionPolicy.hardTimeout - .milliseconds(50)
        )

        var nextOverview = overview
        let deferredMission = MockData.mission(deferredMissionID.local, project: "runner", title: "Deferred", crew: "codex trio")
        let expiredMission = MockData.mission("expired-deferred-mission", project: "runner", title: "Expired", crew: "codex trio")
        nextOverview.missions.append(contentsOf: [deferredMission, expiredMission])
        for member in deferredMission.members + expiredMission.members {
            nextOverview.sessions[member.session] = MockData.session("@\(member.handle)", kind: .agent, status: .working)
        }
        await connection.push(.overview(nextOverview))

        for member in deferredMission.members {
            #expect(host.startingOverlay(member.session) == .chat, "Deferred mission overview should arm Starting on \(member.session)")
        }
        for member in expiredMission.members {
            #expect(host.startingOverlay(member.session) == nil, "Expired deferred mission must not arm stale Starting on \(member.session)")
        }
    }

    @Test func localStartingKeepsSessionsRowHeaderRollupAndMissionWorkingWhenHostReportsIdleUnread() async throws {
        var overview = MockData.overview(for: mac)
        for key in overview.sessions.keys {
            overview.sessions[key]?.status = WireValue(.idle)
            overview.sessions[key]?.unread = false
        }
        let connection = MockConnection(overview: overview, features: MockConnection.features)
        let account = try await MockAccount([
            .init(id: mac, name: "MacBook Pro", overview: overview, features: MockConnection.features)
        ]) { _ in connection }.start()
        defer { account.finish() }

        let store = account.hosts
        let host = try #require(store.computer(mac))
        let grid = TerminalGrid(columns: 80, rows: 24)

        // Start a chat and let the host flip it to .idle + unread: true before first paint (e.g. slow launcher sleep).
        let chatDest = try await host.start(NewSessionDraft(kind: .chat, runtime: "codex", project: "social"), grid: grid)
        guard case .terminal(let chatID) = chatDest else {
            Issue.record("Expected terminal destination")
            return
        }
        await connection.update { value in
            value.sessions[chatID.local]?.status = WireValue(.idle)
            value.sessions[chatID.local]?.unread = true
        }

        // While client-side Starting is active, Sessions row, header, rollup, and DemoSession.state must all stay .working (not .unread/.idle).
        #expect(host.startingOverlay(chatID.local) == .chat)
        #expect(host.statusGlyph(forSession: chatID.local) == .working)
        #expect(host.headerGlyph(chatID.local) == .working)
        #expect(host.sidebarSection(chatID.local) == .working)
        let chatRow = try #require(host.sidebarRows.first { $0.sessions.contains(chatID.local) })
        #expect(chatRow.glyph == .working)
        #expect(chatRow.section == .working)
        #expect(host.projectSummary("social").glyph == .working)
        if case .agent(.working) = store.session(chatID)?.state {} else {
            Issue.record("Expected .agent(.working) during local Starting, got \(String(describing: store.session(chatID)?.state))")
        }

        // Start a mission and let the host flip all member slots to .idle + unread: true while client-side Starting is still active.
        let missionDest = try await host.start(
            NewSessionDraft(kind: .mission, crew: "trio", title: "Slow launch", goal: "Check working glyphs", project: "social"),
            grid: grid
        )
        guard case .mission(let missionID) = missionDest else {
            Issue.record("Expected mission destination")
            return
        }
        let mission = try #require(host.mission(missionID.local))
        await connection.update { value in
            for member in mission.members {
                value.sessions[member.session]?.status = WireValue(.idle)
                value.sessions[member.session]?.unread = true
            }
        }
        let firstMember = try #require(mission.members.first?.session)
        #expect(host.startingOverlay(firstMember) == .chat)
        #expect(host.statusGlyph(forMission: mission) == .working)
        #expect(host.missionHeader(missionID.local).glyph == .working)
        #expect(host.missionHeader(missionID.local, session: firstMember).glyph == .working)
        #expect(host.missionAgentState(firstMember) == "Working")

        // Once the chat's local Starting settles (first visible paint confirmed), Sessions row immediately reflects .unread and header reflects .idle.
        await connection.setTranscript(chatID.local, Data("Ready".utf8))
        let chatTerminal = host.terminal(chatID.local)
        let rendererID = UUID()
        chatTerminal.registerRenderer(rendererID)
        chatTerminal.setRendererLive(rendererID, live: true)
        chatTerminal.attach(columns: 80, rows: 24)
        for _ in 0..<200 where chatTerminal.revision == 0 { await Task.yield() }
        chatTerminal.appliedOutput(through: chatTerminal.outputStart + chatTerminal.output.count, viewportHasVisiblePaint: true)
        await chatTerminal.drainCommands()

        #expect(host.startingOverlay(chatID.local) == nil)
        #expect(host.statusGlyph(forSession: chatID.local) == .unread)
        #expect(host.headerGlyph(chatID.local) == .idle)
        #expect(host.sidebarSection(chatID.local) == .finished)
        chatTerminal.detach()
    }
}
