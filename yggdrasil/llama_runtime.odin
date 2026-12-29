package yggdrasil

// Managed llama.cpp server lifecycle (port of the locode-core runtime
// manager, simplified): locate a bundled `llama-server` next to our exe
// (`llama/llama-server.exe`), spawn it bound to localhost with the WebUI and
// network access disabled, poll `/health` until the model is loaded, and
// stop ONLY processes we spawned. On Windows the child is assigned to a
// kill-on-close Job Object so no orphan server survives our exit/crash.
// An already-healthy external server on the port is reused and never killed.

import "core:c"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:thread"
import "core:time"

when ODIN_OS == .Windows {
	foreign import ygg_kernel32 "system:Kernel32.lib"
	foreign ygg_kernel32 {
		CreateJobObjectW         :: proc(attrs: rawptr, name: rawptr) -> rawptr ---
		SetInformationJobObject  :: proc(job: rawptr, cls: i32, info: rawptr, len: u32) -> c.int ---
		AssignProcessToJobObject :: proc(job: rawptr, proc_h: rawptr) -> c.int ---
		CloseHandle              :: proc(h: rawptr) -> c.int ---
		TerminateJobObject       :: proc(job: rawptr, code: u32) -> c.int ---
	}
}

Llama_Config :: struct {
	server_path:       string, // explicit llama-server binary ("" = auto-detect bundled)
	model_path:        string,
	alias:             string, // "" = derived from model file name
	host:              string, // default 127.0.0.1 (never expose beyond localhost)
	port:              int,    // default 8081
	ctx_size:          u32,    // default 32768
	threads:           int,    // 0 = server default
	gpu_layers:        int,    // -1 = server default (don't pass), >=0 = pass -ngl
	mmproj_path:       string,
	no_mmproj:         bool,   // pass --no-mmproj and skip auto-attach
	engram_path:       string, // standalone PLE engram table (--ple)
	kv_type:           string, // "" = server default (f16), else e.g. "q8_0"
	extra_args:        []string,
	health_timeout_ms: int,    // default 90_000
}

Llama_Runtime :: struct {
	child_process: os.Process,
	job:         rawptr, // Windows kill-on-close job handle (nil elsewhere)
	owned:       bool,   // true only if THIS process spawned the server
	running:     bool,
	proc_exited: bool,   // process_wait already reaped it (handle closed)
	host:        string,
	port:        int,
	alias:       string,
	api_base:    string, // http://host:port/v1
	server_path: string,
	model_path:  string,
	mmproj_path: string,
	engram_path: string,
	log_path:    string,
	log_file:    ^os.File,
}

llama_config_defaults :: proc() -> Llama_Config {
	// Generous health timeout: large mmap models can take minutes to load
	// (bad models fail fast via child-exit detection in ensure).
	return Llama_Config{host = "127.0.0.1", port = 8081, ctx_size = 32_768, gpu_layers = -1, health_timeout_ms = 600_000}
}

// Locates llama-server: explicit flag/env, bundled next to our exe
// (`<exe_dir>/llama/llama-server.exe`), `./llama/...` under cwd, then PATH.
llama_find_server :: proc(explicit: string) -> string {
	name := ODIN_OS == .Windows ? "llama-server.exe" : "llama-server"
	if len(explicit) > 0 {
		return explicit
	}
	if v, ok := os.lookup_env("YGGDRASIL_LLAMA_SERVER", context.allocator); ok && len(v) > 0 {
		return v
	}
	if len(os.args) > 0 {
		exe := os.args[0]
		if abs, aerr := filepath.abs(exe); aerr == nil {
			exe = abs
		}
		dir := filepath.dir(exe)
		cand, _ := filepath.join([]string{dir, "llama", name})
		if os.exists(cand) {
			return cand
		}
	}
	return name // PATH lookup by the OS loader
}

llama_alias_for_model :: proc(model_path: string) -> string {
	base := filepath.base(model_path)
	base = strings.trim_suffix(base, ".gguf")
	base = strings.trim_suffix(base, ".GGUF")
	if len(base) == 0 {
		return "yggdrasil-local"
	}
	return base
}

llama_health_ok :: proc(host: string, port: int) -> bool {
	url := fmt.aprintf("http://%s:%d/health", host, port)
	res := http_request("GET", url, nil, "", 1500)
	return res.ok && res.status == 200
}

// Returns the first model id served by an external llama-server
// (GET /v1/models -> data[0].id), or "" if unavailable.
llama_first_model_id :: proc(host: string, port: int) -> string {
	url := fmt.aprintf("http://%s:%d/v1/models", host, port)
	res := http_request("GET", url, nil, "", 1500)
	if !res.ok || res.status != 200 {
		return ""
	}
	val, ok := json_parse(res.body)
	if !ok {
		return ""
	}
	data, dok := json_get(val, "data")
	if !dok {
		return ""
	}
	arr, aok := json_value_as_array(data)
	if !aok || len(arr) == 0 {
		return ""
	}
	id, iok := json_get_string(arr[0], "id")
	if !iok {
		return ""
	}
	return id
}

// Strips user extra-arg overrides that would weaken the safe defaults
// (mirrors locode's sanitize_extra_args blocked-flag lists).
llama_sanitize_extra :: proc(args: []string) -> []string {
	blocked_value := []string{
		"--host", "--port", "--alias", "--log-file", "-m", "--model", "--model-url",
		"--hf-repo", "--hf-file", "--api-key", "--api-key-file", "--ssl-key-file",
		"--ssl-cert-file", "--path", "--webui-config", "--webui-config-file", "-c", "--ctx-size",
	}
	blocked_bool := []string{"--webui", "--no-webui", "--webui-mcp-proxy", "--offline", "--no-offline"}
	is_blocked :: proc(list: []string, flag: string) -> bool {
		for b in list {
			if b == flag {
				return true
			}
		}
		return false
	}
	out := make([dynamic]string)
	i := 0
	for i < len(args) {
		token := args[i]
		flag := token
		has_eq := false
		if eq := strings.index_byte(token, '='); eq >= 0 {
			flag = token[:eq]
			has_eq = true
		}
		flag_l := strings.to_lower(flag, context.temp_allocator)
		if is_blocked(blocked_value, flag_l) {
			if !has_eq && i + 1 < len(args) && !strings.has_prefix(args[i + 1], "-") {
				i += 1
			}
		} else if !is_blocked(blocked_bool, flag_l) {
			append(&out, token)
		}
		i += 1
	}
	return out[:]
}

llama_build_args :: proc(cfg: Llama_Config, server: string) -> [dynamic]string {
	args := make([dynamic]string)
	s := fmt.aprintf("%d", cfg.port)
	append(&args, server, "-m", cfg.model_path, "--alias", cfg.alias,
		"--host", cfg.host, "--port", s, "-c", fmt.aprintf("%d", cfg.ctx_size),
		"-np", "1", "--jinja", "--no-webui", "--offline")
	if cfg.threads > 0 {
		append(&args, "-t", fmt.aprintf("%d", cfg.threads))
	}
	if cfg.gpu_layers >= 0 {
		append(&args, "-ngl", fmt.aprintf("%d", cfg.gpu_layers))
	}
	if len(cfg.kv_type) > 0 {
		append(&args, "--cache-type-k", cfg.kv_type, "--cache-type-v", cfg.kv_type, "-fa", "on")
	}
	if cfg.no_mmproj {
		append(&args, "--no-mmproj")
	} else if len(cfg.mmproj_path) > 0 {
		append(&args, "--mmproj", cfg.mmproj_path)
	}
	if len(cfg.engram_path) > 0 {
		append(&args, "--ple", cfg.engram_path)
	}
	for a in llama_sanitize_extra(cfg.extra_args) {
		append(&args, a)
	}
	return args
}

llama_has_ple_extra :: proc(extra: []string) -> bool {
	for a in extra {
		if a == "--" {
			break
		}
		if a == "--ple" || a == "--shard" || strings.has_prefix(a, "--ple=") || strings.has_prefix(a, "--shard=") {
			return true
		}
	}
	return false
}

Llama_Log_Job :: struct {
	read_file: ^os.File,
	log_file:  ^os.File,
}

llama_log_thread :: proc(data: rawptr) {
	job := cast(^Llama_Log_Job)data
	buf: [4096]u8
	for {
		n, rerr := os.read(job.read_file, buf[:])
		if n > 0 && job.log_file != nil {
			_, _ = os.write(job.log_file, buf[:n])
		}
		if rerr != nil || n <= 0 {
			break
		}
	}
	_ = os.close(job.read_file)
	if job.log_file != nil {
		_ = os.close(job.log_file)
	}
	free(job)
}

// Spawns a process with stdout+stderr piped into log_path via a logger
// thread. (Directly inheriting an os.open file handle silently drops child
// output on Windows: the handle is not inheritable.)
llama_spawn_logged :: proc(args: []string, working_dir: string, log_path: string) -> (os.Process, string) {
	logf: ^os.File
	if len(log_path) > 0 {
		if dir := filepath.dir(log_path); len(dir) > 0 {
			_ = os.make_directory_all(dir)
		}
		if f, ferr := os.open(log_path, os.O_WRONLY | os.O_CREATE | os.O_TRUNC | os.O_INHERITABLE); ferr == nil {
			logf = f
		}
	}
	read_f, write_f, perr := os.pipe()
	desc := os.Process_Desc{working_dir = working_dir, command = args}
	if perr == nil {
		desc.stdout = write_f
		desc.stderr = write_f
	}
	child, serr := os.process_start(desc)
	if perr == nil {
		_ = os.close(write_f)
	}
	if serr != nil {
		if perr == nil {
			_ = os.close(read_f)
		}
		if logf != nil {
			_ = os.close(logf)
		}
		return {}, fmt.aprintf("%v", serr)
	}
	if perr == nil {
		job := new(Llama_Log_Job)
		job.read_file = read_f
		job.log_file = logf
		thread.create_and_start_with_data(job, llama_log_thread)
	} else if logf != nil {
		_ = os.close(logf)
	}
	return child, ""
}

llama_log_path :: proc() -> string {
	home, ok := home_dir()
	if !ok || len(home) == 0 {
		home = "."
	}
	return path_join(path_join(path_join(home, ".yggdrasil"), "logs"), "llama-server.log")
}

llama_log_tail :: proc(path: string, max_chars: int) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(data) == 0 {
		return ""
	}
	text := string(data)
	if len(text) > max_chars {
		text = text[len(text) - max_chars:]
	}
	return strings.trim_space(text)
}

llama_job_assign :: proc(process_handle: uintptr) -> rawptr {
	when ODIN_OS == .Windows {
		job := CreateJobObjectW(nil, nil)
		if job == nil {
			return nil
		}
		// JOBOBJECT_EXTENDED_LIMIT_INFORMATION is 144 bytes on x64; the
		// LimitFlags field sits at offset 16 (two i64 time limits precede it).
		info: [144]u8
		flags := transmute([^]u32)raw_data(info[:])
		flags[4] = 0x0000_2000 // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
		if SetInformationJobObject(job, 9, raw_data(info[:]), 144) == 0 {
			_ = CloseHandle(job)
			return nil
		}
		if AssignProcessToJobObject(job, rawptr(process_handle)) == 0 {
			_ = CloseHandle(job)
			return nil
		}
		return job
	} else {
		_ = process_handle
		return nil
	}
}

// Ensures a llama-server is serving cfg.model_path (or reuses a healthy
// external server on the port). On success returns a runtime whose
// api_base/alias should be wired into the provider config; an empty error
// string. On failure the returned runtime is nil and error explains why
// (including the server log tail when a spawn failed).
llama_runtime_ensure :: proc(cfg_in: Llama_Config) -> (^Llama_Runtime, string) {
	cfg := cfg_in
	if len(cfg.host) == 0 {
		cfg.host = "127.0.0.1"
	}
	if cfg.port <= 0 {
		cfg.port = 8081
	}
	if cfg.ctx_size == 0 {
		cfg.ctx_size = 32_768
	}
	if cfg.health_timeout_ms <= 0 {
		cfg.health_timeout_ms = 600_000
	}
	// Split GGUFs: always load via shard 1 (llama.cpp finds the rest by name).
	if len(cfg.model_path) > 0 {
		cfg.model_path = gguf_first_shard_path(cfg.model_path)
	}
	explicit_alias := len(cfg.alias) > 0
	if !explicit_alias && len(cfg.model_path) > 0 {
		if sp := gguf_parse_split_name(cfg.model_path); sp.ok {
			cfg.alias = sp.prefix
		} else {
			cfg.alias = llama_alias_for_model(cfg.model_path)
		}
	}
	if len(cfg.alias) == 0 {
		cfg.alias = "yggdrasil-local"
	}

	rt := new(Llama_Runtime)
	rt.host = cfg.host
	rt.port = cfg.port
	rt.alias = cfg.alias
	rt.api_base = fmt.aprintf("http://%s:%d/v1", cfg.host, cfg.port)
	rt.model_path = cfg.model_path

	// Reuse an already-healthy server; never adopt/kill external processes.
	// Unless the caller pinned an alias, discover the served model id from
	// /v1/models so provider requests match the external server's alias.
	if llama_health_ok(cfg.host, cfg.port) {
		// Guard against squatters (another proxy/server on the port): when we
		// asked for a specific model, only reuse if it is actually served.
		if len(cfg.model_path) > 0 {
			ids := llama_swap_model_names(rt.api_base)
			if len(ids) > 0 {
				match := false
				for id in ids {
					if strings.equal_fold(id, cfg.alias) || strings.contains(strings.to_lower(id, context.temp_allocator), strings.to_lower(cfg.alias, context.temp_allocator)) || strings.contains(strings.to_lower(cfg.alias, context.temp_allocator), strings.to_lower(id, context.temp_allocator)) {
						match = true
						break
					}
				}
				if !match {
					return nil, fmt.aprintf("port %d already serves a different model (%s), not '%s' — pick another --port (or use --no-auto-start to use the running server as-is)", cfg.port, strings.join(ids, ", "), cfg.alias)
				}
			}
		}
		if !explicit_alias && len(cfg.model_path) == 0 {
			if id := llama_first_model_id(cfg.host, cfg.port); len(id) > 0 {
				rt.alias = id
			}
		}
		rt.owned = false
		rt.running = true
		return rt, ""
	}
	if len(cfg.model_path) == 0 {
		return nil, fmt.aprintf("no llama-server is healthy at %s:%d and no model was given (pass --model-path <file.gguf> to auto-start the bundled server, or start llama-server yourself)", cfg.host, cfg.port)
	}
	if !os.exists(cfg.model_path) {
		return nil, fmt.aprintf("model file not found: %s", cfg.model_path)
	}
	// Auto-attach sidecars: vision projector + standalone engram (PLE) table.
	if len(cfg.mmproj_path) == 0 && !cfg.no_mmproj {
		if mm, mok := find_mmproj_for_model(cfg.model_path); mok {
			cfg.mmproj_path = mm
		}
	}
	if len(cfg.engram_path) == 0 && !llama_has_ple_extra(cfg.extra_args) {
		if en, _, eok := find_engram_for_model(cfg.model_path); eok {
			cfg.engram_path = en
		}
	}
	rt.mmproj_path = cfg.mmproj_path
	rt.engram_path = cfg.engram_path
	server := llama_find_server(cfg.server_path)
	if (strings.contains(server, "/") || strings.contains(server, "\\")) && !os.exists(server) {
		return nil, fmt.aprintf("llama-server binary not found: %s (place it in ./llama/ next to the executable, set --llama-server, or install llama.cpp on PATH)", server)
	}
	rt.server_path = server

	// Server log file (child stdout+stderr via pipe + logger thread).
	rt.log_path = llama_log_path()

	cfg.model_path = rt.model_path
	args := llama_build_args(cfg, server)
	child, serr := llama_spawn_logged(args[:], filepath.dir(server), rt.log_path)
	if len(serr) > 0 {
		free(rt)
		return nil, fmt.aprintf("failed to start llama-server (%s): %s", server, serr)
	}
	rt.child_process = child
	rt.owned = true
	rt.running = true
	rt.job = llama_job_assign(child.handle)

	deadline := now_ms() + u64(cfg.health_timeout_ms)
	for now_ms() < deadline {
		if llama_health_ok(cfg.host, cfg.port) {
			return rt, ""
		}
		if state, werr := os.process_wait(child, 0); werr == nil && state.exited {
			// Child died (bad model/flags/port busy): report log tail.
			rt.proc_exited = true
			tail := llama_log_tail(rt.log_path, 1600)
			llama_runtime_stop(rt)
			if len(tail) > 0 {
				return nil, fmt.aprintf("llama-server exited during startup (exit code %d). Log tail:\n%s", state.exit_code, tail)
			}
			return nil, fmt.aprintf("llama-server exited during startup (exit code %d)", state.exit_code)
		}
		time.sleep(400 * time.Millisecond)
	}
	tail := llama_log_tail(rt.log_path, 1200)
	llama_runtime_stop(rt)
	if len(tail) > 0 {
		return nil, fmt.aprintf("timed out waiting for llama-server at %s:%d. Log tail:\n%s", cfg.host, cfg.port, tail)
	}
	return nil, fmt.aprintf("timed out waiting for llama-server at %s:%d (see %s)", cfg.host, cfg.port, rt.log_path)
}

// Stops a runtime ONLY if we spawned its server. Safe to call on nil.
llama_runtime_stop :: proc(rt: ^Llama_Runtime) {
	if rt == nil {
		return
	}
	defer free(rt)
	if !rt.owned {
		return // external server: not ours to kill
	}
	when ODIN_OS == .Windows {
		if rt.job != nil {
			_ = CloseHandle(rt.job) // kill-on-close terminates the child tree
			rt.job = nil
		}
	}
	if !rt.proc_exited {
		_ = os.process_kill(rt.child_process)
		if state, werr := os.process_wait(rt.child_process, 5 * time.Second); werr == nil && state.exited {
			rt.proc_exited = true
		} else {
			_ = os.process_terminate(rt.child_process)
			if state2, werr2 := os.process_wait(rt.child_process, 5 * time.Second); werr2 == nil && state2.exited {
				rt.proc_exited = true
			}
		}
	}
	// rt.log_file is owned by the logger thread (spawn_logged); it closes
	// the log file itself when the pipe reaches EOF after the kill above.
	rt.running = false
}
