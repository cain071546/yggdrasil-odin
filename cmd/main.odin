package main

// Yggdrasil command-line interface (Odin port of `crates/yggdrasil-cli/src/main.rs`).
// Preserves all CLI flags, wires the native CLI to the agent loop, and provides
// an interactive REPL with the 18 canonical slash commands.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

import yggdrasil "../yggdrasil"

PROVIDERS_USAGE :: "gemini | anthropic | apinex | openai | openrouter | groq | nim | nvidia | llamacpp | ollama | lmstudio | vllm"

Cli_Options :: struct {
	version:          bool,
	help:             bool,
	provider:         string,
	model:            string,
	ctx:              string,
	profile:          string,
	model_path:       string,
	llama_server:     string,
	swap:             bool,
	models_dir:       string,
	swap_config:      string,
	hf_search:        string,
	hf_download:      string,
	benchmark:        string,
	mmproj:           string,
	engram:           string,
	no_mmproj:        bool,
	port:             string,
	no_auto_start:    bool,
	api_base:         string,
	api_key:          string,
	yes:              bool,
	auto:             bool,
	resume:           bool,
	file:             string,
	dir:              string,
	architect:        string,
	small_model:      string,
	autotune:         string,
	autotune_bench:   bool,
	no_auto_verify:   bool,
	allow_test_edits: bool,
	mode:             string,
	host:             string,
	prompt:           [dynamic]string,
}

Session_Stats :: struct {
	turns:                u64,
	successful_tool_calls: u64,
	failed_tool_calls:    u64,
	tool_calls:           u64,
}

App :: struct {
	llama_rt:       ^yggdrasil.Llama_Runtime,
	swap_mode:      bool,
	mcp:            ^yggdrasil.Mcp_Manager,
	opts:           Cli_Options,
	ctx:            yggdrasil.Agent_Context,
	provider:       yggdrasil.Llm_Provider,
	provider_type:  yggdrasil.Provider_Type,
	provider_name:  string,
	model:          string,
	profile:        string,
	auto_approve:   bool,
	mode:           yggdrasil.Agent_Mode,
	interactive:    bool,
	workspace:      string,
	loop:           yggdrasil.Agent_Loop,
	tool_ctx:       yggdrasil.Tool_Context,
	perm_engine:    ^yggdrasil.Permission_Engine,
	checkpoints:    yggdrasil.Checkpoint_Manager,
	stats:          Session_Stats,
	started_ms:     u64,
	should_exit:    bool,
	mid_line:       bool,
}

print_usage :: proc() {
	fmt.println("Local-First AI Developer CLI")
	fmt.println()
	fmt.println("Usage: yggdrasil [OPTIONS] [PROMPT]...")
	fmt.println()
	fmt.println("Arguments:")
	fmt.println("  [PROMPT]...  Initial coding instruction to execute")
	fmt.println()
	fmt.println("Options:")
	fmt.println("  -V, --version              Print version")
	fmt.println("  -p, --provider <PROVIDER>  Provider: " + PROVIDERS_USAGE)
	fmt.println("  -m, --model <MODEL>        Model to use (or alias for local TurboQuant model)")
	fmt.println("  -c, --ctx <CTX>            Context window size (e.g. 32k, 64k, 128k, 262k)")
	fmt.println("      --profile <PROFILE>    Inference profile: ultra-context | performance | large-context | balanced")
	fmt.println("      --model-path <PATH>    Absolute path to local .gguf model file")
	fmt.println("      --llama-server <PATH>  Path to llama-server executable")
	fmt.println("      --port <PORT>          Port for local model server (default: 8081 or auto-selected)")
	fmt.println("      --no-auto-start        Disable automatic start of llama-server")
	fmt.println("      --swap               Use bundled llama-swap: one proxy hot-swaps models (switch with /model)")
	fmt.println("      --models-dir <DIR>     Directory scanned for .gguf models to register with llama-swap")
	fmt.println("      --swap-config <PATH>   Existing llama-swap YAML config to use as-is")
	fmt.println("      --hf-search <QUERY>    Search HuggingFace for GGUF models and exit")
	fmt.println("      --hf-download <REPO>:<FILE>  Download a GGUF from HuggingFace into --models-dir and exit")
	fmt.println("      --benchmark <PATH>     Benchmark a GGUF model (prefill/gen tok/s) and exit")
	fmt.println("      --mmproj <PATH>        Vision projector GGUF (auto-detected sibling by default)")
	fmt.println("      --engram <PATH>        Standalone engram/PLE table GGUF (auto-detected by default)")
	fmt.println("      --no-mmproj            Disable vision projector auto-attach")
	fmt.println("      --api-base <URL>       Base URL for OpenAI-compatible provider (e.g. http://localhost:1234/v1)")
	fmt.println("      --api-key <KEY>        API key for cloud or OpenAI-compatible provider")
	fmt.println("  -y, --yes                  Automatically approve all tool executions without prompting")
	fmt.println("      --auto                 Run in Autonomous Mode (alias for -y, --yes)")
	fmt.println("      --resume               Resume interrupted task from durable execution journal")
	fmt.println("  -f, --file <FILE>          Load prompt from a text/markdown file")
	fmt.println("  -d, --dir <DIR>            Workspace directory")
	fmt.println("      --architect <MODEL>    Secondary deep reasoning / architect model for complex bug escalation")
	fmt.println("      --small-model <MODEL>  Cheap model for subagent exploration routing")
	fmt.println("      --autotune <PATH>      Rank llama.cpp configs for a GGUF model (fit-based) and exit")
	fmt.println("      --autotune-bench       With --autotune: actually benchmark top configs and persist the winner")
	fmt.println("      --no-auto-verify       Disable automatic test/build verification after edits")
	fmt.println("      --allow-test-edits     Allow modifying or deleting test assertions")
	fmt.println("      --mode <MODE>          Initial execution mode: worker | architect [default: worker]")
	fmt.println("      --host <URL>           Ollama API host URL [default: http://127.0.0.1:11434]")
	fmt.println("  -h, --help                 Print help")
}

Cli_Parse_Result :: struct {
	opts:  Cli_Options,
	error: string,
}

parse_cli :: proc(args: []string) -> Cli_Parse_Result {
	res := Cli_Parse_Result{}
	res.opts.host = "http://127.0.0.1:11434"
	res.opts.mode = "worker"
	res.opts.prompt = make([dynamic]string)

	i := 0
	for i < len(args) {
		arg := args[i]
		if len(arg) == 0 {
			i += 1
			continue
		}
		if arg == "--" {
			for j := i + 1; j < len(args); j += 1 {
				append(&res.opts.prompt, args[j])
			}
			break
		}
		if !strings.has_prefix(arg, "-") || arg == "-" {
			append(&res.opts.prompt, arg)
			i += 1
			continue
		}

		// Split `--flag=value` if present.
		name := arg
		inline_value := ""
		has_inline := false
		if strings.has_prefix(arg, "--") {
			if eq := strings.index_byte(arg, '='); eq >= 0 {
				name = arg[:eq]
				inline_value = arg[eq + 1:]
				has_inline = true
			}
		}

		take_value :: proc(args: []string, i: ^int, inline: string, has_inline: bool, flag: string) -> (string, string) {
			if has_inline {
				return inline, ""
			}
			if i^ + 1 >= len(args) {
				return "", fmt.aprintf("error: a value is required for '%s' but none was supplied", flag)
			}
			i^ += 1
			return args[i^], ""
		}

		switch name {
		case "-h", "--help":
			res.opts.help = true
		case "-V", "--version":
			res.opts.version = true
		case "-y", "--yes":
			res.opts.yes = true
		case "--auto":
			res.opts.auto = true
		case "--resume":
			res.opts.resume = true
		case "--no-auto-start":
			res.opts.no_auto_start = true
		case "--swap":
			res.opts.swap = true
		case "--allow-test-edits":
			res.opts.allow_test_edits = true
		case "-p", "--provider":
			v, err := take_value(args, &i, inline_value, has_inline, name)
			if len(err) > 0 { res.error = err; return res }
			res.opts.provider = v
		case "-m", "--model":
			v, err := take_value(args, &i, inline_value, has_inline, name)
			if len(err) > 0 { res.error = err; return res }
			res.opts.model = v
		case "-c", "--ctx":
			v, err := take_value(args, &i, inline_value, has_inline, name)
			if len(err) > 0 { res.error = err; return res }
			res.opts.ctx = v
		case "--profile":
			v, err := take_value(args, &i, inline_value, has_inline, name)
			if len(err) > 0 { res.error = err; return res }
			res.opts.profile = v
		case "--model-path":
			v, err := take_value(args, &i, inline_value, has_inline, name)
			if len(err) > 0 { res.error = err; return res }
			res.opts.model_path = v
		case "--llama-server":
			v, err := take_value(args, &i, inline_value, has_inline, name)
			if len(err) > 0 { res.error = err; return res }
			res.opts.llama_server = v
		case "--port":
			v, err := take_value(args, &i, inline_value, has_inline, name)
			if len(err) > 0 { res.error = err; return res }
			res.opts.port = v
		case "--models-dir":
			v, err := take_value(args, &i, inline_value, has_inline, name)
			if len(err) > 0 { res.error = err; return res }
			res.opts.models_dir = v
		case "--swap-config":
			v, err := take_value(args, &i, inline_value, has_inline, name)
			if len(err) > 0 { res.error = err; return res }
			res.opts.swap_config = v
		case "--hf-search":
			v, err := take_value(args, &i, inline_value, has_inline, name)
			if len(err) > 0 { res.error = err; return res }
			res.opts.hf_search = v
		case "--hf-download":
			v, err := take_value(args, &i, inline_value, has_inline, name)
			if len(err) > 0 { res.error = err; return res }
			res.opts.hf_download = v
		case "--benchmark":
			v, err := take_value(args, &i, inline_value, has_inline, name)
			if len(err) > 0 { res.error = err; return res }
			res.opts.benchmark = v
		case "--mmproj":
			v, err := take_value(args, &i, inline_value, has_inline, name)
			if len(err) > 0 { res.error = err; return res }
			res.opts.mmproj = v
		case "--engram":
			v, err := take_value(args, &i, inline_value, has_inline, name)
			if len(err) > 0 { res.error = err; return res }
			res.opts.engram = v
		case "--no-mmproj":
			res.opts.no_mmproj = true
		case "--api-base":
			v, err := take_value(args, &i, inline_value, has_inline, name)
			if len(err) > 0 { res.error = err; return res }
			res.opts.api_base = v
		case "--api-key":
			v, err := take_value(args, &i, inline_value, has_inline, name)
			if len(err) > 0 { res.error = err; return res }
			res.opts.api_key = v
		case "-f", "--file":
			v, err := take_value(args, &i, inline_value, has_inline, name)
			if len(err) > 0 { res.error = err; return res }
			res.opts.file = v
		case "-d", "--dir":
			v, err := take_value(args, &i, inline_value, has_inline, name)
			if len(err) > 0 { res.error = err; return res }
			res.opts.dir = v
		case "--architect":
			v, err := take_value(args, &i, inline_value, has_inline, name)
			if len(err) > 0 { res.error = err; return res }
			res.opts.architect = v
		case "--small-model":
			v, err := take_value(args, &i, inline_value, has_inline, name)
			if len(err) > 0 { res.error = err; return res }
			res.opts.small_model = v
		case "--autotune":
			v, err := take_value(args, &i, inline_value, has_inline, name)
			if len(err) > 0 { res.error = err; return res }
			res.opts.autotune = v
		case "--autotune-bench":
			res.opts.autotune_bench = true
		case "--no-auto-verify":
			res.opts.no_auto_verify = true
		case "--mode":
			v, err := take_value(args, &i, inline_value, has_inline, name)
			if len(err) > 0 { res.error = err; return res }
			res.opts.mode = v
		case "--host":
			v, err := take_value(args, &i, inline_value, has_inline, name)
			if len(err) > 0 { res.error = err; return res }
			res.opts.host = v
		case:
			res.error = fmt.aprintf("error: unexpected argument '%s' found", arg)
			return res
		}
		i += 1
	}
	return res
}

// ---------- Helpers ----------

g_dl_pct: int

hf_progress_cli :: proc(ctx: rawptr, done: i64, total: i64) {
	_ = ctx
	pct := total > 0 ? int(done * 100 / total) : 0
	if pct != g_dl_pct {
		g_dl_pct = pct
		if total > 0 {
			fmt.printfln("\rDownloading %s / %s (%d%%)", yggdrasil.fmt_bytes(done), yggdrasil.fmt_bytes(total), pct)
		} else {
			fmt.printfln("\rDownloading %s", yggdrasil.fmt_bytes(done))
		}
	}
}

run_hf_download_mode :: proc(opts: Cli_Options) {
	spec := opts.hf_download
	colon := strings.last_index_byte(spec, ':')
	if colon <= 0 || colon == len(spec) - 1 {
		fmt.eprintln("Error: --hf-download expects <org/repo>:<file.gguf>")
		os.exit(1)
	}
	repo := spec[:colon]
	file := spec[colon + 1:]
	files, ferr := yggdrasil.hf_list_files(repo)
	if len(ferr) > 0 {
		fmt.eprintfln("Error: %s", ferr)
		os.exit(1)
	}
	entry: yggdrasil.Hf_File
	found := false
	for f in files {
		if f.name == file {
			entry = f
			found = true
			break
		}
	}
	if !found {
		fmt.eprintfln("Error: file '%s' not found in %s. Available GGUF files:", file, repo)
		for f in files {
			fmt.printfln("  %s (%s)", f.name, yggdrasil.fmt_bytes(f.size))
		}
		os.exit(1)
	}
	dest_dir := len(opts.models_dir) > 0 ? opts.models_dir : yggdrasil.hf_default_models_dir()
	// Split GGUFs: selecting any part downloads the whole shard set.
	parts := make([dynamic]yggdrasil.Hf_File)
	append(&parts, entry)
	if sp := yggdrasil.gguf_parse_split_name(file); sp.ok {
		clear(&parts)
		for f in files {
			fp := yggdrasil.gguf_parse_split_name(f.name)
			if fp.ok && fp.count == sp.count && strings.equal_fold(fp.prefix, sp.prefix) {
				append(&parts, f)
			}
		}
		// sort parts by shard index (insertion sort)
		for i in 1..<len(parts) {
			for j := i; j > 0; j -= 1 {
				ia := yggdrasil.gguf_parse_split_name(parts[j - 1].name).index
				ib := yggdrasil.gguf_parse_split_name(parts[j].name).index
				if ib < ia {
					parts[j], parts[j - 1] = parts[j - 1], parts[j]
				} else {
					break
				}
			}
		}
		fmt.printfln("Split GGUF: downloading all %d parts", len(parts))
	}
	path := ""
	total_size: i64 = 0
	for part in parts {
		total_size += part.size
	}
	for pi in 0..<len(parts) {
		part := parts[pi]
		fmt.printfln("Downloading %s from %s (%s) -> %s", part.name, repo, yggdrasil.fmt_bytes(part.size), dest_dir)
		g_dl_pct = -1
		p, derr := yggdrasil.hf_download(repo, part.name, dest_dir, part.sha256, part.size, hf_progress_cli, nil, nil)
		fmt.println()
		if len(derr) > 0 {
			fmt.eprintfln("Error: %s", derr)
			os.exit(1)
		}
		if pi == 0 {
			path = p
		}
	}
	// load via shard 1 regardless of which part was requested first in sorted order
	if sp2 := yggdrasil.gguf_parse_split_name(file); sp2.ok {
		path = yggdrasil.gguf_first_shard_path(path)
	}
	fmt.printfln("Downloaded: %s (%s total)", path, yggdrasil.fmt_bytes(total_size))
	// hardware fit assessment (weights = all parts; gguf metadata lives in shard 1)
	hw := yggdrasil.detect_hardware()
	gg, _ := yggdrasil.gguf_info_for_file(path)
	fit := yggdrasil.assess_fit(hw, total_size, gg, 0)
	if mmp, mok := yggdrasil.find_mmproj_for_model(path); mok {
		fmt.printfln("Vision projector found alongside: %s (auto-attached on load)", mmp)
	}
	if eng, esz, eok := yggdrasil.find_engram_for_model(path); eok {
		fmt.printfln("Engram (PLE) table found alongside: %s (%s, SSD-resident via --ple)", eng, yggdrasil.fmt_bytes(esz))
	}
	fmt.printfln("Hardware: %s · %s · RAM %s (free %s) · GPU %s (%s VRAM)", hw.cpu_name, fmt.aprintf("%d cores", hw.cpu_cores), yggdrasil.fmt_bytes(hw.total_ram), yggdrasil.fmt_bytes(hw.free_ram), hw.gpu_name, yggdrasil.fmt_bytes(hw.vram_total))
	fmt.printfln("Fit: %s — %s", fit.label, fit.notes)
	fmt.printfln("Suggested: ctx=%d kv=%s ngl=%d threads=%d", fit.ctx, fit.kv_type, fit.gpu_layers, fit.threads)
	fmt.printfln("Run it with: -p llamacpp --model-path \"%s\"  (or --swap --models-dir \"%s\")", path, dest_dir)
}

run_benchmark_mode :: proc(opts: Cli_Options) {
	cfg := yggdrasil.llama_config_defaults()
	cfg.model_path = opts.benchmark
	cfg.port = 18099
	cfg.ctx_size = 8192
	if len(opts.ctx) > 0 {
		if v, ok := parse_context_option(opts.ctx); ok {
			cfg.ctx_size = v
		}
	}
	hw := yggdrasil.detect_hardware()
	gg, fsize := yggdrasil.gguf_info_for_file(opts.benchmark)
	fit := yggdrasil.assess_fit(hw, fsize, gg, cfg.ctx_size)
	fmt.printfln("Model: %s (%s)", opts.benchmark, yggdrasil.fmt_bytes(fsize))
	fmt.printfln("Hardware: %s · %d cores · RAM %s · GPU %s (%s)", hw.cpu_name, hw.cpu_cores, yggdrasil.fmt_bytes(hw.total_ram), hw.gpu_name, yggdrasil.fmt_bytes(hw.vram_total))
	fmt.printfln("Fit: %s — %s", fit.label, fit.notes)
	fmt.println("Benchmarking (load + 48-sentence prompt, 128 generated tokens)...")
	res := yggdrasil.llama_bench_model(cfg)
	if len(res.error) > 0 {
		fmt.eprintfln("Error: %s", res.error)
		os.exit(1)
	}
	fmt.printfln("Load time:   %.1f s", f64(res.load_ms) / 1000.0)
	fmt.printfln("Prefill:     %.1f tok/s (%d tokens in %.0f ms)", res.prefill_tps, res.prompt_tokens, res.prompt_ms)
	fmt.printfln("Generation:  %.1f tok/s (%d tokens in %.0f ms)", res.gen_tps, res.predicted_tokens, res.predicted_ms)
}

run_autotune_mode :: proc(opts: Cli_Options) {
	hw := yggdrasil.detect_hardware()
	engine := yggdrasil.select_inference_engine()
	fmt.printfln("Model: %s", opts.autotune)
	fmt.printfln("Engine: %s — %s", engine.name, engine.detail)
	if prev := yggdrasil.autotune_load_best(opts.autotune, hw); len(prev) > 0 {
		fmt.printfln("Previously tuned best: %s", prev)
	}
	if !opts.autotune_bench {
		fmt.println("Ranked configs (fit estimates; add --autotune-bench to measure):")
		for c, i in yggdrasil.autotune_candidates(opts.autotune, hw) {
			fmt.printfln("  %d. %s", i + 1, yggdrasil.autotune_describe(c))
		}
		return
	}
	fmt.println("Benchmarking top configs (each spawns/stops its own llama-server on :18099)...")
	results := yggdrasil.autotune_bench(opts.autotune, opts.llama_server, hw, 3)
	for r in results {
		if len(r.error) > 0 {
			fmt.printfln("  FAIL %s — %s", yggdrasil.autotune_describe(r.config), r.error)
		} else {
			fmt.printfln("  %s | gen %.1f tok/s · prefill %.1f tok/s · load %.1fs", yggdrasil.autotune_describe(r.config), r.gen_tps, r.prefill_tps, f64(r.load_ms) / 1000.0)
		}
	}
	if len(results) > 0 && len(results[0].error) == 0 {
		if werr := yggdrasil.autotune_save_best(opts.autotune, hw, results[0]); len(werr) > 0 {
			fmt.eprintfln("Warning: %s", werr)
		} else {
			fmt.printfln("Best saved: %s", yggdrasil.autotune_describe(results[0].config))
		}
	}
}

parse_plain_int :: proc(s: string) -> int {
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

// Shared buffered stdin state so piped input containing multiple lines is not
// lost between successive prompts.
@(private = "file")
g_stdin_buf: [dynamic]u8
@(private = "file")
g_stdin_pos: int
@(private = "file")
g_stdin_eof: bool

read_line :: proc() -> (string, bool) {
	line := strings.builder_make()
	got_any := false
	for {
		if g_stdin_pos >= len(g_stdin_buf) {
			if g_stdin_eof {
				break
			}
			chunk: [4096]u8
			n, _ := os.read(os.stdin, chunk[:])
			if n <= 0 {
				g_stdin_eof = true
				break
			}
			clear(&g_stdin_buf)
			g_stdin_pos = 0
			append(&g_stdin_buf, ..chunk[:n])
		}
		got_any = true
		for g_stdin_pos < len(g_stdin_buf) {
			c := g_stdin_buf[g_stdin_pos]
			g_stdin_pos += 1
			if c == '\n' {
				return strings.to_string(line), true
			}
			if c != '\r' {
				strings.write_byte(&line, c)
			}
		}
	}
	if got_any {
		return strings.to_string(line), true
	}
	return "", false
}

first_n_lines :: proc(s: string, n: int, max_len: int) -> string {
	b := strings.builder_make()
	lines := 0
	start := 0
	for i := 0; i <= len(s) && lines < n; i += 1 {
		if i == len(s) || s[i] == '\n' {
			line := strings.trim_right(s[start:i], "\r")
			if lines > 0 {
				strings.write_string(&b, "\n")
			}
			strings.write_string(&b, line)
			lines += 1
			start = i + 1
		}
	}
	out := strings.to_string(b)
	if len(out) > max_len {
		return strings.concatenate({out[:max_len], "..."})
	}
	return out
}

// ---------- Callbacks ----------

app_question_cb :: proc(raw: rawptr, prompt: string) -> (string, bool) {
	_ = raw
	fmt.println()
	fmt.println(prompt)
	line, ok := read_line()
	if !ok {
		return "", false
	}
	return strings.trim_space(line), true
}

app_confirm_cb :: proc(raw: rawptr, prompt: string) -> bool {
	app := cast(^App)raw
	fmt.print(prompt)
	line, ok := read_line()
	if !ok {
		fmt.println()
		return false
	}
	answer := strings.to_lower(strings.trim_space(line), context.temp_allocator)
	return answer == "y" || answer == "yes"
}

app_file_change_cb :: proc(raw: rawptr, path, before, after: string) {
	app := cast(^App)raw
	yggdrasil.checkpoint_record(&app.checkpoints, path, before, after)
}

app_delegate_cb :: proc(raw: rawptr, role, prompt: string, max_steps: int) -> (string, bool) {
	app := cast(^App)raw
	child_ctx := app.tool_ctx
	child_ctx.on_file_change = nil
	child_ctx.on_file_change_ctx = nil
	child_ctx.delegate = nil
	child_ctx.delegate_ctx = nil
	child_ctx.auto_approve = true
	child_ctx.allow_network = true

	policy := yggdrasil.permission_default_policy()
	policy.auto_approve = true
	policy.allow_outside_workspace = false
	policy.allow_network = true
	// Subagents are restricted to read-only tools (verifier may run commands).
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
	reply, ok := yggdrasil.agent_loop_run(&child_loop, prompt)
	if !ok {
		return reply, false
	}
	if len(strings.trim_space(reply)) == 0 {
		return "(subagent produced no output)", true
	}
	return reply, true
}

child_event_cb :: proc(raw: rawptr, ev: yggdrasil.Agent_Event) {
	_ = raw
	switch ev.kind {
	case .tool_call:
		fmt.printfln("\n    [subagent tool] %s(%s)", ev.tool_name, ev.text)
	case .tool_result:
		if ev.is_error {
			fmt.printfln("    [subagent tool failed] %s: %s", ev.tool_name, first_n_lines(ev.output, 2, 200))
		} else {
			fmt.printfln("    [subagent tool ok] %s (%dms)", ev.tool_name, ev.duration_ms)
		}
	case .error:
		fmt.printfln("\n    [subagent error] %s", ev.text)
	case .text, .reasoning, .info, .turn_end:
		// text/reasoning/info/turn_end are suppressed for subagents.
	}
}

app_event_cb :: proc(raw: rawptr, ev: yggdrasil.Agent_Event) {
	app := cast(^App)raw
	switch ev.kind {
	case .text:
		if len(ev.text) > 0 {
			fmt.print(ev.text)
			app.mid_line = !strings.has_suffix(ev.text, "\n")
		}
	case .reasoning:
		if len(ev.text) > 0 {
			if app.mid_line {
				fmt.println()
				app.mid_line = false
			}
			fmt.printfln("[thinking] %s", ev.text)
		}
	case .tool_call:
		if app.mid_line {
			fmt.println()
			app.mid_line = false
		}
		fmt.printfln("\n[tool] %s(%s)", ev.tool_name, ev.text)
	case .tool_result:
		app.stats.tool_calls += 1
		if app.mid_line {
			fmt.println()
			app.mid_line = false
		}
		if ev.is_error {
			app.stats.failed_tool_calls += 1
			fmt.printfln("[tool failed] %s (%dms): %s", ev.tool_name, ev.duration_ms, first_n_lines(ev.output, 4, 600))
		} else {
			app.stats.successful_tool_calls += 1
			summary := first_n_lines(strings.trim_space(ev.output), 1, 160)
			fmt.printfln("[tool ok] %s (%dms) %s", ev.tool_name, ev.duration_ms, summary)
		}
	case .info:
		if app.mid_line {
			fmt.println()
			app.mid_line = false
		}
		fmt.printfln("[info] %s", ev.text)
	case .error:
		if app.mid_line {
			fmt.println()
			app.mid_line = false
		}
		fmt.printfln("[error] %s", ev.text)
	case .turn_end:
		if app.mid_line {
			fmt.println()
			app.mid_line = false
		}
	}
}

// ---------- Application setup ----------

apply_mode :: proc(app: ^App, mode: yggdrasil.Agent_Mode) {
	app.mode = mode
	app.ctx.mode = mode
	app.loop.system_prompt = yggdrasil.build_system_prompt(app.workspace, mode)
	if len(app.loop.messages) > 0 {
		app.loop.messages[0].content = app.loop.system_prompt
	}
}

rebuild_provider :: proc(app: ^App) {
	app.provider = yggdrasil.build_llm_provider(&app.ctx)
	yggdrasil.provider_set_model(&app.provider, app.model)
}

print_banner :: proc(app: ^App) {
	fmt.println("+--------------------------------------------------------------+")
	fmt.printfln("  Yggdrasil v%s", yggdrasil.YGGDRASIL_VERSION)
	fmt.printfln("  model:     %s", app.model)
	fmt.printfln("  provider:  %s", app.provider_name)
	fmt.printfln("  workspace: %s", app.workspace)
	fmt.printfln("  mode:      %s   auto-approve: %s", yggdrasil.agent_mode_as_str(app.mode), app.auto_approve ? "ON" : "OFF")
	fmt.println("  Type a prompt to start, or /help for commands.")
	fmt.println("+--------------------------------------------------------------+")
}

run_turn :: proc(app: ^App, input: string) -> bool {
	yggdrasil.checkpoint_begin(&app.checkpoints)
	app.stats.turns += 1
	if app.mid_line {
		fmt.println()
		app.mid_line = false
	}
	_, ok := yggdrasil.agent_loop_run(&app.loop, input)
	if app.mid_line {
		fmt.println()
		app.mid_line = false
	}
	return ok
}

print_outcome :: proc(outcome: Command_Outcome) {
	switch outcome.kind {
	case .handled:
		if len(outcome.message) > 0 {
			fmt.println(outcome.message)
		}
	case .exit:
		if len(outcome.message) > 0 {
			fmt.println(outcome.message)
		}
	case .error:
		fmt.printfln("Error: %s", outcome.message)
	}
}

cli_env_lookup :: proc(name: string) -> (string, bool) {
	return os.lookup_env(name, context.allocator)
}

// ---------- Entry point ----------

main :: proc() {
	mtrack: yggdrasil.Mem_Track
	tracking_on := yggdrasil.memtrack_init(&mtrack)
	defer yggdrasil.memtrack_report(&mtrack, "cli") // no-op when disabled; must be proc-level (defer is block-scoped)
	// Top-level assignment (not in a block) so it sticks for the whole proc.
	context.allocator = tracking_on ? yggdrasil.memtrack_allocator(&mtrack) : context.allocator
	parsed := parse_cli(os.args[1:])
	opts := parsed.opts
	if len(parsed.error) > 0 {
		fmt.eprintln(parsed.error)
		fmt.eprintln()
		print_usage()
		os.exit(2)
	}
	if opts.help {
		print_usage()
		return
	}
	if opts.version {
		fmt.println(yggdrasil.YGGDRASIL_VERSION)
		return
	}

	// Standalone HuggingFace / benchmark modes (exit before session setup).
	if len(opts.hf_search) > 0 {
		repos, herr := yggdrasil.hf_search(opts.hf_search, 20)
		if len(herr) > 0 {
			fmt.eprintfln("Error: %s", herr)
			os.exit(1)
		}
		if len(repos) == 0 {
			fmt.println("No GGUF models found for that search.")
			return
		}
		for r in repos {
			fmt.printfln("%s  downloads=%d likes=%d %s", r.id, r.downloads, r.likes, r.pipeline_tag)
		}
		fmt.println()
		fmt.println("Download one with: --hf-download <repo>:<file.gguf>  (list files first via the UI Models picker or huggingface.co/<repo>/tree/main)")
		return
	}
	if len(opts.hf_download) > 0 {
		run_hf_download_mode(opts)
		return
	}
	if len(opts.benchmark) > 0 {
		run_benchmark_mode(opts)
		return
	}
	if len(opts.autotune) > 0 {
		run_autotune_mode(opts)
		return
	}

	app := new(App)
	app.opts = opts
	app.started_ms = yggdrasil.now_ms()

	// Resolve workspace directory.
	cwd, cwd_err := os.get_working_directory(context.allocator)
	if cwd_err != nil {
		cwd = "."
	}
	_ = yggdrasil.load_environment_variables(cwd)

	workspace := cwd
	if len(opts.dir) > 0 {
		cand := opts.dir
		if !filepath.is_abs(cand) {
			joined, jerr := filepath.join([]string{cwd, cand})
			if jerr != nil {
				fmt.eprintfln("Error: invalid --dir path: %s", opts.dir)
				os.exit(1)
			}
			cand = joined
		}
		abs, aerr := filepath.abs(cand)
		if aerr != nil {
			abs = cand
		}
		workspace, _ = filepath.clean(abs)
	} else {
		abs, aerr := filepath.abs(cwd)
		if aerr == nil {
			cwd = abs
		}
		workspace, _ = filepath.clean(cwd)
	}
	if !os.is_dir(workspace) {
		fmt.eprintfln("Error: workspace directory does not exist: %s", workspace)
		os.exit(1)
	}
	app.workspace = workspace

	// Mode.
	mode, mode_ok := yggdrasil.parse_agent_mode(opts.mode)
	if !mode_ok {
		fmt.eprintfln("Error: invalid --mode \"%s\". Choose worker or architect.", opts.mode)
		os.exit(1)
	}
	app.mode = mode

	// Context window override.
	num_ctx: Maybe(u32) = nil
	if len(opts.ctx) > 0 {
		v, ok := parse_context_option(opts.ctx)
		if !ok || v < 1_024 {
			fmt.eprintfln("Error: invalid context size \"%s\". Choose 8k, 16k, 32k, 64k, 128k, or 262k.", opts.ctx)
			os.exit(1)
		}
		num_ctx = v
	}

	// Provider resolution.
	explicit_provider: Maybe(yggdrasil.Provider_Type) = nil
	if len(opts.provider) > 0 {
		pt, ok := yggdrasil.parse_provider_type(opts.provider)
		if !ok {
			fmt.eprintfln("Error: unknown provider \"%s\". Supported: %s", opts.provider, PROVIDERS_USAGE)
			os.exit(1)
		}
		explicit_provider = pt
	}
	if _, has := explicit_provider.?; !has {
		if env_p, ok_e := os.lookup_env("YGGDRASIL_PROVIDER", context.allocator); ok_e && len(strings.trim_space(env_p)) > 0 {
			if pt, ok_pt := yggdrasil.parse_provider_type(env_p); ok_pt {
				explicit_provider = pt
			}
		}
	}
	api_key: Maybe(string) = nil
	if len(opts.api_key) > 0 {
		api_key = opts.api_key
	}
	api_base: Maybe(string) = nil
	if len(opts.api_base) > 0 {
		api_base = opts.api_base
	}
	provider_type := yggdrasil.resolve_provider_with_env(explicit_provider, opts.model, api_key, api_base, cli_env_lookup)
	provider_name := yggdrasil.provider_type_as_str(provider_type)
	app.provider_type = provider_type
	app.provider_name = provider_name

	// Persist explicit API keys for cloud providers to the global env file.
	if len(opts.api_key) > 0 && yggdrasil.provider_type_is_cloud(provider_type) {
		env_name := yggdrasil.get_env_key_name_for_provider(provider_name)
		_, _ = yggdrasil.save_api_key_to_global_env(env_name, opts.api_key)
	}

	// Resolve API key: explicit flag first, then environment / saved .env.
	resolved_key: Maybe(string) = nil
	if key, ok := yggdrasil.get_api_key_for_provider(provider_name, api_key); ok && len(key) > 0 {
		resolved_key = key
	}

	model := opts.model
	if len(strings.trim_space(model)) == 0 {
		model = yggdrasil.get_default_model_for_provider(provider_type)
	}

	// Managed llama.cpp server. --model-path implies the llamacpp provider
	// when no provider was explicitly chosen. The bundled server
	// (llama/llama-server.exe next to this exe) is auto-started unless
	// --no-auto-start; a healthy external server on the port is reused and
	// never stopped by us.
	if len(opts.model_path) > 0 {
		if _, has_explicit := explicit_provider.?; !has_explicit && provider_type != .llamacpp {
			provider_type = .llamacpp
			provider_name = yggdrasil.provider_type_as_str(provider_type)
			app.provider_type = provider_type
			app.provider_name = provider_name
			if len(strings.trim_space(opts.model)) == 0 {
				model = yggdrasil.get_default_model_for_provider(provider_type)
			}
		}
	}
	if provider_type == .llamacpp && opts.swap {
		// llama-swap mode: one managed proxy hot-swaps llama-server backends
		// per requested model; switch models with /model at no restart cost.
		scfg := yggdrasil.llama_swap_defaults()
		scfg.server_path = opts.llama_server
		scfg.config_path = opts.swap_config
		scfg.no_auto_start = opts.no_auto_start
		if len(opts.port) > 0 {
			scfg.port = parse_plain_int(opts.port)
		}
		swap_models := make([dynamic]yggdrasil.Swap_Model)
		ctx_for_models: u32 = 0
		if nctx, has_ctx := num_ctx.?; has_ctx {
			ctx_for_models = nctx
		}
		if len(opts.models_dir) > 0 {
			for m in yggdrasil.llama_swap_scan_models(opts.models_dir) {
				mm := m
				mm.ctx_size = ctx_for_models
				append(&swap_models, mm)
			}
		}
		if len(opts.model_path) > 0 {
			mname := len(opts.model) > 0 ? opts.model : yggdrasil.llama_alias_for_model(opts.model_path)
			dup := false
			for m in swap_models {
				if m.name == mname {
					dup = true
				}
			}
			if !dup {
				append(&swap_models, yggdrasil.Swap_Model{name = mname, model_path = opts.model_path, ctx_size = ctx_for_models, gpu_layers = -1, mmproj = opts.mmproj, engram_path = opts.engram})
			}
		}
		scfg.models = swap_models[:]
		if len(opts.model) > 0 {
			scfg.default_name = opts.model
		}
		rt, lerr := yggdrasil.llama_swap_ensure(scfg)
		if len(lerr) > 0 {
			fmt.eprintfln("Error: %s", lerr)
			os.exit(1)
		}
		app.llama_rt = rt
		app.swap_mode = true
		api_base = rt.api_base
		model = len(opts.model) > 0 ? opts.model : rt.alias
		names := yggdrasil.llama_swap_model_names(rt.api_base)
		fmt.printfln("[info] llama-swap %s on %s (models: %s, log: %s)", rt.owned ? "started" : "reused (external, will not be stopped)", rt.api_base, len(names) > 0 ? strings.join(names, ", ") : rt.alias, rt.log_path)
		fmt.println("[info] switch models any time with /model <name> — only one llama-server backend runs at a time.")
	} else if provider_type == .llamacpp && !opts.no_auto_start {
		lcfg := yggdrasil.llama_config_defaults()
		lcfg.server_path = opts.llama_server
	lcfg.mmproj_path = opts.mmproj
	lcfg.engram_path = opts.engram
	lcfg.no_mmproj = opts.no_mmproj
		lcfg.model_path = opts.model_path
		if len(opts.model) > 0 {
			 lcfg.alias = opts.model
		}
		if len(opts.port) > 0 {
			lcfg.port = parse_plain_int(opts.port)
		}
		if nctx, has_ctx := num_ctx.?; has_ctx && nctx > 0 {
			lcfg.ctx_size = nctx
		}
		rt, lerr := yggdrasil.llama_runtime_ensure(lcfg)
		if len(lerr) > 0 {
			fmt.eprintfln("Error: %s", lerr)
			os.exit(1)
		}
		app.llama_rt = rt
		api_base = rt.api_base
		model = rt.alias
		if _, has_ctx := num_ctx.?; !has_ctx {
			num_ctx = lcfg.ctx_size
		}
		fmt.printfln("[info] llama-server %s on %s (model: %s, log: %s)", rt.owned ? "started" : "reused (external, will not be stopped)", rt.api_base, rt.alias, rt.log_path)
	}
	defer yggdrasil.llama_runtime_stop(app.llama_rt)

	ctx := yggdrasil.agent_context_default()
	ctx.cwd = workspace
	ctx.model = model
	ctx.ollama_host = opts.host
	ctx.provider = provider_type
	ctx.api_base = api_base
	ctx.api_key = resolved_key
	ctx.num_ctx = num_ctx
	ctx.mode = mode
	app.auto_approve = opts.yes || opts.auto
	ctx.auto_approve = app.auto_approve
	ctx.allow_test_edits = opts.allow_test_edits
	if len(opts.architect) > 0 {
		ctx.architect_model = opts.architect
	}
	if len(opts.small_model) > 0 {
		ctx.small_model = opts.small_model
	}
	app.ctx = ctx
	app.model = model

	// Determine prompt & interactivity.
	prompt_text := strings.trim_space(strings.join(opts.prompt[:], " "))
	if len(opts.file) > 0 {
		file_prompt, ok := yggdrasil.read_file_string(opts.file)
		if !ok {
			fmt.eprintfln("Error: cannot read prompt file: %s", opts.file)
			os.exit(1)
		}
		file_prompt = strings.trim_space(file_prompt)
		if len(prompt_text) > 0 {
			prompt_text = strings.concatenate({prompt_text, "\n", file_prompt})
		} else {
			prompt_text = file_prompt
		}
	}
	app.interactive = len(prompt_text) == 0
	ctx.interactive = app.interactive
	app.ctx = ctx

	// Build provider.
	rebuild_provider(app)

	// MCP servers (OpenCode-compatible config; project configs need trust).
	trust_mcp := false
	if v, ok_env := os.lookup_env("YGGDRASIL_TRUST_PROJECT_MCP", context.allocator); ok_env {
		lv := strings.to_lower(strings.trim_space(v), context.temp_allocator)
		trust_mcp = lv == "1" || lv == "true" || lv == "yes"
	}
	app.mcp = yggdrasil.mcp_manager_load(workspace, trust_mcp)
	defer yggdrasil.mcp_manager_stop(app.mcp)
	for merr in app.mcp.errors {
		fmt.printfln("[mcp] failed: %s", merr)
	}
	if app.mcp.tool_count > 0 {
		fmt.printfln("[info] MCP: %d tools from %d server(s) (see /mcp)", app.mcp.tool_count, len(app.mcp.clients))
	}

	// Permission engine and tool context.
	policy := yggdrasil.permission_default_policy()
	policy.auto_approve = app.auto_approve
	policy.allow_network = false
	app.perm_engine = yggdrasil.permission_engine_new(policy)

	app.tool_ctx = yggdrasil.Tool_Context{
		workspace               = workspace,
		allow_outside_workspace = false,
		allow_network           = false,
		auto_approve            = app.auto_approve,
		confirm                 = app_confirm_cb,
		confirm_ctx             = app,
		on_file_change          = app_file_change_cb,
		on_file_change_ctx      = app,
		delegate                = app_delegate_cb,
		delegate_ctx            = app,
		question                = app_question_cb,
		question_ctx            = app,
		mcp                     = app.mcp,
		command_timeout_ms      = 120_000,
		architect_model         = opts.architect,
		small_model             = opts.small_model,
		auto_verify             = !opts.no_auto_verify,
	}
	yggdrasil.checkpoint_manager_init(&app.checkpoints, 32)

	// Agent loop.
	system_prompt := yggdrasil.build_system_prompt(workspace, mode)
	yggdrasil.agent_loop_init(&app.loop, &app.provider, &app.tool_ctx, app.perm_engine, system_prompt)
	app.loop.max_steps = 24
	app.loop.sink = yggdrasil.Agent_Event_Sink{emit = app_event_cb, ctx = app}
	if t, ok := ctx.max_output_tokens.?; ok && t > 0 {
		app.loop.max_output_tokens = t
	}

	app.profile = "balanced"
	if len(opts.profile) > 0 {
		app.profile = strings.to_lower(strings.trim_space(opts.profile), context.temp_allocator)
	}

	if opts.resume {
		fmt.println("[info] --resume: durable execution journal is not included in this build; starting a fresh session.")
	}
	if provider_type != .llamacpp && (len(opts.model_path) > 0 || len(opts.llama_server) > 0 || len(opts.port) > 0 || opts.no_auto_start) {
		fmt.printfln("[info] --model-path/--llama-server/--port apply to the llamacpp provider; ignored for %s.", provider_name)
	}

	// Non-interactive single prompt mode.
	if !app.interactive {
		ok := run_turn(app, prompt_text)
		if !ok {
			os.exit(1)
		}
		return
	}

	// Interactive REPL.
	print_banner(app)
	for {
		fmt.print("\nyggdrasil> ")
		line, ok := read_line()
		if !ok {
			fmt.println()
			break
		}
		input := strings.trim_space(line)
		if len(input) == 0 {
			continue
		}
		if strings.has_prefix(input, "/") {
			cmd := parse_slash_command(input)
			outcome := execute_slash_command(app, cmd)
			print_outcome(outcome)
			if app.should_exit {
				break
			}
			continue
		}
		_ = run_turn(app, input)
	}
}
