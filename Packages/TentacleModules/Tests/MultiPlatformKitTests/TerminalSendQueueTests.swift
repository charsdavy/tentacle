import Foundation
import Testing
import TerminalAPI
@testable import MultiPlatformKit

private actor Recorder {
    var values: [String] = []
    func append(_ value: String) { values.append(value) }
}
@MainActor struct TerminalSendQueueTests {
    @Test func rawInputIsBoundedAndAtomic() async {
        let queue = TerminalSendQueue()
        let recorder = Recorder()
        queue.reset { await recorder.append(String($0.rawData?.count ?? 0)) }
        #expect(queue.enqueue(TerminalCommand(type: "input", rawData: Data(count: 65537))))
        #expect(!queue.enqueue(TerminalCommand(type: "input", rawData: Data(count: 1024 * 1024))))
        #expect(queue.enqueue(TerminalCommand(type: "input", rawData: Data(count: 2))))
        await queue.waitUntilIdle()
        #expect(await recorder.values == ["65536", "1", "2"])
    }
    @Test func cancelledInFlightFailureCannotAffectReplacement() async {
        let queue = TerminalSendQueue()
        let recorder = Recorder()
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        var failures = 0
        queue.onFailure = { _ in failures += 1 }
        queue.reset(sender: { _ in
            entered.continuation.yield(())
            for await _ in release.stream { break }
            throw NSError(domain: "old-connection", code: 1)
        })
        queue.enqueue(TerminalCommand(type: "input", data: "old"))
        for await _ in entered.stream { break }
        let previous = queue.reset(sender: { await recorder.append($0.data ?? "") })
        queue.enqueue(TerminalCommand(type: "input", data: "replacement"))
        release.continuation.yield(())
        await previous?.value
        await queue.waitUntilIdle()
        #expect(failures == 0)
        #expect(await recorder.values == ["replacement"])
    }
    @Test func sendsInOrderAndDiscardsOldGeneration() async {
        let queue = TerminalSendQueue()
        let recorder = Recorder()
        queue.reset(sender: { await recorder.append($0.data ?? "") })
        for value in ["a", "b", "c"] { queue.enqueue(TerminalCommand(type: "input", data: value)) }
        await queue.waitUntilIdle()
        #expect(await recorder.values == ["a", "b", "c"])
        queue.enqueue(TerminalCommand(type: "input", data: "discarded"))
        queue.reset(sender: { await recorder.append($0.data ?? "") })
        queue.enqueue(TerminalCommand(type: "input", data: "new"))
        await queue.waitUntilIdle()
        #expect(await recorder.values == ["a", "b", "c", "new"])
    }
}

struct RelayCursorTests {
    @Test func gapRequestsFreshSnapshot() {
        var cursor = RelayCursor()
        func accept(_ data: Data) -> Bool { cursor.accept(data) }
        #expect(accept(Data(#"{"type":"bus.ready","seq":4}"#.utf8)))
        #expect(accept(Data(#"{"type":"change","seq":5}"#.utf8)))
        #expect(!accept(Data(#"{"type":"change","seq":7}"#.utf8)))
        #expect(accept(Data(#"{"type":"bus.ready","seq":0}"#.utf8)))
    }
}
