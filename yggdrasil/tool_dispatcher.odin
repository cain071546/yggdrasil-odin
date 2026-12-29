package yggdrasil

// Tool call validation, permission gate, execution and durable result creation.
// Port of `crates/yggdrasil-core/src/engine/tool_dispatcher.rs` (simplified).

import "core:encoding/json"
import "core:fmt"
import "core:strings"

@(private = "file")
find_tool_schema :: proc(tools: []Tool_Definition_Schema, name: string) -> (Tool_Definition_Schema, bool) {
	for t in tools {
		if t.name == name {
			return t, true
		}
	}
	return {}, false
}

// Complete arguments on one line. Approval prompts must use this, never the summary.
full_args :: proc(args: map[string]json.Value) -> string {
	obj := make(json.Object)
	for k, v in args {
		obj[k] = v
	}
	return json_value_to_string(obj)
}

// Short form for activity logs, cut on a UTF-8 boundary.
summarize_args :: proc(args: map[string]json.Value) -> string {
	s := full_args(args)
	if len(s) <= 400 {
		return s
	}
	cut := 400
	for cut > 0 && (s[cut] & 0xC0) == 0x80 {
		cut -= 1
	}
	return strings.concatenate({s[:cut], "..."})
}

// Dispatches a single tool call: schema validation, permission evaluation,
// optional approval prompt, and execution.
dispatch_tool_call :: proc(
	engine: ^Permission_Engine,
	ctx: ^Tool_Context,
	call_id: string,
	tool_name: string,
	args: map[string]json.Value,
	tools: []Tool_Definition_Schema,
	opts: ^Tool_Dispatch_Options = nil,
) -> Durable_Tool_Result {
	started := now_ms()
	result := Durable_Tool_Result{
		call_id   = call_id,
		tool_name = tool_name,
		arguments = args,
		status    = .execution_error,
	}

	schema, found := find_tool_schema(tools, tool_name)
	if !found {
		result.status = .validation_failed
		result.is_error = true
		result.output = fmt.aprintf("Unknown tool: %s", tool_name)
		result.duration_ms = u64(now_ms() - started)
		return result
	}

	validation := validate_tool_arguments(schema, args)
	if !validation.valid {
		result.status = .validation_failed
		result.is_error = true
		b := strings.builder_make()
		fmt.sbprintf(&b, "Invalid arguments for tool '%s':", tool_name)
		for e in validation.errors {
			fmt.sbprintf(&b, "\n  - %s", e)
		}
		result.output = strings.to_string(b)
		result.duration_ms = u64(now_ms() - started)
		return result
	}

	// Effective policy = engine policy + dispatch option overrides.
	effective := permission_engine_new(engine.policy)
	if opts != nil {
		if v, ok := opts.auto_approve.?; ok {
			effective.policy.auto_approve = v
		}
		if v, ok := opts.allow_outside_workspace.?; ok {
			effective.policy.allow_outside_workspace = v
		}
		if v, ok := opts.allow_network.?; ok {
			effective.policy.allow_network = v
		}
	}

	ev := permission_engine_evaluate(effective, tool_name, args, ctx.workspace)
	approved := ev.allowed
	denied_reason := ev.reason.? or_else ""
	if !ev.allowed {
		requires_prompt, has_prompt := ev.requires_prompt.?
		if has_prompt && requires_prompt && ctx.confirm != nil {
			approval_available := true
			if opts != nil {
				if a, ok := opts.approval_available.?; ok {
					approval_available = a
				}
			}
			if approval_available {
				prompt := fmt.aprintf("Allow tool '%s'?\n  %s\nApprove? [y/N] ", tool_name, full_args(args))
				if ctx.confirm(ctx.confirm_ctx, prompt) {
					approved = true
				} else {
					denied_reason = fmt.aprintf("user denied permission for tool '%s'", tool_name)
				}
			}
		}
	}
	if !approved {
		result.status = .permission_denied
		result.is_error = true
		reason := len(denied_reason) > 0 ? denied_reason : fmt.aprintf("permission denied for tool '%s'", tool_name)
		result.output = fmt.aprintf("Permission denied: %s", reason)
		result.duration_ms = u64(now_ms() - started)
		return result
	}

	output, is_err := execute_tool(tool_name, args, ctx)
	result.output = output
	result.is_error = is_err
	result.status = is_err ? .execution_error : .success
	result.duration_ms = u64(now_ms() - started)
	return result
}
