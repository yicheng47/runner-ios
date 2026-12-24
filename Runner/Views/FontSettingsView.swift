import SwiftUI
import UIKit

struct FontSettingsView: View {
    @Environment(Hosts.self) private var store
    @State private var showingPicker = false
    @UIScaledMetric(relativeTo: .body) private var fontRowTitleSize: CGFloat = 15
    @UIScaledMetric(relativeTo: .body) private var minButtonHeight: CGFloat = 52
    @UIScaledMetric(relativeTo: .body) private var minRowHeight: CGFloat = 56

    private var entries: [TerminalFontEntry] {
        TerminalFonts.onDeviceEntries(preferences: store.preferences)
    }

    var body: some View {
        VStack(spacing: 0) {
            SettingsSection(title: AppLocale.string("Built in"), detail: true)
            Panel(cornerRadius: 14) {
                fontRow(
                    title: TerminalPreferences.defaultFontFamily,
                    detail: AppLocale.string("The desktop’s default"),
                    installed: true
                )
            }

            if !entries.isEmpty {
                SettingsSection(title: AppLocale.string("On this iPhone"), detail: true)
                Panel(cornerRadius: 14) {
                    ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                        if index > 0 { SettingsSeparator() }
                        fontRow(
                            title: entry.family,
                            detail: entry.detail,
                            installed: entry.isInstalled
                        )
                    }
                }
            }

            Panel(cornerRadius: 14) {
                Button { showingPicker = true } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "plus")
                            .settingsFont(15, weight: .semibold)
                        Text("Choose an installed font…")
                            .settingsFont(15, weight: .medium)
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(Palette.accent)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(minHeight: minButtonHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings.chooseInstalledFont")
            }
            .padding(.top, 12)

            SettingsNote(text: AppLocale.string("Nerd Font icons work with every font."))
        }
        .sheet(isPresented: $showingPicker) {
            MonospaceFontPicker(preferredScheme: store.appearance.mode.preferredScheme) { family in
                store.preferences.addInstalledFont(family)
            }
            .ignoresSafeArea()
            .runnerSheetAppearance(store)
        }
    }

    private func fontRow(title: String, detail: String, installed: Bool) -> some View {
        let selected = store.preferences.fontFamily == title
        return Button {
            store.preferences.fontFamily = title
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(installed ? TerminalFonts.previewFont(for: title, size: fontRowTitleSize) : .system(size: fontRowTitleSize, design: .monospaced))
                        .foregroundStyle(installed ? Palette.text : Palette.secondary)
                    Text(detail)
                        .settingsFont(12, relativeTo: .caption)
                        .foregroundStyle(installed ? Palette.secondary : Palette.muted)
                }
                Spacer(minLength: 8)
                if selected {
                    Image(systemName: "checkmark")
                        .settingsFont(14, weight: .bold)
                        .foregroundStyle(Palette.accent)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: minRowHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .opacity(installed ? 1 : 0.72)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct MonospaceFontPicker: UIViewControllerRepresentable {
    @Environment(\.dismiss) private var dismiss
    let preferredScheme: ColorScheme?
    let onSelect: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(dismiss: dismiss, onSelect: onSelect) }

    func makeUIViewController(context: Context) -> UIFontPickerViewController {
        let configuration = UIFontPickerViewController.Configuration()
        configuration.filteredTraits = .traitMonoSpace
        configuration.includeFaces = false
        let picker = UIFontPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIFontPickerViewController, context: Context) {
        picker.overrideUserInterfaceStyle = UIUserInterfaceStyle(preferredScheme)
    }

    final class Coordinator: NSObject, UIFontPickerViewControllerDelegate {
        private let dismiss: DismissAction
        private let onSelect: (String) -> Void

        init(dismiss: DismissAction, onSelect: @escaping (String) -> Void) {
            self.dismiss = dismiss
            self.onSelect = onSelect
        }

        func fontPickerViewControllerDidPickFont(_ viewController: UIFontPickerViewController) {
            if let descriptor = viewController.selectedFontDescriptor {
                let family = (descriptor.fontAttributes[.family] as? String)
                    ?? UIFont(descriptor: descriptor, size: 13).familyName
                let trimmed = family.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    onSelect(trimmed)
                }
            }
            dismiss()
        }

        func fontPickerViewControllerDidCancel(_ viewController: UIFontPickerViewController) {
            dismiss()
        }
    }
}
