package main

// Slash command parsing and execution for the 18 canonical REPL commands.
// Port of `crates/yggdrasil-cli/src/commands.rs` and the command execution portion
// of `main.rs`.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

import yggdrasil "../yggdrasil"

Context_Option_Result :: struct {
	value: u32,
	ok:    bool,
}

// Parses context size flags/arguments such as `8k`, `16k`, `32k`, `64k`, `128k`,
// `192k`, `256k`, `262k`, or raw integers.
parse_context_option :: proc(raw: string) -> (u32, bool) {
	lower := strings.to_lower(strings.trim_space(raw), context.temp_allocator)
	if len(lower) == 0 {
		return 0, false
	}
	switch lower {
	case "8k":            return 8_192, true
	case "16k":           return 16_384, true
	case "32k":           return 32_768, true
	case "64k":           return 65_536, true
	case "128k":          return 131_072, true
	case "192k":          return 196_608, true
	case "256k", "262k":  return 262_144, true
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
		d := u32(c - '0')
		if value > (max(u32) - d) / 10 {
			return 0, false
		}
		value = value * 10 + d
	}
	if mult != 1 && value > max(u32) / mult {
		return 0, false
	}
	return value * mult, true
}

Slash_Kind :: enum {
	not_a_command,
	invalid,
	key,
	provider,
	model,
	auto,
	verify,
	undo,
	diff,
	commit,
	stats,
	ctx_window,
	profile,
	hardware,
	mcp,
	tools,
	memory,
	clear,
	journal,
	diagnostics,
	repomap,
	engine,
	autotune,
	help,
	exit,
}

Slash_Command :: struct {
	kind:    Slash_Kind,
	arg:     string,
	has_arg: bool,
	error:   string,
}

Slash_Spec :: struct {
	name:        string,
	aliases:     []string,
	usage:       string,
	description: string,
}

SLASH_COMMANDS := []Slash_Spec{
	{"/key",      []string{"/apikey", "/auth"}, "/key [key]",          "Configure API key with auto-detection & model discovery"},
	{"/provider", nil,                          "/provider [name]",    "Switch active provider (gemini, anthropic, openai, llamacpp, ollama)"},
	{"/model",    nil,                          "/model [name]",       "Switch active LLM on the fly"},
	{"/auto",     []string{"/yes"},             "/auto [on|off]",      "Toggle autonomous zero-confirmation mode"},
	{"/verify",   nil,                          "/verify [cmd]",       "Run linter & automated test suite"},
	{"/undo",     nil,                          "/undo",               "Rollback workspace to checkpoint before last turn"},
	{"/diff",     nil,                          "/diff [file]",        "Inspect colored diff and pending modifications"},
	{"/commit",   nil,                          "/commit [msg]",       "Stage and commit workspace changes with git"},
	{"/stats",    nil,                          "/stats",              "Display session token count and generation speed"},
	{"/context",  []string{"/ctx"},             "/context [sz]",       "Switch context window (16k, 32k, 64k, 128k, 262k)"},
	{"/profile",  nil,                          "/profile [p]",        "Switch inference profile (ultra-context, performance, large-context, balanced)"},
	{"/hardware", nil,                          "/hardware",           "Inspect GPU, VRAM, and offload telemetry"},
	{"/mcp",      nil,                          "/mcp",                "List connected MCP servers and external tools"},
	{"/tools",    nil,                          "/tools",              "List registered agent tools"},
	{"/memory",   nil,                          "/memory",             "View persisted project session memory"},
	{"/clear",    nil,                          "/clear",              "Reset conversation memory"},
	{"/journal",  nil,                          "/journal",            "Replay the append-only run journal (hash-chained audit log)"},
	{"/diagnostics", nil,                       "/diagnostics",        "Write a redacted diagnostics bundle (JSON+MD) and report paths"},
	{"/repomap",  nil,                          "/repomap [focus]",    "Show the workspace symbol map (RepoMap)"},
	{"/engine",   nil,                          "/engine",             "Assess available local inference engines"},
	{"/autotune", nil,                          "/autotune <model.gguf>", "Rank llama.cpp configs for a GGUF model (fit-based estimates)"},
	{"/help",     nil,                          "/help",               "Show available slash commands"},
	{"/exit",     []string{"/quit"},             "/exit",               "Exit yggdrasil"},
}

format_help :: proc() -> string {
	b := strings.builder_make()
	strings.write_string(&b, "Available slash commands:\n")
	for spec in SLASH_COMMANDS {
		usage := spec.usage
		pad := 22 - len(usage)
		if pad < 1 {
			pad = 1
		}
		fmt.sbprintf(&b, "  %s%*s%s", usage, pad, "", spec.description)
		if len(spec.aliases) > 0 {
			alias_b := strings.builder_make()
			for a, i in spec.aliases {
				if i > 0 {
					strings.write_string(&alias_b, ", ")
				}
				strings.write_string(&alias_b, a)
			}
			fmt.sbprintf(&b, " (alias: %s)", strings.to_string(alias_b))
		}
		strings.write_string(&b, "\n")
	}
	return strings.to_string(b)
}

// Parses a user input line into one of the 18 canonical slash commands.
parse_slash_command :: proc(input: string) -> Slash_Command {
	trimmed := strings.trim_space(input)
	if !strings.has_prefix(trimmed, "/") {
		return Slash_Command{kind = .not_a_command}
	}
	// Split into command word and the remaining argument text.
	rest := ""
	cmd_end := len(trimmed)
	for i := 0; i < len(trimmed); i += 1 {
		if trimmed[i] == ' ' || trimmed[i] == '\t' {
			cmd_end = i
			rest = strings.trim_space(trimmed[i:])
			break
		}
	}
	cmd := strings.to_lower(trimmed[:cmd_end], context.temp_allocator)
	has_arg := len(rest) > 0
	result := Slash_Command{arg = rest, has_arg = has_arg}

	switch cmd {
	case "/key", "/apikey", "/auth":
		result.kind = .key
	case "/provider":
		result.kind = .provider
	case "/model":
		result.kind = .model
	case "/auto", "/yes":
		result.kind = .auto
		if has_arg {
			lower := strings.to_lower(rest, context.temp_allocator)
			switch lower {
			case "on", "true", "1", "yes":
				result.arg = "on"
			case "off", "false", "0", "no":
				result.arg = "off"
			case:
				return Slash_Command{
					kind  = .invalid,
					error = fmt.aprintf("invalid /auto value \"%s\". Use on, off, true, false, yes, or no.", rest),
				}
			}
		}
	case "/verify":
		result.kind = .verify
	case "/undo":
		result.kind = .undo
	case "/diff":
		result.kind = .diff
	case "/commit":
		result.kind = .commit
	case "/stats":
		result.kind = .stats
	case "/context", "/ctx":
		result.kind = .ctx_window
		if has_arg {
			v, ok := parse_context_option(rest)
			if !ok || v < 1_024 {
				return Slash_Command{
					kind  = .invalid,
					error = fmt.aprintf("invalid context size \"%s\". Choose 8k, 16k, 32k, 64k, 128k, or 262k.", rest),
				}
			}
		}
	case "/profile":
		result.kind = .profile
	case "/hardware":
		result.kind = .hardware
	case "/mcp":
		result.kind = .mcp
	case "/tools":
		result.kind = .tools
	case "/memory":
		result.kind = .memory
	case "/clear":
		result.kind = .clear
	case "/journal":
		result.kind = .journal
	case "/diagnostics":
		result.kind = .diagnostics
	case "/repomap":
		result.kind = .repomap
	case "/engine":
		result.kind = .engine
	case "/autotune":
		result.kind = .autotune
	case "/help":
		result.kind = .help
	case "/exit", "/quit":
		result.kind = .exit
	case:
		return Slash_Command{kind = .invalid, error = fmt.aprintf("Unknown command: %s (type /help for available commands)", cmd)}
	}
	return result
}

Command_Outcome_Kind :: enum {
	handled,
	exit,
	error,
}

Command_Outcome :: struct {
	kind:    Command_Outcome_Kind,
	message: string,
}

@(private = "file")
run_shell_capture :: proc(workspace, command: string) -> (output: string, exit_code: int, ok: bool) {
	cmd := make([dynamic]string)
	when ODIN_OS == .Windows {
		append(&cmd, "cmd.exe", "/C", command)
	} else {
		append(&cmd, "/bin/sh", "-c", command)
	}
	desc := os.Process_Desc{working_dir = workspace, command = cmd[:]}
	state, stdout, stderr, err := os.process_exec(desc, context.allocator)
	if err != nil {
		return "", -1, false
	}
	b := strings.builder_make()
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
	if len(text) > 20000 {
		text = strings.concatenate({text[:20000], "\n... (output truncated)"})
	}
	return text, state.exit_code, true
}

@(private = "file")
read_first_line :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return ""
	}
	content := strings.trim_right(string(data), "\r\n")
	return strings.trim_space(content)
}

@(private = "file")
handle_verify :: proc(app: ^App, arg: string, has_arg: bool) -> Command_Outcome {
	cmd := strings.trim_space(arg)
	if !has_arg || len(cmd) == 0 {
		// Auto-detect a reasonable verification command from project files.
		probe, _ := filepath.join([]string{app.workspace, "Cargo.toml"})
		if os.exists(probe) {
			cmd = "cargo test"
		} else {
			probe, _ = filepath.join([]string{app.workspace, "package.json"})
			if os.exists(probe) {
				cmd = "npm test"
			} else {
				probe, _ = filepath.join([]string{app.workspace, "go.mod"})
				if os.exists(probe) {
					cmd = "go test ./..."
				} else {
					probe, _ = filepath.join([]string{app.workspace, "pyproject.toml"})
					if os.exists(probe) {
						cmd = "pytest"
					} else {
						return Command_Outcome{kind = .error, message = "Could not detect a test command. Usage: /verify <cmd>"}
					}
				}
			}
		}
	}
	output, code, ok := run_shell_capture(app.workspace, cmd)
	if !ok {
		return Command_Outcome{kind = .error, message = fmt.aprintf("Failed to run verify command: %s", cmd)}
	}
	b := strings.builder_make()
	fmt.sbprintf(&b, "$ %s\n", cmd)
	if len(output) > 0 {
		strings.write_string(&b, output)
		strings.write_string(&b, "\n")
	}
	fmt.sbprintf(&b, "[exit code: %d] - %s", code, code == 0 ? "PASSED" : "FAILED")
	return Command_Outcome{kind = .handled, message = strings.to_string(b)}
}

@(private = "file")
is_git_repo :: proc(workspace: string) -> bool {
	_, code, ok := run_shell_capture(workspace, "git rev-parse --is-inside-work-tree")
	return ok && code == 0
}

@(private = "file")
handle_diff :: proc(app: ^App, arg: string, has_arg: bool) -> Command_Outcome {
	if !is_git_repo(app.workspace) {
		return Command_Outcome{kind = .handled, message = "Not a git repository; no diff available."}
	}
	stat_out, stat_code, ok := run_shell_capture(app.workspace, "git diff --stat")
	if !ok {
		return Command_Outcome{kind = .error, message = "Failed to execute git."}
	}
	_ = stat_code
	cmd := "git diff"
	if has_arg {
		cmd = fmt.aprintf("git diff -- %s", arg)
	}
	out, _, _ := run_shell_capture(app.workspace, cmd)
	b := strings.builder_make()
	if len(strings.trim_space(stat_out)) > 0 {
		strings.write_string(&b, stat_out)
		strings.write_string(&b, "\n")
	}
	if len(strings.trim_space(out)) > 0 {
		strings.write_string(&b, out)
	} else {
		strings.write_string(&b, "No pending diff.")
	}
	return Command_Outcome{kind = .handled, message = strings.to_string(b)}
}

@(private = "file")
handle_commit :: proc(app: ^App, arg: string, has_arg: bool) -> Command_Outcome {
	if !is_git_repo(app.workspace) {
		return Command_Outcome{kind = .error, message = "Not a git repository; cannot commit."}
	}
	msg := "yggdrasil: checkpoint"
	if has_arg && len(strings.trim_space(arg)) > 0 {
		msg = strings.trim_space(arg)
	}
	add_out, _, _ := run_shell_capture(app.workspace, "git add -A")
	quoted := strings.concatenate({`"`, msg, `"`})
	out, code, ok := run_shell_capture(app.workspace, fmt.aprintf("git commit -m %s", quoted))
	if !ok {
		return Command_Outcome{kind = .error, message = "Failed to execute git commit."}
	}
	b := strings.builder_make()
	if len(strings.trim_space(add_out)) > 0 {
		strings.write_string(&b, add_out)
		strings.write_string(&b, "\n")
	}
	if len(strings.trim_space(out)) > 0 {
		strings.write_string(&b, out)
		strings.write_string(&b, "\n")
	}
	fmt.sbprintf(&b, "[exit code: %d]", code)
	return Command_Outcome{kind = .handled, message = strings.to_string(b)}
}

// Executes a parsed slash command against the application state.
execute_slash_command :: proc(app: ^App, cmd: Slash_Command) -> Command_Outcome {
	switch cmd.kind {
	case .invalid:
		return Command_Outcome{kind = .error, message = cmd.error}
	case .not_a_command:
		return Command_Outcome{kind = .handled}
	case .help:
		return Command_Outcome{kind = .handled, message = format_help()}
	case .exit:
		app.should_exit = true
		return Command_Outcome{kind = .exit, message = "Goodbye."}
	case .auto:
		if cmd.has_arg {
			app.auto_approve = cmd.arg == "on"
		} else {
			app.auto_approve = !app.auto_approve
		}
		app.ctx.auto_approve = app.auto_approve
		app.tool_ctx.auto_approve = app.auto_approve
		app.perm_engine.policy.auto_approve = app.auto_approve
		return Command_Outcome{kind = .handled, message = fmt.aprintf("Autonomous mode (auto-approve): %s", app.auto_approve ? "ON" : "OFF")}
	case .clear:
		yggdrasil.agent_loop_reset(&app.loop)
		return Command_Outcome{kind = .handled, message = "Conversation memory cleared."}
	case .model:
		if !cmd.has_arg {
			models := yggdrasil.provider_get_available_models(&app.provider)
			b := strings.builder_make()
			fmt.sbprintf(&b, "Current model: %s (provider: %s)\n", app.model, app.provider_name)
			if len(models) > 0 {
				strings.write_string(&b, "Available models:\n")
				shown := 0
				for m in models {
					if shown >= 25 {
						strings.write_string(&b, "  ...\n")
						break
					}
					fmt.sbprintf(&b, "  %s%s\n", m, m == app.model ? "  (active)" : "")
					shown += 1
				}
			} else {
				strings.write_string(&b, "Usage: /model <name>")
			}
			return Command_Outcome{kind = .handled, message = strings.to_string(b)}
		}
		new_model := strings.trim_space(cmd.arg)
		yggdrasil.provider_set_model(&app.provider, new_model)
		app.model = new_model
		app.ctx.model = new_model
		return Command_Outcome{kind = .handled, message = fmt.aprintf("Switched model to %s", new_model)}
	case .provider:
		if !cmd.has_arg {
			b := strings.builder_make()
			fmt.sbprintf(&b, "Current provider: %s\nSupported providers: ollama, lmstudio, vllm, llamacpp, openai, gemini, anthropic, openrouter, groq, nim, nvidia, apinex", app.provider_name)
			return Command_Outcome{kind = .handled, message = strings.to_string(b)}
		}
		new_name := strings.to_lower(strings.trim_space(cmd.arg), context.temp_allocator)
		pt, ok := yggdrasil.parse_provider_type(new_name)
		if !ok {
			return Command_Outcome{kind = .error, message = fmt.aprintf("Unknown provider \"%s\". Supported: ollama, lmstudio, vllm, llamacpp, openai, gemini, anthropic, openrouter, groq, nim, nvidia, apinex", cmd.arg)}
		}
		prev_type := app.provider_type
		prev_default := yggdrasil.get_default_model_for_provider(prev_type)
		app.ctx.provider = pt
		app.provider_type = pt
		app.provider_name = yggdrasil.provider_type_as_str(pt)
		if len(app.ctx.model) == 0 || app.ctx.model == prev_default || app.model == prev_default {
			app.ctx.model = yggdrasil.get_default_model_for_provider(pt)
		}
		key, has_key := yggdrasil.get_api_key_for_provider(app.provider_name, nil)
		if has_key {
			app.ctx.api_key = key
		} else {
			app.ctx.api_key = nil
		}
		app.provider = yggdrasil.build_llm_provider(&app.ctx)
		app.model = yggdrasil.provider_get_model(&app.provider)
		return Command_Outcome{kind = .handled, message = fmt.aprintf("Switched provider to %s (model: %s)", app.provider_name, app.model)}
	case .key:
		if !cmd.has_arg {
			env_name := yggdrasil.get_env_key_name_for_provider(app.provider_name)
			if key, ok := app.ctx.api_key.?; ok && len(key) > 0 {
				return Command_Outcome{kind = .handled, message = fmt.aprintf("%s is set (%s)", env_name, yggdrasil.mask_api_key(key))}
			}
			return Command_Outcome{kind = .handled, message = fmt.aprintf("%s is not set. Usage: /key <api-key>", env_name)}
		}
		raw := strings.trim_space(cmd.arg)
		detected, ok := yggdrasil.identify_provider_from_api_key(raw)
		if !ok {
			return Command_Outcome{kind = .error, message = "could not identify provider from key format. Use /provider <name> with --api-key or set the env var directly."}
		}
		app.ctx.provider = detected
		app.provider_type = detected
		app.provider_name = yggdrasil.provider_type_as_str(detected)
		env_name := yggdrasil.get_env_key_name_for_provider(app.provider_name)
		_, cerr := yggdrasil.save_api_key_to_global_env(env_name, raw)
		if cerr != .None {
			return Command_Outcome{kind = .error, message = fmt.aprintf("Could not persist API key: %v", cerr)}
		}
		app.ctx.api_key = raw
		app.provider = yggdrasil.build_llm_provider(&app.ctx)
		app.model = yggdrasil.provider_get_model(&app.provider)
		return Command_Outcome{kind = .handled, message = fmt.aprintf("Saved %s for provider %s (model: %s)", env_name, app.provider_name, app.model)}
	case .ctx_window:
		if !cmd.has_arg {
			cur, has_cur := yggdrasil.provider_get_num_ctx(&app.provider)
			if !has_cur {
				cur = yggdrasil.get_default_context_for_provider(app.provider_type)
			}
			return Command_Outcome{kind = .handled, message = fmt.aprintf("Current context window: %d tokens. Usage: /context <8k|16k|32k|64k|128k|262k>", cur)}
		}
		v, ok := parse_context_option(cmd.arg)
		if !ok {
			return Command_Outcome{kind = .error, message = fmt.aprintf("Invalid context size: %s", cmd.arg)}
		}
		app.ctx.num_ctx = v
		yggdrasil.provider_set_num_ctx(&app.provider, v)
		return Command_Outcome{kind = .handled, message = fmt.aprintf("Context window set to %d tokens", v)}
	case .profile:
		profiles := []string{"ultra-context", "performance", "large-context", "balanced"}
		if !cmd.has_arg {
			return Command_Outcome{kind = .handled, message = fmt.aprintf("Active profile: %s\nAvailable profiles: ultra-context, performance, large-context, balanced", app.profile)}
		}
		name := strings.to_lower(strings.trim_space(cmd.arg), context.temp_allocator)
		valid := false
		for p in profiles {
			if p == name {
				valid = true
				break
			}
		}
		if !valid {
			return Command_Outcome{kind = .error, message = fmt.aprintf("Unknown profile \"%s\". Choose ultra-context, performance, large-context, or balanced.", cmd.arg)}
		}
		app.profile = name
		return Command_Outcome{kind = .handled, message = fmt.aprintf("Inference profile set to %s (local llama-server runtime management is not included in this build)", name)}
	case .hardware:
		hw := yggdrasil.detect_hardware()
		b := strings.builder_make()
		fmt.sbprintf(&b, "Platform: %s/%s\nCPU: %s (%d cores)\nRAM: %s total, %s free\nGPU: %s (%s VRAM)", ODIN_OS, ODIN_ARCH, hw.cpu_name, hw.cpu_cores, yggdrasil.fmt_bytes(hw.total_ram), yggdrasil.fmt_bytes(hw.free_ram), hw.gpu_name, yggdrasil.fmt_bytes(hw.vram_total))
		return Command_Outcome{kind = .handled, message = strings.to_string(b)}
	case .mcp:
		return Command_Outcome{kind = .handled, message = yggdrasil.mcp_status_text(app.mcp)}
	case .tools:
		schemas := yggdrasil.canonical_tool_schemas()
		b := strings.builder_make()
		strings.write_string(&b, "Registered tools:\n")
		for s in schemas {
			desc := s.description
			if len(desc) > 110 {
				desc = strings.concatenate({desc[:110], "..."})
			}
			fmt.sbprintf(&b, "  %-18s %s\n", s.name, desc)
		}
		if app.mcp != nil {
			for s in app.mcp.schemas {
				fmt.sbprintf(&b, "  %-18s %s\n", s.name, s.description)
			}
		}
		return Command_Outcome{kind = .handled, message = strings.to_string(b)}
	case .memory:
		mem, sources := yggdrasil.load_project_memory(app.workspace)
		if len(sources) == 0 {
			return Command_Outcome{kind = .handled, message = "No project memory files found (looked for YGGDRASIL.md, AGENTS.md, .yggdrasil/AGENTS.md, .yggdrasil/memory.md, CLAUDE.md)."}
		}
		return Command_Outcome{kind = .handled, message = fmt.aprintf("Memory sources: %s\n\n%s", strings.join(sources, ", "), mem)}
	case .stats:
		b := strings.builder_make()
		elapsed := yggdrasil.now_ms() - app.started_ms
		fmt.sbprintf(&b, "Session stats:\n  turns:              %d\n  model calls:        %d\n  tool calls:         %d (ok: %d, failed: %d)\n  prompt tokens:      %d\n  completion tokens:  %d\n  total tokens:       %d\n  estimated cost:     %s\n  session duration:   %d ms",
			app.stats.turns, app.loop.total_model_calls, app.stats.tool_calls, app.stats.successful_tool_calls,
			app.stats.failed_tool_calls, app.loop.total_prompt_tokens, app.loop.total_completion_tokens,
			app.loop.total_tokens, yggdrasil.fmt_cost_usd(yggdrasil.estimate_cost_usd(app.provider_name, app.model, app.loop.total_prompt_tokens, app.loop.total_completion_tokens)), elapsed)
		return Command_Outcome{kind = .handled, message = strings.to_string(b)}
	case .undo:
		restored, ok := yggdrasil.checkpoint_undo(&app.checkpoints)
		if !ok {
			return Command_Outcome{kind = .handled, message = "Nothing to undo."}
		}
		b := strings.builder_make()
		strings.write_string(&b, "Restored files:\n")
		for p in restored {
			fmt.sbprintf(&b, "  %s\n", p)
		}
		return Command_Outcome{kind = .handled, message = strings.to_string(b)}
	case .diff:
		return handle_diff(app, cmd.arg, cmd.has_arg)
	case .commit:
		return handle_commit(app, cmd.arg, cmd.has_arg)
	case .verify:
		return handle_verify(app, cmd.arg, cmd.has_arg)
	case .journal:
		return Command_Outcome{kind = .handled, message = yggdrasil.journal_replay_summary(app.workspace)}
	case .diagnostics:
		stats_text := fmt.aprintf("turns: %d\nmodel calls: %d\ntool calls: %d (ok: %d, failed: %d)\nprompt tokens: %d\ncompletion tokens: %d\ntotal tokens: %d",
			app.stats.turns, app.loop.total_model_calls, app.stats.tool_calls, app.stats.successful_tool_calls,
			app.stats.failed_tool_calls, app.loop.total_prompt_tokens, app.loop.total_completion_tokens, app.loop.total_tokens)
		jp, mp, derr := yggdrasil.write_diagnostics_bundle(yggdrasil.Diagnostics_Input{
			workspace = app.workspace, provider_name = app.provider_name, model = app.model, stats_text = stats_text,
		})
		if len(derr) > 0 {
			return Command_Outcome{kind = .handled, message = fmt.aprintf("x Diagnostics failed: %s", derr)}
		}
		return Command_Outcome{kind = .handled, message = fmt.aprintf("Diagnostics written:\n  %s\n  %s", jp, mp)}
	case .repomap:
		rm := yggdrasil.build_repo_map(app.workspace, cmd.arg)
		if len(rm) == 0 {
			return Command_Outcome{kind = .handled, message = "RepoMap: workspace has too few symbol-bearing source files to map."}
		}
		return Command_Outcome{kind = .handled, message = rm}
	case .engine:
		e := yggdrasil.select_inference_engine(app.workspace)
		return Command_Outcome{kind = .handled, message = fmt.aprintf("Best available local engine: %s — %s (available: %v)\nCandidates: llama-swap proxy (multi-model), bundled llama-server, external YGGDRASIL_LLAMA_SERVER, Ollama (OLLAMA_HOST).", e.name, e.detail, e.available)}
	case .autotune:
		if !cmd.has_arg || len(strings.trim_space(cmd.arg)) == 0 {
			return Command_Outcome{kind = .handled, message = "Usage: /autotune <model.gguf> (fit-based ranking; use --autotune-bench CLI flag to measure)"}
		}
		hw := yggdrasil.detect_hardware()
		b := strings.builder_make()
		fmt.sbprintf(&b, "Autotune candidates for %s:\n", cmd.arg)
		for c, i in yggdrasil.autotune_candidates(cmd.arg, hw) {
			fmt.sbprintf(&b, "  %d. %s\n", i + 1, yggdrasil.autotune_describe(c))
		}
		if prev := yggdrasil.autotune_load_best(cmd.arg, hw); len(prev) > 0 {
			fmt.sbprintf(&b, "Saved best: %s\n", prev)
		}
		return Command_Outcome{kind = .handled, message = strings.to_string(b)}
	}
	return Command_Outcome{kind = .handled}
}
