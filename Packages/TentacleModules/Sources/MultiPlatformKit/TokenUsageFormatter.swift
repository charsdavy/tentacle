import Foundation
import TentacleKit
import ConnectAPI

public enum TokenUsageFormatter {
    public static func compactCount(_ count: Int64) -> String {
        let value = max(0, count)
        if value < 1_000 {
            return "\(value)"
        }
        if value < 1_000_000 {
            return formatScaled(Double(value) / 1_000.0, suffix: "K")
        }
        if value < 1_000_000_000 {
            return formatScaled(Double(value) / 1_000_000.0, suffix: "M")
        }
        return formatScaled(Double(value) / 1_000_000_000.0, suffix: "B")
    }

    public static func exactCount(_ count: Int64) -> String {
        max(0, count).formatted(.number)
    }

    public static func contextPercent(_ usage: RemoteSessionTokenUsage) -> Int? {
        guard let contextTokens = usage.contextTokens,
              let contextWindow = usage.contextWindow,
              contextTokens > 0,
              contextWindow > 0 else {
            return nil
        }
        let ratio = (Double(contextTokens) / Double(contextWindow)) * 100.0
        return max(1, min(100, Int(ratio.rounded())))
    }

    /// Ultra-compact pill label suitable for sidebar rows, list cells, and nav bars (e.g. `42.5K`).
    public static func compactSessionBadge(_ usage: RemoteSessionTokenUsage?) -> String? {
        guard let usage, usage.totalTokens > 0 else { return nil }
        return compactCount(usage.totalTokens)
    }

    /// Compact label with context percentage when window size is known (e.g. `42.5K · 18%`).
    public static func compactSessionWithContext(_ usage: RemoteSessionTokenUsage?) -> String? {
        guard let usage, usage.totalTokens > 0 else { return nil }
        let total = compactCount(usage.totalTokens)
        if let pct = contextPercent(usage) {
            return "\(total) · \(pct)%"
        }
        return total
    }

    /// Detailed one-line summary for macOS hover tooltips.
    public static func tooltipSummary(_ usage: RemoteSessionTokenUsage?) -> String? {
        guard let usage, usage.totalTokens > 0 else { return nil }
        var parts = [L10n.string(.tokenUsageCountFormat, compactCount(usage.totalTokens))]
        if let cost = TokenUsageCostEstimator.estimatedCost(for: usage), cost > 0 {
            parts.append("· ~\(costUSD(cost))")
        }
        let cache = (usage.cacheReadTokens ?? 0) + (usage.cacheWriteTokens ?? 0)
        var detail: [String] = []
        detail.append(L10n.string(.tokenUsageTooltipInputFormat, compactCount(usage.inputTokens)))
        if cache > 0 {
            detail.append(L10n.string(.tokenUsageTooltipCacheFormat, compactCount(cache)))
        }
        detail.append(L10n.string(.tokenUsageTooltipOutputFormat, compactCount(usage.outputTokens)))
        if let ctx = usage.contextTokens, ctx > 0 {
            if let window = usage.contextWindow, window > 0, let pct = contextPercent(usage) {
                detail.append(L10n.string(.tokenUsageTooltipContextWindowFormat, compactCount(ctx), compactCount(window), Int64(pct)))
            } else {
                detail.append(L10n.string(.tokenUsageTooltipContextFormat, compactCount(ctx)))
            }
        }
        parts.append("(\(detail.joined(separator: ", ")))")
        return parts.joined(separator: " ")
    }

    public static func costUSD(_ amount: Double) -> String {
        guard amount.isFinite, amount > 0 else { return "$0.00" }
        if amount < 0.001 {
            return "<$0.001"
        }
        if amount < 0.01 {
            return String(format: "$%.3f", amount)
        }
        if amount < 1_000 {
            return String(format: "$%.2f", amount)
        }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        formatter.groupingSeparator = ","
        let formatted = formatter.string(from: NSNumber(value: amount)) ?? String(format: "%.2f", amount)
        return "$\(formatted)"
    }

    public static func compactCostUSD(_ amount: Double) -> String {
        guard amount.isFinite, amount > 0 else { return "$0" }
        if amount < 0.01 {
            return "<$0.01"
        }
        if amount < 1 {
            return "$" + stripTrailingZero(String(format: "%.2f", amount))
        }
        if amount < 1_000 {
            return "$" + stripTrailingZero(String(format: "%.1f", amount))
        }
        return "$" + formatScaled(amount / 1_000.0, suffix: "K")
    }

    private static func formatScaled(_ value: Double, suffix: String) -> String {
        if value >= 100 {
            return String(format: "%.0f%@", value, suffix)
        }
        if value >= 10 {
            let text = String(format: "%.1f", value)
            return stripTrailingZero(text) + suffix
        }
        let text = String(format: "%.2f", value)
        return stripTrailingZero(text) + suffix
    }

    private static func stripTrailingZero(_ text: String) -> String {
        guard text.contains(".") else { return text }
        var result = text
        while result.last == "0" {
            result.removeLast()
        }
        if result.last == "." {
            result.removeLast()
        }
        return result
    }
}

/// Tracks loaded host token usage strictly bound to the host ID it was fetched from,
/// preventing stale controlled/remote host statistics from ever rendering under
/// another host (such as the local controller) during switches or fetch failures.
public struct TokenUsageHostScopeState: Sendable, Equatable {
    public private(set) var loadedHostID: String?
    public private(set) var usage: RemoteHostTokenUsage?
    public private(set) var errorMessage: String?
    public private(set) var isUnsupported = false

    public init() {}

    public func displayedUsage(for hostID: String?) -> RemoteHostTokenUsage? {
        guard let hostID, loadedHostID == hostID else { return nil }
        return usage
    }

    public mutating func prepareForLoad(hostID: String?) {
        guard let hostID else {
            loadedHostID = nil
            usage = nil
            errorMessage = nil
            isUnsupported = false
            return
        }
        if loadedHostID != hostID {
            loadedHostID = nil
            usage = nil
        }
        isUnsupported = false
        errorMessage = nil
    }

    public mutating func markUnsupported(for hostID: String) {
        if loadedHostID != hostID {
            loadedHostID = nil
        }
        usage = nil
        errorMessage = nil
        isUnsupported = true
    }

    @discardableResult
    public mutating func applySuccess(_ result: RemoteHostTokenUsage, for hostID: String) -> Bool {
        if let returnedHostID = result.hostId, !returnedHostID.isEmpty, returnedHostID != hostID {
            return false
        }
        loadedHostID = hostID
        usage = result
        errorMessage = nil
        isUnsupported = false
        return true
    }

    public mutating func applyFailure(_ message: String, isUnsupported: Bool, for hostID: String) {
        if loadedHostID != hostID {
            loadedHostID = nil
            usage = nil
        }
        if isUnsupported {
            self.isUnsupported = true
            usage = nil
            loadedHostID = nil
            errorMessage = nil
        } else {
            self.isUnsupported = false
            errorMessage = message
        }
    }
}
