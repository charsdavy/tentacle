import Foundation

/// Multi-endpoint routing helper that races candidate URLs for the same Host
/// (for example LAN Direct vs Tailscale) and prefers a direct LAN connection
/// when both succeed within the same race window (modeled after Orca's
/// `racePairingCandidates` and `MobileEndpointSupervisor`).
public enum EndpointSupervisor {
    public static let directReturnProbeInterval: TimeInterval = 45
    public static let directPreferenceWindowNanos: UInt64 = 75_000_000 // 75ms

    /// Deduplicates candidate endpoints and orders direct (non-Tailscale) URLs first.
    public static func orderedCandidates(primary: URL, alternates: [URL]?) -> [URL] {
        var seen = Set<String>()
        var direct: [URL] = []
        var tailscale: [URL] = []
        for url in [primary] + (alternates ?? []) {
            let key = url.absoluteString.lowercased()
            guard seen.insert(key).inserted else { continue }
            if HostEndpoints.isTailscaleAddress(url) {
                tailscale.append(url)
            } else {
                direct.append(url)
            }
        }
        return direct + tailscale
    }

    /// Returns a direct LAN endpoint to probe for return when currently routed
    /// over Tailscale on Wi-Fi and the probe interval has elapsed.
    public static func directReturnCandidate(
        activeURL: URL,
        alternates: [URL]?,
        isOnWiFi: Bool,
        lastProbeAt: Date?,
        now: Date = Date()
    ) -> URL? {
        guard isOnWiFi, HostEndpoints.isTailscaleAddress(activeURL) else { return nil }
        if let lastProbeAt, now.timeIntervalSince(lastProbeAt) < directReturnProbeInterval {
            return nil
        }
        return orderedCandidates(primary: activeURL, alternates: alternates)
            .first { !HostEndpoints.isTailscaleAddress($0) }
    }

    /// Concurrently probes candidate endpoints. If a Tailscale endpoint responds first,
    /// waits briefly (`directPreferenceWindowNanos`) to let a direct LAN endpoint win
    /// deterministically when on the same local network.
    public static func raceEndpoints(
        _ candidates: [URL],
        directPreferenceWindowNanos: UInt64 = EndpointSupervisor.directPreferenceWindowNanos,
        probe: @escaping @Sendable (URL) async -> Bool
    ) async -> URL? {
        guard !candidates.isEmpty else { return nil }
        if candidates.count == 1 {
            return await probe(candidates[0]) ? candidates[0] : nil
        }
        let hasDirect = candidates.contains { !HostEndpoints.isTailscaleAddress($0) }

        return await withTaskGroup(of: (URL, Bool).self, returning: URL?.self) { group in
            for url in candidates {
                group.addTask {
                    let ok = await probe(url)
                    return (url, ok)
                }
            }

            var firstTailscaleWinner: URL?
            var deadlineTask: Task<Void, Never>?

            while let (url, ok) = await group.next() {
                guard ok else { continue }
                if !HostEndpoints.isTailscaleAddress(url) {
                    deadlineTask?.cancel()
                    group.cancelAll()
                    return url
                }
                if firstTailscaleWinner == nil {
                    firstTailscaleWinner = url
                    if !hasDirect {
                        group.cancelAll()
                        return url
                    }
                    // Give direct LAN candidates a short window to finish before settling on Tailscale.
                    let window = directPreferenceWindowNanos
                    deadlineTask = Task {
                        try? await Task.sleep(nanoseconds: window)
                    }
                    await deadlineTask?.value
                    // Check if any direct candidate already completed while we waited;
                    // otherwise cancel remaining slow probes and use Tailscale.
                    group.cancelAll()
                    while let (otherURL, otherOK) = await group.next() {
                        if otherOK && !HostEndpoints.isTailscaleAddress(otherURL) {
                            return otherURL
                        }
                    }
                    return firstTailscaleWinner
                }
            }
            deadlineTask?.cancel()
            return firstTailscaleWinner
        }
    }
}
