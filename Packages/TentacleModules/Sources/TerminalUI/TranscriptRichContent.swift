import Foundation

public enum TranscriptBlock: Equatable, Sendable {
    case markdown(String)
    case code(language: String?, code: String)
    case mermaid(String)
}

public enum MarkdownElement: Equatable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case bulletItem(indent: Int, text: String)
    case orderedItem(indent: Int, number: String, text: String)
    case blockquote(String)
    case horizontalRule
    case table(headers: [String], rows: [[String]])
}

public enum TranscriptHighlighter {
    public enum Kind: Equatable, Sendable {
        case plain
        case keyword
        case string
        case comment
        case number
    }

    public struct Run: Equatable, Sendable {
        public let text: String
        public let kind: Kind

        public init(text: String, kind: Kind) {
            self.text = text
            self.kind = kind
        }
    }

    public struct DetectedMermaidBlock: Equatable, Sendable {
        public let code: String
        public let range: NSRange

        public init(code: String, range: NSRange) {
            self.code = code
            self.range = range
        }
    }

    public static func blocks(from text: String) -> [TranscriptBlock] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var blocks: [TranscriptBlock] = []
        var markdownLines: [String] = []
        var codeLines: [String] = []
        var language: String?
        var fenceChar: Character?
        var fenceLength = 0

        func flushMarkdown() {
            let joined = markdownLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                blocks.append(.markdown(joined))
            }
            markdownLines.removeAll(keepingCapacity: true)
        }

        func flushCode() {
            let rawCode = codeLines.joined(separator: "\n")
            if isMermaidLanguage(language) {
                let cleaned = dedent(rawCode).trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    blocks.append(.mermaid(cleaned))
                }
            } else {
                blocks.append(.code(language: language, code: rawCode))
            }
            codeLines.removeAll(keepingCapacity: true)
            language = nil
            fenceChar = nil
            fenceLength = 0
        }

        for line in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let value = String(line)
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            if let openChar = fenceChar {
                if isClosingFence(trimmed, char: openChar, minLength: fenceLength) {
                    flushCode()
                } else {
                    codeLines.append(value)
                }
                continue
            }
            if let opening = parseOpeningFence(trimmed) {
                flushMarkdown()
                fenceChar = opening.char
                fenceLength = opening.length
                language = opening.language
                continue
            }
            markdownLines.append(value)
        }
        if fenceChar != nil {
            flushCode()
        } else {
            flushMarkdown()
        }
        return blocks
    }

    /// Extracts fenced `mermaid` / `mmd` blocks from raw terminal output,
    /// stripping optional terminal box-drawing prefixes (such as `│ `) and
    /// common indentation while preserving the source NSRange in `text`.
    public static func extractMermaidBlocks(from text: String) -> [DetectedMermaidBlock] {
        guard !text.isEmpty else { return [] }
        let nsText = text as NSString
        let totalLength = nsText.length
        var results: [DetectedMermaidBlock] = []

        var offset = 0
        var inMermaid = false
        var fenceChar: Character = "`"
        var fenceLength = 3
        var blockStart = 0
        var lines: [String] = []
        var prefixStyle: String = ""

        while offset < totalLength {
            var lineStart = 0
            var lineEnd = 0
            var contentsEnd = 0
            nsText.getLineStart(&lineStart, end: &lineEnd, contentsEnd: &contentsEnd, for: NSRange(location: offset, length: 0))
            let line = nsText.substring(with: NSRange(location: lineStart, length: contentsEnd - lineStart))
            offset = max(lineEnd, offset + 1)

            let stripped = stripTerminalGutter(line)
            let trimmed = stripped.content.trimmingCharacters(in: .whitespaces)

            if inMermaid {
                if isClosingFence(trimmed, char: fenceChar, minLength: fenceLength) {
                    let rawCode = lines.joined(separator: "\n")
                    let cleaned = dedent(rawCode).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty {
                        results.append(DetectedMermaidBlock(
                            code: cleaned,
                            range: NSRange(location: blockStart, length: max(0, lineEnd - blockStart))
                        ))
                    }
                    inMermaid = false
                    lines.removeAll(keepingCapacity: true)
                    prefixStyle = ""
                } else {
                    if !prefixStyle.isEmpty, stripped.prefix == prefixStyle {
                        lines.append(stripped.content)
                    } else if prefixStyle.isEmpty {
                        lines.append(line)
                    } else {
                        lines.append(stripped.content)
                    }
                }
                continue
            }

            if let opening = parseOpeningFence(trimmed), isMermaidLanguage(opening.language) {
                inMermaid = true
                fenceChar = opening.char
                fenceLength = opening.length
                blockStart = lineStart
                prefixStyle = stripped.prefix
                lines.removeAll(keepingCapacity: true)
            }
        }

        return results
    }

    public static func mermaidSummary(for code: String) -> String {
        let lines = code.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }

        var inFrontmatter = false
        for (index, line) in lines.enumerated() {
            if index == 0, line == "---" {
                inFrontmatter = true
                continue
            }
            if inFrontmatter {
                if line == "---" {
                    inFrontmatter = false
                } else if line.lowercased().hasPrefix("title:") {
                    let title = line.dropFirst("title:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !title.isEmpty {
                        return title
                    }
                }
                continue
            }
            if line.isEmpty || line.hasPrefix("%%") {
                continue
            }
            return String(line.prefix(64))
        }
        return "Mermaid"
    }

    /// Parses a Markdown section (already separated from fenced code/mermaid
    /// blocks) into structured elements for rich display in transcripts and
    /// `.md` file previews.
    public static func markdownElements(from text: String) -> [MarkdownElement] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var elements: [MarkdownElement] = []
        var paragraphBuffer: [String] = []
        var quoteBuffer: [String] = []
        var index = 0

        func flushParagraph() {
            let joined = paragraphBuffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                elements.append(.paragraph(joined))
            }
            paragraphBuffer.removeAll(keepingCapacity: true)
        }

        func flushQuote() {
            let joined = quoteBuffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                elements.append(.blockquote(joined))
            }
            quoteBuffer.removeAll(keepingCapacity: true)
        }

        while index < lines.count {
            let rawLine = lines[index]
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                flushParagraph()
                flushQuote()
                index += 1
                continue
            }

            if isHorizontalRule(trimmed) {
                flushParagraph()
                flushQuote()
                elements.append(.horizontalRule)
                index += 1
                continue
            }

            if let heading = parseHeading(trimmed) {
                flushParagraph()
                flushQuote()
                elements.append(.heading(level: heading.level, text: heading.text))
                index += 1
                continue
            }

            if trimmed.hasPrefix(">") {
                flushParagraph()
                var content = String(trimmed.dropFirst())
                if content.hasPrefix(" ") { content.removeFirst() }
                quoteBuffer.append(content)
                index += 1
                continue
            } else if !quoteBuffer.isEmpty {
                flushQuote()
            }

            if index + 1 < lines.count,
               let headers = parseTableRow(trimmed),
               isTableSeparator(lines[index + 1].trimmingCharacters(in: .whitespaces), expectedColumns: headers.count) {
                flushParagraph()
                var rows: [[String]] = []
                index += 2
                while index < lines.count {
                    let rowTrimmed = lines[index].trimmingCharacters(in: .whitespaces)
                    guard !rowTrimmed.isEmpty, let cells = parseTableRow(rowTrimmed) else { break }
                    rows.append(cells)
                    index += 1
                }
                elements.append(.table(headers: headers, rows: rows))
                continue
            }

            if let bullet = parseBulletItem(rawLine) {
                flushParagraph()
                elements.append(.bulletItem(indent: bullet.indent, text: bullet.text))
                index += 1
                continue
            }

            if let ordered = parseOrderedItem(rawLine) {
                flushParagraph()
                elements.append(.orderedItem(indent: ordered.indent, number: ordered.number, text: ordered.text))
                index += 1
                continue
            }

            paragraphBuffer.append(rawLine)
            index += 1
        }

        flushParagraph()
        flushQuote()
        return elements
    }

    public static func markdownAttributed(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }

    public static func highlight(_ code: String, language: String?) -> [Run] {
        let normalized = normalizeLanguage(language)
        let keywords = keywordSet(for: normalized)
        let hashComments = ["python", "shell", "ruby", "yaml", "toml"].contains(normalized)
        let characters = Array(code)
        var runs: [Run] = []
        var plain = ""
        var index = 0

        func flushPlain() {
            if !plain.isEmpty {
                runs.append(Run(text: plain, kind: .plain))
                plain.removeAll(keepingCapacity: true)
            }
        }

        func append(_ text: String, kind: Kind) {
            flushPlain()
            if let last = runs.last, last.kind == kind {
                runs[runs.count - 1] = Run(text: last.text + text, kind: kind)
            } else {
                runs.append(Run(text: text, kind: kind))
            }
        }

        while index < characters.count {
            let char = characters[index]
            let next = index + 1 < characters.count ? characters[index + 1] : nil

            if char == "/", next == "/" {
                let start = index
                while index < characters.count, characters[index] != "\n" {
                    index += 1
                }
                append(String(characters[start..<index]), kind: .comment)
                continue
            }
            if char == "/", next == "*" {
                let start = index
                index += 2
                while index + 1 < characters.count, !(characters[index] == "*" && characters[index + 1] == "/") {
                    index += 1
                }
                index = min(characters.count, index + 2)
                append(String(characters[start..<index]), kind: .comment)
                continue
            }
            if char == "#", hashComments {
                let start = index
                while index < characters.count, characters[index] != "\n" {
                    index += 1
                }
                append(String(characters[start..<index]), kind: .comment)
                continue
            }
            if char == "\"" || char == "'" || char == "`" {
                let quote = char
                let start = index
                index += 1
                while index < characters.count {
                    let current = characters[index]
                    if current == "\\", index + 1 < characters.count {
                        index += 2
                        continue
                    }
                    index += 1
                    if current == quote {
                        break
                    }
                }
                append(String(characters[start..<index]), kind: .string)
                continue
            }
            if char.isNumber {
                let start = index
                index += 1
                while index < characters.count {
                    let current = characters[index]
                    if current.isNumber || current == "." || current == "x" || current == "X"
                        || (current.isLetter && current.isHexDigit) {
                        index += 1
                    } else {
                        break
                    }
                }
                append(String(characters[start..<index]), kind: .number)
                continue
            }
            if char.isLetter || char == "_" {
                let start = index
                index += 1
                while index < characters.count, characters[index].isLetter || characters[index].isNumber || characters[index] == "_" {
                    index += 1
                }
                let word = String(characters[start..<index])
                if keywords.contains(word) {
                    append(word, kind: .keyword)
                } else {
                    plain += word
                }
                continue
            }
            plain.append(char)
            index += 1
        }
        flushPlain()
        return runs
    }

    public static func mermaidHTML(code: String, dark: Bool, inline: Bool = false) -> String {
        let escaped = code
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let background = dark ? "#00000000" : "#FFFFFF00"
        let foreground = dark ? "#E6E6E6" : "#1C1C1E"
        let viewport = inline
            ? "width=device-width, initial-scale=1, user-scalable=no"
            : "width=device-width, initial-scale=1, maximum-scale=5, user-scalable=yes"
        let padding = inline ? "10px 8px" : "20px 16px"
        let bodyOverflow = inline ? "overflow: hidden;" : "overflow: auto;"
        return """
        <!doctype html>
        <html>
        <head>
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:; base-uri 'none'; form-action 'none'">
        <meta name="viewport" content="\(viewport)">
        <style>
        * { box-sizing: border-box; }
        html, body { margin: 0; padding: 0; background: \(background); color: \(foreground); font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif; \(bodyOverflow) }
        body { padding: \(padding); }
        pre.mermaid { margin: 0; white-space: pre-wrap; word-break: break-word; font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 12px; line-height: 1.45; }
        pre.mermaid[data-processed="true"] { white-space: normal; display: flex; justify-content: center; align-items: flex-start; }
        pre.mermaid.mermaid-error { white-space: pre-wrap; display: block; opacity: 0.82; }
        .mermaid svg { max-width: 100%; height: auto; display: block; margin: 0 auto; }
        </style>
        </head>
        <body>
        <pre class="mermaid">\(escaped)</pre>
        </body>
        </html>
        """
    }

    private static func isMermaidLanguage(_ language: String?) -> Bool {
        guard let raw = language?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return false
        }
        let token = raw.split(whereSeparator: \.isWhitespace).first.map { String($0).lowercased() } ?? ""
        return token == "mermaid" || token == "mmd"
    }

    private static func parseOpeningFence(_ trimmed: String) -> (char: Character, length: Int, language: String?)? {
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        var count = 0
        for char in trimmed {
            if char == first {
                count += 1
            } else {
                break
            }
        }
        guard count >= 3 else { return nil }
        let rest = trimmed.dropFirst(count).trimmingCharacters(in: .whitespaces)
        // Backtick info strings cannot contain backticks (CommonMark).
        if first == "`", rest.contains("`") {
            return nil
        }
        let token = rest.split(whereSeparator: \.isWhitespace).first.map(String.init)
        return (first, count, token?.isEmpty == false ? token : nil)
    }

    private static func isClosingFence(_ trimmed: String, char: Character, minLength: Int) -> Bool {
        guard trimmed.count >= minLength else { return false }
        return trimmed.allSatisfy { $0 == char }
    }

    private static func stripTerminalGutter(_ line: String) -> (prefix: String, content: String) {
        let gutterChars: Set<Character> = ["│", "┃", "▎", "▏", "║", "|"]
        var index = line.startIndex
        while index < line.endIndex, line[index] == " " || line[index] == "\t" {
            index = line.index(after: index)
        }
        if index < line.endIndex, gutterChars.contains(line[index]) {
            let gutterEnd = line.index(after: index)
            var contentStart = gutterEnd
            if contentStart < line.endIndex, line[contentStart] == " " {
                contentStart = line.index(after: contentStart)
            }
            return (String(line[..<gutterEnd]), String(line[contentStart...]))
        }
        return ("", line)
    }

    private static func dedent(_ text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let indents = lines.compactMap { line -> Int? in
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            var count = 0
            for char in line {
                if char == " " {
                    count += 1
                } else if char == "\t" {
                    count += 2
                } else {
                    break
                }
            }
            return count
        }
        guard let minIndent = indents.min(), minIndent > 0 else { return text }
        return lines.map { line -> String in
            var remaining = minIndent
            var idx = line.startIndex
            while idx < line.endIndex, remaining > 0 {
                if line[idx] == " " {
                    remaining -= 1
                    idx = line.index(after: idx)
                } else if line[idx] == "\t" {
                    remaining -= 2
                    idx = line.index(after: idx)
                } else {
                    break
                }
            }
            return String(line[idx...])
        }.joined(separator: "\n")
    }

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
        let compact = trimmed.filter { !$0.isWhitespace }
        guard compact.count >= 3, let first = compact.first, first == "-" || first == "*" || first == "_" else {
            return false
        }
        return compact.allSatisfy { $0 == first }
    }

    private static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
        var level = 0
        for char in trimmed {
            if char == "#" {
                level += 1
            } else {
                break
            }
        }
        guard (1...6).contains(level) else { return nil }
        let rest = trimmed.dropFirst(level)
        guard rest.first == " " || rest.first == "\t" else { return nil }
        let text = rest.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        return (level, text)
    }

    private static func parseBulletItem(_ line: String) -> (indent: Int, text: String)? {
        let leadingSpaces = line.prefix(while: { $0 == " " || $0 == "\t" })
        let rest = line.dropFirst(leadingSpaces.count)
        guard let first = rest.first, first == "-" || first == "*" || first == "+" else { return nil }
        let afterMarker = rest.dropFirst()
        guard afterMarker.first == " " || afterMarker.first == "\t" else { return nil }
        let content = afterMarker.trimmingCharacters(in: .whitespaces)
        guard !content.isEmpty else { return nil }
        let indent = leadingSpaces.reduce(0) { $0 + ($1 == "\t" ? 2 : 1) } / 2
        return (indent, content)
    }

    private static func parseOrderedItem(_ line: String) -> (indent: Int, number: String, text: String)? {
        let leadingSpaces = line.prefix(while: { $0 == " " || $0 == "\t" })
        let rest = line.dropFirst(leadingSpaces.count)
        let digits = rest.prefix(while: \.isNumber)
        guard !digits.isEmpty else { return nil }
        let afterDigits = rest.dropFirst(digits.count)
        guard let marker = afterDigits.first, marker == "." || marker == ")" else { return nil }
        let afterMarker = afterDigits.dropFirst()
        guard afterMarker.first == " " || afterMarker.first == "\t" else { return nil }
        let content = afterMarker.trimmingCharacters(in: .whitespaces)
        guard !content.isEmpty else { return nil }
        let indent = leadingSpaces.reduce(0) { $0 + ($1 == "\t" ? 2 : 1) } / 2
        return (indent, "\(digits)\(marker)", content)
    }

    private static func parseTableRow(_ trimmed: String) -> [String]? {
        guard trimmed.contains("|") else { return nil }
        var body = trimmed
        if body.hasPrefix("|") { body.removeFirst() }
        if body.hasSuffix("|") { body.removeLast() }
        let cells = body.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        return cells.count >= 2 ? cells : nil
    }

    private static func isTableSeparator(_ trimmed: String, expectedColumns: Int) -> Bool {
        guard let cells = parseTableRow(trimmed), cells.count == expectedColumns else { return false }
        return cells.allSatisfy { cell in
            let stripped = cell.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            return stripped.count >= 3 && stripped.allSatisfy { $0 == "-" }
        }
    }

    private static func normalizeLanguage(_ language: String?) -> String {
        switch language?.lowercased().trimmingCharacters(in: .whitespaces) {
        case "js", "jsx", "javascript": return "javascript"
        case "ts", "tsx", "typescript": return "typescript"
        case "py", "python": return "python"
        case "sh", "bash", "zsh", "shell": return "shell"
        case "kt", "kotlin": return "kotlin"
        case "rs", "rust": return "rust"
        case "go", "golang": return "go"
        case "json": return "json"
        case "yml", "yaml": return "yaml"
        case "swift": return "swift"
        default: return language?.lowercased() ?? ""
        }
    }

    private static func keywordSet(for language: String) -> Set<String> {
        switch language {
        case "swift":
            return ["actor", "as", "async", "await", "break", "case", "catch", "class", "continue", "defer", "else", "enum", "extension", "false", "for", "func", "guard", "if", "import", "in", "init", "let", "nil", "private", "protocol", "public", "return", "self", "static", "struct", "switch", "throw", "throws", "true", "try", "typealias", "var", "where", "while"]
        case "javascript", "typescript":
            return ["async", "await", "break", "case", "catch", "class", "const", "continue", "default", "else", "enum", "export", "extends", "false", "finally", "for", "function", "if", "implements", "import", "in", "instanceof", "interface", "let", "new", "null", "private", "protected", "public", "return", "static", "super", "switch", "this", "throw", "true", "try", "typealias", "typeof", "undefined", "var", "while", "yield"]
        case "python":
            return ["and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del", "elif", "else", "except", "False", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda", "None", "nonlocal", "not", "or", "pass", "raise", "return", "True", "try", "while", "with", "yield"]
        case "go":
            return ["break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough", "for", "func", "go", "goto", "if", "import", "interface", "map", "package", "range", "return", "select", "struct", "switch", "type", "var"]
        case "shell":
            return ["case", "do", "done", "elif", "else", "esac", "fi", "for", "function", "if", "in", "local", "select", "then", "until", "while"]
        case "kotlin":
            return ["as", "break", "class", "continue", "do", "else", "false", "for", "fun", "if", "in", "interface", "is", "null", "object", "package", "return", "super", "this", "throw", "true", "try", "typealias", "val", "var", "when", "while"]
        case "rust":
            return ["as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum", "extern", "false", "fn", "for", "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub", "ref", "return", "self", "static", "struct", "super", "trait", "true", "type", "unsafe", "use", "where", "while"]
        case "json":
            return ["true", "false", "null"]
        default:
            return ["true", "false", "null", "if", "else", "for", "while", "return", "function", "class", "import", "export", "const", "let", "var"]
        }
    }
}

private extension Character {
    var isHexDigit: Bool {
        if isNumber { return true }
        guard let scalar = lowercased().first else { return false }
        return scalar >= "a" && scalar <= "f"
    }
}
