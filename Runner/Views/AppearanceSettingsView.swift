import SwiftUI

struct AppearanceSettingsView: View {
    @Environment(Hosts.self) private var store
    @UIScaledMetric(relativeTo: .body) private var sampleAvatarSize: CGFloat = 28
    @ScaledMetric(relativeTo: .body) private var smallSliderAnchorSize: CGFloat = 13
    @ScaledMetric(relativeTo: .body) private var largeSliderAnchorSize: CGFloat = 22

    var body: some View {
        @Bindable var store = store
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 18) {
                ModePicker(mode: $store.appearance.mode)
                ThemeGallery(selection: $store.appearance.lightTheme, active: store.effectiveTheme.isLight)
                ThemeGallery(selection: $store.appearance.darkTheme, active: !store.effectiveTheme.isLight)
                Text("TEXT SIZE")
                    .uiFont(.badge, weight: .medium)
                    .foregroundStyle(Palette.secondary)
                    .accessibilityAddTraits(.isHeader)
            }
            .padding(.bottom, 8)

            Panel(cornerRadius: 14) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .top, spacing: 10) {
                        PixelAvatar(seed: "coder", size: sampleAvatarSize)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(verbatim: "@coder")
                                    .uiFont(.sender, weight: .semibold)
                                    .foregroundStyle(Palette.hue("coder"))
                                Spacer(minLength: 4)
                                Text(verbatim: "9:41")
                                    .uiFont(.badge)
                                    .foregroundStyle(Palette.secondary)
                            }
                            Text("Tests pass on iPhone 18 Pro. Handing off the diff for review.")
                                .uiFont(.body)
                                .foregroundStyle(Palette.text)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "arrow.turn.down.right")
                            .uiScaledFont(13, relativeTo: .footnote)
                        Text("@coder asked @reviewer for a review · 9:41")
                            .uiFont(.meta)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .foregroundStyle(Palette.secondary)
                    .padding(.leading, sampleAvatarSize + 10)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.background)
                .environment(\.uiTextSize, store.appearance.textSize)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("settings.appearance.sample")

                SettingsSeparator()

                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("UI text size")
                            .uiFont(.subbody, weight: .medium)
                            .foregroundStyle(Palette.text)
                        Spacer(minLength: 8)
                        Text(store.appearance.textSize.controlValueLabel)
                            .uiFont(.sender)
                            .foregroundStyle(Palette.secondary)
                            .accessibilityIdentifier("settings.appearance.textSizeValue")
                    }

                    HStack(spacing: 12) {
                        Text(verbatim: "A")
                            .font(.system(size: smallSliderAnchorSize, weight: .medium))
                            .foregroundStyle(Palette.secondary)
                            .accessibilityHidden(true)
                        UITextSizeSlider(selection: $store.appearance.textSize)
                        Text(verbatim: "A")
                            .font(.system(size: largeSliderAnchorSize, weight: .medium))
                            .foregroundStyle(Palette.text)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Palette.line, lineWidth: 1))

            Text("Applies everywhere except terminals, which keep their own size in Terminal › Font.")
                .uiFont(.badge)
                .foregroundStyle(Palette.secondary)
                .padding(.top, 8)
        }
        .navigationBarAppearanceSync()
    }
}

private struct ModePicker: View {
    @Binding var mode: ThemeIntent

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("MODE").uiFont(.badge, weight: .medium).foregroundStyle(Palette.secondary)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 3) {
                ForEach(ThemeIntent.allCases, id: \.self) { intent in
                    let selected = mode == intent
                    Button {
                        mode = intent
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: symbol(for: intent))
                            Text(intent.title)
                        }
                        .uiFont(.sender, weight: selected ? .semibold : .medium)
                        .foregroundStyle(selected ? Palette.text : Palette.secondary)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .background(selected ? Palette.segment : .clear, in: RoundedRectangle(cornerRadius: 10))
                        .overlay {
                            if selected { RoundedRectangle(cornerRadius: 10).strokeBorder(Palette.segmentBorder, lineWidth: 1) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(AppLocale.string("\(intent.title) mode"))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("settings.appearance.mode.\(intent.rawValue)")
                }
            }
            .padding(4)
            .background(Palette.panel, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Palette.line, lineWidth: 1))
            Text(mode == .auto ? "Auto follows your iPhone’s appearance." : "The app and terminals use the same theme.")
                .uiFont(.meta)
                .foregroundStyle(Palette.secondary)
        }
    }

    private func symbol(for mode: ThemeIntent) -> String {
        switch mode {
        case .auto: "iphone"
        case .light: "sun.max"
        case .dark: "moon"
        }
    }
}

private struct ThemeGallery: View {
    @Binding var selection: TerminalThemeID
    let active: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Text(selection.isLight ? "Light mode theme" : "Dark mode theme")
                    .uiFont(.subbody, weight: .semibold)
                    .foregroundStyle(Palette.text)
                if active {
                    HStack(spacing: 5) {
                        Circle().fill(Palette.accent).frame(width: 6, height: 6)
                        Text("Active now")
                            .uiScaledFont(11, weight: .semibold, relativeTo: .caption)
                            .foregroundStyle(selection.isLight ? Palette.text : Palette.accent)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Palette.accentTint, in: Capsule())
                }
            }
            .frame(minHeight: 21)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)

            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(TerminalThemeID.allCases.filter { $0.isLight == selection.isLight }) { theme in
                            ThemeCard(theme: theme, selected: theme == selection) {
                                selection = theme
                                proxy.scrollTo(theme)
                            }
                            .id(theme)
                        }
                    }
                    .padding(.trailing, 16)
                }
                .scrollIndicators(.hidden)
                .padding(.trailing, -16)
                .onAppear { proxy.scrollTo(selection, anchor: .leading) }
            }
        }
    }
}

struct ThemeCard: View {
    let theme: TerminalThemeID
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 7) {
                preview
                    .frame(width: 152, height: 88)
                    .background(Color(hex: theme.ui.background))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(selected ? Palette.accent : Palette.lineStrong, lineWidth: selected ? 2 : 1)
                    }
                HStack(spacing: 4) {
                    Text(theme.title)
                        .uiFont(.meta, weight: selected ? .semibold : .regular)
                        .foregroundStyle(selected ? Palette.text : Palette.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    if selected {
                        Spacer(minLength: 0)
                        Image(systemName: "checkmark")
                            .uiFont(.badge, weight: .semibold)
                            .foregroundStyle(Palette.accent)
                    }
                }
                .padding(.horizontal, 2)
            }
            .frame(width: 152, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(theme.isLight ? AppLocale.string("\(theme.title), Light mode") : AppLocale.string("\(theme.title), Dark mode"))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("settings.appearance.theme.\(theme.rawValue)")
    }

    private var preview: some View {
        let ui = theme.ui
        let terminal = theme.terminal
        let colors = theme.previewColors
        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                bar(16, ui.muted)
                bar(22, ui.sidebarSelected, height: 9)
                bar(19, ui.muted)
                bar(12, ui.muted)
            }
            .padding(.top, 11)
            .frame(width: 34, height: 88, alignment: .top)
            .background(Color(hex: ui.sidebar))

            VStack(spacing: 6) {
                HStack {
                    bar(30, ui.text)
                    Spacer()
                    bar(15, ui.accent, height: 5)
                }
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 4) { bar(7, colors[1]); bar(32, terminal.foreground) }
                    Spacer()
                    bar(42, terminal.ansi[8])
                    Spacer()
                    HStack(spacing: 4) { bar(14, colors[3]); bar(12, colors[2]); bar(16, terminal.foreground) }
                    Spacer()
                    HStack(spacing: 4) { bar(12, colors[0]); bar(22, colors[4]) }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(theme.backgroundColor, in: RoundedRectangle(cornerRadius: 5))
            }
            .padding(7)
        }
    }

    private func bar(_ width: CGFloat, _ hex: UInt, height: CGFloat = 3) -> some View {
        RoundedRectangle(cornerRadius: 2).fill(Color(hex: hex)).frame(width: width, height: height)
    }
}

private struct UITextSizeSlider: View {
    @Binding var selection: UITextSizePreset

    private let thumbSize: CGFloat = 26

    var body: some View {
        GeometryReader { proxy in
            let presets = UITextSizePreset.presets
            let travel = max(1, proxy.size.width - thumbSize)
            let fraction = CGFloat(selection.index) / CGFloat(presets.count - 1)
            let thumbOffset = travel * fraction

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Palette.raised)
                    .frame(height: 4)
                    .padding(.horizontal, thumbSize / 2)

                Capsule()
                    .fill(Palette.accent)
                    .frame(width: max(0, thumbOffset + thumbSize / 2), height: 4)
                    .padding(.leading, thumbSize / 2)

                ForEach(Array(presets.enumerated()), id: \.element.id) { index, _ in
                    let stopX = thumbSize / 2 + travel * CGFloat(index) / CGFloat(presets.count - 1)
                    Circle()
                        .fill(index <= selection.index ? Palette.accent : Palette.secondary)
                        .frame(width: 6, height: 6)
                        .position(x: stopX, y: proxy.size.height / 2)
                }

                Circle()
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                    .frame(width: thumbSize, height: thumbSize)
                    .offset(x: thumbOffset)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let normalized = (value.location.x - thumbSize / 2) / travel
                        let index = Int((min(max(normalized, 0), 1) * CGFloat(presets.count - 1)).rounded())
                        let next = UITextSizePreset(index: index)
                        if selection != next {
                            selection = next
                        }
                    }
            )
        }
        .frame(height: 28)
        .accessibilityElement()
        .accessibilityIdentifier("settings.appearance.textSizeSlider")
        .accessibilityLabel("UI text size")
        .accessibilityValue(selection.controlValueLabel)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                selection = UITextSizePreset(index: selection.index + 1)
            case .decrement:
                selection = UITextSizePreset(index: selection.index - 1)
            @unknown default:
                break
            }
        }
    }
}
