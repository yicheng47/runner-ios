import SwiftUI
import UIKit

struct MissionMarkdownView: View {
    let document: MissionMarkdown
    var isQuestion = false

    @UIScaledMetric private var blockSpacing: CGFloat = 10
    @UIScaledMetric private var itemSpacing: CGFloat = 3
    @UIScaledMetric private var inlineCodeSize: CGFloat = 15

    var body: some View {
        VStack(alignment: .leading, spacing: isQuestion ? blockSpacing * 0.7 : blockSpacing) {
            ForEach(document.blocks.indices, id: \.self) { index in
                block(document.blocks[index])
            }
        }
        .uiFont(.body)
        .foregroundStyle(Palette.text)
        .tint(Palette.accentText)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contextMenu {
            Button("Copy Markdown", systemImage: "doc.on.doc", action: copyMarkdown)
        }
    }

    private func copyMarkdown() {
        UIPasteboard.general.string = document.source
    }

    @ViewBuilder private func block(_ block: MissionMarkdown.Block) -> some View {
        switch block {
        case .paragraph(let value):
            text(value)
        case .heading(let level, let value):
            let role: UITextRole = switch level {
            case 1: .title2
            case 2: .title3
            case 3: .headline
            default: .body
            }
            text(value)
                .uiFont(role, weight: level == 1 ? .bold : .semibold)
                .accessibilityAddTraits(.isHeader)
        case .list(let items):
            VStack(alignment: .leading, spacing: itemSpacing) {
                ForEach(items.indices, id: \.self) { index in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(items[index].marker).foregroundStyle(Palette.secondary).fixedSize()
                        text(items[index].text)
                    }
                }
            }
        case .quote(let value):
            text(value)
                .uiFont(.callout)
                .foregroundStyle(Palette.secondary)
                .padding(.leading, 13)
                .overlay(alignment: .leading) { Capsule().fill(Palette.muted).frame(width: 3) }
        case .code(let language, let source):
            MissionCodeBlock(language: language, source: source, copyMarkdown: copyMarkdown)
        case .table(let columns, let rows):
            let grid = table(columns, rows)
            ViewThatFits(in: .horizontal) {
                grid
                ScrollView(.horizontal) { grid.fixedSize() }
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            }
            .markdownPanel()
        }
    }

    private func text(_ value: AttributedString) -> some View {
        var styled = value
        for run in value.runs {
            if run.inlinePresentationIntent?.contains(.code) == true {
                styled[run.range].font = .system(size: inlineCodeSize, weight: .medium, design: .monospaced)
                styled[run.range].backgroundColor = Palette.raised
            }
            if run.link != nil {
                styled[run.range].underlineStyle = .single
                styled[run.range].foregroundColor = Palette.accentText
            }
        }
        return Text(styled)
            .accessibilityAction(named: "Copy Markdown", copyMarkdown)
    }

    private func table(_ columns: [MissionMarkdown.Column], _ rows: [[AttributedString]]) -> some View {
        Grid(horizontalSpacing: 0, verticalSpacing: 0) {
            ForEach(rows.indices, id: \.self) { row in
                if row > 0 {
                    Rectangle().fill(Palette.line).frame(height: 1).gridCellUnsizedAxes(.horizontal)
                }
                GridRow {
                    ForEach(columns.indices, id: \.self) { column in
                        let alignment: Alignment = switch columns[column] {
                        case .leading: .leading
                        case .center: .center
                        case .trailing: .trailing
                        }
                        text(rows[row][column])
                            .uiFont(row == 0 ? .sender : .subbody, weight: row == 0 ? .semibold : .regular)
                            .foregroundStyle(row == 0 ? Palette.secondary : Palette.text)
                            .fixedSize()
                            .padding(.horizontal, 11)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
                            .accessibilityAddTraits(row == 0 ? .isHeader : [])
                    }
                }
                .background(row == 0 ? Palette.raised : Palette.panel)
            }
        }
    }
}

private struct MissionCodeBlock: View {
    let language: String
    let source: String
    let copyMarkdown: () -> Void
    @State private var copyCount = 0
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(verbatim: language)
                    .uiFont(.meta, weight: .medium, design: .monospaced)
                    .lineLimit(1)
                    .accessibilityHidden(language.isEmpty)
                Spacer(minLength: 4)
                Button {
                    UIPasteboard.general.string = source
                    copied = true
                    copyCount += 1
                    UIAccessibility.post(notification: .announcement, argument: AppLocale.string("Copied"))
                } label: {
                    ZStack(alignment: .trailing) {
                        HStack(spacing: 5) { Image(systemName: "doc.on.doc"); Text("Copy") }
                            .opacity(copied ? 0 : 1)
                        HStack(spacing: 5) { Image(systemName: "checkmark"); Text("Copied") }
                            .foregroundStyle(Palette.accentText)
                            .opacity(copied ? 1 : 0)
                    }
                    .uiFont(.meta, weight: .medium)
                    .fixedSize()
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy code")
                .task(id: copyCount) {
                    guard copyCount > 0 else { return }
                    try? await Task.sleep(for: .seconds(1.5))
                    if !Task.isCancelled { copied = false }
                }
            }
            .padding(.horizontal, 12)
            .foregroundStyle(Palette.secondary)

            ScrollView(.horizontal) {
                Text(verbatim: source)
                    .uiScaledFont(14, design: .monospaced)
                    .lineSpacing(3)
                    .fixedSize()
                    .accessibilityAction(named: "Copy Markdown", copyMarkdown)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
        .markdownPanel()
    }
}

private extension View {
    func markdownPanel() -> some View {
        let shape = RoundedRectangle(cornerRadius: 10)
        return background(Palette.panel)
            .clipShape(shape)
            .overlay(shape.strokeBorder(Palette.lineStrong, lineWidth: 1))
    }
}
