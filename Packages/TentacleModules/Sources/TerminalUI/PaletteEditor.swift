import SwiftUI
import TentacleKit
import UniformTypeIdentifiers

extension TerminalTheme {
    static func palette(dark: Bool, _ colors: [UInt32]) -> Self {
        precondition(colors.count == 21)
        let c = colors.map { RGB(UInt8($0 >> 16), UInt8(($0 >> 8) & 255), UInt8($0 & 255)) }
        return Self(isDark: dark, background: c[0], sidebarBackground: c[1], surfaceBackground: c[2],
                    foreground: c[3], caret: c[4], accent: c[4], ansi: Array(c.dropFirst(5)))
    }

    public static func customKey(_ dark: Bool) -> String {
        "terminal.theme.custom." + (dark ? "dark" : "light")
    }

    static func customPalette(dark: Bool, defaults: UserDefaults, _ colors: [UInt32]) -> Self {
        let base = palette(dark: dark, colors)
        guard let saved = defaults.string(forKey: customKey(dark)) else { return base }
        return (try? base.importColors(saved)) ?? base
    }

    public var colorFile: String {
        (["background = \(background.hexString)", "foreground = \(foreground.hexString)",
          "cursor-color = \(caret.hexString)"] +
          ansi.enumerated().map { "palette = \($0.offset)=\($0.element.hexString)" }).joined(separator: "\n") + "\n"
    }

    /// Decode just the color subset. Never evaluate commands, includes, or paths.
    public func importColors(_ text: String) throws -> Self {
        let invalid = CocoaError(.fileReadCorruptFile)
        guard text.utf8.count <= 65_536 else { throw invalid }
        var bg = background, fg = foreground, cursor = caret, table = ansi
        var found = false
        func color(_ raw: String) throws -> RGB {
            let literal = raw.trimmingCharacters(in: .whitespaces)
            let digits = literal.hasPrefix("#") ? String(literal.dropFirst()) : literal
            guard digits.utf8.count == 6, digits.allSatisfy(\.isHexDigit),
                  let value = UInt32(digits, radix: 16) else { throw invalid }
            return RGB(UInt8(value >> 16), UInt8((value >> 8) & 255), UInt8(value & 255))
        }
        for line in text.split(whereSeparator: \.isNewline) {
            let row = line.trimmingCharacters(in: .whitespaces)
            guard !row.hasPrefix("#"), !row.isEmpty else { continue }
            let fields = row.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.count == 2 else { throw invalid }
            let value = String(fields[1])
            switch fields[0].trimmingCharacters(in: .whitespaces) {
            case "foreground": fg = try color(value)
            case "background": bg = try color(value)
            case "cursor-color": cursor = try color(value)
            case "palette":
                let parts = value.split(separator: "=", maxSplits: 1)
                guard parts.count == 2, let index = Int(parts[0].trimmingCharacters(in: .whitespaces)),
                      (0..<256).contains(index) else { throw invalid }
                if index >= 16 { continue }
                table[index] = try color(String(parts[1]))
            default: continue
            }
            found = true
        }
        let dark = bg.relativeLuminance < fg.relativeLuminance
        guard found, dark == isDark, bg.contrastRatio(against: fg) >= 4.5 else { throw invalid }
        func shifted(_ offset: Int) -> RGB {
            func channel(_ value: UInt8) -> UInt8 { UInt8(clamping: Int(value) + offset) }
            return RGB(channel(bg.r), channel(bg.g), channel(bg.b))
        }
        return Self(isDark: dark, background: bg, sidebarBackground: shifted(dark ? 6 : -7),
                    surfaceBackground: shifted(dark ? 11 : -4), foreground: fg, caret: cursor,
                    accent: cursor.contrastRatio(against: bg) >= 4.5 ? cursor : fg, ansi: table)
    }
}

private struct ThemeDocument: FileDocument {
    static let readableContentTypes = [UTType.plainText]
    let text: String
    init(_ text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents, let value = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        text = value
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

public struct PaletteEditor: View {
    @Environment(\.dismiss) private var dismiss
    private let base: TerminalTheme
    private let save: (String) -> Void
    @State private var source: String
    @State private var importing = false
    @State private var exporting = false
    @State private var error = ""
    public init(theme: TerminalTheme, save: @escaping (String) -> Void) {
        base = theme
        self.save = save
        _source = State(initialValue: theme.colorFile)
    }

    public var body: some View {
        let parsed = try? base.importColors(source)
        let preview = parsed ?? base
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button(L10n.string(.commonCancel)) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Text(L10n.string(base.isDark ? .settingsTerminalPaletteDark : .settingsTerminalPaletteLight)).font(.headline)
                Spacer()
                Button(L10n.string(.commonSave)) {
                    if let parsed { save(parsed.colorFile); dismiss() }
                }.disabled(parsed == nil).buttonStyle(.borderedProminent)
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("❯").foregroundStyle(preview.accent.swiftUIColor)
                    Text("git status").foregroundStyle(preview.foreground.swiftUIColor)
                    Text("▍").foregroundStyle(preview.caret.swiftUIColor)
                    Spacer()
                    if let parsed {
                        Text(String(format: "%.1f ∶ 1", parsed.foreground.contrastRatio(against: parsed.background)))
                            .foregroundStyle(parsed.foreground.swiftUIColor)
                    }
                }.font(.system(.body, design: .monospaced))
                HStack(spacing: 3) {
                    ForEach(0..<16, id: \.self) { i in
                        RoundedRectangle(cornerRadius: 3).fill(preview.ansi[i].swiftUIColor).frame(height: 22)
                    }
                }
            }.padding(14).background(preview.background.swiftUIColor, in: RoundedRectangle(cornerRadius: 10))
            if parsed == nil || !error.isEmpty {
                Text(error.isEmpty ? L10n.string(.paletteInvalid) : error).font(.caption).foregroundStyle(.red)
            }
            TextEditor(text: $source)
                .font(.system(.body, design: .monospaced)).autocorrectionDisabled()
                .onChange(of: source) { _, _ in error = "" }
            HStack {
                Button(L10n.string(.paletteImport)) { importing = true }
                Button(L10n.string(.paletteExport)) { exporting = true }.disabled(parsed == nil)
                Spacer()
                Button(L10n.string(.shortcutReset)) { source = base.colorFile; error = "" }
            }.buttonStyle(.bordered)
        }
        .padding()
        #if os(macOS)
        .frame(width: 490, height: 510)
        #endif
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            do {
                let url = try result.get()
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values.isRegularFile == true, let size = values.fileSize, size <= 65536 else { throw CocoaError(.fileReadTooLarge) }
                source = try base.importColors(String(contentsOf: url, encoding: .utf8)).colorFile
                error = ""
            } catch { self.error = L10n.string(.paletteInvalid) }
        }
        .fileExporter(isPresented: $exporting, document: ThemeDocument(preview.colorFile),
                      contentType: .plainText, defaultFilename: "Tentacle") { result in
            if case .failure(let error) = result { self.error = error.localizedDescription }
        }
    }
}
