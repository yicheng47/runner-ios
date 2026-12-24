import SwiftUI

struct ChatSessionView: View {
    @Environment(Hosts.self) private var store
    @Environment(\.dismiss) private var dismiss
    let id: SessionID
    var paneContext: TabPaneContext? = nil
    @State private var renaming = false
    @State private var name = ""
    @State private var confirmingArchive = false
    @State private var pendingSession: String?
    @State private var destination: SessionID?
    @State private var viewingToken = UUID()

    var body: some View {
        Group {
            if let session = store.session(id), let host = store.computer(id.host) {
                let tab = paneContext?.tab ?? host.chatTab(id.local)
                SessionScreen(session: session, host: host, paneContext: paneContext, stopped: host.sessionStopped(id.local),
                              actions: actionsPage(host, title: tab.map { host.tabTitle($0) } ?? session.title),
                              menuDisabled: host.state != .connected || host.actingOnChat.contains(id.local) || host.archivingChats.contains(id.local) || host.actingOnSidebar.contains(id.local) || tab.map { host.actingOnSidebar.contains($0.id) } == true || paneContext?.isAddingPane == true,
                              actionsIdentifier: "chat.actions", actionsLabel: AppLocale.string("Chat actions")) {
                    if host.state != .unknownDevice {
                        DemoNotice(offline: !store.canAct(on: id.host), reconnecting: store.computer(id.host)?.isReconnecting == true, state: store.computer(id.host)?.state).padding(.horizontal, 16).padding(.bottom, 8)
                    }
                    if let error = host.chatErrors[id.local] ?? (paneContext?.tab.id ?? host.chatTab(id.local)?.id).flatMap({ host.tabError(for: $0) }) {
                        Text(error).uiFont(.badge).foregroundStyle(Palette.warning).frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16).padding(.bottom, 8).accessibilityIdentifier("chat.actionError")
                    }
                    if host.pendingChatPlacements[id.local] != nil {
                        Button("Retry placing fork") { perform(.fork, host) }
                            .uiFont(.badge).padding(.bottom, 8)
                            .disabled(host.state != .connected || host.actingOnChat.contains(id.local) || host.archivingChats.contains(id.local) || !host.supports(.fork, session: id.local))
                            .accessibilityIdentifier("chat.retryFork")
                    }
                    TerminalPane(session: session, carriedKeyboard: paneContext?.keyboard, onResume: { perform(.resume, host) })
                }
                .alert(host.renameAlertTitle(for: id.local, in: paneContext?.tab), isPresented: $renaming) {
                    TextField("Name", text: $name)
                    Button("Cancel", role: .cancel) {}
                    Button("Rename") { perform(.rename, host) }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .confirmationDialog("Archive \(session.title)?", isPresented: $confirmingArchive, titleVisibility: .visible) {
                    Button("Archive Chat", role: .destructive) { perform(.archive, host) }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("\(session.runtime.displayName) is still working. Archiving stops it; restore the chat from Archived on \(host.computer.name).")
                }
                .onAppear { store.beginViewing(id, token: viewingToken) }
                .onChange(of: id) { oldID, newID in
                    store.endViewing(oldID, token: viewingToken)
                    store.beginViewing(newID, token: viewingToken)
                }
                .onDisappear { store.endViewing(id, token: viewingToken) }
            }
        }
        .onChange(of: store.session(id) == nil) { _, removed in if removed && paneContext == nil { dismiss() } }
        .onChange(of: availableDestination) { _, next in
            if let next { destination = next; pendingSession = nil }
        }
        .navigationDestination(item: $destination) { SessionTerminalView(id: $0) }
    }

    private var availableDestination: SessionID? {
        guard let pendingSession else { return nil }
        let next = SessionID(host: id.host, local: pendingSession)
        return store.session(next) == nil ? nil : next
    }
    private func actionsPage(_ host: HostStore, title: String) -> GlassMenuPage {
        let tab = paneContext?.tab ?? host.chatTab(id.local), pinned = tab?.pinned == true
        return .actions(host.sessionMenu(id.local, in: tab),
            label: {
                if $0 == .pin {
                    return pinned
                        ? AppLocale.string("Unpin")
                        : AppLocale.string(LocalizedStringResource("sidebar.action.pin", defaultValue: "Pin", comment: "Sidebar action to pin a session"))
                }
                if $0 == .fork && host.pendingChatPlacements[id.local] != nil {
                    return AppLocale.string("Retry placing fork")
                }
                return $0.title
            },
            symbol: { $0 == .pin && pinned ? "pin.slash" : $0.symbol },
            enabled: { host.overviewCurrent || !$0.changesRunState },
            move: tab.map { .move(host, target: .init(kind: .tab, id: $0.id), current: $0.project) }) { action in
            switch action {
            case .rename: name = title; renaming = true
            case .pin: perform(.pin, host)
            case .fork: perform(.fork, host)
            case .moveToOwnTab:
                if let tab { Task { _ = await host.moveToOwnTab(id.local, from: tab) } }
            case .stop: perform(.stop, host)
            case .resume: perform(.resume, host)
            case .archive:
                if host.sessionStopped(id.local) { perform(.archive, host) }
                else { confirmingArchive = true }
            default: break
            }
        }
    }
    private func perform(_ action: HostStore.ChatAction, _ host: HostStore) {
        let newName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            if action == .rename {
                await host.performRename(session: id.local, in: paneContext?.tab, name: newName)
                return
            }
            if let paneContext, action == .pin {
                await host.actOnTab(.pin, tab: paneContext.tab.id)
                return
            }
            if let next = await host.actOnChat(action, session: id.local, name: newName), next != id.local {
                pendingSession = next
            }
        }
    }
}
