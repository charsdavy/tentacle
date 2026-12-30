import Foundation
import Testing
import ConnectAPI
@testable import MultiPlatformKit

struct SidebarDeviceGroupingTests {
    private static func makeSession(
        id: String,
        title: String = "Shell",
        cwd: String = "/tmp",
        state: String = "running"
    ) -> RemoteSession {
        RemoteSession(
            id: id,
            title: title,
            cwd: cwd,
            gitBranch: nil,
            state: state,
            createdAt: "now",
            cols: 80,
            rows: 24
        )
    }

    @Test func partitionsSeparateLocalFromRemoteIncludingSSHLoopback() throws {
        let remoteLAN = HostConnection(
            hostId: "remote-lan",
            baseURL: URL(string: "https://192.168.1.20:8443")!,
            token: "tok-lan",
            displayName: "Mac Studio"
        )
        let localMac = HostConnection(
            hostId: "local-1",
            baseURL: URL(string: "https://127.0.0.1:8443")!,
            token: "tok-local",
            displayName: "本机 · MacBook Pro"
        )
        let remoteSSH = HostConnection(
            hostId: "remote-ssh",
            baseURL: URL(string: "https://127.0.0.1:8443")!,
            token: "tok-ssh",
            displayName: "Lab Mac",
            ssh: try SSHHostConfiguration(address: "alice@lab.local")
        )
        let remoteTailscale = HostConnection(
            hostId: "remote-ts",
            baseURL: URL(string: "https://100.64.0.12:8443")!,
            token: "tok-ts",
            displayName: "Office iMac",
            tailscaleNodeID: "node-1"
        )

        let partitions = SidebarDevicePartitions(connections: [remoteLAN, localMac, remoteSSH, remoteTailscale])
        #expect(partitions.local.map(\.id) == ["local-1"])
        #expect(partitions.remote.map(\.id) == ["remote-lan", "remote-ssh", "remote-ts"])
        #expect(partitions.ordered.map(\.id) == ["local-1", "remote-lan", "remote-ssh", "remote-ts"])
    }

    @Test func terminalPartitionsGroupSessionsPerDeviceAndExcludeEmptyDevices() {
        let localMac = HostConnection(
            hostId: "local-1",
            baseURL: URL(string: "https://127.0.0.1:8443")!,
            token: "tok-local",
            displayName: "Local · MacBook Pro"
        )
        let remoteActive = HostConnection(
            hostId: "remote-1",
            baseURL: URL(string: "https://100.64.0.10:8443")!,
            token: "tok-1",
            displayName: "Mac Studio"
        )
        let remoteEmpty = HostConnection(
            hostId: "remote-2",
            baseURL: URL(string: "https://100.64.0.11:8443")!,
            token: "tok-2",
            displayName: "Mac mini"
        )

        let sessionsByHost: [String: [RemoteSession]] = [
            "local-1": [
                Self.makeSession(id: "l-1", title: "zsh", state: "running"),
                Self.makeSession(id: "l-2", title: "tests", state: "exited"),
            ],
            "remote-1": [
                Self.makeSession(id: "r-1", title: "api", state: "running"),
                Self.makeSession(id: "r-2", title: "worker", state: "running"),
                Self.makeSession(id: "r-3", title: "logs", state: "lost"),
            ],
            "remote-2": [],
        ]

        let partitions = SidebarTerminalPartitions(connections: [remoteEmpty, remoteActive, localMac]) { host in
            sessionsByHost[host.id] ?? []
        }

        #expect(!partitions.isEmpty)
        #expect(partitions.totalSessionCount == 5)
        #expect(partitions.local.map(\.id) == ["local-1"])
        #expect(partitions.remote.map(\.id) == ["remote-1"])
        #expect(partitions.ordered.map(\.id) == ["local-1", "remote-1"])

        let localGroup = partitions.local[0]
        #expect(localGroup.isLocal)
        #expect(localGroup.sessions.map(\.id) == ["l-1", "l-2"])
        #expect(localGroup.runningCount == 1)
        #expect(localGroup.contains(selectedHostID: "local-1", selectedSessionID: "l-2"))
        #expect(!localGroup.contains(selectedHostID: "remote-1", selectedSessionID: "l-2"))

        let remoteGroup = partitions.remote[0]
        #expect(!remoteGroup.isLocal)
        #expect(remoteGroup.sessions.map(\.id) == ["r-1", "r-2", "r-3"])
        #expect(remoteGroup.runningCount == 2)
        #expect(remoteGroup.contains(selectedHostID: "remote-1", selectedSessionID: "r-1"))
        #expect(!remoteGroup.contains(selectedHostID: "remote-1", selectedSessionID: "missing"))
    }

    @Test func sectionScopedNameStripsRedundantLocalPrefixOnlyForLocalHosts() {
        let zhLocal = HostConnection(
            hostId: "local-zh",
            baseURL: URL(string: "https://127.0.0.1:8443")!,
            token: "tok",
            displayName: "本机 · MacBook Pro"
        )
        let zhHantLocal = HostConnection(
            hostId: "local-zh-hant",
            baseURL: URL(string: "https://127.0.0.1:8443")!,
            token: "tok",
            displayName: "本機 · Mac Studio"
        )
        let jaLocal = HostConnection(
            hostId: "local-ja",
            baseURL: URL(string: "https://127.0.0.1:8443")!,
            token: "tok",
            displayName: "ローカル · Mac mini"
        )
        let koLocal = HostConnection(
            hostId: "local-ko",
            baseURL: URL(string: "https://127.0.0.1:8443")!,
            token: "tok",
            displayName: "로컬 · Mac Pro"
        )
        let deLocal = HostConnection(
            hostId: "local-de",
            baseURL: URL(string: "https://127.0.0.1:8443")!,
            token: "tok",
            displayName: "Lokal · iMac"
        )
        let enLocal = HostConnection(
            hostId: "local-en",
            baseURL: URL(string: "https://localhost:8443")!,
            token: "tok",
            displayName: "Local · MacBook Air"
        )
        let plainLocal = HostConnection(
            hostId: "local-plain",
            baseURL: URL(string: "https://127.0.0.1:8443")!,
            token: "tok",
            displayName: "Chars-Mac"
        )
        let remoteHost = HostConnection(
            hostId: "remote-1",
            baseURL: URL(string: "https://192.168.1.9:8443")!,
            token: "tok",
            displayName: "Local · Staging"
        )

        #expect(SidebarDeviceFormatting.sectionScopedName(for: zhLocal) == "MacBook Pro")
        #expect(SidebarDeviceFormatting.sectionScopedName(for: zhHantLocal) == "Mac Studio")
        #expect(SidebarDeviceFormatting.sectionScopedName(for: jaLocal) == "Mac mini")
        #expect(SidebarDeviceFormatting.sectionScopedName(for: koLocal) == "Mac Pro")
        #expect(SidebarDeviceFormatting.sectionScopedName(for: deLocal) == "iMac")
        #expect(SidebarDeviceFormatting.sectionScopedName(for: enLocal) == "MacBook Air")
        #expect(SidebarDeviceFormatting.sectionScopedName(for: plainLocal) == "Chars-Mac")
        #expect(SidebarDeviceFormatting.sectionScopedName(for: remoteHost) == "Local · Staging")
    }

    @Test func collapsedStorageTogglesAndPersistsDeterministically() {
        #expect(SidebarCollapsedStorage.decode("not-json").isEmpty)

        var json = "[]"
        json = SidebarCollapsedStorage.toggling("remote-2", in: json)
        json = SidebarCollapsedStorage.toggling("local-1", in: json)
        #expect(SidebarCollapsedStorage.decode(json) == ["local-1", "remote-2"])
        #expect(json == #"["local-1","remote-2"]"#)

        json = SidebarCollapsedStorage.toggling("local-1", in: json)
        #expect(SidebarCollapsedStorage.decode(json) == ["remote-2"])

        json = SidebarCollapsedStorage.toggling("remote-2", in: json)
        #expect(SidebarCollapsedStorage.decode(json).isEmpty)
        #expect(json == "[]")
    }
}
