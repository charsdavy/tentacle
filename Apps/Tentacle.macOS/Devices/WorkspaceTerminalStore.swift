import SwiftUI
import ConnectAPI
import MultiPlatformKit
import TerminalUI

/// A terminal belongs to a host/session, not to the currently selected tab.
@MainActor final class WorkspaceTerminalStore {
    struct Key: Hashable { let host: String; let session: String }
    @MainActor final class Entry {
        let connection: HostConnection
        let model: TerminalModel
        let surface: TerminalSurface
        var started = false
        init(connection: HostConnection, sessionID: String, supportsTerminalReplies: Bool? = nil, theme: TerminalTheme? = nil) {
            self.connection = connection
            model = TerminalModel(
                connection: connection,
                sessionID: sessionID,
                automaticallyAcquireInput: connection.isLocal,
                supportsTerminalReplies: supportsTerminalReplies
            )
            surface = TerminalSurface(model: model, theme: theme)
        }
        func start() { guard !started else { return }; started = true; model.connect() }
        func matches(_ other: HostConnection) -> Bool {
            connection.baseURL == other.baseURL && connection.token == other.token && connection.certificateSHA256 == other.certificateSHA256
                && connection.ssh == other.ssh
        }
    }
    private var entries: [Key: Entry] = [:]
    private var activeTheme: TerminalTheme?
    func entry(
        connection: HostConnection,
        sessionID: String,
        supportsTerminalReplies: Bool? = nil,
        onMetadataChanged: ((String, String?, String?) -> Void)? = nil,
        onTokenUsageChanged: ((RemoteSessionTokenUsage?) -> Void)? = nil
    ) -> Entry {
        let key = Key(host: connection.id, session: sessionID)
        if let current = entries[key], current.matches(connection) {
            if let onMetadataChanged {
                current.model.onMetadataChanged = onMetadataChanged
            }
            if let onTokenUsageChanged {
                current.model.onTokenUsageChanged = onTokenUsageChanged
            }
            return current
        }
        if let replaced = entries[key] {
            replaced.model.disconnect()
            replaced.surface.close()
        }
        let result = Entry(connection: connection, sessionID: sessionID, supportsTerminalReplies: supportsTerminalReplies, theme: activeTheme)
        result.model.onMetadataChanged = onMetadataChanged
        result.model.onTokenUsageChanged = onTokenUsageChanged
        entries[key] = result
        return result
    }
    func applyTheme(_ theme: TerminalTheme) {
        activeTheme = theme
        for entry in entries.values {
            entry.surface.applyTheme(theme, notifyHost: true)
        }
    }
    func directory(hostID: String?, sessionID: String?) -> String? {
        guard let hostID, let sessionID, let directory = entries[Key(host: hostID, session: sessionID)]?.model.currentDirectory, !directory.isEmpty else { return nil }
        return directory
    }
    func reconcile(_ workspace: WorkspaceModel) {
        let hosts = Set(workspace.connections.map(\.id))
        for key in Array(entries.keys) {
            let snapshot = workspace.hosts[key.host]
            // A confirmed close updates the cached list even if a later refresh fails.
            let removed = snapshot?.updatedAt != nil && snapshot?.sessions.contains(where: { $0.id == key.session }) == false
            let changed = workspace.connections.first(where: { $0.id == key.host }).map { entries[key]?.matches($0) == false } ?? false
            if !hosts.contains(key.host) || removed || changed {
                if let entry = entries.removeValue(forKey: key) {
                    entry.model.disconnect()
                    entry.surface.close()
                }
            }
        }
    }
    func disconnectAll() {
        for entry in entries.values { entry.model.disconnect(); entry.started = false }
    }
    /// Immediately retries terminals on a host that just restarted instead of
    /// leaving them to wait out their reconnect backoff.
    func retryInterrupted(hostID: String) {
        for (key, entry) in entries where key.host == hostID {
            guard entry.started, case .interrupted = entry.model.statusKind else { continue }
            entry.model.connect()
        }
    }
}

#if DEBUG
extension WorkspaceTerminalStore {
    /// Used only by scripts/test-macos-memory.py with a disposable local host.
    func measureTabCycle(_ workspace: WorkspaceModel, window: NSWindow?) async {
        guard let host = workspace.selectedConnection, host.isLocal,
              Bundle.main.bundleIdentifier == "cn.charsdavy.tentacle.memorybench" else { return }
        let tabs = workspace.sessions.sorted { $0.title < $1.title }
        guard let first = tabs.first else { return }
        window?.setContentSize(.init(width: 1400, height: 900))
        window?.collectionBehavior.insert(.moveToActiveSpace)
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
        var original: Data?
        weak var firstSurface: TerminalSurface?
        for session in tabs + [first] {
            workspace.focus(hostID: host.id, sessionID: session.id)
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            let key = Key(host: host.id, session: session.id)
            guard let item = entries[key], item.model.isConnected, item.surface.window != nil else { NSLog("MemoryBench missing terminal"); return }
            let data = item.surface.terminal.getBufferAsData()
            guard data.range(of: Data("ready-".utf8)) != nil else { NSLog("MemoryBench missing output"); return }
            if session.id == first.id {
                if let original, firstSurface !== item.surface || original != data { NSLog("MemoryBench replay mismatch"); return }
                firstSurface = item.surface
                original = data
            }
            NSLog("MemoryBench visited %ld", data.count)
        }
        guard let activeWindow = firstSurface?.window else { return }
        activeWindow.orderFrontRegardless()
        do { try await Task.sleep(for: .seconds(2)) } catch { return }
        NSLog("MemoryBench complete")
        for _ in 0..<22 {
            NSLog("MemoryBench visible %d", activeWindow.occlusionState.contains(.visible) ? 1 : 0)
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }
}
#endif
