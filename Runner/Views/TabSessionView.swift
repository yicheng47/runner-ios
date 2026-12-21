import SwiftUI

struct TabPaneContext {
    let tab: Companion.Tab
    let hostID: HostID
    let selected: String
    let select: (String) -> Void
    /// The keyboard's state as the person left it, carried to the next pane they switch to.
    let keyboard: Binding<Bool?>
    var isAddingPane: Bool = false
    var splitError: String? = nil
    var pendingPlacement: SessionPlacement? = nil
    var startChat: (() -> Void)? = nil
    var startTerminal: (() -> Void)? = nil
    var addExisting: ((String) -> Void)? = nil
    var retryPlacement: (() -> Void)? = nil
}

struct TabSessionView: View {
    private struct NewChatTarget: Identifiable {
        let tab: Companion.Tab
        let beside: String
        let initialFolder: String?
        var id: String { "\(tab.id):\(beside)" }
    }

    @Environment(Hosts.self) private var store
    @Environment(\.dismiss) private var dismiss
    let hostID: HostID
    @State private var tabID: String
    @State private var selection: TabPaneSelection
    @State private var pendingSelection: String?
    @State private var keyboard: Bool?
    @State private var addingPane = false
    @State private var splitError: String?
    @State private var pendingPlacement: SessionPlacement?
    @State private var newChatTarget: NewChatTarget?
    init(hostID: HostID, tabID: String, initialSession: String) {
        self.hostID = hostID
        _tabID = State(initialValue: tabID)
        _selection = State(initialValue: TabPaneSelection(selected: initialSession))
    }
    private var host: HostStore? { store.computer(hostID) }
    private var tab: Companion.Tab? { host?.terminalTab(keeping: tabID, selected: selection.selected) }
    private var ids: [String] { tab.flatMap { host?.tabPaneIDs($0) } ?? [] }
    var body: some View {
        Group {
            if let host, let tab, let selected = selection.resolved(in: ids), let session = store.session(.init(host: hostID, local: selected)) {
                let context = host.hasPaneMenu(tab) ? TabPaneContext(
                    tab: tab,
                    hostID: hostID,
                    selected: selected,
                    select: {
                        pendingSelection = nil
                        splitError = nil
                        selection.selected = $0
                    },
                    keyboard: $keyboard,
                    isAddingPane: addingPane,
                    splitError: splitError,
                    pendingPlacement: pendingPlacement,
                    startChat: { openNewChat(host: host, tab: tab, beside: selected) },
                    startTerminal: { addTerminal(host: host, tab: tab, beside: selected) },
                    addExisting: { addExistingSession($0, host: host, tab: tab, beside: selected) },
                    retryPlacement: { retryPendingPlacement(host: host) }
                ) : nil
                if session.kind == .shell { ShellTerminalView(id: session.id, paneContext: context).id(session.id) }
                else { ChatSessionView(id: session.id, paneContext: context).id(session.id) }
            }
        }
        .onChange(of: tab?.id, initial: true) { _, id in
            if let id, id != tabID { tabID = id }
        }
        .onChange(of: ids, initial: true) { _, ids in
            if let pending = pendingSelection, ids.contains(pending) {
                selection.selected = pending
                pendingSelection = nil
            }
            selection.reconcile(ids)
            if ids.isEmpty { dismiss() }
        }
        .sheet(item: $newChatTarget) { target in
            if let host {
                NewSessionSheet(
                    host: host,
                    kind: .chat,
                    project: target.tab.project,
                    initialFolder: target.initialFolder,
                    grid: host.paneGrid(for: target.beside),
                    splitTarget: SplitSessionTarget(tab: target.tab, beside: target.beside),
                    recency: store.pickerRecency
                ) { destination in
                    if case .terminal(let sessionID) = destination {
                        selectWhenPresent(sessionID.local)
                    }
                }
                .runnerSheetAppearance(store)
            }
        }
    }

    private func selectWhenPresent(_ session: String) {
        if ids.contains(session) {
            selection.selected = session
            pendingSelection = nil
        } else {
            pendingSelection = session
        }
    }

    private func openNewChat(host: HostStore, tab: Companion.Tab, beside: String) {
        guard !addingPane, pendingPlacement == nil else { return }
        splitError = nil
        newChatTarget = NewChatTarget(tab: tab, beside: beside, initialFolder: host.overview?.sessions[beside]?.cwd)
    }

    private func addTerminal(host: HostStore, tab: Companion.Tab, beside: String) {
        guard !addingPane, pendingPlacement == nil else { return }
        addingPane = true
        splitError = nil
        Task {
            defer { addingPane = false }
            do {
                let destination = try await host.startShellInSplit(tab: tab, beside: beside)
                if case .terminal(let sessionID) = destination {
                    selectWhenPresent(sessionID.local)
                }
            } catch let failure as SessionPlacementFailure {
                pendingPlacement = failure.placement
                splitError = failure.localizedDescription
            } catch {
                splitError = (error as? ServiceFailure)?.message ?? error.localizedDescription
            }
        }
    }

    private func addExistingSession(_ session: String, host: HostStore, tab: Companion.Tab, beside: String) {
        guard !addingPane, pendingPlacement == nil else { return }
        addingPane = true
        splitError = nil
        Task {
            defer { addingPane = false }
            if await host.addExistingSession(session, to: tab, beside: beside) {
                selectWhenPresent(session)
            }
        }
    }

    private func retryPendingPlacement(host: HostStore) {
        guard let placement = pendingPlacement, !addingPane else { return }
        addingPane = true
        splitError = nil
        Task {
            defer { addingPane = false }
            do {
                let destination = try await host.retryPlacement(placement)
                pendingPlacement = nil
                if case .terminal(let sessionID) = destination {
                    selectWhenPresent(sessionID.local)
                }
            } catch let failure as SessionPlacementFailure {
                pendingPlacement = failure.placement
                splitError = failure.localizedDescription
            } catch {
                splitError = (error as? ServiceFailure)?.message ?? error.localizedDescription
            }
        }
    }
}
