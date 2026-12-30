import ConnectAPI
import Foundation
import Observation

public enum DeviceDirectoryState: Equatable, Sendable {
    case idle
    case loading
    case loaded([DeviceSummary])
    case notConfigured
    case unavailable
}

@MainActor
@Observable
public final class DeviceDirectory {
    public private(set) var state: DeviceDirectoryState = .idle
    @ObservationIgnored private let client: any DeviceDirectoryClient

    public init(client: any DeviceDirectoryClient = UnconfiguredDeviceDirectoryClient()) {
        self.client = client
    }

    public func load() async {
        guard state != .loading else { return }
        let previousState = state
        state = .loading
        do {
            let records = try await client.devices()
            try Task.checkCancellation()
            state = .loaded(records.map {
                DeviceSummary(id: $0.id, name: $0.name, isMac: $0.platform == .macOS)
            })
        } catch is CancellationError {
            state = previousState
        } catch ConnectAPIError.notConfigured {
            state = .notConfigured
        } catch {
            state = .unavailable
        }
    }
}
