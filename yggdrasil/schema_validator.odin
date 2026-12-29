package yggdrasil

// Tool argument schema validation (simplified port of `engine/schema_validator.rs`).
// Validates required fields and basic JSON types against a Tool_Definition_Schema.

import "core:encoding/json"
import "core:fmt"
import "core:strings"

@(private = "file")
type_matches :: proc(expected: string, v: json.Value) -> bool {
	switch expected {
	case "string":
		_, ok := v.(json.String)
		return ok
	case "number":
		#partial switch _ in v {
		case json.Integer, json.Float:
			return true
		}
		return false
	case "integer":
		_, ok := v.(json.Integer)
		return ok
	case "boolean":
		_, ok := v.(json.Boolean)
		return ok
	case "array":
		_, ok := v.(json.Array)
		return ok
	case "object":
		_, ok := v.(json.Object)
		return ok
	}
	return true
}

@(private = "file")
validate_property :: proc(path: string, prop: Tool_Parameter_Property, v: json.Value, errors: ^[dynamic]string) {
	if !type_matches(prop.param_type, v) {
		append(errors, fmt.aprintf("%s: expected %s", path, prop.param_type))
		return
	}
	if prop.param_type == "array" {
		if item_prop, has := prop.items.?; has {
			if arr, ok := v.(json.Array); ok {
				for item, i in arr {
					validate_property(fmt.aprintf("%s[%d]", path, i), item_prop^, item, errors)
				}
			}
		}
	}
	if prop.param_type == "object" {
		if props, has := prop.properties.?; has {
			if obj, ok := v.(json.Object); ok {
				for req in (prop.required.? or_else []string{}) {
					if _, exists := obj[req]; !exists {
						append(errors, fmt.aprintf("%s.%s: required field missing", path, req))
					}
				}
				for k, sub in props {
					if val, exists := obj[k]; exists {
						validate_property(fmt.aprintf("%s.%s", path, k), sub, val, errors)
					}
				}
			}
		}
	}
	if enums, has := prop.enum_values.?; has && len(enums) > 0 {
		if s, ok := v.(json.String); ok {
			found := false
			lower := strings.to_lower(string(s), context.temp_allocator)
			for e in enums {
				if strings.to_lower(e, context.temp_allocator) == lower {
					found = true
					break
				}
			}
			if !found {
				append(errors, fmt.aprintf("%s: value must be one of %v", path, enums))
			}
		}
	}
}

// Validates `args` against the tool's parameters schema.
validate_tool_arguments :: proc(tool: Tool_Definition_Schema, args: map[string]json.Value) -> Tool_Validation_Result {
	errors := make([dynamic]string)
	for req in (tool.parameters.required.? or_else []string{}) {
		if _, exists := args[req]; !exists {
			append(&errors, fmt.aprintf("%s: required field missing", req))
		}
	}
	for k, prop in tool.parameters.properties {
		if v, exists := args[k]; exists {
			validate_property(k, prop, v, &errors)
		}
	}
	return Tool_Validation_Result{valid = len(errors) == 0, errors = errors[:]}
}
