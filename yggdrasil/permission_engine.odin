package yggdrasil

// Tool permission policy and evaluation engine.
// Simplified port of `crates/yggdrasil-core/src/engine/permission_engine.rs`:
// read-only tools are auto-allowed, mutating/exec/network tools require
// auto-approval or an interactive prompt, and path arguments are contained
// to the workspace unless overridden.

import "core:encoding/json"
import "core:fmt"
import "core:path/filepath"
import "core:strings"

read_only_tools := []string{
	"view_file", "batch_read_files", "list_dir", "search_code", "semantic_search",
	"glob", "todoread", "todowrite", "skill", "question",
}

network_tools := []string{"fetch_web", "search_web"}

mutating_tools := []string{"write_file", "edit_file", "multi_edit_file", "apply_patch"}

Permission_Policy :: struct {
	auto_approve:            bool,
	allow_outside_workspace: bool,
	allow_network:           bool,
	allowed_tools:           map[string]bool,
	denied_tools:            map[string]bool,
}

Permission_Engine :: struct {
	policy: Permission_Policy,
}

permission_default_policy :: proc() -> Permission_Policy {
	return Permission_Policy{
		allowed_tools = make(map[string]bool),
		denied_tools  = make(map[string]bool),
	}
}

permission_engine_new :: proc(policy: Permission_Policy) -> ^Permission_Engine {
	engine := new(Permission_Engine)
	engine.policy = policy
	return engine
}

@(private = "file")
string_in_list :: proc(list: []string, s: string) -> bool {
	for item in list {
		if item == s {
			return true
		}
	}
	return false
}

// Returns true when a tool only reads workspace data.
is_read_only_tool :: proc(tool_name: string) -> bool {
	return string_in_list(read_only_tools, tool_name)
}

// Returns true when a tool performs network I/O.
is_network_tool :: proc(tool_name: string) -> bool {
	return string_in_list(network_tools, tool_name)
}

@(private = "file")
path_arg_escapes :: proc(workspace: string, raw: string) -> bool {
	if len(strings.trim_space(raw)) == 0 {
		return false
	}
	ws, werr := filepath_abs(workspace)
	if werr != "" {
		ws = workspace
	}
	ws, _ = path_clean_abs(ws)
	candidate := raw
	if !path_is_abs(raw) {
		joined, ok := path_join_abs(ws, raw)
		if !ok {
			return false
		}
		candidate = joined
	}
	clean, _ := path_clean_abs(candidate)
	return !path_is_within_real(ws, clean)
}

// Evaluates whether `tool_name` with `args` is permitted under the engine policy.
permission_engine_evaluate :: proc(engine: ^Permission_Engine, tool_name: string, args: map[string]json.Value, workspace: string) -> Permission_Evaluation {
	policy := &engine.policy

	if policy.denied_tools[tool_name] {
		return Permission_Evaluation{allowed = false, reason = fmt.aprintf("tool '%s' is denied by policy", tool_name)}
	}
	if policy.allowed_tools[tool_name] {
		return Permission_Evaluation{allowed = true, reason = "explicitly allowed by policy"}
	}
	if is_read_only_tool(tool_name) {
		// Even read-only tools may not escape the workspace.
		for key in ([]string{"path", "cwd"}) {
			if raw, ok := tool_arg_string(args, key); ok && !policy.allow_outside_workspace && path_arg_escapes(workspace, raw) {
				return Permission_Evaluation{
					allowed  = false,
					reason   = fmt.aprintf("path '%s' is outside the workspace", raw),
				}
			}
		}
		if raw, ok := tool_arg_string(args, "path_prefix"); ok && !policy.allow_outside_workspace && path_arg_escapes(workspace, raw) {
			return Permission_Evaluation{allowed = false, reason = fmt.aprintf("path_prefix '%s' is outside the workspace", raw)}
		}
		return Permission_Evaluation{allowed = true, reason = "read-only tool"}
	}

	// Path containment for mutating tools.
	for key in ([]string{"path", "cwd"}) {
		if raw, ok := tool_arg_string(args, key); ok && !policy.allow_outside_workspace && path_arg_escapes(workspace, raw) {
			return Permission_Evaluation{
				allowed         = false,
				reason          = fmt.aprintf("path '%s' is outside the workspace (use --allow-outside-workspace to override)", raw),
				requires_prompt = false,
			}
		}
	}

	if is_network_tool(tool_name) && !policy.allow_network {
		if policy.auto_approve {
			return Permission_Evaluation{allowed = true, reason = "auto-approved network tool"}
		}
		return Permission_Evaluation{
			allowed         = false,
			reason          = fmt.aprintf("network tool '%s' requires approval", tool_name),
			requires_prompt = true,
		}
	}

	if policy.auto_approve {
		return Permission_Evaluation{allowed = true, reason = "auto-approved"}
	}
	return Permission_Evaluation{
		allowed         = false,
		reason          = fmt.aprintf("tool '%s' requires approval", tool_name),
		requires_prompt = true,
	}
}

// ---- filepath shims (return values instead of Odin's (value, error) pairs) ----

@(private = "file")
filepath_abs :: proc(p: string) -> (string, string) {
	abs, err := filepath.abs(p)
	if err != nil {
		return p, "error"
	}
	return abs, ""
}

@(private = "file")
path_is_abs :: proc(p: string) -> bool {
	return filepath.is_abs(p)
}

@(private = "file")
path_join_abs :: proc(a, b: string) -> (string, bool) {
	joined, err := filepath.join([]string{a, b})
	if err != nil {
		return "", false
	}
	return joined, true
}

@(private = "file")
path_clean_abs :: proc(p: string) -> (string, bool) {
	cleaned, err := filepath.clean(p)
	if err != nil {
		return p, false
	}
	return cleaned, true
}
