import SwiftUI

struct SessionTerminalView: View {
    @Environment(Hosts.self) private var store
    let id: SessionID
    @State private var isChat = false
    @State private var missionID: MissionID?
    @State private var slotID: SlotID?
    @State private var tabID: String?
    private var paneTabID: String? {
        if let tabID { return tabID }
        guard let host = store.computer(id.host), let tab = host.paneTab(id.local), host.hasPaneMenu(tab) else { return nil }
        return tab.id
    }
    var body: some View {
        if let target = missionID ?? store.session(id)?.missionID, missionID != nil || store.session(id)?.kind == .agent {
            MissionView(id: target, initialSlot: slotID ?? store.session(id)?.slotID)
                .onAppear { missionID = target; slotID = store.session(id)?.slotID }
        } else if let target = paneTabID {
            TabSessionView(hostID: id.host, tabID: target, initialSession: id.local).onAppear { tabID = target }
        } else if isChat || store.session(id)?.kind == .chat {
            ChatSessionView(id: id).onAppear { isChat = true }
        } else { ShellTerminalView(id: id) }
    }
}

struct ShellTerminalView: View {
    @Environment(Hosts.self) private var store
    @Environment(\.dismiss) private var dismiss
    let id: SessionID
    var paneContext: TabPaneContext? = nil
    @State private var renaming = false
    @State private var name = ""
    @State private var confirmingClose = false
    @State private var viewingToken = UUID()

    var body: some View {
        Group {
            if let session = store.session(id), let host = store.computer(id.host) {
                let tab = paneContext?.tab ?? host.shellTab(id.local)
                SessionScreen(session: session, host: host, paneContext: paneContext,
                              actions: actionsPage(host, title: tab.map { host.tabTitle($0) } ?? session.title),
                              menuDisabled: host.state != .connected || host.actingOnShell.contains(id.local) || host.actingOnSidebar.contains(id.local) || tab.map { host.actingOnSidebar.contains($0.id) } == true || paneContext?.isAddingPane == true,
                              actionsIdentifier: "shell.actions", actionsLabel: AppLocale.string("Terminal actions")) {
                    if host.state != .unknownDevice {
                        DemoNotice(offline: !store.canAct(on: id.host), reconnecting: store.computer(id.host)?.isReconnecting == true, state: store.computer(id.host)?.state).padding(.horizontal, 16).padding(.bottom, 8)
                    }
                    if let error = host.shellErrors[id.local] ?? (paneContext?.tab.id ?? host.shellTab(id.local)?.id).flatMap({ host.tabError(for: $0) }) {
                        Text(error).uiFont(.badge).foregroundStyle(Palette.warning).frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16).padding(.bottom, 8).accessibilityIdentifier("shell.actionError")
                    }
                    TerminalPane(session: session, carriedKeyboard: paneContext?.keyboard)
                }
                .alert(host.renameAlertTitle(for: id.local, in: paneContext?.tab), isPresented: $renaming) {
                    TextField("Name", text: $name)
                    Button("Cancel", role: .cancel) {}
                    Button("Rename") { perform(.rename, host) }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .onAppear { store.beginViewing(id, token: viewingToken) }
                .onChange(of: id) { oldID, newID in
                    store.endViewing(oldID, token: viewingToken)
                    store.beginViewing(newID, token: viewingToken)
                }
                .onDisappear { store.endViewing(id, token: viewingToken) }
                .confirmationDialog("Close \(session.title)?", isPresented: $confirmingClose, titleVisibility: .visible) {
                    Button("Close terminal", role: .destructive) { perform(.close, host) }
                    Button("Cancel", role: .cancel) {}
                } message: { Text("This ends the shell on \(host.computer.name).") }
            }
        }
        .onChange(of: store.session(id) == nil) { _, removed in if removed && paneContext == nil { dismiss() } }
    }
    private func actionsPage(_ host: HostStore, title: String) -> GlassMenuPage {
        let tab = paneContext?.tab ?? host.shellTab(id.local), pinned = tab?.pinned == true
        return .actions(host.sessionMenu(id.local, in: tab),
            label: { $0 == .pin && pinned ? AppLocale.string("Unpin") : $0.title },
            symbol: { $0 == .pin && pinned ? "pin.slash" : $0.symbol },
            move: tab.map { .move(host, target: .init(kind: .tab, id: $0.id), current: $0.project) }) { action in
            switch action {
            case .rename: name = title; renaming = true
            case .pin: perform(.pin, host)
            case .moveToOwnTab:
                if let tab { Task { _ = await host.moveToOwnTab(id.local, from: tab) } }
            case .close: confirmingClose = true
            default: break
            }
        }
    }
    private func perform(_ action: HostStore.ShellAction, _ host: HostStore) {
        let newName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            if action == .rename {
                await host.performRename(session: id.local, in: paneContext?.tab, name: newName)
            } else if let paneContext, action == .pin {
                await host.actOnTab(.pin, tab: paneContext.tab.id)
            } else { await host.actOnShell(action, session: id.local, name: newName) }
        }
    }
}

struct TerminalPane: View {
    @Environment(Hosts.self) private var store
    let session: DemoSession
    var isVisible = true
    var openURL: @MainActor (URL) -> Void = { UIApplication.shared.open($0) }
    private let carriedKeyboard: Binding<Bool?>?
    private let onResume: (() -> Void)?

    init(
        session: DemoSession,
        isVisible: Bool = true,
        carriedKeyboard: Binding<Bool?>? = nil,
        openURL: @escaping @MainActor (URL) -> Void = { UIApplication.shared.open($0) },
        onResume: (() -> Void)? = nil
    ) {
        self.session = session
        self.isVisible = isVisible
        self.carriedKeyboard = carriedKeyboard
        self.openURL = openURL
        self.onResume = onResume
    }

    var body: some View {
        if let service = store.terminal(for: session.id) {
            // Key by service identity so in-place revoked re-pairing cleanly binds Ghostty to the replacement HostStore.
            TerminalPaneBody(
                session: session,
                service: service,
                isVisible: isVisible,
                carriedKeyboard: carriedKeyboard,
                openURL: openURL,
                onResume: onResume
            )
            .id(ObjectIdentifier(service))
        }
    }
}

private struct TerminalPaneBody: View {
    @Environment(Hosts.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let session: DemoSession
    let service: TerminalSession
    var isVisible = true
    var openURL: @MainActor (URL) -> Void = { UIApplication.shared.open($0) }
    @State private var keyboard = TerminalKeyboardHandle()
    @State private var compose = TerminalComposeHandle()
    @State private var sources = PhotoSources()
    @State private var pasted: String?
    @State private var photoWarning: String?
    @State private var measuredGrid: TerminalGrid?
    @State private var isAppeared = false
    @State private var photoPaneVisible = false
    @State private var modifiers = TerminalInputModifiers()
    @State private var navigation = TerminalKeyLayer.main
    @State private var input = TerminalInputState()
    @State private var reservingKeyboard = true
    @State private var layoutSettled = false
    @AppStorage("terminal.keyboardLift") private var keyboardLift = 0.0
    private let carriedKeyboard: Binding<Bool?>?
    private let onResume: (() -> Void)?

    init(
        session: DemoSession,
        service: TerminalSession,
        isVisible: Bool = true,
        carriedKeyboard: Binding<Bool?>? = nil,
        openURL: @escaping @MainActor (URL) -> Void = { UIApplication.shared.open($0) },
        onResume: (() -> Void)? = nil
    ) {
        self.session = session
        self.service = service
        self.isVisible = isVisible
        self.carriedKeyboard = carriedKeyboard
        self.openURL = openURL
        self.onResume = onResume
    }

    private var isRevoked: Bool {
        service.state == .unknownDevice || store.computer(session.id.host)?.state == .unknownDevice
    }

    var body: some View {
        VStack(spacing: 0) {
            if isRevoked {
                RevokedDeviceCard(
                    name: store.host(session.id.host)?.name ?? AppLocale.string("this computer"),
                    pinEligibility: store.revokedPinEligibility(for: session.id.host),
                    compactCopy: true,
                    onPairQR: { store.presentPairing(target: session.id.host) },
                    onPairPIN: { store.presentPinPairing(target: session.id.host) }
                )
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
            if !isRevoked, !isArchiving, !stoppedAgent, service.canTakeControl {
                TerminalControlRow(controller: service.controller) {
                    guard !isArchiving else { return }
                    service.takeControl()
                }
            }
            GeometryReader { _ in
                GhosttyTerminalView(service: service, output: service.output, style: TerminalMetricsStyle(preferences: store.preferences), isVisible: isVisible,
                    openURL: openURL,
                    onSystemPaste: systemPaste,
                    onPinchFontSize: { store.preferences.setFontSize(Double($0)) }) { grid in
                    measuredGrid = grid
                    if isAppeared && layoutSettled { service.attach(columns: grid.columns, rows: grid.rows) }
                }
            }.background(Palette.terminal).clipped()
                .allowsHitTesting(!isArchiving && !isRevoked && !reviewing)
                .opacity(isRevoked ? 0.55 : 1)
                .accessibilityElement(children: .contain).accessibilityLabel("Terminal output").accessibilityIdentifier("terminal.viewport")
                .accessibilityHidden(isArchiving)
                .overlay { viewportOverlay }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: isArchiving)
            if let error = service.error { Text(error).uiFont(.badge).foregroundStyle(Palette.warning).padding(.horizontal, 12) }
            terminalState(service)
            if let pasted {
                Label(pasted, systemImage: "checkmark").font(.subheadline)
                    .accessibilityIdentifier("terminal.photos.pasted")
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading).background(Palette.accentTint)
                    .transition(.opacity)
            }
            if reviewing {
                TerminalPhotoReview(draft: service.photos, sources: sources,
                    destination: (store.host(session.id.host)?.name ?? "") + " · " + session.title,
                    eligible: photoEligible, unsupported: unsupported, paste: deliverPhotos)
            }
            if service.keepsInputPresented || stoppedAgent || isArchiving || attaching(service) { controls(service) }
            TerminalInputProxy(handle: keyboard, focused: reviewing ? input.typing : input.keyboardVisible && !input.drafting,
                yielding: !reviewing && input.drafting && input.draftFocused,
                allowed: service.keepsInputPresented && isVisible && !isArchiving, paused: reviewing, onPhotos: addPhotos,
                appearance: store.effectiveTheme.isLight ? .light : .dark,
                modifierArmed: { modifiers.control || modifiers.alt },
                onInput: { service.send(modifiers.consume($0), allowed: service.canInput) },
                onKey: { key, hardware in sendKey(key, service, hardware: hardware) },
                onDraft: { service.drawDraft?($0) },
                onCommitDraft: { service.holdCommittedDraft?($0) },
                onPaste: { service.paste($0, allowed: service.canInput) },
                onFocusGained: { input.focusChanged(true) },
                onFocusLost: { if !reviewing && sources.request == nil { input.focusChanged(false) } })
                .frame(width: 1, height: 1).clipped().accessibilityHidden(true)
            Color.clear.frame(height: reservedKeyboard(service))
        }
        // While reserving, the spacer stands in for the keyboard, so the keyboard's own inset must not shrink the pane as well.
        .ignoresSafeArea(reservedKeyboard(service) > 0 ? .keyboard : [], edges: .bottom)
        .onAppear {
            isAppeared = true
        }
        .photoSources(sources, limit: service.photos.remaining, receive: addPhotos)
        .alert("Photos unavailable", isPresented: Binding(get: { photoWarning != nil }, set: { if !$0 { photoWarning = nil } })) {
            Button("OK") { photoWarning = nil }
        } message: { Text(verbatim: photoWarning ?? "") }
        .onChange(of: photoGeneration) { _, _ in interruptPhotos() }
        .onChange(of: photoEligible) { _, eligible in if !eligible { interruptPhotos() } }
        .task(id: pasted) {
            guard pasted != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { withAnimation { pasted = nil } }
        }
        .onDisappear { interruptPhotos(); isAppeared = false; layoutSettled = false; service.clearSelection?(); resetInput(); service.detach() }
        // A pushed screen's first layout isn't its last: live QA saw a re-entry attach at 23 rows and resize to 19 within 62 ms.
        .task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, isAppeared else { return }
            layoutSettled = true
            if let measuredGrid { service.attach(columns: measuredGrid.columns, rows: measuredGrid.rows) }
        }
        .onChange(of: isVisible, initial: true) { _, visible in
            photoPaneVisible = visible
            if !visible { interruptPhotos(); pasted = nil; service.clearSelection?(); resetInput() }
        }
        .onChange(of: isArchiving) { _, archiving in
            if archiving { service.clearSelection?(); resetInput() }
        }
        .onChange(of: service.canInput || service.inputPaused) { _, open in
            if !open { input.inputLost(); navigation = .main; modifiers = .init() }
        }
        .onChange(of: TerminalInputState.Gate(stopped: stoppedAgent || isArchiving, ready: service.canInput && isVisible && !isArchiving), initial: true) { old, new in
            if old.stopped != new.stopped { reservingKeyboard = true }
            input.gateChanged(from: old, to: new, carried: carriedKeyboard?.wrappedValue, keyboardOnOpen: store.preferences.keyboardOnOpen)
            guard new.ready else { return }
            if !input.typing { reservingKeyboard = false }
            carriedKeyboard?.wrappedValue = input.typing
        }
        .onChange(of: input.typing) { _, typing in
            if input.opened && service.canInput { carriedKeyboard?.wrappedValue = typing }
        }
        // Swapped once the keyboard has settled: the inset then equals the spacer it replaces, so the grid doesn't change.
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidChangeFrameNotification)) { note in
            // The keyboard can settle on a different height after it shows; the next session reserves the final one.
            guard !reservingKeyboard, let window = activeInputWindow,
                  let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            let height = window.bounds.maxY - frame.minY
            if height > 100 { keyboardLift = height - window.safeAreaInsets.bottom }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { note in
            guard let window = activeInputWindow,
                  let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            let height = window.bounds.maxY - frame.minY
            if height > 100 { keyboardLift = height - window.safeAreaInsets.bottom }
            reservingKeyboard = false
        }
        // A hardware keyboard never reports a height, and an attach can stall; the reserved space must not outlast either.
        .task(id: input.keyboardVisible || input.drafting) {
            guard reservingKeyboard else { return }
            try? await Task.sleep(for: .seconds(input.keyboardVisible || input.drafting ? 1 : 5))
            if !Task.isCancelled { reservingKeyboard = false }
        }
        .onChange(of: service.canInput) { _, _ in keyboard.responder?.endContext() }
        .onChange(of: modifiers) { _, next in if next.control || next.alt { service.clearSelection?() } }
        .onChange(of: input.keyboardVisible || input.drafting) { _, typing in if !typing { navigation = .main; modifiers = .init() } }
    }

    private var activeInputWindow: UIWindow? {
        if let responder = keyboard.responder, responder.isFirstResponder { return responder.window }
        if let editor = compose.editor, editor.isFirstResponder { return editor.window }
        return nil
    }

    @ViewBuilder private var viewportOverlay: some View {
        let scrim = Palette.terminal
        if isArchiving {
            ArchivingOverlayView(
                identifier: session.missionID != nil ? "mission" : "chat",
                scrimColor: scrim
            )
            .transition(.opacity)
        } else if let onResume, let host = store.computer(session.id.host), let mission = session.missionID, stoppedAgent {
            StoppedChatOverlayView(
                state: .card(host.missionResumeButton(mission.local, session: session.id.local)),
                title: AppLocale.string("@\(host.mission(mission.local)?.members.first { $0.session == session.id.local }?.handle ?? session.title) stopped"),
                scrimColor: scrim,
                resume: onResume
            )
        } else if let onResume, let host = store.computer(session.id.host), let state = host.stoppedChatOverlay(session.id.local) {
            StoppedChatOverlayView(
                state: state,
                scrimColor: scrim,
                resume: onResume
            )
        } else if let host = store.computer(session.id.host), let starting = host.startingOverlay(session.id.local) {
            StartingOverlayView(overlay: starting, scrimColor: scrim)
        }
    }
    /// Holds the keyboard's height open until it rises, so the terminal attaches at its final size and the program doesn't redraw.
    private func reservedKeyboard(_ service: TerminalSession) -> CGFloat {
        guard reservingKeyboard, isVisible, !stoppedAgent, !isArchiving, canStillOpen(service),
              input.opened ? input.typing : input.opensKeyboard(carried: carriedKeyboard?.wrappedValue, defaultOpen: store.preferences.keyboardOnOpen) else { return 0 }
        return keyboardLift
    }
    private func canStillOpen(_ service: TerminalSession) -> Bool {
        !service.closed && !service.canTakeControl && service.error == nil
            && (service.state == .connected || service.state == .reconnecting || service.state == .connecting)
    }
    /// The key row is laid out, inert, during the attach, so it isn't what resizes the terminal once input arrives.
    private func attaching(_ service: TerminalSession) -> Bool {
        isVisible && !service.keepsInputPresented && !stoppedAgent && !isArchiving && canStillOpen(service)
    }

    @ViewBuilder private func terminalState(_ service: TerminalSession) -> some View {
        let name = store.host(session.id.host)?.name ?? AppLocale.string("the computer")
        if service.state == .reconnecting || service.state == .connecting {
            Label("Reconnecting to \(name). Anything typed until then is dropped.", systemImage: "arrow.trianglehead.2.clockwise")
                .uiFont(.subbody).foregroundStyle(Palette.warning).padding(12).frame(maxWidth: .infinity, alignment: .leading).background(Palette.warning.opacity(0.1))
        } else if service.state == .localNetworkDenied {
            LocalNetworkDeniedCard(name: name) {
                Task { await store.probeConnections(for: session.id.host) }
            }
            .padding(12)
        } else if !isRevoked, service.state != .connected || (service.closed && !stoppedAgent && !isArchiving) {
            VStack(alignment: .leading, spacing: 12) {
                Text(
                    service.state == .paused ? AppLocale.string("Remote access is paused on \(name)")
                    : service.state != .connected ? AppLocale.string("Can’t reach \(name)")
                    : AppLocale.string("This terminal has closed")
                ).uiFont(.headline)
                if !service.closed {
                    Text(
                        service.state == .paused ? AppLocale.string("Turn Remote access back on in \(name)’s Settings to resume.")
                        : AppLocale.string("Its agents keep running there, and this screen picks up where it is when you reconnect.")
                    ).uiFont(.subbody).foregroundStyle(Palette.secondary)
                    Button("Try again") {
                        Task {
                            let hostID = session.id.host
                            if let host = store.computer(hostID), host.state.isTerminalError, host.state != .unknownDevice {
                                guard store.openSessionsHost == hostID else { return }
                                await host.stop()
                                guard store.openSessionsHost == hostID else { return }
                                await store.probeConnections(for: hostID)
                            } else {
                                await store.probeConnections(for: hostID)
                            }
                        }
                    }.buttonStyle(PrimaryButtonStyle())
                }
            }.padding(16).background(Palette.panel, in: RoundedRectangle(cornerRadius: 18)).padding(12)
        }
    }

    private var host: HostStore? { store.computer(session.id.host) }
    private var reviewing: Bool { !service.photos.items.isEmpty }
    private var photoGeneration: UInt64? { host?.photoGeneration }
    private var answering: Bool {
        session.kind != .shell && (host?.overview?.sessions[service.id]?.status.effective == .needsYou || session.state.needsYou)
            && !stoppedAgent && !isArchiving
    }
    private var unsupported: Bool {
        guard let host else { return false }
        return (host.photoGeneration != nil || !host.lastFeatures.isEmpty) && !host.activeFeatures.canPastePhotos
    }
    private var photoEligible: Bool {
        guard let host, host.state == .connected, host.features.canPastePhotos, host.photoGeneration != nil,
              let current = host.overview?.sessions[service.id], !host.sessionStopped(service.id),
              current.kind.effective == .shell || current.status.effective != .needsYou else { return false }
        return service.canInput && !isArchiving && photoPaneVisible && isAppeared &&
            session.id.local == service.id && host.owns(service)
    }
    private func interruptPhotos() {
        sources.invalidate()
        service.photos.cancel(interrupted: true)
    }
    private func addPhotos(_ inputs: [PhotoInput]) {
        guard photoEligible, !service.photos.locked else {
            photoWarning = unsupported ? AppLocale.string("Update Runner on this computer to paste photos.") :
                AppLocale.string("Photos need control of a running terminal with no pending answer.")
            return
        }
        guard inputs.count <= service.photos.remaining else {
            photoWarning = AppLocale.string("Remove a photo first. The limit is 8.")
            return
        }
        if let editor = compose.editor, input.drafting, !reviewing {
            editor.unmarkText()
            service.draft = editor.text
            service.draftSelection = editor.selectedRange
        }
        modifiers = .init()
        keyboard.responder?.cancelDraftOrContext()
        service.photos.add(inputs)
    }
    private func deliverPhotos() {
        guard photoEligible, let generation = photoGeneration, service.photos.ready else { return }
        let count = service.photos.items.count
        Task {
            if await service.pastePhotos(generation: generation, eligible: { photoEligible && photoGeneration == generation }),
               photoPaneVisible, isAppeared, photoGeneration == generation, host?.owns(service) == true {
                pasted = PhotoDraft.pasted(count)
            }
        }
    }
    private func systemPaste() {
        guard !reviewing, !PhotoInput.pasteImage(addPhotos), let text = UIPasteboard.general.string else { return }
        pasteText(text)
    }
    private func pasteText(_ text: String) {
        guard !reviewing else { return }
        service.clearSelection?()
        if input.drafting { compose.editor?.insertText(text); return }
        keyboard.responder?.cancelDraftOrContext()
        service.paste(text, allowed: service.canInput)
    }

    private func controls(_ service: TerminalSession) -> some View {
        VStack(spacing: 0) {
            if input.drafting && !reviewing {
                TerminalComposePanel(draft: Binding(get: { service.draft }, set: { service.draft = $0 }),
                    prose: session.kind != .shell, handle: compose, autoFocus: input.draftFocused,
                    canSend: service.canInput && !answering, sources: host?.activeFeatures.canPastePhotos == true ? sources : nil,
                    photosEnabled: photoEligible, onPhotos: addPhotos, selection: service.draftSelection,
                    onSelection: { service.draftSelection = $0 },
                    onFocusChange: { if !reviewing && sources.request == nil { input.draftFocusChanged($0) } },
                    onCancel: { cancelDraft(service) }, onSend: { sendDraft(service) })
            }
            VStack(spacing: 6) {
                if answering {
                    Text("↑ ↓ choose an option, return answers.").uiFont(.badge).foregroundStyle(Palette.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10)
                }
                TerminalKeyboardChrome(shell: session.kind == .shell, customKeys: store.preferences.keyRow(shell: session.kind == .shell), input: input, keysEnabled: service.canInput, answering: answering,
                    navigation: $navigation, modifiers: $modifiers, sources: photoEligible ? sources : nil, onPhotos: addPhotos,
                    onDraft: { modifiers = .init(); input.openDraft() },
                    onLive: closeDraft,
                    onToggleKeyboard: { input.toggleKeyboard() },
                    onKey: { sendKey($0, service) }, onPaste: pasteText)
                    .disabled(reviewing && (!answering || service.photos.locked))
                    .opacity(reviewing && !answering ? 0.45 : 1)
            }.padding(.horizontal, 8).padding(.vertical, 6)
        }.disabled(stoppedAgent || isArchiving || attaching(service)).opacity(stoppedAgent || isArchiving ? 0.45 : 1).background(Palette.terminal)
    }
    private var stoppedAgent: Bool { session.kind != .shell && store.computer(session.id.host)?.sessionStopped(session.id.local) == true }
    private var isArchiving: Bool {
        guard let host = store.computer(session.id.host) else { return false }
        if let mission = session.missionID, host.archivingMissions.contains(mission.local) { return true }
        return host.archivingChats.contains(session.id.local)
    }
    private func sendKey(_ key: TerminalInputKey, _ service: TerminalSession, hardware: TerminalInputModifiers = .init()) {
        service.clearSelection?()
        // In a draft these insert at its cursor; every other key acts on the program at once.
        if input.drafting, case .text(let text) = key, ["/", "@", "|", "~"].contains(text) {
            compose.editor?.insertText(text)
            return
        }
        let combined = TerminalInputModifiers(control: modifiers.control || hardware.control, alt: modifiers.alt || hardware.alt)
        modifiers = .init()
        if case .escape = key {
            if keyboard.responder?.cancelDraftOrContext() == true { return }
        } else { keyboard.responder?.finishDraft() }
        service.sendKey(key, modifiers: combined)
    }
    private func closeDraft() {
        input.typeLive()
        keyboard.responder?.takeFocus()
    }
    private func cancelDraft(_ service: TerminalSession) {
        compose.editor?.text = ""
        service.draft = ""
        service.draftSelection = nil
        closeDraft()
    }
    private func sendDraft(_ service: TerminalSession) {
        guard service.canInput, !reviewing, !answering else { return }
        compose.editor?.unmarkText()
        let draft = compose.editor?.text ?? service.draft
        service.compose(draft, allowed: service.canInput)
        compose.editor?.text = ""
        service.draft = ""
        service.draftSelection = nil
        input.draftSent()
        compose.editor?.resignFirstResponder()
    }
    private func resetInput() { input.reset(); navigation = .main; modifiers = .init() }

}

struct TerminalControlBannerState: Equatable {
    let symbol: String
    let label: String
    let actionLabel: String

    init?(controller: Companion.Controller, locale: Locale? = nil) {
        switch controller {
        case .you:
            return nil
        case .desktop:
            symbol = "desktopcomputer"
            label = Self.localized("Desktop has control", locale: locale)
        case .browser(let name):
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                symbol = "eye"
                label = Self.localized("Read-only", locale: locale)
            } else {
                symbol = "laptopcomputer"
                label = Self.localized("\(trimmed) has control", locale: locale)
            }
        case .none, .unknown:
            symbol = "eye"
            label = Self.localized("Read-only", locale: locale)
        }
        actionLabel = Self.localized("Take control", locale: locale)
    }

    private static func localized(_ resource: LocalizedStringResource, locale: Locale?) -> String {
        if AppLocale.override != nil || AppLocale.activeLocale != nil {
            return AppLocale.string(resource)
        }
        if let locale,
           locale.identifier != Locale.current.identifier,
           locale.identifier != Locale.autoupdatingCurrent.identifier {
            var resolved = resource
            resolved.locale = locale
            return String(localized: resolved)
        }
        return AppLocale.string(resource)
    }
}

struct TerminalControlRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.uiTextSize) private var uiTextSize
    @Environment(\.locale) private var locale
    @UIScaledMetric(relativeTo: .subheadline) private var iconSize: CGFloat = 16
    let controller: Companion.Controller
    let onTakeControl: () -> Void

    private var stacksVertically: Bool {
        dynamicTypeSize.isAccessibilitySize || (uiTextSize == .extraLarge && dynamicTypeSize >= .xxxLarge)
    }

    var body: some View {
        if let state = TerminalControlBannerState(controller: controller, locale: locale) {
            Group {
                if stacksVertically {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            controllerSymbol(state.symbol)
                            Text(verbatim: state.label)
                                .uiFont(.sender, weight: .medium)
                                .foregroundStyle(Palette.text)
                                .lineLimit(2)
                                .truncationMode(.tail)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityLabel(state.label)
                                .accessibilityIdentifier("terminal.controlLabel")
                        }
                        Button(action: onTakeControl) {
                            Text(verbatim: state.actionLabel)
                                .uiFont(.subbody, weight: .semibold)
                                .foregroundStyle(Palette.accentText)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("terminal.takeControl")
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 4)
                } else {
                    HStack(spacing: 8) {
                        controllerSymbol(state.symbol)
                        Text(verbatim: state.label)
                            .uiFont(.sender, weight: .medium)
                            .foregroundStyle(Palette.text)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 8)
                            .accessibilityIdentifier("terminal.controlLabel")
                        Button(action: onTakeControl) {
                            Text(verbatim: state.actionLabel)
                                .uiFont(.subbody, weight: .semibold)
                                .foregroundStyle(Palette.accentText)
                                .lineLimit(1)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                        .accessibilityIdentifier("terminal.takeControl")
                    }
                    .padding(.leading, 16)
                    .padding(.trailing, 4)
                    .frame(minHeight: 44)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.panel, ignoresSafeAreaEdges: [])
            .overlay(alignment: .top) {
                Rectangle().fill(Palette.line).frame(height: 1)
            }
            .overlay(alignment: .bottom) {
                Rectangle().fill(Palette.line).frame(height: 1)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("terminal.controlRow")
        }
    }

    private func controllerSymbol(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .uiScaledFont(15, weight: .regular, relativeTo: .subheadline)
            .foregroundStyle(Palette.secondary)
            .frame(minWidth: iconSize)
            .accessibilityHidden(true)
    }
}

struct TerminalGrid: Equatable {
    let columns: Int
    let rows: Int
    init(columns: Int, rows: Int) { self.columns = columns; self.rows = rows }
    init(size: CGSize, cellSize: CGSize) {
        guard cellSize.width > 0, cellSize.height > 0, cellSize.width.isFinite, cellSize.height.isFinite else {
            columns = 20; rows = 8; return
        }
        columns = min(512, max(20, Int(size.width / cellSize.width)))
        rows = min(256, max(8, Int(size.height / cellSize.height)))
    }
}
