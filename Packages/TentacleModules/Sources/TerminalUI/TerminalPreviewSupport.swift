import Foundation

/// Small presentation helpers shared by the iOS and macOS preview screens.
public enum TerminalPreviewSupport {
    public static func byteCount(_ value: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .file)
    }

    /// SVG is deliberately excluded: it needs QuickLook/WebView rather than
    /// UIImage/NSImage raster decoding.
    public static func isRasterImage(contentType: String, fileName: String) -> Bool {
        let type = contentType
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        if type.hasPrefix("image/"), type != "image/svg+xml" {
            return true
        }
        return TerminalLinkResolver.isLikelyImagePath(fileName)
    }

    public static func isMermaidFile(fileName: String) -> Bool {
        let ext = (fileName as NSString).pathExtension.lowercased()
        return ext == "mmd" || ext == "mermaid"
    }

    public static func isMarkdownFile(fileName: String) -> Bool {
        let ext = (fileName as NSString).pathExtension.lowercased()
        return ext == "md" || ext == "markdown" || ext == "mdown" || ext == "mkd"
    }
}
