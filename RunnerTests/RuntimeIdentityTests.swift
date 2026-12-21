import SwiftUI
import Testing
@testable import Runner

@MainActor struct RuntimeIdentityTests {
    private let agents: [(key: String, runtime: Runtime, name: String, tint: MarkTint)] = [
        ("codex", .codex, "Codex", .text),
        ("claude-code", .claude, "Claude Code", .claude),
        ("antigravity", .antigravity, "Antigravity CLI", .text),
        ("pi", .pi, "pi", .text),
        ("copilot", .copilot, "GitHub Copilot CLI", .copilot),
        ("trae", .trae, "TRAE CLI", .trae),
        ("cursor", .cursor, "Cursor", .text),
        ("grok", .grok, "Grok", .text),
        ("opencode", .opencode, "OpenCode", .text),
    ]

    @Test func sessionsSidebarAndMissionMembersKeepEveryAgentThroughStopAndResume() async throws {
        var overview = MockData.overview(
            missions: [.init(id: "agents", project: nil, title: "Agents", crew: "test", state: WireValue(.running), pinned: false,
                             members: agents.map { .init(handle: $0.key, session: "member-" + $0.key, lead: $0.key == "codex") }, asks: [], shells: [])],
            tabs: agents.map { MockData.tab($0.key, project: nil, name: $0.name) })
        for agent in agents {
            overview.sessions[agent.key] = MockData.session(agent.name, runtime: agent.key)
            overview.sessions["member-" + agent.key] = MockData.session(agent.name, kind: .agent, runtime: agent.key)
        }
        let account = try await MockAccount([.init(id: MockData.mac, name: "Mac", overview: overview)]).start()
        defer { account.finish() }
        let store = account.hosts, host = try #require(store.computer(MockData.mac))
        let missionID = MissionID(host: MockData.mac, local: "agents")
        for stopped in [false, true, false] {
            for key in overview.sessions.keys { overview.sessions[key]?.status = WireValue(stopped ? .stopped : .idle) }
            host.applyOverview(overview)
            for agent in agents {
                let session = try #require(store.session(.init(host: MockData.mac, local: agent.key)))
                let row = try #require(host.sidebarRows.first { $0.localID == agent.key })
                let member = try #require(store.mission(missionID)?.slots.first { $0.handle == agent.key })
                #expect(session.runtime == agent.runtime && session.runtime.rawValue == agent.name && session.detail == agent.name)
                #expect(session.state.isStopped == stopped)
                #expect(row.runtime == session.runtime && row.stopped == stopped && row.markTint == (stopped ? .off : agent.tint))
                #expect(member.runtime == session.runtime)
                #expect(store.missionViewRows(missionID).first { $0.slot?.handle == agent.key }?.detail == "\(agent.name) · \(stopped ? "Stopped" : "Idle")")
            }
        }
    }

    @Test func roleChatFollowsTheCurrentOverviewThroughRenameStopAndResume() async throws {
        var overview = MockData.overview(for: MockData.mac)
        overview.sessions["shortcuts"]?.roleHandle = " architect \n"
        overview.sessions["562-coder"]?.roleHandle = "ignored"
        let account = try await MockAccount([.init(id: MockData.mac, name: "Mac", overview: overview)]).start()
        defer { account.finish() }
        let host = try #require(account.hosts.computer(MockData.mac)), connection = account.connection(MockData.mac)
        let id = SessionID(host: MockData.mac, local: "shortcuts")
        #expect(host.searchRows("shortcuts").first?.avatarSeed == "architect")
        #expect(host.searchRows("architect").isEmpty)
        #expect(host.headerGlyph(id.local) == .approval)
        #expect(account.hosts.session(.init(host: MockData.mac, local: "562-coder"))?.avatarSeed == nil)

        await connection.update { $0.sessions["shortcuts"]?.title = "New title" }
        for status in [Companion.Status.stopped, .starting, .idle, .error] {
            await connection.status(id.local, status)
            let session = try #require(account.hosts.session(id))
            let row = try #require(host.activeSidebar.pinned.first { $0.head.localID == id.local }?.head)
            #expect(session.title == "New title" && session.avatarSeed == "architect" && session.runtime == .claude)
            #expect(row.avatarSeed == session.avatarSeed && row.runtime == session.runtime)
            #expect(row.dimmed == (status == .stopped))
            #expect(host.searchRows("New title").first?.avatarSeed == row.avatarSeed)
            #expect(host.headerGlyph(id.local) == row.glyph)
        }
        for handle in [" \t\n", "", "reviewer", nil] {
            await connection.update { $0.sessions["shortcuts"]?.roleHandle = handle }
            let expected = handle == "reviewer" ? handle : nil
            #expect(account.hosts.session(id)?.avatarSeed == expected)
            #expect(host.searchRows("New title").first?.avatarSeed == expected)
        }
    }

    @Test func directShellRoleUsesItsAvatarAndKeepsTerminalBehavior() async throws {
        var overview = MockData.overview(for: MockData.mac)
        overview.sessions["shell"]?.runtime = nil
        overview.sessions["shell"]?.roleHandle = " shell-ops "
        let account = try await MockAccount([.init(id: MockData.mac, name: "Mac", overview: overview)]).start()
        defer { account.finish() }
        let host = try #require(account.hosts.computer(MockData.mac))
        let id = SessionID(host: MockData.mac, local: "shell")
        await account.connection(MockData.mac).update { $0.sessions["shell"]?.title = "Ops console" }
        let session = try #require(account.hosts.session(id))
        let row = try #require(host.activeSidebar.terminals.first { $0.head.localID == id.local }?.head)
        #expect(session.kind == .shell && session.runtime == .shell && session.avatarSeed == "shell-ops")
        #expect(row.kind == .terminal && row.runtime == .shell && row.avatarSeed == session.avatarSeed)
        #expect(host.searchRows("Ops console").first?.avatarSeed == "shell-ops")
        #expect(host.actions(for: row).contains(.close) && !host.actions(for: row).contains(.stop))
        #expect(!host.linkableChatCandidates(forMission: "562").contains(id.local))
        let tab = try #require(host.paneTab("spec"))
        #expect(host.existingPaneCandidates(for: tab).contains(id.local))

        await account.connection(MockData.mac).update { $0.sessions["shell"]?.roleHandle = nil }
        let plain = try #require(account.hosts.session(id))
        #expect(plain.runtime == .shell && plain.avatarSeed == nil)
        #expect(host.searchRows("Ops console").first?.avatarSeed == nil)
    }

    @Test func mixedPanesKeepIndependentIdentitiesWhenSidebarAttentionMoves() async throws {
        let panes = Companion.Pane.split(WireValue(.row), [0.5, 0.5], .leaf("plain"), .leaf("role"))
        let link = Companion.LinkedChat(sessionId: "role", title: "Linked", archived: false, reports: true)
        var overview = MockData.overview(
            missions: [MockData.mission("mission", project: nil, title: "Mission", crew: "Crew", linkedChat: link)],
            tabs: [MockData.tab("tab", project: nil, name: "Review", panes: panes)],
            sessions: ["plain": MockData.session("Coder"), "role": MockData.session("Coder", status: .needsYou)])
        overview.sessions["role"]?.roleHandle = "coder"
        let account = try await MockAccount([.init(id: MockData.mac, name: "Mac", overview: overview)]).start()
        defer { account.finish() }
        let host = try #require(account.hosts.computer(MockData.mac))
        let group = try #require(host.groupHead(ofMission: "mission"))
        #expect(group.localID == "role" && group.avatarSeed == "coder" && group.glyph == .approval)
        #expect(host.searchRows("Review").first?.avatarSeed == "coder")

        await account.connection(MockData.mac).status("role", .stopped)
        let first = try #require(host.groupHead(ofMission: "mission"))
        #expect(first.localID == "plain" && first.avatarSeed == nil && !first.dimmed)
        let sessions = first.sessions.compactMap { account.hosts.session(.init(host: MockData.mac, local: $0)) }
        #expect(sessions.map(\.runtime) == [.claude, .claude])
        #expect(sessions.map(\.avatarSeed) == [nil, "coder"])
        for tabID in [nil, "tab"] {
            let page = GlassMenuPage.linkMission(host, mission: "mission", inTab: tabID)
            let items = try #require(page.groups.first)
            let role = try #require(items.first { $0.id == "mission.link.role" })
            #expect(role.leading == .mark(.claude, tint: .off, avatarSeed: "coder") && role.selected)
            #expect(items.first { $0.id == "mission.link.plain" }?.leading == .mark(.claude, tint: .claude))
        }
    }

    @Test func shellUnknownAndMissingKeysKeepSafeFallbacksWithoutSubstringMatches() async throws {
        let cases: [(key: String?, runtime: Runtime, kind: Companion.SessionKind)] = [
            ("shell", .shell, .shell), ("zsh", .shell, .shell), (nil, .shell, .shell),
            ("future-agent", .other, .chat), (nil, .other, .chat), ("", .other, .chat),
            ("codex-future", .other, .chat), ("not-claude", .other, .chat), ("claude", .claude, .chat),
        ]
        var overview = MockData.empty
        for (index, item) in cases.enumerated() {
            let id = String(index)
            overview.tabs.append(MockData.tab(id, project: nil, name: id))
            overview.sessions[id] = .init(kind: WireValue(item.kind), title: id, runtime: item.key, cwd: nil, status: WireValue(.idle), reason: nil, unread: false)
        }
        let account = try await MockAccount([.init(id: MockData.mac, name: "Mac", overview: overview)]).start()
        defer { account.finish() }
        let store = account.hosts, host = try #require(store.computer(MockData.mac))
        for (index, item) in cases.enumerated() {
            let session = try #require(store.session(.init(host: MockData.mac, local: String(index))))
            #expect(session.runtime == item.runtime)
            #expect(host.sidebarRows.first { $0.localID == String(index) }?.runtime == item.runtime)
            if item.runtime == .other { #expect(session.detail == "Agent" && session.runtime.asset == nil) }
        }
        #expect(Runtime(key: "shell") == .shell && Runtime(key: "CLAUDE-CODE") == .claude)
    }

    @Test func bundledMarksRenderAndOriginalColorsSurviveTintAndStoppedDimming() throws {
        for agent in agents {
            let asset = try #require(agent.runtime.asset)
            #expect(UIImage(named: asset) != nil)
            let live = try pixels(RuntimeMark(runtime: agent.runtime, size: 64))
            #expect(live.contains { $0.3 > 0 })
        }
        for runtime in [Runtime.antigravity, .pi, .opencode] {
            let live = try pixels(RuntimeMark(runtime: runtime, tint: .copilot, size: 64))
            let alternateTint = try pixels(RuntimeMark(runtime: runtime, tint: .trae, size: 64))
            let stopped = try pixels(RuntimeMark(runtime: runtime, tint: .off, size: 64))
            let liveAlpha = live.reduce(0) { $0 + Int($1.3) }, stoppedAlpha = stopped.reduce(0) { $0 + Int($1.3) }
            #expect(Double(stoppedAlpha) / Double(liveAlpha) > 0.43 && Double(stoppedAlpha) / Double(liveAlpha) < 0.47)
            #expect(zip(live, alternateTint).allSatisfy { a, b in a.0 == b.0 && a.1 == b.1 && a.2 == b.2 && a.3 == b.3 }, "Original artwork must ignore template tints")
            if runtime != .opencode { #expect(live.contains { $0.3 > 200 && abs(Int($0.0) - Int($0.1)) > 20 }) }
            #expect(zip(live, stopped).allSatisfy { a, b in
                abs(Double(b.0) - Double(a.0) * 0.45) < 3 && abs(Double(b.1) - Double(a.1) * 0.45) < 3 && abs(Double(b.2) - Double(a.2) * 0.45) < 3
            })
        }
        for agent in agents where !agent.runtime.usesOriginalColors {
            let live = try pixels(RuntimeMark(runtime: agent.runtime, tint: agent.tint, size: 64))
            let disabled = try pixels(RuntimeMark(runtime: agent.runtime, tint: .off, size: 64))
            let liveAlpha = live.reduce(0) { $0 + Int($1.3) }
            let disabledAlpha = disabled.reduce(0) { $0 + Int($1.3) }
            #expect(liveAlpha > 0 && disabledAlpha > 0)
            #expect(Double(disabledAlpha) / Double(liveAlpha) > 0.40 && Double(disabledAlpha) / Double(liveAlpha) < 0.50, "\(agent.runtime.rawValue) disabled tint should use markOff alpha")
            #expect(zip(live, disabled).contains { a, b in a.0 != b.0 || a.1 != b.1 || a.2 != b.2 || a.3 != b.3 })
        }
    }

    @Test func roleMarksMatchRolesAndFadeTheWholeAvatarWhenStopped() throws {
        let placements: [(SessionMark.Placement, CGFloat)] = [(.sidebar(runtimeSize: 17), 20), (.header, 18), (.menu, 30)]
        for (placement, size) in placements {
            let reference = try pixels(PixelAvatar(seed: "coder", size: size))
            let live = try pixels(SessionMark(runtime: .claude, avatarSeed: "coder", tint: .claude, placement: placement))
            let stopped = try pixels(SessionMark(runtime: .claude, avatarSeed: "coder", tint: .off, placement: placement))
            #expect(live.elementsEqual(reference, by: ==))
            #expect(zip(live, stopped).allSatisfy { a, b in abs(Double(b.3) - Double(a.3) * 0.45) < 3 })
        }
        let plain = try pixels(SessionMark(runtime: .claude, avatarSeed: nil, tint: .claude, placement: .header))
        let runtime = try pixels(RuntimeMark(runtime: .claude, tint: .claude, size: 14))
        #expect(plain.elementsEqual(runtime, by: ==))
    }

    @Test func avatarCacheTracksLightFillAndPerThemeHues() throws {
        let previous = Palette.activeTheme
        defer { Palette.apply(previous) }
        let avatar = PixelAvatar(seed: "coder", size: 30)
        Palette.apply(.runner)
        let dark = try pixels(avatar)
        #expect(dark.contains { $0.3 == 255 && $0.1 == 255 })
        for theme in TerminalThemeID.allCases {
            Palette.apply(theme)
            let rendered = try pixels(avatar)
            let hue = theme.avatar.accent
            if theme.isLight {
                #expect(rendered.contains { (19...21).contains($0.3) })
                #expect(rendered.contains { pixel in
                    pixel.3 == 255 && UInt(pixel.0) << 16 | UInt(pixel.1) << 8 | UInt(pixel.2) == hue
                })
            } else {
                let colors = Set(rendered.filter { $0.3 == 255 }.map { UInt($0.0) << 16 | UInt($0.1) << 8 | UInt($0.2) })
                #expect(colors.contains(theme.ui.raised))
                #expect(colors.contains(hue))
            }
        }
        Palette.apply(.runner)
        #expect(try pixels(avatar).elementsEqual(dark, by: ==))
    }

    private func pixels(_ mark: some View) throws -> [(UInt8, UInt8, UInt8, UInt8)] {
        let renderer = ImageRenderer(content: mark.environment(\.colorScheme, .dark))
        let image = try #require(renderer.cgImage)
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return stride(from: 0, to: bytes.count, by: 4).map { (bytes[$0], bytes[$0 + 1], bytes[$0 + 2], bytes[$0 + 3]) }
    }
}
