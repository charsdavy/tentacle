import Foundation
import Testing
import TerminalUI

struct TerminalOutputScannerTests {
    @Test func findsWebLinksFilesAndQuotedPaths() {
        let text = """
        See https://example.com/docs).
        Image: "/Users/x/My Shot.png"
        Relative ./assets/logo.webp and screenshot.png:12
        Duplicate https://example.com/docs
        """
        let candidates = TerminalOutputScanner.scan(text, cwd: "/Users/x/project")

        let web = candidates.filter(\.isWeb)
        #expect(web.count == 1)
        #expect(web.first?.detail == "https://example.com/docs")
        #expect(web.first?.occurrences == 2)

        let paths = candidates.compactMap(\.hostPath)
        #expect(paths.contains("/Users/x/My Shot.png"))
        #expect(paths.contains("./assets/logo.webp"))
        #expect(paths.contains("screenshot.png"))
        #expect(!paths.contains("/Users/x/My"))
    }

    @Test func deduplicatesRelativeAndAbsolutePathsAgainstCwd() {
        let candidates = TerminalOutputScanner.scan("Run ./foo.png and /work/foo.png", cwd: "/work")
        let files = candidates.filter { $0.hostPath != nil }
        #expect(files.count == 1)
        #expect(files.first?.occurrences == 2)
    }

    @Test func ordersByMostRecentOccurrenceAndRespectsLimit() {
        let text = (0..<5).map { "https://example.com/\($0)" }.joined(separator: "\n")
        let candidates = TerminalOutputScanner.scan(text, limit: 3)
        #expect(candidates.count == 3)
        #expect(candidates.first?.detail == "https://example.com/4")
    }

    @Test func ignoresQuotedProseWithoutPathShape() {
        let candidates = TerminalOutputScanner.scan("Run `npm install` and `git status`.")
        #expect(candidates.isEmpty)
    }

    @Test func trimsPunctuationFromDetectedWebLinks() {
        let candidates = TerminalOutputScanner.scan("(see https://example.com/a).")
        #expect(candidates.first?.detail == "https://example.com/a")
    }

    @Test func keepsFileURLsAsOnePath() {
        let candidates = TerminalOutputScanner.scan("See file:///Users/x/a.png")
        let paths = candidates.compactMap(\.hostPath)
        #expect(paths.count == 1)
        #expect(paths.first == "/Users/x/a.png")
        #expect(!paths.contains("//Users/x/a.png"))
    }

    @Test func scansOnlyTheTailOfVeryLargeBuffers() {
        let prefix = String(repeating: "x", count: TerminalOutputScanner.maxScanBytes)
        let text = prefix + "\nhttps://example.com/tail"
        let candidates = TerminalOutputScanner.scan(text)
        #expect(candidates.first?.detail == "https://example.com/tail")
    }

    @Test func detectsUnquotedRelativeSlashPathsAndIgnoresDates() {
        let text = """
        Modified Apps/Tentacle.iOS/Devices/RemoteTerminalViewController.swift:124
        diff --git a/docs/preview.png b/docs/preview.png
        Also check src/main.rs and README/notes.md
        Date 2026/12/06 and ratio 12/34/56 should be ignored.
        """
        let candidates = TerminalOutputScanner.scan(text, cwd: "/repo")
        let paths = candidates.compactMap(\.hostPath)
        #expect(paths.contains("Apps/Tentacle.iOS/Devices/RemoteTerminalViewController.swift"))
        #expect(paths.contains("docs/preview.png"))
        #expect(paths.contains("src/main.rs"))
        #expect(!paths.contains("2026/12/06"))
        #expect(!paths.contains("12/34/56"))
    }

    @Test func ignoresQuotedHeadersAndParameterizedSVGIsNotRaster() {
        let text = """
        "HTTP/1.1 200 OK" "Content-Type: application/json" "2026/12/06"
        diff --git a/README.md b/README.md
        Real dir path a/module.swift
        """
        let candidates = TerminalOutputScanner.scan(text, cwd: "/repo")
        let paths = candidates.compactMap(\.hostPath)
        #expect(!paths.contains("HTTP/1.1 200 OK"))
        #expect(!paths.contains("Content-Type: application/json"))
        #expect(!paths.contains("2026/12/06"))
        #expect(paths.contains("README.md"))
        #expect(paths.contains("a/module.swift"))
        #expect(!TerminalPreviewSupport.isRasterImage(contentType: "image/svg+xml; charset=utf-8", fileName: "icon.svg"))
        #expect(TerminalPreviewSupport.isRasterImage(contentType: "image/png; charset=binary", fileName: "shot"))
    }

    @Test func scansMermaidCodeBlocksAndMermaidFileExtensions() {
        let text = """
        Saved architecture to docs/arch.mmd, flow.mermaid, and README.md
        ```mermaid
        flowchart TD
          Client[iOS/macOS] --> Host[Services/Host]
        ```
        Repeated diagram:
        │ ```mermaid
        │   flowchart TD
        │     Client[iOS/macOS] --> Host[Services/Host]
        │ ```
        """
        let candidates = TerminalOutputScanner.scan(text, cwd: "/repo")
        let mermaids = candidates.filter(\.isMermaid)
        #expect(mermaids.count == 1)
        #expect(mermaids.first?.occurrences == 2)
        #expect(mermaids.first?.mermaidCode == "flowchart TD\n  Client[iOS/macOS] --> Host[Services/Host]")
        #expect(mermaids.first?.displayName == "flowchart TD")

        let paths = candidates.compactMap(\.hostPath)
        #expect(paths.contains("docs/arch.mmd"))
        #expect(paths.contains("flow.mermaid"))
        #expect(paths.contains("README.md"))
        // Diagram internals must not leak as fake host file paths.
        #expect(!paths.contains("Services/Host"))
        #expect(!paths.contains("iOS/macOS"))

        #expect(TerminalPreviewSupport.isMermaidFile(fileName: "docs/arch.mmd"))
        #expect(TerminalPreviewSupport.isMermaidFile(fileName: "flow.mermaid"))
        #expect(!TerminalPreviewSupport.isMermaidFile(fileName: "README.md"))
        #expect(TerminalPreviewSupport.isMarkdownFile(fileName: "README.md"))
        #expect(TerminalPreviewSupport.isMarkdownFile(fileName: "guide.markdown"))
    }
}
