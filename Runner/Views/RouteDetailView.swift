import SwiftUI

struct RouteScanRow: View {
    @Environment(Hosts.self) private var store
    let id: HostID

    var body: some View {
        Panel(cornerRadius: 14) {
            Button { store.presentPairing(target: id) } label: {
                HStack(spacing: 10) {
                    Image(systemName: "qrcode.viewfinder")
                    Text("Scan QR or paste link").settingsFont(15, weight: .semibold)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right").uiFont(.badge).foregroundStyle(Palette.muted)
                }
                .foregroundStyle(Palette.accentText)
                .padding(.horizontal, 14)
                .frame(minHeight: 52)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("host.routes.scan")
        }
    }
}

struct RouteDetailView: View {
    @Environment(Hosts.self) private var store
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let id: HostID
    let route: RouteKind

    private enum Field { case address, port }
    @FocusState private var focus: Field?
    @State private var editing = false
    @State private var address = ""
    @State private var port = ""
    @State private var probe: Task<Void, Never>?
    @State private var probeToken: UInt64 = 0
    @State private var syncedSavedEndpoint: DirectEndpoint?
    @State private var result: DirectProbeResult?
    @State private var saveError: String?

    private var prefix: String { "host.routes.\(route.rawValue)" }
    private var saved: DirectEndpoint? {
        guard route != .relay else { return nil }
        let host = store.computer(id)
        return route == .lan ? host?.lanEndpoint : host?.tailscaleEndpoint
    }
    private var adding: Bool { route != .relay && saved == nil }
    private var title: String {
        adding ? (route == .lan ? AppLocale.string("Add local network") : AppLocale.string("Add Tailscale")) : route.title
    }
    private var validation: String? {
        if route == .relay { return nil }
        if let message = DirectEndpoint.validateAddress(DirectEndpoint.normalizedAddress(address), for: route) {
            return message
        }
        return DirectEndpoint.parsePort(port) == nil ? RoutePolicyError.invalidPort.localizedDescription : nil
    }

    var body: some View {
        Group {
            if let host = store.computer(id), host.pairing != nil, host.state != .unknownDevice,
               route != .relay || store.hasUsableRelay(for: id.rawValue) {
                ScrollView {
                    VStack(spacing: 0) {
                        header(host)
                        if route == .relay {
                            relaySettings(host)
                        } else {
                            directSettings(host)
                        }
                        if let saveError {
                            SettingsNote(text: saveError)
                                .accessibilityIdentifier("\(prefix).saveError")
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 20)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: saved, initial: true) { old, next in
                    if old == next {
                        let expectedAddress = next?.address ?? ""
                        let expectedPort = String(next?.port ?? DirectEndpoint.defaultPort)
                        if editing || address != expectedAddress || port != expectedPort {
                            resetDraft()
                        }
                        return
                    }
                    if syncedSavedEndpoint == next,
                       !editing, probe == nil, next?.address == address, next?.port == UInt16(port) {
                        syncedSavedEndpoint = nil
                        return
                    }
                    syncedSavedEndpoint = nil
                    resetDraft()
                }
                .onChange(of: store.networkGeneration) { _, _ in cancelTest() }
                .onChange(of: store.computer(id)?.pairing) { _, _ in cancelTest() }
                .onChange(of: store.computer(id).map(ObjectIdentifier.init)) { _, _ in cancelTest() }
                .onDisappear { cancelTest() }
            } else {
                ContentUnavailableView("Route unavailable", systemImage: "network.slash")
                    .onAppear { resetDraft() }
            }
        }
        .foregroundStyle(Palette.text)
        .background(Palette.background)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarAppearanceSync()
    }

    private func header(_ host: HostStore) -> some View {
        let live = store.openSessionsHost == id && host.state == .connected && host.activeRoute == route
        let symbol = route == .lan ? "wifi" : route == .tailscale ? "network" : "cloud"
        let status = HostDetailView.routeHeaderPresentation(
            store: store, id: id, route: route, hostStore: host, linkState: store.hostLinkPathState(for: id)
        )
        let rank = store.routeOrder(for: id).firstIndex(of: route) ?? 0
        return HStack(spacing: 12) {
            Image(systemName: symbol)
                .settingsFont(20, weight: .medium)
                .foregroundStyle(live || adding ? Palette.accentText : Palette.secondary)
                .frame(width: 44, height: 44)
                .background(live || adding ? Palette.accentTint : Palette.panel, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(host.computer.name).settingsFont(19, weight: .bold)
                Group {
                    if adding {
                        Text("Already paired")
                    } else if live {
                        if let latency = store.computerLatency(id) {
                            Text("Connected · \(latency.label)")
                        } else {
                            Text("Connected")
                        }
                    } else {
                        let tagText = status.tag?.text ?? AppLocale.string("Offline")
                        let rankText = switch rank {
                        case 0: AppLocale.string("\(tagText) · First in order")
                        case 1: AppLocale.string("\(tagText) · Second in order")
                        default: AppLocale.string("\(tagText) · Third in order")
                        }
                        Text(rankText)
                    }
                }
                .settingsFont(13, relativeTo: .footnote)
                .foregroundStyle(live ? Palette.accentText : Palette.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
    }

    @ViewBuilder
    private func directSettings(_ host: HostStore) -> some View {
        let name = host.computer.name
        if adding {
            SettingsSection(title: AppLocale.string("From \(name)"), detail: true)
            RouteScanRow(id: id).disabled(probe != nil)
            SettingsNote(text: AppLocale.string("On \(name), go to Settings → Remote access in Runner and choose Pair a device."))
            SettingsSection(title: AppLocale.string("Or enter an address"), detail: true)
        } else {
            HStack(alignment: .bottom) {
                SettingsSection(title: editing ? AppLocale.string("Edit address") : AppLocale.string("Saved address"), detail: true)
                Button(editing ? AppLocale.string("Cancel") : AppLocale.string("Edit")) {
                    if editing { resetDraft() }
                    else {
                        cancelTest()
                        editing = true
                        focus = .address
                    }
                }
                .settingsFont(14, weight: .semibold)
                .foregroundStyle(Palette.accentText)
                .padding(.horizontal, 10)
                .padding(.bottom, 6)
                .frame(minHeight: 44, alignment: .bottom)
                .accessibilityIdentifier("\(prefix).edit")
            }
        }

        Panel(cornerRadius: 14) {
            field(.address, title: route == .lan ? AppLocale.string("Address") : AppLocale.string("Host"),
                  placeholder: route == .lan ? AppLocale.string("Local IP or hostname") : AppLocale.string("MagicDNS name or IP"), value: $address)
            SettingsSeparator()
            field(.port, title: AppLocale.string("Port"), placeholder: String(DirectEndpoint.defaultPort), value: $port)
            SettingsSeparator()
            testButton
        }
        .onChange(of: focus) { _, field in
            if field != nil && !adding && !editing {
                cancelTest()
                editing = true
            }
        }
        feedback
        if let validation, !address.isEmpty || !adding {
            SettingsNote(text: validation).accessibilityIdentifier("\(prefix).addressError")
        } else if adding {
            SettingsNote(text: route == .lan
                ? AppLocale.string("Connect this iPhone to the same local network as \(name) before testing.")
                : AppLocale.string("Connect this iPhone to the same Tailscale network as \(name) before testing."))
        } else if editing {
            SettingsNote(text: AppLocale.string("Runner checks that the new address reaches \(name) before saving it."))
        } else {
            SettingsNote(text: route == .lan
                ? AppLocale.string("If \(name)’s address changes, edit it here or scan a new code. Your pairing stays intact.")
                : AppLocale.string("Use a MagicDNS name or Tailscale IP for \(name)."))
        }
        if !adding {
            SettingsSection(title: AppLocale.string("Update from \(name)"), detail: true)
            RouteScanRow(id: id).disabled(editing || probe != nil).opacity(editing || probe != nil ? 0.45 : 1)
            SettingsNote(text: AppLocale.string("A code or link from \(name) may update several routes. Review the changes before saving."))
        }
    }

    private func field(_ field: Field, title: String, placeholder: String, value: Binding<String>) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            Text(title).settingsFont(15)
            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
            TextField(placeholder, text: Binding(get: { value.wrappedValue }, set: {
                guard value.wrappedValue != $0 else { return }
                cancelTest()
                value.wrappedValue = $0
                if !adding { editing = true }
            }))
            .focused($focus, equals: field)
            .keyboardType(field == .port ? .numberPad : .asciiCapable)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .multilineTextAlignment(value.wrappedValue.isEmpty ? .leading : .trailing)
            .settingsFont(13, design: .monospaced, relativeTo: .footnote)
            .padding(8)
            .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : 230, minHeight: 36)
            .background(adding || editing ? Palette.background : Color.clear, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                if adding || editing {
                    RoundedRectangle(cornerRadius: 8).strokeBorder(focus == field ? Palette.accent : Palette.line)
                }
            }
            .accessibilityLabel(title)
            .accessibilityIdentifier("\(prefix).\(field == .port ? "port" : "address")")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }

    @ViewBuilder
    private func relaySettings(_ host: HostStore) -> some View {
        let accountDetail = store.account.account
            .flatMap { $0.username.isEmpty ? nil : $0.username }
            .map { AppLocale.string("@\($0) · \(host.computer.name) verified") }
            ?? AppLocale.string("\(host.computer.name) verified")
        SettingsSection(title: AppLocale.string("Connection"), detail: true)
        Panel(cornerRadius: 14) {
            Button { store.path.append(.settingsPage(.account)) } label: {
                SettingsRow(title: AppLocale.string("Runner account"), detail: accountDetail, symbol: "person")
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("host.routes.relay.account")
            SettingsSeparator()
            SettingsDetailRow(title: AppLocale.string("Encryption"), value: AppLocale.string("End-to-end"))
            SettingsSeparator()
            testButton
        }
        feedback
        SettingsNote(text: AppLocale.string("Runner can connect through relay when your direct connections are unavailable."))
    }

    private var testButton: some View {
        let save = adding || editing
        let enabled = probe == nil && validation == nil
        let label = route == .relay ? AppLocale.string("Test relay") : save ? AppLocale.string("Test & Save") : AppLocale.string("Test connection")
        return Button { test(save: save) } label: {
            HStack(spacing: 10) {
                if probe != nil { ProgressView() } else { Image(systemName: "waveform.path.ecg") }
                Text(label)
                    .settingsFont(15, weight: .semibold)
            }
            .foregroundStyle(enabled ? Palette.accentText : Palette.muted)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .padding(.horizontal, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityIdentifier("\(prefix).\(save ? "testAndSave" : "test")")
    }

    @ViewBuilder
    private var feedback: some View {
        if let result {
            let text: String = switch result {
            case .reachable(let ms): AppLocale.string("Verified · \(ms) ms")
            case .identityMismatch: AppLocale.string("The address doesn’t match this paired computer.")
            case .localNetworkDenied: ConnectionState.localNetworkDenied.message
            case .unreachable(let message), .rejected(let message), .timedOut(let message): message
            }
            Text(text).settingsFont(13, relativeTo: .footnote)
                .foregroundStyle(result == .identityMismatch ? Palette.danger : Palette.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10).padding(.top, 10)
                .accessibilityIdentifier("\(prefix).probeResult")
        }
    }

    private func cancelTest() {
        probeToken &+= 1
        probe?.cancel()
        probe = nil
        syncedSavedEndpoint = nil
        result = nil
        saveError = nil
    }

    private func resetDraft() {
        cancelTest()
        focus = nil
        editing = false
        address = saved?.address ?? ""
        port = String(saved?.port ?? DirectEndpoint.defaultPort)
    }

    private func test(save: Bool) {
        guard probe == nil, let host = store.computer(id), let pairing = host.pairing else { return }
        let rawAddress = address
        let rawPort = port
        let generation = store.networkGeneration
        let baseline = route == .relay ? nil : store.manualRouteEditBaseline(for: id, route: route)
        if route != .relay && baseline == nil { return }
        focus = nil
        result = nil
        saveError = nil
        probeToken &+= 1
        let token = probeToken
        probe = Task {
            defer { if probeToken == token { probe = nil } }
            if route == .relay {
                guard !Task.isCancelled, probeToken == token,
                      generation == store.networkGeneration,
                      host === store.computer(id), host.pairing == pairing,
                      host.state != .unknownDevice, store.hasUsableRelay(for: id.rawValue)
                else { return }
                let outcome = await store.testRelayRoute(for: id)
                guard !Task.isCancelled, probeToken == token,
                      generation == store.networkGeneration,
                      host === store.computer(id), host.pairing == pairing,
                      host.state != .unknownDevice, store.hasUsableRelay(for: id.rawValue)
                else { return }
                result = outcome
                return
            }
            guard let baseline else { return }
            if save {
                let outcome = await store.verifyAndSaveManualDirectEndpoint(
                    for: id,
                    route: route,
                    address: rawAddress,
                    port: rawPort,
                    baseline: baseline
                )
                guard !Task.isCancelled, probeToken == token else { return }
                switch outcome {
                case .saved(let endpoint, let milliseconds):
                    resetDraft()
                    if baseline.endpoint != endpoint { syncedSavedEndpoint = endpoint }
                    result = .reachable(milliseconds: milliseconds)
                case .verificationFailed(let probeResult):
                    result = probeResult
                case .invalid(let error):
                    saveError = error.localizedDescription
                case .saveFailed(let message):
                    saveError = message
                case .cancelled, .stale:
                    break
                }
                return
            }
            guard !Task.isCancelled, probeToken == token,
                  let endpoint = baseline.endpoint,
                  store.isManualRouteEditCurrent(baseline)
            else { return }
            let outcome = await store.testDirectEndpoint(endpoint, route: route, for: id)
            guard !Task.isCancelled, probeToken == token,
                  store.isManualRouteEditCurrent(baseline)
            else { return }
            store.recordDirectProbe(outcome, endpoint: endpoint, route: route, for: id, generation: baseline.generation)
            result = outcome
        }
    }
}
