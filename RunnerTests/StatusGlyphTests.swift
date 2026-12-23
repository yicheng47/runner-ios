import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Runner

@MainActor struct StatusGlyphTests {
    private let mac = MockData.mac

    private func seeded(_ change: (inout Companion.Overview) -> Void = { _ in }) -> HostStore {
        var overview = MockData.overview(for: mac)
        change(&overview)
        let host = HostStore(
            computer: .init(id: mac.rawValue, name: "MacBook Pro", info: .init(), fingerprint: "mock", online: true),
            pairing: nil,
            connection: MockConnection(overview: overview)
        )
        host.applyOverview(overview)
        return host
    }

    @Test func bundledLucideTemplatesRenderAndRespondToTint() throws {
        let names = [
            "StatusLoaderCircle",
            "StatusHand",
            "StatusMessageCircle",
            "StatusTriangleAlert",
            "StatusCirclePause",
            "StatusSquare",
            "StatusCircleAlert",
            "FolderClosed",
            "FolderOpen",
            "GitBranch",
            "GitCommitHorizontal",
            "Layers"
        ]
        for name in names {
            let red = try pixels(TemplateIcon(name: name, size: 24, color: Color(hex: 0xFF0000)))
            let green = try pixels(TemplateIcon(name: name, size: 24, color: Color(hex: 0x00FF00)))
            #expect(red.contains { $0.3 > 0 }, "\(name) must draw opaque template strokes")
            #expect(red.contains { $0.3 > 20 && $0.0 > $0.1 }, "\(name) should tint red")
            #expect(green.contains { $0.3 > 20 && $0.1 > $0.0 }, "\(name) should tint green")
        }
    }

    @Test func statusGlyphRendersAllStatesInFixedSlots() throws {
        let all: [StatusGlyphKind] = [
            .working, .idle, .unread, .approval, .answer, .needsYou, .interrupted, .stopped, .error
        ]
        for kind in all {
            let regular = try pixels(StatusGlyph(kind: kind, size: .regular), expectedSize: CGSize(width: 16, height: 16))
            let large = try pixels(StatusGlyph(kind: kind, size: .large), expectedSize: CGSize(width: 18, height: 18))
            #expect(regular.contains { $0.3 > 0 }, "\(kind) regular should render")
            #expect(large.contains { $0.3 > 0 }, "\(kind) large should render")
        }
    }

    @Test func projectSummaryFollowsStatusRollupPriorityAndReportsQuietCounts() throws {
        // Error outranks needs you, working, interrupted, and unread.
        let withError = seeded { overview in
            overview.sessions["quill-notes"]?.status = WireValue(.needsYou)
            overview.sessions["quill-index"]?.status = WireValue(.error)
            overview.sessions["quill-index"]?.errorAcknowledged = false
        }
        #expect(withError.projectSummary("quill") == .init(count: 1, state: .error, glyph: .error))

        // Failed mission also reports project error over live working/needsYou rows.
        let withFailedMission = seeded { overview in
            let idx = overview.missions.firstIndex { $0.id == "562" }!
            overview.missions[idx].pinned = false
            if let node = overview.sidebar?.firstIndex(where: { $0.id == "562" }) {
                overview.sidebar?[node].pinnedPosition = nil
            }
            overview.missions[idx].phase = WireValue(.failed)
        }
        #expect(withFailedMission.projectSummary("runner") == .init(count: 7, state: .error, glyph: .error))

        // Acknowledged error drops back to stopped/quiet when nothing else is live.
        let ackErrorOnly = seeded { overview in
            overview.sessions["quill-index"]?.status = WireValue(.error)
            overview.sessions["quill-index"]?.errorAcknowledged = true
            overview.sessions["quill-notes"]?.status = WireValue(.stopped)
            overview.sessions["quill-shell"]?.status = WireValue(.stopped)
        }
        #expect(ackErrorOnly.projectSummary("quill") == .init(count: 1, state: .stopped, glyph: nil))

        // Needs you outranks working, interrupted, and unread, and carries dominant kind.
        let approval = seeded { overview in
            overview.sessions["quill-notes"]?.status = WireValue(.needsYou)
            overview.sessions["quill-notes"]?.reason = WireValue(.approval)
            overview.sessions["quill-index"]?.status = WireValue(.working)
        }
        #expect(approval.projectSummary("quill") == .init(count: 1, state: .needsYou(1), glyph: .approval))

        let answer = seeded { overview in
            overview.sessions["quill-notes"]?.status = WireValue(.needsYou)
            overview.sessions["quill-notes"]?.reason = WireValue(.answer)
        }
        #expect(answer.projectSummary("quill") == .init(count: 1, state: .needsYou(1), glyph: .answer))

        let other = seeded { overview in
            overview.sessions["quill-notes"]?.status = WireValue(.needsYou)
            overview.sessions["quill-notes"]?.reason = nil
        }
        #expect(other.projectSummary("quill") == .init(count: 1, state: .needsYou(1), glyph: .needsYou))

        // Interrupted mission ranks tier 3 over unread and quiet rows.
        let interruptedMission = seeded { overview in
            let idx = overview.missions.firstIndex { $0.id == "701" }!
            overview.missions[idx].project = "runner-web"
            overview.missions[idx].linkedChat = nil
            overview.missions[idx].phase = WireValue(.interrupted)
            if let node = overview.sidebar?.firstIndex(where: { $0.id == "701" }) {
                overview.sidebar?[node].parent = "runner-web"
            }
            for id in overview.missions[idx].members.map(\.session) {
                overview.sessions[id]?.status = WireValue(.idle)
            }
            overview.sessions["draft-email"]?.unread = true
        }
        #expect(interruptedMission.projectSummary("runner-web") == .init(count: 3, state: .interrupted, glyph: .interrupted))

        // Working ranks over unread.
        let workingVsUnread = seeded { overview in
            overview.sessions["draft-email"]?.status = WireValue(.working)
            overview.sessions["draft-email"]?.unread = true
            overview.sessions["web-preview"]?.unread = true
        }
        #expect(workingVsUnread.projectSummary("runner-web") == .init(count: 2, state: .working, glyph: .working))

        // Unread ranks over quiet (idle and stopped).
        let unreadOnly = seeded { overview in
            overview.sessions["draft-email"]?.unread = true
        }
        #expect(unreadOnly.projectSummary("runner-web") == .init(count: 2, state: .finished, glyph: .unread))

        // Quiet idle, stopped-only, and empty projects report no glyph.
        let idleOnly = seeded()
        #expect(idleOnly.projectSummary("runner-web") == .init(count: 2, state: .idle, glyph: nil))
        #expect(idleOnly.projectSummary("social") == .init(count: 0, state: nil, glyph: nil))

        let stoppedOnly = seeded { overview in
            for id in ["draft-email", "web-preview"] {
                overview.sessions[id]?.status = WireValue(.stopped)
            }
        }
        #expect(stoppedOnly.projectSummary("runner-web") == .init(count: 2, state: .stopped, glyph: nil))
    }

    @Test func errorStoppedInterruptedAndNeedsYouKindsMapConsistentlyAcrossSurfaces() throws {
        let host = seeded { overview in
            overview.sessions["draft-email"]?.status = WireValue(.error)
            overview.sessions["draft-email"]?.errorAcknowledged = false
            overview.sessions["web-preview"]?.status = WireValue(.stopped)
            overview.sessions["quill-index"]?.status = WireValue(.needsYou)
            overview.sessions["quill-index"]?.reason = WireValue(.unknown)
            overview.sessions["quill-notes"]?.status = WireValue(.needsYou)
            overview.sessions["quill-notes"]?.reason = WireValue(.answer)

            let idx = overview.missions.firstIndex { $0.id == "562" }!
            overview.missions[idx].asks = []
            overview.missions[idx].phase = WireValue(.interrupted)
            for id in overview.missions[idx].members.map(\.session) {
                overview.sessions[id]?.status = WireValue(.idle)
            }
        }

        let errorRow = try #require(host.sidebarRows.first { $0.localID == "draft-email" })
        #expect(errorRow.glyph == .error)
        #expect(!errorRow.dimmed, "Open error keeps live mark and title weight/color")
        #expect(errorRow.markTint == .text)
        #expect(host.headerGlyph("draft-email") == .error)

        let claudeError = seeded { overview in
            overview.sessions["spec"]?.status = WireValue(.error)
            overview.sessions["spec"]?.errorAcknowledged = false
        }
        let claudeRow = try #require(claudeError.sidebarRows.first { $0.localID == "spec" })
        #expect(claudeRow.glyph == .error && !claudeRow.dimmed && claudeRow.markTint == .claude)

        // Mission approval, ask, and generic phase.needsYou cases align across row and header.
        let missionStates = seeded { overview in
            let idx = overview.missions.firstIndex { $0.id == "562" }!
            overview.missions[idx].asks = []
            for id in overview.missions[idx].members.map(\.session) {
                overview.sessions[id]?.status = WireValue(.idle)
                overview.sessions[id]?.reason = nil
            }
            overview.sessions["562-coder"]?.status = WireValue(.needsYou)
            overview.sessions["562-coder"]?.reason = WireValue(.approval)
        }
        #expect(missionStates.sidebarRows.first { $0.localID == "562" }?.glyph == .approval)
        #expect(missionStates.missionHeader("562").glyph == .approval)
        #expect(missionStates.missionHeader("562", session: "562-coder").glyph == .approval)

        let missionPhaseNeedsYou = seeded { overview in
            let idx = overview.missions.firstIndex { $0.id == "562" }!
            overview.missions[idx].asks = []
            overview.missions[idx].phase = WireValue(.needsYou)
            for id in overview.missions[idx].members.map(\.session) {
                overview.sessions[id]?.status = WireValue(.idle)
                overview.sessions[id]?.reason = nil
            }
        }
        #expect(missionPhaseNeedsYou.sidebarRows.first { $0.localID == "562" }?.glyph == .needsYou)
        #expect(missionPhaseNeedsYou.missionHeader("562").glyph == .needsYou)

        #expect(ScopeSummary(count: 2, state: .error, glyph: .error).text == "2 sessions · error")
        #expect(ScopeSummary(count: 1, state: .interrupted, glyph: .interrupted).text == "1 session · interrupted")

        let stoppedRow = try #require(host.sidebarRows.first { $0.localID == "web-preview" })
        #expect(stoppedRow.glyph == .stopped)
        #expect(stoppedRow.dimmed)
        #expect(stoppedRow.markTint == .off)
        #expect(host.headerGlyph("web-preview") == .stopped)

        #expect(host.paneIndicator("quill-index", selected: "quill-notes") == .status(.needsYou))
        #expect(host.paneIndicator("quill-notes", selected: "quill-index") == .status(.answer))
        #expect(host.paneIndicator("draft-email", selected: "web-preview") == .status(.error))

        let interruptedRow = try #require(host.sidebarRows.first { $0.localID == "562" })
        #expect(interruptedRow.glyph == .interrupted)
        #expect(!interruptedRow.dimmed)
        let interruptedHeader = host.missionHeader("562")
        #expect(interruptedHeader.glyph == .interrupted)
        #expect(!interruptedHeader.dimmed)
        #expect(interruptedHeader.accessibilityState == "Interrupted")

        // Acknowledged error settles to stopped across row, header, and switcher.
        let ackHost = seeded { overview in
            overview.sessions["draft-email"]?.status = WireValue(.error)
            overview.sessions["draft-email"]?.errorAcknowledged = true
        }
        let ackRow = try #require(ackHost.sidebarRows.first { $0.localID == "draft-email" })
        #expect(ackRow.glyph == .stopped && ackRow.dimmed)
        #expect(ackHost.headerGlyph("draft-email") == .stopped)
        #expect(ackHost.paneIndicator("draft-email", selected: "web-preview") == .status(.stopped))

        // Stopped + unread, acknowledged-error + unread, and ended mission + unread render stopped glyph
        // consistently across rows, headers, and switcher while preserving spec 15 summary unread state.
        let stoppedUnread = seeded { overview in
            overview.sessions["draft-email"]?.status = WireValue(.stopped)
            overview.sessions["draft-email"]?.unread = true
            overview.sessions["web-preview"]?.status = WireValue(.error)
            overview.sessions["web-preview"]?.errorAcknowledged = true
            overview.sessions["web-preview"]?.unread = true

            let idx = overview.missions.firstIndex { $0.id == "562" }!
            overview.missions[idx].asks = []
            overview.missions[idx].pinned = false
            overview.missions[idx].project = "social"
            if let node = overview.sidebar?.firstIndex(where: { $0.id == "562" }) {
                overview.sidebar?[node].parent = "social"
                overview.sidebar?[node].pinnedPosition = nil
            }
            overview.missions[idx].state = WireValue(.stopped)
            overview.missions[idx].phase = WireValue(.ended)
            for id in overview.missions[idx].members.map(\.session) {
                overview.sessions[id]?.status = WireValue(.stopped)
                overview.sessions[id]?.unread = true
            }
        }
        let draftRow = try #require(stoppedUnread.sidebarRows.first { $0.localID == "draft-email" })
        #expect(draftRow.glyph == .stopped && draftRow.dimmed)
        #expect(stoppedUnread.headerGlyph("draft-email") == .stopped)
        #expect(stoppedUnread.paneIndicator("draft-email", selected: "web-preview") == .status(.stopped))

        let webRow = try #require(stoppedUnread.sidebarRows.first { $0.localID == "web-preview" })
        #expect(webRow.glyph == .stopped && webRow.dimmed)
        #expect(stoppedUnread.headerGlyph("web-preview") == .stopped)
        #expect(stoppedUnread.paneIndicator("web-preview", selected: "draft-email") == .status(.stopped))

        #expect(stoppedUnread.projectSummary("runner-web") == .init(count: 2, state: .finished, glyph: nil))

        let endedMissionRow = try #require(stoppedUnread.sidebarRows.first { $0.localID == "562" })
        #expect(endedMissionRow.glyph == .stopped && endedMissionRow.dimmed)
        #expect(stoppedUnread.missionHeader("562").glyph == .stopped)
        #expect(stoppedUnread.missionHeader("562").accessibilityState == "Stopped")
        #expect(stoppedUnread.missionHeader("562", session: "562-coder").glyph == .stopped)
        #expect(stoppedUnread.projectSummary("social") == .init(count: 1, state: .finished, glyph: nil))

        // tab.panes accessibility value conveys current glyph status plus pane position and other-pane attention.
        let splitTab = try #require(host.overview?.tabs.first { $0.id == "quill-index" })
        #expect(host.paneAccessibilityValue(splitTab, selected: "quill-index", paneIndex: 0, paneCount: 2) == "Needs you, 1 of 2 panes, another pane needs you")
        let draftTab = try #require(stoppedUnread.overview?.tabs.first { $0.id == "draft-email" })
        #expect(stoppedUnread.paneAccessibilityValue(draftTab, selected: "draft-email", paneIndex: 0, paneCount: 1) == "Stopped, 1 of 1 pane")
    }

    @Test func missionViewSwitcherKeepsUnselectedFeedStatusGlyph() async throws {
        let account = try await MockAccount([
            .init(id: mac, name: "Mac", overview: MockData.overview(for: mac), feeds: [:], features: MockConnection.features)
        ]) {
            MockConnection(overview: $0.overview, feeds: $0.feeds, features: $0.features)
        }.start()
        defer { account.finish() }
        let rows = account.hosts.missionViewRows(.init(host: mac, local: "562"))
        let codexSlot = rows.dropFirst().first?.slot?.id
        #expect(MissionView.viewItemTrailing(for: rows[0], selectedSlot: codexSlot) == .mission(.answer, pendingAsks: 1, selected: false))
        #expect(MissionView.viewItemTrailing(for: rows[0], selectedSlot: nil) == .mission(.answer, pendingAsks: 1, selected: true))

        await account.connection(mac).update { overview in
            overview.missions[0].asks.append(.init(question: "second-q", from: "qa", prompt: "Second?", choices: ["Yes", "No"]))
        }
        let updatedRows = account.hosts.missionViewRows(.init(host: mac, local: "562"))
        #expect(MissionView.viewItemTrailing(for: updatedRows[0], selectedSlot: codexSlot) == .mission(.answer, pendingAsks: 2, selected: false))
        #expect(MissionView.viewItemTrailing(for: updatedRows[0], selectedSlot: nil) == .mission(.answer, pendingAsks: 2, selected: true))
    }

    private func pixels<V: View>(_ view: V, expectedSize: CGSize? = nil) throws -> [(UInt8, UInt8, UInt8, UInt8)] {
        let renderer = ImageRenderer(content: view.environment(\.colorScheme, .dark))
        renderer.scale = 1
        let image = try #require(renderer.cgImage)
        if let expectedSize {
            #expect(image.width == Int(expectedSize.width) && image.height == Int(expectedSize.height))
        }
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try #require(
                CGContext(
                    data: buffer.baseAddress,
                    width: image.width,
                    height: image.height,
                    bitsPerComponent: 8,
                    bytesPerRow: image.width * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                )
            )
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return stride(from: 0, to: bytes.count, by: 4).map {
            (bytes[$0], bytes[$0 + 1], bytes[$0 + 2], bytes[$0 + 3])
        }
    }
}
