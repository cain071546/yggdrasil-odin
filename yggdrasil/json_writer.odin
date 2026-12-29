package yggdrasil

// Lightweight streaming JSON writer for building request payloads.

import "core:fmt"
import "core:strings"

Json_Writer :: struct {
	b:         strings.Builder,
	stack:     [dynamic]bool,
	after_key: bool,
}

jw_init :: proc(w: ^Json_Writer) {
	w.b = strings.builder_make()
	w.stack = make([dynamic]bool)
	w.after_key = false
}

jw_destroy :: proc(w: ^Json_Writer) {
	strings.builder_destroy(&w.b)
	delete(w.stack)
}

jw_string :: proc(w: ^Json_Writer) -> string {
	return strings.to_string(w.b)
}

@(private = "file")
jw_before_value :: proc(w: ^Json_Writer) {
	if w.after_key {
		w.after_key = false
		return
	}
	if len(w.stack) == 0 {
		return
	}
	if w.stack[len(w.stack) - 1] {
		strings.write_byte(&w.b, ',')
	} else {
		w.stack[len(w.stack) - 1] = true
	}
}

jw_key :: proc(w: ^Json_Writer, key: string) {
	top := len(w.stack) - 1
	if w.stack[top] {
		strings.write_byte(&w.b, ',')
	} else {
		w.stack[top] = true
	}
	strings.write_string(&w.b, json_quote(key))
	strings.write_byte(&w.b, ':')
	w.after_key = true
}

jw_begin_object :: proc(w: ^Json_Writer) {
	jw_before_value(w)
	strings.write_byte(&w.b, '{')
	append(&w.stack, false)
}

jw_end_object :: proc(w: ^Json_Writer) {
	pop(&w.stack)
	strings.write_byte(&w.b, '}')
}

jw_begin_array :: proc(w: ^Json_Writer) {
	jw_before_value(w)
	strings.write_byte(&w.b, '[')
	append(&w.stack, false)
}

jw_end_array :: proc(w: ^Json_Writer) {
	pop(&w.stack)
	strings.write_byte(&w.b, ']')
}

// Writes a raw JSON fragment verbatim.
jw_raw :: proc(w: ^Json_Writer, raw: string) {
	jw_before_value(w)
	strings.write_string(&w.b, raw)
}

jw_string_value :: proc(w: ^Json_Writer, s: string) {
	jw_before_value(w)
	// Inline quoting straight into the writer buffer: json_quote() would
	// allocate a temp string per value (leaked at every call site).
	strings.write_byte(&w.b, '"')
	for i in 0..<len(s) {
		c := s[i]
		switch c {
		case '"': strings.write_string(&w.b, "\\\"")
		case '\\': strings.write_string(&w.b, "\\\\")
		case '\n': strings.write_string(&w.b, "\\n")
		case '\r': strings.write_string(&w.b, "\\r")
		case '\t': strings.write_string(&w.b, "\\t")
		case 0x08: strings.write_string(&w.b, "\\b")
		case 0x0c: strings.write_string(&w.b, "\\f")
		case:
			if c < 0x20 {
				hex := "0123456789abcdef"
				strings.write_string(&w.b, "\\u00")
				strings.write_byte(&w.b, hex[c >> 4])
				strings.write_byte(&w.b, hex[c & 0x0f])
			} else {
				strings.write_byte(&w.b, c)
			}
		}
	}
	strings.write_byte(&w.b, '"')
}

jw_int :: proc(w: ^Json_Writer, v: i64) {
	jw_before_value(w)
	strings.write_string(&w.b, fmt.tprintf("%d", v))
}

jw_uint :: proc(w: ^Json_Writer, v: u64) {
	jw_before_value(w)
	strings.write_string(&w.b, fmt.tprintf("%d", v))
}

jw_float :: proc(w: ^Json_Writer, v: f64) {
	jw_before_value(w)
	strings.write_string(&w.b, fmt.tprintf("%v", v))
}

jw_bool :: proc(w: ^Json_Writer, v: bool) {
	jw_before_value(w)
	strings.write_string(&w.b, v ? "true" : "false")
}

jw_null :: proc(w: ^Json_Writer) {
	jw_before_value(w)
	strings.write_string(&w.b, "null")
}

// Writes `null` for an absent Maybe, otherwise the contained string.
jw_maybe_string :: proc(w: ^Json_Writer, key: string, v: Maybe(string)) {
	if s, ok := v.?; ok {
		jw_key(w, key)
		jw_string_value(w, s)
	}
}

jw_maybe_int :: proc(w: ^Json_Writer, key: string, v: Maybe(i64)) {
	if i, ok := v.?; ok {
		jw_key(w, key)
		jw_int(w, i)
	}
}

jw_maybe_bool :: proc(w: ^Json_Writer, key: string, v: Maybe(bool)) {
	if b, ok := v.?; ok {
		jw_key(w, key)
		jw_bool(w, b)
	}
}
