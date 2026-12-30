import AppKit
import Foundation
import TentacleKit

enum ExternalEditor: String, CaseIterable, Identifiable {
    case cursor
    case vscode
    case xcode
    case finder

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .cursor: "Cursor"
        case .vscode: "VS Code"
        case .xcode: "Xcode"
        case .finder: L10n.string(.multiAgentWorktreeEditorFinder)
        }
    }

    var bundleIdentifier: String? {
        switch self {
        case .cursor: "com.todesktop.230313mzl4w4u92"
        case .vscode: "com.microsoft.VSCode"
        case .xcode: "com.apple.dt.Xcode"
        case .finder: nil
        }
    }

    var appURL: URL? {
        guard let bundleIdentifier else { return nil }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier)
    }

    var isInstalled: Bool {
        self == .finder || appURL != nil
    }

    static var availableEditors: [ExternalEditor] {
        allCases.filter(\.isInstalled)
    }

    @MainActor
    func open(directoryPath: String) {
        let dirURL = URL(fileURLWithPath: directoryPath, isDirectory: true)
        if self == .finder {
            NSWorkspace.shared.activateFileViewerSelecting([dirURL])
            return
        }
        guard let appURL else {
            NSWorkspace.shared.activateFileViewerSelecting([dirURL])
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([dirURL], withApplicationAt: appURL, configuration: config)
    }
}
