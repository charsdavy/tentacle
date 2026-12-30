import Foundation
import Testing
@testable import TerminalUI

struct TranscriptRichContentTests {
    @Test func splitsMarkdownCodeAndMermaidBlocks() {
        let text = """
        **Done**

        ```swift
        let value = 42
        ```

        ```mermaid
        flowchart TD
        A --> B
        ```
        """
        let blocks = TranscriptHighlighter.blocks(from: text)
        #expect(blocks.count == 3)
        if case .markdown(let markdown) = blocks[0] {
            #expect(markdown.contains("Done"))
        } else {
            Issue.record("expected markdown block")
        }
        if case .code(let language, let code) = blocks[1] {
            #expect(language == "swift")
            #expect(code.contains("let value = 42"))
        } else {
            Issue.record("expected code block")
        }
        if case .mermaid(let code) = blocks[2] {
            #expect(code.contains("flowchart TD"))
        } else {
            Issue.record("expected mermaid block")
        }
    }

    @Test func highlightsKeywordsStringsCommentsAndNumbers() {
        let runs = TranscriptHighlighter.highlight(
            "let value = \"text\" // note\nreturn 42",
            language: "swift"
        )
        #expect(runs.contains { $0.text == "let" && $0.kind == .keyword })
        #expect(runs.contains { $0.text == "\"text\"" && $0.kind == .string })
        #expect(runs.contains { $0.text.contains("// note") && $0.kind == .comment })
        #expect(runs.contains { $0.text == "42" && $0.kind == .number })
    }

    @Test func mermaidHTMLTrapsDiagramSourceAsText() {
        let html = TranscriptHighlighter.mermaidHTML(
            code: "flowchart TD\nA[<script>] --> B",
            dark: true
        )
        #expect(html.contains("&lt;script&gt;"))
        #expect(!html.contains("A[<script>]"))
        #expect(!html.contains("https://"))
        #expect(!html.contains("<script"))
        #expect(html.contains("default-src 'none'"))

        let inlineHTML = TranscriptHighlighter.mermaidHTML(
            code: "graph LR\nA --> B",
            dark: false,
            inline: true
        )
        #expect(inlineHTML.contains("user-scalable=no"))
        #expect(inlineHTML.contains("default-src 'none'"))
    }

    @Test func parsesTildeFencesAliasesAndDedentsMermaid() {
        let text = """
        Intro

          ```mmd title="Flow"
          flowchart LR
            A --> B
          ```

        ~~~mermaid
        sequenceDiagram
          Alice->>Bob: Hi
        ~~~
        """
        let blocks = TranscriptHighlighter.blocks(from: text)
        #expect(blocks.count == 3)
        #expect(blocks[1] == .mermaid("flowchart LR\n  A --> B"))
        #expect(blocks[2] == .mermaid("sequenceDiagram\n  Alice->>Bob: Hi"))
    }

    @Test func extractsMermaidBlocksFromBoxedTerminalOutput() {
        let output = """
        Agent output:
        │ ```mermaid
        │   flowchart TD
        │     Start --> Finish
        │ ```
        Done.
        """
        let extracted = TranscriptHighlighter.extractMermaidBlocks(from: output)
        #expect(extracted.count == 1)
        #expect(extracted.first?.code == "flowchart TD\n  Start --> Finish")
    }

    @Test func summarizesMermaidDiagramsWithCommentsAndFrontmatter() {
        let withFrontmatter = """
        ---
        title: Auth Flow
        ---
        sequenceDiagram
        A->>B: Login
        """
        #expect(TranscriptHighlighter.mermaidSummary(for: withFrontmatter) == "Auth Flow")

        let withComment = """
        %% generated diagram
        erDiagram
        USER ||--o{ ORDER : places
        """
        #expect(TranscriptHighlighter.mermaidSummary(for: withComment) == "erDiagram")
    }

    @Test func parsesMarkdownElementsForRichPreview() {
        let md = """
        # Architecture

        Overview paragraph.

        - First item
          - Nested item
        1. Step one

        > Important note

        ---

        | Name | Role |
        | --- | --- |
        | Host | Daemon |
        """
        let elements = TranscriptHighlighter.markdownElements(from: md)
        #expect(elements.contains(.heading(level: 1, text: "Architecture")))
        #expect(elements.contains(.paragraph("Overview paragraph.")))
        #expect(elements.contains(.bulletItem(indent: 0, text: "First item")))
        #expect(elements.contains(.bulletItem(indent: 1, text: "Nested item")))
        #expect(elements.contains(.orderedItem(indent: 0, number: "1.", text: "Step one")))
        #expect(elements.contains(.blockquote("Important note")))
        #expect(elements.contains(.horizontalRule))
        #expect(elements.contains(.table(headers: ["Name", "Role"], rows: [["Host", "Daemon"]])))
    }
}
