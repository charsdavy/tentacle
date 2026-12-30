import Foundation
import TentacleKit
#if canImport(Darwin)
import Darwin
#endif

/// Category of a reachable host endpoint discovered on this Mac.
public enum HostEndpointKind: String, Sendable, Equatable, Hashable {
    case tailscale
    case lan
    case bonjour
}

/// A reachable host endpoint with its network category.
public struct DiscoveredEndpoint: Sendable, Equatable, Hashable, Identifiable {
    public let url: String
    public let kind: HostEndpointKind
    public var id: String { url }

    public init(url: String, kind: HostEndpointKind) {
        self.url = url
        self.kind = kind
    }
}

/// Structured summary of how the local Host service is currently listening.
public enum HostListeningMode: Equatable, Sendable {
    case stopped
    case loopback(baseURL: String)
    case networkAllInterfaces(scheme: String, port: Int, endpoints: [DiscoveredEndpoint])
    case networkSpecific(baseURL: String)
}

/// Addresses for direct LAN and Tailscale connections.
public enum HostEndpoints {
    /// A pending opt-in or a listener still draining must keep the master switch on.
    public static func isSharingEnabled(
        direct: Bool, tailscaleRequested: Bool, tailscaleListening: Bool
    ) -> Bool {
        direct || tailscaleRequested || tailscaleListening
    }

    public static func normalizeEndpoints(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in raw {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let withScheme = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
            guard var parts = URLComponents(string: withScheme),
                  parts.scheme?.lowercased() == "https",
                  let host = parts.host, !host.isEmpty,
                  parts.user == nil, parts.password == nil,
                  parts.query == nil, parts.fragment == nil,
                  parts.path.isEmpty || parts.path == "/" else { continue }
            parts.scheme = "https"
            if parts.port == nil { parts.port = 8443 }
            parts.path = ""
            if let normalized = parts.url?.absoluteString, seen.insert(normalized).inserted {
                result.append(normalized)
            }
        }
        return result
    }

    /// Lists address candidates; reachability and host identity are verified when pairing.
    /// Prefer the VPN address range for connections that must work across networks.
    public static func discoverReachableEndpoints(port: Int = 8443) -> [String] {
        discoverReachableEndpointDetails(port: port).map(\.url)
    }

    /// Lists discovered reachable endpoints together with their network type (Tailscale, LAN, Bonjour).
    public static func discoverReachableEndpointDetails(port: Int = 8443) -> [DiscoveredEndpoint] {
        var rawCandidates: [(url: String, kind: HostEndpointKind)] = []
        var tailscaleIPs: [String] = []
        var lanIPs: [String] = []
        #if canImport(Darwin)
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&interfaces) == 0, let first = interfaces {
            defer { freeifaddrs(first) }
            var cursor: UnsafeMutablePointer<ifaddrs>? = first
            while let current = cursor {
                let flags = Int32(current.pointee.ifa_flags)
                let isUp = (flags & IFF_UP) != 0
                let isLoopback = (flags & IFF_LOOPBACK) != 0
                if isUp, !isLoopback, let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                    var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    let result = getnameinfo(
                        addr,
                        socklen_t(addr.pointee.sa_len),
                        &hostBuffer,
                        socklen_t(hostBuffer.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    )
                    if result == 0 {
                        let ip = String(decoding: hostBuffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                        if isTailscaleCGNAT(ip) {
                            tailscaleIPs.append("https://\(ip):\(port)")
                        } else if !ip.hasPrefix("169.254.") {
                            lanIPs.append("https://\(ip):\(port)")
                        }
                    }
                }
                cursor = current.pointee.ifa_next
            }
        }
        #endif

        let hostName = ProcessInfo.processInfo.hostName
        let bonjourEndpoint: String? = (!hostName.isEmpty && hostName != "localhost")
            ? "https://\(hostName.hasSuffix(".local") ? hostName : "\(hostName).local"):\(port)"
            : nil

        rawCandidates.append(contentsOf: tailscaleIPs.map { ($0, .tailscale) })
        rawCandidates.append(contentsOf: lanIPs.map { ($0, .lan) })
        if let bonjourEndpoint { rawCandidates.append((bonjourEndpoint, .bonjour)) }

        var seen = Set<String>()
        var result: [DiscoveredEndpoint] = []
        for candidate in rawCandidates {
            guard let normalized = normalizeEndpoints([candidate.url]).first,
                  seen.insert(normalized).inserted else { continue }
            result.append(DiscoveredEndpoint(url: normalized, kind: candidate.kind))
        }
        return result
    }

    /// Returns `true` if the endpoint is non-routable as a remote pairing target
    /// (loopback or wildcard bind addresses).
    public static func isLoopbackEndpoint(_ raw: String) -> Bool {
        isLoopbackListenAddress(raw) || isWildcardListenAddress(raw)
    }

    /// Returns `true` if a server listen address is bound strictly to loopback.
    public static func isLoopbackListenAddress(_ raw: String) -> Bool {
        guard let host = normalizedHost(from: raw) else { return false }
        return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
    }

    /// Returns `true` if a server listen address is bound to all interfaces (`0.0.0.0` or `[::]`).
    public static func isWildcardListenAddress(_ raw: String) -> Bool {
        guard let host = normalizedHost(from: raw) else { return false }
        return ["0.0.0.0", "::", "[::]"].contains(host)
    }

    public static func listenPort(of raw: String?, defaultPort: Int = 8443) -> Int {
        guard let raw else { return defaultPort }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return defaultPort }
        let withScheme = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        return URLComponents(string: withScheme)?.port ?? defaultPort
    }

    public static func listenScheme(of raw: String?, defaultScheme: String = "HTTPS") -> String {
        guard let raw else { return defaultScheme }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("://"),
              let scheme = URLComponents(string: trimmed)?.scheme,
              !scheme.isEmpty else { return defaultScheme }
        return scheme.uppercased()
    }

    public static func listeningMode(
        baseURL: String?,
        running: Bool,
        detectedEndpoints: [DiscoveredEndpoint]
    ) -> HostListeningMode {
        guard running, let baseURL = baseURL?.trimmingCharacters(in: .whitespacesAndNewlines), !baseURL.isEmpty else {
            return .stopped
        }
        if isLoopbackListenAddress(baseURL) {
            return .loopback(baseURL: baseURL)
        }
        if isWildcardListenAddress(baseURL) {
            return .networkAllInterfaces(
                scheme: listenScheme(of: baseURL),
                port: listenPort(of: baseURL),
                endpoints: detectedEndpoints
            )
        }
        return .networkSpecific(baseURL: baseURL)
    }

    private static func normalizedHost(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        return URLComponents(string: withScheme)?.host?.lowercased()
    }

    /// Returns `true` when the URL targets a Tailscale IPv4 (`100.64.0.0/10`) or MagicDNS (`.ts.net`) host.
    public static func isTailscaleAddress(_ url: URL) -> Bool {
        guard let host = url.host else { return false }
        return isTailscaleHost(host)
    }

    /// Returns `true` when the host string is a Tailscale IPv4 (`100.64.0.0/10`) or MagicDNS (`.ts.net`) host.
    public static func isTailscaleHost(_ host: String) -> Bool {
        let lower = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasSuffix(".ts.net") { return true }
        return isTailscaleCGNAT(lower)
    }

    /// Merges discovered endpoints, preserving priority order and deduplicating normalized URLs.
    public static func mergeEndpoints(_ groups: [[DiscoveredEndpoint]]) -> [DiscoveredEndpoint] {
        var seen = Set<String>()
        var result: [DiscoveredEndpoint] = []
        for group in groups {
            for item in group {
                guard let normalized = normalizeEndpoints([item.url]).first,
                      seen.insert(normalized).inserted else { continue }
                result.append(DiscoveredEndpoint(url: normalized, kind: item.kind))
            }
        }
        return result
    }

    /// Tailscale / CGNAT range 100.64.0.0/10 (`100.64.x.x` – `100.127.x.x`).
    private static func isTailscaleCGNAT(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 100 && (64...127).contains(parts[1])
    }
}
