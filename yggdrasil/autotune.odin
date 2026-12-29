package yggdrasil

// Autotune-lite + engine selection (Yggdrasil analogs of Locode's
// autotune/calibration and Strata engine selection, without shipping a
// second inference engine): rank llama.cpp configurations from the fit
// estimator, optionally benchmark the top candidates with the existing
// llama_bench_model runner, and persist the winner per (model, GPU).
// Engine selection assesses which local engines are actually available
// (bundled llama-server, external binary, llama-swap, Ollama env) instead
// of Locode's llama.cpp-vs-Strata benchmark selector.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

Engine_Assessment :: struct {
	name:      string,
	detail:    string,
	available: bool,
}

// Picks the best available local inference engine for this machine.
// Preference: llama-swap (multi-model) > bundled llama-server > external
// llama-server (env/flag) > Ollama (env-configured). Pure filesystem/env
// checks — no network probes — so it is safe to call from diagnostics.
select_inference_engine :: proc(workspace := "") -> Engine_Assessment {
	swap_bin := llama_swap_find_binary("")
	server_bin := llama_find_server("")
	if len(swap_bin) > 0 && os.exists(swap_bin) {
		return Engine_Assessment{name = "llama-swap", detail = fmt.aprintf("bundled proxy at %s (multi-model hot-swap)", swap_bin), available = true}
	}
	if len(server_bin) > 0 && os.exists(server_bin) {
		return Engine_Assessment{name = "llama.cpp (bundled)", detail = fmt.aprintf("llama-server at %s", server_bin), available = true}
	}
	if v, ok := os.lookup_env("YGGDRASIL_LLAMA_SERVER", context.allocator); ok && len(v) > 0 {
		return Engine_Assessment{name = "llama.cpp (external)", detail = fmt.aprintf("YGGDRASIL_LLAMA_SERVER=%s", v), available = true}
	}
	if _, ok := os.lookup_env("OLLAMA_HOST", context.allocator); ok {
		return Engine_Assessment{name = "Ollama", detail = "OLLAMA_HOST configured", available = true}
	}
	return Engine_Assessment{name = "none found", detail = "no bundled llama-server/llama-swap found next to the executable; set YGGDRASIL_LLAMA_SERVER or place binaries in ./llama/", available = false}
}

Autotune_Config :: struct {
	label:      string,
	ctx:        u32,
	kv_type:    string,
	gpu_layers: int,
	threads:    int,
}

Autotune_Result :: struct {
	config:    Autotune_Config,
	gen_tps:   f64,
	prefill_tps: f64,
	load_ms:   i64,
	error:     string,
}

autotune_key :: proc(model_path: string, hw: Hardware_Info) -> string {
	return fmt.aprintf("%s|%s", model_path, hw.gpu_name)
}

// Ranked candidate configurations from the fit estimator (no server runs).
autotune_candidates :: proc(model_path: string, hw: Hardware_Info) -> []Autotune_Config {
	gg, _ := gguf_info_for_file(model_path)
	size := gguf_split_total_size(model_path)
	if size == 0 {
		if st, serr := os.stat(model_path, context.temp_allocator); serr == nil {
			size = st.size
		}
	}
	base := assess_fit(hw, size, gg, 0)
	cands := make([dynamic]Autotune_Config)
	add := proc(cands: ^[dynamic]Autotune_Config, c: Autotune_Config) {
		for x in cands^ {
			if x.ctx == c.ctx && x.kv_type == c.kv_type && x.gpu_layers == c.gpu_layers && x.threads == c.threads {
				return
			}
		}
		append(cands, c)
	}
	add(&cands, Autotune_Config{label = "balanced (fit-recommended)", ctx = base.ctx, kv_type = base.kv_type, gpu_layers = base.gpu_layers, threads = base.threads})
	speed_ctx := min(base.ctx, 8192)
	add(&cands, Autotune_Config{label = "speed (8k ctx, q4 KV)", ctx = speed_ctx, kv_type = "q4_0", gpu_layers = base.gpu_layers, threads = base.threads})
	big_ctx := min(max(base.ctx, 16384), gg.context_length > 0 ? gg.context_length : base.ctx)
	add(&cands, Autotune_Config{label = "long-context (16k+, q8 KV)", ctx = big_ctx, kv_type = "q8_0", gpu_layers = base.gpu_layers, threads = base.threads})
	full_threads := hw.cpu_cores > 0 ? hw.cpu_cores : base.threads
	add(&cands, Autotune_Config{label = "full-threads", ctx = base.ctx, kv_type = base.kv_type, gpu_layers = base.gpu_layers, threads = full_threads})
	return cands[:]
}

autotune_describe :: proc(c: Autotune_Config) -> string {
	return fmt.aprintf("%s: ctx=%d kv=%s ngl=%d threads=%d", c.label, c.ctx, c.kv_type, c.gpu_layers, c.threads)
}

// Benchmarks the top-n estimated candidates on a scratch port and returns
// measured results ranked by generation speed. Each bench owns and stops
// its server, so a running primary server is never disturbed.
autotune_bench :: proc(model_path: string, server_path: string, hw: Hardware_Info, top_n := 3) -> []Autotune_Result {
	cands := autotune_candidates(model_path, hw)
	n := min(top_n, len(cands))
	results := make([dynamic]Autotune_Result)
	for i in 0..<n {
		c := cands[i]
		cfg := llama_config_defaults()
		cfg.model_path = model_path
		cfg.server_path = server_path
		cfg.port = 18099
		cfg.ctx_size = c.ctx
		cfg.kv_type = c.kv_type
		cfg.gpu_layers = c.gpu_layers
		cfg.threads = c.threads
		br := llama_bench_model(cfg)
		append(&results, Autotune_Result{config = c, gen_tps = br.gen_tps, prefill_tps = br.prefill_tps, load_ms = br.load_ms, error = br.error})
	}
	// rank by gen tok/s desc (errors last)
	for i in 1..<len(results) {
		for j := i; j > 0 && results[j].gen_tps > results[j - 1].gen_tps; j -= 1 {
			results[j], results[j - 1] = results[j - 1], results[j]
		}
	}
	return results[:]
}

autotune_store_path :: proc() -> string {
	return path_join(yggdrasil_home_dir(), "autotune.json")
}

// Persists the winning config keyed by (model path, GPU name). The store is
// a small hand-rolled JSON object; values are the human-readable describe
// line plus measured speeds.
autotune_save_best :: proc(model_path: string, hw: Hardware_Info, best: Autotune_Result) -> string {
	path := autotune_store_path()
	_ = os.make_directory_all(filepath.dir(path))
	store := make(map[string]string)
	if data, rerr := os.read_entire_file(path, context.temp_allocator); rerr == nil && len(data) > 0 {
		if val, ok := json_parse(string(data)); ok {
			if obj, o_ok := json_get(val, "best"); o_ok {
				if arr, a_ok := json_value_as_array(obj); a_ok {
					_ = arr
				}
				// values are plain strings in our flat format; re-read via
				// the flat parser below instead of the object tree.
				_ = obj
			}
			// Flat format: "key" : "value" pairs parsed leniently.
			for pair in strings.split(string(data), ",") {
				parts := strings.split(pair, ":")
				if len(parts) >= 2 {
					k := strings.trim(parts[0], " \t\r\n{\"")
					v := strings.trim(strings.join(parts[1:], ":"), " \t\r\n\"}")
					if len(k) > 0 {
						store[k] = v
					}
				}
			}
		}
	}
	key := autotune_key(model_path, hw)
	store[key] = fmt.aprintf("%s | gen %.1f tok/s, prefill %.1f tok/s", autotune_describe(best.config), best.gen_tps, best.prefill_tps)
	b := strings.builder_make()
	strings.write_string(&b, "{\n")
	first := true
	for k, v in store {
		if !first {
			strings.write_string(&b, ",\n")
		}
		first = false
		fmt.sbprintf(&b, "  \"%s\": \"%s\"", journal_json_escape(k), journal_json_escape(v))
	}
	strings.write_string(&b, "\n}\n")
	if werr := os.write_entire_file_from_bytes(path, transmute([]u8)strings.to_string(b)); werr != nil {
		return fmt.aprintf("cannot write %s: %v", path, werr)
	}
	return ""
}

autotune_load_best :: proc(model_path: string, hw: Hardware_Info) -> string {
	path := autotune_store_path()
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil {
		return ""
	}
	key := autotune_key(model_path, hw)
	for pair in strings.split(string(data), ",") {
		parts := strings.split(pair, ":")
		if len(parts) >= 2 {
			k := strings.trim(parts[0], " \t\r\n{\"")
			if k == key {
				return strings.trim(strings.join(parts[1:], ":"), " \t\r\n\"}")
			}
		}
	}
	return ""
}
