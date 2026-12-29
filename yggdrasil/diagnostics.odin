package yggdrasil

// Metrics recording + redacted diagnostics bundles (Yggdrasil analog of
// Locode's desktop_store metrics/diagnostics): per-turn token/tool metrics
// appended as JSONL, and a /diagnostics bundle (JSON + Markdown) capturing
// versions, hardware, provider/model, engine assessment, journal summary
// and recent stats — scrubbed through redact_secrets before writing.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

yggdrasil_home_dir :: proc() -> string {
	if home, ok := home_dir(); ok && len(home) > 0 {
		return path_join(home, ".yggdrasil")
	}
	return ".yggdrasil"
}

metrics_path :: proc() -> string {
	return path_join(yggdrasil_home_dir(), "metrics.jsonl")
}

Turn_Metric :: struct {
	ts:                 u64,
	provider:           string,
	model:              string,
	prompt_tokens:      u64,
	completion_tokens:  u64,
	tool_calls:         u64,
	duration_ms:        u64,
	estimated_cost_usd: f64,
	ok:                 bool,
}

record_turn_metric :: proc(m: Turn_Metric) {
	path := metrics_path()
	_ = os.make_directory_all(filepath.dir(path))
	lb := strings.builder_make()
	strings.write_string(&lb, "{\"ts\":")
	fmt.sbprintf(&lb, "%d", m.ts)
	strings.write_string(&lb, ",\"provider\":\"")
	strings.write_string(&lb, journal_json_escape(m.provider))
	strings.write_string(&lb, "\",\"model\":\"")
	strings.write_string(&lb, journal_json_escape(m.model))
	fmt.sbprintf(&lb, "\",\"prompt_tokens\":%d,\"completion_tokens\":%d,\"tool_calls\":%d,\"duration_ms\":%d,\"cost_usd\":%.6f,\"ok\":%v}\n",
		m.prompt_tokens, m.completion_tokens, m.tool_calls, m.duration_ms, m.estimated_cost_usd, m.ok)
	line := strings.to_string(lb)
	existing := ""
	if data, rerr := os.read_entire_file(path, context.temp_allocator); rerr == nil {
		existing = string(data)
	}
	// Bound growth: keep the last ~1 MB.
	full := strings.concatenate({existing, line})
	if len(full) > 1_000_000 {
		full = full[len(full) - 1_000_000:]
	}
	_ = os.write_entire_file_from_bytes(path, transmute([]u8)full)
}

Diagnostics_Input :: struct {
	workspace:     string,
	provider_name: string,
	model:         string,
	stats_text:    string, // free-form /stats output, redacted on write
	extra_notes:   string,
}

// Writes <home>/.yggdrasil/diagnostics/diagnostics-<ts>.{json,md} and
// returns their paths.
write_diagnostics_bundle :: proc(inp: Diagnostics_Input) -> (json_path: string, md_path: string, err: string) {
	home := yggdrasil_home_dir()
	dir := path_join(home, "diagnostics")
	if merr := os.make_directory_all(dir); merr != nil {
		return "", "", fmt.aprintf("cannot create diagnostics dir: %v", merr)
	}
	ts := now_ms()
	hw := detect_hardware()
	engine := select_inference_engine(inp.workspace)
	stats_r := redact_secrets(inp.stats_text)
	notes_r := redact_secrets(inp.extra_notes)
	journal_sum := redact_secrets(journal_replay_summary(inp.workspace))
	verify_cmd := detect_verify_command(inp.workspace)

	json_path = path_join(dir, fmt.aprintf("diagnostics-%d.json", ts))
	md_path = path_join(dir, fmt.aprintf("diagnostics-%d.md", ts))

	jb := strings.builder_make()
	strings.write_string(&jb, "{\n")
	fmt.sbprintf(&jb, "  \"yggdrasil_version\": \"%s\",\n", YGGDRASIL_VERSION)
	fmt.sbprintf(&jb, "  \"ts\": %d,\n", ts)
	fmt.sbprintf(&jb, "  \"os\": \"%s/%s\",\n", ODIN_OS, ODIN_ARCH)
	fmt.sbprintf(&jb, "  \"workspace\": \"%s\",\n", journal_json_escape(inp.workspace))
	fmt.sbprintf(&jb, "  \"provider\": \"%s\",\n", journal_json_escape(inp.provider_name))
	fmt.sbprintf(&jb, "  \"model\": \"%s\",\n", journal_json_escape(inp.model))
	fmt.sbprintf(&jb, "  \"cpu\": \"%s (%d cores)\",\n", journal_json_escape(hw.cpu_name), hw.cpu_cores)
	fmt.sbprintf(&jb, "  \"ram_total\": %d,\n", hw.total_ram)
	fmt.sbprintf(&jb, "  \"gpu\": \"%s\",\n", journal_json_escape(hw.gpu_name))
	fmt.sbprintf(&jb, "  \"vram_total\": %d,\n", hw.vram_total)
	fmt.sbprintf(&jb, "  \"detected_verify_command\": \"%s\",\n", journal_json_escape(verify_cmd))
	fmt.sbprintf(&jb, "  \"engine\": {\"name\": \"%s\", \"detail\": \"%s\", \"available\": %v},\n",
		journal_json_escape(engine.name), journal_json_escape(engine.detail), engine.available)
	fmt.sbprintf(&jb, "  \"stats\": \"%s\",\n", journal_json_escape(stats_r))
	fmt.sbprintf(&jb, "  \"notes\": \"%s\",\n", journal_json_escape(notes_r))
	fmt.sbprintf(&jb, "  \"journal_summary\": \"%s\"\n", journal_json_escape(journal_sum))
	fmt.sbprintf(&jb, "}\n")
	if werr := os.write_entire_file_from_bytes(json_path, transmute([]u8)strings.to_string(jb)); werr != nil {
		return "", "", fmt.aprintf("cannot write %s: %v", json_path, werr)
	}

	mb := strings.builder_make()
	fmt.sbprintf(&mb, "# Yggdrasil diagnostics (%d)\n\n", ts)
	fmt.sbprintf(&mb, "- Version: %s (%s/%s)\n", YGGDRASIL_VERSION, ODIN_OS, ODIN_ARCH)
	fmt.sbprintf(&mb, "- Workspace: %s\n", inp.workspace)
	fmt.sbprintf(&mb, "- Provider/model: %s / %s\n", inp.provider_name, inp.model)
	fmt.sbprintf(&mb, "- CPU: %s (%d cores) · RAM %s\n", hw.cpu_name, hw.cpu_cores, fmt_bytes(hw.total_ram))
	fmt.sbprintf(&mb, "- GPU: %s (%s VRAM)\n", hw.gpu_name, fmt_bytes(hw.vram_total))
	fmt.sbprintf(&mb, "- Engine: %s — %s (available: %v)\n", engine.name, engine.detail, engine.available)
	fmt.sbprintf(&mb, "- Detected verify command: %s\n\n", verify_cmd)
	if len(stats_r) > 0 {
		fmt.sbprintf(&mb, "## Stats\n\n```\n%s\n```\n\n", stats_r)
	}
	if len(notes_r) > 0 {
		fmt.sbprintf(&mb, "## Notes\n\n%s\n\n", notes_r)
	}
	fmt.sbprintf(&mb, "## Journal\n\n```\n%s\n```\n", journal_sum)
	if werr := os.write_entire_file_from_bytes(md_path, transmute([]u8)strings.to_string(mb)); werr != nil {
		return json_path, "", fmt.aprintf("cannot write %s: %v", md_path, werr)
	}
	return json_path, md_path, ""
}
