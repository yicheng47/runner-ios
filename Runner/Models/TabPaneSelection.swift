import Foundation

enum TabPaneIndicator: Equatable { case selected, status(StatusGlyphKind) }

struct TabPaneSelection {
    var selected: String
    private(set) var order: [String] = []
    func resolved(in ids: [String]) -> String? {
        if ids.contains(selected) { return selected }
        if let index = order.firstIndex(of: selected) {
            let following = Array(order.dropFirst(index + 1)) + Array(order.prefix(index))
            if let next = following.first(where: { ids.contains($0) }) { return next }
        }
        return ids.first
    }
    mutating func reconcile(_ ids: [String]) {
        selected = resolved(in: ids) ?? selected
        order = ids
    }
}

@MainActor extension HostStore {
    func paneTab(_ session: String) -> Companion.Tab? {
        overview?.tabs.first { $0.panes.sessionIDs.contains(session) || $0.shells.contains(session) }
    }
    func terminalTab(keeping tabID: String, selected session: String) -> Companion.Tab? {
        if let tab = overview?.tabs.first(where: { $0.id == tabID }), !tabPaneIDs(tab).isEmpty {
            return tab
        }
        guard overview?.sessions[session] != nil else { return nil }
        return paneTab(session)
    }
    func tabPaneIDs(_ tab: Companion.Tab) -> [String] {
        (tab.panes.sessionIDs + tab.shells).filter { overview?.sessions[$0] != nil }
    }
    func tabTitle(_ tab: Companion.Tab) -> String {
        if !tab.name.isEmpty { return tab.name }
        return tabPaneIDs(tab).first.flatMap { overview?.sessions[$0]?.title } ?? AppLocale.string(LocalizedStringResource("workspace.tab", defaultValue: "Tab", comment: "Fallback title for an unnamed workspace tab"))
    }
    func hasPaneMenu(_ tab: Companion.Tab) -> Bool {
        let ids = tabPaneIDs(tab)
        guard !ids.isEmpty else { return false }
        return features.contains("layout") || ids.count > 1 || !tab.panes.sessionIDs.contains(where: { overview?.sessions[$0] != nil })
    }
    func renamesTab(for tab: Companion.Tab) -> Bool {
        tab.panes.sessionIDs.filter { overview?.sessions[$0] != nil }.count > 1 || !tab.name.isEmpty
    }
    func canAddPane(to tab: Companion.Tab) -> Bool {
        features.contains("layout") && tab.shells.isEmpty && pendingTabCleanups[tab.id] == nil && !actingOnSidebar.contains(tab.id)
    }
    func canMoveToOwnTab(_ session: String, in tab: Companion.Tab) -> Bool {
        features.contains("layout")
            && pendingTabCleanups[tab.id] == nil
            && !actingOnSidebar.contains(tab.id)
            && overview?.sessions[session] != nil
            && tab.panes.sessionIDs.contains(session)
            && tab.panes.sessionIDs.filter { overview?.sessions[$0] != nil }.count > 1
    }
    func existingPaneCandidates(for tab: Companion.Tab) -> [String] {
        guard let overview else { return [] }
        let matched: [(offset: Int, session: String)] = overview.tabs.enumerated().compactMap { offset, other in
            guard other.id != tab.id,
                  pendingTabCleanups[other.id] == nil,
                  other.project == tab.project,
                  other.shells.isEmpty,
                  case .leaf(let session?) = other.panes.effective,
                  !archivingChats.contains(session),
                  let value = overview.sessions[session],
                  value.kind.effective == .chat || value.kind.effective == .shell
            else { return nil }
            return (offset, session)
        }
        return matched.sorted { lhs, rhs in
            switch (SessionPlacement.isULID(lhs.session), SessionPlacement.isULID(rhs.session)) {
            case (true, true):
                lhs.session == rhs.session ? lhs.offset < rhs.offset : lhs.session > rhs.session
            case (true, false):
                true
            case (false, true):
                false
            case (false, false):
                lhs.offset < rhs.offset
            }
        }.map(\.session)
    }
    func paneState(_ session: String) -> String {
        if archivingChats.contains(session) { return AppLocale.string("Archiving") }
        return switch statusGlyph(forSession: session) {
        case .error: AppLocale.string("Error")
        case .stopped: AppLocale.string("Stopped")
        case .approval, .answer, .needsYou: AppLocale.string("Needs you")
        case .unread: AppLocale.string("Finished")
        case .working: AppLocale.string("Working")
        case .interrupted: AppLocale.string("Interrupted")
        case .idle, nil: AppLocale.string("Idle")
        }
    }
    func paneIndicator(_ session: String, selected: String) -> TabPaneIndicator {
        session == selected ? .selected : .status(statusGlyph(forSession: session) ?? (sessionStopped(session) ? .stopped : .idle))
    }
    func paneAccessibilityValue(_ tab: Companion.Tab, selected: String, paneIndex: Int, paneCount: Int) -> String {
        let state = archivingChats.contains(selected) ? AppLocale.string("Archiving") : headerGlyph(selected)?.accessibilityLabel
        let position = AppLocale.string(LocalizedStringResource("pane.position", defaultValue: "\(paneIndex + 1) of \(paneCount) panes", comment: "Spoken pane index and count"))
        let another = anotherPaneNeedsYou(tab, selected: selected) ? AppLocale.string("another pane needs you") : nil
        return [state, position, another].compactMap(\.self).joined(separator: ", ")
    }
    func anotherPaneNeedsYou(_ tab: Companion.Tab, selected: String) -> Bool {
        tabPaneIDs(tab).contains { $0 != selected && overview?.sessions[$0]?.status.effective == .needsYou }
    }
}
