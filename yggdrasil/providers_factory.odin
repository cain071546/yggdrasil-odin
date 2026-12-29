package yggdrasil

// Provider metadata, resolution, and factory construction.
// Faithful port of `crates/yggdrasil-core/src/providers/factory.rs`.
// Never silently falls back from an explicitly selected local provider to a cloud provider.

import "core:os"
import "core:strings"

// Concrete provider kind backing `Llm_Provider`.
Provider_Kind :: enum {
	ollama,
	openai_compatible,
	anthropic,
	gemini,
	llama_cpp,
}

// Unified provider handle. Async trait methods from Rust map to blocking procs
// (`provider_chat`, `provider_is_healthy`, `provider_get_available_models`).
Llm_Provider :: struct {
	kind:          Provider_Kind,
	model:         string,
	api_base:      string,
	api_key:       string,
	num_ctx:       u32,
	host:          string,
	extra_headers: [dynamic][2]string,
	capabilities:  Maybe(Model_Capabilities),
}

DEFAULT_QWEN_MODEL_ALIAS :: "yggdrasil-qwen35b-a3b"

headers_from :: proc(items: ..[2]string) -> [dynamic][2]string {
	out := make([dynamic][2]string)
	for it in items {
		append(&out, it)
	}
	return out
}

// Metadata entry describing a supported provider.
Supported_Provider_Info :: struct {
	name:          Provider_Type,
	default_model: string,
	is_cloud:      bool,
}

// Canonical list of supported LLM providers and their default models.
SUPPORTED_PROVIDERS := []Supported_Provider_Info{
	{name = .gemini,     default_model = "gemini-3.6-flash",               is_cloud = true},
	{name = .anthropic,  default_model = "claude-sonnet-5.5",              is_cloud = true},
	{name = .apinex,     default_model = "free/deepseek-v4.1-flash",       is_cloud = true},
	{name = .openai,     default_model = "gpt-6.1-sol",                    is_cloud = true},
	{name = .openrouter, default_model = "anthropic/claude-sonnet-5.5",    is_cloud = true},
	{name = .groq,       default_model = "qwen/qwen3.8-27b",               is_cloud = true},
	{name = .nim,        default_model = "deepseek/deepseek-v4.1-flash",   is_cloud = true},
	{name = .llamacpp,   default_model = DEFAULT_QWEN_MODEL_ALIAS,         is_cloud = false},
	{name = .ollama,     default_model = "qwen3.6:35b-a3b",                is_cloud = false},
}

// Returns the default model ID for `provider`.
get_default_model_for_provider :: proc(provider: Provider_Type) -> string {
	for p in SUPPORTED_PROVIDERS {
		if p.name == provider {
			return p.default_model
		}
	}
	return "qwen3.6:35b-a3b"
}

// Returns the default context window size for `provider`.
get_default_context_for_provider :: proc(provider: Provider_Type) -> u32 {
	switch provider {
	case .gemini:     return 1_048_576
	case .anthropic, .apinex: return 200_000
	case .groq, .nim, .nvidia: return 131_072
	case .openai, .openrouter: return 128_000
	case .llamacpp:   return 262_144
	case .ollama, .lmstudio, .vllm: return 8_192
	}
	return 8_192
}

// Returns true when `provider` names a remote cloud API.
is_cloud_provider :: proc(provider: string) -> bool {
	p, ok := parse_provider_type(provider)
	return ok && provider_type_is_cloud(p)
}

@(private = "file")
env_nonempty_lookup :: proc(env_lookup: Env_Lookup, name: string) -> bool {
	if v, ok := env_lookup(name); ok && len(v) > 0 {
		return true
	}
	return false
}

// Resolves the active Provider_Type using a caller-supplied environment lookup.
resolve_provider_with_env :: proc(explicit_provider: Maybe(Provider_Type), model: string, api_key: Maybe(string), api_base: Maybe(string), env_lookup: Env_Lookup) -> Provider_Type {
	if p, ok := explicit_provider.?; ok {
		return p
	}
	if from_key, ok := identify_provider_from_api_key(api_key); ok {
		return from_key
	}

	model_lower := strings.to_lower(model, context.temp_allocator)
	api_base_str := api_base.? or_else ""

	if strings.has_prefix(model_lower, "apinex/") || strings.has_prefix(model_lower, "free/") ||
	   strings.contains(api_base_str, "apinex") ||
	   model_lower == "claude-sonnet-5.5" || model_lower == "gpt-6.1-sol" ||
	   model_lower == "deepseek-v4.1-flash" || model_lower == "kimi-k2.8" {
		return .apinex
	}
	if strings.has_prefix(model_lower, "gemini") {
		return .gemini
	}
	if strings.has_prefix(model_lower, "claude") {
		return .anthropic
	}
	if strings.has_prefix(model_lower, "nvidia/") || strings.has_prefix(model_lower, "nim/") ||
	   strings.contains(model_lower, "nemotron") {
		return .nim
	}
	if strings.has_prefix(model_lower, "gpt-") || strings.has_prefix(model_lower, "o1") ||
	   strings.has_prefix(model_lower, "o3") || strings.has_prefix(model_lower, "o4") {
		return .openai
	}
	if (strings.contains(model_lower, "groq") || strings.contains(model_lower, "qwen3.8") ||
	    strings.contains(model_lower, "qwen-3.8")) && env_nonempty_lookup(env_lookup, "GROQ_API_KEY") {
		return .groq
	}
	if strings.contains(model_lower, "/") ||
	   (env_nonempty_lookup(env_lookup, "OPENROUTER_API_KEY") && !env_nonempty_lookup(env_lookup, "OPENAI_API_KEY")) {
		return .openrouter
	}

	if env_nonempty_lookup(env_lookup, "APINEX_API_KEY") || env_nonempty_lookup(env_lookup, "APINEX_KEY") {
		return .apinex
	}
	if env_nonempty_lookup(env_lookup, "ANTHROPIC_API_KEY") {
		return .anthropic
	}
	if env_nonempty_lookup(env_lookup, "GEMINI_API_KEY") || env_nonempty_lookup(env_lookup, "GOOGLE_API_KEY") {
		return .gemini
	}
	if env_nonempty_lookup(env_lookup, "NVIDIA_API_KEY") || env_nonempty_lookup(env_lookup, "NVAPI_KEY") {
		return .nim
	}
	if env_nonempty_lookup(env_lookup, "GROQ_API_KEY") {
		return .groq
	}
	if env_nonempty_lookup(env_lookup, "OPENROUTER_API_KEY") {
		return .openrouter
	}
	if env_nonempty_lookup(env_lookup, "OPENAI_API_KEY") {
		return .openai
	}
	return .ollama
}

@(private = "file")
proc_env_lookup_nonempty :: proc(name: string) -> (string, bool) {
	return os.lookup_env(name, context.allocator)
}

// Resolves the active Provider_Type from an optional Agent_Context and process env.
resolve_provider :: proc(ctx_opt: Maybe(Agent_Context)) -> Provider_Type {
	ctx, has := ctx_opt.?
	if !has {
		return resolve_provider_with_env(nil, "", nil, nil, proc_env_lookup_nonempty)
	}
	return resolve_provider_with_env(ctx.provider, ctx.model, ctx.api_key, ctx.api_base, proc_env_lookup_nonempty)
}

@(private = "file")
normalize_apinex_model :: proc(raw: string) -> string {
	stripped, _ := cut_prefix(raw, "apinex/")
	lower := strings.to_lower(stripped, context.temp_allocator)
	switch lower {
	case "gemini", "gemini-flash", "gemini-3.8-flash":
		return "free/gemini-3.8-flash"
	case "deepseek", "deepseek-flash", "deepseek-v4.1-flash":
		return "free/deepseek-v4.1-flash"
	}
	return stripped
}

@(private = "file")
strip_dots :: proc(s: string) -> string {
	out, _ := strings.replace_all(s, ".", "")
	return out
}

@(private = "file")
lookup_or_empty :: proc(lookup: Env_Lookup, name: string) -> string {
	if v, ok := lookup(name); ok {
		return v
	}
	return ""
}

// Builds a concrete provider using a caller-supplied env lookup and optional home dir.
build_llm_provider_with_env :: proc(ctx: ^Agent_Context, env_lookup: Env_Lookup, home: string, has_home: bool) -> Llm_Provider {
	provider: Provider_Type
	if p, ok := ctx.provider.?; ok {
		provider = p
	} else {
		provider = resolve_provider_with_env(nil, ctx.model, ctx.api_key, ctx.api_base, env_lookup)
	}

	configs: []External_Model_Config
	if has_home {
		cfgs, cerr := load_opencode_config(home)
		if cerr == .None {
			configs = cfgs
		}
	}

	raw_model := ctx.model
	if len(strings.trim_space(ctx.model)) == 0 {
		raw_model = get_default_model_for_provider(provider)
	}
	if provider == .apinex {
		raw_model = normalize_apinex_model(raw_model)
	}

	model_prefix := ""
	model_suffix := raw_model
	if idx := strings.index_byte(raw_model, '/'); idx >= 0 {
		model_prefix = raw_model[:idx]
		model_suffix = raw_model[idx + 1:]
	}

	matched_external := -1
	if provider != .llamacpp {
		provider_str := provider_type_as_str(provider)
		is_prefix_provider := false
		if len(model_prefix) > 0 && model_prefix != "free" {
			for c in configs {
				if c.provider_name == model_prefix || strip_dots(c.provider_name) == strip_dots(model_prefix) {
					is_prefix_provider = true
					break
				}
			}
		}
		for c, i in configs {
			model_matches := c.model_id == raw_model || (len(model_suffix) > 0 && c.model_id == model_suffix)
			if !model_matches {
				continue
			}
			if _, explicit := ctx.provider.?; explicit {
				if c.provider_name == provider_str || strip_dots(c.provider_name) == strip_dots(provider_str) {
					matched_external = i
					break
				}
			} else if is_prefix_provider {
				if c.provider_name == model_prefix || strip_dots(c.provider_name) == strip_dots(model_prefix) {
					matched_external = i
					break
				}
			} else {
				matched_external = i
				break
			}
		}
		if matched_external < 0 {
			if _, explicit := ctx.provider.?; explicit {
				for c, i in configs {
					if (c.provider_name == provider_str || strip_dots(c.provider_name) == strip_dots(provider_str)) &&
					   c.provider_name != "llama.cpp" && c.base_url != nil {
						matched_external = i
						break
					}
				}
			}
		}
	}

	if matched_external >= 0 {
		ext := configs[matched_external]
		if ext_base, has_base := ext.base_url.?; has_base {
			api_base := ctx.api_base.? or_else ext_base
			api_key := ctx.api_key.? or_else (ext.api_key.? or_else "not-needed")
			num_ctx: u32
			if n, ok := ctx.num_ctx.?; ok {
				num_ctx = n
			} else if c, ok_c := ext.context_limit.?; ok_c {
				num_ctx = u32(c)
			} else {
				num_ctx = get_default_context_for_provider(provider)
			}
			return Llm_Provider{
				kind     = .openai_compatible,
				model    = ext.model_id,
				api_base = api_base,
				api_key  = api_key,
				num_ctx  = num_ctx,
			}
		}
	}

	model_or_default :: proc(ctx: ^Agent_Context, default_model: string) -> string {
		if len(strings.trim_space(ctx.model)) == 0 {
			return default_model
		}
		return ctx.model
	}

	explicit_key := ctx.api_key.? or_else ""
	explicit_base := ctx.api_base.? or_else ""
	num_ctx_or := proc(ctx: ^Agent_Context, d: u32) -> u32 {
		if n, ok := ctx.num_ctx.?; ok {
			return n
		}
		return d
	}

	switch provider {
	case .gemini:
		model := model_or_default(ctx, "gemini-3.6-flash")
		valid_key := ""
		if len(explicit_key) > 0 && !strings.has_prefix(explicit_key, "sk-") && !strings.has_prefix(explicit_key, "gsk_") {
			valid_key = explicit_key
		}
		api_key := len(valid_key) > 0 ? valid_key : lookup_or_empty(env_lookup, "GEMINI_API_KEY")
		if len(valid_key) == 0 && len(api_key) == 0 {
			api_key = lookup_or_empty(env_lookup, "GOOGLE_API_KEY")
		}
		valid_base := len(explicit_base) > 0 && !strings.contains(explicit_base, "anthropic.com") &&
			!strings.contains(explicit_base, "openai.com") && !strings.contains(explicit_base, "groq.com") &&
			!strings.contains(explicit_base, "openrouter.ai")
		api_base := valid_base ? explicit_base : "https://generativelanguage.googleapis.com"
		return Llm_Provider{
			kind     = .gemini,
			model    = model,
			api_base = api_base,
			api_key  = api_key,
			num_ctx  = num_ctx_or(ctx, 1_048_576),
		}

	case .anthropic:
		model := model_or_default(ctx, "claude-sonnet-5.5")
		valid_key := ""
		if len(explicit_key) > 0 && !strings.has_prefix(explicit_key, "AIza") &&
		   !strings.has_prefix(explicit_key, "gsk_") && !strings.has_prefix(explicit_key, "sk-proj-") {
			valid_key = explicit_key
		}
		api_key := len(valid_key) > 0 ? valid_key : lookup_or_empty(env_lookup, "ANTHROPIC_API_KEY")
		valid_base := len(explicit_base) > 0 && !strings.contains(explicit_base, "googleapis.com") &&
			!strings.contains(explicit_base, "openai.com") && !strings.contains(explicit_base, "groq.com") &&
			!strings.contains(explicit_base, "openrouter.ai")
		api_base := valid_base ? explicit_base : "https://api.anthropic.com"
		return Llm_Provider{
			kind     = .anthropic,
			model    = model,
			api_base = api_base,
			api_key  = api_key,
			num_ctx  = num_ctx_or(ctx, 200_000),
		}

	case .apinex:
		model := "free/deepseek-v4.1-flash"
		if len(strings.trim_space(ctx.model)) > 0 {
			model = normalize_apinex_model(ctx.model)
		}
		valid_key := ""
		if len(explicit_key) > 0 && !strings.has_prefix(explicit_key, "AIza") && !strings.has_prefix(explicit_key, "gsk_") {
			valid_key = explicit_key
		}
		api_key := len(valid_key) > 0 ? valid_key : lookup_or_empty(env_lookup, "APINEX_API_KEY")
		if len(valid_key) == 0 && len(api_key) == 0 {
			api_key = lookup_or_empty(env_lookup, "APINEX_KEY")
		}
		api_base := ""
		if len(explicit_base) > 0 && strings.contains(explicit_base, "apinex") {
			api_base = explicit_base
		} else {
			api_base = lookup_or_empty(env_lookup, "APINEX_BASE_URL")
			if len(api_base) == 0 {
				api_base = "https://api.apinex.bond/v1"
			}
		}
		return Llm_Provider{
			kind          = .openai_compatible,
			model         = model,
			api_base      = api_base,
			api_key       = api_key,
			num_ctx       = num_ctx_or(ctx, 200_000),
			extra_headers = headers_from([2]string{"User-Agent", "Yggdrasil/0.1.0"}),
		}

	case .openrouter:
		model := model_or_default(ctx, "anthropic/claude-sonnet-5.5")
		valid_key := ""
		if len(explicit_key) > 0 && !strings.has_prefix(explicit_key, "AIza") && !strings.has_prefix(explicit_key, "gsk_") {
			valid_key = explicit_key
		}
		api_key := len(valid_key) > 0 ? valid_key : lookup_or_empty(env_lookup, "OPENROUTER_API_KEY")
		api_base := "https://openrouter.ai/api/v1"
		if len(explicit_base) > 0 && strings.contains(explicit_base, "openrouter") {
			api_base = explicit_base
		}
		return Llm_Provider{
			kind          = .openai_compatible,
			model         = model,
			api_base      = api_base,
			api_key       = api_key,
			num_ctx       = num_ctx_or(ctx, 128_000),
			extra_headers = headers_from([2]string{"HTTP-Referer", "https://github.com/yggdrasil/yggdrasil"}, [2]string{"X-Title", "Yggdrasil"}),
		}

	case .groq:
		model := model_or_default(ctx, "qwen/qwen3.8-27b")
		if model == "qwen-3.8-27b" || model == "qwen 3.8 27b" || model == "qwen3.8-27b" {
			model = "qwen/qwen3.8-27b"
		}
		valid_key := ""
		if len(explicit_key) > 0 && (strings.has_prefix(explicit_key, "gsk_") ||
		   (!strings.has_prefix(explicit_key, "sk-") && !strings.has_prefix(explicit_key, "AIza"))) {
			valid_key = explicit_key
		}
		api_key := len(valid_key) > 0 ? valid_key : lookup_or_empty(env_lookup, "GROQ_API_KEY")
		api_base := "https://api.groq.com/openai/v1"
		if len(explicit_base) > 0 && strings.contains(explicit_base, "groq") {
			api_base = explicit_base
		}
		return Llm_Provider{
			kind          = .openai_compatible,
			model         = model,
			api_base      = api_base,
			api_key       = api_key,
			num_ctx       = num_ctx_or(ctx, 131_072),
			extra_headers = headers_from([2]string{"User-Agent", "Yggdrasil/0.1.0"}),
		}

	case .nim, .nvidia:
		model := model_or_default(ctx, "deepseek/deepseek-v4.1-flash")
		valid_key := ""
		if len(explicit_key) > 0 && !strings.has_prefix(explicit_key, "AIza") &&
		   !strings.has_prefix(explicit_key, "sk-ant-") && !strings.has_prefix(explicit_key, "gsk_") {
			valid_key = explicit_key
		}
		api_key := len(valid_key) > 0 ? valid_key : lookup_or_empty(env_lookup, "NVIDIA_API_KEY")
		if len(valid_key) == 0 && len(api_key) == 0 {
			api_key = lookup_or_empty(env_lookup, "NVAPI_KEY")
		}
		if len(api_key) == 0 {
			api_key = "not-needed"
		}
		valid_base := len(explicit_base) > 0 && !strings.contains(explicit_base, "anthropic.com") &&
			!strings.contains(explicit_base, "googleapis.com") && !strings.contains(explicit_base, "groq.com") &&
			!strings.contains(explicit_base, "openrouter.ai")
		api_base := valid_base ? explicit_base : "https://integrate.api.nvidia.com/v1"
		return Llm_Provider{
			kind          = .openai_compatible,
			model         = model,
			api_base      = api_base,
			api_key       = api_key,
			num_ctx       = num_ctx_or(ctx, 131_072),
			extra_headers = headers_from([2]string{"User-Agent", "Yggdrasil/0.1.0"}),
		}

	case .openai:
		model := model_or_default(ctx, "gpt-6.1-sol")
		valid_key := ""
		if len(explicit_key) > 0 && !strings.has_prefix(explicit_key, "AIza") &&
		   !strings.has_prefix(explicit_key, "sk-ant-") && !strings.has_prefix(explicit_key, "gsk_") {
			valid_key = explicit_key
		}
		api_key := len(valid_key) > 0 ? valid_key : lookup_or_empty(env_lookup, "OPENAI_API_KEY")
		if len(api_key) == 0 {
			api_key = "not-needed"
		}
		valid_base := len(explicit_base) > 0 && !strings.contains(explicit_base, "anthropic.com") &&
			!strings.contains(explicit_base, "googleapis.com") && !strings.contains(explicit_base, "groq.com")
		api_base := valid_base ? explicit_base : "https://api.openai.com/v1"
		return Llm_Provider{
			kind     = .openai_compatible,
			model    = model,
			api_base = api_base,
			api_key  = api_key,
			num_ctx  = num_ctx_or(ctx, 128_000),
		}

	case .lmstudio, .vllm:
		model := model_or_default(ctx, "local-model")
		api_base := len(explicit_base) > 0 ? explicit_base : "http://localhost:1234/v1"
		return Llm_Provider{
			kind     = .openai_compatible,
			model    = model,
			api_base = api_base,
			api_key  = "not-needed",
			num_ctx  = num_ctx_or(ctx, 32_768),
		}

	case .llamacpp:
		if len(strings.trim_space(explicit_base)) > 0 && (strings.has_prefix(strings.trim_space(explicit_base), "http://") ||
		   strings.has_prefix(strings.trim_space(explicit_base), "https://")) {
			base := strings.trim_space(explicit_base)
			return Llm_Provider{
				kind     = .openai_compatible,
				model    = model_or_default(ctx, "local-model"),
				api_base = base,
				api_key  = ctx.api_key.? or_else "not-needed",
				num_ctx  = num_ctx_or(ctx, 32_768),
			}
		}
		// Local runtime path (llama-server managed by runtime/manager): default endpoint.
		return Llm_Provider{
			kind     = .llama_cpp,
			model    = model_or_default(ctx, DEFAULT_QWEN_MODEL_ALIAS),
			api_base = "http://127.0.0.1:8081/v1",
			api_key  = "not-needed",
			num_ctx  = num_ctx_or(ctx, 262_144),
		}

	case .ollama:
		model := model_or_default(ctx, "qwen3.6:35b-a3b")
		host := ctx.ollama_host
		if len(strings.trim_space(host)) == 0 {
			host = lookup_or_empty(env_lookup, "OLLAMA_HOST")
			if len(host) == 0 {
				host = "http://127.0.0.1:11434"
			}
		}
		return Llm_Provider{
			kind    = .ollama,
			model   = model,
			host    = strings.trim_right(host, "/"),
			api_base = strings.trim_right(host, "/"),
			api_key = "",
			num_ctx  = num_ctx_or(ctx, 8_192),
		}
	}
	return Llm_Provider{kind = .ollama, model = "qwen3.6:35b-a3b", host = "http://127.0.0.1:11434", num_ctx = 8_192}
}

// Builds a concrete provider using the current process environment and home dir.
build_llm_provider :: proc(ctx: ^Agent_Context) -> Llm_Provider {
	home, has_home := home_dir()
	return build_llm_provider_with_env(ctx, proc_env_lookup_nonempty, home, has_home)
}
