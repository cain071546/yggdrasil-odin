package yggdrasil

// Approximate per-model USD pricing (per 1M tokens) for cost estimates in
// /stats. Yggdrasil's own analog of Locode's pricing module: a small static
// table matched by model-name substring, most specific first. Values are
// ballpark public list prices and will drift — local providers cost 0.

import "core:fmt"
import "core:strings"

Pricing_Entry :: struct {
	match:     string, // lowercase substring of the model id
	in_per_1m: f64,
	out_per_1m: f64,
}

@(private = "file")
pricing_table := []Pricing_Entry{
	// Anthropic
	{"opus", 5.00, 25.00},
	{"sonnet", 3.00, 15.00},
	{"haiku", 0.80, 4.00},
	// OpenAI
	{"gpt-4o-mini", 0.15, 0.60},
	{"gpt-4o", 2.50, 10.00},
	{"gpt-4.1-mini", 0.40, 1.60},
	{"gpt-4.1", 2.00, 8.00},
	{"gpt-5-mini", 0.25, 2.00},
	{"gpt-5", 1.25, 10.00},
	{"o4-mini", 1.10, 4.40},
	{"o3", 2.00, 8.00},
	{"o1", 15.00, 60.00},
	// Google
	{"gemini-2.5-pro", 1.25, 10.00},
	{"gemini-2.5-flash", 0.30, 2.50},
	{"gemini-2.0-flash", 0.10, 0.40},
	{"gemini-1.5-pro", 1.25, 5.00},
	{"gemini-1.5-flash", 0.075, 0.30},
	// Groq-hosted open weights
	{"llama-3.3-70b", 0.12, 0.30},
	{"llama-3.1-8b", 0.05, 0.08},
	{"llama3-70b", 0.59, 0.79},
	{"mixtral", 0.24, 0.24},
	// DeepSeek / others
	{"deepseek", 0.27, 1.10},
	{"command-r+", 2.50, 10.00},
	{"command-r", 0.15, 0.60},
}

// Estimated USD cost for the given token counts. Local providers
// (llamacpp/ollama/lmstudio) are always 0. Unknown cloud models fall back
// to a mid-tier estimate so /stats still shows a nonzero ballpark.
estimate_cost_usd :: proc(provider_name: string, model: string, prompt_tokens: u64, completion_tokens: u64) -> f64 {
	pn := strings.to_lower(provider_name, context.temp_allocator)
	if pn == "llamacpp" || pn == "ollama" || pn == "lmstudio" || pn == "lm-studio" || pn == "local" {
		return 0
	}
	lm := strings.to_lower(model, context.temp_allocator)
	for e in pricing_table {
		if strings.contains(lm, e.match) {
			return f64(prompt_tokens) / 1_000_000 * e.in_per_1m + f64(completion_tokens) / 1_000_000 * e.out_per_1m
		}
	}
	// Unknown cloud model: rough mid-tier fallback ($3 / $15 per 1M).
	return f64(prompt_tokens) / 1_000_000 * 3.00 + f64(completion_tokens) / 1_000_000 * 15.00
}

fmt_cost_usd :: proc(cost: f64) -> string {
	if cost <= 0 {
		return "0 (local/unknown)"
	}
	if cost < 0.01 {
		return fmt.aprintf("$%.4f", cost)
	}
	return fmt.aprintf("$%.2f", cost)
}
