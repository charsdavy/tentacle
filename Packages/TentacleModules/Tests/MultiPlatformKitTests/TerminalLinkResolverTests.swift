import Foundation
import Testing
import SwiftTerm
import TerminalUI

struct TerminalLinkResolverTests {
    private func webURL(_ target: TerminalLinkTarget) -> URL? {
        if case .web(let url) = target { return url }
        return nil
    }

    private func hostFile(_ target: TerminalLinkTarget) -> (path: String, likelyImage: Bool)? {
        if case .hostFile(let path, let likelyImage) = target {
            return (path, likelyImage)
        }
        return nil
    }

    private func externalURL(_ target: TerminalLinkTarget) -> URL? {
        if case .external(let url) = target { return url }
        return nil
    }

    @Test func classifiesImplicitWebLinksAndTrimsPunctuation() {
        let target = TerminalLinkResolver.classify("https://example.com/a).,")
        #expect(webURL(target)?.path == "/a")
    }

    @Test func keepsBalancedParenthesesInWebLinks() {
        let target = TerminalLinkResolver.classify("https://example.com/a(b)")
        #expect(webURL(target)?.path == "/a(b)")
    }

    @Test func explicitLinksKeepTheirTargetPunctuation() {
        let target = TerminalLinkResolver.classify("https://example.com/a)", isExplicit: true)
        #expect(webURL(target)?.path == "/a)")
    }

    @Test func classifiesFileURLsAndDecodesSpaces() {
        let target = TerminalLinkResolver.classify("file:///Users/x/a%20b.PNG")
        let file = hostFile(target)
        #expect(file?.path == "/Users/x/a b.PNG")
        #expect(file?.likelyImage == true)
    }

    @Test func fileURLFragmentsAndQueriesAreNotPartOfThePath() {
        let target = TerminalLinkResolver.classify("file:///Users/x/a.png#L12")
        #expect(hostFile(target)?.path == "/Users/x/a.png")
    }

    @Test func stripsLineAndColumnSuffixesFromPaths() {
        let target = TerminalLinkResolver.classify("/Users/x/a.png:12:3")
        let file = hostFile(target)
        #expect(file?.path == "/Users/x/a.png")
        #expect(file?.likelyImage == true)

        let source = TerminalLinkResolver.classify("src/main.swift:42")
        #expect(hostFile(source)?.path == "src/main.swift")
        #expect(hostFile(source)?.likelyImage == false)
    }

    @Test func classifiesHomeAndRelativePaths() {
        #expect(hostFile(TerminalLinkResolver.classify("~/Pictures/a.HEIC"))?.path == "~/Pictures/a.HEIC")
        #expect(hostFile(TerminalLinkResolver.classify("~/Pictures/a.HEIC"))?.likelyImage == true)
        #expect(hostFile(TerminalLinkResolver.classify("./assets/logo.webp"))?.path == "./assets/logo.webp")
        #expect(hostFile(TerminalLinkResolver.classify("../README.md"))?.path == "../README.md")
    }

    @Test func trimsMatchingQuotesFromPaths() {
        let target = TerminalLinkResolver.classify("\"/Users/x/My File.png\"")
        #expect(hostFile(target)?.path == "/Users/x/My File.png")
        #expect(hostFile(target)?.likelyImage == true)
    }

    @Test func keepsBalancedParenthesesInPaths() {
        let target = TerminalLinkResolver.classify("foo(1).png")
        #expect(hostFile(target)?.path == "foo(1).png")
    }

    @Test func classifiesExternalSchemes() {
        #expect(externalURL(TerminalLinkResolver.classify("mailto:a@example.com"))?.scheme == "mailto")
        #expect(externalURL(TerminalLinkResolver.classify("vscode://file/Users/x"))?.scheme == "vscode")
        #expect(externalURL(TerminalLinkResolver.classify("ssh://user@host"))?.scheme == "ssh")
    }

    @Test func blocksActiveSchemes() {
        if case .unsupported = TerminalLinkResolver.classify("javascript:alert(1)") {
        } else {
            Issue.record("javascript: must be unsupported")
        }
        if case .unsupported = TerminalLinkResolver.classify("data:text/plain,hello") {
        } else {
            Issue.record("data: must be unsupported")
        }
    }

    @Test func colonInRelativePathIsNotAScheme() {
        #expect(hostFile(TerminalLinkResolver.classify("foo:bar.txt"))?.path == "foo:bar.txt")
    }

    @Test func emptyInputIsUnsupported() {
        if case .unsupported = TerminalLinkResolver.classify("   ") {
        } else {
            Issue.record("empty input must be unsupported")
        }
    }

    @Test func detectsImageURLsAndLoopbackHosts() {
        #expect(TerminalLinkResolver.isLikelyImageURL(URL(string: "https://example.com/a.PNG?q=1")!))
        #expect(!TerminalLinkResolver.isLikelyImageURL(URL(string: "https://example.com/page")!))
        #expect(TerminalLinkResolver.isLoopbackURL(URL(string: "http://localhost:3000")!))
        #expect(TerminalLinkResolver.isLoopbackURL(URL(string: "http://127.0.0.1:3000")!))
        #expect(TerminalLinkResolver.isLoopbackURL(URL(string: "http://[::1]:3000")!))
        #expect(!TerminalLinkResolver.isLoopbackURL(URL(string: "https://example.com")!))
    }

    @Test func resolveReturnsContextForThePreviewSheet() {
        let request = TerminalLinkRequest(link: "file:///tmp/a.png", params: [:], isExplicit: true)
        let preview = TerminalLinkResolver.resolve(request, cwd: "/tmp")
        #expect(preview.rawLink == "file:///tmp/a.png")
        #expect(preview.cwd == "/tmp")
        #expect(preview.isExplicit)
        #expect(hostFile(preview.target)?.path == "/tmp/a.png")
    }
}
