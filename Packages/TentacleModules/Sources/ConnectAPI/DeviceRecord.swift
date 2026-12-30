import Foundation
import TentacleKit

public struct DeviceRecord: Codable, Sendable, Equatable {
    public let id: UUID
    public let name: String
    public let platform: DevicePlatform

    public init(id: UUID, name: String, platform: DevicePlatform) {
        self.id = id
        self.name = name
        self.platform = platform
    }
}
