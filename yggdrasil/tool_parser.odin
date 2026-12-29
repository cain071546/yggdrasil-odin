package yggdrasil

// Fallback tool-call extraction from assistant text.
// Port of `crates/yggdrasil-core/src/tool_parser.rs` using manual scanners
// (no regex dependency) for the six rescue strategies.

import "core:encoding/json"
import "core:fmt"
import "core:strings"

DEFAULT_KNOWN_TOOLS := []string{
	"view_file",
	"edit_file",
	"multi_edit_file",
	"write_file",
	"run_command",
	"list_dir",
	"search_code",
	"batch_read_files",
	"fetch_web",
	"search_web",
	"delegate_task",
}

Normalized_Tool_Call_Function :: struct {
	name:      string,
	arguments: map[string]json.Value,
}

Normalized_Tool_Call :: struct {
	id:        string,
	call_type: string,
	function:  Normalized_Tool_Call_Function,
}

Tool_Parse_Result :: struct {
	tool_calls:     []Normalized_Tool_Call,
	cleaned_text:   string,
	has_tool_calls: bool,
}

@(private = "file")
call_seq: u64 = 0

@(private = "file")
next_call_id :: proc(index: int) -> string {
	ts := now_ms()
	seq := call_seq
	call_seq += 1
	return fmt.aprintf("call_%d_%d_%d", ts, seq, index)
}

@(private = "file")
has_unsafe_key :: proc(obj: json.Object) -> bool {
	for k in obj {
		if k == "__proto__" || k == "constructor" || k == "prototype" {
			return true
		}
	}
	return false
}

@(private = "file")
parse_object_safe :: proc(s: string) -> (map[string]json.Value, bool) {
	parsed, ok := json_parse(s)
	if !ok {
		return nil, false
	}
	obj, is_obj := parsed.(json.Object)
	if !is_obj || has_unsafe_key(obj) {
		return nil, false
	}
	return json_object_to_map(obj), true
}

@(private = "file")
normalize_arguments_value :: proc(v: json.Value) -> map[string]json.Value {
	#partial switch x in v {
	case json.Null:
		return make(map[string]json.Value)
	case json.Boolean:
		if !bool(x) {
			return make(map[string]json.Value)
		}
		return make(map[string]json.Value)
	case json.Object:
		if has_unsafe_key(x) {
			return make(map[string]json.Value)
		}
		return json_object_to_map(x)
	case json.String:
		return normalize_string_arguments(string(x))
	}
	return make(map[string]json.Value)
}

@(private = "file")
normalize_string_arguments :: proc(raw: string) -> map[string]json.Value {
	trimmed := strings.trim_space(raw)
	if len(trimmed) == 0 {
		return make(map[string]json.Value)
	}
	if parsed, ok := json_parse(trimmed); ok {
		if obj, is_obj := parsed.(json.Object); is_obj {
			if has_unsafe_key(obj) {
				return make(map[string]json.Value)
			}
			return json_object_to_map(obj)
		}
		m := make(map[string]json.Value)
		m["value"] = parsed
		return m
	}
	// Relaxed single-quote fallback: convert to double quotes and retry.
	if len(trimmed) >= 2 && trimmed[0] == '{' {
		replaced, _ := strings.replace_all(trimmed, "'", `"`)
		if parsed, ok := json_parse(replaced); ok {
			if obj, is_obj := parsed.(json.Object); is_obj {
				if has_unsafe_key(obj) {
					return make(map[string]json.Value)
				}
				return json_object_to_map(obj)
			}
		}
	}
	// key=value pairs fallback.
	m := make(map[string]json.Value)
	kvs := parse_kwargs(trimmed)
	for k, v in kvs {
		m[k] = v
	}
	return m
}

@(private = "file")
parse_kwargs :: proc(args_str: string) -> map[string]json.Value {
	out := make(map[string]json.Value)
	i := 0
	n := len(args_str)
	for i < n {
		for i < n && (args_str[i] == ' ' || args_str[i] == '\t' || args_str[i] == ',' || args_str[i] == '\n' || args_str[i] == '\r' || args_str[i] == '(' || args_str[i] == ')') {
			i += 1
		}
		if i >= n {
			break
		}
		ks := i
		for i < n && (args_str[i] == '_' || args_str[i] == '-' || args_str[i] == '.' ||
			(args_str[i] >= 'a' && args_str[i] <= 'z') || (args_str[i] >= 'A' && args_str[i] <= 'Z') ||
			(args_str[i] >= '0' && args_str[i] <= '9')) {
			i += 1
		}
		key := args_str[ks:i]
		for i < n && (args_str[i] == ' ' || args_str[i] == '\t') { i += 1 }
		if i >= n || args_str[i] != '=' {
			// Skip until next comma.
			for i < n && args_str[i] != ',' { i += 1 }
			continue
		}
		i += 1
		for i < n && (args_str[i] == ' ' || args_str[i] == '\t') { i += 1 }
		if i >= n {
			break
		}
		if args_str[i] == '"' || args_str[i] == '\'' {
			quote := args_str[i]
			i += 1
			b := strings.builder_make()
			for i < n {
				c := args_str[i]
				if c == '\\' && i + 1 < n {
					next := args_str[i + 1]
					switch next {
					case 'n': strings.write_byte(&b, '\n')
					case 't': strings.write_byte(&b, '\t')
					case 'r': strings.write_byte(&b, '\r')
					case: strings.write_byte(&b, next)
					}
					i += 2
					continue
				}
				if c == quote {
					i += 1
					break
				}
				strings.write_byte(&b, c)
				i += 1
			}
			if len(key) > 0 {
				out[key] = strings.to_string(b)
			}
		} else {
			vs := i
			for i < n && args_str[i] != ',' && args_str[i] != ')' && args_str[i] != ' ' && args_str[i] != '\n' {
				i += 1
			}
			raw := strings.trim_space(args_str[vs:i])
			if len(key) > 0 {
				if raw == "true" {
					out[key] = true
				} else if raw == "false" {
					out[key] = false
				} else if raw == "null" {
					out[key] = nil
				} else if parsed, ok := json_parse(raw); ok {
					out[key] = parsed
				} else {
					out[key] = raw
				}
			}
		}
	}
	return out
}

@(private = "file")
extract_args_field :: proc(parsed: map[string]json.Value) -> (json.Value, bool) {
	for key in ([]string{"arguments", "parameters", "args"}) {
		if v, ok := parsed[key]; ok {
			return v, true
		}
	}
	return nil, false
}

@(private = "file")
push_call :: proc(calls: ^[dynamic]Normalized_Tool_Call, name: string, args: map[string]json.Value) {
	append(calls, Normalized_Tool_Call{
		id        = next_call_id(len(calls^)),
		call_type = "function",
		function  = Normalized_Tool_Call_Function{name = name, arguments = args},
	})
}

@(private = "file")
index_from_ci :: proc(hay, needle: string, start: int) -> int {
	if len(needle) == 0 {
		return start
	}
	s := start
	if s < 0 {
		s = 0
	}
	limit := len(hay) - len(needle)
	for i := s; i <= limit; i += 1 {
		match := true
		for j := 0; j < len(needle); j += 1 {
			a := hay[i + j]
			b := needle[j]
			if a >= 'A' && a <= 'Z' { a += 32 }
			if b >= 'A' && b <= 'Z' { b += 32 }
			if a != b {
				match = false
				break
			}
		}
		if match {
			return i
		}
	}
	return -1
}

@(private = "file")
find_from :: proc(hay, needle: string, start: int) -> int {
	s := start
	if s < 0 {
		s = 0
	}
	idx := strings.index(hay[s:], needle)
	return idx < 0 ? -1 : s + idx
}

// Returns the index just past the matching closing brace for a JSON object
// starting at `start` (which must point at '{'), or -1.
@(private = "file")
find_object_end :: proc(s: string, start: int) -> int {
	depth := 0
	in_str := false
	esc := false
	for i := start; i < len(s); i += 1 {
		c := s[i]
		if in_str {
			if esc {
				esc = false
			} else if c == '\\' {
				esc = true
			} else if c == '"' {
				in_str = false
			}
			continue
		}
		if c == '"' {
			in_str = true
		} else if c == '{' {
			depth += 1
		} else if c == '}' {
			depth -= 1
			if depth == 0 {
				return i + 1
			}
		}
	}
	return -1
}

@(private = "file")
field_name_from_block :: proc(block: string) -> string {
	// Finds `"name" : "value"`.
	pos := index_from_ci(block, `"name"`, 0)
	if pos < 0 {
		return ""
	}
	i := pos + 6
	for i < len(block) && (block[i] == ' ' || block[i] == '\t' || block[i] == '\n' || block[i] == '\r') { i += 1 }
	if i >= len(block) || block[i] != ':' {
		return ""
	}
	i += 1
	for i < len(block) && (block[i] == ' ' || block[i] == '\t' || block[i] == '\n' || block[i] == '\r') { i += 1 }
	if i >= len(block) || block[i] != '"' {
		return ""
	}
	i += 1
	start := i
	for i < len(block) && block[i] != '"' {
		i += 1
	}
	return strings.trim_space(block[start:i])
}

// Strategy 1: <tool_call>{...}</tool_call>
@(private = "file")
extract_xml_tool_calls :: proc(content: string, calls: ^[dynamic]Normalized_Tool_Call) -> (string, bool) {
	cleaned := strings.builder_make()
	pos := 0
	found := false
	for {
		open := index_from_ci(content, "<tool_call>", pos)
		if open < 0 {
			break
		}
		close := index_from_ci(content, "</tool_call>", open + 11)
		if close < 0 {
			break
		}
		strings.write_string(&cleaned, content[pos:open])
		block := strings.trim_space(content[open + 11:close])
		if parsed, ok := parse_object_safe(block); ok {
			if name_val, has := parsed["name"]; has {
				if name, ok_n := json_value_as_string(name_val); ok_n && len(strings.trim_space(name)) > 0 {
					args := make(map[string]json.Value)
					if av, has_a := extract_args_field(parsed); has_a {
						args = normalize_arguments_value(av)
					}
					push_call(calls, strings.trim_space(name), args)
					found = true
				}
			}
		} else {
			name := field_name_from_block(block)
			if len(name) > 0 {
				push_call(calls, name, make(map[string]json.Value))
				found = true
			}
		}
		pos = close + 12
	}
	if !found {
		return content, false
	}
	strings.write_string(&cleaned, content[pos:])
	return strings.trim_space(strings.to_string(cleaned)), true
}

// Strategy 2: <function=name>...</function> or <call:name>...</call>
@(private = "file")
extract_function_tags :: proc(content: string, calls: ^[dynamic]Normalized_Tool_Call) -> (string, bool) {
	cleaned := strings.builder_make()
	pos := 0
	found := false
	for pos < len(content) {
		idx_fn := index_from_ci(content, "<function", pos)
		idx_call := index_from_ci(content, "<call", pos)
		open := -1
		tag := ""
		if idx_fn >= 0 && (idx_call < 0 || idx_fn < idx_call) {
			open = idx_fn
			tag = "function"
		} else if idx_call >= 0 {
			open = idx_call
			tag = "call"
		}
		if open < 0 {
			break
		}
		sep := open + 1 + len(tag)
		if sep >= len(content) {
			break
		}
		// Must be followed by separator '=', ':' or whitespace, then name up to '>'.
		if content[sep] != '=' && content[sep] != ':' && content[sep] != ' ' && content[sep] != '\t' {
			strings.write_string(&cleaned, content[pos:open + 1])
			pos = open + 1
			continue
		}
		gt := find_from(content, ">", sep)
		if gt < 0 {
			break
		}
		name := strings.trim_space(content[sep + 1:gt])
		close_tag := strings.concatenate({"</", tag, ">"})
		close := index_from_ci(content, close_tag, gt + 1)
		if close < 0 {
			break
		}
		strings.write_string(&cleaned, content[pos:open])
		body := content[gt + 1:close]
		if len(name) > 0 {
			args := normalize_string_arguments(body)
			push_call(calls, name, args)
			found = true
		}
		pos = close + len(close_tag)
	}
	if !found {
		return content, false
	}
	strings.write_string(&cleaned, content[pos:])
	return strings.trim_space(strings.to_string(cleaned)), true
}

// Strategy 3: fenced code blocks ```tool_call / ```json containing a tool call object.
@(private = "file")
extract_code_blocks :: proc(content: string, calls: ^[dynamic]Normalized_Tool_Call) -> (string, bool) {
	cleaned := strings.builder_make()
	pos := 0
	found := false
	for {
		open := find_from(content, "```", pos)
		if open < 0 {
			break
		}
		nl := find_from(content, "\n", open + 3)
		if nl < 0 {
			break
		}
		tag := strings.trim_space(content[open + 3:nl])
		close := find_from(content, "```", nl + 1)
		if close < 0 {
			break
		}
		body := content[nl + 1:close]
		used := false
		if tag == "tool_call" || tag == "json" || len(tag) == 0 {
			trimmed := strings.trim_space(body)
			if parsed, ok := parse_object_safe(trimmed); ok {
				if name_val, has := parsed["name"]; has {
					if name, ok_n := json_value_as_string(name_val); ok_n && len(strings.trim_space(name)) > 0 {
						args := make(map[string]json.Value)
						if av, has_a := extract_args_field(parsed); has_a {
							args = normalize_arguments_value(av)
						}
						push_call(calls, strings.trim_space(name), args)
						used = true
						found = true
					}
				}
			}
		}
		if used {
			strings.write_string(&cleaned, content[pos:open])
		} else {
			strings.write_string(&cleaned, content[pos:close + 3])
		}
		pos = close + 3
	}
	if !found {
		return content, false
	}
	strings.write_string(&cleaned, content[pos:])
	return strings.trim_space(strings.to_string(cleaned)), true
}

// Strategy 4: python-style `tool_name(key="val", ...)` on its own line.
@(private = "file")
extract_python_calls :: proc(content: string, known_tools: []string, calls: ^[dynamic]Normalized_Tool_Call) -> (string, bool) {
	cleaned := strings.builder_make()
	found := false
	// Work line by line; a call may span multiple lines only in the simplest case.
	lines := strings.split(content, "\n")
	for line in lines {
		trimmed := strings.trim_space(line)
		matched_name := ""
		paren := -1
		for t in known_tools {
			name := strings.trim_space(t)
			if len(name) == 0 {
				continue
			}
			if strings.has_prefix(trimmed, name) {
				rest := strings.trim_left_space(trimmed[len(name):])
				if len(rest) > 0 && rest[0] == '(' {
					matched_name = name
					paren = strings.index_byte(trimmed, '(')
					break
				}
			}
		}
		if len(matched_name) == 0 || paren < 0 {
			strings.write_string(&cleaned, line)
			strings.write_byte(&cleaned, '\n')
			continue
		}
		close := strings.last_index_byte(trimmed, ')')
		if close < paren {
			strings.write_string(&cleaned, line)
			strings.write_byte(&cleaned, '\n')
			continue
		}
		tail := strings.trim_space(trimmed[close + 1:])
		if len(tail) != 0 {
			strings.write_string(&cleaned, line)
			strings.write_byte(&cleaned, '\n')
			continue
		}
		arg_str := trimmed[paren + 1:close]
		push_call(calls, matched_name, parse_kwargs(arg_str))
		found = true
	}
	if !found {
		return content, false
	}
	out := strings.trim_right_space(strings.to_string(cleaned))
	return out, true
}

// Strategy 5: embedded `{"name": "...", "arguments": {...}}`.
@(private = "file")
extract_embedded_json :: proc(content: string, calls: ^[dynamic]Normalized_Tool_Call) -> (string, bool) {
	cleaned := strings.builder_make()
	pos := 0
	found := false
	for {
		idx := index_from_ci(content, "{", pos)
		handled := false
		for idx >= 0 {
			// Skip whitespace after '{', then expect a quoted "name".
			j := idx + 1
			for j < len(content) && (content[j] == ' ' || content[j] == '\t' || content[j] == '\n' || content[j] == '\r') { j += 1 }
			if index_from_ci(content, `"name"`, j) == j {
				end := find_object_end(content, idx)
				if end > idx {
					obj_str := content[idx:end]
					if parsed, ok := parse_object_safe(obj_str); ok {
						if name_val, has := parsed["name"]; has {
							if name, ok_n := json_value_as_string(name_val); ok_n && len(strings.trim_space(name)) > 0 {
								if av, has_a := extract_args_field(parsed); has_a {
									if _, is_obj := av.(json.Object); is_obj {
										strings.write_string(&cleaned, content[pos:idx])
										args := normalize_arguments_value(av)
										push_call(calls, strings.trim_space(name), args)
										found = true
										pos = end
										idx = index_from_ci(content, "{", pos)
										handled = true
										continue
									}
								}
							}
						}
					}
				}
			}
			idx = index_from_ci(content, "{", idx + 1)
		}
		if !handled {
			break
		}
	}
	if !found {
		return content, false
	}
	strings.write_string(&cleaned, content[pos:])
	return strings.trim_space(strings.to_string(cleaned)), true
}

// Extracts fallback tool calls from assistant content with a custom list of names.
extract_tool_calls_with_tools :: proc(content: string, known_tools: []string) -> Tool_Parse_Result {
	if len(content) == 0 {
		return Tool_Parse_Result{cleaned_text = ""}
	}
	calls := make([dynamic]Normalized_Tool_Call)

	if cleaned, ok := extract_xml_tool_calls(content, &calls); ok {
		return Tool_Parse_Result{tool_calls = calls[:], cleaned_text = cleaned, has_tool_calls = len(calls) > 0}
	}
	clear(&calls)
	if cleaned, ok := extract_function_tags(content, &calls); ok {
		return Tool_Parse_Result{tool_calls = calls[:], cleaned_text = cleaned, has_tool_calls = len(calls) > 0}
	}
	clear(&calls)
	if cleaned, ok := extract_code_blocks(content, &calls); ok {
		return Tool_Parse_Result{tool_calls = calls[:], cleaned_text = cleaned, has_tool_calls = len(calls) > 0}
	}
	clear(&calls)
	if cleaned, ok := extract_python_calls(content, known_tools, &calls); ok {
		return Tool_Parse_Result{tool_calls = calls[:], cleaned_text = cleaned, has_tool_calls = len(calls) > 0}
	}
	clear(&calls)
	if cleaned, ok := extract_embedded_json(content, &calls); ok {
		return Tool_Parse_Result{tool_calls = calls[:], cleaned_text = cleaned, has_tool_calls = len(calls) > 0}
	}
	clear(&calls)

	// 6. Entire text is a JSON object with a string `name` field.
	trimmed := strings.trim_space(content)
	if len(trimmed) >= 2 && trimmed[0] == '{' && trimmed[len(trimmed) - 1] == '}' {
		if parsed, ok := parse_object_safe(trimmed); ok {
			if name_val, has := parsed["name"]; has {
				if name, ok_n := json_value_as_string(name_val); ok_n && len(strings.trim_space(name)) > 0 {
					args := make(map[string]json.Value)
					if av, has_a := extract_args_field(parsed); has_a {
						args = normalize_arguments_value(av)
					}
					push_call(&calls, strings.trim_space(name), args)
					return Tool_Parse_Result{tool_calls = calls[:], cleaned_text = "", has_tool_calls = len(calls) > 0}
				}
			}
		}
	}
	return Tool_Parse_Result{cleaned_text = content, has_tool_calls = false}
}

// Extracts fallback tool calls from assistant content.
extract_tool_calls :: proc(content: string) -> Tool_Parse_Result {
	return extract_tool_calls_with_tools(content, DEFAULT_KNOWN_TOOLS)
}
