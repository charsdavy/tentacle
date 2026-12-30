import Foundation
import Testing
import ConnectAPI

struct HostEndpointsTests {
    @Test(arguments: ["100.64.0.1", "mac.tail1234.ts.net"])
    func tailscaleHostRequestsStillRequireHTTPSAndPin(host: String) throws {
        for scheme in ["http", "https"] {
            let url = try #require(URL(string: "\(scheme)://\(host):8443"))
            let pin = scheme == "http" ? String(repeating: "a", count: 64) : nil
            let client = HostClient(connection: HostConnection(hostId: "test", baseURL: url, token: "token", certificateSHA256: pin))
            #expect(throws: ServiceError.self) { try client.request("v1/info") }
        }
    }

    @Test func masterSharingSwitchCoversAllInboundRoutes() {
        for direct in [false, true] {
            for requested in [false, true] {
                for listening in [false, true] {
                    let enabled = HostEndpoints.isSharingEnabled(
                        direct: direct, tailscaleRequested: requested, tailscaleListening: listening
                    )
                    #expect(enabled == [direct, requested, listening].contains(true))
                }
            }
        }
    }

    @Test func normalizesEndpointsAndRejectsInsecureURLs() {
        let normalized = HostEndpoints.normalizeEndpoints([
            " 192.168.1.20 ",
            "https://192.168.1.20:8443/",
            "http://insecure.local:8443",
            "https://user:pass@bad.local:8443",
            "https://mac.local/extra-path",
            "https://100.80.1.2:9443",
        ])
        #expect(normalized == ["https://192.168.1.20:8443", "https://100.80.1.2:9443"])
    }

    @Test func distinguishesLoopbackWildcardAndNetworkListenAddresses() {
        #expect(HostEndpoints.isLoopbackListenAddress("https://127.0.0.1:8443"))
        #expect(HostEndpoints.isLoopbackListenAddress("https://localhost:8443"))
        #expect(HostEndpoints.isLoopbackListenAddress("https://[::1]:8443"))
        #expect(!HostEndpoints.isLoopbackListenAddress("https://0.0.0.0:8443"))
        #expect(!HostEndpoints.isLoopbackListenAddress("https://[::]:8443"))
        #expect(!HostEndpoints.isLoopbackListenAddress("https://192.168.1.20:8443"))

        #expect(HostEndpoints.isWildcardListenAddress("https://0.0.0.0:8443"))
        #expect(HostEndpoints.isWildcardListenAddress("https://[::]:8443"))
        #expect(!HostEndpoints.isWildcardListenAddress("https://127.0.0.1:8443"))
        #expect(!HostEndpoints.isWildcardListenAddress("https://192.168.1.20:8443"))

        // Pairing target check rejects both loopback and wildcard addresses.
        #expect(HostEndpoints.isLoopbackEndpoint("https://127.0.0.1:8443"))
        #expect(HostEndpoints.isLoopbackEndpoint("https://0.0.0.0:8443"))
        #expect(HostEndpoints.isLoopbackEndpoint("https://[::]:8443"))
        #expect(!HostEndpoints.isLoopbackEndpoint("https://192.168.1.20:8443"))
        #expect(!HostEndpoints.isLoopbackEndpoint("https://100.80.1.2:8443"))
    }

    @Test func extractsListenPortAndSchemeWithDefaults() {
        #expect(HostEndpoints.listenPort(of: "https://[::]:8443") == 8443)
        #expect(HostEndpoints.listenPort(of: "https://0.0.0.0:9443") == 9443)
        #expect(HostEndpoints.listenPort(of: "https://192.168.1.20") == 8443)
        #expect(HostEndpoints.listenPort(of: nil) == 8443)

        #expect(HostEndpoints.listenScheme(of: "https://[::]:8443") == "HTTPS")
        #expect(HostEndpoints.listenScheme(of: "http://127.0.0.1:8080") == "HTTP")
        #expect(HostEndpoints.listenScheme(of: nil) == "HTTPS")
    }

    @Test func resolvesListeningModeForStoppedLoopbackWildcardAndSpecificEndpoints() {
        let detected = [
            DiscoveredEndpoint(url: "https://100.80.1.2:8443", kind: .tailscale),
            DiscoveredEndpoint(url: "https://192.168.1.20:8443", kind: .lan),
            DiscoveredEndpoint(url: "https://mac.local:8443", kind: .bonjour),
        ]

        #expect(
            HostEndpoints.listeningMode(baseURL: "https://[::]:8443", running: false, detectedEndpoints: detected)
                == .stopped
        )
        #expect(
            HostEndpoints.listeningMode(baseURL: nil, running: true, detectedEndpoints: detected)
                == .stopped
        )
        #expect(
            HostEndpoints.listeningMode(baseURL: "https://127.0.0.1:8443", running: true, detectedEndpoints: detected)
                == .loopback(baseURL: "https://127.0.0.1:8443")
        )
        #expect(
            HostEndpoints.listeningMode(baseURL: "https://[::]:8443", running: true, detectedEndpoints: detected)
                == .networkAllInterfaces(scheme: "HTTPS", port: 8443, endpoints: detected)
        )
        #expect(
            HostEndpoints.listeningMode(baseURL: "https://0.0.0.0:9443", running: true, detectedEndpoints: [])
                == .networkAllInterfaces(scheme: "HTTPS", port: 9443, endpoints: [])
        )
        #expect(
            HostEndpoints.listeningMode(baseURL: "https://192.168.1.20:8443", running: true, detectedEndpoints: detected)
                == .networkSpecific(baseURL: "https://192.168.1.20:8443")
        )
    }

    @Test func detectsTailscaleIPv4AndMagicDNSHosts() {
        #expect(HostEndpoints.isTailscaleHost("100.64.0.1"))
        #expect(HostEndpoints.isTailscaleHost("100.127.255.254"))
        #expect(HostEndpoints.isTailscaleHost("tentacle-host-mac.tail1234.ts.net"))
        #expect(HostEndpoints.isTailscaleAddress(URL(string: "https://100.80.1.2:8443")!))
        #expect(HostEndpoints.isTailscaleAddress(URL(string: "https://mac.tail1234.ts.net:8443")!))

        #expect(!HostEndpoints.isTailscaleHost("100.63.255.254"))
        #expect(!HostEndpoints.isTailscaleHost("100.128.0.1"))
        #expect(!HostEndpoints.isTailscaleHost("192.168.1.20"))
        #expect(!HostEndpoints.isTailscaleHost("macbook.local"))
        #expect(!HostEndpoints.isTailscaleAddress(URL(string: "https://192.168.1.20:8443")!))
    }

    @Test func mergesAndDeduplicatesEndpointsPreservingPriority() {
        let embedded = [
            DiscoveredEndpoint(url: "https://100.80.1.2:8443/", kind: .tailscale),
            DiscoveredEndpoint(url: "https://mac.tail1234.ts.net:8443", kind: .tailscale),
        ]
        let system = [
            DiscoveredEndpoint(url: "https://100.80.1.2:8443", kind: .tailscale),
            DiscoveredEndpoint(url: "https://192.168.1.20:8443", kind: .lan),
        ]
        let merged = HostEndpoints.mergeEndpoints([embedded, system])
        #expect(merged.map(\.url) == [
            "https://100.80.1.2:8443",
            "https://mac.tail1234.ts.net:8443",
            "https://192.168.1.20:8443",
        ])
    }

    @Test func sanitizesEmbeddedClientHostnames() {
        #expect(EmbeddedTailscaleManager.sanitizeHostname("My iPhone 16 Pro", prefix: "tentacle-ios") == "tentacle-ios-my-iphone-16-pro")
        #expect(EmbeddedTailscaleManager.sanitizeHostname("MacBook-Pro.local", prefix: "tentacle-client") == "tentacle-client-macbook-pro")
    }

}
