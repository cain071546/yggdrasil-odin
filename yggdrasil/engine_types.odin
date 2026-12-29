package yggdrasil

// Execution engine state and result contracts.
// Port of `crates/yggdrasil-core/src/engine/types.rs`.

import "core:encoding/json"

// High-level state machine state for an agent turn execution.
Execution_State :: enum {
	idle,
	initializing,
	prompt_processing,
	model_querying,
	evaluating_outcome,
	validating_tools,
	requesting_permissions,
	executing_tools,
	verifying,
	repairing,
	recovering,
	completed,
	failed,
	halted,
}

execution_state_as_str :: proc(s: Execution_State) -> string {
	switch s {
	case .idle:                   return "idle"
	case .initializing:           return "initializing"
	case .prompt_processing:      return "prompt_processing"
	case .model_querying:         return "model_querying"
	case .evaluating_outcome:     return "evaluating_outcome"
	case .validating_tools:       return "validating_tools"
	case .requesting_permissions: return "requesting_permissions"
	case .executing_tools:        return "executing_tools"
	case .verifying:              return "verifying"
	case .repairing:              return "repairing"
	case .recovering:             return "recovering"
	case .completed:              return "completed"
	case .failed:                 return "failed"
	case .halted:                 return "halted"
	}
	return "idle"
}

// Outcome of validating tool arguments against a tool's JSON schema.
Tool_Validation_Result :: struct {
	valid:  bool,
	errors: []string,
}

// Terminal durable outcome status for a dispatched tool invocation.
Durable_Tool_Status :: enum {
	success,
	validation_failed,
	permission_denied,
	execution_error,
	blocked,
	cancelled,
}

durable_tool_status_as_str :: proc(s: Durable_Tool_Status) -> string {
	switch s {
	case .success:           return "success"
	case .validation_failed: return "validation_failed"
	case .permission_denied: return "permission_denied"
	case .execution_error:   return "execution_error"
	case .blocked:           return "blocked"
	case .cancelled:         return "cancelled"
	}
	return "success"
}

// Before/after content and hash record for a mutating file tool invocation.
File_Change_Record :: struct {
	path:           string,
	changed:        bool,
	content_before: Maybe(string),
	content_after:  Maybe(string),
	hash_before:    Maybe(string),
	hash_after:     Maybe(string),
}

// Durable structured record produced by dispatching a single tool call.
Durable_Tool_Result :: struct {
	call_id:      string,
	tool_name:    string,
	arguments:    map[string]json.Value,
	status:       Durable_Tool_Status,
	output:       string,
	is_error:     bool,
	duration_ms:  u64,
	file_changes: Maybe(File_Change_Record),
}

// Result of evaluating whether a tool call is permitted to execute.
Permission_Evaluation :: struct {
	allowed:         bool,
	reason:          Maybe(string),
	requires_prompt: Maybe(bool),
}

// Per-dispatch permission and runtime policy overrides.
Tool_Dispatch_Options :: struct {
	auto_approve:            Maybe(bool),
	allow_outside_workspace: Maybe(bool),
	allow_network:           Maybe(bool),
	approval_available:      Maybe(bool),
	interactive:             Maybe(bool),
	authorized_for_cloud:    Maybe(bool),
}
