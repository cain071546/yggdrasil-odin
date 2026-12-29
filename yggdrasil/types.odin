package yggdrasil

// Core domain types shared across Yggdrasil.
// Faithful port of `crates/yggdrasil-core/src/types.rs`.

import "core:encoding/json"
import "core:strings"

// JSON-schema property describing a tool parameter.
Tool_Parameter_Property :: struct {
	param_type:  string                                    `json:"type"`,
	description: Maybe(string)                             `json:"description,omitempty"`,
	enum_values: Maybe([]string)                           `json:"enum,omitempty"`,
	items:       Maybe(^Tool_Parameter_Property)           `json:"items,omitempty"`,
	properties:  Maybe(map[string]Tool_Parameter_Property) `json:"properties,omitempty"`,
	required:    Maybe([]string)                           `json:"required,omitempty"`,
}

// Top-level JSON schema object for tool parameters.
Tool_Parameters :: struct {
	schema_type: string                             `json:"type"`,
	properties:  map[string]Tool_Parameter_Property `json:"properties"`,
	required:    Maybe([]string)                    `json:"required,omitempty"`,
}

tool_parameters_default :: proc() -> Tool_Parameters {
	return Tool_Parameters{
		schema_type = "object",
		properties  = make(map[string]Tool_Parameter_Property),
	}
}

// Serializable metadata for a tool definition.
Tool_Definition_Schema :: struct {
	name:        string          `json:"name"`,
	description: string          `json:"description"`,
	parameters:  Tool_Parameters `json:"parameters"`,
}

// Result returned by executing a tool.
Tool_Result :: struct {
	result:   string      `json:"result"`,
	is_error: Maybe(bool) `json:"isError,omitempty"`,
}

// Image attachment included on a chat message.
Chat_Image :: struct {
	url:  string        `json:"url"`,
	name: Maybe(string) `json:"name,omitempty"`,
}

// Role of a message in chat history.
Message_Role :: enum {
	system,
	user,
	assistant,
	tool,
}

message_role_as_str :: proc(role: Message_Role) -> string {
	switch role {
	case .system:    return "system"
	case .user:      return "user"
	case .assistant: return "assistant"
	case .tool:      return "tool"
	}
	return "user"
}

parse_message_role :: proc(s: string) -> (Message_Role, bool) {
	lower := strings.to_lower(strings.trim_space(s), context.temp_allocator)
	switch lower {
	case "system":    return .system, true
	case "user":      return .user, true
	case "assistant": return .assistant, true
	case "tool":      return .tool, true
	}
	return .user, false
}

// Arguments carried by a tool call: either a raw JSON string or a parsed JSON value.
Tool_Call_Arguments :: union {
	string,
	json.Value,
}

// Function invocation descriptor within a tool call.
Tool_Call_Function :: struct {
	name:      string              `json:"name"`,
	arguments: Tool_Call_Arguments `json:"arguments"`,
}

// Single tool call emitted by an assistant message.
Tool_Call :: struct {
	id:        Maybe(string)     `json:"id,omitempty"`,
	call_type: Maybe(string)     `json:"type,omitempty"`,
	function:  Tool_Call_Function `json:"function"`,
}

// Message exchanged with an LLM provider.
Chat_Message :: struct {
	role:         Message_Role        `json:"role"`,
	content:      string              `json:"content"`,
	images:       Maybe([]Chat_Image) `json:"images,omitempty"`,
	name:         Maybe(string)       `json:"name,omitempty"`,
	tool_call_id: Maybe(string)       `json:"tool_call_id,omitempty"`,
	tool_calls:   Maybe([]Tool_Call)  `json:"tool_calls,omitempty"`,
	reasoning_content: Maybe(string)  `json:"reasoning_content,omitempty"`,
	stop_reason:       Maybe(string)  `json:"stop_reason,omitempty"`,
}

// Supported LLM provider identifiers.
Provider_Type :: enum {
	ollama,
	openai,
	lmstudio,
	vllm,
	llamacpp,
	gemini,
	anthropic,
	openrouter,
	groq,
	nim,
	nvidia,
	apinex,
}

provider_type_all := [12]Provider_Type{
	.ollama, .openai, .lmstudio, .vllm, .llamacpp, .gemini,
	.anthropic, .openrouter, .groq, .nim, .nvidia, .apinex,
}

provider_type_as_str :: proc(p: Provider_Type) -> string {
	switch p {
	case .ollama:     return "ollama"
	case .openai:     return "openai"
	case .lmstudio:   return "lmstudio"
	case .vllm:       return "vllm"
	case .llamacpp:   return "llamacpp"
	case .gemini:     return "gemini"
	case .anthropic:  return "anthropic"
	case .openrouter: return "openrouter"
	case .groq:       return "groq"
	case .nim:        return "nim"
	case .nvidia:     return "nvidia"
	case .apinex:     return "apinex"
	}
	return "ollama"
}

// Returns true if this provider sends prompts to a remote cloud API.
provider_type_is_cloud :: proc(p: Provider_Type) -> bool {
	switch p {
	case .openai, .gemini, .anthropic, .openrouter, .groq, .nim, .nvidia, .apinex:
		return true
	case .ollama, .lmstudio, .vllm, .llamacpp:
		return false
	}
	return false
}

parse_provider_type :: proc(s: string) -> (Provider_Type, bool) {
	lower := strings.to_lower(strings.trim_space(s), context.temp_allocator)
	switch lower {
	case "ollama":     return .ollama, true
	case "openai":     return .openai, true
	case "lmstudio":   return .lmstudio, true
	case "vllm":       return .vllm, true
	case "llamacpp":   return .llamacpp, true
	case "gemini":     return .gemini, true
	case "anthropic":  return .anthropic, true
	case "openrouter": return .openrouter, true
	case "groq":       return .groq, true
	case "nim":        return .nim, true
	case "nvidia":     return .nvidia, true
	case "apinex":     return .apinex, true
	}
	return .ollama, false
}

// Reasoning / thinking effort level.
Thinking_Level :: enum {
	off,
	minimal,
	low,
	medium,
	high,
	xhigh,
	max,
	on,
}

thinking_level_as_str :: proc(l: Thinking_Level) -> string {
	switch l {
	case .off:     return "off"
	case .minimal: return "minimal"
	case .low:     return "low"
	case .medium:  return "medium"
	case .high:    return "high"
	case .xhigh:   return "xhigh"
	case .max:     return "max"
	case .on:      return "on"
	}
	return "off"
}

parse_thinking_level :: proc(s: string) -> (Thinking_Level, bool) {
	lower := strings.to_lower(strings.trim_space(s), context.temp_allocator)
	switch lower {
	case "off":     return .off, true
	case "minimal": return .minimal, true
	case "low":     return .low, true
	case "medium":  return .medium, true
	case "high":    return .high, true
	case "xhigh":   return .xhigh, true
	case "max":     return .max, true
	case "on":      return .on, true
	}
	return .off, false
}

// Agent operating role.
Agent_Mode :: enum {
	worker,
	architect,
}

agent_mode_as_str :: proc(m: Agent_Mode) -> string {
	switch m {
	case .worker:    return "worker"
	case .architect: return "architect"
	}
	return "worker"
}

parse_agent_mode :: proc(s: string) -> (Agent_Mode, bool) {
	lower := strings.to_lower(strings.trim_space(s), context.temp_allocator)
	switch lower {
	case "worker":    return .worker, true
	case "architect": return .architect, true
	}
	return .worker, false
}

// Progress snapshot emitted during long-running shell commands.
Command_Progress :: struct {
	elapsed_ms:  u64           `json:"elapsedMs"`,
	last_output: Maybe(string) `json:"lastOutput,omitempty"`,
}

// Serializable runtime context fields matching TS `AgentContext`.
Agent_Context :: struct {
	fast_local:            Maybe(bool)           `json:"fastLocal,omitempty"`,
	demo_file:             Maybe(string)         `json:"demoFile,omitempty"`,
	session_dir:           Maybe(string)         `json:"sessionDir,omitempty"`,
	file_checkpoints_only: Maybe(bool)           `json:"fileCheckpointsOnly,omitempty"`,
	thinking_level:        Maybe(Thinking_Level) `json:"thinkingLevel,omitempty"`,
	cwd:                   string                `json:"cwd"`,
	auto_approve:          bool                  `json:"autoApprove"`,
	allow_test_edits:      Maybe(bool)           `json:"allowTestEdits,omitempty"`,
	model:                 string                `json:"model"`,
	ollama_host:           string                `json:"ollamaHost"`,
	provider:              Maybe(Provider_Type)  `json:"provider,omitempty"`,
	api_base:              Maybe(string)         `json:"apiBase,omitempty"`,
	api_key:               Maybe(string)         `json:"apiKey,omitempty"`,
	num_ctx:               Maybe(u32)            `json:"numCtx,omitempty"`,
	interactive:           Maybe(bool)           `json:"interactive,omitempty"`,
	trust_project_mcp:     Maybe(bool)           `json:"trustProjectMcp,omitempty"`,
	hardware_profile:      Maybe(json.Value)     `json:"hardwareProfile,omitempty"`,
	architect_model:       Maybe(string)         `json:"architectModel,omitempty"`,
	small_model:           Maybe(string)         `json:"smallModel,omitempty"`,
	mode:                  Maybe(Agent_Mode)     `json:"mode,omitempty"`,
	llama_config:          Maybe(json.Value)     `json:"llamaConfig,omitempty"`,
	stagnation_thresholds: Maybe(json.Value)     `json:"stagnationThresholds,omitempty"`,
	max_output_tokens:     Maybe(u32)            `json:"maxOutputTokens,omitempty"`,
	reasoning_budget:      Maybe(u32)            `json:"reasoningBudget,omitempty"`,
	command_timeout_ms:    Maybe(u64)            `json:"commandTimeoutMs,omitempty"`,
}

agent_context_default :: proc() -> Agent_Context {
	return Agent_Context{
		cwd         = "",
		model       = "",
		ollama_host = "http://127.0.0.1:11434",
	}
}
