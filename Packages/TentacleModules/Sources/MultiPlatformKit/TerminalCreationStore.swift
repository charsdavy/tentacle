import Foundation

/// Device-local creation history, independent of the route or credentials used to reach a host.
/// This only enables an ordinary lease request; the Host still authorizes every input.
@MainActor struct TerminalCreationStore {
    var defaults: UserDefaults = .standard

    func contains(hostID: String, sessionID: String) -> Bool {
        defaults.stringArray(forKey: key(hostID))?.contains(sessionID) == true
    }

    func record(hostID: String, sessionID: String) {
        var sessions = Set(defaults.stringArray(forKey: key(hostID)) ?? [])
        sessions.insert(sessionID)
        defaults.set(sessions.sorted(), forKey: key(hostID))
    }

    func remove(hostID: String, sessionID: String) {
        let sessions = (defaults.stringArray(forKey: key(hostID)) ?? []).filter { $0 != sessionID }
        if sessions.isEmpty { defaults.removeObject(forKey: key(hostID)) }
        else { defaults.set(sessions, forKey: key(hostID)) }
    }

    private func key(_ hostID: String) -> String { "terminal.created-sessions." + hostID }
}
