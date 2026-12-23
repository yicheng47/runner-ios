import Foundation

final class MissionMarkdown: Equatable, Sendable {
    enum Block: Equatable {
        case paragraph(AttributedString)
        case heading(Int, AttributedString)
        case list([Item])
        case quote(AttributedString)
        case code(language: String, source: String)
        case table([Column], [[AttributedString]])
    }

    struct Item: Equatable {
        let marker: String
        let text: AttributedString
    }

    enum Column { case leading, center, trailing }

    let source: String
    let blocks: [Block]

    init(_ source: String) {
        self.source = source
        blocks = Self.parse(source)
    }

    static func == (lhs: MissionMarkdown, rhs: MissionMarkdown) -> Bool {
        lhs === rhs || lhs.source == rhs.source
    }

    private static func parse(_ source: String) -> [Block] {
        let lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var blocks: [Block] = []
        var paragraph: [Substring] = []
        func flush() {
            guard !paragraph.isEmpty else { return }
            blocks.append(.paragraph(inline(paragraph.joined(separator: "\n"))))
            paragraph.removeAll(keepingCapacity: true)
        }

        var i = 0
        while i < lines.count {
            let line = lines[i]
            let first = line.drop(while: { $0 == " " }).first
            if line.allSatisfy(\.isWhitespace) {
                flush()
            } else if first == "`" || first == "~",
                      let fence = line.prefixMatch(of: /^ {0,3}(`{3,}|~{3,})[ \t]*([^ \t]*)/),
                      first != "`" || !line[fence.1.endIndex...].contains("`") {
                flush()
                let marker = fence.1
                let closingFence = /^ {0,3}(`{3,}|~{3,})[ \t]*/
                let start = i
                i += 1
                while i < lines.count {
                    if let close = lines[i].wholeMatch(of: closingFence), close.1.hasPrefix(marker) {
                        break
                    }
                    i += 1
                }
                guard i < lines.count else {
                    blocks.append(.paragraph(AttributedString(String(source[line.startIndex...]))))
                    break
                }
                // Slice the original so tabs, blank lines, trailing spaces and CRLF survive Copy.
                let code = i == start + 1 ? "" : String(source[lines[start + 1].startIndex..<lines[i - 1].endIndex])
                blocks.append(.code(language: String(fence.2), source: code))
            } else if first == "#", let heading = line.firstMatch(of: /^ {0,3}(#{1,6})[ \t]+(.+)$/) {
                flush()
                blocks.append(.heading(heading.1.count, inline(String(heading.2))))
            } else if first == ">", line.prefixMatch(of: /^ {0,3}>/) != nil {
                flush()
                var quoted: [Substring] = []
                while i < lines.count, let quote = lines[i].prefixMatch(of: /^ {0,3}>[ \t]?/) {
                    quoted.append(lines[i][quote.range.upperBound...])
                    i += 1
                }
                blocks.append(.quote(inline(quoted.joined(separator: "\n"))))
                continue
            } else if let first, first.isNumber || "-*+".contains(first), let item = listItem(line) {
                flush()
                var items = [item]
                i += 1
                while i < lines.count, let next = listItem(lines[i]) {
                    items.append(next)
                    i += 1
                }
                blocks.append(.list(items))
                continue
            } else if i + 1 < lines.count, line.contains("|"), lines[i + 1].contains("|"),
                      let columns = tableColumns(lines[i + 1]), cells(line).count == columns.count {
                flush()
                var rows = [cells(line).map(inline)]
                i += 2
                while i < lines.count, lines[i].contains("|") {
                    let values = cells(lines[i])
                    guard values.count == columns.count else { break }
                    rows.append(values.map(inline))
                    i += 1
                }
                blocks.append(.table(columns, rows))
                continue
            } else {
                paragraph.append(line)
            }
            i += 1
        }
        flush()
        return blocks.isEmpty ? [.paragraph(AttributedString(source))] : blocks
    }

    private static func listItem(_ line: Substring) -> Item? {
        guard let match = line.firstMatch(of: /^ {0,3}([-*+]|[0-9]{1,9}[.)])[ \t]+(.+)$/) else { return nil }
        return Item(marker: match.1.count == 1 ? "•" : String(match.1), text: inline(String(match.2)))
    }

    private static func cells(_ line: Substring) -> [String] {
        var escaped = false
        var parts = line.split(omittingEmptySubsequences: false) { character in
            defer { escaped = character == "\\" && !escaped }
            return character == "|" && !escaped
        }
        if parts.first?.allSatisfy(\.isWhitespace) == true { parts.removeFirst() }
        if parts.last?.allSatisfy(\.isWhitespace) == true { parts.removeLast() }
        return parts.map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\\|", with: "|") }
    }

    private static func tableColumns(_ separator: Substring) -> [Column]? {
        let parts = cells(separator)
        guard !parts.isEmpty, parts.allSatisfy({ $0.wholeMatch(of: /:?-+:?/) != nil }) else { return nil }
        return parts.map {
            guard $0.hasSuffix(":") else { return .leading }
            return $0.hasPrefix(":") ? .center : .trailing
        }
    }

    private static let inlineMarkers = CharacterSet(charactersIn: "*_`[<~:\\&@.")

    private static func inline(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard text.rangeOfCharacter(from: inlineMarkers) != nil,
              var result = try? AttributedString(markdown: text, options: options) else { return AttributedString(text) }

        for run in result.runs.reversed() {
            if let url = run.link, !["http", "https"].contains(url.scheme?.lowercased() ?? "") || url.host?.isEmpty != false {
                result[run.range].link = nil
            }
            if run.imageURL != nil {
                result[run.range].imageURL = nil
                let label = String(result[run.range].characters)
                if label.contains("\u{fffc}") {
                    result.replaceSubrange(run.range, with: AttributedString(label.replacingOccurrences(of: "\u{fffc}", with: AppLocale.string("Image"))))
                }
            }
        }
        return result
    }
}
