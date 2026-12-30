import ConnectAPI
import Foundation
import MultiPlatformKit
import Testing

@MainActor
struct DeviceDirectoryTests {
    @Test
    func failedRequestCanRetryWithoutLosingDeviceIdentity() async {
        let id = UUID()
        let client = RecoveringClient(device: DeviceRecord(id: id, name: "Mac", platform: .macOS))
        let directory = DeviceDirectory(client: client)

        await directory.load()
        #expect(directory.state == .unavailable)

        await directory.load()
        #expect(directory.state == .loaded([DeviceSummary(id: id, name: "Mac", isMac: true)]))
    }

    @Test
    func cancelledReloadRetainsLastSuccessfulResult() async {
        let id = UUID()
        let client = CancellingClient(device: DeviceRecord(id: id, name: "Mac", platform: .macOS))
        let directory = DeviceDirectory(client: client)
        await directory.load()
        let previous = directory.state

        await directory.load()
        #expect(directory.state == previous)
    }
}

private enum TestFailure: Error {
    case disconnected
}

private actor RecoveringClient: DeviceDirectoryClient {
    let device: DeviceRecord
    var shouldFail = true

    init(device: DeviceRecord) {
        self.device = device
    }

    func devices() async throws -> [DeviceRecord] {
        if shouldFail {
            shouldFail = false
            throw TestFailure.disconnected
        }
        return [device]
    }
}

private actor CancellingClient: DeviceDirectoryClient {
    let device: DeviceRecord
    var shouldCancel = false

    init(device: DeviceRecord) {
        self.device = device
    }

    func devices() async throws -> [DeviceRecord] {
        if shouldCancel { throw CancellationError() }
        shouldCancel = true
        return [device]
    }
}
