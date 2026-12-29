package yggdrasil

// Built-in tool implementations and their JSON schemas.
// Port of `crates/yggdrasil-core/src/tools/{index,file_ops,search,terminal,web,subagent,semantic_search}.rs`
// (pragmatic single-file implementation; syntax-aware edit engine simplified to
// exact / CRLF-normalized matching and keyword-based semantic search).

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

// ---------- Tool context ----------

Confirm_Callback :: #type proc(ctx: rawptr, prompt: string) -> bool
File_Change_Callback :: #type proc(ctx: rawptr, path, before, after: string)
Delegate_Callback :: #type proc(ctx: rawptr, role, prompt: string, max_steps: int) -> (string, bool)
Question_Callback :: #type proc(ctx: rawptr, prompt: string) -> (string, bool)

Tool_Context :: struct {
	workspace:               string,
	allow_outside_workspace: bool,
	allow_network:           bool,
	auto_approve:            bool,
	confirm:                 Confirm_Callback,
	confirm_ctx:             rawptr,
	on_file_change:          File_Change_Callback,
	on_file_change_ctx:      rawptr,
	delegate:                Delegate_Callback,
	delegate_ctx:            rawptr,
	question:                Question_Callback,
	question_ctx:            rawptr,
	mcp:                     ^Mcp_Manager,
	command_timeout_ms:      u64,
}

// ---------- Schema helpers ----------

new_prop :: proc(v: Tool_Parameter_Property) -> ^Tool_Parameter_Property {
	p := new(Tool_Parameter_Property)
	p^ = v
	return p
}

@(private = "file")
prop_str :: proc(desc: string) -> Tool_Parameter_Property {
	return Tool_Parameter_Property{param_type = "string", description = desc}
}

@(private = "file")
prop_num :: proc(desc: string) -> Tool_Parameter_Property {
	return Tool_Parameter_Property{param_type = "number", description = desc}
}

@(private = "file")
prop_bool :: proc(desc: string) -> Tool_Parameter_Property {
	return Tool_Parameter_Property{param_type = "boolean", description = desc}
}

@(private = "file")
prop_array_of_string :: proc(desc: string) -> Tool_Parameter_Property {
	return Tool_Parameter_Property{
		param_type  = "array",
		description = desc,
		items       = new_prop(Tool_Parameter_Property{param_type = "string"}),
	}
}

@(private = "file")
schema_of :: proc(name, description: string, props: map[string]Tool_Parameter_Property, required: []string = nil) -> Tool_Definition_Schema {
	s := Tool_Definition_Schema{
		name        = name,
		description = description,
		parameters  = Tool_Parameters{schema_type = "object", properties = props},
	}
	if len(required) > 0 {
		req := make([]string, len(required))
		copy(req, required)
		s.parameters.required = req
	}
	return s
}

// Returns the 12 canonical built-in tool schemas in deterministic order.
canonical_tool_schemas :: proc() -> []Tool_Definition_Schema {
	out := make([dynamic]Tool_Definition_Schema)

	p := make(map[string]Tool_Parameter_Property)
	p["path"] = prop_str("Path to the file to read (relative to workspace or absolute)")
	p["start_line"] = prop_num("Optional start line number (1-indexed, inclusive)")
	p["end_line"] = prop_num("Optional end line number (1-indexed, inclusive)")
	p["outline"] = prop_bool("If true, returns a structural outline of function/class/export signatures with their line numbers.")
	append(&out, schema_of("view_file",
		"View the contents of a file with line numbers. By default shows the whole file (up to 600 lines) or specify start_line and end_line. For large files (>800 lines), use outline=true or use search_code to locate the exact functions or lines needed.",
		p, []string{"path"}))

	p = make(map[string]Tool_Parameter_Property)
	p["paths"] = prop_array_of_string("Array of existing file paths (relative to workspace or absolute)")
	p["max_lines_per_file"] = prop_num("Maximum lines to read per file (default: 200)")
	append(&out, schema_of("batch_read_files",
		"Inspect multiple files in a single tool call to understand architecture or dependencies without wasting individual turns.",
		p, []string{"paths"}))

	p = make(map[string]Tool_Parameter_Property)
	p["path"] = prop_str("Path of the file to write")
	p["content"] = prop_str("The complete content to write")
	append(&out, schema_of("write_file",
		"Create a new file or completely overwrite an existing file with the provided content.", p, []string{"path", "content"}))

	p = make(map[string]Tool_Parameter_Property)
	p["path"] = prop_str("Path to the file to edit")
	p["target_content"] = prop_str("The exact string/block of code to find and replace")
	p["replacement_content"] = prop_str("The new string/block of code to insert")
	append(&out, schema_of("edit_file",
		"Perform a precise search-and-replace edit on an existing file. Provide exact target_content to be replaced and replacement_content.",
		p, []string{"path", "target_content", "replacement_content"}))

	p = make(map[string]Tool_Parameter_Property)
	hunk_props := make(map[string]Tool_Parameter_Property)
	hunk_props["target_content"] = prop_str("Exact text or hunk to replace")
	hunk_props["replacement_content"] = prop_str("Replacement text")
	hunk_required := make([]string, 2)
	hunk_required[0] = "target_content"
	hunk_required[1] = "replacement_content"
	p["files"] = Tool_Parameter_Property{
		param_type  = "array",
		description = "List of files to edit with their corresponding replacement hunks.",
		items = new_prop(Tool_Parameter_Property{
			param_type = "object",
			properties = hunk_props,
			required   = hunk_required,
		}),
	}
	p["edits"] = prop_array_of_string("Alternative flat list of edits across files.")
	p["path"] = prop_str("Convenience path when editing multiple hunks within a single file.")
	p["validate_syntax"] = prop_bool("If true, verifies candidate syntax in-memory before writing.")
	p["validateSyntax"] = prop_bool("Alias for validate_syntax")
	append(&out, schema_of("multi_edit_file",
		"Perform atomic, multi-hunk or multi-file edits across one or more files. All edits are validated and computed in-memory first; if any hunk fails to match, zero changes are written.",
		p))

	p = make(map[string]Tool_Parameter_Property)
	p["path"] = prop_str(`Relative path of directory to list (default: ".")`)
	p["depth"] = prop_num("Maximum depth of recursion (default: 2)")
	append(&out, schema_of("list_dir",
		"List files and directories in the workspace. Supports recursive listing with max_depth (default: 2). Respects .gitignore.",
		p))

	p = make(map[string]Tool_Parameter_Property)
	p["pattern"] = prop_str("Text string or regex pattern to search for")
	p["path"] = prop_str("Subdirectory or specific file pattern to limit search (optional)")
	append(&out, schema_of("search_code",
		"Search for text or regex patterns across the workspace using ripgrep (or fallback). Respects .gitignore.",
		p, []string{"pattern"}))

	p = make(map[string]Tool_Parameter_Property)
	p["query"] = prop_str("Natural-language search query")
	p["path_prefix"] = prop_str("Optional path prefix to limit search")
	p["limit"] = prop_num("Maximum number of results (default: 10)")
	append(&out, schema_of("semantic_search",
		"Search the workspace by keywords/concepts and return the most relevant file snippets.", p, []string{"query"}))

	p = make(map[string]Tool_Parameter_Property)
	p["command"] = prop_str("Shell command to execute")
	p["cwd"] = prop_str("Working directory (relative to workspace or absolute)")
	p["shell"] = prop_str("Shell override")
	p["timeout"] = prop_num("Timeout in milliseconds")
	p["background"] = prop_bool("If true, start the command detached and return immediately with its pid and output log path (for dev servers and long-running processes)")
	append(&out, schema_of("run_command",
		"Execute a shell command in the workspace and return its stdout/stderr and exit code.", p, []string{"command"}))

	p = make(map[string]Tool_Parameter_Property)
	p["url"] = prop_str("URL to fetch")
	append(&out, schema_of("fetch_web", "Fetch a URL and return its content as plain text.", p, []string{"url"}))

	p = make(map[string]Tool_Parameter_Property)
	p["query"] = prop_str("Search query")
	append(&out, schema_of("search_web", "Search the web and return titles, URLs and snippets.", p, []string{"query"}))

	p = make(map[string]Tool_Parameter_Property)
	role_enums := make([]string, 3)
	role_enums[0] = "explorer"
	role_enums[1] = "architect"
	role_enums[2] = "verifier"
	p["role"] = Tool_Parameter_Property{
		param_type  = "string",
		description = "Subagent role",
		enum_values = role_enums,
	}
	p["prompt"] = prop_str("Task prompt for the subagent")
	p["maxSteps"] = prop_num("Maximum number of agent steps (optional)")
	append(&out, schema_of("delegate_task",
		"Delegate a scoped task to a specialized subagent and return its summary.", p, []string{"role", "prompt"}))

	p = make(map[string]Tool_Parameter_Property)
	p["pattern"] = prop_str("Glob pattern such as **/*.ts or src/**/*.odin")
	p["path"] = prop_str("Optional subdirectory to search under (default: workspace root)")
	p["hidden"] = prop_bool("Include hidden files/directories (default false)")
	p["limit"] = prop_num("Maximum results (default 100)")
	append(&out, schema_of("glob",
		"Find files by glob pattern. Supports ** for any depth and * within a path segment.", p, []string{"pattern"}))

	p = make(map[string]Tool_Parameter_Property)
	p["patchText"] = prop_str("Patch in *** Begin Patch / *** Add File: / *** Update File: / *** Delete File: / *** End Patch format, with '+' added lines, '-' removed lines and ' ' context lines inside @@ hunks")
	append(&out, schema_of("apply_patch",
		"Apply a multi-file patch. Use *** Add File: with '+' lines to create, *** Update File: with @@ hunks of context/'-'/'+' lines to edit (optionally followed by *** Move to: <path>), and *** Delete File: to remove. All hunks are validated in memory before any file is written.", p, []string{"patchText"}))

	p = make(map[string]Tool_Parameter_Property)
	todo_item_props := make(map[string]Tool_Parameter_Property)
	todo_item_props["content"] = prop_str("Todo text")
	status_enums := make([]string, 4)
	status_enums[0] = "pending"
	status_enums[1] = "in_progress"
	status_enums[2] = "completed"
	status_enums[3] = "cancelled"
	todo_item_props["status"] = Tool_Parameter_Property{param_type = "string", description = "pending | in_progress | completed | cancelled", enum_values = status_enums}
	prio_enums := make([]string, 3)
	prio_enums[0] = "low"
	prio_enums[1] = "medium"
	prio_enums[2] = "high"
	todo_item_props["priority"] = Tool_Parameter_Property{param_type = "string", description = "low | medium | high", enum_values = prio_enums}
	todo_required := make([]string, 2)
	todo_required[0] = "content"
	todo_required[1] = "status"
	p["todos"] = Tool_Parameter_Property{
		param_type  = "array",
		description = "The complete updated todo list (replaces the previous list)",
		items = new_prop(Tool_Parameter_Property{param_type = "object", properties = todo_item_props, required = todo_required}),
	}
	append(&out, schema_of("todowrite",
		"Replace the session todo list. Always send the complete list; mark exactly one item in_progress while working on it.", p, []string{"todos"}))

	p = make(map[string]Tool_Parameter_Property)
	append(&out, schema_of("todoread",
		"Read the current session todo list.", p))

	p = make(map[string]Tool_Parameter_Property)
	q_item_props := make(map[string]Tool_Parameter_Property)
	q_item_props["question"] = prop_str("The question to ask the user")
	q_item_props["header"] = prop_str("Short label for the question")
	q_item_props["options"] = Tool_Parameter_Property{param_type = "array", description = "Suggested choices (the user can still answer freely)", items = new_prop(Tool_Parameter_Property{param_type = "string"})}
	q_item_props["multiple"] = prop_bool("Allow multiple answers (comma-separated)")
	q_required := make([]string, 1)
	q_required[0] = "question"
	p["questions"] = Tool_Parameter_Property{
		param_type  = "array",
		description = "Questions to ask the user",
		items = new_prop(Tool_Parameter_Property{param_type = "object", properties = q_item_props, required = q_required}),
	}
	append(&out, schema_of("question",
		"Ask the user one or more questions and wait for their free-text answer. Use when a decision is genuinely theirs (trade-offs, ambiguity, approval of direction).", p, []string{"questions"}))

	p = make(map[string]Tool_Parameter_Property)
	p["name"] = prop_str("Skill id to load, or \"list\" to list available skills")
	append(&out, schema_of("skill",
		"Load a skill's SKILL.md instructions into the conversation. Skill ids come from .opencode/skills, ~/.config/opencode/skills, ~/.agents/skills, or ~/.yggdrasil/skills.", p, []string{"name"}))

	return out[:]
}

// Reads a tool argument as a string.
tool_arg_string :: proc(args: map[string]json.Value, key: string) -> (string, bool) {
	v, ok := args[key]
	if !ok {
		return "", false
	}
	return json_value_as_string(v)
}

// Reads a tool argument as an integer.
tool_arg_int :: proc(args: map[string]json.Value, key: string) -> (i64, bool) {
	v, ok := args[key]
	if !ok {
		return 0, false
	}
	return json_value_as_i64(v)
}

// Reads a tool argument as a float.
tool_arg_f64 :: proc(args: map[string]json.Value, key: string) -> (f64, bool) {
	v, ok := args[key]
	if !ok {
		return 0, false
	}
	return json_value_as_f64(v)
}

// Reads a tool argument as a bool.
tool_arg_bool :: proc(args: map[string]json.Value, key: string) -> (bool, bool) {
	v, ok := args[key]
	if !ok {
		return false, false
	}
	return json_value_as_bool(v)
}

// ---------- Path helpers ----------

path_is_within :: proc(workspace, path: string) -> bool {
	ws := strings.to_lower(strings.trim_right(workspace, "/\\"), context.temp_allocator)
	ws_clean, _ := filepath.clean(ws)
	ws = strings.to_lower(ws_clean, context.temp_allocator)
	p := strings.to_lower(path, context.temp_allocator)
	p_clean, _ := filepath.clean(p)
	p = strings.to_lower(p_clean, context.temp_allocator)
	if p == ws {
		return true
	}
	if len(p) > len(ws) && strings.has_prefix(p, ws) {
		c := p[len(ws)]
		return c == '/' || c == '\\'
	}
	return false
}

// Resolves a user/tool path against the workspace and enforces containment.
resolve_tool_path :: proc(ctx: ^Tool_Context, raw: string) -> (string, bool) {
	ws, werr := filepath.abs(ctx.workspace)
	if werr != nil {
		ws = ctx.workspace
	}
	ws_clean, _ := filepath.clean(ws)
	ws = ws_clean
	candidate := raw
	if !filepath.is_abs(raw) {
		joined, jerr := filepath.join([]string{ws, raw})
		if jerr != nil {
			return "", false
		}
		candidate = joined
	}
	abs, aerr := filepath.abs(candidate)
	if aerr != nil {
		abs = candidate
	}
	clean, _ := filepath.clean(abs)
	if !ctx.allow_outside_workspace && !path_is_within_real(ws, clean) {
		return clean, false
	}
	return clean, true
}

// ---------- File helpers ----------

@(private = "file")
split_display_lines :: proc(content: string) -> []string {
	lines := rust_lines(content)
	out := make([]string, len(lines))
	for l, i in lines {
		out[i] = strings.trim_right(l, "\r")
	}
	return out
}

@(private = "file")
numbered_slice :: proc(lines: []string, start_line, end_line: int) -> string {
	b := strings.builder_make()
	from := max(start_line, 1) - 1
	to := min(end_line, len(lines))
	for i := from; i < to; i += 1 {
		fmt.sbprintf(&b, "%4d | %s\n", i + 1, lines[i])
	}
	return strings.to_string(b)
}

@(private = "file")
outline_lines :: proc(lines: []string) -> string {
	prefixes := []string{
		"fn ", "pub fn ", "pub async fn ", "async fn ", "func ", "function ", "def ", "async def ",
		"class ", "struct ", "pub struct ", "enum ", "pub enum ", "impl ", "interface ", "trait ",
		"pub trait ", "type ", "export ", "proc ", "pub proc ", "const ", "pub const ", "static ",
		"module ", "namespace ", "union ", "pub union ",
	}
	b := strings.builder_make()
	count := 0
	for line, i in lines {
		t := strings.trim_left_space(line)
		matched := false
		for p in prefixes {
			if strings.has_prefix(t, p) && (len(t) == len(p) || t[len(p)] != '=') {
				matched = true
				break
			}
		}
		if matched {
			fmt.sbprintf(&b, "%4d | %s\n", i + 1, strings.trim_right_space(line))
			count += 1
			if count >= 200 {
				strings.write_string(&b, "... (outline truncated)\n")
				break
			}
		}
	}
	if count == 0 {
		return "(no outline entries found)"
	}
	return strings.to_string(b)
}

tool_view_file :: proc(ctx: ^Tool_Context, args: map[string]json.Value) -> (string, bool) {
	raw, ok := tool_arg_string(args, "path")
	if !ok || len(strings.trim_space(raw)) == 0 {
		return "view_file: missing required argument 'path'", true
	}
	path, inside := resolve_tool_path(ctx, raw)
	if !inside {
		return fmt.aprintf("view_file: path is outside the workspace: %s", raw), true
	}
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return fmt.aprintf("view_file: cannot read %s: %v", raw, err), true
	}
	if len(data) == 0 {
		return fmt.aprintf("(file %s is empty)", raw), false
	}
	// Reject obvious binary files.
	probe := min(len(data), 1024)
	for i := 0; i < probe; i += 1 {
		if data[i] == 0 {
			return fmt.aprintf("view_file: %s appears to be a binary file (%d bytes)", raw, len(data)), true
		}
	}
	lines := split_display_lines(string(data))
	use_outline, _ := tool_arg_bool(args, "outline")
	if use_outline {
		return outline_lines(lines), false
	}
	start_line := 1
	end_line := len(lines)
	if s, ok_s := tool_arg_int(args, "start_line"); ok_s && s > 0 {
		start_line = int(s)
	}
	if e, ok_e := tool_arg_int(args, "end_line"); ok_e && e > 0 {
		end_line = int(e)
	}
	if start_line == 1 && end_line == len(lines) && len(lines) > 600 {
		end_line = 600
	}
	if end_line - start_line + 1 > 1200 {
		end_line = start_line + 1199
	}
	if start_line > len(lines) {
		return fmt.aprintf("view_file: start_line %d is beyond end of file (%d lines)", start_line, len(lines)), true
	}
	if end_line < start_line {
		end_line = start_line
	}
	out := numbered_slice(lines, start_line, end_line)
	if end_line < len(lines) {
		out = fmt.aprintf("%s\n... (%d more lines; file has %d lines total)", out, len(lines) - end_line, len(lines))
	}
	return out, false
}

tool_batch_read_files :: proc(ctx: ^Tool_Context, args: map[string]json.Value) -> (string, bool) {
	paths_val, ok := args["paths"]
	if !ok {
		return "batch_read_files: missing required argument 'paths'", true
	}
	paths, ok_a := json_value_as_array(paths_val)
	if !ok_a {
		return "batch_read_files: 'paths' must be an array of strings", true
	}
	max_lines := 200
	if n, ok_n := tool_arg_int(args, "max_lines_per_file"); ok_n && n > 0 {
		max_lines = int(n)
	}
	b := strings.builder_make()
	total := 0
	for pv in paths {
		p, ok_s := json_value_as_string(pv)
		if !ok_s {
			continue
		}
		if total > 60000 {
			strings.write_string(&b, "\n... (batch output truncated)\n")
			break
		}
		path, inside := resolve_tool_path(ctx, p)
		if !inside {
			fmt.sbprintf(&b, "\n=== %s ===\nERROR: path is outside the workspace\n", p)
			continue
		}
		data, err := os.read_entire_file(path, context.allocator)
		if err != nil {
			fmt.sbprintf(&b, "\n=== %s ===\nERROR: cannot read file: %v\n", p, err)
			continue
		}
		lines := split_display_lines(string(data))
		end := min(len(lines), max_lines)
		fmt.sbprintf(&b, "\n=== %s (%d lines) ===\n", p, len(lines))
		strings.write_string(&b, numbered_slice(lines, 1, end))
		if end < len(lines) {
			fmt.sbprintf(&b, "... (%d more lines)\n", len(lines) - end)
		}
		total += len(data)
	}
	if len(b.buf) == 0 {
		return "(no valid paths provided)", true
	}
	return strings.to_string(b), false
}

tool_write_file :: proc(ctx: ^Tool_Context, args: map[string]json.Value) -> (string, bool) {
	raw, ok_p := tool_arg_string(args, "path")
	content, ok_c := tool_arg_string(args, "content")
	if !ok_p || len(strings.trim_space(raw)) == 0 {
		return "write_file: missing required argument 'path'", true
	}
	if !ok_c {
		return "write_file: missing required argument 'content'", true
	}
	path, inside := resolve_tool_path(ctx, raw)
	if !inside {
		return fmt.aprintf("write_file: path is outside the workspace: %s", raw), true
	}
	before := ""
	existed := false
	if old, err := os.read_entire_file(path, context.allocator); err == nil {
		before = string(old)
		existed = true
	}
	parent := filepath.dir(path)
	if len(parent) > 0 {
		_ = os.mkdir_all(parent)
	}
	werr := os.write_entire_file(path, transmute([]u8)content)
	if werr != nil {
		return fmt.aprintf("write_file: cannot write %s: %v", raw, werr), true
	}
	if ctx.on_file_change != nil {
		ctx.on_file_change(ctx.on_file_change_ctx, path, before, content)
	}
	if existed {
		return fmt.aprintf("Successfully overwrote %s (%d bytes)", raw, len(content)), false
	}
	return fmt.aprintf("Successfully created %s (%d bytes)", raw, len(content)), false
}

@(private = "file")
normalize_newlines :: proc(s: string) -> string {
	out, _ := strings.replace_all(s, "\r\n", "\n")
	return out
}

@(private = "file")
replace_first :: proc(content, target, replacement: string) -> (string, bool) {
	idx := strings.index(content, target)
	if idx < 0 {
		return content, false
	}
	b := strings.builder_make()
	strings.write_string(&b, content[:idx])
	strings.write_string(&b, replacement)
	strings.write_string(&b, content[idx + len(target):])
	return strings.to_string(b), true
}

@(private = "file")
compute_edit :: proc(content, target, replacement: string) -> (string, bool) {
	if len(target) == 0 {
		return content, false
	}
	if res, ok := replace_first(content, target, replacement); ok {
		return res, true
	}
	// CRLF-normalized fallback.
	norm_content := normalize_newlines(content)
	norm_target := normalize_newlines(target)
	norm_repl := normalize_newlines(replacement)
	if res, ok := replace_first(norm_content, norm_target, norm_repl); ok {
		return res, true
	}
	// Leading/trailing whitespace-trimmed target fallback.
	trimmed_target := strings.trim_space(norm_target)
	if len(trimmed_target) > 0 && trimmed_target != norm_target {
		if res, ok := replace_first(norm_content, trimmed_target, strings.trim_space(norm_repl)); ok {
			return res, true
		}
	}
	return content, false
}

tool_edit_file :: proc(ctx: ^Tool_Context, args: map[string]json.Value) -> (string, bool) {
	raw, ok_p := tool_arg_string(args, "path")
	target, ok_t := tool_arg_string(args, "target_content")
	replacement, ok_r := tool_arg_string(args, "replacement_content")
	if !ok_p || len(strings.trim_space(raw)) == 0 {
		return "edit_file: missing required argument 'path'", true
	}
	if !ok_t || !ok_r {
		return "edit_file: missing required arguments 'target_content' and 'replacement_content'", true
	}
	path, inside := resolve_tool_path(ctx, raw)
	if !inside {
		return fmt.aprintf("edit_file: path is outside the workspace: %s", raw), true
	}
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return fmt.aprintf("edit_file: cannot read %s: %v", raw, err), true
	}
	before := string(data)
	after, matched := compute_edit(before, target, replacement)
	if !matched {
		return fmt.aprintf("edit_file: target_content not found in %s. Read the file again and provide the exact text to replace.", raw), true
	}
	werr := os.write_entire_file(path, transmute([]u8)after)
	if werr != nil {
		return fmt.aprintf("edit_file: cannot write %s: %v", raw, werr), true
	}
	if ctx.on_file_change != nil {
		ctx.on_file_change(ctx.on_file_change_ctx, path, before, after)
	}
	return fmt.aprintf("Successfully edited %s", raw), false
}

@(private = "file")
Edit_Hunk :: struct {
	path:        string,
	target:      string,
	replacement: string,
}

tool_multi_edit_file :: proc(ctx: ^Tool_Context, args: map[string]json.Value) -> (string, bool) {
	hunks := make([dynamic]Edit_Hunk)
	default_path := ""
	if p, ok := tool_arg_string(args, "path"); ok {
		default_path = p
	}

	// Shape A: files: [{path, edits: [{target_content, replacement_content}]}]
	if fv, ok := args["files"]; ok {
		if files, ok_a := json_value_as_array(fv); ok_a {
			for f in files {
				fp, _ := json_get_string(f, "path")
				if len(fp) == 0 {
					continue
				}
				if ev, has := json_get(f, "edits"); has {
					if edits, ok_e := json_value_as_array(ev); ok_e {
						for e in edits {
							t, _ := json_get_string(e, "target_content")
							r, _ := json_get_string(e, "replacement_content")
							append(&hunks, Edit_Hunk{path = fp, target = t, replacement = r})
						}
					}
				}
			}
		}
	}
	// Shape B: edits: [{path?, target_content, replacement_content}]
	if ev, ok := args["edits"]; ok {
		if edits, ok_a := json_value_as_array(ev); ok_a {
			for e in edits {
				t, _ := json_get_string(e, "target_content")
				r, _ := json_get_string(e, "replacement_content")
				p, has_p := json_get_string(e, "path")
				if !has_p || len(p) == 0 {
					p = default_path
				}
				if len(t) == 0 && len(r) == 0 {
					continue
				}
				append(&hunks, Edit_Hunk{path = p, target = t, replacement = r})
			}
		}
	}
	if len(hunks) == 0 {
		return "multi_edit_file: no edits provided (expected 'files' or 'edits')", true
	}

	// Compute all edits in memory first (atomic rollback guarantee).
	originals := make(map[string]string)
	results := make(map[string]string)
	order := make([dynamic]string)
	for h in hunks {
		if len(h.path) == 0 {
			return "multi_edit_file: an edit is missing its 'path'", true
		}
		path, inside := resolve_tool_path(ctx, h.path)
		if !inside {
			return fmt.aprintf("multi_edit_file: path is outside the workspace: %s", h.path), true
		}
		current, seen := results[path]
		if !seen {
			data, err := os.read_entire_file(path, context.allocator)
			if err != nil {
				return fmt.aprintf("multi_edit_file: cannot read %s: %v", h.path, err), true
			}
			current = string(data)
			originals[path] = current
			append(&order, path)
		}
		next, matched := compute_edit(current, h.target, h.replacement)
		if !matched {
			return fmt.aprintf("multi_edit_file: hunk not found in %s: %s... (no changes applied)", h.path, first_chars(h.target, 60)), true
		}
		results[path] = next
	}

	for path in order {
		after := results[path]
		before := originals[path]
		if after == before {
			continue
		}
		werr := os.write_entire_file(path, transmute([]u8)after)
		if werr != nil {
			return fmt.aprintf("multi_edit_file: cannot write %s: %v", path, werr), true
		}
		if ctx.on_file_change != nil {
			ctx.on_file_change(ctx.on_file_change_ctx, path, before, after)
		}
	}
	return fmt.aprintf("Successfully applied %d edit(s) across %d file(s)", len(hunks), len(order)), false
}

@(private = "file")
first_chars :: proc(s: string, n: int) -> string {
	if len(s) <= n {
		return s
	}
	return s[:n]
}

@(private = "file")
skip_dir_names := []string{".git", "node_modules", "target", "__pycache__", ".venv", "venv", "dist", "build", ".next", ".idea", ".cache"}

@(private = "file")
collect_entries :: proc(dir: string, rel: string, depth: int, max_depth: int, b: ^strings.Builder) {
	f, err := os.open(dir, {.Read})
	if err != nil {
		return
	}
	defer os.close(f)
	entries, derr := os.read_directory(f, 0, context.allocator)
	if derr != nil {
		return
	}
	// Sort names for deterministic output.
	names := make([]string, len(entries))
	is_dir := make([]bool, len(entries))
	for e, i in entries {
		names[i] = e.name
		is_dir[i] = e.type == .Directory
	}
	for i := 1; i < len(names); i += 1 {
		for j := i; j > 0 && names[j] < names[j - 1]; j -= 1 {
			names[j], names[j - 1] = names[j - 1], names[j]
			is_dir[j], is_dir[j - 1] = is_dir[j - 1], is_dir[j]
		}
	}
	indent := strings.builder_make()
	for _ in 0..<depth {
		strings.write_string(&indent, "  ")
	}
	indent_str := strings.to_string(indent)
	for name, i in names {
		if is_dir[i] {
			skip := false
			for s in skip_dir_names {
				if name == s {
					skip = true
					break
				}
			}
			if skip {
				continue
			}
			rel_child := len(rel) == 0 ? name : strings.concatenate({rel, "/", name}, context.temp_allocator)
			fmt.sbprintf(b, "%s%s/\n", indent_str, name)
			if depth + 1 < max_depth {
				collect_entries(strings.concatenate({dir, "/", name}), rel_child, depth + 1, max_depth, b)
			}
		} else {
			fmt.sbprintf(b, "%s%s\n", indent_str, name)
		}
	}
}

tool_list_dir :: proc(ctx: ^Tool_Context, args: map[string]json.Value) -> (string, bool) {
	raw := "."
	if p, ok := tool_arg_string(args, "path"); ok && len(strings.trim_space(p)) > 0 {
		raw = p
	}
	depth := 2
	if d, ok := tool_arg_int(args, "depth"); ok && d > 0 {
		depth = min(int(d), 6)
	}
	path, inside := resolve_tool_path(ctx, raw)
	if !inside {
		return fmt.aprintf("list_dir: path is outside the workspace: %s", raw), true
	}
	b := strings.builder_make()
	fmt.sbprintf(&b, "%s/\n", raw)
	collect_entries(path, "", 0, depth, &b)
	out := strings.to_string(b)
	if len(out) > 40000 {
		out = strings.concatenate({out[:40000], "\n... (listing truncated)\n"})
	}
	return out, false
}

@(private = "file")
is_probably_binary :: proc(data: []byte) -> bool {
	probe := min(len(data), 1024)
	for i := 0; i < probe; i += 1 {
		if data[i] == 0 {
			return true
		}
	}
	return false
}

@(private = "file")
search_file :: proc(path, display, pattern: string, case_insensitive: bool, b: ^strings.Builder, count: ^int, max_results: int) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil || len(data) == 0 || is_probably_binary(data) {
		return
	}
	needle := case_insensitive ? strings.to_lower(pattern, context.allocator) : pattern
	lines := rust_lines(string(data))
	for line, i in lines {
		hay := case_insensitive ? strings.to_lower(line, context.temp_allocator) : line
		if strings.contains(hay, needle) {
			trimmed := strings.trim_right(line, "\r")
			if len(trimmed) > 240 {
				trimmed = trimmed[:240]
			}
			fmt.sbprintf(b, "%s:%d: %s\n", display, i + 1, trimmed)
			count^ += 1
			if count^ >= max_results {
				return
			}
		}
	}
}

@(private = "file")
walk_search :: proc(dir, rel, pattern: string, case_insensitive: bool, suffix_filter: string, b: ^strings.Builder, count: ^int, max_results: int) {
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
		if count^ >= max_results {
			return
		}
		if e.type == .Directory {
			skip := false
			for s in skip_dir_names {
				if e.name == s {
					skip = true
					break
				}
			}
			if !skip {
				walk_search(strings.concatenate({dir, "/", e.name}), len(rel) == 0 ? e.name : strings.concatenate({rel, "/", e.name}), pattern, case_insensitive, suffix_filter, b, count, max_results)
			}
		} else if e.type == .Regular {
			display := len(rel) == 0 ? e.name : strings.concatenate({rel, "/", e.name}, context.temp_allocator)
			if len(suffix_filter) > 0 && !strings.has_suffix(e.name, suffix_filter) {
				continue
			}
			search_file(strings.concatenate({dir, "/", e.name}), display, pattern, case_insensitive, b, count, max_results)
		}
	}
}

tool_search_code :: proc(ctx: ^Tool_Context, args: map[string]json.Value) -> (string, bool) {
	pattern, ok := tool_arg_string(args, "pattern")
	if !ok || len(pattern) == 0 {
		return "search_code: missing required argument 'pattern'", true
	}
	sub := ""
	if p, ok_p := tool_arg_string(args, "path"); ok_p {
		sub = p
	}
	root, inside := resolve_tool_path(ctx, len(sub) > 0 ? sub : ".")
	if !inside {
		return fmt.aprintf("search_code: path is outside the workspace: %s", sub), true
	}
	b := strings.builder_make()
	count := 0
	max_results := 200
	// Support simple "*.ext" suffix filters.
	if strings.contains(sub, "*") && !os.is_dir(root) {
		root = filepath.dir(root)
	}
	suffix := ""
	if strings.has_prefix(sub, "*.") {
		suffix = sub[1:]
	}
	// Case-insensitive flag if pattern begins with (?i).
	ci := false
	if strings.has_prefix(pattern, "(?i)") {
		pattern = pattern[4:]
		ci = true
	}
	if os.is_dir(root) {
		walk_search(root, "", pattern, ci, suffix, &b, &count, max_results)
	} else {
		search_file(root, filepath.base(root), pattern, ci, &b, &count, max_results)
	}
	if count == 0 {
		return fmt.aprintf("No matches found for pattern: %s", pattern), false
	}
	out := strings.to_string(b)
	if count >= max_results {
		out = strings.concatenate({out, fmt.tprintf("\n... (search limited to %d matches)\n", max_results)})
	}
	return out, false
}

@(private = "file")
Semantic_Hit :: struct {
	path:  string,
	score: int,
	line:  int,
	text:  string,
}

@(private = "file")
tokenize_terms :: proc(query: string) -> []string {
	lower := strings.to_lower(query, context.allocator)
	terms := make([dynamic]string)
	start := -1
	for i := 0; i <= len(lower); i += 1 {
		c := i < len(lower) ? lower[i] : byte(' ')
		if (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' {
			if start < 0 {
				start = i
			}
		} else if start >= 0 {
			term := lower[start:i]
			if len(term) >= 2 {
				append(&terms, term)
			}
			start = -1
		}
	}
	return terms[:]
}

@(private = "file")
semantic_walk :: proc(dir, rel, prefix: string, terms: []string, hits: ^[dynamic]Semantic_Hit) {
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
		if len(hits^) >= 400 {
			return
		}
		if e.type == .Directory {
			skip := false
			for s in skip_dir_names {
				if e.name == s {
					skip = true
					break
				}
			}
			if !skip {
				child_rel := len(rel) == 0 ? e.name : strings.concatenate({rel, "/", e.name})
				semantic_walk(strings.concatenate({dir, "/", e.name}), child_rel, prefix, terms, hits)
			}
		} else if e.type == .Regular {
			display := len(rel) == 0 ? e.name : strings.concatenate({rel, "/", e.name}, context.temp_allocator)
			if len(prefix) > 0 && !strings.has_prefix(display, prefix) {
				continue
			}
			data, ferr := os.read_entire_file(strings.concatenate({dir, "/", e.name}), context.allocator)
			if ferr != nil || len(data) == 0 || len(data) > 400_000 || is_probably_binary(data) {
				continue
			}
			lines := rust_lines(string(data))
			for line, li in lines {
				lower := strings.to_lower(line, context.temp_allocator)
				score := 0
				for t in terms {
					if strings.contains(lower, t) {
						score += 1
					}
				}
				if score > 0 {
					append(hits, Semantic_Hit{path = strings.clone(display), score = score, line = li + 1, text = strings.trim_space(line)})
				}
			}
		}
	}
}

tool_semantic_search :: proc(ctx: ^Tool_Context, args: map[string]json.Value) -> (string, bool) {
	query, ok := tool_arg_string(args, "query")
	if !ok || len(strings.trim_space(query)) == 0 {
		return "semantic_search: missing required argument 'query'", true
	}
	prefix := ""
	if p, ok_p := tool_arg_string(args, "path_prefix"); ok_p {
		prefix = p
	}
	limit := 10
	if l, ok_l := tool_arg_int(args, "limit"); ok_l && l > 0 {
		limit = min(int(l), 50)
	}
	terms := tokenize_terms(query)
	if len(terms) == 0 {
		return "semantic_search: query contains no searchable terms", true
	}
	hits := make([dynamic]Semantic_Hit)
	semantic_walk(ctx.workspace, "", prefix, terms, &hits)
	if len(hits) == 0 {
		return fmt.aprintf("No results found for query: %s", query), false
	}
	// Rank by matched-term count; prefer path matches as a small bonus.
	for i := 1; i < len(hits); i += 1 {
		for j := i; j > 0 && hits[j].score > hits[j - 1].score; j -= 1 {
			hits[j], hits[j - 1] = hits[j - 1], hits[j]
		}
	}
	b := strings.builder_make()
	for h, i in hits {
		if i >= limit {
			break
		}
		text := h.text
		if len(text) > 200 {
			text = text[:200]
		}
		fmt.sbprintf(&b, "%s:%d (score %d): %s\n", h.path, h.line, h.score, text)
	}
	return strings.to_string(b), false
}

tool_run_command :: proc(ctx: ^Tool_Context, args: map[string]json.Value) -> (string, bool) {
	command, ok := tool_arg_string(args, "command")
	if !ok || len(strings.trim_space(command)) == 0 {
		return "run_command: missing required argument 'command'", true
	}
	cwd := ctx.workspace
	if raw, ok_c := tool_arg_string(args, "cwd"); ok_c && len(strings.trim_space(raw)) > 0 {
		resolved, inside := resolve_tool_path(ctx, raw)
		if !inside {
			return fmt.aprintf("run_command: cwd is outside the workspace: %s", raw), true
		}
		cwd = resolved
	}
	shell_name := ""
	if sh, ok_s := tool_arg_string(args, "shell"); ok_s {
		shell_name = strings.to_lower(strings.trim_space(sh))
	}
	timeout_ms := ctx.command_timeout_ms
	if timeout_ms == 0 {
		timeout_ms = 120_000
	}
	if t, ok_t := tool_arg_int(args, "timeout"); ok_t && t > 0 {
		timeout_ms = u64(t)
	}

	cmd := make([dynamic]string)
	when ODIN_OS == .Windows {
		if shell_name == "powershell" || shell_name == "pwsh" {
			append(&cmd, "powershell", "-NoProfile", "-Command", command)
		} else if shell_name == "bash" && os.exists("C:\\Program Files\\Git\\bin\\bash.exe") {
			append(&cmd, "C:\\Program Files\\Git\\bin\\bash.exe", "-lc", command)
		} else {
			append(&cmd, "cmd.exe", "/C", command)
		}
	} else {
		append(&cmd, "/bin/sh", "-c", command)
	}

	if bg, ok_bg := tool_arg_bool(args, "background"); ok_bg && bg {
		// Detached: spawn with output to a log file and return immediately
		// (OpenCode shell background mode, for dev servers etc.).
		log_dir := path_join(ctx.workspace, ".yggdrasil")
		_ = os.make_directory_all(log_dir)
		log_path := path_join(log_dir, fmt.aprintf("shell-bg-%d.log", now_ms()))
		lf, lerr := os.open(log_path, os.O_WRONLY | os.O_CREATE | os.O_TRUNC)
		if lerr != nil {
			return fmt.aprintf("run_command: cannot create background log: %v", lerr), true
		}
		bdesc := os.Process_Desc{working_dir = cwd, command = cmd[:], stdout = lf, stderr = lf}
		bproc, serr := os.process_start(bdesc)
		_ = os.close(lf)
		if serr != nil {
			return fmt.aprintf("run_command: failed to start background process: %v", serr), true
		}
		return fmt.aprintf("Started background process pid=%d (cwd: %s). Output is being written to %s", bproc.pid, cwd, log_path), false
	}

	state, stdout, stderr, timed_out, err := run_with_timeout(cwd, cmd[:], timeout_ms)
	if err != nil {
		return fmt.aprintf("run_command: failed to run process: %v", err), true
	}
	exit_code := state.exit_code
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
		strings.write_string(&b, "[stderr]\n")
		strings.write_string(&b, errout)
	}
	result := strings.to_string(b)
	max_len := 30_000
	if len(result) > max_len {
		result = strings.concatenate({result[:max_len], "\n... (output truncated)"})
	}
	if len(result) == 0 {
		result = "(no output)"
	}
	if timed_out {
		return fmt.aprintf("%s\n[timed out after %d ms; process stopped]", result, timeout_ms), true
	}
	footer := fmt.tprintf("\n[exit code: %d]", exit_code)
	return strings.concatenate({result, footer}), exit_code != 0
}

@(private = "file")
percent_encode :: proc(s: string) -> string {
	hex := "0123456789ABCDEF"
	b := strings.builder_make()
	bytes := transmute([]u8)s
	for c in bytes {
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
		   c == '-' || c == '_' || c == '.' || c == '~' {
			strings.write_byte(&b, c)
		} else {
			strings.write_byte(&b, '%')
			strings.write_byte(&b, hex[c >> 4])
			strings.write_byte(&b, hex[c & 15])
		}
	}
	return strings.to_string(b)
}

@(private = "file")
strip_html_tags :: proc(s: string) -> string {
	b := strings.builder_make()
	in_tag := false
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c == '<' {
			in_tag = true
			continue
		}
		if c == '>' {
			in_tag = false
			continue
		}
		if !in_tag {
			strings.write_byte(&b, c)
		}
	}
	out := strings.to_string(b)
	out, _ = strings.replace_all(out, "&amp;", "&")
	out, _ = strings.replace_all(out, "&quot;", `"`)
	out, _ = strings.replace_all(out, "&#x27;", "'")
	out, _ = strings.replace_all(out, "&#39;", "'")
	out, _ = strings.replace_all(out, "&lt;", "<")
	out, _ = strings.replace_all(out, "&gt;", ">")
	out, _ = strings.replace_all(out, "&nbsp;", " ")
	return strings.trim_space(out)
}

@(private = "file")
find_attr_href :: proc(tag: string) -> string {
	idx := strings.index(tag, "href=\"")
	if idx < 0 {
		idx = strings.index(tag, "href='")
	}
	if idx < 0 {
		return ""
	}
	quote := tag[idx + 5]
	start := idx + 6
	end := strings.index_byte(tag[start:], quote)
	if end < 0 {
		return ""
	}
	return tag[start:start + end]
}

tool_fetch_web :: proc(ctx: ^Tool_Context, args: map[string]json.Value) -> (string, bool) {
	url, ok := tool_arg_string(args, "url")
	if !ok || len(strings.trim_space(url)) == 0 {
		return "fetch_web: missing required argument 'url'", true
	}
	url = strings.trim_space(url)
	if !strings.has_prefix(strings.to_lower(url, context.temp_allocator), "http://") &&
	   !strings.has_prefix(strings.to_lower(url, context.temp_allocator), "https://") {
		url = strings.concatenate({"https://", url})
	}
	res := http_request("GET", url, [][2]string{{"Accept", "text/html,application/xhtml+xml,application/json,text/plain,*/*"}}, "", 30_000)
	if len(res.error) > 0 {
		return fmt.aprintf("fetch_web: request failed: %s", res.error), true
	}
	if res.status < 200 || res.status >= 300 {
		return fmt.aprintf("fetch_web: HTTP %d from %s\n%s", res.status, url, first_chars(res.body, 2000)), true
	}
	body := res.body
	if strings.contains(strings.to_lower(first_chars(body, 200), context.temp_allocator), "<html") {
		// Strip script/style blocks crudely, then tags.
		cleaned := strip_html_tags(body)
		body = cleaned
	}
	if len(body) > 30000 {
		body = strings.concatenate({body[:30000], "\n... (content truncated)"})
	}
	return body, false
}

tool_search_web :: proc(ctx: ^Tool_Context, args: map[string]json.Value) -> (string, bool) {
	query, ok := tool_arg_string(args, "query")
	if !ok || len(strings.trim_space(query)) == 0 {
		return "search_web: missing required argument 'query'", true
	}
	url := strings.concatenate({"https://html.duckduckgo.com/html/?q=", percent_encode(query)})
	res := http_request("GET", url, [][2]string{{"Accept", "text/html"}}, "", 25_000)
	if len(res.error) > 0 {
		return fmt.aprintf("search_web: request failed: %s", res.error), true
	}
	if res.status < 200 || res.status >= 300 {
		return fmt.aprintf("search_web: HTTP %d from search provider", res.status), true
	}
	body := res.body
	b := strings.builder_make()
	pos := 0
	count := 0
	for count < 8 {
		idx := strings.index(body[pos:], "result__a")
		if idx < 0 {
			break
		}
		anchor_start := strings.last_index(body[:pos + idx], "<a ")
		if anchor_start < 0 {
			pos += idx + 9
			continue
		}
		tag_end := strings.index_byte(body[anchor_start:], '>')
		if tag_end < 0 {
			break
		}
		tag_end += anchor_start
		href := find_attr_href(body[anchor_start:tag_end])
		close := strings.index(body[tag_end:], "</a>")
		if close < 0 {
			break
		}
		title := strip_html_tags(body[tag_end + 1:tag_end + close])
		after := tag_end + close + 4
		snippet := ""
		sidx := strings.index(body[after:], "result__snippet")
		next_idx := strings.index(body[after:], "result__a")
		if sidx >= 0 && (next_idx < 0 || sidx < next_idx) {
			stag_end := strings.index_byte(body[after + sidx:], '>')
			if stag_end >= 0 {
				stag_end += after + sidx
				sc := strings.index_byte(body[stag_end:], '<')
				if sc >= 0 {
					snippet = strip_html_tags(body[stag_end + 1:stag_end + sc])
				}
			}
		}
		if len(href) > 0 {
			fmt.sbprintf(&b, "%d. %s\n   %s\n", count + 1, title, href)
			if len(snippet) > 0 {
				fmt.sbprintf(&b, "   %s\n", snippet)
			}
			count += 1
		}
		pos = after
		if pos >= len(body) {
			break
		}
	}
	if count == 0 {
		return fmt.aprintf("search_web: no results parsed for query: %s", query), false
	}
	return strings.to_string(b), false
}

tool_delegate_task :: proc(ctx: ^Tool_Context, args: map[string]json.Value) -> (string, bool) {
	role, ok_r := tool_arg_string(args, "role")
	prompt, ok_p := tool_arg_string(args, "prompt")
	if !ok_r || !ok_p || len(strings.trim_space(prompt)) == 0 {
		return "delegate_task: missing required arguments 'role' and 'prompt'", true
	}
	if ctx.delegate == nil {
		return "delegate_task: no subagent runner is configured in this session", true
	}
	max_steps := 8
	if n, ok_n := tool_arg_int(args, "maxSteps"); ok_n && n > 0 {
		max_steps = int(n)
	}
	out, ok := ctx.delegate(ctx.delegate_ctx, strings.to_lower(strings.trim_space(role)), prompt, max_steps)
	if !ok {
		return out, true
	}
	return out, false
}

// ---------- glob ----------

@(private = "file")
glob_seg_match :: proc(pattern, name: string) -> bool {
	pi, ti := 0, 0
	star_p, star_t := -1, -1
	for ti < len(name) {
		if pi < len(pattern) && (pattern[pi] == '?' || pattern[pi] == name[ti]) {
			pi += 1
			ti += 1
		} else if pi < len(pattern) && pattern[pi] == '*' {
			star_p = pi
			star_t = ti
			pi += 1
		} else if star_p >= 0 {
			pi = star_p + 1
			star_t += 1
			ti = star_t
		} else {
			return false
		}
	}
	for pi < len(pattern) && pattern[pi] == '*' {
		pi += 1
	}
	return pi == len(pattern)
}

@(private = "file")
glob_path_match :: proc(pat_segs: []string, path_segs: []string) -> bool {
	if len(pat_segs) == 0 {
		return len(path_segs) == 0
	}
	if pat_segs[0] == "**" {
		for skip := 0; skip <= len(path_segs); skip += 1 {
			if glob_path_match(pat_segs[1:], path_segs[skip:]) {
				return true
			}
		}
		return false
	}
	if len(path_segs) == 0 {
		return false
	}
	if !glob_seg_match(pat_segs[0], path_segs[0]) {
		return false
	}
	return glob_path_match(pat_segs[1:], path_segs[1:])
}

Glob_Walk :: struct {
	workspace: string,
	base_abs:  string,
	segs:      []string,
	hidden:    bool,
	limit:     int,
	out:       [dynamic]string,
	names:     [dynamic]string,
}

glob_walk :: proc(w: ^Glob_Walk, rel_dir: string, depth: int) {
	if depth > 24 || len(w.out) >= w.limit {
		return
	}
	dir_abs := len(rel_dir) == 0 ? w.base_abs : path_join(w.base_abs, rel_dir)
	entries, err := os.read_all_directory_by_path(dir_abs, context.temp_allocator)
	if err != nil {
		return
	}
	for e in entries {
		if len(w.out) >= w.limit {
			return
		}
		name := e.name
		is_hidden := strings.has_prefix(name, ".")
		if e.type == .Directory {
			skip := false
			for s in skip_dir_names {
				if s == name {
					skip = true
					break
				}
			}
			if skip || (is_hidden && !w.hidden) {
				continue
			}
			child_rel := len(rel_dir) == 0 ? name : strings.concatenate({rel_dir, "/", name})
			glob_walk(w, child_rel, depth + 1)
			continue
		}
		if is_hidden && !w.hidden {
			continue
		}
		rel := len(rel_dir) == 0 ? name : strings.concatenate({rel_dir, "/", name})
		path_segs := strings.split(rel, "/", context.temp_allocator)
		if glob_path_match(w.segs, path_segs) {
			append(&w.out, rel)
		}
	}
}

tool_glob :: proc(ctx: ^Tool_Context, args: map[string]json.Value) -> (string, bool) {
	pattern, ok := tool_arg_string(args, "pattern")
	if !ok || len(strings.trim_space(pattern)) == 0 {
		return "glob: missing required argument 'pattern'", true
	}
	pattern_repl, _ := strings.replace_all(pattern, "\\", "/", context.temp_allocator)
	pattern = pattern_repl
	base_abs := ctx.workspace
	if raw, ok_p := tool_arg_string(args, "path"); ok_p && len(strings.trim_space(raw)) > 0 {
		resolved, inside := resolve_tool_path(ctx, raw)
		if !inside {
			return fmt.aprintf("glob: path is outside the workspace: %s", raw), true
		}
		base_abs = resolved
	}
	hidden := false
	if hv, ok_h := tool_arg_bool(args, "hidden"); ok_h {
		hidden = hv
	}
	limit := 100
	if lv, ok_l := tool_arg_int(args, "limit"); ok_l && lv > 0 {
		limit = int(lv)
	}
	pat_trimmed := strings.trim_prefix(pattern, "/")
	segs := strings.split(pat_trimmed, "/", context.temp_allocator)
	w := Glob_Walk{workspace = ctx.workspace, base_abs = base_abs, segs = segs, hidden = hidden, limit = limit}
	glob_walk(&w, "", 0)
	// deterministic order
	for i in 1..<len(w.out) {
		for j := i; j > 0 && w.out[j] < w.out[j - 1]; j -= 1 {
			w.out[j], w.out[j - 1] = w.out[j - 1], w.out[j]
		}
	}
	b := strings.builder_make()
	for p in w.out {
		strings.write_string(&b, p)
		strings.write_string(&b, "\n")
	}
	if len(w.out) == 0 {
		return "(no matches)", false
	}
	footer := len(w.out) >= limit ? fmt.aprintf("\n(%d matches, limit reached)", len(w.out)) : fmt.aprintf("\n(%d matches)", len(w.out))
	return strings.concatenate({strings.to_string(b), footer}), false
}

// ---------- apply_patch (OpenCode/GPT *** patch format) ----------

Patch_Hunk :: struct {
	old_lines: [dynamic]string,
	new_lines: [dynamic]string,
}

Patch_Op :: struct {
	kind:    int, // 0 add, 1 update, 2 delete
	path:    string,
	move_to: string,
	lines:   [dynamic]string, // add-file content lines
	hunks:   [dynamic]Patch_Hunk,
}

Patch_Result :: struct {
	abs_path: string,
	raw_path: string,
	before:   string,
	after:    string,
	del:      bool,
	move_to:  string, // resolved absolute, "" = none
}

tool_apply_patch :: proc(ctx: ^Tool_Context, args: map[string]json.Value) -> (string, bool) {
	patch_text: string
	ok_text := false
	if v, ok := tool_arg_string(args, "patchText"); ok {
		patch_text = v
		ok_text = true
	} else if v, ok := tool_arg_string(args, "patch"); ok {
		patch_text = v
		ok_text = true
	}
	if !ok_text || len(strings.trim_space(patch_text)) == 0 {
		return "apply_patch: missing required argument 'patchText'", true
	}
	lines := rust_lines(normalize_newlines(patch_text))
	ops := make([dynamic]Patch_Op)
	i := 0
	for i < len(lines) {
		line := lines[i]
		if strings.has_prefix(line, "*** Add File:") {
			op := Patch_Op{kind = 0, path = strings.trim_space(line[len("*** Add File:"):])}
			i += 1
			for i < len(lines) && !strings.has_prefix(lines[i], "***") {
				l := lines[i]
				if strings.has_prefix(l, "+") {
					append(&op.lines, l[1:])
				}
				i += 1
			}
			append(&ops, op)
			continue
		}
		if strings.has_prefix(line, "*** Delete File:") {
			append(&ops, Patch_Op{kind = 2, path = strings.trim_space(line[len("*** Delete File:"):])})
			i += 1
			continue
		}
		if strings.has_prefix(line, "*** Update File:") {
			op := Patch_Op{kind = 1, path = strings.trim_space(line[len("*** Update File:"):])}
			i += 1
			if i < len(lines) && strings.has_prefix(lines[i], "*** Move to:") {
				op.move_to = strings.trim_space(lines[i][len("*** Move to:"):])
				i += 1
			}
			hunk := Patch_Hunk{}
			in_hunk := false
			for i < len(lines) && !strings.has_prefix(lines[i], "***") {
				l := lines[i]
				if strings.has_prefix(l, "@@") {
					if in_hunk {
						append(&op.hunks, hunk)
					}
					hunk = Patch_Hunk{}
					in_hunk = true
					i += 1
					continue
				}
				if !in_hunk {
					hunk = Patch_Hunk{}
					in_hunk = true
				}
				if len(l) == 0 {
					append(&hunk.old_lines, "")
					append(&hunk.new_lines, "")
				} else if l[0] == ' ' {
					append(&hunk.old_lines, l[1:])
					append(&hunk.new_lines, l[1:])
				} else if l[0] == '-' {
					append(&hunk.old_lines, l[1:])
				} else if l[0] == '+' {
					append(&hunk.new_lines, l[1:])
				}
				i += 1
			}
			if in_hunk {
				append(&op.hunks, hunk)
			}
			append(&ops, op)
			continue
		}
		i += 1
	}
	if len(ops) == 0 {
		return "apply_patch: no file operations found in patch (expected *** Add File: / *** Update File: / *** Delete File: sections)", true
	}

	// Phase 1: compute and validate everything in memory.
	results := make([dynamic]Patch_Result)
	for op in ops {
		abs, inside := resolve_tool_path(ctx, op.path)
		if !inside {
			return fmt.aprintf("apply_patch: path is outside the workspace: %s", op.path), true
		}
		switch op.kind {
		case 0:
			if os.exists(abs) {
				return fmt.aprintf("apply_patch: cannot add %s: file already exists", op.path), true
			}
			after := ""
			if len(op.lines) > 0 {
				after = strings.join(op.lines[:], "\n")
				after = strings.concatenate({after, "\n"})
			}
			append(&results, Patch_Result{abs_path = abs, raw_path = op.path, after = after})
		case 2:
			data, rerr := os.read_entire_file(abs, context.allocator)
			if rerr != nil {
				return fmt.aprintf("apply_patch: cannot delete %s: %v", op.path, rerr), true
			}
			append(&results, Patch_Result{abs_path = abs, raw_path = op.path, before = string(data), del = true})
		case 1:
			data, rerr := os.read_entire_file(abs, context.allocator)
			if rerr != nil {
				return fmt.aprintf("apply_patch: cannot read %s: %v", op.path, rerr), true
			}
			before := string(data)
			norm := normalize_newlines(before)
			had_trailing_nl := strings.has_suffix(norm, "\n")
			cur := make([dynamic]string)
			for l in rust_lines(norm) {
				append(&cur, l)
			}
			cursor := 0
			for hunk in op.hunks {
				// find old block starting at/after cursor, else from 0
				found_at := -1
				for start := cursor; start + len(hunk.old_lines) <= len(cur) && found_at < 0; start += 1 {
					match := true
					for k in 0..<len(hunk.old_lines) {
						if cur[start + k] != hunk.old_lines[k] {
							match = false
							break
						}
					}
					if match {
						found_at = start
					}
				}
				if found_at < 0 {
					for start := 0; start + len(hunk.old_lines) <= len(cur) && found_at < 0; start += 1 {
						match := true
						for k in 0..<len(hunk.old_lines) {
							if cur[start + k] != hunk.old_lines[k] {
								match = false
								break
							}
						}
						if match {
							found_at = start
						}
					}
				}
				if found_at < 0 {
					return fmt.aprintf("apply_patch: hunk context not found in %s (patch not applied)", op.path), true
				}
				next := make([dynamic]string)
				for li in 0..<found_at {
					append(&next, cur[li])
				}
				for nl in hunk.new_lines {
					append(&next, nl)
				}
				for li := found_at + len(hunk.old_lines); li < len(cur); li += 1 {
					append(&next, cur[li])
				}
				cur = next
				cursor = found_at + len(hunk.new_lines)
			}
			after := strings.join(cur[:], "\n")
			if had_trailing_nl && len(cur) > 0 {
				after = strings.concatenate({after, "\n"})
			}
			res := Patch_Result{abs_path = abs, raw_path = op.path, before = before, after = after}
			if len(op.move_to) > 0 {
				mabs, minside := resolve_tool_path(ctx, op.move_to)
				if !minside {
					return fmt.aprintf("apply_patch: move target is outside the workspace: %s", op.move_to), true
				}
				res.move_to = mabs
			}
			append(&results, res)
		}
	}

	// Phase 2: write.
	summary := strings.builder_make()
	for res in results {
		if res.del {
			if rerr := os.remove(res.abs_path); rerr != nil {
				return fmt.aprintf("apply_patch: failed to delete %s: %v", res.raw_path, rerr), true
			}
			if ctx.on_file_change != nil {
				ctx.on_file_change(ctx.on_file_change_ctx, res.abs_path, res.before, "")
			}
			fmt.sbprintf(&summary, "Deleted %s\n", res.raw_path)
			continue
		}
		target := res.abs_path
		if len(res.move_to) > 0 {
			target = res.move_to
		}
		parent := filepath.dir(target)
		if len(parent) > 0 {
			_ = os.mkdir_all(parent)
		}
		if werr := os.write_entire_file(target, transmute([]u8)res.after); werr != nil {
			return fmt.aprintf("apply_patch: failed to write %s: %v", res.raw_path, werr), true
		}
		if len(res.move_to) > 0 && res.move_to != res.abs_path {
			_ = os.remove(res.abs_path)
			if ctx.on_file_change != nil {
				ctx.on_file_change(ctx.on_file_change_ctx, res.abs_path, res.before, "")
				ctx.on_file_change(ctx.on_file_change_ctx, target, "", res.after)
			}
			fmt.sbprintf(&summary, "Updated %s -> %s\n", res.raw_path, res.move_to)
		} else {
			if ctx.on_file_change != nil {
				ctx.on_file_change(ctx.on_file_change_ctx, target, res.before, res.after)
			}
			verb := len(res.before) == 0 ? "Added" : "Updated"
			fmt.sbprintf(&summary, "%s %s\n", verb, res.raw_path)
		}
	}
	return strings.trim_space(strings.to_string(summary)), false
}

// ---------- todos ----------

todos_file_path :: proc(ctx: ^Tool_Context) -> string {
	return path_join(path_join(ctx.workspace, ".yggdrasil"), "todos.json")
}

render_todos :: proc(raw: string) -> string {
	val, ok := json_parse(raw)
	if !ok {
		return "(no todos)"
	}
	arr, aok := json_value_as_array(val)
	if !aok || len(arr) == 0 {
		return "(no todos)"
	}
	b := strings.builder_make()
	for item in arr {
		content, _ := json_get_string(item, "content")
		status, _ := json_get_string(item, "status")
		prio, _ := json_get_string(item, "priority")
		mark := "[ ]"
		switch status {
		case "completed": mark = "[x]"
		case "in_progress": mark = "[~]"
		case "cancelled": mark = "[-]"
		}
		fmt.sbprintf(&b, "%s %s (%s) [%s]\n", mark, content, prio, status)
	}
	return strings.trim_space(strings.to_string(b))
}

tool_todowrite :: proc(ctx: ^Tool_Context, args: map[string]json.Value) -> (string, bool) {
	tv, ok := args["todos"]
	if !ok {
		return "todowrite: missing required argument 'todos'", true
	}
	arr, aok := json_value_as_array(tv)
	if !aok {
		return "todowrite: 'todos' must be an array", true
	}
	b := strings.builder_make()
	strings.write_string(&b, "[")
	for item, i in arr {
		content, _ := json_get_string(item, "content")
		status, _ := json_get_string(item, "status")
		prio, _ := json_get_string(item, "priority")
		if len(status) == 0 {
			status = "pending"
		}
		if len(prio) == 0 {
			prio = "medium"
		}
		if i > 0 {
			strings.write_string(&b, ",")
		}
		// NOTE: write JSON braces literally (fmt would eat them as verbs).
		strings.write_string(&b, "{\"content\":")
		strings.write_string(&b, json_quote(content))
		strings.write_string(&b, ",\"status\":")
		strings.write_string(&b, json_quote(status))
		strings.write_string(&b, ",\"priority\":")
		strings.write_string(&b, json_quote(prio))
		strings.write_string(&b, "}")
	}
	strings.write_string(&b, "]")
	path := todos_file_path(ctx)
	_ = os.make_directory_all(filepath.dir(path))
	if werr := os.write_entire_file(path, transmute([]u8)strings.to_string(b)); werr != nil {
		return fmt.aprintf("todowrite: cannot write todos: %v", werr), true
	}
	return render_todos(strings.to_string(b)), false
}

tool_todoread :: proc(ctx: ^Tool_Context, args: map[string]json.Value) -> (string, bool) {
	_ = args
	data, err := os.read_entire_file(todos_file_path(ctx), context.allocator)
	if err != nil {
		return "(no todos)", false
	}
	return render_todos(string(data)), false
}

// ---------- question ----------

tool_question :: proc(ctx: ^Tool_Context, args: map[string]json.Value) -> (string, bool) {
	if ctx.question == nil {
		return "question: no interactive question handler is available in this session", true
	}
	qv, ok := args["questions"]
	if !ok {
		return "question: missing required argument 'questions'", true
	}
	arr, aok := json_value_as_array(qv)
	if !aok || len(arr) == 0 {
		return "question: 'questions' must be a non-empty array", true
	}
	b := strings.builder_make()
	strings.write_string(&b, "Please answer the following question(s):\n")
	for item, i in arr {
		q, _ := json_get_string(item, "question")
		header, _ := json_get_string(item, "header")
		if len(strings.trim_space(q)) == 0 {
			continue
		}
		fmt.sbprintf(&b, "\n%d. ", i + 1)
		if len(header) > 0 {
			fmt.sbprintf(&b, "[%s] ", header)
		}
		strings.write_string(&b, q)
		strings.write_string(&b, "\n")
		if ov, ook := json_get(item, "options"); ook {
			if oarr, oaok := json_value_as_array(ov); oaok && len(oarr) > 0 {
				parts := make([dynamic]string, context.temp_allocator)
				for o in oarr {
					if s, sok := json_value_as_string(o); sok {
						append(&parts, s)
					} else if lbl, lok := json_get_string(o, "label"); lok {
						append(&parts, lbl)
					}
				}
				if len(parts) > 0 {
					fmt.sbprintf(&b, "   Options: %s\n", strings.join(parts[:], " / "))
				}
			}
		}
		if mv, mok := json_get_bool(item, "multiple"); mok && mv {
			strings.write_string(&b, "   (multiple answers allowed, comma-separated)\n")
		}
	}
	strings.write_string(&b, "\nReply with your answer as free text:")
	answer, ans_ok := ctx.question(ctx.question_ctx, strings.to_string(b))
	if !ans_ok {
		return "question dismissed by user", true
	}
	answer = strings.trim_space(answer)
	if len(answer) == 0 {
		answer = "(no answer)"
	}
	return answer, false
}

// ---------- skill ----------

skill_search_dirs :: proc(ctx: ^Tool_Context) -> []string {
	dirs := make([dynamic]string)
	append(&dirs, path_join(path_join(ctx.workspace, ".opencode"), "skills"))
	if home, ok := home_dir(); ok && len(home) > 0 {
		append(&dirs, path_join(path_join(path_join(home, ".config"), "opencode"), "skills"))
		append(&dirs, path_join(path_join(home, ".agents"), "skills"))
		append(&dirs, path_join(path_join(home, ".yggdrasil"), "skills"))
	}
	return dirs[:]
}

tool_skill :: proc(ctx: ^Tool_Context, args: map[string]json.Value) -> (string, bool) {
	name, ok := tool_arg_string(args, "name")
	if !ok {
		return "skill: missing required argument 'name'", true
	}
	name = strings.trim_space(name)
	dirs := skill_search_dirs(ctx)
	if len(name) == 0 || name == "list" {
		names := make([dynamic]string)
		seen := make(map[string]bool)
		for d in dirs {
			entries, err := os.read_all_directory_by_path(d, context.temp_allocator)
			if err != nil {
				continue
			}
			for e in entries {
				if e.type != .Directory || seen[e.name] {
					continue
				}
				if os.exists(path_join(e.fullpath, "SKILL.md")) {
					seen[e.name] = true
					append(&names, e.name)
				}
			}
		}
		if len(names) == 0 {
			return "No skills found. Looked in .opencode/skills, ~/.config/opencode/skills, ~/.agents/skills, ~/.yggdrasil/skills.", false
		}
		return fmt.aprintf("Available skills:\n%s", strings.join(names[:], "\n")), false
	}
	// prevent path traversal: allow subpaths without ".." segments
	clean := name
	for seg in strings.split(clean, "/", context.temp_allocator) {
		if seg == ".." {
			return "skill: invalid skill name", true
		}
	}
	for d in dirs {
		for cand in ([]string{path_join(path_join(d, clean), "SKILL.md"), path_join(path_join(d, filepath.base(clean)), "SKILL.md")}) {
			if data, rerr := os.read_entire_file(cand, context.allocator); rerr == nil {
				text := string(data)
				if len(text) > 30_000 {
					text = strings.concatenate({text[:30_000], "\n... (skill truncated)"})
				}
				return text, false
			}
		}
	}
	return fmt.aprintf("skill: '%s' not found (try name=\"list\" to see available skills)", name), true
}

// Executes a built-in tool by name with parsed arguments.
execute_tool :: proc(name: string, args: map[string]json.Value, ctx: ^Tool_Context) -> (string, bool) {
	switch name {
	case "view_file":         return tool_view_file(ctx, args)
	case "batch_read_files":  return tool_batch_read_files(ctx, args)
	case "write_file":        return tool_write_file(ctx, args)
	case "edit_file":         return tool_edit_file(ctx, args)
	case "multi_edit_file":   return tool_multi_edit_file(ctx, args)
	case "list_dir":          return tool_list_dir(ctx, args)
	case "search_code":       return tool_search_code(ctx, args)
	case "semantic_search":   return tool_semantic_search(ctx, args)
	case "run_command":       return tool_run_command(ctx, args)
	case "fetch_web":         return tool_fetch_web(ctx, args)
	case "search_web":        return tool_search_web(ctx, args)
	case "delegate_task":     return tool_delegate_task(ctx, args)
	case "glob":              return tool_glob(ctx, args)
	case "apply_patch":       return tool_apply_patch(ctx, args)
	case "todowrite":         return tool_todowrite(ctx, args)
	case "todoread":          return tool_todoread(ctx, args)
	case "question":          return tool_question(ctx, args)
	case "skill":             return tool_skill(ctx, args)
	}
	if ctx.mcp != nil {
		if out, is_err, handled := mcp_manager_call(ctx.mcp, name, args); handled {
			return out, is_err
		}
	}
	return fmt.aprintf("Unknown tool: %s", name), true
}
