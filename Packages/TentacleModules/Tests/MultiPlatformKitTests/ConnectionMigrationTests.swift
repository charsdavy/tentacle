import Foundation
import Testing
@testable import ConnectAPI

struct ConnectionMigrationTests {
    @Test func retiredRelayCannotBecomeLoopbackConnection() throws {
        let legacy = Data(#"{"hostId":"remote","baseURL":"https://127.0.0.1:8443","token":"secret","relayCloudURL":"https://old.example"}"#.utf8)
        #expect(throws: ServiceError.self) { try JSONDecoder().decode(HostConnection.self, from: legacy) }
    }
    @Test func savedDirectConnectionsSurviveLegacyRelayRemoval() throws {
        let data = Data(#"[{"hostId":"remote","baseURL":"https://127.0.0.1:8443","token":"relay-secret","relayCloudURL":"https://old.example"},{"hostId":"direct","baseURL":"https://100.90.1.2:8443","token":"direct-secret"},{"hostId":"ssh","baseURL":"https://127.0.0.1:8443","token":"ssh-secret","ssh":{"host":"mac.local","user":"owner","port":2222},"relayCloudURL":null}]"#.utf8)
        let saved = try ConnectionVault.decodeConnections(data)
        #expect(saved.map(\.hostId) == ["direct", "ssh"])
        #expect(saved.map(\.token) == ["direct-secret", "ssh-secret"])
        #expect(saved.last?.ssh == (try SSHHostConfiguration(address: "ssh://owner@mac.local:2222")))
        #expect(saved.last?.isLocal == false)
        #expect(try JSONDecoder().decode([HostConnection].self, from: JSONEncoder().encode(saved)) == saved)
    }
}
