package yggdrasil

// RepoMap (Yggdrasil analog of Locode's repomap): a compact, token-budgeted
// symbol map of the workspace injected into the system prompt so the model
// knows what exists without spending turns listing files. Symbols are
// extracted with lightweight line scanners (no tree-sitter dependency);
// ranking prefers files whose symbols are mentioned in the current prompt.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

@(private = "file")
repomap_skip_dirs := []string{".git", "node_modules", "target", "llama", "dist", "build", ".venv", "__pycache__", ".yggdrasil", ".idea", ".vscode"}

@(private = "file")
repomap_exts := []string{".odin", ".rs", ".py", ".ts", ".tsx", ".js", ".jsx", ".go", ".c", ".h", ".cpp", ".cc", ".hpp", ".cs", ".java", ".rb", ".lua", ".zig"}

@(private = "file")
repomap_keywords := []string{
	"pub async fn", "pub fn", "async fn", "fn ",
	"func ", "def ", "class ", "struct ", "interface ", "enum ", "trait ",
	"type ", "impl ", "pub struct", "pub enum", "pub trait", "pub type",
	"export function", "export const", "export class", "function ", "const ",
	"public ", "private ", "func (",
}

@(private = "file")
Repomap_File :: struct {
	rel:     string,
	symbols: [dynamic]string,
	score:   int, // mentions in the focus text (prompt) — ranked first
}

@(private = "file")
repomap_has_ext :: proc(name: string) -> bool {
	lower := strings.to_lower(name, context.temp_allocator)
	for e in repomap_exts {
		if strings.has_suffix(lower, e) {
			return true
		}
	}
	return false
}

@(private = "file")
repomap_symbol_of_line :: proc(line: string) -> string {
	t := strings.trim_space(line)
	if len(t) == 0 || strings.has_prefix(t, "//") || strings.has_prefix(t, "#") {
		return ""
	}
	// Odin declarations: `name :: proc(...)`, `Name :: struct {`, `CONST :: ...`
	if idx := strings.index(t, "::"); idx > 0 {
		head := strings.trim_space(t[:idx])
		rest := strings.trim_space(t[idx + 2:])
		if strings.has_prefix(rest, "proc") || strings.has_prefix(rest, "struct") || strings.has_prefix(rest, "enum") || strings.has_prefix(rest, "union") {
			ok_id := len(head) > 0
			for i in 0..<len(head) {
				c := head[i]
				is_id := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_'
				if !is_id {
					ok_id = false
					break
				}
			}
			if ok_id && len(head) >= 2 {
				return head
			}
		}
	}
	lower := strings.to_lower(t, context.temp_allocator)
	for kw in repomap_keywords {
		if strings.has_prefix(lower, kw) {
			rest := strings.trim_space(t[len(kw):])
			// Function name is the first identifier (skip receiver lists).
			if strings.has_prefix(rest, "(") {
				if close := strings.index_byte(rest, ')'); close >= 0 {
					rest = strings.trim_space(rest[close + 1:])
				}
			}
			name := rest
			for i in 0..<len(rest) {
				c := rest[i]
				is_id := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '$'
				if !is_id {
					name = rest[:i]
					break
				}
				name = rest[:i + 1]
			}
			if len(name) >= 2 {
				return name
			}
			return ""
		}
	}
	return ""
}

@(private = "file")
repomap_walk :: proc(dir: string, rel: string, depth: int, out: ^[dynamic]Repomap_File, focus_lower: string) {
	if depth > 6 || len(out^) >= 400 {
		return
	}
	f, err := os.open(dir, {.Read})
	if err != nil {
		return
	}
	entries, derr := os.read_directory(f, 0, context.allocator)
	os.close(f)
	if derr != nil {
		return
	}
	for e in entries {
		if len(out^) >= 400 {
			return
		}
		if e.type == .Directory {
			skip := false
			for s in repomap_skip_dirs {
				if e.name == s {
					skip = true
					break
				}
			}
			if !skip {
				child_rel := len(rel) == 0 ? e.name : strings.concatenate({rel, "/", e.name})
				repomap_walk(strings.concatenate({dir, "/", e.name}), child_rel, depth + 1, out, focus_lower)
			}
		} else if e.type == .Regular && repomap_has_ext(e.name) {
			full := strings.concatenate({dir, "/", e.name})
			data, rerr := os.read_entire_file(full, context.temp_allocator)
			if rerr != nil || len(data) == 0 || len(data) > 300_000 || is_probably_binary(data) {
				continue
			}
			disp := len(rel) == 0 ? e.name : strings.concatenate({rel, "/", e.name})
			entry := Repomap_File{rel = disp}
			for line in rust_lines(string(data)) {
				if len(entry.symbols) >= 14 {
					break
				}
				if sym := repomap_symbol_of_line(line); len(sym) > 0 {
					dup := false
					for s in entry.symbols {
						if s == sym {
							dup = true
							break
						}
					}
					if !dup {
						append(&entry.symbols, sym)
					}
				}
			}
			if len(entry.symbols) == 0 {
				continue
			}
			// Rank: symbols (and file name) mentioned in the focus text.
			fl := strings.to_lower(disp, context.temp_allocator)
			if strings.contains(focus_lower, fl) {
				entry.score += 3
			}
			for s in entry.symbols {
				if strings.contains(focus_lower, strings.to_lower(s, context.temp_allocator)) {
					entry.score += 2
				}
			}
			append(out, entry)
		}
	}
}

// Builds a RepoMap string within budget_chars. focus_text (usually the
// user's prompt, may be "") boosts mentioning files. Returns "" for tiny
// workspaces (not worth the tokens).
build_repo_map :: proc(workspace: string, focus_text := "", budget_chars := 6000) -> string {
	files := make([dynamic]Repomap_File)
	repomap_walk(workspace, "", 0, &files, strings.to_lower(focus_text, context.temp_allocator))
	if len(files) < 8 {
		return ""
	}
	// insertion sort by score desc, then path (small N)
	for i in 1..<len(files) {
		for j := i; j > 0 && files[j].score > files[j - 1].score; j -= 1 {
			files[j], files[j - 1] = files[j - 1], files[j]
		}
	}
	b := strings.builder_make()
	fmt.sbprintf(&b, "RepoMap (%d files with symbols; top entries first):\n", len(files))
	for entry in files {
		line := fmt.tprintf("%s: %s\n", entry.rel, strings.join(entry.symbols[:], ", "))
		if len(b.buf) + len(line) > budget_chars {
			strings.write_string(&b, "... (repomap truncated)\n")
			break
		}
		strings.write_string(&b, line)
	}
	return strings.to_string(b)
}

// Referenced to keep filepath import anchored.
@(private = "file")
repomap_path_dir :: proc(p: string) -> string {
	d, _ := filepath.abs(p)
	return d
}
