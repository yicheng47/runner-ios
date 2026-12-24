import SwiftUI
import UIKit

struct PairingView: View {
    @Environment(Hosts.self) private var store
    @Environment(\.openURL) private var openURL
    @Environment(\.uiTextSize) private var uiTextSize
    private let initialPresentation: PairingPresentation
    private var presentation: PairingPresentation { store.pairingPresentation ?? initialPresentation }

    private enum Step: Equatable {
        case scanner
        case link
        case pin(HostID)
    }

    @State private var step: Step
    @State private var parsedLink: PairingLink?
    @State private var parseError: PairingLinkError?
    @State private var clipboardEmptyNotice = false
    @State private var scannerError: String?
    @State private var hasTypedInput = false
    @State private var linkFieldClearToken = 0
    @State private var linkFieldSubmitToken = 0
    @State private var confirmingOrphanForget = false
    @State private var fromExternalLink: Bool
    @State private var cameraAccess: CameraAccessState = .checking
    @State private var torchOn = false
    @State private var hasClipboardString = UIPasteboard.general.hasStrings
    @State private var pin = ""
    @State private var submittingPin = false
    @FocusState private var pinFocused: Bool

    init(presentation: PairingPresentation) {
        initialPresentation = presentation
        switch presentation.start {
        case .scanner:
            _step = State(initialValue: .scanner)
            _parsedLink = State(initialValue: nil)
            _parseError = State(initialValue: nil)
            _fromExternalLink = State(initialValue: false)
        case .link(let parsed, let error):
            _step = State(initialValue: .link)
            _parsedLink = State(initialValue: parsed)
            _parseError = State(initialValue: error)
            _fromExternalLink = State(initialValue: parsed != nil)
        case .pin(let hostID):
            _step = State(initialValue: .pin(hostID))
            _parsedLink = State(initialValue: nil)
            _parseError = State(initialValue: nil)
            _fromExternalLink = State(initialValue: false)
        }
    }

    private var isPairing: Bool {
        if case .pairing = store.pairingAttempt { return true }
        return false
    }

    private var isPinChecking: Bool {
        isPairing || submittingPin
    }

    private var isPinRecovery: Bool {
        guard case .pin = step else { return false }
        if case .failed(let failure) = store.pairingAttempt {
            return failure == .pinLocked || failure == .noPin
        }
        return false
    }

    private var scanTargetName: String? {
        guard let target = presentation.targetHost, let host = store.computer(target),
              host.pairing != nil, host.state != .unknownDevice else { return nil }
        return host.computer.name
    }

    private var revokedTargetHostID: HostID? {
        guard let target = presentation.targetHost,
              store.computer(target)?.state == .unknownDevice else { return nil }
        return target
    }

    private var routeUpdate: RouteUpdate? {
        guard let parsedLink, !isPairing else { return nil }
        return store.routeUpdate(for: parsedLink, target: presentation.targetHost)
    }

    private var navigationTitle: String {
        switch step {
        case .scanner:
            if scanTargetName != nil { return AppLocale.string("Update routes") }
            if let target = revokedTargetHostID { return AppLocale.string("Pair with \(pinHostName(for: target)) again") }
            return AppLocale.string("Pair a computer")
        case .link:
            if routeUpdate != nil { return AppLocale.string("Update routes") }
            if let target = revokedTargetHostID { return AppLocale.string("Pair with \(pinHostName(for: target)) again") }
            return AppLocale.string("Pairing link")
        case .pin(let hostID):
            if isPinRecovery { return AppLocale.string("Pair with \(pinHostName(for: hostID))") }
            if store.computer(hostID)?.state == .unknownDevice { return AppLocale.string("Pair with \(pinHostName(for: hostID)) again") }
            return AppLocale.string("Pair with PIN")
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                switch step {
                case .scanner: scannerScreen
                case .link: linkScreen
                case .pin(let hostID): pinScreen(for: hostID)
                }
            }
            .foregroundStyle(Palette.text)
            .background(Palette.background)
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarAppearanceSync()
            .toolbar { toolbarContent }
        }
        .tint(Palette.accent)
        .task(id: step) {
            if step == .scanner {
                cameraAccess = await CameraAccess.requestIfNeeded()
            } else if case .pin = step, !isPinRecovery {
                pinFocused = true
            }
        }
        .onAppear {
            hasClipboardString = UIPasteboard.general.hasStrings
        }
        .onDisappear {
            linkFieldClearToken += 1
            hasTypedInput = false
            confirmingOrphanForget = false
        }
        .confirmationDialog(
            AppLocale.string("Forget saved key for \(parsedLink?.displayName ?? AppLocale.string("this computer"))?"),
            isPresented: $confirmingOrphanForget,
            titleVisibility: .visible
        ) {
            Button("Forget & pair", role: .destructive) {
                guard let link = parsedLink else { return }
                Task { await store.forgetOrphanedSavedKeyAndPair(link: link, target: presentation.targetHost) }
            }
            .accessibilityIdentifier("pairing.confirmForgetOrphanKey")
        } message: {
            Text(AppLocale.string("This removes the old saved key for \(parsedLink?.displayName ?? AppLocale.string("this computer")) on this iPhone and pairs using this link."))
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            hasClipboardString = UIPasteboard.general.hasStrings
            if step == .scanner {
                Task { cameraAccess = await CameraAccess.requestIfNeeded() }
            }
        }
        .onChange(of: presentation.revision) { _, _ in
            applyPresentation(presentation.start)
        }
        .onChange(of: step) { _, next in
            if next != .scanner { torchOn = false }
            if case .pin = next {
                if !isPinRecovery { pinFocused = true }
            } else {
                pinFocused = false
                pin = ""
                submittingPin = false
            }
        }
        .onChange(of: store.pairingAttempt) { _, attempt in
            guard case .pin = step else { return }
            switch attempt {
            case .idle:
                submittingPin = false
            case .pairing:
                break
            case .failed(let failure):
                submittingPin = false
                pin = ""
                pinFocused = (failure == .wrongPin)
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        switch step {
        case .scanner:
            ToolbarItem(placement: .topBarLeading) {
                Button("Cancel") { store.dismissPairing() }
                    .uiFont(.body)
                    .uiTextCappedAtLarge()
                    .accessibilityIdentifier("pairing.cancel")
            }
            if case .available(let hasTorch) = cameraAccess, hasTorch {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        torchOn.toggle()
                    } label: {
                        Image(systemName: torchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                            .uiScaledFont(16, weight: .medium)
                            .foregroundStyle(torchOn ? Palette.accent : Palette.text)
                    }
                    .accessibilityLabel(torchOn ? AppLocale.string("Turn off flashlight") : AppLocale.string("Turn on flashlight"))
                    .accessibilityIdentifier("pairing.torch")
                }
            }
        case .link:
            if fromExternalLink && routeUpdate == nil {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { store.dismissPairing() }
                        .uiFont(.body)
                        .uiTextCappedAtLarge()
                        .accessibilityIdentifier("pairing.cancel")
                }
            } else {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        returnToScanner()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .uiScaledFont(14, weight: .semibold, relativeTo: .subheadline)
                            Text("Scan")
                                .uiFont(.body)
                        }
                    }
                    .uiTextCappedAtLarge()
                    .disabled(isPairing)
                    .accessibilityIdentifier("pairing.backToScan")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Cancel") { store.dismissPairing() }
                        .uiFont(.body)
                        .uiTextCappedAtLarge()
                        .accessibilityIdentifier("pairing.cancel")
                }
            }
        case .pin:
            if !isPinRecovery {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { store.dismissPairing() }
                        .uiFont(.body)
                        .uiTextCappedAtLarge()
                        .accessibilityIdentifier("pairing.cancel")
                }
            }
        }
    }

    // MARK: - Relay PIN (Board 4: p9Jxv, Ptbwa, K4cQ5)

    private func pinScreen(for hostID: HostID) -> some View {
        let name = pinHostName(for: hostID)
        let failure: PairingFailure? = if case .failed(let value) = store.pairingAttempt { value } else { nil }
        return ScrollView {
            VStack(spacing: 14) {
                if failure == .pinLocked || failure == .noPin {
                    pinRecoveryContent(locked: failure == .pinLocked, name: name)
                } else {
                    pinEntryContent(hostID: hostID, name: name, failure: failure)
                }
            }
            .foregroundStyle(Palette.text)
            .padding(.horizontal, 24)
            .padding(.top, isPinRecovery ? 22 : 16)
            .padding(.bottom, 28)
        }
    }

    @ViewBuilder
    private func pinEntryContent(hostID: HostID, name: String, failure: PairingFailure?) -> some View {
        let isWrongPin = failure == .wrongPin && !isPinChecking
        let isRevoked = store.computer(hostID)?.state == .unknownDevice
        Image(systemName: pinHostSymbol(for: hostID))
            .uiScaledFont(26, relativeTo: .title2)
            .foregroundStyle(Palette.text)
            .frame(width: 56, height: 56)
            .background(Palette.activeTheme.isLight ? Palette.panel : Palette.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .accessibilityHidden(true)

        VStack(spacing: 4) {
            Text(name)
                .uiFont(.title2, weight: .bold)
                .accessibilityIdentifier("pairing.pinHostName")
            Text(pinHostStatus(for: hostID, isRevoked: isRevoked))
                .uiFont(.badge)
                .foregroundStyle(Palette.secondary)
        }
        .multilineTextAlignment(.center)

        Text(isRevoked
            ? AppLocale.string("Enter the six-digit PIN set on \(name) to restore access. Saved routes stay intact.")
            : AppLocale.string("Enter the six-digit PIN set on \(name). Once paired, this iPhone can open terminals and run agents there."))
            .uiFont(.subbody)
            .foregroundStyle(Palette.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)

        ZStack {
            HStack(spacing: 8) {
                ForEach(0..<6, id: \.self) { index in
                    Text(verbatim: index < pin.count ? "•" : " ")
                        .uiFont(.title2, weight: .semibold, design: .monospaced)
                        .frame(maxWidth: .infinity, minHeight: 56)
                        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(pinBoxBorderColor(index: index, isWrongPin: isWrongPin), lineWidth: 1.5)
                        )
                }
            }
            .frame(maxWidth: 316)
            .allowsHitTesting(false)

            SecureField("PIN", text: $pin)
                .keyboardType(.numberPad)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .tint(.clear)
                .focused($pinFocused)
                .allowsHitTesting(!isPinChecking)
                .opacity(0.025)
                .frame(maxWidth: 316, minHeight: 56)
                .accessibilityLabel("Six-digit PIN")
                .accessibilityIdentifier("pairing.pin")
                .onChange(of: pin) { _, value in
                    handlePinChange(value, for: hostID)
                }
        }
        .padding(.top, 6)
        .contentShape(Rectangle())
        .onTapGesture {
            if !isPinChecking { pinFocused = true }
        }

        if isPinChecking {
            HStack(spacing: 8) {
                ProgressView()
                Text("Checking PIN with \(name)…")
            }
            .uiFont(.subbody)
            .foregroundStyle(Palette.secondary)
            .accessibilityIdentifier("pairing.pinChecking")
        } else if isWrongPin {
            Text("Incorrect PIN. \(name) locks PIN entry after five wrong attempts.")
                .uiFont(.badge)
                .foregroundStyle(Palette.danger)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("pairing.pinError")
        } else if let failure {
            Text(failure.pinMessage(for: name))
                .uiFont(.badge)
                .foregroundStyle(isDangerPinFailure(failure) ? Palette.danger : (Palette.activeTheme.isLight ? Palette.warningInk : Palette.warning))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("pairing.pinError")
        } else {
            VStack(spacing: 4) {
                Text(isRevoked ? AppLocale.string("Verify \(name)’s fingerprint") : AppLocale.string("\(name)’s fingerprint"))
                    .uiFont(.badge)
                    .foregroundStyle(Palette.secondary)
                Text(hostID.rawValue)
                    .uiFont(.meta, design: .monospaced)
                    .foregroundStyle(Palette.secondary)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("pairing.fingerprint")
            }
            .multilineTextAlignment(.center)
        }

        alternateLinkPairingButton(disabled: isPinChecking)
    }

    @ViewBuilder
    private func pinRecoveryContent(locked: Bool, name: String) -> some View {
        Image(systemName: locked ? "lock" : "key")
            .uiScaledFont(26, relativeTo: .title2)
            .foregroundStyle(locked ? Palette.warning : Palette.text)
            .frame(width: 56, height: 56)
            .background(
                locked ? Palette.warnTint : (Palette.activeTheme.isLight ? Palette.panel : Palette.raised),
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
            .accessibilityHidden(true)

        Text(locked ? AppLocale.string("PIN entry is locked") : AppLocale.string("\(name) has no PIN yet"))
            .uiFont(.title3, weight: .bold)
            .multilineTextAlignment(.center)
            .accessibilityIdentifier(locked ? "pairing.pinLocked" : "pairing.noPin")

        Text(locked
            ? AppLocale.string("After five wrong attempts, unlock PIN entry on \(name) in Settings → Remote access → Runner relay.")
            : AppLocale.string("On \(name), open Settings → Remote access → Runner relay and choose Set PIN. You can also pair with a QR code or link."))
            .uiFont(.subbody)
            .foregroundStyle(Palette.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)

        alternateLinkPairingButton(disabled: false)

        Button {
            store.dismissPairing()
        } label: {
            Text("Close")
                .uiFont(.body, weight: .semibold)
                .foregroundStyle(Palette.text)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(
                    Palette.activeTheme.isLight ? Palette.panel : Palette.raised,
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Palette.activeTheme.isLight ? Palette.lineStrong : .clear, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("pairing.close")
    }

    private func alternateLinkPairingButton(disabled: Bool) -> some View {
        Button {
            switchFromPinToLinkPairing()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "qrcode.viewfinder")
                    .uiScaledFont(16, weight: .medium)
                Text("Scan QR code or paste link")
                    .uiFont(.subbody, weight: .medium)
            }
            .foregroundStyle(Palette.accent)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityIdentifier("pairing.useLink")
    }

    private func pinBoxBorderColor(index: Int, isWrongPin: Bool) -> Color {
        if isWrongPin { return Palette.danger }
        if pinFocused && !isPinChecking && index == pin.count { return Palette.accent }
        return Palette.lineStrong
    }

    private func handlePinChange(_ value: String, for hostID: HostID) {
        guard !isPinChecking else { return }
        let digits = String(value.filter { $0.isASCII && $0.isNumber }.prefix(6))
        if digits != value {
            pin = digits
            return
        }
        if !digits.isEmpty, case .failed = store.pairingAttempt {
            store.clearPairingAttempt()
        }
        if digits.count == 6 {
            submitPin(digits, for: hostID)
        }
    }

    private func submitPin(_ digits: String, for hostID: HostID) {
        guard !isPinChecking else { return }
        submittingPin = true
        pinFocused = false
        Task {
            await store.pair(pin: digits, for: hostID)
            if case .pairing = store.pairingAttempt {
                return
            }
            submittingPin = false
            if case .failed(let failure) = store.pairingAttempt {
                pin = ""
                pinFocused = (failure == .wrongPin)
            }
        }
    }

    private func switchFromPinToLinkPairing() {
        pin = ""
        submittingPin = false
        pinFocused = false
        returnToScanner()
    }

    private func switchToPinPairing(for hostID: HostID) {
        store.clearPairingAttempt()
        scannerError = nil
        parseError = nil
        clipboardEmptyNotice = false
        parsedLink = nil
        linkFieldClearToken += 1
        hasTypedInput = false
        confirmingOrphanForget = false
        fromExternalLink = false
        pin = ""
        submittingPin = false
        step = .pin(hostID)
    }

    @ViewBuilder
    private var alternatePinPairingButton: some View {
        if let target = revokedTargetHostID, store.revokedPinEligibility(for: target) == .available {
            Button {
                switchToPinPairing(for: target)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "key")
                        .uiScaledFont(15, weight: .medium)
                    Text("Or pair with relay PIN")
                        .uiFont(.subbody, weight: .semibold)
                }
                .foregroundStyle(Palette.accentText)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isPairing)
            .accessibilityIdentifier("pairing.usePin")
        }
    }

    private func pinHostName(for hostID: HostID) -> String {
        store.computer(hostID)?.computer.name
            ?? store.localDirectory.computers[hostID.rawValue]?.name
            ?? AppLocale.string("Computer")
    }

    private func pinHostSymbol(for hostID: HostID) -> String {
        store.host(hostID)?.symbol ?? "desktopcomputer"
    }

    private func pinHostStatus(for hostID: HostID, isRevoked: Bool = false) -> String {
        guard let computer = store.computer(hostID)?.computer else {
            return isRevoked ? AppLocale.string("Re-pairing via relay") : AppLocale.string("Runner relay")
        }
        if isRevoked {
            return computer.online
                ? AppLocale.string("Re-pairing via relay · Online")
                : Hosts.offline(seen: computer.lastSeenAt, now: Date())
        }
        return computer.online
            ? AppLocale.string("Online · Runner relay")
            : Hosts.offline(seen: computer.lastSeenAt, now: Date())
    }

    private func isDangerPinFailure(_ failure: PairingFailure) -> Bool {
        switch failure {
        case .keyMismatch, .saveFailed: true
        default: false
        }
    }

    // MARK: - Scanner (OTFhy)

    private var scannerScreen: some View {
        ScrollView {
            VStack(spacing: 14) {
                viewfinderCard

                if let scannerError {
                    Text(scannerError)
                        .uiFont(.badge)
                        .foregroundStyle(Palette.danger)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                        .accessibilityIdentifier("pairing.scannerError")
                }

                guideCard

                if hasClipboardString {
                    clipboardBanner
                }

                Button {
                    openManualLinkEntry()
                } label: {
                    Text(scanTargetName == nil ? AppLocale.string("Paste pairing link instead") : AppLocale.string("Enter link manually"))
                        .uiFont(.subbody, weight: .semibold)
                        .foregroundStyle(Palette.text)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(Palette.activeTheme.isLight ? Palette.panel : Palette.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Palette.line, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("pairing.openLinkEntry")

                alternatePinPairingButton
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
    }

    private var viewfinderCard: some View {
        ZStack {
            switch cameraAccess {
            case .available:
                QRCodeScannerView(
                    isActive: step == .scanner,
                    torchOn: torchOn,
                    onCode: handleScannedCode,
                    onUnavailable: { cameraAccess = .unavailable }
                )
                .accessibilityLabel("QR code camera viewfinder")

                scannerOverlay

            case .checking:
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Starting camera…")
                        .uiFont(.subbody)
                        .foregroundStyle(Palette.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.panel)

            case .unavailable:
                VStack(spacing: 10) {
                    Image(systemName: "qrcode.viewfinder")
                        .uiScaledFont(34, weight: .medium, relativeTo: .title)
                        .foregroundStyle(Palette.secondary)
                        .accessibilityHidden(true)
                    Text("Camera unavailable")
                        .uiFont(.body, weight: .semibold)
                        .foregroundStyle(Palette.text)
                    Text(scanTargetName.map { AppLocale.string("Paste a pairing link from \($0) to update routes.") } ?? AppLocale.string("This device doesn’t have a camera available for scanning. Paste a pairing link instead."))
                        .uiFont(.badge)
                        .foregroundStyle(Palette.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.panel)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("pairing.cameraUnavailable")

            case .denied:
                VStack(spacing: 12) {
                    Image(systemName: "camera.fill")
                        .uiScaledFont(30, weight: .medium, relativeTo: .title2)
                        .foregroundStyle(Palette.warning)
                        .accessibilityHidden(true)
                    Text("Camera access is off")
                        .uiFont(.body, weight: .semibold)
                        .foregroundStyle(Palette.text)
                    Text("Allow camera access in Settings to scan QR codes, or paste a pairing link below.")
                        .uiFont(.badge)
                        .foregroundStyle(Palette.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            openURL(url)
                        }
                    }
                    .uiFont(.subbody, weight: .semibold)
                    .foregroundStyle(Palette.activeTheme.isLight ? Palette.text : Palette.accent)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Palette.accentTint, in: Capsule())
                    .buttonStyle(.plain)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.panel)
                .accessibilityIdentifier("pairing.cameraDenied")
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 292)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Palette.lineStrong, lineWidth: 1)
        )
    }

    private var scannerOverlay: some View {
        VStack {
            Text(scanTargetName.map { AppLocale.string("Point at \($0)’s QR code") } ?? AppLocale.string("Point at the QR code on your computer"))
                .uiFont(.badge, weight: .medium)
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.black.opacity(0.62), in: Capsule())
                .padding(.top, 14)

            Spacer()

            ViewfinderBrackets()
                .frame(width: 176, height: 176)
                .allowsHitTesting(false)

            Spacer()

            Text(scanTargetName.map { AppLocale.string("Use the code from your paired \($0).") } ?? AppLocale.string("Window stays open for 5 minutes · encrypted"))
                .uiFont(.badge)
                .foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.black.opacity(0.55), in: Capsule())
                .padding(.bottom, 12)
        }
        .allowsHitTesting(false)
    }

    private var guideCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("WHERE TO FIND THE QR CODE")
                .uiFont(.badge, weight: .semibold)
                .foregroundStyle(Palette.muted)
                .padding(.leading, 4)

            Panel(cornerRadius: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Open Settings → Remote access → Pair a device.")
                        .uiFont(.subbody)
                        .foregroundStyle(Palette.text)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                        Text("Over SSH")
                            .uiFont(.badge)
                            .foregroundStyle(Palette.secondary)
                        Text(verbatim: "runner remote pair")
                            .uiFont(.meta, design: .monospaced)
                            .foregroundStyle(Palette.text)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Palette.raised, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(14)
            }
        }
    }

    private func pasteButton(fromScanner: Bool) -> some View {
        PasteButton(payloadType: String.self) { values in
            guard let value = values.first else { return }
            acceptManualInput(value, fromScanner: fromScanner)
        }
        .labelStyle(.titleOnly)
        .buttonBorderShape(.capsule)
        .tint(Palette.pasteButtonTint)
        .foregroundStyle(.white)
        .disabled(isPairing)
        .accessibilityIdentifier(fromScanner ? "pairing.clipboardPaste" : "pairing.pasteButton")
    }

    private var clipboardBanner: some View {
        Panel(cornerRadius: 14) {
            HStack(spacing: 12) {
                Image(systemName: "doc.on.clipboard")
                    .uiScaledFont(16, weight: .medium)
                    .foregroundStyle(Palette.accent)
                    .frame(width: 34, height: 34)
                    .background(Palette.accentTint, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Paste from clipboard")
                        .uiFont(.subbody, weight: .semibold)
                        .foregroundStyle(Palette.text)
                    Text(scanTargetName == nil ? AppLocale.string("Review the pairing link before connecting.") : AppLocale.string("Review route changes before saving."))
                        .uiFont(.badge)
                        .foregroundStyle(Palette.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                pasteButton(fromScanner: true)
            }
            .padding(12)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Palette.accent.opacity(0.28), lineWidth: 1)
        )
    }

    // MARK: - Link & Confirm (kB7Hy + eyx0k)

    private var linkScreen: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let link = parsedLink {
                        let update = routeUpdate
                        destinationCard(link, update: update)
                        if let update {
                            RouteUpdateReview(link: link, update: update, pasteAnother: openManualLinkEntry)
                        } else {
                            confirmOrFailureSection(link)
                        }
                    } else {
                        linkInputSection
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 24)
                .frame(minHeight: geometry.size.height, alignment: .top)
            }
        }
    }

    private var linkInputSection: some View {
        let baseSize = UITextRole.meta.pointSize(for: uiTextSize)
        let fieldFont = UIFontMetrics(forTextStyle: .footnote).scaledFont(
            for: UIFont.monospacedSystemFont(ofSize: baseSize, weight: .regular)
        )
        return VStack(alignment: .leading, spacing: 10) {
            Text("Paste the single-use pairing link from Pair a device or runner remote pair. The link stays hidden while you enter it.")
                .uiFont(.subbody)
                .foregroundStyle(Palette.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Text("PAIRING LINK")
                    .uiFont(.badge, weight: .semibold)
                    .foregroundStyle(Palette.muted)
                Spacer()
                pasteButton(fromScanner: false)
            }
            .padding(.horizontal, 4)

            Panel(cornerRadius: 14) {
                HStack(alignment: .center, spacing: 8) {
                    NonEchoingPairingLinkField(
                        placeholder: AppLocale.string("Paste runner://pair link…"),
                        isDisabled: isPairing,
                        textColor: UIColor(Palette.text),
                        placeholderColor: UIColor(Palette.muted),
                        tintColor: UIColor(Palette.accent),
                        font: fieldFont,
                        clearToken: linkFieldClearToken,
                        submitToken: linkFieldSubmitToken,
                        hasInput: $hasTypedInput,
                        onTypingChanged: {
                            clipboardEmptyNotice = false
                            if parseError != nil { parseError = nil }
                        },
                        onSubmit: { value in
                            acceptManualInput(value)
                        }
                    )
                    .frame(minHeight: 28)

                    if hasTypedInput && !isPairing {
                        Button("Review") {
                            linkFieldSubmitToken += 1
                        }
                        .uiFont(.badge, weight: .semibold)
                        .foregroundStyle(Palette.accent)
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("pairing.reviewLink")

                        Button {
                            linkFieldClearToken += 1
                            hasTypedInput = false
                            parsedLink = nil
                            parseError = nil
                            clipboardEmptyNotice = false
                            store.clearPairingAttempt()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(Palette.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear link")
                    }
                }
                .padding(14)
            }
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(parseError != nil ? Palette.danger.opacity(0.6) : Palette.line, lineWidth: 1)
            )

            if let parseError {
                Text(parseError.message)
                    .uiFont(.badge)
                    .foregroundStyle(Palette.danger)
                    .padding(.horizontal, 4)
                    .accessibilityIdentifier("pairing.parseError")
            } else if clipboardEmptyNotice {
                Text("Clipboard doesn’t have a pairing link.")
                    .uiFont(.badge)
                    .foregroundStyle(Palette.secondary)
                    .padding(.horizontal, 4)
                    .accessibilityIdentifier("pairing.clipboardEmpty")
            }

            alternatePinPairingButton
                .padding(.top, 4)
        }
    }

    private func destinationCard(_ link: PairingLink, update: RouteUpdate?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(update == nil ? AppLocale.string("DESTINATION") : AppLocale.string("COMPUTER"))
                .uiFont(.badge, weight: .semibold)
                .foregroundStyle(Palette.muted)
                .padding(.leading, 4)

            Panel(cornerRadius: 14) {
                HStack(spacing: 12) {
                    Image(systemName: symbol(for: link))
                        .uiScaledFont(20, weight: .medium, relativeTo: .title3)
                        .foregroundStyle(Palette.text)
                        .frame(width: 40, height: 40)
                        .background(Palette.raised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(update?.name ?? link.displayName)
                                .uiFont(.body, weight: .bold)
                                .foregroundStyle(Palette.text)
                                .accessibilityIdentifier("pairing.hostName")
                            if let badge = update == nil ? primaryDirectBadge(for: link) : AppLocale.string("Already paired") {
                                Text(badge)
                                    .uiFont(.badge, weight: .semibold)
                                    .foregroundStyle(Palette.activeTheme.isLight ? Palette.text : Palette.accent)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Palette.accentTint, in: Capsule())
                            }
                        }
                        Text(update == nil ? pairingRouteLabel(for: link) : AppLocale.string("This link matches your paired computer."))
                            .uiFont(.badge)
                            .foregroundStyle(Palette.secondary)
                            .accessibilityIdentifier("pairing.route")
                    }
                    Spacer(minLength: 0)
                }
                .padding(14)

                SettingsSeparator()

                HStack(alignment: .top, spacing: 12) {
                    Text("Fingerprint")
                        .uiFont(.subbody)
                        .foregroundStyle(Palette.secondary)
                    Spacer(minLength: 8)
                    Text(link.fingerprint)
                        .uiFont(.meta, design: .monospaced)
                        .foregroundStyle(Palette.text)
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("pairing.fingerprint")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                if update == nil {
                    SettingsSeparator()

                    HStack(spacing: 12) {
                        Text("Link validity")
                            .uiFont(.subbody)
                            .foregroundStyle(Palette.secondary)
                        Spacer(minLength: 8)
                        Text("Single-use · 5 min window")
                            .uiFont(.badge)
                            .foregroundStyle(Palette.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                }
            }

            if update == nil {
                Text("This link works once and expires 5 minutes after it was made. Confirm the fingerprint matches \(link.displayName).")
                    .uiFont(.badge)
                    .foregroundStyle(Palette.muted)
                    .padding(.horizontal, 4)
            }
        }
    }

    @ViewBuilder
    private func confirmOrFailureSection(_ link: PairingLink) -> some View {
        if let failure = effectiveFailure(for: link) {
            pairingFailureCard(failure, link: link)
        } else {
            VStack(spacing: 10) {
                Button {
                    Task { await store.pair(link: link, target: presentation.targetHost) }
                } label: {
                    if isPairing {
                        HStack(spacing: 10) {
                            ProgressView()
                                .tint(Palette.accentInk)
                            Text("Pairing with \(link.displayName)…")
                        }
                    } else {
                        Text("Connect & pair")
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(isPairing)
                .accessibilityIdentifier("pairing.confirm")

                Text(pairingEncryptionCaption(for: link))
                    .uiFont(.badge)
                    .foregroundStyle(Palette.muted)
                    .frame(maxWidth: .infinity, alignment: .center)

                if !isPairing {
                    Button("Paste a different link") {
                        openManualLinkEntry()
                    }
                    .uiFont(.subbody, weight: .medium)
                    .foregroundStyle(Palette.secondary)
                    .padding(.top, 4)
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("pairing.replaceLink")
                }
            }
        }
    }

    private func effectiveFailure(for link: PairingLink) -> PairingFailure? {
        if case .failed(let failure) = store.pairingAttempt {
            return failure
        }
        return store.pairingValidationFailure(for: link, target: presentation.targetHost)
    }

    @ViewBuilder
    private func pairingFailureCard(_ failure: PairingFailure, link: PairingLink) -> some View {
        let name = link.displayName
        switch failure {
        case .notSignedIn:
            PairingStatusCard(
                tag: AppLocale.string("SIGN IN REQUIRED"),
                tone: .accent,
                headline: AppLocale.string("Sign in to pair over Runner relay"),
                bodyText: AppLocale.string("This pairing link connects through Runner relay. Sign in to the same Runner account used on \(name) to continue."),
                primaryTitle: AppLocale.string("Sign in"),
                primaryIdentifier: "pairing.signIn",
                secondaryTitle: nil,
                primaryAction: { store.signInForPairing(link) }
            )
        case .targetMismatch(let expectedName):
            let other = store.routeUpdate(for: link)
            let otherName = other?.name ?? name
            let differentFingerprint = presentation.targetHost?.rawValue != link.fingerprint
            PairingStatusCard(
                tag: AppLocale.string("DIFFERENT COMPUTER"),
                tone: .warning,
                headline: differentFingerprint ? AppLocale.string("This QR code belongs to \(otherName)") : AppLocale.string("The relay ID doesn’t match"),
                bodyText: differentFingerprint
                    ? AppLocale.string("You opened scan from \(expectedName), but this link is for \(otherName).")
                    : AppLocale.string("Scan a current QR code from \(expectedName)."),
                primaryTitle: differentFingerprint
                    ? (other == nil ? AppLocale.string("Pair \(otherName) instead") : AppLocale.string("Update \(otherName) instead"))
                    : AppLocale.string("Scan a new QR code"),
                primaryIdentifier: differentFingerprint ? "pairing.switchComputer" : "pairing.scanNew",
                secondaryTitle: differentFingerprint ? AppLocale.string("Scan again") : AppLocale.string("Paste another link"),
                primaryAction: {
                    if differentFingerprint { store.switchPairingComputer(to: link) }
                    else { returnToScanner() }
                },
                secondaryAction: differentFingerprint ? returnToScanner : openManualLinkEntry
            )
        case .alreadyPaired:
            PairingStatusCard(
                tag: AppLocale.string("SAVED KEY FOUND"),
                tone: .accent,
                headline: AppLocale.string("Checking saved routes for \(name)"),
                bodyText: AppLocale.string("Wait for Computers to finish loading, then review this link again."),
                primaryTitle: AppLocale.string("Done"),
                primaryIdentifier: "pairing.alreadyPairedDone",
                secondaryTitle: AppLocale.string("Paste another link"),
                primaryAction: { store.dismissPairing() },
                secondaryAction: openManualLinkEntry
            )
        case .orphanedSavedKey:
            PairingStatusCard(
                tag: AppLocale.string("SAVED KEY FOUND"),
                tone: .warning,
                headline: AppLocale.string("Saved key for \(name) isn’t in Computers"),
                bodyText: AppLocale.string("This iPhone still has an older pairing key for \(name), so it can’t be forgotten from Settings → Computers. Forget the saved key to pair fresh."),
                primaryTitle: AppLocale.string("Forget saved key & pair"),
                primaryIdentifier: "pairing.forgetOrphanKey",
                secondaryTitle: AppLocale.string("Paste another link"),
                primaryAction: { confirmingOrphanForget = true },
                secondaryAction: openManualLinkEntry
            )
        case .expired, .noPin, .pinLocked:
            PairingStatusCard(
                tag: AppLocale.string("PAIRING WINDOW EXPIRED"),
                tone: .warning,
                headline: AppLocale.string("This pairing link expired"),
                bodyText: AppLocale.string("Pairing links stay active for 5 minutes and work once. Click Pair a device on \(name) (or run runner remote pair) to generate a fresh one."),
                primaryTitle: AppLocale.string("Scan a new QR code"),
                primaryIdentifier: "pairing.scanNew",
                secondaryTitle: AppLocale.string("Paste another link"),
                primaryAction: returnToScanner,
                secondaryAction: openManualLinkEntry
            )
        case .replaced, .wrongPin:
            PairingStatusCard(
                tag: AppLocale.string("PAIRING LINK REPLACED"),
                tone: .warning,
                headline: AppLocale.string("This pairing link was replaced or isn’t valid"),
                bodyText: AppLocale.string("A newer link was generated on \(name), or this link is no longer valid. Open Pair a device on \(name) to get the latest link."),
                primaryTitle: AppLocale.string("Scan a new QR code"),
                primaryIdentifier: "pairing.scanNew",
                secondaryTitle: AppLocale.string("Paste another link"),
                primaryAction: returnToScanner,
                secondaryAction: openManualLinkEntry
            )
        case .keyMismatch:
            PairingStatusCard(
                tag: AppLocale.string("FINGERPRINT MISMATCH"),
                tone: .danger,
                headline: AppLocale.string("Host identity did not match"),
                bodyText: AppLocale.string("\(name) presented a different key than the fingerprint in this link, so pairing stopped before finishing. Verify the fingerprint on \(name) and create a fresh link."),
                primaryTitle: AppLocale.string("Scan a new QR code"),
                primaryIdentifier: "pairing.scanNew",
                secondaryTitle: AppLocale.string("Paste another link"),
                primaryAction: returnToScanner,
                secondaryAction: openManualLinkEntry
            )
        case .noRelayRoute:
            PairingStatusCard(
                tag: AppLocale.string("NO SUPPORTED ROUTE"),
                tone: .warning,
                headline: AppLocale.string("No supported route in this link"),
                bodyText: AppLocale.string("Turn on Local network, Tailscale, or sign in to Runner on \(name) so the pairing link includes a reachable route, then generate a fresh link."),
                primaryTitle: AppLocale.string("Scan a new QR code"),
                primaryIdentifier: "pairing.scanNew",
                secondaryTitle: AppLocale.string("Paste another link"),
                primaryAction: returnToScanner,
                secondaryAction: openManualLinkEntry
            )
        case .localNetworkDenied:
            PairingStatusCard(
                tag: AppLocale.string("LOCAL NETWORK OFF"),
                tone: .warning,
                headline: AppLocale.string("Local network access is off"),
                bodyText: AppLocale.string("Allow Local Network for Runner in iOS Settings to pair directly with \(name) over Wi-Fi."),
                primaryTitle: AppLocale.string("Open Settings"),
                primaryIdentifier: "pairing.openSettings",
                secondaryTitle: AppLocale.string("Try again"),
                primaryAction: {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                },
                secondaryAction: { Task { await store.pair(link: link, target: presentation.targetHost) } }
            )
        case .wrongOrigin(let origin):
            PairingStatusCard(
                tag: AppLocale.string("DIFFERENT RUNNER HUB"),
                tone: .warning,
                headline: AppLocale.string("This link is for another Runner Hub"),
                bodyText: AppLocale.string("This link points to \(origin), which doesn’t match this app’s Runner Hub."),
                primaryTitle: AppLocale.string("Scan a new QR code"),
                primaryIdentifier: "pairing.scanNew",
                secondaryTitle: AppLocale.string("Paste another link"),
                primaryAction: returnToScanner,
                secondaryAction: openManualLinkEntry
            )
        case .wrongAccount:
            PairingStatusCard(
                tag: AppLocale.string("COMPUTER NOT FOUND"),
                tone: .warning,
                headline: AppLocale.string("Can’t find \(name) in this account"),
                bodyText: AppLocale.string("Sign in to the Runner account used on \(name), then try pairing again."),
                primaryTitle: AppLocale.string("Sign in"),
                primaryIdentifier: "pairing.signInWrongAccount",
                secondaryTitle: AppLocale.string("Try again"),
                primaryAction: { store.signInForPairing(link) },
                secondaryAction: { Task { await store.pair(link: link, target: presentation.targetHost) } }
            )
        case .offline:
            PairingStatusCard(
                tag: AppLocale.string("COMPUTER OFFLINE"),
                tone: .warning,
                headline: AppLocale.string("\(name) is offline"),
                bodyText: AppLocale.string("Make sure Runner is open and online on \(name), then try again."),
                primaryTitle: AppLocale.string("Try again"),
                primaryIdentifier: "pairing.retry",
                secondaryTitle: AppLocale.string("Paste another link"),
                primaryAction: { Task { await store.pair(link: link, target: presentation.targetHost) } },
                secondaryAction: openManualLinkEntry
            )
        case .saveFailed(let rollbackFailed):
            PairingStatusCard(
                tag: AppLocale.string("SAVE FAILED"),
                tone: .danger,
                headline: AppLocale.string("Couldn’t save pairing keys"),
                bodyText: rollbackFailed
                    ? AppLocale.string("This iPhone couldn’t finish saving or revert the pairing keys. Check Settings → Computers to forget \(name) if it appears, then generate a fresh link and try again.")
                    : AppLocale.string("This iPhone couldn’t save the pairing locally. Generate a fresh link on \(name) and try again."),
                primaryTitle: AppLocale.string("Scan a new QR code"),
                primaryIdentifier: "pairing.scanNew",
                secondaryTitle: AppLocale.string("Paste another link"),
                primaryAction: returnToScanner,
                secondaryAction: openManualLinkEntry
            )
        case .connection(let state):
            let hasUsableRelay = link.relayHostID != nil && store.account.credential != nil && link.origin == store.account.service.canonicalOrigin
            let isTailscaleOnly = link.tailscale != nil && link.lan == nil && !hasUsableRelay
            let isUnreachableState = state == .reconnecting || state == .connecting || state == .disconnected
            PairingStatusCard(
                tag: isTailscaleOnly && isUnreachableState ? AppLocale.string("TAILSCALE UNREACHABLE") : AppLocale.string("PAIRING FAILED"),
                tone: .warning,
                headline: isTailscaleOnly && isUnreachableState
                    ? AppLocale.string("Can’t reach \(link.tailscale ?? name)")
                    : AppLocale.string("Couldn’t pair with \(name)"),
                bodyText: failure.linkConnectionMessage(for: name, hasLAN: link.lan != nil, hasTailscale: link.tailscale != nil, hasRelay: hasUsableRelay),
                primaryTitle: AppLocale.string("Try again"),
                primaryIdentifier: "pairing.retry",
                secondaryTitle: AppLocale.string("Paste another link"),
                primaryAction: { Task { await store.pair(link: link, target: presentation.targetHost) } },
                secondaryAction: openManualLinkEntry
            )
        }
    }

    // MARK: - Actions

    private func applyPresentation(_ start: PairingPresentation.Start) {
        torchOn = false
        scannerError = nil
        clipboardEmptyNotice = false
        linkFieldClearToken += 1
        hasTypedInput = false
        confirmingOrphanForget = false
        pin = ""
        submittingPin = false
        switch start {
        case .scanner:
            step = .scanner
            parsedLink = nil
            parseError = nil
            fromExternalLink = false
            pinFocused = false
        case .link(let parsed, let error):
            step = .link
            parsedLink = parsed
            parseError = error
            fromExternalLink = parsed != nil
            pinFocused = false
        case .pin(let hostID):
            step = .pin(hostID)
            parsedLink = nil
            parseError = nil
            fromExternalLink = false
            pinFocused = true
        }
    }

    private func handleScannedCode(_ code: String) {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let link = try PairingLink.parse(trimmed)
            scannerError = nil
            parseError = nil
            clipboardEmptyNotice = false
            linkFieldClearToken += 1
            hasTypedInput = false
            confirmingOrphanForget = false
            parsedLink = link
            fromExternalLink = true
            store.clearPairingAttempt()
            step = .link
        } catch let error as PairingLinkError {
            scannerError = error.message
        } catch {
            scannerError = PairingLinkError.invalidFormat.message
        }
    }

    private func acceptManualInput(_ value: String, fromScanner: Bool = false) {
        clipboardEmptyNotice = false
        linkFieldClearToken += 1
        hasTypedInput = false
        confirmingOrphanForget = false
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            parsedLink = nil
            parseError = nil
            if fromScanner {
                scannerError = AppLocale.string("Clipboard doesn’t have a pairing link.")
            } else {
                clipboardEmptyNotice = true
            }
            store.clearPairingAttempt()
            return
        }
        do {
            let link = try PairingLink.parse(trimmed)
            scannerError = nil
            parseError = nil
            parsedLink = link
            if fromScanner { fromExternalLink = true }
            store.clearPairingAttempt()
            step = .link
        } catch let error as PairingLinkError {
            parsedLink = nil
            parseError = error
            fromExternalLink = false
            scannerError = nil
            store.clearPairingAttempt()
            step = .link
        } catch {
            parsedLink = nil
            parseError = .invalidFormat
            fromExternalLink = false
            scannerError = nil
            store.clearPairingAttempt()
            step = .link
        }
    }

    private func openManualLinkEntry() {
        store.clearPairingAttempt()
        scannerError = nil
        parseError = nil
        clipboardEmptyNotice = false
        parsedLink = nil
        linkFieldClearToken += 1
        hasTypedInput = false
        confirmingOrphanForget = false
        fromExternalLink = false
        step = .link
    }

    private func returnToScanner() {
        store.clearPairingAttempt()
        scannerError = nil
        parseError = nil
        clipboardEmptyNotice = false
        parsedLink = nil
        linkFieldClearToken += 1
        hasTypedInput = false
        confirmingOrphanForget = false
        fromExternalLink = false
        hasClipboardString = UIPasteboard.general.hasStrings
        step = .scanner
    }

    private func primaryDirectBadge(for link: PairingLink) -> String? {
        if link.tailscale != nil && link.lan == nil {
            return RouteKind.tailscale.shortLabel
        }
        if link.lan != nil && link.tailscale == nil {
            return RouteKind.lan.shortLabel
        }
        return nil
    }

    private func pairingRouteLabel(for link: PairingLink) -> String {
        let lanText = link.lan.map { DirectEndpoint(address: $0, port: link.port).formattedAddress }
        let tsText = link.tailscale.map { DirectEndpoint(address: $0, port: link.port).formattedAddress }
        let hasUsableRelay = link.relayHostID != nil && store.account.credential != nil && link.origin == store.account.service.canonicalOrigin

        var parts: [String] = []
        if let lanText { parts.append(AppLocale.string("Local network (\(lanText))")) }
        if let tsText { parts.append(AppLocale.string("Tailscale (\(tsText))")) }
        if hasUsableRelay || (parts.isEmpty && link.relayHostID != nil) {
            parts.append(AppLocale.string("Runner relay"))
        }
        if parts.count == 1 {
            if let lanText, tsText == nil, !hasUsableRelay {
                return AppLocale.string("Local network · \(lanText)")
            }
            if let tsText, lanText == nil, !hasUsableRelay {
                return AppLocale.string("Tailscale · \(tsText)")
            }
            return parts[0]
        }
        return parts.isEmpty ? AppLocale.string("No supported route") : parts.joined(separator: " · ")
    }

    private func pairingEncryptionCaption(for link: PairingLink) -> String {
        let hasUsableRelay = link.relayHostID != nil && store.account.credential != nil && link.origin == store.account.service.canonicalOrigin
        let hasLAN = link.lan != nil
        let hasTailscale = link.tailscale != nil
        if (hasLAN || hasTailscale) && hasUsableRelay {
            return AppLocale.string("End-to-end encrypted (Noise) over direct connection or Runner relay.")
        }
        if hasLAN && hasTailscale {
            return AppLocale.string("End-to-end encrypted (Noise) directly over local network or Tailscale.")
        }
        if hasTailscale {
            return AppLocale.string("End-to-end encrypted (Noise) inside your Tailscale tailnet.")
        }
        if hasLAN {
            return AppLocale.string("End-to-end encrypted (Noise) directly over your local network.")
        }
        return AppLocale.string("End-to-end encrypted (Noise) over Runner relay.")
    }

    private func symbol(for link: PairingLink) -> String {
        if let existing = store.host(HostID(rawValue: link.fingerprint)) {
            return existing.symbol
        }
        if link.displayName.contains("Book") { return "laptopcomputer" }
        return "desktopcomputer"
    }
}

struct RevokedDeviceCard: View {
    let name: String
    var pinEligibility: RevokedPinEligibility = .unavailable
    var compactCopy = false
    var showSavedRoutesNote = false
    var hostSymbol: String? = nil
    let onPairQR: () -> Void
    var onPairPIN: (() -> Void)? = nil

    @UIScaledMetric private var buttonMinHeight: CGFloat = 48

    private var primaryTitle: String {
        pinEligibility == .unavailable ? AppLocale.string("Pair with \(name) again") : AppLocale.string("Scan QR code or paste link")
    }

    private var bodyCopy: String {
        if showSavedRoutesNote {
            return pinEligibility == .unavailable
                ? AppLocale.string("Revoked in \(name)’s Settings → Remote access, or identity reset. Saved routes stay intact when you scan a fresh QR code or link.")
                : AppLocale.string("Revoked in \(name)’s Settings → Remote access, or identity reset. Saved routes stay intact.")
        }
        if compactCopy {
            return AppLocale.string("This iPhone was revoked in \(name)’s Settings → Remote access, or \(name) reset its remote identity.")
        }
        return pinEligibility == .unavailable
            ? AppLocale.string("This iPhone was revoked in \(name)’s Settings → Remote access, or \(name) reset its remote identity. Scan a fresh QR code or link to pair again.")
            : AppLocale.string("This iPhone was revoked in \(name)’s Settings → Remote access, or \(name) reset its remote identity. Pair again with a QR code, link, or relay PIN.")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let hostSymbol {
                HostLinkPathWell(hostName: name, hostSymbol: hostSymbol, state: .revoked)
                SettingsSeparator()
            }

            VStack(alignment: .leading, spacing: 10) {
                if hostSymbol == nil {
                    Text("DEVICE REVOKED / RESET")
                        .uiFont(.badge, weight: .bold)
                        .foregroundStyle(Palette.danger)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Palette.danger.opacity(0.14), in: Capsule())
                }

                Text("\(name) no longer recognizes this iPhone")
                    .uiFont(.body, weight: .bold)
                    .foregroundStyle(Palette.text)
                    .fixedSize(horizontal: false, vertical: true)

                Text(bodyCopy)
                    .uiFont(.subbody)
                    .foregroundStyle(Palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button(action: onPairQR) {
                    HStack(spacing: 8) {
                        Image(systemName: "qrcode.viewfinder")
                            .uiScaledFont(16, weight: .semibold)
                            .accessibilityHidden(true)
                        Text(primaryTitle)
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .padding(.top, 4)
                .accessibilityIdentifier("host.pairAgain")

                if pinEligibility != .unavailable {
                    let isAvailable = pinEligibility == .available
                    Button {
                        onPairPIN?()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "key")
                                .uiScaledFont(15, weight: .semibold)
                                .accessibilityHidden(true)
                            Text(isAvailable ? AppLocale.string("Pair with PIN") : AppLocale.string("Pair with PIN · Offline on relay"))
                                .uiFont(.body, weight: .semibold)
                        }
                        .foregroundStyle(isAvailable ? Palette.accentText : Palette.muted)
                        .frame(maxWidth: .infinity, minHeight: buttonMinHeight)
                        .background(
                            isAvailable ? Palette.raised : Palette.raised.opacity(0.65),
                            in: RoundedRectangle(cornerRadius: 13, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .strokeBorder(Palette.activeTheme.isLight ? Palette.lineStrong : Palette.line, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!isAvailable)
                    .accessibilityIdentifier("host.pairWithPin")
                }
            }
            .padding(16)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Palette.danger.opacity(0.35), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("pairing.revokedCard")
    }
}

private struct RouteUpdateReview: View {
    @Environment(Hosts.self) private var store
    let link: PairingLink
    let update: RouteUpdate
    let pasteAnother: () -> Void
    @State private var saveError: String?
    @State private var showRelayOffer = false

    private var saveTitle: String {
        if update.changes.count == 1, let change = update.changes.first {
            return change.status == .new
                ? AppLocale.string("Add \(change.route.shortLabel) route")
                : AppLocale.string("Update \(change.route.shortLabel) route")
        }
        return update.changes.allSatisfy { $0.status == .new }
            ? AppLocale.string("Add both routes")
            : AppLocale.string("Update routes")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionLabel(title: AppLocale.string("Routes in this link"))
            Panel(cornerRadius: 14) {
                ForEach(update.direct, id: \.route) { item in
                    row(item.route, detail: item.endpoint.formattedAddress, badge: item.status.title, changed: item.status != .unchanged)
                    if item != update.direct.last || update.relay != nil { SettingsSeparator() }
                }
                if let relay = update.relay {
                    let host = store.computer(update.id)
                    let live = relay == .active && host?.state == .connected && host?.activeRoute == .relay
                    let detail = live
                        ? (store.computerLatency(update.id).map { AppLocale.string("Connected · \($0.label)") } ?? AppLocale.string("Connected"))
                        : AppLocale.string("Cloud fallback")
                    let badge = relay == .active && !live
                        ? (host?.computer.online == true ? AppLocale.string("Ready") : AppLocale.string("Offline"))
                        : relay.title
                    row(.relay, detail: detail, badge: badge, changed: false)
                }
            }
            if let saveError {
                Text(saveError).uiFont(.subbody).foregroundStyle(Palette.danger)
            }
            if update.changes.isEmpty || (showRelayOffer && update.relay == .signIn) {
                if update.relay == .signIn {
                    PairingStatusCard(
                        tag: AppLocale.string("SIGN IN FOR RELAY"), tone: .accent,
                        headline: AppLocale.string("Add Runner relay to \(update.name)"),
                        bodyText: AppLocale.string("Sign in to the same Runner account to add relay fallback. Your direct routes work without an account."),
                        primaryTitle: AppLocale.string("Sign in to add Relay"), primaryIdentifier: "pairing.signInForRelay",
                        secondaryTitle: AppLocale.string("Done"),
                        primaryAction: {
                            store.dismissPairing()
                            store.account.signIn()
                        },
                        secondaryAction: store.dismissPairing
                    )
                } else {
                    let unavailable = update.relay == .unavailable
                    PairingStatusCard(
                        tag: unavailable ? AppLocale.string("RELAY UNAVAILABLE") : AppLocale.string("ALREADY UP TO DATE"), tone: .accent,
                        headline: unavailable ? AppLocale.string("Runner relay isn’t available for this link") : AppLocale.string("\(update.name)’s routes are up to date"),
                        bodyText: unavailable
                            ? AppLocale.string("The relay in this link doesn’t match your Runner account. No direct routes need updating.")
                            : AppLocale.string("The routes in this link already match the saved routes on this iPhone."),
                        primaryTitle: AppLocale.string("Done"), primaryIdentifier: "pairing.routesDone",
                        secondaryTitle: store.openSessionsHost == update.id && !store.routesTurnedOff(for: update.id) ? AppLocale.string("Reconnect & test now") : nil,
                        primaryAction: store.dismissPairing,
                        secondaryAction: {
                            store.dismissPairing()
                            Task { await store.probeConnections(for: update.id) }
                        }
                    )
                }
            } else {
                if update.relay == .signIn {
                    Text("Sign in to add Relay after saving. Direct routes work without an account.")
                        .uiFont(.subbody).foregroundStyle(Palette.secondary)
                }
                Text("These addresses stay saved until you edit them or approve another link.")
                    .uiFont(.badge).foregroundStyle(Palette.secondary)
                Spacer(minLength: 0)
                Button { save() } label: {
                    Label(saveTitle, systemImage: "checkmark.shield")
                }
                .buttonStyle(PrimaryButtonStyle())
                .accessibilityIdentifier("pairing.updateRoutes")
                Text("Your existing pairing and relay access stay in place.")
                    .uiFont(.badge).foregroundStyle(Palette.muted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
            Button("Paste a different link", action: pasteAnother)
                .uiFont(.subbody, weight: .medium)
                .foregroundStyle(Palette.secondary)
                .frame(maxWidth: .infinity, minHeight: 44)
                .buttonStyle(.plain)
                .accessibilityIdentifier("pairing.replaceLink")
        }
        .onChange(of: link) { _, _ in
            showRelayOffer = false
            saveError = nil
        }
    }

    private func row(_ route: RouteKind, detail: String, badge: String, changed: Bool) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(route.title).uiFont(.subbody, weight: .medium)
                Text(detail)
                    .uiFont(.badge, design: route == .relay ? .default : .monospaced)
                    .foregroundStyle(Palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Text(badge)
                .uiFont(.badge, weight: .semibold)
                .foregroundStyle(changed ? (Palette.activeTheme.isLight ? Palette.text : Palette.accent) : Palette.secondary)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(changed ? Palette.accentTint : Palette.raised, in: Capsule())
        }
        .padding(14)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("pairing.route.\(route.rawValue)")
    }

    private func save() {
        do {
            try store.applyRouteUpdate(update, from: link)
            saveError = nil
            if update.relay == .signIn {
                showRelayOffer = true
                return
            }
            store.dismissPairing()
            if case .route(let id, _) = store.path.last, id == update.id { store.path.removeLast() }
            if store.path.last != .host(update.id) { store.path.append(.host(update.id)) }
        } catch {
            saveError = error.localizedDescription
        }
    }
}

private struct PairingStatusCard: View {
    enum Tone {
        case accent
        case warning
        case danger

        @MainActor
        var fillTint: Color {
            switch self {
            case .accent: Palette.accent
            case .warning: Palette.warning
            case .danger: Palette.danger
            }
        }

        @MainActor
        var labelColor: Color {
            switch self {
            case .accent: Palette.activeTheme.isLight ? Palette.text : Palette.accent
            case .warning: Palette.activeTheme.isLight ? Palette.warningInk : Palette.warning
            case .danger: Palette.danger
            }
        }
    }

    let tag: String
    let tone: Tone
    let headline: String
    let bodyText: String
    let primaryTitle: String
    let primaryIdentifier: String
    let secondaryTitle: String?
    let primaryAction: () -> Void
    var secondaryAction: (() -> Void)? = nil

    var body: some View {
        let fillTint = tone.fillTint
        VStack(alignment: .leading, spacing: 10) {
            Text(tag)
                .uiFont(.badge, weight: .bold)
                .foregroundStyle(tone.labelColor)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(fillTint.opacity(0.14), in: Capsule())

            Text(headline)
                .uiFont(.body, weight: .bold)
                .foregroundStyle(Palette.text)
                .fixedSize(horizontal: false, vertical: true)

            Text(bodyText)
                .uiFont(.subbody)
                .foregroundStyle(Palette.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button(primaryTitle, action: primaryAction)
                .buttonStyle(PrimaryButtonStyle())
                .padding(.top, 4)
                .accessibilityIdentifier(primaryIdentifier)

            if let secondaryTitle, let secondaryAction {
                Button(secondaryTitle, action: secondaryAction)
                    .uiFont(.subbody, weight: .semibold)
                    .foregroundStyle(Palette.secondary)
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("pairing.secondaryAction")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(fillTint.opacity(0.32), lineWidth: 1)
        )
        .accessibilityIdentifier("pairing.statusCard")
    }
}

/// Non-echoing link input that masks typing immediately, intercepts native Paste without echoing
/// raw text (valid or malformed), and suppresses VoiceOver value disclosure.
final class NonEchoingLinkTextField: UITextField {
    var isHandlingPaste = false
    var onPasteFallback: ((String) -> Void)?

    override var accessibilityValue: String? {
        get { nil }
        set {}
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(UIResponderStandardEditActions.paste(_:)) {
            return isEnabled && UIPasteboard.general.hasStrings
        }
        return false
    }

    override func paste(_ sender: Any?) {
        guard isEnabled else { return }
        isHandlingPaste = true
        super.paste(sender)
        isHandlingPaste = false
        if let leftover = text, !leftover.isEmpty {
            text = ""
            onPasteFallback?(leftover)
        }
    }
}

struct NonEchoingPairingLinkField: UIViewRepresentable {
    let placeholder: String
    let isDisabled: Bool
    let textColor: UIColor
    let placeholderColor: UIColor
    let tintColor: UIColor
    let font: UIFont
    let clearToken: Int
    let submitToken: Int
    @Binding var hasInput: Bool
    let onTypingChanged: () -> Void
    let onSubmit: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> NonEchoingLinkTextField {
        let field = NonEchoingLinkTextField(frame: .zero)
        field.delegate = context.coordinator
        field.isSecureTextEntry = true
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.smartInsertDeleteType = .no
        field.keyboardType = .URL
        field.returnKeyType = .continue
        field.enablesReturnKeyAutomatically = true
        field.borderStyle = .none
        field.backgroundColor = .clear
        field.adjustsFontForContentSizeCategory = true
        field.accessibilityIdentifier = "pairing.linkField"
        field.setContentHuggingPriority(.required, for: .vertical)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.onPasteFallback = { [weak coordinator = context.coordinator, weak field] value in
            coordinator?.consumeSubmitted(value, field: field)
        }
        applyStyling(to: field)
        context.coordinator.lastClearToken = clearToken
        context.coordinator.lastSubmitToken = submitToken
        return field
    }

    func updateUIView(_ uiView: NonEchoingLinkTextField, context: Context) {
        let _ = context.environment.locale
        context.coordinator.parent = self
        applyStyling(to: uiView)
        if context.coordinator.lastClearToken != clearToken {
            context.coordinator.lastClearToken = clearToken
            if !(uiView.text?.isEmpty ?? true) {
                uiView.text = ""
            }
            if hasInput {
                DispatchQueue.main.async { hasInput = false }
            }
        }
        if context.coordinator.lastSubmitToken != submitToken {
            context.coordinator.lastSubmitToken = submitToken
            let value = uiView.text ?? ""
            uiView.text = ""
            uiView.resignFirstResponder()
            let coordinator = context.coordinator
            DispatchQueue.main.async { [weak coordinator, weak uiView] in
                coordinator?.consumeSubmitted(value, field: uiView)
            }
        }
    }

    static func dismantleUIView(_ uiView: NonEchoingLinkTextField, coordinator: Coordinator) {
        uiView.onPasteFallback = nil
        uiView.text = ""
        uiView.resignFirstResponder()
    }

    private func applyStyling(to field: NonEchoingLinkTextField) {
        field.isEnabled = !isDisabled
        field.isSecureTextEntry = true
        field.font = font
        field.textColor = textColor
        field.tintColor = tintColor
        field.accessibilityLabel = AppLocale.string("Pairing link")
        field.attributedPlaceholder = NSAttributedString(
            string: placeholder,
            attributes: [.foregroundColor: placeholderColor, .font: font]
        )
    }

    @MainActor
    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: NonEchoingPairingLinkField
        var lastClearToken = 0
        var lastSubmitToken = 0

        init(parent: NonEchoingPairingLinkField) {
            self.parent = parent
        }

        func consumeSubmitted(_ value: String, field: UITextField?) {
            field?.text = ""
            if parent.hasInput {
                parent.hasInput = false
            }
            parent.onSubmit(value)
        }

        func textField(
            _ textField: UITextField,
            shouldChangeCharactersIn range: NSRange,
            replacementString string: String
        ) -> Bool {
            let current = textField.text ?? ""
            guard let swiftRange = Range(range, in: current) else { return false }
            let updated = current.replacingCharacters(in: swiftRange, with: string)
            let isPaste = (textField as? NonEchoingLinkTextField)?.isHandlingPaste == true
            if isPaste || string.count > 1 {
                textField.text = ""
                if parent.hasInput {
                    parent.hasInput = false
                }
                parent.onSubmit(updated)
                return false
            }
            // Programmatic assignment on a secure UITextField masks every character immediately
            // without the brief plaintext flash UIKit shows on direct keystroke insertion.
            textField.text = updated
            let cursorOffset = range.location + (string as NSString).length
            if let position = textField.position(from: textField.beginningOfDocument, offset: cursorOffset) {
                textField.selectedTextRange = textField.textRange(from: position, to: position)
            }
            let nonEmpty = !updated.isEmpty
            if parent.hasInput != nonEmpty {
                parent.hasInput = nonEmpty
            }
            parent.onTypingChanged()
            return false
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            let value = textField.text ?? ""
            textField.text = ""
            textField.resignFirstResponder()
            consumeSubmitted(value, field: textField)
            return false
        }
    }
}

private struct ViewfinderBrackets: View {
    var body: some View {
        GeometryReader { proxy in
            let w = proxy.size.width
            let h = proxy.size.height
            let leg: CGFloat = 24
            let r: CGFloat = 12
            Path { path in
                // Top-left
                path.move(to: CGPoint(x: 0, y: leg))
                path.addLine(to: CGPoint(x: 0, y: r))
                path.addQuadCurve(to: CGPoint(x: r, y: 0), control: CGPoint(x: 0, y: 0))
                path.addLine(to: CGPoint(x: leg, y: 0))
                // Top-right
                path.move(to: CGPoint(x: w - leg, y: 0))
                path.addLine(to: CGPoint(x: w - r, y: 0))
                path.addQuadCurve(to: CGPoint(x: w, y: r), control: CGPoint(x: w, y: 0))
                path.addLine(to: CGPoint(x: w, y: leg))
                // Bottom-right
                path.move(to: CGPoint(x: w, y: h - leg))
                path.addLine(to: CGPoint(x: w, y: h - r))
                path.addQuadCurve(to: CGPoint(x: w - r, y: h), control: CGPoint(x: w, y: h))
                path.addLine(to: CGPoint(x: w - leg, y: h))
                // Bottom-left
                path.move(to: CGPoint(x: leg, y: h))
                path.addLine(to: CGPoint(x: r, y: h))
                path.addQuadCurve(to: CGPoint(x: 0, y: h - r), control: CGPoint(x: 0, y: h))
                path.addLine(to: CGPoint(x: 0, y: h - leg))
            }
            .stroke(Palette.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
        }
    }
}
