package yggdrasil

// Append-only JSONL journal (Yggdrasil's lightweight analog of Locode's
// event journal): one redacted JSON object per line in
// `<workspace>/.yggdrasil/journal.jsonl`, with a simple FNV-1a hash chain
// over the previous line so tampering/truncation is detectable. This is
// NOT full event sourcing — session snapshots remain the source of truth;
// the journal is an audit trail and a replay summary for /journal.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

journal_path :: proc(workspace: string) -> string {
	return path_join(workspace, ".yggdrasil", "journal.jsonl")
}

@(private = "file")
fnv1a_hex :: proc(s: string) -> string {
	h: u64 = 1469598103934665603
	for i in 0..<len(s) {
		h ~= u64(s[i])
		h *= 1099511628211
	}
	return fmt.aprintf("%016x", h)
}

journal_json_escape :: proc(s: string) -> string {
	b := strings.builder_make()
	for i in 0..<len(s) {
		c := s[i]
		switch c {
		case '"': strings.write_string(&b, "\\\"")
		case '\\': strings.write_string(&b, "\\\\")
		case '\n': strings.write_string(&b, "\\n")
		case '\r': strings.write_string(&b, "\\r")
		case '\t': strings.write_string(&b, "\\t")
		case:
			if c < 0x20 {
				fmt.sbprintf(&b, "\\u%04x", c)
			} else {
				strings.write_byte(&b, c)
			}
		}
	}
	return strings.to_string(b)
}

journal_append :: proc(workspace: string, kind: string, detail: string) {
	if len(workspace) == 0 {
		return
	}
	path := journal_path(workspace)
	dir := filepath.dir(path)
	_ = os.make_directory_all(dir)
	existing := ""
	prev_hash := "0000000000000000"
	if data, rerr := os.read_entire_file(path, context.temp_allocator); rerr == nil && len(data) > 0 {
		existing = string(data)
		trimmed := strings.trim_right(existing, "\r\n")
		if nl := strings.last_index_byte(trimmed, '\n'); nl >= 0 {
			prev_hash = fnv1a_hex(trimmed[nl + 1:])
		} else {
			prev_hash = fnv1a_hex(trimmed)
		}
	}
	detail_r := redact_secrets(detail)
	bb := strings.builder_make()
	strings.write_string(&bb, "{\"ts\":")
	fmt.sbprintf(&bb, "%d", now_ms())
	strings.write_string(&bb, ",\"kind\":\"")
	strings.write_string(&bb, journal_json_escape(kind))
	strings.write_string(&bb, "\",\"detail\":\"")
	strings.write_string(&bb, journal_json_escape(detail_r))
	strings.write_string(&bb, "\",\"prev\":\"")
	strings.write_string(&bb, prev_hash)
	strings.write_string(&bb, "\"}")
	body := strings.to_string(bb)
	line := strings.concatenate({body, "\n"})
	full := strings.concatenate({existing, line})
	_ = os.write_entire_file_from_bytes(path, transmute([]u8)full)
}

// Replays the journal into a human summary: event counts by kind, hash-chain
// integrity, and the most recent events.
journal_replay_summary :: proc(workspace: string) -> string {
	path := journal_path(workspace)
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil || len(data) == 0 {
		return fmt.aprintf("No journal yet at %s (events are recorded during agent runs).", path)
	}
	lines := strings.split_lines(strings.trim_right(string(data), "\r\n"), context.temp_allocator)
	counts := make(map[string]int)
	prev_hash := "0000000000000000"
	chain_ok := true
	for line in lines {
		if len(line) == 0 {
			continue
		}
		// integrity: each line's prev must equal hash of the previous line
		if idx := strings.index(line, "\"prev\":\""); idx >= 0 {
			stored := line[idx + 8:]
			if q := strings.index_byte(stored, '"'); q >= 0 {
				if stored[:q] != prev_hash {
					chain_ok = false
				}
			}
		}
		prev_hash = fnv1a_hex(line)
		kind := "?"
		if idx := strings.index(line, "\"kind\":\""); idx >= 0 {
			rest := line[idx + 8:]
			if q := strings.index_byte(rest, '"'); q >= 0 {
				kind = rest[:q]
			}
		}
		counts[kind] = counts[kind] + 1
	}
	b := strings.builder_make()
	fmt.sbprintf(&b, "Journal: %s\nEvents: %d · hash chain: %s\n", path, len(lines), chain_ok ? "OK" : "BROKEN")
	for k, v in counts {
		fmt.sbprintf(&b, "  %-16s %d\n", k, v)
	}
	fmt.sbprintf(&b, "Recent events:\n")
	start := max(0, len(lines) - 5)
	for li in start..<len(lines) {
		fmt.sbprintf(&b, "  %s\n", fit_text_journal(lines[li], 160))
	}
	return strings.to_string(b)
}

@(private = "file")
fit_text_journal :: proc(s: string, n: int) -> string {
	if len(s) <= n {
		return s
	}
	return strings.concatenate({s[:n], "…"})
}
