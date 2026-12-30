import Foundation

public struct DeviceSummary: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let name: String
    public let isMac: Bool

    public init(id: UUID, name: String, isMac: Bool) {
        self.id = id
        self.name = name
        self.isMac = isMac
    }
}
