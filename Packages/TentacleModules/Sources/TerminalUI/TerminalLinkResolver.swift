import Foundation
import SwiftTerm

/// A link or filesystem path detected in terminal output.
public enum TerminalLinkTarget: Equatable, Sendable {
    case web(URL)
    case hostFile(path: String, likelyImage: Bool)
    case mermaid(code: String)
    case external(URL)
    case unsupported(raw: String)
}

public extension TerminalLinkTarget {
    var isWeb: Bool {
        if case .web = self { return true }
        return false
    }

    var hostPath: String? {
        if case .hostFile(let path, _) = self { return path }
        return nil
    }

    var isLikelyImage: Bool {
        if case .hostFile(_, let likelyImage) = self { return likelyImage }
        return false
    }

    var isMermaid: Bool {
        if case .mermaid = self { return true }
        return false
    }

    var mermaidCode: String? {
        if case .mermaid(let code) = self { return code }
        return nil
    }

    var displayName: String {
        switch self {
        case .web(let url), .external(let url):
            return url.host ?? url.absoluteString
        case .hostFile(let path, _):
            let name = (path as NSString).lastPathComponent
            return name.isEmpty || name == "." || name == ".." ? path : name
        case .mermaid(let code):
            return TranscriptHighlighter.mermaidSummary(for: code)
        case .unsupported(let raw):
            return raw
        }
    }

    var detail: String {
        switch self {
        case .web(let url), .external(let url):
            return url.absoluteString
        case .hostFile(let path, _):
            return path
        case .mermaid(let code):
            return code
        case .unsupported(let raw):
            return raw
        }
    }
}

/// A preview request produced from a tap on terminal output. `id` makes it
/// directly usable as a SwiftUI `.sheet(item:)` value.
public struct TerminalPreviewRequest: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let rawLink: String
    public let target: TerminalLinkTarget
    public let cwd: String
    public let isExplicit: Bool

    public init(
        id: UUID = UUID(),
        rawLink: String,
        target: TerminalLinkTarget,
        cwd: String,
        isExplicit: Bool
    ) {
        self.id = id
        self.rawLink = rawLink
        self.target = target
        self.cwd = cwd
        self.isExplicit = isExplicit
    }
}

public enum TerminalLinkResolver {
    /// Raster formats that the native image viewer can decode. SVG is left out
    /// so it routes through QuickLook/WebView instead of UIImage/NSImage.
    public static let likelyImageExtensions: Set<String> = [
        "apng", "avif", "bmp", "gif", "heic", "heif", "ico",
        "jfif", "jpe", "jpeg", "jpg", "png", "tif", "tiff", "webp",
    ]

    private static let externalNoSlashSchemes: Set<String> = ["mailto", "tel", "sms"]
    private static let blockedSchemes: Set<String> = ["javascript", "data", "vbscript"]

    public static func resolve(_ request: TerminalLinkRequest, cwd: String) -> TerminalPreviewRequest {
        TerminalPreviewRequest(
            rawLink: request.link,
            target: classify(request.link, isExplicit: request.isExplicit),
            cwd: cwd,
            isExplicit: request.isExplicit
        )
    }

    /// Classifies a link exactly as SwiftTerm reported it, or a candidate
    /// produced by `TerminalOutputScanner`.
    public static func classify(_ raw: String, isExplicit: Bool = false) -> TerminalLinkTarget {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .unsupported(raw: raw) }
        var candidate = trimOuterQuotes(trimmed)
        if !isExplicit {
            let trimmedPunct = trimTrailingPunctuation(candidate)
            let unquoted = trimOuterQuotes(trimmedPunct)
            if unquoted != trimmedPunct {
                candidate = unquoted
            }
        }
        guard !candidate.isEmpty else { return .unsupported(raw: raw) }
        let lower = candidate.lowercased()

        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            if !isExplicit {
                candidate = trimTrailingPunctuation(candidate)
            }
            guard let url = URL(string: candidate),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "https" || (scheme == "http" && isLoopbackURL(url)),
                  url.user == nil, url.password == nil,
                  url.host != nil else {
                return .unsupported(raw: raw)
            }
            return .web(url)
        }

        if lower.hasPrefix("file://") {
            if !isExplicit {
                candidate = trimTrailingPunctuation(candidate)
            }
            guard let rawPath = filePath(from: candidate) else { return .unsupported(raw: raw) }
            let path = stripLineSuffix(rawPath)
            guard !path.isEmpty else { return .unsupported(raw: raw) }
            return .hostFile(path: path, likelyImage: isLikelyImagePath(path))
        }

        if let scheme = schemePrefix(candidate) {
            guard !blockedSchemes.contains(scheme) else { return .unsupported(raw: raw) }
            let remainder = candidate.dropFirst(scheme.count)
            if remainder.hasPrefix("://") || externalNoSlashSchemes.contains(scheme) {
                if !isExplicit {
                    candidate = trimTrailingPunctuation(candidate)
                }
                guard let url = URL(string: candidate) else { return .unsupported(raw: raw) }
                return .external(url)
            }
        }

        if !isExplicit {
            candidate = trimTrailingPunctuation(candidate)
        }
        let path = stripLineSuffix(candidate)
        guard !path.isEmpty else { return .unsupported(raw: raw) }
        return .hostFile(path: path, likelyImage: isLikelyImagePath(path))
    }

    public static func isLikelyImagePath(_ path: String) -> Bool {
        likelyImageExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    /// Detects image URLs by path extension. Extensionless image responses still
    /// render through WKWebView, which displays them natively.
    public static func isLikelyImageURL(_ url: URL) -> Bool {
        likelyImageExtensions.contains((url.path as NSString).pathExtension.lowercased())
    }

    public static func isLoopbackURL(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        return host == "localhost" || host == "127.0.0.1" || host == "0.0.0.0" || host == "::1" || host == "[::1]"
    }

    private static func trimOuterQuotes(_ value: String) -> String {
        guard value.count >= 2, let first = value.first, let last = value.last else { return value }
        let pairs: [Character: Character] = [
            "'": "'", "\"": "\"", "`": "`", "“": "”", "‘": "’",
        ]
        guard let expected = pairs[first], last == expected else { return value }
        return String(value.dropFirst().dropLast())
    }

    private static func trimTrailingPunctuation(_ value: String) -> String {
        var result = value
        let punctuation: Set<Character> = [".", ",", ";", ":", "!", "?"]
        var changed = true
        while changed {
            changed = false
            while let last = result.last, punctuation.contains(last) {
                result.removeLast()
                changed = true
            }
            while let last = result.last, ")]}>".contains(last) {
                let opening: Character = last == ")" ? "(" : last == "]" ? "[" : last == "}" ? "{" : "<"
                let closes = result.reduce(into: 0) { count, character in
                    if character == last { count += 1 }
                }
                let opens = result.reduce(into: 0) { count, character in
                    if character == opening { count += 1 }
                }
                guard closes > opens else { break }
                result.removeLast()
                changed = true
            }
        }
        return result
    }

    private static let lineSuffixRegex = try? NSRegularExpression(pattern: #":\d+(?::\d+)?$"#)

    private static func stripLineSuffix(_ value: String) -> String {
        guard let regex = lineSuffixRegex else { return value }
        let ns = value as NSString
        guard let match = regex.firstMatch(in: value, range: NSRange(location: 0, length: ns.length)) else {
            return value
        }
        return ns.substring(to: match.range.location)
    }

    private static func schemePrefix(_ value: String) -> String? {
        guard let colon = value.firstIndex(of: ":") else { return nil }
        let prefix = value[..<colon]
        guard !prefix.isEmpty, prefix.allSatisfy({ character in
            character.isASCII && (character.isLetter || character.isNumber || character == "+" || character == "-" || character == ".")
        }) else {
            return nil
        }
        return prefix.lowercased()
    }

    private static func filePath(from value: String) -> String? {
        let prefix = "file://"
        guard value.lowercased().hasPrefix(prefix), value.count > prefix.count else { return nil }
        var rest = value.dropFirst(prefix.count)
        if let cut = rest.firstIndex(where: { $0 == "#" || $0 == "?" }) {
            rest = rest[..<cut]
        }
        let path: Substring
        if rest.hasPrefix("/") {
            path = rest
        } else if let slash = rest.firstIndex(of: "/") {
            path = rest[slash...]
        } else {
            return nil
        }
        guard !path.isEmpty else { return nil }
        return String(path).removingPercentEncoding ?? String(path)
    }
}
