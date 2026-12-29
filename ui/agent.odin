package ui

// App setup (mirrors cmd/main.odin provider resolution), the worker thread
// that owns the agent loop while busy, approval/delegate/file-change
// callbacks, slash commands, session management, persistence and git helpers.

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:sync"
import "core:strings"
import "core:thread"
import "core:time"

import yggdrasil "../yggdrasil"

Ui_Args :: struct {
	provider:      string,
	model:         string,
	ctx:           string,
	dir:           string,
	api_base:      string,
	api_key:       string,
	host:          string,
	mode:          string,
	model_path:    string,
	llama_server:  string,
	port:          string,
	no_auto_start: bool,
	swap:          bool,
	models_dir:    string,
	swap_config:   string,
	mmproj:        string,
	engram:        string,
	no_mmproj:     bool,
	yes:           bool,
	help:          bool,
	version:       bool,
	architect:     string,
	small_model:   string,
	no_auto_verify: bool,
	prompt:        string,
}

parse_ui_args :: proc(args: []string) -> Ui_Args {
	out := Ui_Args{host = "http://127.0.0.1:11434", mode = "worker"}
	prompt_parts := make([dynamic]string)
	i := 0
	for i < len(args) {
		a := args[i]
		name := a
		inline := ""
		has_inline := false
		if strings.has_prefix(a, "--") {
			if eq := strings.index_byte(a, '='); eq >= 0 {
				name = a[:eq]
				inline = a[eq + 1:]
				has_inline = true
			}
		}
		take :: proc(args: []string, i: ^int, inline: string, has_inline: bool) -> string {
			if has_inline {
				return inline
			}
			if i^ + 1 < len(args) {
				i^ += 1
				return args[i^]
			}
			return ""
		}
		switch name {
		case "-h", "--help":
			out.help = true
		case "-V", "--version":
			out.version = true
		case "-y", "--yes", "--auto":
			out.yes = true
		case "-p", "--provider":
			out.provider = take(args, &i, inline, has_inline)
		case "-m", "--model":
			out.model = take(args, &i, inline, has_inline)
		case "-c", "--ctx":
			out.ctx = take(args, &i, inline, has_inline)
		case "-d", "--dir":
			out.dir = take(args, &i, inline, has_inline)
		case "--api-base":
			out.api_base = take(args, &i, inline, has_inline)
		case "--api-key":
			out.api_key = take(args, &i, inline, has_inline)
		case "--host":
			out.host = take(args, &i, inline, has_inline)
		case "--mode":
			out.mode = take(args, &i, inline, has_inline)
		case "--model-path":
			out.model_path = take(args, &i, inline, has_inline)
		case "--llama-server":
			out.llama_server = take(args, &i, inline, has_inline)
		case "--port":
			out.port = take(args, &i, inline, has_inline)
		case "--no-auto-start":
			out.no_auto_start = true
		case "--swap":
			out.swap = true
		case "--models-dir":
			out.models_dir = take(args, &i, inline, has_inline)
		case "--swap-config":
			out.swap_config = take(args, &i, inline, has_inline)
		case "--mmproj":
			out.mmproj = take(args, &i, inline, has_inline)
		case "--engram":
			out.engram = take(args, &i, inline, has_inline)
		case "--no-mmproj":
			out.no_mmproj = true
		case "--architect":
			out.architect = take(args, &i, inline, has_inline)
		case "--small-model":
			out.small_model = take(args, &i, inline, has_inline)
		case "--no-auto-verify":
			out.no_auto_verify = true
		case:
			if !strings.has_prefix(a, "-") {
				append(&prompt_parts, a)
			}
		}
		i += 1
	}
	out.prompt = strings.join(prompt_parts[:], " ")
	return out
}

print_ui_usage :: proc() {
	fmt.println("Yggdrasil UI (raylib)")
	fmt.println("Usage: ui [OPTIONS] [PROMPT]")
	fmt.println("  -d, --dir <DIR>        Workspace directory (default: current directory)")
	fmt.println("  -p, --provider <P>     gemini|anthropic|apinex|openai|openrouter|groq|nim|nvidia|llamacpp|ollama|lmstudio|vllm")
	fmt.println("  -m, --model <MODEL>    Model name")
	fmt.println("  -c, --ctx <CTX>        Context window size (e.g. 8192, 32k, 64k)")
	fmt.println("      --api-base <URL>   OpenAI-compatible base URL")
	fmt.println("      --api-key <KEY>    API key override")
	fmt.println("      --host <URL>       Ollama host (default http://127.0.0.1:11434)")
	fmt.println("  -y, --yes              Auto-approve tool executions")
	fmt.println("      --mode <MODE>      worker | architect")
	fmt.println("      --model-path <PATH>  GGUF model for bundled llama-server (implies -p llamacpp)")
	fmt.println("      --llama-server <PATH>  llama-server binary (default: ./llama/ next to exe)")
	fmt.println("      --port <PORT>        llama-server port (default 8081)")
	fmt.println("      --no-auto-start      Don't spawn llama-server; use an external one")
	fmt.println("      --swap               Bundled llama-swap: one proxy hot-swaps models (switch via /model)")
	fmt.println("      --models-dir <DIR>     Directory scanned for .gguf models to register with llama-swap")
	fmt.println("      --swap-config <PATH>   Existing llama-swap YAML config to use as-is")
	fmt.println("      --mmproj <PATH>        Vision projector GGUF (auto-detected sibling by default)")
	fmt.println("      --engram <PATH>        Engram/PLE table GGUF (auto-detected sibling or engram/ by default)")
	fmt.println("      --no-mmproj            Disable vision projector auto-attach")
	fmt.println("      --architect <MODEL>    Escalation model used when the agent stagnates")
	fmt.println("      --small-model <MODEL>  Cheap model for explorer subagents")
	fmt.println("      --no-auto-verify       Disable automatic test/build verification after edits")
	fmt.println("  -V, --version          Print version")
}

env_lookup :: proc(name: string) -> (string, bool) {
	return os.lookup_env(name, context.allocator)
}

parse_ctx_ui :: proc(s: string) -> u32 {
	lower := strings.to_lower(strings.trim_space(s), context.temp_allocator)
	switch lower {
	case "8k": return 8_192
	case "16k": return 16_384
	case "32k": return 32_768
	case "64k": return 65_536
	case "128k": return 131_072
	case "192k": return 196_608
	case "256k", "262k": return 262_144
	}
	mult: u32 = 1
	num_str := lower
	if strings.has_suffix(lower, "kb") {
		num_str = lower[:len(lower) - 2]
		mult = 1_000
	} else if strings.has_suffix(lower, "k") {
		num_str = lower[:len(lower) - 1]
		mult = 1_000
	}
	v := parse_plain_int_ui(num_str)
	return u32(v) * mult
}

parse_plain_int_ui :: proc(s: string) -> int {
	v := 0
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c < '0' || c > '9' {
			break
		}
		v = v * 10 + int(c - '0')
	}
	return v
}

// ---------- background startup (MCP + local backend) ----------

Ctx_Override :: struct {
	path: string,
	ctx:  u32,
}

Startup_Job :: struct {
	app:             ^App,
	args:            Ui_Args,
	scratch:         rawptr,
	provider_type:   yggdrasil.Provider_Type, // initial (phase-1 resolved)
	model:           string,                   // initial model name
	default_path:    string,
	models_dir:      string, // persisted Settings models folder ("" = default)
	ctx_overrides:   []Ctx_Override,
	// outputs (read on UI thread after inbox delivery)
	mcp:             ^yggdrasil.Mcp_Manager,
	llama_rt:        ^yggdrasil.Llama_Runtime,
	llama_error:     string,
	auto_local:      bool,
	swap_mode:       bool,
	provider_changed: bool,
	out_provider_type: yggdrasil.Provider_Type,
	out_model:       string,
	out_api_base:    string,
	out_num_ctx:     u32, // 0 = unset
}

start_startup_thread :: proc(app: ^App, args: Ui_Args) {
	job := new(Startup_Job)
	job.app = app
	job.args = args
	job.provider_type = app.provider_type
	job.out_provider_type = app.provider_type
	job.model = app.model
	job.out_model = app.model
	job.default_path = app.default_model_path
	job.models_dir = app.models_dir_pref
	ov := make([dynamic]Ctx_Override)
	for k, v in app.model_ctx {
		append(&ov, Ctx_Override{path = k, ctx = v})
	}
	job.ctx_overrides = ov[:]
	scratch := new(mem.Scratch)
	// Deliberately leaked for the process lifetime (like the main-thread temp
	// arena): scan/config results handed to the UI are slices into this
	// arena's allocations, so it must never be destroyed or wrapped.
	_ = mem.scratch_init(scratch, 32_000_000)
	job.scratch = scratch
	wctx := context
	wctx.temp_allocator = mem.scratch_allocator(scratch)
	app.status_text = "Starting backend…"
	thread.create_and_start_with_data(job, startup_thread_proc, wctx)
}

startup_ctx_override :: proc(job: ^Startup_Job, path: string) -> u32 {
	for o in job.ctx_overrides {
		if o.path == path {
			return o.ctx
		}
	}
	return 0
}

// Runs on the startup thread: MCP load, auto-local detection, and managed
// llama spawn/ensure. Results are handed to the UI thread via inbox (.startup).
startup_thread_proc :: proc(data: rawptr) {
	job := cast(^Startup_Job)data
	app := job.app
	args := job.args
	// CLI --models-dir wins; else the persisted Settings folder is the
	// preferred discovery dir for the backend scan/config this launch.
	if len(args.models_dir) == 0 && len(job.models_dir) > 0 {
		args.models_dir = job.models_dir
	}
	provider_type := job.provider_type
	model := job.model

	// MCP servers first (they spawn local processes / do HTTPS handshakes).
	{
		trust_mcp := false
		if v, ok_env := os.lookup_env("YGGDRASIL_TRUST_PROJECT_MCP", context.allocator); ok_env {
			lv := strings.to_lower(strings.trim_space(v), context.temp_allocator)
			trust_mcp = lv == "1" || lv == "true" || lv == "yes"
		}
		job.mcp = yggdrasil.mcp_manager_load(app.workspace, trust_mcp)
	}

	has_explicit := len(args.provider) > 0
	if !has_explicit {
		if env_p, ok_e := os.lookup_env("YGGDRASIL_PROVIDER", context.allocator); ok_e && len(strings.trim_space(env_p)) > 0 {
			if _, pok := yggdrasil.parse_provider_type(env_p); pok {
				has_explicit = true
			}
		}
	}

	// Auto-local: plain launch prefers the bundled backend over local models.
	auto_local := false
	local_models: []yggdrasil.Swap_Model
	if !has_explicit && !args.no_auto_start && !args.swap && len(args.api_base) == 0 {
		local_models = yggdrasil.llama_scan_local_models(yggdrasil.llama_local_model_dirs(args.models_dir))
		if len(local_models) > 0 {
			auto_local = true
			provider_type = .llamacpp
			hw := yggdrasil.detect_hardware()
			picked: yggdrasil.Swap_Model
			if len(job.default_path) > 0 {
				for m in local_models {
					if m.model_path == job.default_path {
						picked = m
						break
					}
				}
			}
			if len(picked.name) == 0 {
				picked = yggdrasil.llama_pick_default_swap_model(local_models, hw)
			}
			if len(picked.name) > 0 {
				model = picked.name
			}
		}
	}

	// --model-path / --swap / --models-dir imply llamacpp when unchosen.
	if (len(args.model_path) > 0 || args.swap || len(args.models_dir) > 0 || len(args.swap_config) > 0) && !has_explicit && provider_type != .llamacpp {
		provider_type = .llamacpp
		if len(strings.trim_space(args.model)) == 0 {
			model = yggdrasil.get_default_model_for_provider(provider_type)
		}
	}

	if provider_type == .llamacpp && (args.swap || auto_local) {
		scfg := yggdrasil.llama_swap_defaults()
		scfg.server_path = args.llama_server
		scfg.config_path = args.swap_config
		scfg.no_auto_start = args.no_auto_start
		if len(args.port) > 0 {
			scfg.port = parse_plain_int_ui(args.port)
		}
		swap_models := make([dynamic]yggdrasil.Swap_Model)
		ctx_for_models: u32 = len(args.ctx) > 0 ? parse_ctx_ui(args.ctx) : 0
		apply_ctx :: proc(mm: ^yggdrasil.Swap_Model, job: ^Startup_Job, global_ctx: u32) {
			if global_ctx > 0 {
				mm.ctx_size = global_ctx
				return
			}
			if ov := startup_ctx_override(job, mm.model_path); ov > 0 {
				mm.ctx_size = ov
			}
		}
		if auto_local {
			for m in local_models {
				mm := m
				apply_ctx(&mm, job, ctx_for_models)
				append(&swap_models, mm)
			}
		}
		if len(args.models_dir) > 0 {
			for m in yggdrasil.llama_swap_scan_models(args.models_dir) {
				dup := false
				for existing in swap_models {
					if existing.model_path == m.model_path {
						dup = true
						break
					}
				}
				if dup {
					continue
				}
				mm := m
				apply_ctx(&mm, job, ctx_for_models)
				append(&swap_models, mm)
			}
		}
		if len(args.model_path) > 0 {
			mname := len(args.model) > 0 ? args.model : yggdrasil.llama_alias_for_model(args.model_path)
			dup := false
			for m in swap_models {
				if m.name == mname {
					dup = true
				}
			}
			if !dup {
				entry := yggdrasil.Swap_Model{name = mname, model_path = args.model_path, ctx_size = ctx_for_models, gpu_layers = -1, mmproj = args.mmproj, engram_path = args.engram}
				apply_ctx(&entry, job, ctx_for_models)
				append(&swap_models, entry)
			}
		}
		if len(swap_models) == 0 && len(scfg.config_path) == 0 {
			for m in yggdrasil.llama_scan_local_models(yggdrasil.llama_local_model_dirs(args.models_dir)) {
				mm := m
				apply_ctx(&mm, job, ctx_for_models)
				append(&swap_models, mm)
			}
			if len(swap_models) > 0 {
				auto_local = true
			}
		}
		scfg.models = swap_models[:]
		if len(args.model) > 0 {
			scfg.default_name = args.model
		} else if auto_local && len(model) > 0 {
			scfg.default_name = model
		}
		rt, lerr := yggdrasil.llama_swap_ensure(scfg)
		if len(lerr) > 0 {
			job.llama_error = lerr
		} else {
			job.llama_rt = rt
			job.swap_mode = true
			job.out_api_base = rt.api_base
			model = len(args.model) > 0 ? args.model : rt.alias
		}
	} else if provider_type == .llamacpp && !args.no_auto_start {
		lcfg := yggdrasil.llama_config_defaults()
		lcfg.server_path = args.llama_server
		lcfg.model_path = args.model_path
		lcfg.mmproj_path = args.mmproj
		lcfg.engram_path = args.engram
		lcfg.no_mmproj = args.no_mmproj
		if len(args.model) > 0 {
			lcfg.alias = args.model
		}
		if len(args.port) > 0 {
			lcfg.port = parse_plain_int_ui(args.port)
		}
		if len(args.ctx) > 0 {
			if cv := parse_ctx_ui(args.ctx); cv > 0 {
				lcfg.ctx_size = cv
			}
		} else if ov := startup_ctx_override(job, args.model_path); ov > 0 {
			lcfg.ctx_size = ov
		}
		rt, lerr := yggdrasil.llama_runtime_ensure(lcfg)
		if len(lerr) > 0 {
			job.llama_error = lerr
		} else {
			job.llama_rt = rt
			job.out_api_base = rt.api_base
			model = rt.alias
			job.out_num_ctx = lcfg.ctx_size
		}
	}

	job.auto_local = auto_local
	job.out_provider_type = provider_type
	job.out_model = model
	job.provider_changed = provider_type != job.provider_type || job.llama_rt != nil

	// NOTE: scratch arena intentionally NOT destroyed — job/app strings
	// slice into it (see start_startup_thread). One-time 32 MB leak per launch.
	push_inbox(app, Inbox_Event{kind = .startup, job = job})
}

// Applies startup results on the UI thread (provider rebuild, MCP schema
// merge, notices, queued-prompt dispatch).
handle_startup_done :: proc(app: ^App, raw: rawptr) {
	job := cast(^Startup_Job)raw
	defer {
		free(job)
	}
	app.mcp = job.mcp
	app.tool_ctx.mcp = job.mcp
	if job.mcp != nil && job.mcp.tool_count > 0 {
		merged := make([dynamic]yggdrasil.Tool_Definition_Schema)
		for s in yggdrasil.canonical_tool_schemas() {
			append(&merged, s)
		}
		append(&merged, ..job.mcp.schemas)
		app.loop.tools = merged[:]
	}
	app.auto_local = job.auto_local
	if job.provider_changed {
		app.provider_type = job.out_provider_type
		app.provider_name = yggdrasil.provider_type_as_str(job.out_provider_type)
		app.ctx.provider = job.out_provider_type
		if len(job.out_api_base) > 0 {
			app.ctx.api_base = job.out_api_base
		}
		if len(job.out_model) > 0 {
			app.ctx.model = job.out_model
			app.model = job.out_model
		}
		if job.out_num_ctx > 0 {
			app.ctx.num_ctx = job.out_num_ctx
			app.ctx_window = job.out_num_ctx
		}
		app.provider = yggdrasil.build_llm_provider(&app.ctx)
		app.model = yggdrasil.provider_get_model(&app.provider)
	}
	if job.llama_rt != nil {
		app.llama_rt = job.llama_rt
		app.swap_mode = job.swap_mode
	}
	if job.auto_local {
		append_notice(app, "Auto-started the bundled llama-swap backend with your local models (disable with --no-auto-start or -p <provider>; switch models via /model).")
	}
	if len(job.llama_error) > 0 {
		append_notice(app, fmt.aprintf("llama-server: %s", job.llama_error), is_error = true)
	} else if job.llama_rt != nil && job.swap_mode {
		names := yggdrasil.llama_swap_model_names(job.llama_rt.api_base)
		append_notice(app, fmt.aprintf("llama-swap %s on %s\nModels: %s\nSwitch any time with /model <name> — one backend at a time. Log: %s", job.llama_rt.owned ? "started" : "reused (external, will not be stopped)", job.llama_rt.api_base, len(names) > 0 ? strings.join(names, ", ") : job.llama_rt.alias, job.llama_rt.log_path))
	} else if job.llama_rt != nil {
		append_notice(app, fmt.aprintf("llama-server %s on %s (model: %s, log: %s)", job.llama_rt.owned ? "started" : "reused (external, will not be stopped)", job.llama_rt.api_base, job.llama_rt.alias, job.llama_rt.log_path))
	}
	if app.mcp != nil {
		if app.mcp.tool_count > 0 {
			append_notice(app, fmt.aprintf("MCP: %d tools from %d server(s) — see /mcp", app.mcp.tool_count, len(app.mcp.clients)))
		}
		for merr in app.mcp.errors {
			append_notice(app, fmt.aprintf("MCP server failed: %s", merr), is_error = true)
		}
	}
	app.startup_ready = true
	app.status_text = ""
	if len(app.queued) > 0 {
		next := app.queued[0]
		ordered_remove(&app.queued, 0)
		submit_prompt_text(app, next.text)
	}
}

setup_app :: proc(app: ^App, args: Ui_Args) {
	cwd, cwd_err := os.get_working_directory(context.allocator)
	if cwd_err != nil {
		cwd = "."
	}
	app.cwd = cwd
	_ = yggdrasil.load_environment_variables(cwd)

	workspace := cwd
	if len(args.dir) > 0 {
		cand := args.dir
		if !filepath.is_abs(cand) {
			joined, jerr := filepath.join([]string{cwd, cand})
			if jerr == nil {
				cand = joined
			}
		}
		if abs, aerr := filepath.abs(cand); aerr == nil {
			workspace = abs
		} else {
			workspace = cand
		}
	} else if abs, aerr := filepath.abs(cwd); aerr == nil {
		workspace = abs
	}
	if clean, cerr := filepath.clean(workspace); cerr == nil {
		workspace = clean
	}
	if !os.is_dir(workspace) {
		workspace = cwd
	}
	app.workspace = workspace
	app.started_ms = yggdrasil.now_ms()

	mode, ok_mode := yggdrasil.parse_agent_mode(args.mode)
	if !ok_mode {
		mode = .worker
	}
	app.mode = mode

	// Provider resolution (same rules as cmd/main.odin, simplified).
	explicit_provider: yggdrasil.Provider_Type
	has_explicit := false
	if len(args.provider) > 0 {
		if pt, pok := yggdrasil.parse_provider_type(args.provider); pok {
			explicit_provider = pt
			has_explicit = true
		} else {
			fmt.eprintfln("Error: unknown provider \"%s\"", args.provider)
			os.exit(1)
		}
	}
	if !has_explicit {
		if env_p, ok_e := os.lookup_env("YGGDRASIL_PROVIDER", context.allocator); ok_e && len(strings.trim_space(env_p)) > 0 {
			if pt, pok := yggdrasil.parse_provider_type(env_p); pok {
				explicit_provider = pt
				has_explicit = true
			}
		}
	}
	api_key_m: Maybe(string) = nil
	if len(args.api_key) > 0 {
		api_key_m = args.api_key
	}
	api_base_m: Maybe(string) = nil
	if len(args.api_base) > 0 {
		api_base_m = args.api_base
	}
	provider_type := yggdrasil.resolve_provider_with_env(
		has_explicit ? explicit_provider : nil, args.model, api_key_m, api_base_m, env_lookup)
	provider_name := yggdrasil.provider_type_as_str(provider_type)
	app.provider_type = provider_type
	app.provider_name = provider_name

	if len(args.api_key) > 0 && yggdrasil.provider_type_is_cloud(provider_type) {
		env_name := yggdrasil.get_env_key_name_for_provider(provider_name)
		_, _ = yggdrasil.save_api_key_to_global_env(env_name, args.api_key)
	}

	ctx := yggdrasil.agent_context_default()
	ctx.cwd = workspace
	ctx.ollama_host = args.host
	ctx.provider = provider_type
	ctx.api_base = api_base_m
	if key, kok := yggdrasil.get_api_key_for_provider(provider_name, api_key_m); kok && len(key) > 0 {
		ctx.api_key = key
	}
	model := args.model
	if len(strings.trim_space(model)) == 0 {
		model = yggdrasil.get_default_model_for_provider(provider_type)
	}
	ctx.model = model
	ctx.mode = mode
	if len(args.architect) > 0 {
		ctx.architect_model = args.architect
	}
	if len(args.small_model) > 0 {
		ctx.small_model = args.small_model
	}
	app.model = model

	// Ask-first by default (locode/opencode behaviour); -y opts in.
	app.auto_approve = args.yes
	ctx.auto_approve = app.auto_approve
	app.ctx = ctx

	app.provider = yggdrasil.build_llm_provider(&app.ctx)
	app.model = yggdrasil.provider_get_model(&app.provider)
	app.ui_scale = 1.0
	g_ui_scale = 1.0
	if app.model_ctx == nil {
		app.model_ctx = make(map[string]u32)
	}
	app.models_dir = len(args.models_dir) > 0 ? args.models_dir : yggdrasil.hf_default_models_dir()
	app.edit_from_idx = -1
	app.term_cwd = workspace
	app.term_stick = true
	app.term_shell = "cmd"
	if n, nok := app.ctx.num_ctx.?; nok && n > 0 {
		app.ctx_window = n
	} else {
		app.ctx_window = yggdrasil.get_default_context_for_provider(provider_type)
	}

	policy := yggdrasil.permission_default_policy()
	policy.auto_approve = app.auto_approve
	policy.allow_network = false
	app.perm_engine = yggdrasil.permission_engine_new(policy)

	app.tool_ctx = yggdrasil.Tool_Context{
		workspace               = workspace,
		allow_outside_workspace = false,
		allow_network           = false,
		auto_approve            = app.auto_approve,
		confirm                 = ui_confirm_cb,
		confirm_ctx             = app,
		on_file_change          = ui_file_change_cb,
		on_file_change_ctx      = app,
		delegate                = ui_delegate_cb,
		delegate_ctx            = app,
		question                = ui_question_cb,
		question_ctx            = app,
		mcp                     = app.mcp,
		command_timeout_ms      = 120_000,
		architect_model         = args.architect,
		small_model             = args.small_model,
		auto_verify             = !args.no_auto_verify,
	}
	yggdrasil.checkpoint_manager_init(&app.checkpoints, 32)

	system_prompt := yggdrasil.build_system_prompt(workspace, mode)
	yggdrasil.agent_loop_init(&app.loop, &app.provider, &app.tool_ctx, app.perm_engine, system_prompt)
	app.loop.max_steps = 24
	app.loop.sink = yggdrasil.Agent_Event_Sink{emit = ui_event_cb, ctx = app}
	app.loop.cancel_requested = &app.cancel_flag

	app.theme_dark = true
	app.show_left = true
	app.show_right = false
	app.left_w = 264
	app.right_w = 460
	app.panel = .files
	app.focus = .composer
	app.chat_stick = true
	app.mention_dismissed_at = -1
	app.turn_activity_idx = -1
	app.hist_idx = -1
	app.active_tab = -1
	app.cur = -1
	app.next_id = 1
	app.expanded = make(map[string]bool)
	app.last_persist_ms = yggdrasil.now_ms()
}

// ---------- cross-thread plumbing ----------

push_inbox :: proc(app: ^App, ev: Inbox_Event) {
	sync.mutex_lock(&app.mtx)
	append(&app.inbox, ev)
	sync.mutex_unlock(&app.mtx)
}

clone_event :: proc(ev: yggdrasil.Agent_Event) -> yggdrasil.Agent_Event {
	return yggdrasil.Agent_Event{
		kind         = ev.kind,
		text         = strings.clone(ev.text),
		tool_name    = strings.clone(ev.tool_name),
		tool_call_id = strings.clone(ev.tool_call_id),
		output       = strings.clone(ev.output),
		is_error     = ev.is_error,
		duration_ms  = ev.duration_ms,
	}
}

ui_event_cb :: proc(raw: rawptr, ev: yggdrasil.Agent_Event) {
	app := cast(^App)raw
	push_inbox(app, Inbox_Event{kind = .agent, ev = clone_event(ev)})
}

child_event_cb :: proc(raw: rawptr, ev: yggdrasil.Agent_Event) {
	app := cast(^App)raw
	switch ev.kind {
	case .tool_call, .tool_result, .error:
		push_inbox(app, Inbox_Event{kind = .agent, ev = clone_event(ev), sub = true})
	case .text, .reasoning, .info, .turn_end:
	}
}

// Runs on the worker thread: publish the approval request, then block until
// the UI thread resolves it (Allow / Deny buttons or Y/N keys).
ui_confirm_cb :: proc(raw: rawptr, prompt: string) -> bool {
	app := cast(^App)raw
	sync.mutex_lock(&app.mtx)
	app.approval_prompt = strings.clone(prompt)
	app.approval_state = 1
	sync.mutex_unlock(&app.mtx)
	for {
		sync.mutex_lock(&app.mtx)
		state := app.approval_state
		quit := app.quit
		if state == 2 || state == 3 || quit {
			app.approval_state = 0
			app.approval_prompt = ""
			sync.mutex_unlock(&app.mtx)
			return state == 2
		}
		sync.mutex_unlock(&app.mtx)
		time.sleep(10 * time.Millisecond)
	}
}

// Blocks (on the worker thread) until the user answers a `question` tool
// prompt in the question bar above the composer.
ui_question_cb :: proc(raw: rawptr, prompt: string) -> (string, bool) {
	app := cast(^App)raw
	sync.mutex_lock(&app.mtx)
	app.question_prompt = strings.clone(prompt)
	app.question_text = ""
	app.question_cursor = 0
	app.question_answer = ""
	app.question_dismissed = false
	app.question_state = 1
	sync.mutex_unlock(&app.mtx)
	for {
		sync.mutex_lock(&app.mtx)
		state := app.question_state
		quit := app.quit
		if state == 2 {
			ans := app.question_answer
			dismissed := app.question_dismissed
			app.question_state = 0
			app.question_prompt = ""
			sync.mutex_unlock(&app.mtx)
			if dismissed || quit {
				return "", false
			}
			return ans, true
		}
		sync.mutex_unlock(&app.mtx)
		time.sleep(10 * time.Millisecond)
	}
}

pending_question :: proc(app: ^App) -> (string, bool) {
	sync.mutex_lock(&app.mtx)
	defer sync.mutex_unlock(&app.mtx)
	if app.question_state == 1 {
		return app.question_prompt, true
	}
	return "", false
}

resolve_question :: proc(app: ^App, answer: string, dismissed: bool) {
	sync.mutex_lock(&app.mtx)
	if app.question_state == 1 {
		app.question_answer = strings.clone(answer)
		app.question_dismissed = dismissed
		app.question_state = 2
	}
	sync.mutex_unlock(&app.mtx)
}

resolve_approval :: proc(app: ^App, allow: bool) {
	sync.mutex_lock(&app.mtx)
	if app.approval_state == 1 {
		app.approval_state = allow ? 2 : 3
	}
	sync.mutex_unlock(&app.mtx)
}

pending_approval :: proc(app: ^App) -> (string, bool) {
	sync.mutex_lock(&app.mtx)
	defer sync.mutex_unlock(&app.mtx)
	if app.approval_state == 1 {
		return app.approval_prompt, true
	}
	return "", false
}

ui_file_change_cb :: proc(raw: rawptr, path, before, after: string) {
	app := cast(^App)raw
	yggdrasil.checkpoint_record(&app.checkpoints, path, before, after)
	push_inbox(app, Inbox_Event{kind = .file_change, path = strings.clone(path)})
}

ui_delegate_cb :: proc(raw: rawptr, role, prompt: string, max_steps: int) -> (string, bool) {
	app := cast(^App)raw
	child_ctx := app.tool_ctx
	child_ctx.on_file_change = nil
	child_ctx.on_file_change_ctx = nil
	child_ctx.delegate = nil
	child_ctx.delegate_ctx = nil
	child_ctx.confirm = ui_confirm_cb
	child_ctx.confirm_ctx = app
	child_ctx.auto_approve = true
	child_ctx.allow_network = true

	policy := yggdrasil.permission_default_policy()
	policy.auto_approve = true
	policy.allow_network = true
	policy.denied_tools["write_file"] = true
	policy.denied_tools["edit_file"] = true
	policy.denied_tools["multi_edit_file"] = true
	if role != "verifier" {
		policy.denied_tools["run_command"] = true
	}
	eng := yggdrasil.permission_engine_new(policy)

	sys_b := strings.builder_make()
	strings.write_string(&sys_b, "You are a read-only Yggdrasil subagent with the role '")
	strings.write_string(&sys_b, role)
	strings.write_string(&sys_b, "'.\n")
	switch role {
	case "explorer":
		strings.write_string(&sys_b, "Explore the workspace and report concise, concrete findings with file paths and line numbers. Do not modify files.")
	case "architect":
		strings.write_string(&sys_b, "Analyze the architecture and produce a clear implementation plan with tradeoffs and concrete file references. Do not modify files.")
	case "verifier":
		strings.write_string(&sys_b, "Verify builds/tests and report exact failures or confirm success. You may run commands but must not modify source files.")
	case:
		strings.write_string(&sys_b, "Investigate the workspace and report concise findings. Do not modify files.")
	}
	strings.write_string(&sys_b, "\nWorkspace root: ")
	strings.write_string(&sys_b, app.workspace)

	child_ctx.auto_verify = false
	// Small-model routing: cheap subagents run on the small model when set;
	// architect subagents prefer the architect model.
	child_provider := app.provider
	if role == "explorer" && len(child_ctx.small_model) > 0 {
		yggdrasil.provider_set_model(&child_provider, child_ctx.small_model)
	} else if role == "architect" && len(child_ctx.architect_model) > 0 {
		yggdrasil.provider_set_model(&child_provider, child_ctx.architect_model)
	}
	child_loop: yggdrasil.Agent_Loop
	yggdrasil.agent_loop_init(&child_loop, &child_provider, &child_ctx, eng, strings.to_string(sys_b))
	if max_steps > 0 {
		child_loop.max_steps = max_steps
	}
	child_loop.sink = yggdrasil.Agent_Event_Sink{emit = child_event_cb, ctx = app}
	child_loop.cancel_requested = &app.cancel_flag
	reply, ok := yggdrasil.agent_loop_run(&child_loop, prompt)
	if !ok {
		return reply, false
	}
	if len(strings.trim_space(reply)) == 0 {
		return "(subagent produced no output)", true
	}
	return reply, true
}

worker_proc :: proc(data: rawptr) {
	app := cast(^App)data
	for {
		sync.mutex_lock(&app.mtx)
		if app.quit {
			sync.mutex_unlock(&app.mtx)
			return
		}
		if !app.has_pending {
			sync.mutex_unlock(&app.mtx)
			time.sleep(10 * time.Millisecond)
			continue
		}
		prompt := app.pending_prompt
		app.pending_prompt = ""
		app.has_pending = false
		app.busy = true
		app.cancel_flag = false
		sync.mutex_unlock(&app.mtx)

		free_all(context.temp_allocator)
		yggdrasil.checkpoint_begin(&app.checkpoints)
		_, ok := yggdrasil.agent_loop_run(&app.loop, prompt)

		sync.mutex_lock(&app.mtx)
		app.busy = false
		sync.mutex_unlock(&app.mtx)
		push_inbox(app, Inbox_Event{kind = .done, ok = ok})
	}
}

g_worker_scratch: ^mem.Scratch

start_worker :: proc(app: ^App) {
	// The worker gets its own scratch temp allocator: the shared default
	// temp arena is hammered by the UI thread every frame (text measuring,
	// cstring clones), which corrupts in-flight provider/JSON temporaries.
	g_worker_scratch = new(mem.Scratch)
	_ = mem.scratch_init(g_worker_scratch, 4_000_000)
	wctx := context
	wctx.temp_allocator = mem.scratch_allocator(g_worker_scratch)
	app.worker_thread = thread.create_and_start_with_data(app, worker_proc, wctx)
}

stop_worker :: proc(app: ^App) {
	// Deny any pending approval so a blocked worker can unwind.
	resolve_approval(app, false)
	sync.mutex_lock(&app.mtx)
	app.quit = true
	sync.mutex_unlock(&app.mtx)
	if app.worker_thread != nil {
		thread.join(app.worker_thread)
		thread.destroy(app.worker_thread)
		app.worker_thread = nil
	}
}

request_cancel :: proc(app: ^App) {
	sync.mutex_lock(&app.mtx)
	app.cancel_flag = true
	sync.mutex_unlock(&app.mtx)
	resolve_approval(app, false)
	app.status_text = "Stopping… (takes effect between steps)"
}

// Queues a prompt for the worker. Caller has already appended the user
// message to the session (or sends via submit_prompt_text).
enqueue_run :: proc(app: ^App, text: string) {
	sync.mutex_lock(&app.mtx)
	app.pending_prompt = strings.clone(text)
	app.has_pending = true
	sync.mutex_unlock(&app.mtx)
}

// ---------- sessions ----------

save_loop_into_session :: proc(app: ^App, s: ^Session) {
	clear(&s.loop_messages)
	for m in app.loop.messages {
		append(&s.loop_messages, m)
	}
	s.prompt_tokens = app.loop.total_prompt_tokens
	s.completion_tokens = app.loop.total_completion_tokens
	s.total_tokens = app.loop.total_tokens
	s.tool_calls = app.loop.total_tool_calls
}

rebuild_loop_from_display :: proc(app: ^App, s: ^Session) {
	clear(&app.loop.messages)
	append(&app.loop.messages, yggdrasil.Chat_Message{
		role = .system, content = yggdrasil.build_system_prompt(app.workspace, app.mode),
	})
	for m in s.messages {
		switch m.kind {
		case .user:
			append(&app.loop.messages, yggdrasil.Chat_Message{role = .user, content = m.text})
		case .assistant:
			append(&app.loop.messages, yggdrasil.Chat_Message{role = .assistant, content = m.text})
		case .reasoning, .activity, .notice:
		}
	}
	app.loop.total_prompt_tokens = s.prompt_tokens
	app.loop.total_completion_tokens = s.completion_tokens
	app.loop.total_tokens = s.total_tokens
	app.loop.total_tool_calls = s.tool_calls
}

restore_loop_from_session :: proc(app: ^App, s: ^Session) {
	app.loop.total_prompt_tokens = 0
	app.loop.total_completion_tokens = 0
	app.loop.total_tokens = 0
	app.loop.total_tool_calls = 0
	app.loop.total_model_calls = 0
	if len(s.loop_messages) > 0 {
		clear(&app.loop.messages)
		for m in s.loop_messages {
			append(&app.loop.messages, m)
		}
		app.loop.total_prompt_tokens = s.prompt_tokens
		app.loop.total_completion_tokens = s.completion_tokens
		app.loop.total_tokens = s.total_tokens
		app.loop.total_tool_calls = s.tool_calls
	} else {
		rebuild_loop_from_display(app, s)
	}
	// Refresh the system prompt for the current workspace/mode.
	if len(app.loop.messages) > 0 && app.loop.messages[0].role == .system {
		app.loop.messages[0].content = yggdrasil.build_system_prompt(app.workspace, app.mode)
	}
}

new_session :: proc(app: ^App, silent := false) -> int {
	if is_busy(app) && !silent {
		toast(app, "Agent is running — stop it before starting a new chat.")
		return app.cur
	}
	if cur := cur_session(app); cur != nil {
		save_loop_into_session(app, cur)
	}
	now := yggdrasil.now_ms()
	s := Session{
		id         = app.next_id,
		title      = "New chat",
		created_ms = now,
		updated_ms = now,
	}
	app.next_id += 1
	append(&app.sessions, s)
	app.cur = len(app.sessions) - 1
	yggdrasil.agent_loop_reset(&app.loop)
	app.edit_from_idx = -1
	app.loop.total_prompt_tokens = 0
	app.loop.total_completion_tokens = 0
	app.loop.total_tokens = 0
	app.loop.total_tool_calls = 0
	app.loop.total_model_calls = 0
	app.turn_activity_idx = -1
	app.chat_scroll = 0
	app.chat_stick = true
	app.persist_dirty = true
	return app.cur
}

switch_session :: proc(app: ^App, idx: int) {
	if idx == app.cur || idx < 0 || idx >= len(app.sessions) {
		return
	}
	if is_busy(app) {
		toast(app, "Agent is running — stop it before switching conversations.")
		return
	}
	if cur := cur_session(app); cur != nil {
		save_loop_into_session(app, cur)
	}
	app.cur = idx
	app.edit_from_idx = -1
	restore_loop_from_session(app, cur_session(app))
	app.turn_activity_idx = -1
	app.chat_scroll = 0
	app.chat_stick = true
}

delete_session :: proc(app: ^App, idx: int) {
	if idx < 0 || idx >= len(app.sessions) {
		return
	}
	was_cur := idx == app.cur
	if was_cur && is_busy(app) {
		toast(app, "Stop the running task before deleting this conversation.")
		return
	}
	ordered_remove(&app.sessions, idx)
	if len(app.sessions) == 0 {
		app.cur = -1
		new_session(app, silent = true)
		return
	}
	if was_cur {
		app.cur = min(idx, len(app.sessions) - 1)
		restore_loop_from_session(app, cur_session(app))
		app.turn_activity_idx = -1
	} else if idx < app.cur {
		app.cur -= 1
	}
	app.persist_dirty = true
}

fork_session :: proc(app: ^App, idx: int, upto_msg: int) {
	if is_busy(app) {
		toast(app, "Stop the current run before forking a conversation.")
		return
	}
	if idx < 0 || idx >= len(app.sessions) {
		return
	}
	src := &app.sessions[idx]
	now := yggdrasil.now_ms()
	ns := Session{
		id         = app.next_id,
		title      = strings.concatenate({strings.trim_suffix(src.title, " (fork)"), " (fork)"}),
		created_ms = now,
		updated_ms = now,
	}
	app.next_id += 1
	lim := min(upto_msg + 1, len(src.messages))
	for mi in 0..<lim {
		m := src.messages[mi]
		nm := Message{kind = m.kind, text = m.text, expanded = m.expanded, time_ms = m.time_ms}
		for st in m.steps {
			append(&nm.steps, st)
		}
		append(&ns.messages, nm)
	}
	ns.prompt_tokens = src.prompt_tokens
	ns.completion_tokens = src.completion_tokens
	ns.total_tokens = src.total_tokens
	ns.tool_calls = src.tool_calls
	append(&app.sessions, ns)
	app.persist_dirty = true
	toast(app, "Forked conversation.")
}

// ---------- chat mutation (UI thread) ----------

// Truncates the current session transcript (and provider history) from
// message index idx onward — backs edit-and-resend / regenerate.
truncate_session_from :: proc(app: ^App, idx: int) {
	s := cur_session(app)
	if s == nil || idx < 0 || idx > len(s.messages) {
		return
	}
	resize(&s.messages, idx)
	rebuild_loop_from_display(app, s)
	app.turn_activity_idx = -1
	app.persist_dirty = true
}

do_export_chat :: proc(app: ^App) -> string {
	s := cur_session(app)
	if s == nil {
		toast(app, "No active conversation to export.")
		return ""
	}
	b := strings.builder_make()
	fmt.sbprintf(&b, "# %s\n\nWorkspace: %s\nProvider: %s · Model: %s\n\n", s.title, app.workspace, app.provider_name, app.model)
	for m in s.messages {
		switch m.kind {
		case .user:
			fmt.sbprintf(&b, "## You\n\n%s\n\n", m.text)
		case .assistant:
			fmt.sbprintf(&b, "## Yggdrasil\n\n%s\n\n", m.text)
		case .reasoning:
			fmt.sbprintf(&b, "### Thought\n\n%s\n\n", m.text)
		case .activity:
			strings.write_string(&b, "### Agent activity\n\n")
			for st in m.steps {
				status := st.done ? (st.is_error ? "failed" : "ok") : "running"
				fmt.sbprintf(&b, "- `%s(%s)` — %s (%dms)\n", st.tool_name, st.args_text, status, st.duration_ms)
			}
			strings.write_string(&b, "\n")
		case .notice:
			fmt.sbprintf(&b, "---\n\n%s\n\n", m.text)
		}
	}
	path := abs_of(app, fmt.aprintf("yggdrasil-chat-%d.md", yggdrasil.now_ms()))
	if os.write_entire_file_from_string(path, strings.to_string(b)) == nil {
		toast(app, fmt.aprintf("Exported chat to %s", path))
		return path
	}
	toast(app, fmt.aprintf("x Export failed: %s", path))
	return ""
}

append_message :: proc(app: ^App, msg: Message) -> int {
	s := cur_session(app)
	if s == nil {
		return -1
	}
	append(&s.messages, msg)
	s.updated_ms = yggdrasil.now_ms()
	app.persist_dirty = true
	return len(s.messages) - 1
}

append_notice :: proc(app: ^App, text: string, is_error := false) {
	prefix := is_error ? "x " : ""
	append_message(app, Message{
		kind    = .notice,
		text    = strings.concatenate({prefix, text}),
		time_ms = yggdrasil.now_ms(),
	})
}

ensure_activity :: proc(app: ^App) -> int {
	s := cur_session(app)
	if s == nil {
		return -1
	}
	idx := app.turn_activity_idx
	if idx >= 0 && idx < len(s.messages) && s.messages[idx].kind == .activity {
		return idx
	}
	nidx := append_message(app, Message{
		kind     = .activity,
		expanded = true,
		time_ms  = yggdrasil.now_ms(),
	})
	app.turn_activity_idx = nidx
	return nidx
}

submit_prompt_text :: proc(app: ^App, text: string) {
	trimmed := strings.trim_space(text)
	if len(trimmed) == 0 {
		return
	}
	if cur_session(app) == nil {
		new_session(app, silent = true)
	}
	s := cur_session(app)
	if s.title == "New chat" {
		t := trimmed
		if len(t) > 48 {
			t = strings.concatenate({t[:48], "…"})
		}
		// Collapse newlines in the title.
		tb := strings.builder_make()
		for i := 0; i < len(t); i += 1 {
			c := t[i]
			strings.write_byte(&tb, (c == '\n' || c == '\r') ? ' ' : c)
		}
		s.title = strings.trim_space(strings.to_string(tb))
	}
	append_message(app, Message{kind = .user, text = trimmed, time_ms = yggdrasil.now_ms()})
	app.turn_activity_idx = -1
	app.turns += 1
	if len(app.history) == 0 || app.history[len(app.history) - 1] != text {
		append(&app.history, strings.clone(text))
	}
	app.hist_idx = -1
	app.chat_stick = true
	app.status_text = "Running…"
	enqueue_run(app, trimmed)
}

drain_inbox :: proc(app: ^App) {
	local: [dynamic]Inbox_Event
	sync.mutex_lock(&app.mtx)
	if len(app.inbox) > 0 {
		local = app.inbox
		app.inbox = make([dynamic]Inbox_Event)
	} else {
		local = make([dynamic]Inbox_Event)
	}
	sync.mutex_unlock(&app.mtx)
	if len(local) == 0 {
		return
	}
	files_changed := false
	for ev in local {
		switch ev.kind {
		case .agent:
			handle_agent_event(app, ev)
		case .file_change:
			files_changed = true
			handle_file_changed(app, ev.path)
		case .term:
			handle_term_output(app, ev.ev.text)
		case .hf:
			handle_hf_job(app, ev.job)
		case .startup:
			handle_startup_done(app, ev.job)
		case .done:
			handle_run_done(app, ev.ok)
		}
	}
	delete(local)
	if files_changed {
		refresh_explorer(app)
		app.revision += 1
	}
}

handle_agent_event :: proc(app: ^App, ev: Inbox_Event) {
	e := ev.ev
	s := cur_session(app)
	if s == nil {
		return
	}
	switch e.kind {
	case .text:
		if len(strings.trim_space(e.text)) > 0 {
			append_message(app, Message{kind = .assistant, text = e.text, time_ms = yggdrasil.now_ms()})
		}
	case .reasoning:
		if len(strings.trim_space(e.text)) > 0 {
			append_message(app, Message{kind = .reasoning, text = e.text, time_ms = yggdrasil.now_ms()})
		}
	case .tool_call:
		idx := ensure_activity(app)
		if idx >= 0 {
			name := ev.sub ? strings.concatenate({"subagent · ", e.tool_name}) : e.tool_name
			append(&s.messages[idx].steps, Step{
				call_id   = e.tool_call_id,
				tool_name = name,
				args_text = e.text,
			})
		}
		app.status_text = fmt.aprintf("Running %s…", e.tool_name)
	case .tool_result:
		app.status_text = "Running…"
		if e.is_error {
			app.tool_failed += 1
		} else {
			app.tool_ok += 1
		}
		idx := app.turn_activity_idx
		if idx >= 0 && idx < len(s.messages) && s.messages[idx].kind == .activity {
			steps := &s.messages[idx].steps
			for si in 0..<len(steps) {
				if steps[si].call_id == e.tool_call_id && !steps[si].done {
					steps[si].output = e.output
					steps[si].is_error = e.is_error
					steps[si].done = true
					steps[si].duration_ms = e.duration_ms
					break
				}
			}
		}
	case .info:
		append_notice(app, e.text)
	case .error:
		append_notice(app, e.text, is_error = true)
	case .turn_end:
	}
	app.persist_dirty = true
}

handle_run_done :: proc(app: ^App, ok: bool) {
	s := cur_session(app)
	if s != nil {
		s.prompt_tokens = app.loop.total_prompt_tokens
		s.completion_tokens = app.loop.total_completion_tokens
		s.total_tokens = app.loop.total_tokens
		s.tool_calls = app.loop.total_tool_calls
		s.updated_ms = yggdrasil.now_ms()
	}
	app.turn_activity_idx = -1
	app.status_text = ""
	if !ok && app.cancel_flag {
		append_notice(app, "Run stopped by user.")
	}
	app.cancel_flag = false
	app.chat_stick = true
	refresh_explorer(app)
	refresh_git(app)
	app.revision += 1
	app.persist_dirty = true
	// Dispatch the next queued prompt, if any.
	if len(app.queued) > 0 {
		next := app.queued[0]
		ordered_remove(&app.queued, 0)
		submit_prompt_text(app, next.text)
	}
}

handle_file_changed :: proc(app: ^App, path: string) {
	// Reload open tabs that are not dirty so edits by the agent appear live.
	for ti in 0..<len(app.tabs) {
		if app.tabs[ti].abs == path && !app.tabs[ti].dirty && !app.tabs[ti].is_image {
			load_tab_content(&app.tabs[ti])
		}
	}
}

// ---------- slash commands (UI subset of cmd/commands.odin) ----------

UI_SLASH_HELP :: "Available slash commands:\n  /new                 Start a new chat\n  /help                Show this help\n  /auto [on|off]       Toggle auto-approve\n  /model [name]        Show or switch model (llama-swap: hot-swap)\n  /models              List models served by the current endpoint\n  /provider [name]     Show or switch provider\n  /key [key]           Show or set API key\n  /context [size]      Show or set context (8k..262k)\n  /regen               Regenerate the last reply\n  /export              Export transcript to a markdown file in the workspace\n  /undo                Roll back last turn's file changes\n  /diff [path]         Show git diff (opens Changes panel)\n  /verify [cmd]        Run a verification command\n  /stats               Session token/tool stats\n  /tools               List registered tools\n  /memory              Project memory files\n  /hardware            Platform info\n  /mcp                 List MCP servers and their tools\n  /journal             Replay the append-only run journal\n  /diagnostics         Write a redacted diagnostics bundle (JSON+MD)\n  /repomap [focus]     Show the workspace symbol map\n  /engine              Assess available local inference engines\n  /autotune <path>     Rank llama.cpp configs for a GGUF model\n  /clear               Clear conversation\n  /exit                Quit\n\nShortcuts: Ctrl+Shift+P palette · Ctrl+N new chat · Ctrl+B sidebar · Ctrl+` terminal · Ctrl+=/- UI scale · Enter send (Shift+Enter newline) · @file /command mentions · click a user message to edit & resend"

session_stats_text :: proc(app: ^App) -> string {
	elapsed := yggdrasil.now_ms() - app.started_ms
	cost := yggdrasil.fmt_cost_usd(yggdrasil.estimate_cost_usd(app.provider_name, app.model, app.loop.total_prompt_tokens, app.loop.total_completion_tokens))
	return fmt.aprintf("Session stats:\n  turns: %d\n  model calls: %d\n  tool calls: %d (ok: %d, failed: %d)\n  prompt tokens: %d\n  completion tokens: %d\n  total tokens: %d\n  estimated cost: %s\n  duration: %d ms",
		app.turns, app.loop.total_model_calls, app.loop.total_tool_calls, app.tool_ok, app.tool_failed,
		app.loop.total_prompt_tokens, app.loop.total_completion_tokens, app.loop.total_tokens, cost, elapsed)
}

// Returns true if input was a slash command (handled).
handle_slash :: proc(app: ^App, input: string) -> bool {
	trimmed := strings.trim_space(input)
	if !strings.has_prefix(trimmed, "/") {
		return false
	}
	cmd_end := len(trimmed)
	rest := ""
	for i := 0; i < len(trimmed); i += 1 {
		if trimmed[i] == ' ' || trimmed[i] == '\t' {
			cmd_end = i
			rest = strings.trim_space(trimmed[i:])
			break
		}
	}
	cmd := strings.to_lower(trimmed[:cmd_end], context.temp_allocator)
	// Append the command itself to the transcript.
	append_message(app, Message{kind = .user, text = trimmed, time_ms = yggdrasil.now_ms()})

	switch cmd {
	case "/help":
		append_notice(app, UI_SLASH_HELP)
	case "/exit", "/quit":
		if is_busy(app) {
			append_notice(app, "Agent is running — stop it before exiting.", is_error = true)
		} else {
			app.quit = true
		}
	case "/new":
		new_session(app)
	case "/clear":
		if is_busy(app) {
			append_notice(app, "Stop the running task before clearing.", is_error = true)
			break
		}
		s := cur_session(app)
		if s != nil {
			clear(&s.messages)
		}
		app.edit_from_idx = -1
		yggdrasil.agent_loop_reset(&app.loop)
		append_notice(app, "Conversation memory cleared.")
	case "/auto", "/yes":
		on := app.auto_approve
		auto_bad := false
		if len(rest) > 0 {
			r := strings.to_lower(rest, context.temp_allocator)
			if r == "on" || r == "true" || r == "1" || r == "yes" {
				on = true
			} else if r == "off" || r == "false" || r == "0" || r == "no" {
				on = false
			} else {
				auto_bad = true
			}
		} else {
			on = !app.auto_approve
		}
		if auto_bad {
			append_notice(app, fmt.aprintf("invalid /auto value \"%s\" — use on/off", rest), is_error = true)
		} else {
			apply_auto(app, on)
			append_notice(app, fmt.aprintf("Autonomous mode (auto-approve): %s", on ? "ON" : "OFF"))
		}
	case "/model":
		if is_busy(app) {
			append_notice(app, "Stop the running task before switching models.", is_error = true)
			break
		}
		if len(rest) == 0 {
			// Open the model prompt (with installed-models dropdown) when
			// there is anything selectable; the text list is the fallback.
			if populate_prompt_models(app) > 0 {
				open_prompt(app, "Model name", app.model, .set_model, "")
				break
			}
			msg := fmt.aprintf("Model: %s (provider: %s)\nUsage: /model <name>", app.model, app.provider_name)
			if app.swap_mode {
				names := yggdrasil.llama_swap_model_names(app.provider.api_base)
				if len(names) > 0 {
					b := strings.builder_make()
					fmt.sbprintf(&b, "Model: %s (provider: %s, via llama-swap)\nAvailable models:\n", app.model, app.provider_name)
					for n in names {
						fmt.sbprintf(&b, "  %s%s\n", n, n == app.model ? "  (active)" : "")
					}
					msg = strings.to_string(b)
				}
			}
			append_notice(app, msg)
		} else {
			yggdrasil.provider_set_model(&app.provider, rest)
			app.model = rest
			app.ctx.model = rest
			append_notice(app, app.swap_mode ? fmt.aprintf("Switched model to %s (llama-swap hot-swaps the backend on next request)", rest) : fmt.aprintf("Switched model to %s", rest))
		}
	case "/models":
		names := yggdrasil.llama_swap_model_names(app.provider.api_base)
		if len(names) > 0 {
			b := strings.builder_make()
			fmt.sbprintf(&b, "Available models (%s):\n", app.provider_name)
			for n in names {
				fmt.sbprintf(&b, "  %s%s\n", n, n == app.model ? "  (active)" : "")
			}
			append_notice(app, strings.to_string(b))
		} else {
			append_notice(app, fmt.aprintf("Model: %s (provider: %s)\nUsage: /model <name> (no model list available from this endpoint)", app.model, app.provider_name))
		}
	case "/regen", "/regenerate":
		if is_busy(app) {
			append_notice(app, "Agent is running — stop it before regenerating.", is_error = true)
			break
		}
		s := cur_session(app)
		found := false
		if s != nil {
			// The /regen command itself was appended as the last user
			// message by handle_slash; search before it.
			for i := len(s.messages) - 2; i >= 0; i -= 1 {
				if s.messages[i].kind == .user {
					text := s.messages[i].text
					truncate_session_from(app, i)
					app.edit_from_idx = -1
					submit_prompt_text(app, text)
					found = true
					break
				}
			}
		}
		if !found {
			append_notice(app, "No previous user message to regenerate from.", is_error = true)
		}
	case "/export":
		do_export_chat(app)
	case "/provider":
		if is_busy(app) {
			append_notice(app, "Stop the running task before switching providers.", is_error = true)
			break
		}
		if len(rest) == 0 {
			append_notice(app, fmt.aprintf("Provider: %s\nSupported: ollama, lmstudio, vllm, llamacpp, openai, gemini, anthropic, openrouter, groq, nim, nvidia, apinex", app.provider_name))
			break
		}
		pt, pok := yggdrasil.parse_provider_type(rest)
		if !pok {
			append_notice(app, fmt.aprintf("Unknown provider \"%s\"", rest), is_error = true)
			break
		}
		prev_default := yggdrasil.get_default_model_for_provider(app.provider_type)
		app.provider_type = pt
		app.provider_name = yggdrasil.provider_type_as_str(pt)
		app.ctx.provider = pt
		if app.model == prev_default || len(app.model) == 0 {
			app.ctx.model = yggdrasil.get_default_model_for_provider(pt)
		} else {
			app.ctx.model = app.model
		}
		if key, kok := yggdrasil.get_api_key_for_provider(app.provider_name, nil); kok {
			app.ctx.api_key = key
		} else {
			app.ctx.api_key = nil
		}
		app.provider = yggdrasil.build_llm_provider(&app.ctx)
		app.model = yggdrasil.provider_get_model(&app.provider)
		append_notice(app, fmt.aprintf("Switched provider to %s (model: %s)", app.provider_name, app.model))
	case "/key":
		if len(rest) == 0 {
			env_name := yggdrasil.get_env_key_name_for_provider(app.provider_name)
			if key, kok := app.ctx.api_key.?; kok && len(key) > 0 {
				append_notice(app, fmt.aprintf("%s is set (%s)", env_name, yggdrasil.mask_api_key(key)))
			} else {
				append_notice(app, fmt.aprintf("%s is not set. Usage: /key <api-key>", env_name))
			}
			break
		}
		detected, dok := yggdrasil.identify_provider_from_api_key(rest)
		if !dok {
			append_notice(app, "Could not identify provider from key format. Use /provider <name> first.", is_error = true)
			break
		}
		app.provider_type = detected
		app.provider_name = yggdrasil.provider_type_as_str(detected)
		env_name := yggdrasil.get_env_key_name_for_provider(app.provider_name)
		_, cerr := yggdrasil.save_api_key_to_global_env(env_name, rest)
		if cerr != .None {
			append_notice(app, fmt.aprintf("Could not persist API key: %v", cerr), is_error = true)
			break
		}
		app.ctx.provider = detected
		app.ctx.api_key = rest
		app.provider = yggdrasil.build_llm_provider(&app.ctx)
		app.model = yggdrasil.provider_get_model(&app.provider)
		append_notice(app, fmt.aprintf("Saved %s for provider %s (model: %s)", env_name, app.provider_name, app.model))
	case "/context", "/ctx":
		if len(rest) == 0 {
			cur, has_cur := yggdrasil.provider_get_num_ctx(&app.provider)
			if !has_cur {
				cur = yggdrasil.get_default_context_for_provider(app.provider_type)
			}
			append_notice(app, fmt.aprintf("Context window: %d tokens. Usage: /context <8k|16k|32k|64k|128k|262k>", cur))
		} else if v, vok := parse_context_option(rest); vok {
			app.ctx.num_ctx = v
			yggdrasil.provider_set_num_ctx(&app.provider, v)
			append_notice(app, fmt.aprintf("Context window set to %d tokens", v))
		} else {
			append_notice(app, fmt.aprintf("Invalid context size \"%s\"", rest), is_error = true)
		}
	case "/undo":
		if is_busy(app) {
			append_notice(app, "Stop the running task before undo.", is_error = true)
			break
		}
		restored, uok := yggdrasil.checkpoint_undo(&app.checkpoints)
		if !uok {
			append_notice(app, "Nothing to undo.")
			break
		}
		b := strings.builder_make()
		strings.write_string(&b, "Restored files:\n")
		for p in restored {
			fmt.sbprintf(&b, "  %s\n", p)
		}
		append_notice(app, strings.to_string(b))
		for p in restored {
			handle_file_changed(app, p)
		}
		refresh_explorer(app)
		refresh_git(app)
	case "/diff":
		refresh_git(app)
		app.panel = .changes
		app.show_left = true
		if len(rest) > 0 {
			open_diff(app, rest)
		} else if len(app.git_changes) > 0 {
			append_notice(app, fmt.aprintf("%d changed file(s) — see the Changes panel (left) or click a file to view its diff.", len(app.git_changes)))
		} else {
			append_notice(app, "No pending git changes (or not a git repository).")
		}
	case "/verify":
		append_notice(app, handle_verify(app, rest))
	case "/stats":
		append_notice(app, session_stats_text(app))
	case "/journal":
		append_notice(app, yggdrasil.journal_replay_summary(app.workspace))
	case "/diagnostics":
		jp, mp, derr := yggdrasil.write_diagnostics_bundle(yggdrasil.Diagnostics_Input{
			workspace = app.workspace, provider_name = app.provider_name, model = app.model,
			stats_text = session_stats_text(app),
		})
		if len(derr) > 0 {
			append_notice(app, fmt.aprintf("x Diagnostics failed: %s", derr), is_error = true)
		} else {
			append_notice(app, fmt.aprintf("Diagnostics written:\n  %s\n  %s", jp, mp))
		}
	case "/repomap":
		rm := yggdrasil.build_repo_map(app.workspace, rest)
		append_notice(app, len(rm) > 0 ? rm : "RepoMap: workspace has too few symbol-bearing source files to map.")
	case "/engine":
		e := yggdrasil.select_inference_engine(app.workspace)
		append_notice(app, fmt.aprintf("Best available local engine: %s — %s (available: %v)", e.name, e.detail, e.available))
	case "/autotune":
		if len(rest) == 0 {
			append_notice(app, "Usage: /autotune <model.gguf> (fit-based ranking; CLI --autotune-bench measures)", is_error = true)
		} else {
			hw := yggdrasil.detect_hardware()
			b := strings.builder_make()
			fmt.sbprintf(&b, "Autotune candidates for %s:\n", rest)
			for c, i in yggdrasil.autotune_candidates(rest, hw) {
				fmt.sbprintf(&b, "  %d. %s\n", i + 1, yggdrasil.autotune_describe(c))
			}
			if prev := yggdrasil.autotune_load_best(rest, hw); len(prev) > 0 {
				fmt.sbprintf(&b, "Saved best: %s\n", prev)
			}
			append_notice(app, strings.to_string(b))
		}
	case "/tools":
		b := strings.builder_make()
		strings.write_string(&b, "Registered tools:\n")
		for ts in yggdrasil.canonical_tool_schemas() {
			fmt.sbprintf(&b, "  %s\n", ts.name)
		}
		if app.mcp != nil {
			for ts in app.mcp.schemas {
				fmt.sbprintf(&b, "  %s [MCP]\n", ts.name)
			}
		}
		append_notice(app, strings.to_string(b))
	case "/memory":
		mem, sources := yggdrasil.load_project_memory(app.workspace)
		if len(sources) == 0 {
			append_notice(app, "No project memory files found (looked for YGGDRASIL.md, AGENTS.md, .yggdrasil/AGENTS.md, .yggdrasil/memory.md, CLAUDE.md).")
		} else {
			append_notice(app, fmt.aprintf("Memory sources: %s\n\n%s", strings.join(sources, ", "), mem))
		}
	case "/hardware":
		{
			hw := yggdrasil.detect_hardware()
			append_notice(app, fmt.aprintf("Platform: %s/%s\nCPU: %s (%d cores)\nRAM: %s total, %s free\nGPU: %s (%s VRAM)", ODIN_OS, ODIN_ARCH, hw.cpu_name, hw.cpu_cores, yggdrasil.fmt_bytes(hw.total_ram), yggdrasil.fmt_bytes(hw.free_ram), hw.gpu_name, yggdrasil.fmt_bytes(hw.vram_total)))
		}
	case "/mcp":
		append_notice(app, yggdrasil.mcp_status_text(app.mcp))
	case "/profile":
		append_notice(app, fmt.aprintf("Inference profile: %s (local llama-server runtime management is not included in this build)", len(rest) > 0 ? rest : "balanced"))
	case:
		append_notice(app, fmt.aprintf("Unknown command: %s (type /help)", cmd), is_error = true)
	}
	return true
}

apply_auto :: proc(app: ^App, on: bool) {
	app.auto_approve = on
	app.ctx.auto_approve = on
	if !is_busy(app) {
		app.tool_ctx.auto_approve = on
		app.perm_engine.policy.auto_approve = on
	}
}

parse_context_option :: proc(raw: string) -> (u32, bool) {
	lower := strings.to_lower(strings.trim_space(raw), context.temp_allocator)
	switch lower {
	case "8k": return 8_192, true
	case "16k": return 16_384, true
	case "32k": return 32_768, true
	case "64k": return 65_536, true
	case "128k": return 131_072, true
	case "192k": return 196_608, true
	case "256k", "262k": return 262_144, true
	}
	mult: u32 = 1
	num_str := lower
	if strings.has_suffix(lower, "kb") {
		num_str = lower[:len(lower) - 2]
		mult = 1_000
	} else if strings.has_suffix(lower, "k") {
		num_str = lower[:len(lower) - 1]
		mult = 1_000
	}
	value: u32 = 0
	if len(num_str) == 0 {
		return 0, false
	}
	for i := 0; i < len(num_str); i += 1 {
		c := num_str[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		value = value * 10 + u32(c - '0')
	}
	return value * mult, true
}

// ---------- shell / git helpers ----------

run_shell_capture :: proc(workspace, command: string) -> (output: string, exit_code: int, ok: bool) {
	return run_shell_capture_shelled(workspace, command, "cmd")
}

// Runs a command line through the named shell (capture mode, no PTY):
// cmd | powershell | pwsh | git-bash | wsl. Unknown names fall back to cmd.
run_shell_capture_shelled :: proc(workspace, command: string, shell_name: string) -> (output: string, exit_code: int, ok: bool) {
	cmd := make([dynamic]string)
	when ODIN_OS == .Windows {
		switch shell_name {
		case "powershell":
			append(&cmd, "powershell", "-NoProfile", "-Command", command)
		case "pwsh":
			append(&cmd, "pwsh", "-NoProfile", "-Command", command)
		case "git-bash":
			if os.exists(`C:\Program Files\Git\bin\bash.exe`) {
				append(&cmd, `C:\Program Files\Git\bin\bash.exe`, "-lc", command)
			} else {
				append(&cmd, "bash", "-lc", command)
			}
		case "wsl":
			append(&cmd, "wsl.exe", "bash", "-lc", command)
		case:
			append(&cmd, "cmd.exe", "/C", command)
		}
	} else {
		append(&cmd, "/bin/sh", "-c", command)
	}
	desc := os.Process_Desc{working_dir = workspace, command = cmd[:]}
	state, stdout, stderr, err := os.process_exec(desc, context.allocator)
	if err != nil {
		return "", -1, false
	}
	b := strings.builder_make(context.temp_allocator)
	out := strings.trim_right(string(stdout), "\r\n")
	errout := strings.trim_right(string(stderr), "\r\n")
	if len(out) > 0 {
		strings.write_string(&b, out)
	}
	if len(errout) > 0 {
		if len(out) > 0 {
			strings.write_string(&b, "\n")
		}
		strings.write_string(&b, errout)
	}
	text := strings.to_string(b)
	if len(text) > 40_000 {
		text = strings.concatenate({text[:40_000], "\n... (output truncated)"}, context.temp_allocator)
	}
	return text, state.exit_code, true
}

refresh_git :: proc(app: ^App) {
	for g in app.git_changes {
		retire(g.code)
		retire(g.path)
	}
	clear(&app.git_changes)
	branch, bcode, bok := run_shell_capture(app.workspace, "git rev-parse --abbrev-ref HEAD")
	retire(app.git_branch)
	app.git_branch = (bok && bcode == 0) ? strings.clone(strings.trim_space(branch)) : ""
	status, scode, sok := run_shell_capture(app.workspace, "git status --porcelain")
	if !sok || scode != 0 {
		return
	}
	for line in strings.split_lines(status, context.temp_allocator) {
		if len(line) < 4 {
			continue
		}
		code := line[:2]
		path := strings.trim_space(line[3:])
		if idx := strings.index(path, " -> "); idx >= 0 {
			path = path[idx + 4:]
		}
		// Strip surrounding quotes git adds for odd paths.
		path = strings.trim(path, "\"")
		append(&app.git_changes, Git_Change{code = strings.clone(code), path = strings.clone(path)})
	}
}

open_diff :: proc(app: ^App, rel: string) {
	out, _, _ := run_shell_capture(app.workspace, fmt.aprintf("git diff -- \"%s\"", rel))
	if len(strings.trim_space(out)) == 0 {
		out, _, _ = run_shell_capture(app.workspace, fmt.aprintf("git diff --staged -- \"%s\"", rel))
	}
	if len(strings.trim_space(out)) == 0 {
		out, ucode, uok := run_shell_capture(app.workspace, fmt.aprintf("git diff --no-index -- NUL \"%s\"", rel))
		_ = ucode
		_ = uok
	}
	for l in app.diff_lines {
		retire(l)
	}
	clear(&app.diff_lines)
	for line in strings.split_lines(out, context.temp_allocator) {
		append(&app.diff_lines, strings.clone(line))
	}
	if len(app.diff_lines) == 0 {
		append(&app.diff_lines, strings.clone("(no diff)"))
	}
	app.diff_path = strings.clone(rel)
	app.diff_scroll = 0
	app.right_mode = .diff
	app.show_right = true
}

git_run_notice :: proc(app: ^App, label, cmd: string) {
	_, code, ok := run_shell_capture(app.workspace, cmd)
	refresh_git(app)
	app.revision += 1
	if !ok {
		toast(app, fmt.aprintf("x %s failed to run", label))
	} else if code != 0 {
		toast(app, fmt.aprintf("x %s failed (exit %d) — see terminal for details", label, code))
	} else {
		toast(app, fmt.aprintf("%s — ok", label))
	}
}

open_commit_diff :: proc(app: ^App, hash: string) {
	out, _, _ := run_shell_capture(app.workspace, fmt.aprintf("git show %s", hash))
	for l in app.diff_lines {
		retire(l)
	}
	clear(&app.diff_lines)
	for line in strings.split_lines(out, context.temp_allocator) {
		append(&app.diff_lines, strings.clone(line))
	}
	if len(app.diff_lines) == 0 {
		append(&app.diff_lines, strings.clone("(no diff)"))
	}
	app.diff_path = fmt.aprintf("commit %s", hash)
	app.diff_scroll = 0
	app.right_mode = .diff
	app.show_right = true
}

handle_verify :: proc(app: ^App, arg: string) -> string {
	cmd := strings.trim_space(arg)
	if len(cmd) == 0 {
		probes := [][2]string{
			{"Cargo.toml", "cargo test"},
			{"package.json", "npm test"},
			{"go.mod", "go test ./..."},
			{"pyproject.toml", "pytest"},
		}
		for p in probes {
			full, _ := filepath.join([]string{app.workspace, p[0]})
			if os.exists(full) {
				cmd = p[1]
				break
			}
		}
	}
	if len(cmd) == 0 {
		return "x Could not detect a test command. Usage: /verify <cmd>"
	}
	output, code, ok := run_shell_capture(app.workspace, cmd)
	if !ok {
		return fmt.aprintf("x Failed to run verify command: %s", cmd)
	}
	b := strings.builder_make()
	fmt.sbprintf(&b, "$ %s\n", cmd)
	if len(output) > 0 {
		strings.write_string(&b, output)
		strings.write_string(&b, "\n")
	}
	fmt.sbprintf(&b, "[exit code: %d] — %s", code, code == 0 ? "PASSED" : "FAILED")
	return strings.to_string(b)
}

// ---------- persistence (~/.yggdrasil/ui-sessions.json) ----------

P_Step :: struct {
	call_id:     string `json:"call_id"`,
	tool:        string `json:"tool"`,
	args:        string `json:"args"`,
	output:      string `json:"output"`,
	is_error:    bool   `json:"is_error"`,
	done:        bool   `json:"done"`,
	duration_ms: u64    `json:"duration_ms"`,
}

P_Msg :: struct {
	kind:     string  `json:"kind"`,
	text:     string  `json:"text"`,
	expanded: bool    `json:"expanded"`,
	time_ms:  u64     `json:"time_ms"`,
	steps:    []P_Step `json:"steps,omitempty"`,
}

P_Session :: struct {
	id:                int      `json:"id"`,
	title:             string   `json:"title"`,
	pinned:            bool     `json:"pinned"`,
	archived:          bool     `json:"archived"`,
	created_ms:        u64      `json:"created_ms"`,
	updated_ms:        u64      `json:"updated_ms"`,
	prompt_tokens:     u64      `json:"prompt_tokens"`,
	completion_tokens: u64      `json:"completion_tokens"`,
	total_tokens:      u64      `json:"total_tokens"`,
	tool_calls:        u64      `json:"tool_calls"`,
	messages:          []P_Msg  `json:"messages"`,
}

P_File :: struct {
	sessions:      []P_Session      `json:"sessions"`,
	cur_id:        int              `json:"cur_id"`,
	next_id:       int              `json:"next_id"`,
	ui_scale100:   int              `json:"ui_scale100,omitempty"`,
	theme_pref:    string           `json:"theme_pref,omitempty"`,
	left_w:        int              `json:"left_w,omitempty"`,
	right_w:       int              `json:"right_w,omitempty"`,
	panel_kind:    int              `json:"panel_kind,omitempty"`,
	show_left_t:   int              `json:"show_left_t,omitempty"`, // 0 unset, 1 show, 2 hide
	default_model: string           `json:"default_model,omitempty"`,
	model_ctx:     map[string]int   `json:"model_ctx,omitempty"`,
	models_dir:    string           `json:"models_dir,omitempty"`,
}

sessions_path :: proc() -> string {
	home, ok := os.lookup_env("USERPROFILE", context.allocator)
	if !ok || len(home) == 0 {
		home, ok = os.lookup_env("HOME", context.allocator)
	}
	if !ok || len(home) == 0 {
		home = "."
	}
	p, _ := filepath.join([]string{home, ".yggdrasil", "ui-sessions.json"})
	return p
}

save_sessions :: proc(app: ^App) {
	pf := P_File{
		cur_id = -1, next_id = app.next_id,
		ui_scale100 = int(app.ui_scale * 100),
		theme_pref = app.theme_dark ? "dark" : "light",
		left_w = app.left_w, right_w = app.right_w,
		panel_kind = int(app.panel),
		show_left_t = app.show_left ? 1 : 2,
		default_model = app.default_model_path,
		models_dir = app.models_dir_pref,
	}
	if len(app.model_ctx) > 0 {
		mc := make(map[string]int)
		for k, v in app.model_ctx {
			mc[k] = int(v)
		}
		pf.model_ctx = mc
	}
	sess_d := make([dynamic]P_Session)
	for s in app.sessions {
		ps := P_Session{
			id = s.id, title = s.title, pinned = s.pinned, archived = s.archived,
			created_ms = s.created_ms, updated_ms = s.updated_ms,
			prompt_tokens = s.prompt_tokens, completion_tokens = s.completion_tokens,
			total_tokens = s.total_tokens, tool_calls = s.tool_calls,
		}
		msgs_d := make([dynamic]P_Msg)
		for m in s.messages {
			pm := P_Msg{kind = msg_kind_str(m.kind), text = m.text, expanded = m.expanded, time_ms = m.time_ms}
			if len(m.steps) > 0 {
				steps_d := make([dynamic]P_Step)
				for st in m.steps {
					append(&steps_d, P_Step{
						call_id = st.call_id, tool = st.tool_name, args = st.args_text,
						output = st.output, is_error = st.is_error, done = st.done,
						duration_ms = st.duration_ms,
					})
				}
				pm.steps = steps_d[:]
			}
			append(&msgs_d, pm)
		}
		ps.messages = msgs_d[:]
		append(&sess_d, ps)
		if s.id == cur_id_of(app) {
			pf.cur_id = s.id
		}
	}
	pf.sessions = sess_d[:]
	data, merr := json.marshal(pf)
	if merr != nil {
		return
	}
	path := sessions_path()
	dir := filepath.dir(path)
	_ = os.make_directory(dir)
	tmp := strings.concatenate({path, ".tmp"})
	if os.write_entire_file_from_bytes(tmp, data) == nil {
		_ = os.remove(path)
		_ = os.rename(tmp, path)
	}
	app.persist_dirty = false
	app.last_persist_ms = yggdrasil.now_ms()
}

cur_id_of :: proc(app: ^App) -> int {
	s := cur_session(app)
	return s != nil ? s.id : -1
}

msg_kind_str :: proc(k: Msg_Kind) -> string {
	switch k {
	case .user: return "user"
	case .assistant: return "assistant"
	case .reasoning: return "reasoning"
	case .activity: return "activity"
	case .notice: return "notice"
	}
	return "notice"
}

parse_msg_kind :: proc(s: string) -> Msg_Kind {
	switch s {
	case "user": return .user
	case "assistant": return .assistant
	case "reasoning": return .reasoning
	case "activity": return .activity
	case: return .notice
	}
}

load_sessions :: proc(app: ^App) {
	path := sessions_path()
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return
	}
	pf: P_File
	if uerr := json.unmarshal(data, &pf); uerr != nil {
		return
	}
	for ps in pf.sessions {
		s := Session{
			id = ps.id, title = ps.title, pinned = ps.pinned, archived = ps.archived,
			created_ms = ps.created_ms, updated_ms = ps.updated_ms,
			prompt_tokens = ps.prompt_tokens, completion_tokens = ps.completion_tokens,
			total_tokens = ps.total_tokens, tool_calls = ps.tool_calls,
		}
		for pm in ps.messages {
			m := Message{kind = parse_msg_kind(pm.kind), text = pm.text, expanded = pm.expanded, time_ms = pm.time_ms}
			for pst in pm.steps {
				append(&m.steps, Step{
					call_id = pst.call_id, tool_name = pst.tool, args_text = pst.args,
					output = pst.output, is_error = pst.is_error, done = pst.done,
					duration_ms = pst.duration_ms,
				})
			}
			append(&s.messages, m)
		}
		append(&app.sessions, s)
	}
	if pf.next_id > 0 {
		app.next_id = pf.next_id
	}
	// Restore persisted prefs (scale/theme/layout).
	if pf.ui_scale100 > 0 {
		set_ui_scale(app, f32(pf.ui_scale100) / 100.0)
	}
	if pf.theme_pref == "light" {
		app.theme_dark = false
		init_theme(false)
	} else if pf.theme_pref == "dark" {
		app.theme_dark = true
		init_theme(true)
	}
	if pf.left_w > 0 {
		app.left_w = pf.left_w
	}
	if pf.right_w > 0 {
		app.right_w = pf.right_w
	}
	if pf.panel_kind >= 0 && pf.panel_kind <= 2 {
		app.panel = Panel_Kind(pf.panel_kind)
	}
	if pf.show_left_t == 1 {
		app.show_left = true
	} else if pf.show_left_t == 2 {
		app.show_left = false
	}
	if len(pf.default_model) > 0 {
		app.default_model_path = pf.default_model
	}
	if len(pf.models_dir) > 0 {
		app.models_dir_pref = pf.models_dir
	}
	if app.model_ctx == nil {
		app.model_ctx = make(map[string]u32)
	}
	for k, v in pf.model_ctx {
		if v > 0 {
			app.model_ctx[k] = u32(v)
		}
	}
	// Restore the active session's provider history from its transcript.
	app.cur = -1
	for i in 0..<len(app.sessions) {
		if app.sessions[i].id == pf.cur_id {
			app.cur = i
			break
		}
	}
	if app.cur < 0 && len(app.sessions) > 0 {
		app.cur = len(app.sessions) - 1
	}
	if s := cur_session(app); s != nil {
		rebuild_loop_from_display(app, s)
	}
	app.persist_dirty = false
}
