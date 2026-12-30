import Foundation
import ConnectAPI

/// Resolves USD cost estimates for token usage payloads.
/// Prefers Host-computed per-turn model-aware costs when available, and falls back
/// to client-side public API list-rate estimation for older remote Hosts.
public enum TokenUsageCostEstimator {
    private struct Rates {
        let inputPerMillion: Double
        let outputPerMillion: Double
        let cacheReadPerMillion: Double
        let cacheWritePerMillion: Double

        init(
            input: Double,
            output: Double,
            cacheRead: Double,
            cacheWrite: Double? = nil
        ) {
            self.inputPerMillion = input
            self.outputPerMillion = output
            self.cacheReadPerMillion = cacheRead
            self.cacheWritePerMillion = cacheWrite ?? input
        }
    }

    public static func estimatedCost(
        for usage: RemoteSessionTokenUsage,
        agent: String? = nil
    ) -> Double? {
        if let hostCost = usage.estimatedCostUsd, hostCost.isFinite, hostCost >= 0 {
            return hostCost
        }
        return estimate(
            agent: agent,
            model: usage.model,
            inputTokens: usage.inputTokens,
            outputTokens: usage.outputTokens,
            cacheReadTokens: usage.cacheReadTokens ?? 0,
            cacheWriteTokens: usage.cacheWriteTokens ?? 0
        )
    }

    public static func resolvedTotalCost(for usage: RemoteHostTokenUsage) -> Double {
        if let hostCost = usage.totals.estimatedCostUsd, hostCost.isFinite, hostCost >= 0 {
            return hostCost
        }
        return usage.byAgent.reduce(0.0) { $0 + resolvedAgentCost(for: $1) }
    }

    public static func resolvedTodayCost(for usage: RemoteHostTokenUsage) -> Double {
        if let hostCost = usage.today.estimatedCostUsd, hostCost.isFinite, hostCost >= 0 {
            return hostCost
        }
        if let lastDay = usage.daily.last,
           lastDay.totalTokens == usage.today.totalTokens,
           !lastDay.byAgent.isEmpty {
            return resolvedDailyCost(for: lastDay)
        }
        if usage.today.totalTokens > 0, usage.totals.totalTokens > 0 {
            let totalCost = resolvedTotalCost(for: usage)
            if totalCost > 0 {
                return totalCost * (Double(usage.today.totalTokens) / Double(usage.totals.totalTokens))
            }
        }
        return 0
    }

    public static func resolvedAgentCost(for item: RemoteAgentTokenUsage) -> Double {
        if let hostCost = item.estimatedCostUsd, hostCost.isFinite, hostCost >= 0 {
            return hostCost
        }
        return estimate(
            agent: item.agent,
            model: nil,
            inputTokens: item.inputTokens,
            outputTokens: item.outputTokens,
            cacheReadTokens: item.cacheReadTokens,
            cacheWriteTokens: item.cacheWriteTokens
        ) ?? 0
    }

    public static func resolvedDailyAgentCost(for item: RemoteDailyAgentTokenUsage) -> Double {
        if let hostCost = item.estimatedCostUsd, hostCost.isFinite, hostCost >= 0 {
            return hostCost
        }
        return estimate(
            agent: item.agent,
            model: nil,
            inputTokens: item.inputTokens,
            outputTokens: item.outputTokens,
            cacheReadTokens: item.cacheReadTokens,
            cacheWriteTokens: item.cacheWriteTokens
        ) ?? 0
    }

    public static func resolvedDailyCost(for day: RemoteDailyTokenUsage) -> Double {
        if let hostCost = day.estimatedCostUsd, hostCost.isFinite, hostCost >= 0 {
            return hostCost
        }
        return day.byAgent.reduce(0.0) { $0 + resolvedDailyAgentCost(for: $1) }
    }

    private static func estimate(
        agent: String?,
        model: String?,
        inputTokens: Int64,
        outputTokens: Int64,
        cacheReadTokens: Int64,
        cacheWriteTokens: Int64
    ) -> Double? {
        guard let rates = lookupRates(agent: agent, rawModel: model) else {
            return nil
        }
        let input = Double(max(0, inputTokens))
        let output = Double(max(0, outputTokens))
        let cacheRead = Double(max(0, cacheReadTokens))
        let cacheWrite = Double(max(0, cacheWriteTokens))
        return (
            input * rates.inputPerMillion
                + output * rates.outputPerMillion
                + cacheRead * rates.cacheReadPerMillion
                + cacheWrite * rates.cacheWritePerMillion
        ) / 1_000_000.0
    }

    private static func normalizeModel(_ raw: String?) -> String {
        guard var m = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !m.isEmpty else {
            return ""
        }
        let prefixes = [
            "anthropic/", "openai/", "google/", "models/", "deepseek/",
            "openrouter/", "vertex/", "bedrock/", "moonshot/", "zhipu/",
            "minimax/", "qwen/", "xai/", "x-ai/", "us.anthropic.", "eu.anthropic.",
            "ap.anthropic.", "global.anthropic.", "anthropic.",
        ]
        for prefix in prefixes where m.hasPrefix(prefix) {
            m.removeFirst(prefix.count)
        }
        if let bracket = m.firstIndex(of: "[") {
            m = String(m[..<bracket])
        }
        if let colon = m.firstIndex(of: ":") {
            m = String(m[..<colon])
        }
        return m.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func lookupRates(agent: String?, rawModel: String?) -> Rates? {
        let m = normalizeModel(rawModel)
        if m.isEmpty {
            return defaultAgentRates(agent)
        }
        let dash = m.replacingOccurrences(of: ".", with: "-")

        if dash.contains("claude") {
            if dash.contains("fable-5-2") || dash.contains("mythos-5-2") {
                return Rates(input: 8.0, output: 40.0, cacheRead: 0.20, cacheWrite: 10.0)
            }
            if dash.contains("fable") || dash.contains("mythos") {
                return Rates(input: 10.0, output: 50.0, cacheRead: 0.25, cacheWrite: 12.5)
            }
            if dash.contains("opus-5") {
                return Rates(input: 4.0, output: 20.0, cacheRead: 0.20, cacheWrite: 5.0)
            }
            if dash.contains("sonnet-5") {
                return Rates(input: 2.0, output: 10.0, cacheRead: 0.10, cacheWrite: 2.5)
            }
            if dash.contains("haiku-5") {
                return Rates(input: 0.10, output: 0.50, cacheRead: 0.01, cacheWrite: 0.125)
            }
            if dash.contains("opus-4-5") || dash.contains("opus-4-6") || dash.contains("opus-4-7") || dash.contains("opus-4-8") || dash.contains("opus-4-9") {
                return Rates(input: 5.0, output: 25.0, cacheRead: 0.50, cacheWrite: 6.25)
            }
            if dash.contains("opus") {
                return Rates(input: 15.0, output: 75.0, cacheRead: 1.50, cacheWrite: 18.75)
            }
            if dash.contains("haiku-4") {
                return Rates(input: 1.0, output: 5.0, cacheRead: 0.10, cacheWrite: 1.25)
            }
            if dash.contains("3-5-haiku") || dash.contains("haiku-3-5") {
                return Rates(input: 0.80, output: 4.0, cacheRead: 0.08, cacheWrite: 1.0)
            }
            if dash.contains("haiku") {
                return Rates(input: 0.25, output: 1.25, cacheRead: 0.03, cacheWrite: 0.30)
            }
            if dash.contains("sonnet") {
                return Rates(input: 3.0, output: 15.0, cacheRead: 0.30, cacheWrite: 3.75)
            }
        }

        if dash.hasPrefix("gpt-") || dash.hasPrefix("codex") || dash.hasPrefix("o1") || dash.hasPrefix("o3") || dash.hasPrefix("o4") {
            if dash.contains("gpt-6") && dash.contains("astra") {
                return Rates(input: 8.0, output: 40.0, cacheRead: 0.40)
            }
            if dash.contains("gpt-6") && dash.contains("sol") {
                return Rates(input: 2.0, output: 10.0, cacheRead: 0.10)
            }
            if dash.contains("gpt-6") && dash.contains("luna") {
                return Rates(input: 0.10, output: 0.50, cacheRead: 0.01)
            }
            if dash.hasPrefix("gpt-6") {
                return Rates(input: 2.0, output: 10.0, cacheRead: 0.10)
            }
            if dash.contains("codex") && dash.contains("mini") {
                return Rates(input: 0.25, output: 2.0, cacheRead: 0.025)
            }
            if dash.contains("codex") {
                return Rates(input: 1.25, output: 10.0, cacheRead: 0.125)
            }
            if dash.contains("gpt-5") && dash.contains("pro") {
                return Rates(input: 15.0, output: 120.0, cacheRead: 1.50)
            }
            if dash.contains("gpt-5") && dash.contains("nano") {
                return Rates(input: 0.05, output: 0.40, cacheRead: 0.005)
            }
            if dash.contains("gpt-5") && dash.contains("mini") {
                return Rates(input: 0.25, output: 2.0, cacheRead: 0.025)
            }
            if dash.hasPrefix("gpt-5-4") || dash.hasPrefix("gpt-5-3") || dash.hasPrefix("gpt-5-2") {
                return Rates(input: 1.75, output: 14.0, cacheRead: 0.175)
            }
            if dash.hasPrefix("gpt-5") {
                return Rates(input: 1.25, output: 10.0, cacheRead: 0.125)
            }
            if dash.hasPrefix("o3-pro") {
                return Rates(input: 20.0, output: 80.0, cacheRead: 5.0)
            }
            if dash.hasPrefix("o3-mini") {
                return Rates(input: 1.10, output: 4.40, cacheRead: 0.55)
            }
            if dash.hasPrefix("o3") {
                return Rates(input: 2.0, output: 8.0, cacheRead: 0.50)
            }
            if dash.hasPrefix("o4-mini") {
                return Rates(input: 1.10, output: 4.40, cacheRead: 0.275)
            }
            if dash.hasPrefix("o1-mini") {
                return Rates(input: 1.10, output: 4.40, cacheRead: 0.55)
            }
            if dash.hasPrefix("o1") {
                return Rates(input: 15.0, output: 60.0, cacheRead: 7.50)
            }
            if dash.hasPrefix("gpt-4-1-nano") {
                return Rates(input: 0.10, output: 0.40, cacheRead: 0.025)
            }
            if dash.hasPrefix("gpt-4-1-mini") {
                return Rates(input: 0.40, output: 1.60, cacheRead: 0.10)
            }
            if dash.hasPrefix("gpt-4-1") {
                return Rates(input: 2.0, output: 8.0, cacheRead: 0.50)
            }
            if dash.hasPrefix("gpt-4o-mini") {
                return Rates(input: 0.15, output: 0.60, cacheRead: 0.075)
            }
            if dash.hasPrefix("gpt-4o") {
                return Rates(input: 2.50, output: 10.0, cacheRead: 1.25)
            }
        }

        if dash.contains("gemini") {
            if dash.contains("gemini-4") && dash.contains("neon") {
                return Rates(input: 3.0, output: 15.0, cacheRead: 0.30)
            }
            if dash.contains("gemini-4") && dash.contains("flash") {
                return Rates(input: 0.75, output: 3.75, cacheRead: 0.075)
            }
            if dash.contains("gemini-4") {
                return Rates(input: 3.0, output: 15.0, cacheRead: 0.30)
            }
            if dash.contains("gemini-3") && dash.contains("flash-lite") {
                return Rates(input: 0.30, output: 2.50, cacheRead: 0.03)
            }
            if dash.contains("gemini-3") && dash.contains("flash") {
                return Rates(input: 0.75, output: 3.75, cacheRead: 0.075)
            }
            if dash.contains("gemini-3") {
                return Rates(input: 2.0, output: 12.0, cacheRead: 0.20)
            }
            if dash.contains("gemini-2-5-flash-lite") {
                return Rates(input: 0.10, output: 0.40, cacheRead: 0.01)
            }
            if dash.contains("gemini-2-5-flash") {
                return Rates(input: 0.30, output: 2.50, cacheRead: 0.03)
            }
            if dash.contains("gemini-2-5-pro") {
                return Rates(input: 1.25, output: 10.0, cacheRead: 0.125)
            }
            if dash.contains("gemini-2-0-flash") {
                return Rates(input: 0.10, output: 0.40, cacheRead: 0.025)
            }
        }

        if dash.contains("grok") {
            if dash.contains("grok-code") {
                return Rates(input: 0.20, output: 1.50, cacheRead: 0.02)
            }
            if dash.contains("grok-4-7") && dash.contains("fast") {
                return Rates(input: 1.0, output: 3.0, cacheRead: 0.25)
            }
            if dash.contains("grok-4-7") || dash.contains("grok-4-6") {
                return Rates(input: 2.0, output: 6.0, cacheRead: 0.50)
            }
            if dash.contains("grok-4-5") {
                return Rates(input: 2.0, output: 6.0, cacheRead: 0.30)
            }
            if dash.contains("grok-4-3") || dash.contains("grok-4-20") {
                return Rates(input: 1.25, output: 2.50, cacheRead: 0.20)
            }
            if dash.contains("grok-4") && dash.contains("fast") {
                return Rates(input: 0.20, output: 0.50, cacheRead: 0.05)
            }
            if dash.contains("grok-4") {
                return Rates(input: 3.0, output: 15.0, cacheRead: 0.75)
            }
            if dash.contains("grok-3") && dash.contains("mini") {
                return Rates(input: 0.30, output: 0.50, cacheRead: 0.075)
            }
            if dash.contains("grok-3") {
                return Rates(input: 3.0, output: 15.0, cacheRead: 0.75)
            }
            if dash.contains("grok-2") {
                return Rates(input: 2.0, output: 10.0, cacheRead: 0.50)
            }
            return Rates(input: 2.0, output: 6.0, cacheRead: 0.50)
        }

        if dash.contains("deepseek") && dash.contains("flash") {
            return Rates(input: 0.30, output: 1.20, cacheRead: 0.006)
        }
        if dash.contains("deepseek-v4") {
            return Rates(input: 1.32, output: 3.96, cacheRead: 0.044)
        }
        if dash.contains("deepseek-r1") || dash.contains("deepseek-reasoner") {
            return Rates(input: 0.55, output: 2.19, cacheRead: 0.14)
        }
        if dash.contains("deepseek") {
            return Rates(input: 0.27, output: 1.10, cacheRead: 0.07)
        }
        if dash.contains("glm-4") || dash.contains("glm-5") {
            return Rates(input: 0.60, output: 2.20, cacheRead: 0.11)
        }
        if dash.contains("kimi-k2") {
            return Rates(input: 0.60, output: 2.50, cacheRead: 0.15)
        }
        if dash.contains("minimax") || dash.contains("qwen") {
            return Rates(input: 0.30, output: 1.20, cacheRead: 0.03)
        }

        return nil
    }

    private static func defaultAgentRates(_ agent: String?) -> Rates? {
        switch agent?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "claude":
            return Rates(input: 3.0, output: 15.0, cacheRead: 0.30, cacheWrite: 3.75)
        case "codex":
            return Rates(input: 1.25, output: 10.0, cacheRead: 0.125)
        case "agy":
            return Rates(input: 1.25, output: 10.0, cacheRead: 0.125)
        case "grok":
            return Rates(input: 2.0, output: 6.0, cacheRead: 0.50)
        default:
            return nil
        }
    }
}
