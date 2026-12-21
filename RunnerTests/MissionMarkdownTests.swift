import Foundation
import Testing
@testable import Runner

struct MissionMarkdownTests {
    @Test func mixedBlocksKeepTheirOrderAndInlineFormatting() throws {
        let document = MissionMarkdown("""
        ## Search benchmarks
        Cold searches took **61% less** *time*.
        Run `bench --cold` again.

        - First
        * Second
        + Third

        ### Next steps
        3. Rebuild
        4. Retest
        > On iPhone
        > and iPad
        """)
        try #require(document.blocks.count == 6)
        #expect(document.blocks[0] == .heading(2, "Search benchmarks"))
        guard case .paragraph(let paragraph) = document.blocks[1] else {
            Issue.record("Expected styled prose")
            return
        }
        #expect(String(paragraph.characters) == "Cold searches took 61% less time.\nRun bench --cold again.")
        let styles = paragraph.runs.compactMap(\.inlinePresentationIntent)
        #expect(styles == [.stronglyEmphasized, .emphasized, .code])
        #expect(document.blocks[2] == .list(["First", "Second", "Third"].map { .init(marker: "•", text: AttributedString($0)) }))
        #expect(document.blocks[3] == .heading(3, "Next steps"))
        #expect(document.blocks[4] == .list([.init(marker: "3.", text: "Rebuild"), .init(marker: "4.", text: "Retest")]))
        #expect(document.blocks[5] == .quote("On iPhone\nand iPad"))
    }

    @Test func onlyWebLinksSurviveAndImagesAreInert() {
        let source = """
        [Docs](https://example.org/run?q=1) <http://example.org> https://example.org/report
        [local](file:///tmp/test) [pair](runner://pair) [bad](javascript:alert) [relative](../doc)
        [missing](https:///path) [mail](mailto:test@example.org)
        ![portrait](https://example.org/image) ![](https://example.org/empty)![](https://example.org/empty) <script>noop()</script>
        """
        guard case .paragraph(let value) = MissionMarkdown(source).blocks.first else {
            Issue.record("Expected a single paragraph")
            return
        }
        #expect(value.runs.compactMap { $0.link?.absoluteString } == ["https://example.org/run?q=1", "http://example.org", "https://example.org/report"])
        #expect(value.runs.allSatisfy { $0.imageURL == nil })
        #expect(!value.characters.contains("\u{fffc}"))
        #expect(String(value.characters).contains("portrait Image"))
        #expect(String(value.characters).contains("<script>noop()</script>"))
        #expect(String(value.characters).contains("local pair bad relative"))
    }

    @Test func copiesOriginalMarkdownAndJustTheFenceBodyByteForByte() throws {
        let code = "\tlet text = \"你好\"  \r\n\r\n    ```\r\n  return text\t\r\n"
        let source = "## **Demo**  \r\n\r\n````swift example\r\n" + code + "\r\n````\r\n\r\n~~~\r\n~~~\r\n"
        let document = MissionMarkdown(source)
        #expect(document.source.utf8.elementsEqual(source.utf8))
        try #require(document.blocks.count == 3)
        guard case .code(let language, let body) = document.blocks[1] else {
            Issue.record("Expected fenced code")
            return
        }
        #expect(language == "swift")
        #expect(body.utf8.elementsEqual(code.utf8))
        #expect(document.blocks[2] == .code(language: "", source: ""))
    }

    @Test func indentedFenceRemainsPartOfTheCode() {
        let code = "example\n    ```\nmore"
        let source = "```md\n" + code + "\n   ```\nDone"
        #expect(MissionMarkdown(source).blocks == [.code(language: "md", source: code), .paragraph("Done")])
    }

    @Test func tablesKeepEscapedPipesAndAlignmentAndEndAtNonRows() {
        let source = """
        | Query | Device | Time |
        | :--- | :---: | ---: |
        | A\\|B | `a\\|b` | 42 |
        Next paragraph

        A | B
        --- | ---
        1 | 2
        """
        var code = AttributedString("a|b")
        code.inlinePresentationIntent = .code
        #expect(MissionMarkdown(source).blocks == [
            .table([.leading, .center, .trailing], [["Query", "Device", "Time"], ["A|B", code, "42"]]),
            .paragraph("Next paragraph"),
            .table([.leading, .leading], [["A", "B"], ["1", "2"]])
        ])
    }

    @Test(arguments: [
        "", "   ", "first\n   second\n\tthird", "#47 is open", "**unfinished", "[link](incomplete",
        "key | value\n--- | invalid\nabc | def", "one | two\n--- | --- | ---",
        "```swift\n  **unfinished**\n\n\tstill here", "~~~~\n~~~\n# code"
    ])
    func plainAndIncompleteInputRemainsReadable(_ source: String) {
        #expect(MissionMarkdown(source).blocks == [.paragraph(AttributedString(source))])
    }
}
