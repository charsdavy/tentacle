import Foundation

/// A deduplicated link/path found in terminal output.
public struct TerminalPreviewCandidate: Identifiable, Equatable, Sendable {
    public let id: String
    public let target: TerminalLinkTarget
    public let occurrences: Int

    public init(id: String, target: TerminalLinkTarget, occurrences: Int) {
        self.id = id
        self.target = target
        self.occurrences = occurrences
    }

    public var displayName: String { target.displayName }
    public var detail: String { target.detail }
    public var isWeb: Bool { target.isWeb }
    public var hostPath: String? { target.hostPath }
    public var isLikelyImage: Bool { target.isLikelyImage }
    public var isMermaid: Bool { target.isMermaid }
    public var mermaidCode: String? { target.mermaidCode }
}

/// Scans plain terminal text (ANSI already stripped) for web links and file
/// candidates. It never touches the network or the filesystem; the caller
/// validates file candidates against the host before showing them.
public enum TerminalOutputScanner {
    public static let maxScanBytes = 2 << 20
    public static let defaultLimit = 200
    private static let maxHostPathBytes = 4096

    public static let knownFileExtensions: Set<String> = [
        "apng", "avif", "bash", "bmp", "c", "cc", "cpp", "css", "csv", "doc",
        "docx", "gif", "go", "gz", "h", "heic", "heif", "hpp", "htm", "html",
        "ico", "java", "jfif", "jpe", "jpeg", "jpg", "js", "json", "jsx",
        "key", "kt", "log", "m", "markdown", "md", "mermaid", "mm", "mmd", "mov", "mp3", "mp4",
        "numbers", "pages", "pdf", "png", "ppt", "pptx", "py", "rb", "rs",
        "sh", "svg", "swift", "tar", "tif", "tiff", "toml", "ts", "tsx",
        "txt", "usdz", "wav", "webp", "xls", "xlsx", "xml", "yaml", "yml", "zsh",
    ]

    private static let quotedPattern = #"(?:"([^"\n]{1,2048})"|'([^'\n]{1,2048})'|`([^`\n]{1,2048})`)"#
    private static let fileURLPattern = #"(?i)file://[^\s"'`<>|]+"#
    private static let pathTokenPattern = #"(?<![\w])(?:~|\.{1,2})?/[^\s"'`<>|]+"#
    // Unquoted relative paths with at least one directory segment, such as
    // `Apps/Tentacle.iOS/Devices/RemoteTerminalViewController.swift` or `docs/shot.png:42`.
    private static let relativeSlashPathPattern = #"(?<![\w./~:-])(?:[A-Za-z0-9._-]+/)+[A-Za-z0-9._-]+(?::\d+(?::\d+)?)?"#

    private static let fileURLRegex = try? NSRegularExpression(pattern: fileURLPattern)
    private static let quotedRegex = try? NSRegularExpression(pattern: quotedPattern)
    private static let pathTokenRegex = try? NSRegularExpression(pattern: pathTokenPattern)
    private static let relativeSlashPathRegex = try? NSRegularExpression(pattern: relativeSlashPathPattern)
    private static let bareFileRegex: NSRegularExpression? = {
        let extensions = knownFileExtensions.sorted().joined(separator: "|")
        return try? NSRegularExpression(pattern: #"(?i)(?<![\w./-])[\w.~-]+\.(?:"# + extensions + #")(?![\w.-])"#)
    }()
    private static let lineSuffixRegex = try? NSRegularExpression(pattern: #":\d+(?::\d+)?$"#)

    public static func scan(
        _ text: String,
        cwd: String = "",
        limit: Int = defaultLimit
    ) -> [TerminalPreviewCandidate] {
        guard limit > 0 else { return [] }
        let text = truncated(text)
        guard !text.isEmpty else { return [] }
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        var detections: [Detection] = []
        var excluded = IndexSet()

        func isExcluded(_ range: NSRange) -> Bool {
            guard range.location != NSNotFound, range.length > 0 else { return false }
            let upper = range.location + range.length
            return excluded.intersects(integersIn: range.location..<upper)
        }

        func markExcluded(_ range: NSRange) {
            guard range.location != NSNotFound, range.length > 0 else { return }
            excluded.insert(integersIn: range.location..<(range.location + range.length))
        }

        // Fenced Mermaid diagram blocks first; exclude their source range from
        // link/path matching so diagram syntax is not misread as file paths.
        for block in TranscriptHighlighter.extractMermaidBlocks(from: text) {
            if append(.mermaid(code: block.code), range: block.range, to: &detections) {
                markExcluded(block.range)
            }
        }

        // Web links first; their ranges must not be re-read as path tokens.
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            for result in detector.matches(in: text, range: fullRange) {
                guard !isExcluded(result.range),
                      let range = Range(result.range, in: text) else { continue }
                let rawMatched = String(text[range])
                let lowerRaw = rawMatched.lowercased()
                let hasExplicitScheme = lowerRaw.hasPrefix("http://")
                    || lowerRaw.hasPrefix("https://")
                    || lowerRaw.hasPrefix("mailto:")
                    || lowerRaw.hasPrefix("tel:")
                    || lowerRaw.hasPrefix("sms:")
                    || lowerRaw.hasPrefix("www.")
                if !hasExplicitScheme {
                    let precededByPathChar: Bool = {
                        guard range.lowerBound > text.startIndex else { return false }
                        let prev = text[text.index(before: range.lowerBound)]
                        return prev == "/" || prev == "." || prev == "~"
                    }()
                    let ext = (rawMatched as NSString).pathExtension.lowercased()
                    if precededByPathChar || knownFileExtensions.contains(ext) {
                        continue
                    }
                }
                markExcluded(result.range)
                let target: TerminalLinkTarget
                if let url = result.url {
                    target = TerminalLinkResolver.classify(url.absoluteString)
                } else {
                    target = TerminalLinkResolver.classify(rawMatched)
                }
                append(target, range: result.range, to: &detections)
            }
        }

        // file:// URLs must win over the path regex, which would otherwise see
        // the leading `//` as a network path.
        if let regex = fileURLRegex {
            for result in regex.matches(in: text, range: fullRange) {
                guard !isExcluded(result.range),
                      let range = Range(result.range, in: text) else { continue }
                let target = TerminalLinkResolver.classify(String(text[range]))
                if append(target, range: result.range, to: &detections) {
                    markExcluded(result.range)
                }
            }
        }

        // Quoted strings can contain spaces, which the path regex cannot span.
        if let regex = quotedRegex {
            for result in regex.matches(in: text, range: fullRange) {
                let capture = firstCapture(in: result)
                guard capture.location != NSNotFound,
                      !isExcluded(capture),
                      let range = Range(capture, in: text) else { continue }
                let value = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard looksLikePathOrLink(value) else { continue }
                let target = TerminalLinkResolver.classify(value)
                if append(target, range: result.range, to: &detections) {
                    markExcluded(result.range)
                }
            }
        }

        // Absolute, home-relative, and explicitly relative paths.
        if let regex = pathTokenRegex {
            for result in regex.matches(in: text, range: fullRange) {
                guard !isExcluded(result.range),
                      let range = Range(result.range, in: text) else { continue }
                let target = TerminalLinkResolver.classify(String(text[range]))
                if append(target, range: result.range, to: &detections) {
                    markExcluded(result.range)
                }
            }
        }

        // Unquoted multi-segment relative paths (e.g. `src/main.rs`, `docs/diagram.png`).
        if let regex = relativeSlashPathRegex {
            for result in regex.matches(in: text, range: fullRange) {
                guard !isExcluded(result.range),
                      let range = Range(result.range, in: text) else { continue }
                var raw = String(text[range])
                let inGitDiffHeader = isGitDiffHeaderContext(text: text, matchRange: range)
                if inGitDiffHeader, raw.hasPrefix("a/") || raw.hasPrefix("b/") {
                    raw = String(raw.dropFirst(2))
                }
                guard looksLikeRelativeSlashFilePath(raw, allowSingleSegment: inGitDiffHeader) else { continue }
                let target = TerminalLinkResolver.classify(raw)
                if append(target, range: result.range, to: &detections) {
                    markExcluded(result.range)
                }
            }
        }

        // Bare filenames such as `screenshot.png` or `README.md`.
        if let regex = bareFileRegex {
            for result in regex.matches(in: text, range: fullRange) {
                guard !isExcluded(result.range),
                      let range = Range(result.range, in: text) else { continue }
                let target = TerminalLinkResolver.classify(String(text[range]))
                append(target, range: result.range, to: &detections)
            }
        }

        return collapse(detections, cwd: cwd, limit: limit)
    }

    private static func isGitDiffHeaderContext(text: String, matchRange: Range<String.Index>) -> Bool {
        let lineStart = text[..<matchRange.lowerBound].lastIndex(of: "\n").map { text.index(after: $0) } ?? text.startIndex
        let prefix = text[lineStart..<matchRange.lowerBound]
        return prefix.hasPrefix("diff --git ") || prefix == "--- " || prefix == "+++ "
    }

    @discardableResult
    private static func append(
        _ target: TerminalLinkTarget,
        range: NSRange,
        to detections: inout [Detection]
    ) -> Bool {
        switch target {
        case .web:
            detections.append(Detection(target: target, range: range))
            return true
        case .hostFile(let path, _):
            guard !path.isEmpty,
                  path.utf8.count <= maxHostPathBytes,
                  !path.contains("\0") else {
                return false
            }
            detections.append(Detection(target: target, range: range))
            return true
        case .mermaid(let code):
            guard !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return false
            }
            detections.append(Detection(target: target, range: range))
            return true
        case .external, .unsupported:
            return false
        }
    }

    private static func firstCapture(in result: NSTextCheckingResult) -> NSRange {
        for index in 1..<result.numberOfRanges {
            let range = result.range(at: index)
            if range.location != NSNotFound { return range }
        }
        return NSRange(location: NSNotFound, length: 0)
    }

    private static func stripLineSuffixFast(_ value: String) -> String {
        guard let regex = lineSuffixRegex else { return value }
        let ns = value as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let match = regex.firstMatch(in: value, range: range) else { return value }
        return ns.substring(to: match.range.location)
    }

    private static func looksLikeRelativeSlashFilePath(_ value: String, allowSingleSegment: Bool = false) -> Bool {
        guard !value.isEmpty else { return false }
        if !allowSingleSegment && !value.contains("/") { return false }
        let stripped = stripLineSuffixFast(value)
        let last = (stripped as NSString).lastPathComponent
        guard !last.isEmpty, last != ".", last != ".." else { return false }
        // Avoid date/ratio tokens like `12/06` or `2026/12/06`.
        let segments = stripped.split(separator: "/")
        if segments.allSatisfy({ $0.allSatisfy(\.isNumber) }) {
            return false
        }
        let ext = (last as NSString).pathExtension.lowercased()
        if !ext.isEmpty {
            return true
        }
        return allowSingleSegment || segments.count >= 2
    }

    private static func looksLikePathOrLink(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= maxHostPathBytes, !value.contains("\0") else { return false }
        let lower = value.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("file://") {
            return !value.contains(where: \.isWhitespace)
        }
        if value.hasPrefix("/") || value.hasPrefix("~/") || value.hasPrefix("./") || value.hasPrefix("../") {
            return true
        }
        let ext = (value as NSString).pathExtension.lowercased()
        if !ext.isEmpty && knownFileExtensions.contains(ext) {
            return true
        }
        // Quoted relative paths with `/` must not look like prose, HTTP headers, MIME types, or dates.
        if value.contains("/") {
            if value.contains(": ") || lower.hasPrefix("http/") || value.contains("://") {
                return false
            }
            let segments = value.split(separator: "/")
            if segments.count < 2 || segments.allSatisfy({ $0.allSatisfy(\.isNumber) }) {
                return false
            }
            let last = String(segments.last ?? "")
            let lastExt = (last as NSString).pathExtension.lowercased()
            if !lastExt.isEmpty && lastExt.allSatisfy({ $0.isLetter || $0.isNumber }) {
                return true
            }
            // Allow extensionless paths without spaces (e.g. `docs/Makefile`), reject multi-word prose.
            return !value.contains(" ") && segments.count >= 2 && last.rangeOfCharacter(from: .alphanumerics) != nil
        }
        return false
    }

    private static func truncated(_ text: String) -> String {
        guard text.utf8.count > maxScanBytes else { return text }
        let suffix = text.utf8.suffix(maxScanBytes)
        var result = String(decoding: suffix, as: UTF8.self)
        if let newline = result.firstIndex(of: "\n") {
            result = String(result[result.index(after: newline)...])
        }
        return result
    }

    private static func collapse(
        _ detections: [Detection],
        cwd: String,
        limit: Int
    ) -> [TerminalPreviewCandidate] {
        var entries: [String: Entry] = [:]
        for detection in detections {
            guard let key = dedupKey(for: detection.target, cwd: cwd) else { continue }
            var entry = entries[key] ?? Entry(target: detection.target, count: 0, last: 0)
            entry.count += 1
            entry.last = max(entry.last, NSMaxRange(detection.range))
            entries[key] = entry
        }
        return entries
            .map { (key: $0.key, entry: $0.value) }
            .sorted { $0.entry.last > $1.entry.last }
            .prefix(limit)
            .map { TerminalPreviewCandidate(id: $0.key, target: $0.entry.target, occurrences: $0.entry.count) }
    }

    private static func dedupKey(for target: TerminalLinkTarget, cwd: String) -> String? {
        switch target {
        case .web(let url):
            return "web:" + url.absoluteString
        case .hostFile(let path, _):
            return "file:" + normalizedPath(path, cwd: cwd)
        case .mermaid(let code):
            return "mermaid:" + code.trimmingCharacters(in: .whitespacesAndNewlines)
        case .external, .unsupported:
            return nil
        }
    }

    private static func normalizedPath(_ path: String, cwd: String) -> String {
        if path.hasPrefix("~") { return path }
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path).standardizedFileURL.path
        }
        guard !cwd.isEmpty else { return path }
        let joined = (cwd as NSString).appendingPathComponent(path)
        return URL(fileURLWithPath: joined).standardizedFileURL.path
    }

    private struct Detection {
        let target: TerminalLinkTarget
        let range: NSRange
    }

    private struct Entry {
        let target: TerminalLinkTarget
        var count: Int
        var last: Int
    }
}
