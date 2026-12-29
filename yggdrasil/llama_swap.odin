package yggdrasil

// llama-swap integration: embed the upstream llama-swap proxy binary
// (bundled next to llama-server in ./llama/) so one managed process can
// hot-swap between GGUF models. Yggdrasil talks OpenAI-compatible HTTP to
// the swap endpoint and just changes the `model` field to switch; llama-swap
// owns starting/stopping the single active llama-server backend.
//
// Config handling: an explicit user config file is used as-is; otherwise a
// config is generated (~/.yggdrasil/llama-swap.generated.yaml) from scanned
// GGUFs (--models-dir) plus an optional explicit --model-path entry.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

Swap_Model :: struct {
	name:        string,
	model_path:  string, // shard 1 for split GGUFs (llama.cpp loads the rest)
	size:        i64,    // total bytes (all split parts)
	ctx_size:    u32,
	threads:     int,
	gpu_layers:  int, // -1 = don't pass -ngl
	mmproj:      string,
	engram_path: string,
}

Llama_Swap_Config :: struct {
	binary:          string, // "" = auto-detect bundled llama-swap
	server_path:     string, // llama-server binary for generated cmd lines ("" = auto-detect)
	config_path:     string, // explicit user llama-swap config, used as-is when set
	host:            string, // default 127.0.0.1
	port:            int,    // default 8080
	models:          []Swap_Model,
	default_name:    string, // preferred initial model ("" = first)
	no_auto_start:   bool,   // reuse an external llama-swap; never spawn
	health_timeout_ms: int,  // default 30_000 (swap starts fast; backends load lazily)
}

llama_swap_defaults :: proc() -> Llama_Swap_Config {
	return Llama_Swap_Config{host = "127.0.0.1", port = 8080, health_timeout_ms = 30_000}
}

llama_swap_find_binary :: proc(explicit: string) -> string {
	name := ODIN_OS == .Windows ? "llama-swap.exe" : "llama-swap"
	if len(explicit) > 0 {
		return explicit
	}
	if v, ok := os.lookup_env("YGGDRASIL_LLAMA_SWAP", context.allocator); ok && len(v) > 0 {
		return v
	}
	if len(os.args) > 0 {
		exe := os.args[0]
		if abs, aerr := filepath.abs(exe); aerr == nil {
			exe = abs
		}
		cand, _ := filepath.join([]string{filepath.dir(exe), "llama", name})
		if os.exists(cand) {
			return cand
		}
	}
	return name
}

Scan_Entry :: struct {
	full: string,
	name: string,
	size: i64,
}

Scan_Group :: struct {
	key:       string,
	path:      string,
	name:      string,
	size:      i64,
	rep_index: int,
}

// Recursively scans dir for *.gguf files (depth<=3), grouping split shards
// (*-NNNNN-of-MMMMM) into one model entry (shard 1 path, total size) and
// skipping mmproj/engram sidecars as standalone models — instead they are
// associated to their base model (mmprojPath / engramPath on Swap_Model).
// Model names are file stems; collisions get -2, -3, ... suffixes.
llama_swap_scan_models :: proc(dir: string) -> []Swap_Model {
	entries_all := make([dynamic]Scan_Entry, context.temp_allocator)
	collect :: proc(dir: string, depth: int, out: ^[dynamic]Scan_Entry) {
		if depth > 3 {
			return
		}
		entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
		if err != nil {
			return
		}
		for e in entries {
			if e.type == .Directory {
				collect(e.fullpath, depth + 1, out)
				continue
			}
			if !strings.has_suffix(strings.to_lower(e.name, context.temp_allocator), ".gguf") {
				continue
			}
			abs := e.fullpath
			if a, aerr := filepath.abs(e.fullpath); aerr == nil {
				abs = a
			}
			append(out, Scan_Entry{full = abs, name = e.name, size = e.size})
		}
	}
	if len(dir) == 0 || !os.is_dir(dir) {
		return nil
	}
	collect(dir, 0, &entries_all)

	raw := make([dynamic]Swap_Model)
	groups := make([dynamic]Scan_Group, context.temp_allocator)
	for e in entries_all {
		if gguf_is_mmproj_name(e.name) {
			continue
		}
		if _, is_eng := gguf_is_engram_name(e.name); is_eng {
			continue
		}
		if sp := gguf_parse_split_name(e.name); sp.ok {
			key := strings.concatenate({strings.to_lower(filepath.dir(e.full), context.temp_allocator), "|", strings.to_lower(sp.prefix, context.temp_allocator), "|", sp.count_str})
			gi := -1
			for gi2 in 0..<len(groups) {
				if groups[gi2].key == key {
					gi = gi2
					break
				}
			}
			if gi < 0 {
				append(&groups, Scan_Group{key = key, path = e.full, name = sp.prefix, size = e.size, rep_index = sp.index})
			} else {
				groups[gi].size += e.size
				if sp.index < groups[gi].rep_index {
					groups[gi].rep_index = sp.index
					groups[gi].path = e.full
					groups[gi].name = sp.prefix
				}
			}
			continue
		}
		append(&raw, Swap_Model{name = llama_alias_for_model(e.name), model_path = e.full, size = e.size, gpu_layers = -1})
	}
	for g in groups {
		append(&raw, Swap_Model{name = g.name, model_path = gguf_first_shard_path(g.path), size = g.size, gpu_layers = -1})
	}

	// dedupe names, attach sidecars, sort by name
	used := make(map[string]bool, context.temp_allocator)
	out := make([dynamic]Swap_Model)
	for m in raw {
		name := m.name
		base := name
		n := 2
		for used[name] {
			name = fmt.aprintf("%s-%d", base, n)
			n += 1
		}
		used[name] = true
		mm := m
		mm.name = name
		if pth, ok := find_mmproj_for_model(mm.model_path); ok {
			mm.mmproj = pth
		}
		if pth, _, eok := find_engram_for_model(mm.model_path); eok {
			mm.engram_path = pth
		}
		append(&out, mm)
	}
	for i in 1..<len(out) {
		for j := i; j > 0 && strings.to_lower(out[j].name, context.temp_allocator) < strings.to_lower(out[j - 1].name, context.temp_allocator); j -= 1 {
			out[j], out[j - 1] = out[j - 1], out[j]
		}
	}
	return out[:]
}

// Candidate directories for auto-discovered local models, in order:
// explicit preference, ~/.yggdrasil/models, C:\models (Windows), ~/models.
llama_local_model_dirs :: proc(preferred: string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	seen := make(map[string]bool, context.temp_allocator)
	add :: proc(dirs: ^[dynamic]string, seen: ^map[string]bool, d: string) {
		if len(d) == 0 || !os.is_dir(d) {
			return
		}
		key := strings.to_lower(d, context.temp_allocator)
		if seen^[key] {
			return
		}
		seen^[key] = true
		append(dirs, d)
	}
	add(&out, &seen, preferred)
	add(&out, &seen, hf_default_models_dir())
	when ODIN_OS == .Windows {
		add(&out, &seen, "C:\\models")
	}
	if home, ok := home_dir(); ok && len(home) > 0 {
		add(&out, &seen, path_join(home, "models"))
	}
	return out[:]
}

// Scans several dirs and merges models, deduped by path AND by name
// (the same model copied into two model dirs must not produce duplicate
// llama-swap YAML keys, which llama-swap rejects at startup).
llama_scan_local_models :: proc(dirs: []string) -> []Swap_Model {
	out := make([dynamic]Swap_Model)
	seen_paths := make(map[string]bool, context.temp_allocator)
	seen_names := make(map[string]bool, context.temp_allocator)
	for d in dirs {
		for m in llama_swap_scan_models(d) {
			if seen_paths[m.model_path] {
				continue
			}
			seen_paths[m.model_path] = true
			mm := m
			base := mm.name
			n := 2
			for seen_names[mm.name] {
				mm.name = fmt.aprintf("%s-%d", base, n)
				n += 1
			}
			seen_names[mm.name] = true
			append(&out, mm)
		}
	}
	return out[:]
}

fit_rank_of :: proc(label: string) -> int {
	switch label {
	case "Fits VRAM": return 0
	case "Tight VRAM": return 1
	case "RAM OK (GPU unknown)": return 2
	case "RAM offload": return 3
	case: return 4
	}
}

// Picks the best default local model: smallest model in the best fit tier.
llama_pick_default_swap_model :: proc(models: []Swap_Model, hw: Hardware_Info) -> Swap_Model {
	best: Swap_Model
	best_rank := 99
	best_size: i64 = max(i64)
	for m, i in models {
		if i >= 64 {
			break
		}
		weights := m.size
		if weights == 0 {
			weights = gguf_split_total_size(m.model_path)
		}
		if len(m.mmproj) > 0 {
			if st, serr := os.stat(m.mmproj, context.temp_allocator); serr == nil {
				weights += st.size
			}
		}
		gg, _ := gguf_info_for_file(m.model_path)
		fit := assess_fit(hw, weights, gg, 0)
		rank := fit_rank_of(fit.label)
		if rank < best_rank || (rank == best_rank && weights < best_size) {
			best_rank = rank
			best_size = weights
			best = m
		}
	}
	return best
}

@(private = "file")
yaml_squote :: proc(s: string) -> string {
	r, _ := strings.replace_all(s, "'", "''", context.temp_allocator)
	return strings.concatenate({"'", r, "'"})
}

@(private = "file")
cmd_token :: proc(p: string) -> string {
	if strings.contains_any(p, " \t\"") {
		return strings.concatenate({"\"", p, "\""})
	}
	return p
}

// Writes a llama-swap YAML config for the given models. Returns "" on
// success or an error message.
llama_swap_generate_config :: proc(cfg: Llama_Swap_Config, server: string) -> (path: string, err: string) {
	if len(cfg.models) == 0 {
		return "", "no models configured for llama-swap (pass --models-dir <dir-with-ggufs> and/or --model-path <file.gguf>)"
	}
	home, hok := home_dir()
	if !hok || len(home) == 0 {
		home = "."
	}
	dir := path_join(home, ".yggdrasil")
	_ = os.make_directory_all(dir)
	path = path_join(dir, "llama-swap.generated.yaml")

	b := strings.builder_make()
	strings.write_string(&b, "# Generated by Yggdrasil — edits will be overwritten (use --swap-config for your own file).\n")
	strings.write_string(&b, "models:\n")
	written_names := make(map[string]bool, context.temp_allocator)
	for m in cfg.models {
		if written_names[m.name] {
			continue // duplicate keys are a hard YAML error in llama-swap
		}
		written_names[m.name] = true
		ctx := m.ctx_size
		if ctx == 0 {
			ctx = 32_768
		}
		// auto-attach sidecars when the entry didn't carry them (scan does)
		mmproj := m.mmproj
		if len(mmproj) == 0 {
			if pth, ok := find_mmproj_for_model(m.model_path); ok {
				mmproj = pth
			}
		}
		engram := m.engram_path
		if len(engram) == 0 {
			if pth, _, eok := find_engram_for_model(m.model_path); eok {
				engram = pth
			}
		}
		cmd := strings.builder_make(context.temp_allocator)
		strings.write_string(&cmd, " ")
		strings.write_string(&cmd, cmd_token(server))
		strings.write_string(&cmd, " -m ")
		strings.write_string(&cmd, cmd_token(m.model_path))
		strings.write_string(&cmd, " --alias ")
		strings.write_string(&cmd, cmd_token(m.name))
		// NOTE: ${PORT} must be written literally, not via fmt ({} is a verb).
		strings.write_string(&cmd, " --host ")
		strings.write_string(&cmd, cfg.host)
		strings.write_string(&cmd, " --port ${PORT} ")
		strings.write_string(&cmd, fmt.tprintf("-c %d -np 1 --jinja --no-webui --offline", ctx))
		if m.threads > 0 {
			strings.write_string(&cmd, fmt.tprintf(" -t %d", m.threads))
		}
		if m.gpu_layers >= 0 {
			strings.write_string(&cmd, fmt.tprintf(" -ngl %d", m.gpu_layers))
		}
		if len(mmproj) > 0 {
			strings.write_string(&cmd, " --mmproj ")
			strings.write_string(&cmd, cmd_token(mmproj))
		}
		if len(engram) > 0 {
			strings.write_string(&cmd, " --ple ")
			strings.write_string(&cmd, cmd_token(engram))
		}
		fmt.sbprintf(&b, "  %s:\n    cmd: %s\n", yaml_squote(m.name), yaml_squote(strings.trim_space(strings.to_string(cmd))))
	}
	if werr := os.write_entire_file_from_string(path, strings.to_string(b)); werr != nil {
		return "", fmt.aprintf("failed to write llama-swap config %s: %v", path, werr)
	}
	return path, ""
}

llama_swap_models_url :: proc(host: string, port: int) -> string {
	return fmt.aprintf("http://%s:%d/v1/models", host, port)
}

llama_swap_healthy :: proc(host: string, port: int) -> bool {
	res := http_request("GET", llama_swap_models_url(host, port), nil, "", 1500)
	return res.ok && res.status == 200
}

// Lists model ids served by a llama-swap (or llama-server) endpoint.
llama_swap_model_names :: proc(api_base: string) -> []string {
	out := make([dynamic]string)
	url := strings.concatenate({strings.trim_right(api_base, "/"), "/models"})
	res := http_request("GET", url, nil, "", 3000)
	if !res.ok || res.status != 200 {
		http_response_free(&res)
		return out[:]
	}
	val, ok := json_parse(res.body)
	http_response_free(&res)
	if !ok {
		return out[:]
	}
	defer json_free(val)
	data, dok := json_get(val, "data")
	if !dok {
		return out[:]
	}
	arr, aok := json_value_as_array(data)
	if !aok {
		return out[:]
	}
	for item in arr {
		if id, iok := json_get_string(item, "id"); iok && len(id) > 0 {
			append(&out, strings.clone(id))
		}
	}
	return out[:]
}

llama_swap_log_path :: proc() -> string {
	home, ok := home_dir()
	if !ok || len(home) == 0 {
		home = "."
	}
	return path_join(path_join(path_join(home, ".yggdrasil"), "logs"), "llama-swap.log")
}

llama_swap_default_config_path :: proc() -> string {
	home, ok := home_dir()
	if !ok || len(home) == 0 {
		return ""
	}
	return path_join(home, ".yggdrasil/llama-swap.yaml")
}

// Ensures llama-swap is listening (spawning the bundled binary unless
// no_auto_start). The returned runtime (shared Llama_Runtime) carries
// api_base + alias (a valid swap model name). Stop it with
// llama_runtime_stop — owned instances and their backends die with the job;
 // external instances are never killed.
llama_swap_ensure :: proc(cfg_in: Llama_Swap_Config) -> (^Llama_Runtime, string) {
	cfg := cfg_in
	if len(cfg.host) == 0 {
		cfg.host = "127.0.0.1"
	}
	if cfg.port <= 0 {
		cfg.port = 8080
	}
	if cfg.health_timeout_ms <= 0 {
		cfg.health_timeout_ms = 30_000
	}

	// Pick the initial model name: explicit default, else first configured.
	initial := cfg.default_name
	if len(initial) == 0 && len(cfg.models) > 0 {
		initial = cfg.models[0].name
	}

	// Healthy external swap already listening? Reuse it (never kill it).
	// Prefer our initial pick when the external swap actually serves it;
	// otherwise fall back to its first served model (never request a
	// model the running swap doesn't have).
	if llama_swap_healthy(cfg.host, cfg.port) {
		rt := new(Llama_Runtime)
		rt.host = cfg.host
		rt.port = cfg.port
		rt.api_base = fmt.aprintf("http://%s:%d/v1", cfg.host, cfg.port)
		rt.alias = initial
		served := llama_swap_model_names(rt.api_base)
		if len(served) > 0 {
			// Prefer our pick when the external swap serves it under any
			// spelling (case / quant-suffix differences) — and use the
			// served id verbatim, since the router matches on it exactly.
			matched := ""
			if len(initial) > 0 {
				il := strings.to_lower(initial, context.temp_allocator)
				for sid in served {
					sl := strings.to_lower(sid, context.temp_allocator)
					if sl == il || strings.contains(il, sl) || strings.contains(sl, il) {
						matched = sid
						break
					}
				}
			}
			if len(matched) > 0 {
				rt.alias = matched
			} else {
				rt.alias = served[0]
			}
		} else if len(rt.alias) == 0 {
			rt.alias = llama_first_model_id(cfg.host, cfg.port)
		}
		if len(rt.alias) == 0 {
			rt.alias = "yggdrasil-local"
		}
		rt.owned = false
		rt.running = true
		return rt, ""
	}
	if cfg.no_auto_start {
		return nil, fmt.aprintf("no llama-swap is listening at %s:%d and auto-start is disabled (--no-auto-start). Start llama-swap yourself or drop the flag.", cfg.host, cfg.port)
	}

	// Resolve config file: explicit user config wins; else an existing
	// ~/.yggdrasil/llama-swap.yaml; else generate from models.
	config_path := cfg.config_path
	if len(config_path) == 0 {
		def := llama_swap_default_config_path()
		if len(def) > 0 && os.exists(def) && len(cfg.models) == 0 {
			config_path = def
		}
	}
	server := llama_find_server(cfg.server_path)
	if len(config_path) == 0 {
		gen_cfg := cfg
		p, gerr := llama_swap_generate_config(gen_cfg, server)
		if len(gerr) > 0 {
			return nil, gerr
		}
		config_path = p
	} else if !os.exists(config_path) {
		return nil, fmt.aprintf("llama-swap config not found: %s", config_path)
	}

	binary := llama_swap_find_binary(cfg.binary)
	if (strings.contains(binary, "/") || strings.contains(binary, "\\")) && !os.exists(binary) {
		return nil, fmt.aprintf("llama-swap binary not found: %s (expected ./llama/llama-swap.exe next to the executable, or set --swap-binary / YGGDRASIL_LLAMA_SWAP)", binary)
	}

	rt := new(Llama_Runtime)
	rt.host = cfg.host
	rt.port = cfg.port
	rt.alias = initial
	rt.api_base = fmt.aprintf("http://%s:%d/v1", cfg.host, cfg.port)
	rt.server_path = binary
	rt.model_path = config_path
	rt.log_path = llama_swap_log_path()

	args := make([dynamic]string)
	append(&args, binary, "-config", config_path, "-listen", fmt.aprintf("%s:%d", cfg.host, cfg.port))
	child, serr := llama_spawn_logged(args[:], filepath.dir(binary), rt.log_path)
	if len(serr) > 0 {
		free(rt)
		return nil, fmt.aprintf("failed to start llama-swap (%s): %s", binary, serr)
	}
	rt.child_process = child
	rt.owned = true
	rt.running = true
	rt.job = llama_job_assign(child.handle)

	deadline := now_ms() + u64(cfg.health_timeout_ms)
	for now_ms() < deadline {
		if llama_swap_healthy(cfg.host, cfg.port) {
			if len(rt.alias) == 0 {
				rt.alias = llama_first_model_id(cfg.host, cfg.port)
			}
			if len(rt.alias) == 0 && len(cfg.models) > 0 {
				rt.alias = cfg.models[0].name
			}
			return rt, ""
		}
		if state, werr := os.process_wait(child, 0); werr == nil && state.exited {
			rt.proc_exited = true
			tail := llama_log_tail(rt.log_path, 1600)
			llama_runtime_stop(rt)
			if len(tail) > 0 {
				return nil, fmt.aprintf("llama-swap exited during startup (exit code %d). Log tail:\n%s", state.exit_code, tail)
			}
			return nil, fmt.aprintf("llama-swap exited during startup (exit code %d)", state.exit_code)
		}
		time.sleep(300 * time.Millisecond)
	}
	tail := llama_log_tail(rt.log_path, 1200)
	llama_runtime_stop(rt)
	if len(tail) > 0 {
		return nil, fmt.aprintf("timed out waiting for llama-swap at %s:%d. Log tail:\n%s", cfg.host, cfg.port, tail)
	}
	return nil, fmt.aprintf("timed out waiting for llama-swap at %s:%d (see %s)", cfg.host, cfg.port, rt.log_path)
}
