import SwiftUI

struct MissionComposerBar: View {
    let mission: DemoMission
    let host: HostStore
    let store: Hosts
    @Bindable var composer: MissionComposer
    let composing: Binding<Bool>
    let onConfirmedSend: (Bool) -> Void
    @State private var sources = PhotoSources()
    @State private var roster = false
    @State private var visible = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var photos: PhotoDraft { composer.photos }
    private var question: DemoQuestion? { composer.freeQuestion(in: store, mission: mission.id) }
    private var stopped: Bool { host.missionStopped(mission.id.local) || host.archivingMissions.contains(mission.id.local) }
    private var frozen: Bool { photos.locked || photos.unconfirmed }
    private var addEnabled: Bool {
        !frozen && store.canAct(on: mission.id.host) && !host.posting.contains(mission.id.local) &&
            !host.actingOnMission.contains(mission.id.local) && !stopped
    }

    var body: some View {
        let current = question
        let answering = current != nil
        let hasContent = answering ? !composer.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty : composer.hasContent
        VStack(spacing: 6) {
            if !answering, roster, !frozen { members }
            VStack(alignment: .leading, spacing: 3) {
                if !answering, !photos.items.isEmpty {
                    PhotoTray(draft: photos).padding(.top, 6).padding(.horizontal, 8)
                    if !host.activeFeatures.canPostPhotos && (host.photoGeneration != nil || !host.lastFeatures.isEmpty) {
                        Text("Update Runner on this computer to send photos, or remove them to send text.")
                            .font(.caption).foregroundStyle(Palette.warning).padding(.horizontal, 10)
                    }
                } else if !answering, let notice = photos.notice {
                    Text(verbatim: notice).font(.caption).foregroundStyle(Palette.warning).padding(10)
                }
                if !answering, composer.unavailable {
                    Text("Recipient unavailable. Remove or replace the member.").font(.caption)
                        .foregroundStyle(Palette.danger).padding(.horizontal, 10)
                }
                if let current {
                    let slot = mission.slots.first { $0.id == current.slotID }
                    Text(slot.map { AppLocale.string("Answer @\($0.handle)") } ?? AppLocale.string("Answer"))
                        .font(.subheadline.bold()).foregroundStyle(Palette.warning).padding(.leading, 12).padding(.top, 6)
                } else if let recipient = composer.recipient, dynamicTypeSize.isAccessibilitySize {
                    chip(recipient).padding(.leading, 8)
                }
                HStack(alignment: .bottom, spacing: 4) {
                    if !answering {
                        addButton
                        if let recipient = composer.recipient, !dynamicTypeSize.isAccessibilitySize { chip(recipient) }
                    }
                    editor(current)
                    if hasContent && (answering || !frozen && photos.failure == nil) {
                        sendButton(questionID: current?.id)
                    }
                }
                if !answering && (photos.locked || photos.unconfirmed || photos.failure != nil) {
                    HStack {
                        PhotoTransferStatus(draft: photos, setAside: store.openFreeQuestion(for: mission.id) == nil ? nil : {
                            composer.setAside = true
                        })
                        if photos.failure != nil {
                            Spacer(minLength: 0)
                            Button("Retry") { send(nil) }.disabled(!composer.canSend(in: store, mission: mission.id))
                                .buttonStyle(.borderedProminent).tint(Palette.accent).foregroundStyle(Palette.accentInk)
                        }
                    }.padding(.horizontal, 10).padding(.bottom, 6)
                }
            }
            .padding(3).background(Palette.panel, in: RoundedRectangle(cornerRadius: 25))
            .overlay(RoundedRectangle(cornerRadius: 25).strokeBorder(Palette.lineStrong).allowsHitTesting(false))
        }
        .disabled(stopped && !frozen).opacity(stopped ? 0.6 : 1)
        .photoSources(sources, limit: photos.remaining, receive: addPhotos)
        .onAppear { visible = true }
        .onDisappear { visible = false; interrupt() }
        .onChange(of: host.photoGeneration) { _, _ in interrupt() }
        .onChange(of: composer.canPostPhotos(in: store, mission: mission.id)) { _, allowed in
            if !allowed { photos.cancel(interrupted: true) }
        }
        .onChange(of: composer.message) { _, _ in roster = composer.leadingHandle != nil }
        .onChange(of: current?.id) { _, _ in
            sources.invalidate()
            roster = false
            if current == nil { composer.setAside = false }
        }
    }

    private func interrupt() {
        sources.invalidate()
        photos.cancel(interrupted: true)
    }

    private func addPhotos(_ inputs: [PhotoInput]) {
        guard visible, question == nil, !frozen else { return }
        guard addEnabled, host.photoGeneration != nil, host.features.canPostPhotos else {
            photos.notice = host.activeFeatures.canPostPhotos || host.photoGeneration == nil ?
                AppLocale.string("Connect to a running mission to add photos.") :
                AppLocale.string("Update Runner on this computer to send photos.")
            return
        }
        photos.add(inputs)
    }

    private var addButton: some View {
        let plus = Image(systemName: "plus").font(.system(size: 18, weight: .medium)).foregroundStyle(Palette.text)
            .frame(width: 38, height: 38).background(Palette.raised, in: Circle())
            .frame(width: 44, height: 44).contentShape(Rectangle())
        return Group {
            if host.activeFeatures.canPostPhotos {
                Menu {
                    PhotoSourceButtons(sources: sources, limit: photos.remaining)
                    Divider()
                    Button("Address a member", systemImage: "at") { roster = true }
                } label: { plus }.accessibilityLabel("Add photos or address a member")
            } else {
                Button { roster = true } label: { plus }.accessibilityLabel("Select message recipient")
            }
        }.buttonStyle(.plain).accessibilityIdentifier("mission.recipient").disabled(!addEnabled)
    }

    private func chip(_ target: MissionComposer.Recipient) -> some View {
        let invalid = !composer.validRecipient(in: mission.slots)
        return Button {
            composer.address(nil)
            roster = composer.leadingHandle != nil
        } label: {
            HStack(spacing: 4) {
                if invalid { Image(systemName: "exclamationmark.triangle") }
                Text(verbatim: "@" + target.handle).lineLimit(1).truncationMode(.middle)
                if !frozen { Image(systemName: "xmark").font(.caption) }
            }.font(.subheadline.bold()).foregroundStyle(invalid ? Palette.danger : Palette.accentText)
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background(invalid ? Palette.dangerTint : Palette.accentTint, in: RoundedRectangle(cornerRadius: 9))
                .frame(minHeight: 44)
        }
        .buttonStyle(.plain).disabled(frozen)
        .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? nil : 124, alignment: .leading)
        .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: true)
        .accessibilityLabel(invalid ? AppLocale.string("Remove unavailable recipient @\(target.handle)") :
                            AppLocale.string("Remove recipient @\(target.handle)"))
    }

    private var members: some View {
        let filter = composer.leadingHandle ?? ""
        let slots = mission.slots.filter { filter.isEmpty || $0.handle.localizedCaseInsensitiveContains(filter) }
        return VStack(spacing: 0) {
            HStack {
                Text("Address a member").font(.subheadline).foregroundStyle(Palette.secondary)
                Spacer()
                Button("Close", systemImage: "xmark") { roster = false }.labelStyle(.iconOnly).frame(width: 44, height: 44)
            }
            if slots.isEmpty { Text("No matching members").padding(.bottom, 10) }
            else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(slots) { slot in
                            Button {
                                composer.address(slot)
                                roster = false
                                composing.wrappedValue = true
                            } label: {
                                HStack {
                                    PixelAvatar(seed: slot.handle)
                                    Text(verbatim: "@" + slot.handle)
                                    Spacer()
                                    Image(systemName: "return").foregroundStyle(Palette.secondary)
                                }.frame(minHeight: 48).contentShape(Rectangle())
                            }.accessibilityIdentifier("mission.recipient.\(slot.handle)")
                        }
                    }
                }.frame(height: min(CGFloat(slots.count) * 48, 160))
            }
        }.buttonStyle(.plain).foregroundStyle(Palette.text).padding(.horizontal, 14)
            .background(Palette.panel, in: RoundedRectangle(cornerRadius: 18)).accessibilityIdentifier("mission.recipientList")
    }

    private func editor(_ question: DemoQuestion?) -> some View {
        let text = question == nil ? $composer.message : $composer.answer
        let placeholder = stopped ? AppLocale.string("Resume to message the crew") : question != nil ? AppLocale.string("Your answer") :
            composer.recipient == nil ? AppLocale.string("Message the crew or @someone") : AppLocale.string("Message")
        let receive: (([PhotoInput]) -> Void)? = question == nil ? { inputs in addPhotos(inputs) } : nil
        let disabled = stopped || (!store.canAct(on: mission.id.host) && !composing.wrappedValue)
        let field = FeedEditor(text: text, focused: composing, locked: question == nil && frozen,
                               answering: question != nil, onPhotos: receive)
        return field
            .id(question?.id)
            .frame(minWidth: 72, maxWidth: .infinity, minHeight: 44)
            .overlay(alignment: .leading) {
                if text.wrappedValue.isEmpty {
                    Text(verbatim: placeholder).lineLimit(1).minimumScaleFactor(0.75).foregroundStyle(Palette.secondary)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .padding(.leading, question == nil ? 0 : 12)
            .padding(.trailing, 4)
            .disabled(disabled)
    }

    private func sendButton(questionID: InteractionID?) -> some View {
        let answering = questionID != nil
        let enabled = composer.canSend(in: store, mission: mission.id)
        return Button { send(questionID) } label: {
            Image(systemName: "arrow.up").font(.system(size: 18, weight: .semibold))
                .foregroundStyle(enabled ? Palette.accentInk : Palette.muted)
                .frame(width: 38, height: 38).background(enabled ? (answering ? Palette.warning : Palette.accent) : Palette.raised, in: Circle())
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(!enabled)
            .accessibilityLabel(answering ? AppLocale.string("Send answer") : AppLocale.string("Post message"))
            .accessibilityIdentifier("mission.send")
    }

    private func send(_ expectedQuestion: InteractionID?) {
        let previousLastID = host.feedProjection(for: mission.id.local).events.last?.id
        Task {
            guard visible, question?.id == expectedQuestion, await composer.submit(in: store, mission: mission.id), visible else { return }
            composing.wrappedValue = false
            let echo = MissionFeedScrollPlanner.hasHumanEcho(in: host.feedProjection(for: mission.id.local).events, after: previousLastID)
            onConfirmedSend(echo)
        }
    }
}

private struct FeedEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    let locked: Bool
    let answering: Bool
    let onPhotos: (([PhotoInput]) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> PhotoTextView {
        let view = PhotoTextView()
        view.backgroundColor = .clear
        view.textContainer.lineFragmentPadding = 0
        view.adjustsFontForContentSizeCategory = true
        view.accessibilityIdentifier = "mission.message"
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: PhotoTextView, context: Context) {
        context.coordinator.editor = self
        view.locked = locked
        view.onPhotos = onPhotos
        if view.markedTextRange != nil && (locked || !focused || text.isEmpty) {
            view.delegate = nil
            view.unmarkText()
            view.delegate = context.coordinator
        }
        view.isUserInteractionEnabled = context.environment.isEnabled
        view.accessibilityLabel = answering ? AppLocale.string("Your answer") : AppLocale.string("Crew message")
        view.textColor = UIColor(Palette.text)
        view.tintColor = UIColor(Palette.accent)
        view.keyboardAppearance = Palette.activeTheme.isLight ? .light : .dark
        view.font = .preferredFont(forTextStyle: .body, compatibleWith: view.traitCollection)
        if view.markedTextRange == nil, view.text != text { view.text = text }
        if focused != view.isFirstResponder {
            DispatchQueue.main.async { [weak view, weak coordinator = context.coordinator] in
                guard let view, let coordinator, view.window != nil else { return }
                if coordinator.editor.focused { view.becomeFirstResponder() }
                else { view.resignFirstResponder() }
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PhotoTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        let height = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGSize(width: width, height: min(height, 16 + 4 * (uiView.font?.lineHeight ?? 22)))
    }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate {
        var editor: FeedEditor
        init(_ editor: FeedEditor) { self.editor = editor }
        func textViewDidBeginEditing(_ view: UITextView) { editor.focused = true }
        func textViewDidEndEditing(_ view: UITextView) { editor.focused = false }
        func textViewDidChange(_ view: UITextView) {
            if !editor.locked { editor.text = view.text }
        }
        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            !editor.locked
        }
    }
}
