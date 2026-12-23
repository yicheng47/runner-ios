import SwiftUI

struct KeyRowDragGeometry: Equatable {
    let originMinY: CGFloat
    let topY: CGFloat
    let separator: CGFloat
    let heights: [TerminalKeyRole: CGFloat]

    init?(role: TerminalKeyRole, activeKeys: [TerminalKeyRole], frames: [TerminalKeyRole: CGRect]) {
        guard let origin = frames[role] else { return nil }
        var resolvedHeights: [TerminalKeyRole: CGFloat] = [:]
        for key in activeKeys {
            guard let rect = frames[key], rect.height > 0 else { return nil }
            resolvedHeights[key] = rect.height
        }
        let sortedFrames = activeKeys.compactMap { frames[$0] }
        let sep: CGFloat
        if sortedFrames.count >= 2 {
            sep = max(0, sortedFrames[1].minY - sortedFrames[0].maxY)
        } else {
            sep = 1
        }
        self.originMinY = origin.minY
        self.topY = sortedFrames.first?.minY ?? origin.minY
        self.separator = sep
        self.heights = resolvedHeights
    }

    init(originMinY: CGFloat, topY: CGFloat, separator: CGFloat, heights: [TerminalKeyRole: CGFloat]) {
        self.originMinY = originMinY
        self.topY = topY
        self.separator = separator
        self.heights = heights
    }

    func slotFrames(for keys: [TerminalKeyRole]) -> [CGRect] {
        var y = topY
        var result: [CGRect] = []
        result.reserveCapacity(keys.count)
        for (index, key) in keys.enumerated() {
            let h = heights[key] ?? 56
            result.append(CGRect(x: 0, y: y, width: 1, height: h))
            if index + 1 < keys.count {
                y += h + separator
            }
        }
        return result
    }

    func update(
        keys: [TerminalKeyRole],
        draggedRole: TerminalKeyRole,
        translation: CGFloat
    ) -> (targetIndex: Int, destinationOffset: Int, translationOffset: CGFloat)? {
        guard let startIndex = keys.firstIndex(of: draggedRole),
              let draggedHeight = heights[draggedRole] else {
            return nil
        }
        var simulated = keys
        var currentIndex = startIndex
        let desiredMinY = originMinY + translation
        let desiredMaxY = desiredMinY + draggedHeight

        while currentIndex + 1 < simulated.count {
            let frames = slotFrames(for: simulated)
            let nextMidY = frames[currentIndex + 1].midY
            guard desiredMaxY > nextMidY else { break }
            simulated.swapAt(currentIndex, currentIndex + 1)
            currentIndex += 1
        }
        if currentIndex == startIndex {
            while currentIndex > 0 {
                let frames = slotFrames(for: simulated)
                let prevMidY = frames[currentIndex - 1].midY
                guard desiredMinY < prevMidY else { break }
                simulated.swapAt(currentIndex, currentIndex - 1)
                currentIndex -= 1
            }
        }

        let updatedFrames = slotFrames(for: simulated)
        let targetSlotMinY = updatedFrames[currentIndex].minY
        let destination = currentIndex > startIndex ? currentIndex + 1 : currentIndex
        return (currentIndex, destination, desiredMinY - targetSlotMinY)
    }
}

struct KeyRowSettingsView: View {
    @Environment(Hosts.self) private var store
    @State private var selectedKind: TerminalKeyRowKind = .agents
    @State private var draggedKey: TerminalKeyRole?
    @State private var dragGeometry: KeyRowDragGeometry?
    @State private var dragTranslation: CGFloat = 0
    @State private var rowFrames: [TerminalKeyRowKind: [TerminalKeyRole: CGRect]] = [:]

    @UIScaledMetric(relativeTo: .body) private var minRowHeight: CGFloat = 52
    @UIScaledMetric(relativeTo: .body) private var tileWidth: CGFloat = 48
    @UIScaledMetric(relativeTo: .body) private var tileHeight: CGFloat = 28
    @UIScaledMetric(relativeTo: .body) private var capsuleMinHeight: CGFloat = 50
    @UIScaledMetric(relativeTo: .body) private var capsuleKeyHeight: CGFloat = 36

    private var activeKeys: [TerminalKeyRole] {
        store.preferences.keyRow(shell: selectedKind.isShell)
    }

    private var remainingKeys: [TerminalKeyRole] {
        store.preferences.availableKeys(shell: selectedKind.isShell)
    }

    private var atCap: Bool {
        activeKeys.count >= TerminalKeyRole.maxPerRow
    }

    var body: some View {
        VStack(spacing: 0) {
            SettingsSegmentedControl(
                options: TerminalKeyRowKind.allCases,
                selection: $selectedKind,
                label: \.title,
                expand: true
            )
            .padding(.top, 4)

            keyRowCapsulePreview
                .padding(.top, 14)

            SettingsSection(title: AppLocale.string("In the row"), detail: true)
            Panel(cornerRadius: 14) {
                if activeKeys.isEmpty {
                    Text("No keys in the row. Tap + below to add up to six.")
                        .settingsFont(13, relativeTo: .footnote)
                        .foregroundStyle(Palette.muted)
                        .frame(maxWidth: .infinity, minHeight: minRowHeight, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                } else {
                    ForEach(Array(activeKeys.enumerated()), id: \.element.id) { index, role in
                        if index > 0 { SettingsSeparator() }
                        activeRow(role: role, index: index, count: activeKeys.count, kind: selectedKind)
                    }
                }
            }
            .id(selectedKind)
            .coordinateSpace(name: "keyRowOrder")

            if !remainingKeys.isEmpty {
                SettingsSection(title: AppLocale.string("More keys"), detail: true)
                Panel(cornerRadius: 14) {
                    ForEach(Array(remainingKeys.enumerated()), id: \.element.id) { index, role in
                        if index > 0 { SettingsSeparator() }
                        availableRow(role: role)
                    }
                }
            }

            SettingsNote(text: AppLocale.string("Six keys fit beside ⋯. Agents and shells keep their own row; the ⋯ layer of arrows and ⇤ stays as it is."))

            Panel(cornerRadius: 14) {
                Button {
                    store.preferences.resetKeyRows()
                } label: {
                    Text("Reset to default")
                        .settingsFont(15, weight: .medium)
                        .foregroundStyle(Palette.accent)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, minHeight: minRowHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings.keyRow.reset")
            }
            .padding(.top, 18)
        }
        .onChange(of: selectedKind) { _, _ in
            draggedKey = nil
            dragGeometry = nil
            dragTranslation = 0
        }
    }

    private var keyRowCapsulePreview: some View {
        HStack(spacing: 4) {
            ForEach(activeKeys) { role in
                editorGlyph(role: role, preview: true)
                    .foregroundStyle(Palette.text)
                    .frame(maxWidth: .infinity, minHeight: capsuleKeyHeight)
            }
            Text(verbatim: "⋯")
                .settingsFont(16, weight: .medium)
                .foregroundStyle(Palette.secondary)
                .frame(width: activeKeys.isEmpty ? nil : capsuleKeyHeight, height: capsuleKeyHeight)
                .frame(maxWidth: activeKeys.isEmpty ? .infinity : nil)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(minHeight: capsuleMinHeight)
        .background {
            ZStack {
                Capsule().fill(Palette.panel)
                Capsule().stroke(Palette.line, lineWidth: 1)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(AppLocale.string("Preview of \(selectedKind.title) key row: \(AppLocale.formatList(activeKeys.map(\.title)))"))
        .accessibilityIdentifier("settings.keyRow.preview")
    }

    private func activeRow(role: TerminalKeyRole, index: Int, count: Int, kind: TerminalKeyRowKind) -> some View {
        let dragging = draggedKey == role
        return HStack(spacing: 12) {
            Button {
                store.preferences.removeKey(role, shell: selectedKind.isShell)
            } label: {
                Image(systemName: "minus.circle.fill")
                    .settingsFont(20, relativeTo: .title3)
                    .foregroundStyle(Palette.danger)
                    .frame(minWidth: 28, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(role.title)")

            keyTile(role: role)
            Text(role.title)
                .settingsFont(15)
                .foregroundStyle(Palette.text)
            Spacer(minLength: 8)
            Image(systemName: "line.3.horizontal")
                .settingsFont(16, weight: .medium)
                .foregroundStyle(Palette.muted)
                .frame(minWidth: 36, minHeight: 44)
                .contentShape(Rectangle())
                .gesture(reorderGesture(for: role))
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .frame(minHeight: minRowHeight)
        .background(dragging ? Palette.raised.opacity(0.6) : .clear)
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named("keyRowOrder"))
        } action: { frame in
            rowFrames[kind, default: [:]][role] = frame
        }
        .animation(dragging ? nil : .snappy(duration: 0.16), value: activeKeys)
        .offset(y: dragging ? dragTranslation : 0)
        .zIndex(dragging ? 1 : 0)
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: Text("Move up")) {
            guard index > 0 else { return }
            store.preferences.moveKeys(shell: selectedKind.isShell, from: IndexSet(integer: index), to: index - 1)
        }
        .accessibilityAction(named: Text("Move down")) {
            guard index < count - 1 else { return }
            store.preferences.moveKeys(shell: selectedKind.isShell, from: IndexSet(integer: index), to: index + 2)
        }
    }

    private func availableRow(role: TerminalKeyRole) -> some View {
        HStack(spacing: 12) {
            Button {
                store.preferences.addKey(role, shell: selectedKind.isShell)
            } label: {
                Image(systemName: "plus.circle.fill")
                    .settingsFont(20, relativeTo: .title3)
                    .foregroundStyle(atCap ? Palette.muted : Palette.accent)
                    .frame(minWidth: 28, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(atCap)
            .opacity(atCap ? 0.45 : 1)
            .accessibilityLabel("Add \(role.title)")

            keyTile(role: role)
            Text(role.title)
                .settingsFont(15)
                .foregroundStyle(atCap ? Palette.secondary : Palette.text)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .frame(minHeight: minRowHeight)
    }

    private func keyTile(role: TerminalKeyRole) -> some View {
        editorGlyph(role: role, preview: false)
            .foregroundStyle(Palette.text)
            .padding(.horizontal, 4)
            .frame(minWidth: tileWidth, minHeight: tileHeight)
            .background(Palette.raised, in: RoundedRectangle(cornerRadius: 7))
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func editorGlyph(role: TerminalKeyRole, preview: Bool) -> some View {
        if let symbol = role.editorSymbolName {
            Image(systemName: symbol)
                .settingsFont(preview ? 16 : 14, weight: .medium)
        } else if let glyph = role.editorGlyph {
            Text(glyph)
                .settingsFont(preview ? role.previewGlyphPointSize : role.editorGlyphPointSize, weight: .medium)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
    }

    private func reorderGesture(for role: TerminalKeyRole) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named("keyRowOrder"))
            .onChanged { value in
                if draggedKey != role {
                    draggedKey = role
                    dragGeometry = KeyRowDragGeometry(
                        role: role,
                        activeKeys: activeKeys,
                        frames: rowFrames[selectedKind] ?? [:]
                    )
                }
                guard let dragGeometry,
                      let currentIndex = activeKeys.firstIndex(of: role),
                      let step = dragGeometry.update(keys: activeKeys, draggedRole: role, translation: value.translation.height) else {
                    return
                }
                if step.targetIndex != currentIndex {
                    store.preferences.moveKeys(
                        shell: selectedKind.isShell,
                        from: IndexSet(integer: currentIndex),
                        to: step.destinationOffset
                    )
                }
                dragTranslation = step.translationOffset
            }
            .onEnded { _ in
                withAnimation(.snappy(duration: 0.16)) {
                    draggedKey = nil
                    dragGeometry = nil
                    dragTranslation = 0
                }
            }
    }
}
