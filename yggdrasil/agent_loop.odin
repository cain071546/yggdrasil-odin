package yggdrasil

// Agent loop: send conversation to the provider, dispatch tool calls, feed
// results back, and repeat until the model produces a final answer.
// Simplified port of `crates/yggdrasil-core/src/agent/loop_runner.rs`.

import "core:encoding/json"
import "core:fmt"
import "core:strings"

Agent_Event_Kind :: enum {
	text,
	reasoning,
	tool_call,
	tool_result,
	info,
	error,
	turn_end,
}

Agent_Event :: struct {
	kind:         Agent_Event_Kind,
	text:         string,
	tool_name:    string,
	tool_call_id: string,
	output:       string,
	is_error:     bool,
	duration_ms:  u64,
}

Agent_Event_Sink :: struct {
	emit: #type proc(ctx: rawptr, event: Agent_Event),
	ctx:  rawptr,
}

Agent_Loop :: struct {
	provider:                ^Llm_Provider,
	tool_ctx:                ^Tool_Context,
	permission_engine:       ^Permission_Engine,
	sink:                    Agent_Event_Sink,
	messages:                [dynamic]Chat_Message,
	system_prompt:           string,
	tools:                   []Tool_Definition_Schema,
	max_steps:               int,
	max_output_tokens:       Maybe(u32),
	cancel_requested:        ^bool,
	total_prompt_tokens:     u64,
	total_completion_tokens: u64,
	total_tokens:            u64,
	total_tool_calls:        u64,
	total_model_calls:       u64,
}

@(private = "file")
agent_emit :: proc(loop: ^Agent_Loop, event: Agent_Event) {
	if loop.sink.emit != nil {
		loop.sink.emit(loop.sink.ctx, event)
	}
}

// Initializes the agent loop with the canonical tool set.
agent_loop_init :: proc(loop: ^Agent_Loop, provider: ^Llm_Provider, tool_ctx: ^Tool_Context, engine: ^Permission_Engine, system_prompt: string) {
	loop^ = Agent_Loop{}
	loop.provider = provider
	loop.tool_ctx = tool_ctx
	loop.permission_engine = engine
	loop.system_prompt = system_prompt
	loop.tools = canonical_tool_schemas()
	if tool_ctx != nil && tool_ctx.mcp != nil && len(tool_ctx.mcp.schemas) > 0 {
		// MCP tools ride along with the built-ins (direct listing, like
		// OpenCode servers with codemode:false).
		merged := make([dynamic]Tool_Definition_Schema)
		append(&merged, ..loop.tools)
		append(&merged, ..tool_ctx.mcp.schemas)
		loop.tools = merged[:]
	}
	loop.max_steps = 24
	loop.messages = make([dynamic]Chat_Message)
	agent_loop_reset(loop)
}

// Clears conversation history back to the system prompt.
agent_loop_reset :: proc(loop: ^Agent_Loop) {
	clear(&loop.messages)
	append(&loop.messages, Chat_Message{role = .system, content = loop.system_prompt})
}

@(private = "file")
truncate_tool_message :: proc(s: string) -> string {
	max := 40000
	if len(s) <= max {
		return s
	}
	return strings.concatenate({s[:max], "\n... (tool output truncated)"})
}

@(private = "file")
call_id_for :: proc(tc: Provider_Tool_Call, index: int, ts: u64) -> string {
	if id, ok := tc.id.?; ok && len(id) > 0 {
		return id
	}
	return fmt.aprintf("call_%d_%d", ts, index)
}

// Runs one user prompt through the agent loop. Returns the final assistant text
// and whether the run completed without an unrecoverable error.
agent_loop_run :: proc(loop: ^Agent_Loop, user_prompt: string) -> (string, bool) {
	if loop.provider == nil || loop.tool_ctx == nil || loop.permission_engine == nil {
		agent_emit(loop, Agent_Event{kind = .error, text = "agent loop is not initialized"})
		return "agent loop is not initialized", false
	}
	if len(loop.tools) == 0 {
		loop.tools = canonical_tool_schemas()
	}
	append(&loop.messages, Chat_Message{role = .user, content = user_prompt})

	max_steps := loop.max_steps
	if max_steps <= 0 {
		max_steps = 24
	}
	last_text := ""
	for step in 0..<max_steps {
		if loop.cancel_requested != nil && loop.cancel_requested^ {
			agent_emit(loop, Agent_Event{kind = .info, text = "Run cancelled."})
			return last_text, false
		}

		options := Chat_Options{}
		if mt, ok := loop.max_output_tokens.?; ok && mt > 0 {
			options.max_tokens = mt
		}
		options.tool_choice = Tool_Choice.auto

		resp, perr := provider_chat(loop.provider, loop.messages[:], loop.tools, &options)
		if !provider_error_is_ok(perr) {
			msg := fmt.aprintf("Provider error: %s", perr.message)
			agent_emit(loop, Agent_Event{kind = .error, text = msg})
			return msg, false
		}
		loop.total_model_calls += 1
		if usage, has_usage := resp.usage.?; has_usage {
			loop.total_prompt_tokens += usage.prompt_tokens
			loop.total_completion_tokens += usage.completion_tokens
			loop.total_tokens += usage.total_tokens
		}

		if rc, ok := resp.reasoning_content.?; ok && len(rc) > 0 {
			agent_emit(loop, Agent_Event{kind = .reasoning, text = rc})
		}
		if len(resp.content) > 0 {
			agent_emit(loop, Agent_Event{kind = .text, text = resp.content})
			last_text = resp.content
		}

		p_calls, has_calls := resp.tool_calls.?
		if !has_calls || len(p_calls) == 0 {
			// Final answer.
			assistant := Chat_Message{role = .assistant, content = resp.content}
			if rc, ok := resp.reasoning_content.?; ok && len(rc) > 0 {
				assistant.reasoning_content = rc
			}
			if sr, ok := resp.stop_reason.?; ok && len(sr) > 0 {
				assistant.stop_reason = sr
			}
			append(&loop.messages, assistant)
			agent_emit(loop, Agent_Event{kind = .turn_end, text = resp.content})
			return resp.content, true
		}

		// Convert provider tool calls into stored tool calls + tool messages.
		ts := now_ms()
		tool_calls := make([]Tool_Call, len(p_calls))
		call_ids := make([]string, len(p_calls))
		for tc, i in p_calls {
			id := call_id_for(tc, i, ts)
			call_ids[i] = id
			// Normalize arguments to a JSON object when possible.
			args_val: Tool_Call_Arguments
			switch a in tc.function.arguments {
			case string:
				if parsed, ok := json_parse(a); ok {
					args_val = parsed
				} else if len(strings.trim_space(a)) == 0 {
					args_val = json.Value(json.Object{})
				} else {
					args_val = a
				}
			case json.Value:
				args_val = a
			}
			call_type := tc.call_type.? or_else "function"
			tool_calls[i] = Tool_Call{
				id        = id,
				call_type = call_type,
				function  = Tool_Call_Function{name = tc.function.name, arguments = args_val},
			}
		}
		assistant := Chat_Message{
			role       = .assistant,
			content    = resp.content,
			tool_calls = tool_calls,
		}
		if rc, ok := resp.reasoning_content.?; ok && len(rc) > 0 {
			assistant.reasoning_content = rc
		}
		if sr, ok := resp.stop_reason.?; ok && len(sr) > 0 {
			assistant.stop_reason = sr
		}
		append(&loop.messages, assistant)

		// Execute each tool call in order.
		for tc, i in p_calls {
			call_id := call_ids[i]
			tool_name := tc.function.name
			args_map: map[string]json.Value
			if parsed_map, ok := parse_tool_arguments_to_map(tool_calls[i].function.arguments); ok {
				args_map = parsed_map
			} else {
				args_map = make(map[string]json.Value)
			}
			if args_map == nil {
				args_map = make(map[string]json.Value)
			}

			agent_emit(loop, Agent_Event{
				kind         = .tool_call,
				tool_name    = tool_name,
				tool_call_id = call_id,
				text         = summarize_args(args_map),
			})

			// Keep auto-approve in sync with the mutable tool context.
			loop.permission_engine.policy.auto_approve = loop.tool_ctx.auto_approve
			loop.permission_engine.policy.allow_network = loop.tool_ctx.allow_network
			if loop.tool_ctx.allow_outside_workspace {
				loop.permission_engine.policy.allow_outside_workspace = true
			}

			result := dispatch_tool_call(loop.permission_engine, loop.tool_ctx, call_id, tool_name, args_map, loop.tools)
			loop.total_tool_calls += 1
			agent_emit(loop, Agent_Event{
				kind         = .tool_result,
				tool_name    = tool_name,
				tool_call_id = call_id,
				output       = result.output,
				is_error     = result.is_error,
				duration_ms  = result.duration_ms,
			})

			append(&loop.messages, Chat_Message{
				role         = .tool,
				content      = truncate_tool_message(result.output),
				name         = tool_name,
				tool_call_id = call_id,
			})
		}

		if step == max_steps - 1 {
			agent_emit(loop, Agent_Event{kind = .info, text = fmt.aprintf("Reached maximum of %d steps for this turn.", max_steps)})
		}
	}
	agent_emit(loop, Agent_Event{kind = .turn_end, text = last_text})
	return last_text, true
}
