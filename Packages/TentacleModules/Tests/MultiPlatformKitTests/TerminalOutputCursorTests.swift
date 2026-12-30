import Foundation
import Testing
import TerminalAPI
import ConnectAPI
@testable import MultiPlatformKit

struct TerminalOutputCursorTests {
    @MainActor @Test func scrollbackPublishesCompleteSnapshotsAndDiscardsInterruptedChunks() throws {
        let connection = HostConnection(hostId: "history", baseURL: URL(string: "https://localhost")!, token: "test")
        let model = TerminalModel(connection: connection, sessionID: "session")
        model.isFocused = false
        var snapshots = [Data]()
        model.scrollbackSnapshot = { snapshots.append($0) }
        func receive(_ object: [String: Any]) throws {
            let data = try JSONSerialization.data(withJSONObject: object)
            try model.handle(JSONDecoder().decode(TerminalEvent.self, from: data))
        }
        let first: [String: Any] = ["type": "scrollback", "data": "YQ==", "more": true]
        let last = ["type": "scrollback", "data": "Yg=="]
        try receive(first)
        #expect(snapshots.isEmpty)
        try receive(last)
        try receive(first)
        try receive(["type": "ready", "attachmentId": "new", "epoch": "new"])
        try receive(last)
        #expect(snapshots == [Data("ab".utf8), Data("b".utf8)])
    }

    @MainActor @Test func scrollbackDeferMarksPendingSyncWhileScrolledUp() throws {
        let connection = HostConnection(hostId: "history-defer", baseURL: URL(string: "https://localhost")!, token: "test")
        let model = TerminalModel(connection: connection, sessionID: "session")
        model.isFocused = false
        var scrolling = true
        model.isUserScrolling = { scrolling }
        var snapshots = [Data]()
        model.scrollbackSnapshot = { snapshots.append($0) }
        func receive(_ object: [String: Any]) throws {
            let data = try JSONSerialization.data(withJSONObject: object)
            try model.handle(JSONDecoder().decode(TerminalEvent.self, from: data))
        }

        try receive(["type": "scrollback", "data": Data("hello".utf8).base64EncodedString()])
        #expect(snapshots.isEmpty)
        #expect(model.hasDeferredScrollbackSync)

        scrolling = false
        try receive(["type": "scrollback", "data": Data("fresh".utf8).base64EncodedString()])
        #expect(snapshots == [Data("fresh".utf8)])
        #expect(!model.hasDeferredScrollbackSync)
    }

    @MainActor @Test func transcriptHistoryEventUnlocksLocalScrollback() throws {
        let connection = HostConnection(hostId: "history-source", baseURL: URL(string: "https://localhost")!, token: "test")
        let model = TerminalModel(connection: connection, sessionID: "session")
        model.isFocused = false
        var restored = false
        model.onHistoryRestored = { restored = true }
        func receive(_ object: [String: Any]) throws {
            let data = try JSONSerialization.data(withJSONObject: object)
            try model.handle(JSONDecoder().decode(TerminalEvent.self, from: data))
        }

        try receive(["type": "session.history", "source": "transcript"])
        #expect(model.historyRestored)
        #expect(restored)

        try receive(["type": "ready", "attachmentId": "a", "epoch": "e"])
        #expect(!model.historyRestored)
    }

    @MainActor @Test func alternateScrollbackCarriesReplayGridAndAlternateFlag() throws {
        let connection = HostConnection(hostId: "frame", baseURL: URL(string: "https://localhost")!, token: "test")
        let model = TerminalModel(connection: connection, sessionID: "session")
        model.isFocused = false
        var frames = [TerminalScrollbackFrame]()
        model.scrollbackFrame = { frames.append($0) }
        let data = try JSONSerialization.data(withJSONObject: [
            "type": "scrollback",
            "data": Data("normal\r\n\u{1b}[?1049hALT".utf8).base64EncodedString(),
            "more": false,
            "alternate": true,
            "snapshotCols": 30,
            "snapshotRows": 8,
        ])
        try model.handle(JSONDecoder().decode(TerminalEvent.self, from: data))
        #expect(frames.count == 1)
        #expect(frames[0].alternate)
        #expect(frames[0].cols == 30)
        #expect(frames[0].rows == 8)
    }

    @MainActor @Test func resumedReadyKeepsSurfaceAndContinuesSequence() throws {
        let connection = HostConnection(hostId: "resume", baseURL: URL(string: "https://localhost")!, token: "test")
        let model = TerminalModel(connection: connection, sessionID: "session")
        model.isFocused = false
        var resets = 0
        var output = Data()
        model.reset = { resets += 1 }
        model.output = { output.append($0) }
        func receive(_ object: [String: Any]) throws {
            let data = try JSONSerialization.data(withJSONObject: object)
            try model.handle(JSONDecoder().decode(TerminalEvent.self, from: data))
        }

        try receive([
            "type": "ready",
            "attachmentId": "a",
            "epoch": "stream-token",
            "streamToken": "stream-token",
            "sequence": 10,
            "generation": 7,
            "resumed": true,
        ])
        #expect(resets == 0)
        #expect(model.streamToken == "stream-token")

        try receive([
            "type": "output",
            "epoch": "stream-token",
            "sequence": 11,
            "data": Data("missed".utf8).base64EncodedString(),
        ])
        #expect(output == Data("missed".utf8))

        try receive([
            "type": "output",
            "epoch": "stream-token",
            "sequence": 11,
            "data": Data("duplicate".utf8).base64EncodedString(),
        ])
        #expect(output == Data("missed".utf8))
    }

    @MainActor @Test func scrollbackGenerationDropsStaleSnapshot() throws {
        let connection = HostConnection(hostId: "generation", baseURL: URL(string: "https://localhost")!, token: "test")
        let model = TerminalModel(connection: connection, sessionID: "session")
        model.isFocused = false
        var snapshots = [Data]()
        model.scrollbackSnapshot = { snapshots.append($0) }
        func receive(_ object: [String: Any]) throws {
            let data = try JSONSerialization.data(withJSONObject: object)
            try model.handle(JSONDecoder().decode(TerminalEvent.self, from: data))
        }

        try receive([
            "type": "ready",
            "attachmentId": "a",
            "epoch": "e",
            "sequence": 0,
            "generation": 8,
        ])
        try receive(["type": "scrollback", "data": Data("stale".utf8).base64EncodedString(), "generation": 7])
        #expect(snapshots.isEmpty)

        try receive(["type": "scrollback", "data": Data("fresh".utf8).base64EncodedString(), "generation": 9])
        #expect(snapshots == [Data("fresh".utf8)])
    }

    private func output(epoch: String, sequence: Int) throws -> TerminalEvent {
        let data = try JSONSerialization.data(withJSONObject: ["type": "output", "epoch": epoch, "sequence": sequence, "data": "YQ=="])
        return try JSONDecoder().decode(TerminalEvent.self, from: data)
    }
    @Test func gapRequiresFreshEpochAndDuplicateIsIgnored() throws {
        var cursor = TerminalOutputCursor()
        cursor.reset(epoch: "first")
        #expect(try cursor.consume(output(epoch: "first", sequence: 1)) == Data([97]))
        #expect(try cursor.consume(output(epoch: "first", sequence: 1)) == nil)
        #expect(throws: ServiceError.self) { try cursor.consume(output(epoch: "first", sequence: 3)) }
        cursor.reset(epoch: "second")
        #expect(throws: ServiceError.self) { try cursor.consume(output(epoch: "first", sequence: 2)) }
        #expect(try cursor.consume(output(epoch: "second", sequence: 1)) == Data([97]))
    }
}
