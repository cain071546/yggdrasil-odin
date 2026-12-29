package yggdrasil

// Provider request/response types, usage statistics, model capabilities,
// streaming event chunks, and provider interface.
// Port of `crates/yggdrasil-core/src/providers/types.rs`.

import "core:encoding/json"
import "core:strings"

// Error surfaced by LLM provider operations.
Provider_Error_Kind :: enum {
	none,
	request,
	transport,
	malformed_response,
	timeout,
	cancelled,
	unsupported,
}

Provider_Error :: struct {
	kind:    Provider_Error_Kind,
	message: string,
}

provider_ok :: proc() -> Provider_Error {
	return Provider_Error{kind = .none}
}

provider_err :: proc(kind: Provider_Error_Kind, message: string) -> Provider_Error {
	return Provider_Error{kind = kind, message = message}
}

provider_error_is_ok :: proc(e: Provider_Error) -> bool {
	return e.kind == .none
}

// Normalized tool call emitted in a provider response.
Provider_Tool_Call_Function :: struct {
	name:      string,
	arguments: Tool_Call_Arguments,
}

// Tool call item attached to `Chat_Provider_Response`.
Provider_Tool_Call :: struct {
	id:                Maybe(string),
	call_type:         Maybe(string),
	function:          Provider_Tool_Call_Function,
	thought_signature: Maybe(string),
}

// Token usage, prompt-cache, and timing telemetry returned by a provider.
Provider_Usage :: struct {
	prompt_tokens:              u64,
	completion_tokens:          u64,
	total_tokens:               u64,
	duration_ms:                f64,
	tokens_per_second:          f64,
	prefill_tokens_per_second:  Maybe(f64),
	prompt_ms:                  Maybe(f64),
	predicted_ms:               Maybe(f64),
	cache_read_tokens:          Maybe(u64),
	cache_creation_tokens:      Maybe(u64),
	reasoning_tokens:           Maybe(u64),
}

// Complete response from a single LLM chat turn.
Chat_Provider_Response :: struct {
	content:           string,
	reasoning_content: Maybe(string),
	tool_calls:        Maybe([]Provider_Tool_Call),
	stop_reason:       Maybe(string),
	usage:             Maybe(Provider_Usage),
}

// Tool selection strategy for chat requests.
Tool_Choice :: enum {
	auto,
	no_tools,
	required,
}

// Thinking configuration passed to reasoning-capable providers.
Thinking_Option :: struct {
	enabled:       Maybe(bool),
	kind:          Maybe(string),
	budget_tokens: Maybe(u32),
	effort:        Maybe(string),
}

thinking_option_enabled :: proc(enabled: bool) -> Thinking_Option {
	return Thinking_Option{enabled = enabled}
}

// Callback invoked for streamed tokens / reasoning tokens.
Token_Callback :: #type proc(ctx: rawptr, text: string)

// Optional generation parameters passed to a provider chat call.
Chat_Options :: struct {
	tool_choice:       Maybe(Tool_Choice),
	max_tokens:        Maybe(u32),
	repeat_penalty:    Maybe(f64),
	presence_penalty:  Maybe(f64),
	frequency_penalty: Maybe(f64),
	temperature:       Maybe(f64),
	grammar:           Maybe(string),
	timeout_ms:        Maybe(u64),
	on_token:          Token_Callback,
	on_token_ctx:      rawptr,
	on_reasoning:      Token_Callback,
	on_reasoning_ctx:  rawptr,
	thinking:          Maybe(Thinking_Option),
}

// Capability matrix describing a model/provider pair.
Model_Capabilities :: struct {
	supports_tool_calling:           bool,
	supports_streaming:              bool,
	supports_structured_output:      bool,
	supports_thinking:               bool,
	supports_usage_reporting:        bool,
	max_context_tokens:              u32,
	max_output_tokens:               u32,
	default_output_tokens:           u32,
	cost_per_million_input_tokens:   Maybe(f64),
	cost_per_million_output_tokens:  Maybe(f64),
}

// Discriminator for streaming response events.
Stream_Chunk_Type :: enum {
	text_delta,
	tool_call_delta,
	thought_delta,
	usage,
	done,
	error,
}

// Incremental tool-call fragment within a `Model_Stream_Chunk`.
Stream_Tool_Call_Delta :: struct {
	index:          int,
	id:             Maybe(string),
	name:           Maybe(string),
	arguments_delta: Maybe(string),
}

// Minimal token usage payload emitted during streaming.
Stream_Usage :: struct {
	prompt_tokens:     u64,
	completion_tokens: u64,
	total_tokens:      u64,
}

// Single event yielded by a streaming LLM call.
Model_Stream_Chunk :: struct {
	chunk_type:  Stream_Chunk_Type,
	text:        Maybe(string),
	tool_call:   Maybe(Stream_Tool_Call_Delta),
	thought:     Maybe(string),
	usage:       Maybe(Stream_Usage),
	stop_reason: Maybe(string),
	error:       Maybe(string),
}

// Normalized request passed to streaming providers.
Normalized_Model_Request :: struct {
	model:    string,
	messages: []Chat_Message,
	tools:    Maybe([]Tool_Definition_Schema),
	options:  Maybe(Chat_Options),
}

// Context and output limits optionally reported by a provider.
Model_Limits :: struct {
	max_output_tokens: Maybe(u32),
}

// Infers default capabilities from a model identifier and optional context size.
get_default_capabilities :: proc(model: string, num_ctx: Maybe(u32)) -> Model_Capabilities {
	m := strings.to_lower(model, context.temp_allocator)
	is_cloud := strings.has_prefix(m, "gemini") || strings.has_prefix(m, "claude") ||
		strings.has_prefix(m, "gpt-") || strings.has_prefix(m, "o1") ||
		strings.has_prefix(m, "o3") || strings.contains(m, "groq")

	valid_ctx: Maybe(u32)
	if c, ok := num_ctx.?; ok && c > 0 {
		valid_ctx = c
	}
	max_context: u32
	if c, ok := valid_ctx.?; ok {
		max_context = c
	} else {
		max_context = is_cloud ? 128_000 : 32_768
	}
	max_output: u32 = 8_192

	if strings.has_prefix(m, "gemini") {
		max_context = valid_ctx.? if valid_ctx != nil else 1_048_576
		max_output = 8_192
	} else if strings.has_prefix(m, "claude") {
		max_context = valid_ctx.? if valid_ctx != nil else 200_000
		max_output = 8_192
	} else if strings.contains(m, "35b") || strings.contains(m, "a3b") {
		max_context = valid_ctx.? if valid_ctx != nil else 262_144
		max_output = 4_096
	}

	return Model_Capabilities{
		supports_tool_calling      = true,
		supports_streaming         = true,
		supports_structured_output = is_cloud,
		supports_thinking          = strings.contains(m, "o1") || strings.contains(m, "o3") ||
			strings.contains(m, "r1") || strings.contains(m, "thinking") || strings.contains(m, "3.8"),
		supports_usage_reporting   = true,
		max_context_tokens         = max_context,
		max_output_tokens          = max_output,
		default_output_tokens      = is_cloud ? 8_192 : 4_096,
	}
}

// ---- Tool-call argument helpers ----

// Returns the JSON text of tool-call arguments.
tool_call_arguments_json_string :: proc(a: Tool_Call_Arguments) -> string {
	switch x in a {
	case string:
		return x
	case json.Value:
		return json_value_to_string(x)
	}
	return "{}"
}

// Copies a json.Object into a plain map.
json_object_to_map :: proc(obj: json.Object) -> map[string]json.Value {
	m := make(map[string]json.Value)
	for k, v in obj {
		m[k] = v
	}
	return m
}

// Converts an argument map into a JSON object tool-call argument value.
tool_args_from_map :: proc(m: map[string]json.Value) -> Tool_Call_Arguments {
	obj := make(json.Object)
	for k, v in m {
		obj[k] = v
	}
	return json.Value(obj)
}

// Parses tool-call arguments (string or value) into an arguments map.
parse_tool_arguments_to_map :: proc(a: Tool_Call_Arguments) -> (map[string]json.Value, bool) {
	switch x in a {
	case string:
		parsed, ok := json_parse(x)
		if !ok {
			return nil, false
		}
		obj, is_obj := parsed.(json.Object)
		if !is_obj {
			return nil, false
		}
		return json_object_to_map(obj), true
	case json.Value:
		obj, is_obj := x.(json.Object)
		if !is_obj {
			return nil, false
		}
		return json_object_to_map(obj), true
	}
	return nil, false
}
