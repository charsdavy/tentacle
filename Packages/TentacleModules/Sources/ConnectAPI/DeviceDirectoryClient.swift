public protocol DeviceDirectoryClient: Sendable {
    func devices() async throws -> [DeviceRecord]
}

public enum ConnectAPIError: Error, Sendable {
    case notConfigured
}

public struct UnconfiguredDeviceDirectoryClient: DeviceDirectoryClient {
    public init() {}

    public func devices() async throws -> [DeviceRecord] {
        throw ConnectAPIError.notConfigured
    }
}
