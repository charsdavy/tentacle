package main

import (
	"math"
	"strings"
)

// modelPricing defines public pay-as-you-go API list rates in USD per 1M tokens.
// Rates are used purely to estimate token cost for observability; actual billing
// may vary for subscriptions, batch/off-peak discounts, or custom providers.
type modelPricing struct {
	InputPerMillion        float64
	OutputPerMillion       float64
	CacheReadPerMillion    float64
	CacheWrite5mPerMillion float64
	CacheWrite1hPerMillion float64

	// Optional long-context tier (e.g. Gemini Pro > 200K input context).
	LongContextThreshold    int64
	LongInputPerMillion     float64
	LongOutputPerMillion    float64
	LongCacheReadPerMillion float64
}

func roundUSD(v float64) float64 {
	if v <= 0 || math.IsNaN(v) || math.IsInf(v, 0) {
		return 0
	}
	return math.Round(v*1e6) / 1e6
}

// normalizeModelForPricing strips provider routing prefixes and normalizes
// separators so pricing rules match across direct API, Bedrock, Vertex, and routers.
func normalizeModelForPricing(raw string) string {
	m := strings.ToLower(strings.TrimSpace(raw))
	if m == "" {
		return ""
	}
	// Strip common provider path prefixes like "anthropic/", "openai/", "models/".
	for _, prefix := range []string{
		"anthropic/",
		"openai/",
		"google/",
		"models/",
		"deepseek/",
		"openrouter/",
		"vertex/",
		"bedrock/",
		"moonshot/",
		"zhipu/",
		"minimax/",
		"qwen/",
		"xai/",
		"x-ai/",
	} {
		m = strings.TrimPrefix(m, prefix)
	}
	// Strip Bedrock regional vendor prefixes like "us.anthropic.", "global.anthropic.".
	for _, prefix := range []string{
		"us.anthropic.",
		"eu.anthropic.",
		"ap.anthropic.",
		"global.anthropic.",
		"anthropic.",
	} {
		m = strings.TrimPrefix(m, prefix)
	}
	// Strip context window annotations like "[1m]".
	if idx := strings.Index(m, "["); idx >= 0 {
		m = m[:idx]
	}
	// Strip Bedrock ":0" version suffixes.
	if idx := strings.Index(m, ":"); idx >= 0 {
		m = m[:idx]
	}
	return strings.TrimSpace(m)
}

func lookupModelPricing(agent, rawModel string) (modelPricing, bool) {
	m := normalizeModelForPricing(rawModel)
	if m == "" {
		return defaultAgentPricing(agent)
	}

	// Normalize dots to hyphens in a secondary copy for easier version matching
	// (e.g., claude-sonnet-4.5 == claude-sonnet-4-5, gpt-5-3 == gpt-5.3).
	dash := strings.ReplaceAll(m, ".", "-")

	// MARK: Anthropic Claude
	if strings.Contains(dash, "claude") {
		switch {
		case strings.Contains(dash, "fable-5-2") || strings.Contains(dash, "mythos-5-2"):
			return modelPricing{InputPerMillion: 8.0, OutputPerMillion: 40.0, CacheReadPerMillion: 0.20, CacheWrite5mPerMillion: 10.0, CacheWrite1hPerMillion: 16.0}, true
		case strings.Contains(dash, "fable-5-1") || strings.Contains(dash, "mythos-5-1") || strings.Contains(dash, "fable") || strings.Contains(dash, "mythos"):
			return modelPricing{InputPerMillion: 10.0, OutputPerMillion: 50.0, CacheReadPerMillion: 0.25, CacheWrite5mPerMillion: 12.5, CacheWrite1hPerMillion: 20.0}, true
		case strings.Contains(dash, "opus-5"):
			return modelPricing{InputPerMillion: 4.0, OutputPerMillion: 20.0, CacheReadPerMillion: 0.20, CacheWrite5mPerMillion: 5.0, CacheWrite1hPerMillion: 8.0}, true
		case strings.Contains(dash, "sonnet-5"):
			return modelPricing{InputPerMillion: 2.0, OutputPerMillion: 10.0, CacheReadPerMillion: 0.10, CacheWrite5mPerMillion: 2.5, CacheWrite1hPerMillion: 4.0}, true
		case strings.Contains(dash, "haiku-5"):
			return modelPricing{InputPerMillion: 0.10, OutputPerMillion: 0.50, CacheReadPerMillion: 0.01, CacheWrite5mPerMillion: 0.125, CacheWrite1hPerMillion: 0.20, LongContextThreshold: 100_000, LongInputPerMillion: 0.50, LongOutputPerMillion: 2.50, LongCacheReadPerMillion: 0.05}, true
		case strings.Contains(dash, "opus-4-5") || strings.Contains(dash, "opus-4-6") || strings.Contains(dash, "opus-4-7") || strings.Contains(dash, "opus-4-8") || strings.Contains(dash, "opus-4-9"):
			return modelPricing{InputPerMillion: 5.0, OutputPerMillion: 25.0, CacheReadPerMillion: 0.50, CacheWrite5mPerMillion: 6.25, CacheWrite1hPerMillion: 10.0}, true
		case strings.Contains(dash, "opus"):
			return modelPricing{InputPerMillion: 15.0, OutputPerMillion: 75.0, CacheReadPerMillion: 1.50, CacheWrite5mPerMillion: 18.75, CacheWrite1hPerMillion: 30.0}, true
		case strings.Contains(dash, "haiku-4"):
			return modelPricing{InputPerMillion: 1.0, OutputPerMillion: 5.0, CacheReadPerMillion: 0.10, CacheWrite5mPerMillion: 1.25, CacheWrite1hPerMillion: 2.0}, true
		case strings.Contains(dash, "3-5-haiku") || strings.Contains(dash, "haiku-3-5"):
			return modelPricing{InputPerMillion: 0.80, OutputPerMillion: 4.0, CacheReadPerMillion: 0.08, CacheWrite5mPerMillion: 1.0, CacheWrite1hPerMillion: 1.60}, true
		case strings.Contains(dash, "haiku"):
			return modelPricing{InputPerMillion: 0.25, OutputPerMillion: 1.25, CacheReadPerMillion: 0.03, CacheWrite5mPerMillion: 0.30, CacheWrite1hPerMillion: 0.50}, true
		case strings.Contains(dash, "sonnet"):
			return modelPricing{InputPerMillion: 3.0, OutputPerMillion: 15.0, CacheReadPerMillion: 0.30, CacheWrite5mPerMillion: 3.75, CacheWrite1hPerMillion: 6.0}, true
		}
	}

	// MARK: OpenAI / Codex
	if strings.HasPrefix(dash, "gpt-") || strings.HasPrefix(dash, "codex") || strings.HasPrefix(dash, "o1") || strings.HasPrefix(dash, "o3") || strings.HasPrefix(dash, "o4") {
		switch {
		case strings.Contains(dash, "gpt-6") && strings.Contains(dash, "astra"):
			return modelPricing{InputPerMillion: 8.0, OutputPerMillion: 40.0, CacheReadPerMillion: 0.40}, true
		case strings.Contains(dash, "gpt-6") && strings.Contains(dash, "sol"):
			return modelPricing{InputPerMillion: 2.0, OutputPerMillion: 10.0, CacheReadPerMillion: 0.10}, true
		case strings.Contains(dash, "gpt-6") && strings.Contains(dash, "luna"):
			return modelPricing{InputPerMillion: 0.10, OutputPerMillion: 0.50, CacheReadPerMillion: 0.01}, true
		case strings.HasPrefix(dash, "gpt-6"):
			return modelPricing{InputPerMillion: 2.0, OutputPerMillion: 10.0, CacheReadPerMillion: 0.10}, true
		case strings.Contains(dash, "codex") && strings.Contains(dash, "mini"):
			return modelPricing{InputPerMillion: 0.25, OutputPerMillion: 2.0, CacheReadPerMillion: 0.025}, true
		case strings.Contains(dash, "codex"):
			return modelPricing{InputPerMillion: 1.25, OutputPerMillion: 10.0, CacheReadPerMillion: 0.125}, true
		case strings.Contains(dash, "gpt-5") && strings.Contains(dash, "pro"):
			return modelPricing{InputPerMillion: 15.0, OutputPerMillion: 120.0, CacheReadPerMillion: 1.50}, true
		case strings.Contains(dash, "gpt-5") && strings.Contains(dash, "nano"):
			return modelPricing{InputPerMillion: 0.05, OutputPerMillion: 0.40, CacheReadPerMillion: 0.005}, true
		case strings.Contains(dash, "gpt-5") && strings.Contains(dash, "mini"):
			return modelPricing{InputPerMillion: 0.25, OutputPerMillion: 2.0, CacheReadPerMillion: 0.025}, true
		case strings.HasPrefix(dash, "gpt-5-4") || strings.HasPrefix(dash, "gpt-5-3") || strings.HasPrefix(dash, "gpt-5-2"):
			return modelPricing{InputPerMillion: 1.75, OutputPerMillion: 14.0, CacheReadPerMillion: 0.175}, true
		case strings.HasPrefix(dash, "gpt-5"):
			return modelPricing{InputPerMillion: 1.25, OutputPerMillion: 10.0, CacheReadPerMillion: 0.125}, true
		case strings.HasPrefix(dash, "o3-pro"):
			return modelPricing{InputPerMillion: 20.0, OutputPerMillion: 80.0, CacheReadPerMillion: 5.0}, true
		case strings.HasPrefix(dash, "o3-mini"):
			return modelPricing{InputPerMillion: 1.10, OutputPerMillion: 4.40, CacheReadPerMillion: 0.55}, true
		case strings.HasPrefix(dash, "o3"):
			return modelPricing{InputPerMillion: 2.0, OutputPerMillion: 8.0, CacheReadPerMillion: 0.50}, true
		case strings.HasPrefix(dash, "o4-mini"):
			return modelPricing{InputPerMillion: 1.10, OutputPerMillion: 4.40, CacheReadPerMillion: 0.275}, true
		case strings.HasPrefix(dash, "o1-mini"):
			return modelPricing{InputPerMillion: 1.10, OutputPerMillion: 4.40, CacheReadPerMillion: 0.55}, true
		case strings.HasPrefix(dash, "o1"):
			return modelPricing{InputPerMillion: 15.0, OutputPerMillion: 60.0, CacheReadPerMillion: 7.50}, true
		case strings.HasPrefix(dash, "gpt-4-1-nano"):
			return modelPricing{InputPerMillion: 0.10, OutputPerMillion: 0.40, CacheReadPerMillion: 0.025}, true
		case strings.HasPrefix(dash, "gpt-4-1-mini"):
			return modelPricing{InputPerMillion: 0.40, OutputPerMillion: 1.60, CacheReadPerMillion: 0.10}, true
		case strings.HasPrefix(dash, "gpt-4-1"):
			return modelPricing{InputPerMillion: 2.0, OutputPerMillion: 8.0, CacheReadPerMillion: 0.50}, true
		case strings.HasPrefix(dash, "gpt-4o-mini"):
			return modelPricing{InputPerMillion: 0.15, OutputPerMillion: 0.60, CacheReadPerMillion: 0.075}, true
		case strings.HasPrefix(dash, "gpt-4o"):
			return modelPricing{InputPerMillion: 2.50, OutputPerMillion: 10.0, CacheReadPerMillion: 1.25}, true
		}
	}

	// MARK: Google Gemini
	if strings.Contains(dash, "gemini") {
		switch {
		case strings.Contains(dash, "gemini-4") && strings.Contains(dash, "neon"):
			return modelPricing{InputPerMillion: 3.0, OutputPerMillion: 15.0, CacheReadPerMillion: 0.30}, true
		case strings.Contains(dash, "gemini-4") && strings.Contains(dash, "flash"):
			return modelPricing{InputPerMillion: 0.75, OutputPerMillion: 3.75, CacheReadPerMillion: 0.075}, true
		case strings.Contains(dash, "gemini-4"):
			return modelPricing{InputPerMillion: 3.0, OutputPerMillion: 15.0, CacheReadPerMillion: 0.30}, true
		case strings.Contains(dash, "gemini-3") && strings.Contains(dash, "flash-lite"):
			return modelPricing{InputPerMillion: 0.30, OutputPerMillion: 2.50, CacheReadPerMillion: 0.03}, true
		case strings.Contains(dash, "gemini-3") && strings.Contains(dash, "flash"):
			return modelPricing{InputPerMillion: 0.75, OutputPerMillion: 3.75, CacheReadPerMillion: 0.075}, true
		case strings.Contains(dash, "gemini-3") && strings.Contains(dash, "pro"):
			return modelPricing{InputPerMillion: 2.0, OutputPerMillion: 12.0, CacheReadPerMillion: 0.20, LongContextThreshold: 200_000, LongInputPerMillion: 4.0, LongOutputPerMillion: 18.0, LongCacheReadPerMillion: 0.40}, true
		case strings.Contains(dash, "gemini-3"):
			return modelPricing{InputPerMillion: 2.0, OutputPerMillion: 12.0, CacheReadPerMillion: 0.20}, true
		case strings.Contains(dash, "gemini-2-5-flash-lite"):
			return modelPricing{InputPerMillion: 0.10, OutputPerMillion: 0.40, CacheReadPerMillion: 0.01}, true
		case strings.Contains(dash, "gemini-2-5-flash"):
			return modelPricing{InputPerMillion: 0.30, OutputPerMillion: 2.50, CacheReadPerMillion: 0.03}, true
		case strings.Contains(dash, "gemini-2-5-pro"):
			return modelPricing{InputPerMillion: 1.25, OutputPerMillion: 10.0, CacheReadPerMillion: 0.125, LongContextThreshold: 200_000, LongInputPerMillion: 2.50, LongOutputPerMillion: 15.0, LongCacheReadPerMillion: 0.25}, true
		case strings.Contains(dash, "gemini-2-0-flash"):
			return modelPricing{InputPerMillion: 0.10, OutputPerMillion: 0.40, CacheReadPerMillion: 0.025}, true
		}
	}

	// MARK: xAI Grok
	if strings.Contains(dash, "grok") {
		switch {
		case strings.Contains(dash, "grok-code"):
			return modelPricing{InputPerMillion: 0.20, OutputPerMillion: 1.50, CacheReadPerMillion: 0.02}, true
		case strings.Contains(dash, "grok-4-7") && strings.Contains(dash, "fast"):
			return modelPricing{InputPerMillion: 1.0, OutputPerMillion: 3.0, CacheReadPerMillion: 0.25, LongContextThreshold: 200_000, LongInputPerMillion: 2.0, LongOutputPerMillion: 6.0, LongCacheReadPerMillion: 0.50}, true
		case strings.Contains(dash, "grok-4-7") || strings.Contains(dash, "grok-4-6"):
			return modelPricing{InputPerMillion: 2.0, OutputPerMillion: 6.0, CacheReadPerMillion: 0.50, LongContextThreshold: 200_000, LongInputPerMillion: 4.0, LongOutputPerMillion: 12.0, LongCacheReadPerMillion: 1.0}, true
		case strings.Contains(dash, "grok-4-5"):
			return modelPricing{InputPerMillion: 2.0, OutputPerMillion: 6.0, CacheReadPerMillion: 0.30, LongContextThreshold: 200_000, LongInputPerMillion: 4.0, LongOutputPerMillion: 12.0, LongCacheReadPerMillion: 0.60}, true
		case strings.Contains(dash, "grok-4-3") || strings.Contains(dash, "grok-4-20"):
			return modelPricing{InputPerMillion: 1.25, OutputPerMillion: 2.50, CacheReadPerMillion: 0.20, LongContextThreshold: 200_000, LongInputPerMillion: 2.50, LongOutputPerMillion: 5.0, LongCacheReadPerMillion: 0.40}, true
		case strings.Contains(dash, "grok-4") && strings.Contains(dash, "fast"):
			return modelPricing{InputPerMillion: 0.20, OutputPerMillion: 0.50, CacheReadPerMillion: 0.05}, true
		case strings.Contains(dash, "grok-4"):
			return modelPricing{InputPerMillion: 3.0, OutputPerMillion: 15.0, CacheReadPerMillion: 0.75}, true
		case strings.Contains(dash, "grok-3") && strings.Contains(dash, "mini"):
			return modelPricing{InputPerMillion: 0.30, OutputPerMillion: 0.50, CacheReadPerMillion: 0.075}, true
		case strings.Contains(dash, "grok-3"):
			return modelPricing{InputPerMillion: 3.0, OutputPerMillion: 15.0, CacheReadPerMillion: 0.75}, true
		case strings.Contains(dash, "grok-2"):
			return modelPricing{InputPerMillion: 2.0, OutputPerMillion: 10.0, CacheReadPerMillion: 0.50}, true
		default:
			return modelPricing{InputPerMillion: 2.0, OutputPerMillion: 6.0, CacheReadPerMillion: 0.50}, true
		}
	}

	// MARK: DeepSeek & Other Open / Third-Party Coding Models
	switch {
	case strings.Contains(dash, "deepseek") && strings.Contains(dash, "flash"):
		return modelPricing{InputPerMillion: 0.30, OutputPerMillion: 1.20, CacheReadPerMillion: 0.006}, true
	case strings.Contains(dash, "deepseek-v4"):
		return modelPricing{InputPerMillion: 1.32, OutputPerMillion: 3.96, CacheReadPerMillion: 0.044}, true
	case strings.Contains(dash, "deepseek-r1") || strings.Contains(dash, "deepseek-reasoner"):
		return modelPricing{InputPerMillion: 0.55, OutputPerMillion: 2.19, CacheReadPerMillion: 0.14}, true
	case strings.Contains(dash, "deepseek"):
		return modelPricing{InputPerMillion: 0.27, OutputPerMillion: 1.10, CacheReadPerMillion: 0.07}, true
	case strings.Contains(dash, "glm-4") || strings.Contains(dash, "glm-5"):
		return modelPricing{InputPerMillion: 0.60, OutputPerMillion: 2.20, CacheReadPerMillion: 0.11}, true
	case strings.Contains(dash, "kimi-k2"):
		return modelPricing{InputPerMillion: 0.60, OutputPerMillion: 2.50, CacheReadPerMillion: 0.15}, true
	case strings.Contains(dash, "minimax"):
		return modelPricing{InputPerMillion: 0.30, OutputPerMillion: 1.20, CacheReadPerMillion: 0.03}, true
	case strings.Contains(dash, "qwen"):
		return modelPricing{InputPerMillion: 0.30, OutputPerMillion: 1.20, CacheReadPerMillion: 0.03}, true
	}

	return modelPricing{}, false
}

func defaultAgentPricing(agent string) (modelPricing, bool) {
	switch strings.ToLower(strings.TrimSpace(agent)) {
	case "claude":
		return modelPricing{InputPerMillion: 3.0, OutputPerMillion: 15.0, CacheReadPerMillion: 0.30, CacheWrite5mPerMillion: 3.75, CacheWrite1hPerMillion: 6.0}, true
	case "codex":
		return modelPricing{InputPerMillion: 1.25, OutputPerMillion: 10.0, CacheReadPerMillion: 0.125}, true
	case "agy":
		return modelPricing{InputPerMillion: 1.25, OutputPerMillion: 10.0, CacheReadPerMillion: 0.125}, true
	case "grok":
		return modelPricing{InputPerMillion: 2.0, OutputPerMillion: 6.0, CacheReadPerMillion: 0.50}, true
	default:
		return modelPricing{}, false
	}
}

func estimateTurnCostUSD(
	agent string,
	model string,
	inputTokens int64,
	outputTokens int64,
	cacheReadTokens int64,
	cacheWrite5mTokens int64,
	cacheWrite1hTokens int64,
	contextTokens int64,
) (float64, bool) {
	pricing, ok := lookupModelPricing(agent, model)
	if !ok {
		return 0, false
	}

	inRate := pricing.InputPerMillion
	outRate := pricing.OutputPerMillion
	cacheReadRate := pricing.CacheReadPerMillion
	if pricing.LongContextThreshold > 0 && contextTokens > pricing.LongContextThreshold {
		if pricing.LongInputPerMillion > 0 {
			inRate = pricing.LongInputPerMillion
		}
		if pricing.LongOutputPerMillion > 0 {
			outRate = pricing.LongOutputPerMillion
		}
		if pricing.LongCacheReadPerMillion > 0 {
			cacheReadRate = pricing.LongCacheReadPerMillion
		}
	}

	cacheWrite5mRate := pricing.CacheWrite5mPerMillion
	if cacheWrite5mRate <= 0 {
		cacheWrite5mRate = inRate
	}
	cacheWrite1hRate := pricing.CacheWrite1hPerMillion
	if cacheWrite1hRate <= 0 {
		cacheWrite1hRate = cacheWrite5mRate
	}

	clamp := func(v int64) float64 {
		if v <= 0 {
			return 0
		}
		return float64(v)
	}

	cost := (clamp(inputTokens)*inRate +
		clamp(outputTokens)*outRate +
		clamp(cacheReadTokens)*cacheReadRate +
		clamp(cacheWrite5mTokens)*cacheWrite5mRate +
		clamp(cacheWrite1hTokens)*cacheWrite1hRate) / 1_000_000.0
	return cost, true
}
