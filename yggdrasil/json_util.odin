package yggdrasil

// Small helpers over `core:encoding/json` used across the port.

import "core:encoding/json"
import "core:strings"

// Parses strict JSON. Integers become json.Integer (not Float).
json_parse :: proc(data: string) -> (json.Value, bool) {
	v, err := json.parse(transmute([]u8)data, .JSON, true)
	if err != .None {
		return nil, false
	}
	return v, true
}

// Deep-copies a parsed JSON value into fresh allocations (marshal + parse),
// so the source parse tree can be destroyed afterwards.
clone_json_value :: proc(v: json.Value) -> json.Value {
	s := json_value_to_string(v)
	out, ok := json_parse(s)
	delete(s)
	if !ok {
		return json.Value(json.Object{})
	}
	return out
}

// Destroys a parsed JSON tree (pairs with json_parse's default allocator).
json_free :: proc(v: json.Value) {
	json.destroy_value(v)
}

// Marshals a value to a JSON string. Uses enum member names for enums (matching serde string enums).
json_marshal_string :: proc(v: any) -> string {
	data, err := json.marshal(v, json.Marshal_Options{use_enum_names = true})
	if err != nil {
		return ""
	}
	return string(data)
}

json_value_to_string :: proc(v: json.Value) -> string {
	data, err := json.marshal(v)
	if err != nil {
		return ""
	}
	return string(data)
}

json_get :: proc(v: json.Value, key: string) -> (json.Value, bool) {
	obj, ok := v.(json.Object)
	if !ok {
		return nil, false
	}
	val, found := obj[key]
	return val, found
}

json_get_string :: proc(v: json.Value, key: string) -> (string, bool) {
	inner, ok := json_get(v, key)
	if !ok {
		return "", false
	}
	return json_value_as_string(inner)
}

json_get_i64 :: proc(v: json.Value, key: string) -> (i64, bool) {
	inner, ok := json_get(v, key)
	if !ok {
		return 0, false
	}
	return json_value_as_i64(inner)
}

json_get_bool :: proc(v: json.Value, key: string) -> (bool, bool) {
	inner, ok := json_get(v, key)
	if !ok {
		return false, false
	}
	b, ok2 := inner.(json.Boolean)
	return bool(b), ok2
}

json_value_as_string :: proc(v: json.Value) -> (string, bool) {
	s, ok := v.(json.String)
	return string(s), ok
}

json_value_as_i64 :: proc(v: json.Value) -> (i64, bool) {
	#partial switch x in v {
	case json.Integer: return i64(x), true
	case json.Float:   return i64(x), true
	}
	return 0, false
}

json_value_as_f64 :: proc(v: json.Value) -> (f64, bool) {
	#partial switch x in v {
	case json.Integer: return f64(x), true
	case json.Float:   return f64(x), true
	}
	return 0, false
}

json_value_as_bool :: proc(v: json.Value) -> (bool, bool) {
	b, ok := v.(json.Boolean)
	return bool(b), ok
}

json_value_as_array :: proc(v: json.Value) -> (json.Array, bool) {
	a, ok := v.(json.Array)
	return a, ok
}

json_value_as_object :: proc(v: json.Value) -> (json.Object, bool) {
	o, ok := v.(json.Object)
	return o, ok
}

// Builds a JSON object from ordered key/value strings: values are inserted verbatim (must be valid JSON).
json_object_from_raw :: proc(pairs: ..string) -> string {
	b := strings.builder_make()
	strings.write_byte(&b, '{')
	for i := 0; i + 1 < len(pairs); i += 2 {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		strings.write_string(&b, json_quote(pairs[i]))
		strings.write_byte(&b, ':')
		strings.write_string(&b, pairs[i + 1])
	}
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

// Encodes a string as a JSON string literal (with quotes).
json_quote :: proc(s: string) -> string {
	b := strings.builder_make_len_cap(0, len(s) + 2)
	strings.write_byte(&b, '"')
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		switch c {
		case '"':  strings.write_string(&b, `\"`)
		case '\\': strings.write_string(&b, `\\`)
		case '\n': strings.write_string(&b, `\n`)
		case '\r': strings.write_string(&b, `\r`)
		case '\t': strings.write_string(&b, `\t`)
		case 0x08: strings.write_string(&b, `\b`)
		case 0x0c: strings.write_string(&b, `\f`)
		case:
			if c < 0x20 {
				hex := "0123456789abcdef"
				strings.write_string(&b, `\u00`)
				strings.write_byte(&b, hex[c >> 4])
				strings.write_byte(&b, hex[c & 0x0f])
			} else {
				strings.write_byte(&b, c)
			}
		}
	}
	strings.write_byte(&b, '"')
	return strings.to_string(b)
}
