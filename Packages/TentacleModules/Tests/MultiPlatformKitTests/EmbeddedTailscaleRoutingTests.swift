import Foundation
import Testing
@testable import ConnectAPI
@testable import MultiPlatformKit

private actor MutableProxyBox {
    var proxy: TailscaleProxyEndpoint?
    init(_ proxy: TailscaleProxyEndpoint?) { self.proxy = proxy }
    func set(_ proxy: TailscaleProxyEndpoint?) { self.proxy = proxy }
    func get() -> TailscaleProxyEndpoint? { proxy }
}

struct EmbeddedTailscaleRoutingTests {
    @Test func routesOnlyTailscaleAddressesThroughEmbeddedProxyAndRotatesOnPortChange() async throws {
        let box = MutableProxyBox(
            TailscaleProxyEndpoint(host: "127.0.0.1", port: 51001, username: "tsnet", password: "cred-1")
        )
        let provider: @Sendable () async throws -> TailscaleProxyEndpoint? = {
            await box.get()
        }

        // LAN endpoints bypass the embedded Tailscale proxy.
        let lanClient = HostClient(
            connection: HostConnection(hostId: "lan", baseURL: URL(string: "https://192.168.1.20:8443")!, token: "tok"),
            requiresPin: false,
            sshConfigurationFile: nil,
            tailscaleProxyProvider: provider
        )
        let lanSession = try await lanClient.activeSession()
        #expect(lanSession === lanClient.session)
        #expect(lanSession.configuration.proxyConfigurations.isEmpty)

        // Tailscale IPv4 and MagicDNS endpoints route through the active SOCKS5 loopback proxy.
        let tsClient = HostClient(
            connection: HostConnection(hostId: "ts", baseURL: URL(string: "https://100.80.1.2:8443")!, token: "tok"),
            requiresPin: false,
            sshConfigurationFile: nil,
            tailscaleProxyProvider: provider
        )
        let firstSession = try await tsClient.activeSession()
        #expect(firstSession !== tsClient.session)
        #expect(firstSession.configuration.proxyConfigurations.count == 1)

        // Same proxy endpoint reuses the cached proxied session.
        let secondSession = try await tsClient.activeSession()
        #expect(secondSession === firstSession)

        // New loopback proxy port (e.g. after iOS foreground recovery) rotates to a fresh session.
        await box.set(TailscaleProxyEndpoint(host: "127.0.0.1", port: 51002, username: "tsnet", password: "cred-2"))
        let rotatedSession = try await tsClient.activeSession()
        #expect(rotatedSession !== firstSession)
        #expect(rotatedSession.configuration.proxyConfigurations.count == 1)

        // Turning off embedded Tailscale falls back to direct system session.
        await box.set(nil)
        let directSession = try await tsClient.activeSession()
        #expect(directSession === tsClient.session)
    }

    @Test func parsesSameAccountTentacleHostPeersAndFiltersOutOthers() throws {
        let json = """
        {
          "BackendState": "Running",
          "TailscaleIPs": ["100.80.0.10", "fd7a::10"],
          "CurrentTailnet": { "Name": "alice.ts.net" },
          "Self": {
            "ID": "nSelf",
            "HostName": "tentacle-ios-iphone",
            "DNSName": "tentacle-ios-iphone.alice.ts.net.",
            "OS": "iOS",
            "UserID": 42,
            "TailscaleIPs": ["100.80.0.10"],
            "Online": true
          },
          "User": {
            "42": { "LoginName": "alice@example.com", "DisplayName": "Alice" }
          },
          "Peer": {
            "node-mac-studio": {
              "ID": "nStudio",
              "HostName": "tentacle-host-mac-studio",
              "DNSName": "tentacle-host-mac-studio.alice.ts.net.",
              "OS": "macOS",
              "UserID": 42,
              "TailscaleIPs": ["100.80.0.21"],
              "Online": false
            },
            "node-mbp": {
              "ID": "nMBP",
              "HostName": "tentacle-host-macbook-pro",
              "DNSName": "tentacle-host-macbook-pro.alice.ts.net.",
              "OS": "macOS",
              "UserID": 42,
              "TailscaleIPs": ["100.80.0.20"],
              "Online": true,
              "Active": true
            },
            "node-other-user": {
              "ID": "nOtherUser",
              "HostName": "tentacle-host-bob-mac",
              "DNSName": "tentacle-host-bob-mac.alice.ts.net.",
              "OS": "macOS",
              "UserID": 99,
              "TailscaleIPs": ["100.80.0.30"],
              "Online": true
            },
            "node-tagged": {
              "ID": "nTagged",
              "HostName": "tentacle-host-ci-runner",
              "DNSName": "tentacle-host-ci-runner.alice.ts.net.",
              "OS": "macOS",
              "UserID": 42,
              "Tags": ["tag:ci"],
              "TailscaleIPs": ["100.80.0.31"],
              "Online": true
            },
            "node-non-host": {
              "ID": "nClient",
              "HostName": "tentacle-client-macbook-air",
              "DNSName": "tentacle-client-macbook-air.alice.ts.net.",
              "OS": "macOS",
              "UserID": 42,
              "TailscaleIPs": ["100.80.0.32"],
              "Online": true
            }
          }
        }
        """

        let snapshot = try EmbeddedTailscaleManager.parseStatusSnapshot(from: Data(json.utf8))
        #expect(snapshot.selfNodeID == "nSelf")
        #expect(snapshot.accountLoginName == "alice@example.com")
        #expect(snapshot.state == .running(ipv4: "100.80.0.10", dnsName: "tentacle-ios-iphone.alice.ts.net", tailnet: "alice.ts.net"))
        #expect(snapshot.peers.count == 2)
        // Online peer comes first, offline peer second.
        #expect(snapshot.peers[0].id == "nMBP")
        #expect(snapshot.peers[0].displayName == "macbook-pro")
        #expect(snapshot.peers[0].online == true)
        #expect(snapshot.peers[0].preferredURL() == URL(string: "https://100.80.0.20:8443"))
        #expect(snapshot.peers[1].id == "nStudio")
        #expect(snapshot.peers[1].displayName == "mac-studio")
        #expect(snapshot.peers[1].online == false)
    }

    @Test @MainActor func workspaceModelConnectsAndReauthorizesTailscalePeerSeamlessly() async throws {
        final class FakeService: WorkspaceService, @unchecked Sendable {
            var failInfo = false
            var infoName = "Studio Mac"
            let hostID: String
            init(hostID: String) { self.hostID = hostID }
            func info() async throws -> HostInfo {
                if failInfo { throw ServiceError("unauthorized", httpStatus: 401) }
                return HostInfo(capabilities: ["terminal", "workspace"], protocolVersion: 1, hostId: hostID, name: infoName)
            }
            func sessions() async throws -> [RemoteSession] { [] }
            func workspace() async throws -> RemoteWorkspaceDocument { .init() }
            func saveWorkspace(_ document: RemoteWorkspaceDocument) async throws -> RemoteWorkspaceDocument { document }
            func create(title: String, cwd: String, script: String, requestId: String) async throws -> RemoteSession {
                fatalError("unused")
            }
            func close(_ id: String) async throws {}
            func renameSession(_ id: String, title: String) async throws {}
        }

        let peer = TailscalePeerDevice(
            id: "nStudio",
            hostName: "tentacle-host-studio",
            ipv4: "100.80.0.50",
            dnsName: "tentacle-host-studio.alice.ts.net",
            os: "macOS",
            online: true
        )

        var authorizeCalls = 0
        var services: [String: FakeService] = [:]
        let model = WorkspaceModel(
            connections: [],
            makeClient: { conn in
                if let existing = services[conn.token] { return existing }
                let svc = FakeService(hostID: conn.hostId)
                services[conn.token] = svc
                return svc
            },
            authorizeTailscalePeer: { target in
                authorizeCalls += 1
                return HostConnection(
                    hostId: "host-studio-1",
                    baseURL: target.preferredURL()!,
                    token: "tok-\(authorizeCalls)",
                    certificateSHA256: String(repeating: "a", count: 64),
                    displayName: "Studio Mac",
                    tailscaleNodeID: target.id
                )
            }
        )

        // First connect authorizes and saves connection with tailscaleNodeID.
        let first = try await model.connectTailscalePeer(peer)
        #expect(authorizeCalls == 1)
        #expect(first.hostId == "host-studio-1")
        #expect(first.tailscaleNodeID == "nStudio")
        #expect(model.selectedHostID == "host-studio-1")

        // Second connect reuses existing healthy connection without re-authorizing.
        let second = try await model.connectTailscalePeer(peer)
        #expect(authorizeCalls == 1)
        #expect(second.token == "tok-1")

        let moved = TailscalePeerDevice(
            id: peer.id, hostName: peer.hostName, ipv4: "100.110.20.30",
            dnsName: peer.dnsName, os: peer.os, online: true
        )
        let reused = try await model.connectTailscalePeer(moved)
        #expect(reused.token == first.token)
        #expect(authorizeCalls == 1)

        // If the existing token is revoked / fails, re-authorizes transparently.
        services["tok-1"]?.failInfo = true
        let refreshed = try await model.connectTailscalePeer(peer)
        #expect(authorizeCalls == 2)
        #expect(refreshed.token == "tok-2")
        #expect(model.connections.count == 1)
    }

    @Test @MainActor func externalBackendUnifiesEnableDiscoveryProxyAndRotation() async throws {
        actor FakeHostBackendState {
            var enabled = false
            var signedOutCount = 0
            var bridge: TailscaleLoopbackBridge?
            var statusJSON: Data = Data()

            func setEnabled(_ value: Bool) { enabled = value }
            func isEnabled() -> Bool { enabled }
            func setBridge(_ value: TailscaleLoopbackBridge?) { bridge = value }
            func getBridge() -> TailscaleLoopbackBridge? { bridge }
            func setStatusJSON(_ data: Data) { statusJSON = data }
            func getStatusJSON() -> Data { statusJSON }
            func recordSignOut() {
                signedOutCount += 1
                enabled = false
                bridge = nil
            }
            func getSignedOutCount() -> Int { signedOutCount }
        }

        let state = FakeHostBackendState()
        let firstBridge = TailscaleLoopbackBridge(
            generation: 1,
            proxy: TailscaleProxyEndpoint(host: "127.0.0.1", port: 52001, username: "tsnet", password: "pw1"),
            localAPIKey: "api1"
        )
        let secondBridge = TailscaleLoopbackBridge(
            generation: 2,
            proxy: TailscaleProxyEndpoint(host: "127.0.0.1", port: 52002, username: "tsnet", password: "pw2"),
            localAPIKey: "api2"
        )

        let runningJSON = Data("""
        {
          "BackendState": "Running",
          "TailscaleIPs": ["100.80.0.10"],
          "CurrentTailnet": { "Name": "alice.ts.net" },
          "Self": {
            "ID": "nMacA",
            "HostName": "tentacle-host-mac-a",
            "DNSName": "tentacle-host-mac-a.alice.ts.net.",
            "OS": "macOS",
            "UserID": 42,
            "TailscaleIPs": ["100.80.0.10"],
            "Online": true
          },
          "User": {
            "42": { "LoginName": "alice@example.com", "DisplayName": "Alice" }
          },
          "Peer": {
            "self-node": {
              "ID": "nMacA",
              "HostName": "tentacle-host-mac-a",
              "DNSName": "tentacle-host-mac-a.alice.ts.net.",
              "OS": "macOS",
              "UserID": 42,
              "TailscaleIPs": ["100.80.0.10"],
              "Online": true
            },
            "mac-b": {
              "ID": "nMacB",
              "HostName": "tentacle-host-mac-b",
              "DNSName": "tentacle-host-mac-b.alice.ts.net.",
              "OS": "macOS",
              "UserID": 42,
              "TailscaleIPs": ["100.80.0.22"],
              "Online": true
            },
            "mac-c-client-only": {
              "ID": "nMacC",
              "HostName": "tentacle-client-mac-c",
              "DNSName": "tentacle-client-mac-c.alice.ts.net.",
              "OS": "macOS",
              "UserID": 42,
              "TailscaleIPs": ["100.80.0.23"],
              "Online": true
            }
          }
        }
        """.utf8)
        await state.setStatusJSON(runningJSON)

        let backend = ExternalTailscaleBackend(
            isEnabled: { await state.isEnabled() },
            setEnabled: { enabled in
                await state.setEnabled(enabled)
                await state.setBridge(enabled ? firstBridge : nil)
            },
            signOut: { await state.recordSignOut() },
            ensureBridge: { _ in await state.getBridge() },
            currentBridge: { await state.getBridge() },
            isHostUserStopped: { false },
            fetchStatusData: { _ in await state.getStatusJSON() }
        )

        let manager = EmbeddedTailscaleManager(externalBackend: backend)
        #expect(manager.isUsingExternalBackend)
        #expect(!manager.enabled)
        #expect(try await manager.activeLoopbackProxy() == nil)

        // Enabling once brings up the unified node, excludes self (even when sharing as tentacle-host-*),
        // ignores client-only peers, and exposes the SOCKS5 proxy.
        await manager.setEnabled(true)
        #expect(manager.enabled)
        #expect(manager.isRunning)
        #expect(manager.selfNodeID == "nMacA")
        #expect(manager.accountLoginName == "alice@example.com")
        #expect(manager.peers.count == 1)
        #expect(manager.peers.first?.id == "nMacB")
        let initialGeneration = manager.proxyGeneration
        #expect(initialGeneration == 1)
        #expect(try await manager.activeLoopbackProxy() == firstBridge.proxy)

        let saved = URL(string: "https://100.80.0.22:9443/v1/sessions/a/terminal?clientId=x%2By")!
        #expect(try manager.routedURL(saved, nodeID: "nMacB") == saved)
        let moved = String(decoding: runningJSON, as: UTF8.self)
            .replacingOccurrences(of: "100.80.0.22", with: "100.110.20.30")
        await state.setStatusJSON(Data(moved.utf8))
        await manager.refreshPeers()
        let routed = try manager.routedURL(saved, nodeID: "nMacB")
        #expect(routed.absoluteString == "https://100.110.20.30:9443/v1/sessions/a/terminal?clientId=x%2By")
        let dns = URL(string: "https://tentacle-host-mac-b.alice.ts.net:9443/v1/info")!
        #expect(try manager.routedURL(dns, nodeID: "nMacB") == dns)
        let other = HostConnection(hostId: "old", baseURL: routed, token: "old", tailscaleNodeID: "old-node")
        #expect(manager.peers.first?.matches(connection: other) == false)
        #expect(throws: ServiceError.self) { try manager.routedURL(routed, nodeID: "old-node") }

        // When the host restarts and rotates its loopback bridge, generation increments and new proxy is used.
        await state.setBridge(secondBridge)
        await manager.refreshPeers()
        #expect(manager.proxyGeneration == initialGeneration + 1)
        #expect(try await manager.activeLoopbackProxy() == secondBridge.proxy)

        // Signing out resets both backend and client state cleanly.
        await manager.signOut()
        #expect(!manager.enabled)
        #expect(manager.state == .disabled)
        #expect(manager.peers.isEmpty)
        #expect(await state.getSignedOutCount() == 1)
        #expect(try await manager.activeLoopbackProxy() == nil)
    }

    @Test func hostConnectionRemoteHostAddressExtractsControlledDeviceIP() throws {
        let local = HostConnection(
            hostId: "local-1",
            baseURL: URL(string: "https://127.0.0.1:8443")!,
            token: "tok"
        )
        #expect(local.remoteHostAddress == nil)

        let lan = HostConnection(
            hostId: "lan-1",
            baseURL: URL(string: "https://192.168.1.42:8443")!,
            token: "tok"
        )
        #expect(lan.remoteHostAddress == "192.168.1.42")

        let ipv6 = HostConnection(
            hostId: "ipv6-1",
            baseURL: URL(string: "https://[fd7a:115c:a1e0::1]:8443")!,
            token: "tok"
        )
        #expect(ipv6.remoteHostAddress == "fd7a:115c:a1e0::1")

        let ssh = HostConnection(
            hostId: "ssh-1",
            baseURL: URL(string: "https://127.0.0.1:8443")!,
            token: "tok",
            ssh: try SSHHostConfiguration(address: "alice@192.168.1.88:2222")
        )
        #expect(ssh.remoteHostAddress == "192.168.1.88")
    }

    @Test func tailscalePeerDisplayAddressPrefersIPv4WithConnectionAndDNSFallbacks() {
        let connection = HostConnection(
            hostId: "mac-b",
            baseURL: URL(string: "https://100.80.0.99:8443")!,
            token: "tok"
        )

        let peerWithIP = TailscalePeerDevice(
            id: "n1",
            hostName: "tentacle-host-studio",
            ipv4: "100.80.0.22",
            dnsName: "tentacle-host-studio.alice.ts.net",
            os: "macOS",
            online: true
        )
        #expect(peerWithIP.displayAddress(fallbackConnection: connection) == "100.80.0.22")

        let peerWithoutIPWithConnection = TailscalePeerDevice(
            id: "n2",
            hostName: "tentacle-host-mini",
            ipv4: nil,
            dnsName: "tentacle-host-mini.alice.ts.net",
            os: "macOS",
            online: true
        )
        #expect(peerWithoutIPWithConnection.displayAddress(fallbackConnection: connection) == "100.80.0.99")
        #expect(peerWithoutIPWithConnection.displayAddress(fallbackConnection: nil) == "tentacle-host-mini.alice.ts.net")

        let peerWithoutAnyAddress = TailscalePeerDevice(
            id: "n3",
            hostName: "tentacle-host-empty",
            ipv4: "   ",
            dnsName: "",
            os: "macOS",
            online: false
        )
        #expect(peerWithoutAnyAddress.displayAddress(fallbackConnection: nil) == nil)
    }
}
