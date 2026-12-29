package yggdrasil

// Chat implementations for the five provider backends and non-chat helpers.
// Port of `providers/openai_compatible.rs`, `providers/ollama.rs`,
// `providers/anthropic.rs`, `providers/gemini.rs` (non-streaming paths;
// streamed tokens are delivered via callbacks once a response completes).

import "core:encoding/json"
import "core:fmt"
import "core:strings"

// ---------- shared helpers ----------

@(private = "file")
json_get_u64 :: proc(v: json.Value, key: string) -> u64 {
	if n, ok := json_get_i64(v, key); ok && n >= 0 {
		return u64(n)
	}
	return 0
}

@(private = "file")
json_get_u64_maybe :: proc(v: json.Value, key: string) -> Maybe(u64) {
	if n, ok := json_get_i64(v, key); ok && n >= 0 {
		return u64(n)
	}
	return nil
}

@(private = "file")
jw_write_schema_prop :: proc(w: ^Json_Writer, prop: Tool_Parameter_Property) {
	jw_begin_object(w)
	jw_key(w, "type"); jw_string_value(w, prop.param_type)
	if d, ok := prop.description.?; ok {
		jw_key(w, "description"); jw_string_value(w, d)
	}
	if en, ok := prop.enum_values.?; ok && len(en) > 0 {
		jw_key(w, "enum"); jw_begin_array(w)
		for e in en {
			jw_string_value(w, e)
		}
		jw_end_array(w)
	}
	if it, ok := prop.items.?; ok {
		jw_key(w, "items"); jw_write_schema_prop(w, it^)
	}
	if pr, ok := prop.properties.?; ok {
		jw_key(w, "properties"); jw_begin_object(w)
		for k, sub in pr {
			jw_key(w, k); jw_write_schema_prop(w, sub)
		}
		jw_end_object(w)
	}
	if rq, ok := prop.required.?; ok && len(rq) > 0 {
		jw_key(w, "required"); jw_begin_array(w)
		for r in rq {
			jw_string_value(w, r)
		}
		jw_end_array(w)
	}
	jw_end_object(w)
}

// Serializes tool parameters into a JSON schema object string.
@(private = "file")
tools_json_schema :: proc(params: Tool_Parameters) -> string {
	w: Json_Writer
	jw_init(&w)
	defer jw_destroy(&w)
	jw_begin_object(&w)
	jw_key(&w, "type"); jw_string_value(&w, params.schema_type)
	jw_key(&w, "properties"); jw_begin_object(&w)
	for k, prop in params.properties {
		jw_key(&w, k); jw_write_schema_prop(&w, prop)
	}
	jw_end_object(&w)
	if rq, ok := params.required.?; ok && len(rq) > 0 {
		jw_key(&w, "required"); jw_begin_array(&w)
		for r in rq {
			jw_string_value(&w, r)
		}
		jw_end_array(&w)
	}
	jw_end_object(&w)
	// jw_destroy runs after the return value is evaluated, so clone the buffer.
	return strings.clone(jw_string(&w))
}

// Parses a tool-arguments JSON string into a map (lenient: malformed ->
// repair attempt via repair_truncated_json, else empty map).
@(private = "file")
parse_arguments_string :: proc(s: string) -> map[string]json.Value {
	parsed, ok := json_parse(s)
	if !ok {
		if repaired, rok := repair_truncated_json(s); rok {
			parsed, ok = json_parse(repaired)
		}
	}
	if !ok {
		return make(map[string]json.Value)
	}
	obj, is_obj := parsed.(json.Object)
	if !is_obj {
		return make(map[string]json.Value)
	}
	return json_object_to_map(obj)
}

// Converts a Tool_Call_Arguments into a json.Value object (for Ollama/Gemini style payloads).
@(private = "file")
arguments_to_object_value :: proc(a: Tool_Call_Arguments) -> json.Value {
	switch x in a {
	case string:
		parsed, ok := json_parse(x)
		if !ok {
			if repaired, rok := repair_truncated_json(x); rok {
				parsed, ok = json_parse(repaired)
			}
		}
		if ok {
			if _, is_obj := parsed.(json.Object); is_obj {
				return parsed
			}
		}
		return json.Object{}
	case json.Value:
		if _, is_obj := x.(json.Object); is_obj {
			return x
		}
		return json.Object{}
	}
	return json.Object{}
}

strip_data_url_prefix :: proc(url: string) -> string {
	rest, ok := cut_prefix(url, "data:")
	if !ok {
		return url
	}
	if !strings.has_prefix(strings.to_lower(rest, context.temp_allocator), "image/") {
		return url
	}
	marker := strings.index(rest, ";base64,")
	if marker >= 0 {
		return rest[marker + 8:]
	}
	return url
}

// Formats an OpenAI-compatible API error body into a Provider_Error.
@(private = "file")
format_openai_api_error :: proc(p: ^Llm_Provider, status: int, err_text: string) -> Provider_Error {
	parsed, ok := json_parse(err_text)
	if ok {
		err_msg := ""
		has_msg := false
		if err_val, has_err := json_get(parsed, "error"); has_err {
			if m, ok_m := json_get_string(err_val, "message"); ok_m {
				err_msg = m
				has_msg = true
			}
		}
		if !has_msg {
			if m, ok_m := json_get_string(parsed, "message"); ok_m {
				err_msg = m
				has_msg = true
			}
		}
		if has_msg {
			lower := strings.to_lower(err_msg, context.temp_allocator)
			is_billing := status == 402 || strings.contains(lower, "insufficient balance") ||
				strings.contains(lower, "top up") || strings.contains(lower, "billing")
			if is_billing {
				if strings.contains(p.api_base, "apinex") {
					return provider_err(.request, fmt.aprintf(
						"Insufficient APInex balance for model \"%s\".\n  • Top up credits at: https://apinex.bond/billing\n  • Or switch immediately to a free-tier model: /model free/deepseek-v4.1-flash or /model free/gemini-3.8-flash",
						p.model))
				}
				return provider_err(.request, fmt.aprintf("Insufficient account balance (402): %s", err_msg))
			}
			return provider_err(.request, fmt.aprintf("OpenAI API error (%d): %s", status, err_msg))
		}
	}
	return provider_err(.request, fmt.aprintf("OpenAI API error (%d): %s", status, err_text))
}

@(private = "file")
openai_headers :: proc(p: ^Llm_Provider, include_content_type: bool) -> [][2]string {
	headers := make([dynamic][2]string)
	if include_content_type {
		append(&headers, [2]string{"Content-Type", "application/json"})
	}
	for h in p.extra_headers {
		append(&headers, h)
	}
	if len(p.api_key) > 0 && p.api_key != "not-needed" {
		append(&headers, [2]string{"Authorization", strings.concatenate({"Bearer ", p.api_key})})
	}
	if strings.contains(p.api_base, "openrouter.ai") {
		has_ref := false
		has_title := false
		for h in headers {
			if h[0] == "HTTP-Referer" { has_ref = true }
			if h[0] == "X-Title" { has_title = true }
		}
		if !has_ref {
			append(&headers, [2]string{"HTTP-Referer", "https://github.com/yggdrasil/yggdrasil"})
		}
		if !has_title {
			append(&headers, [2]string{"X-Title", "Yggdrasil"})
		}
	}
	return headers[:]
}

@(private = "file")
provider_header_set :: proc(p: ^Llm_Provider, include_content_type: bool) -> [][2]string {
	switch p.kind {
	case .anthropic:
		headers := make([dynamic][2]string)
		if include_content_type {
			append(&headers, [2]string{"Content-Type", "application/json"})
		}
		append(&headers, [2]string{"x-api-key", p.api_key})
		append(&headers, [2]string{"anthropic-version", "2023-06-01"})
		append(&headers, [2]string{"anthropic-beta", "prompt-caching-2024-07-31"})
		return headers[:]
	case .gemini:
		return nil
	case .ollama:
		return nil
	case .openai_compatible, .llama_cpp:
		return openai_headers(p, include_content_type)
	}
	return nil
}

// ---------- dispatch ----------

provider_get_model :: proc(p: ^Llm_Provider) -> string {
	return p.model
}

provider_set_model :: proc(p: ^Llm_Provider, model: string) {
	p.model = model
}

provider_get_num_ctx :: proc(p: ^Llm_Provider) -> (u32, bool) {
	if p.num_ctx > 0 {
		return p.num_ctx, true
	}
	return 0, false
}

provider_set_num_ctx :: proc(p: ^Llm_Provider, num_ctx: u32) {
	p.num_ctx = num_ctx
}

provider_get_capabilities :: proc(p: ^Llm_Provider) -> (Model_Capabilities, bool) {
	if c, ok := p.capabilities.?; ok {
		return c, true
	}
	return {}, false
}

// Returns explicit capabilities, falling back to `get_default_capabilities`.
provider_get_model_capabilities :: proc(p: ^Llm_Provider) -> Model_Capabilities {
	if c, ok := p.capabilities.?; ok {
		return c
	}
	num_ctx: Maybe(u32)
	if p.num_ctx > 0 {
		num_ctx = p.num_ctx
	}
	return get_default_capabilities(p.model, num_ctx)
}

provider_is_healthy :: proc(p: ^Llm_Provider) -> bool {
	url := ""
	headers: [][2]string
	timeout := 4000
	switch p.kind {
	case .ollama:
		url = strings.concatenate({p.host, "/api/tags"})
	case .openai_compatible, .llama_cpp:
		url = strings.concatenate({p.api_base, "/models"})
		headers = openai_headers(p, false)
	case .anthropic:
		url = strings.concatenate({p.api_base, "/v1/models"})
		headers = provider_header_set(p, false)
	case .gemini:
		url = strings.concatenate({p.api_base, "/v1beta/models?key=", p.api_key})
	}
	res := http_request("GET", url, headers, "", timeout)
	okv := res.ok && res.status >= 200 && res.status < 300
	http_response_free(&res)
	return okv
}

// Fetches the model list from the provider, falling back to known static lists.
provider_get_available_models :: proc(p: ^Llm_Provider) -> []string {
	switch p.kind {
	case .ollama:
		url := strings.concatenate({p.host, "/api/tags"})
		res := http_request("GET", url, nil, "", 5000)
		models := make([dynamic]string)
		if res.ok && res.status >= 200 && res.status < 300 {
			if data, ok := json_parse(res.body); ok {
				defer json_free(data)
				if arr_val, ok_a := json_get(data, "models"); ok_a {
					if arr, ok_arr := json_value_as_array(arr_val); ok_arr {
						for item in arr {
							if name, ok_n := json_get_string(item, "name"); ok_n {
								append(&models, strings.clone(name))
							}
						}
					}
				}
			}
		}
		http_response_free(&res)
		if len(models) == 0 {
			append(&models, p.model)
		}
		return models[:]
	case .openai_compatible, .llama_cpp, .anthropic:
		url := strings.concatenate({p.api_base, "/models"})
		if p.kind == .llama_cpp {
			url = strings.concatenate({p.api_base, "/models"})
		}
		headers := provider_header_set(p, false)
		res := http_request("GET", url, headers, "", 5000)
		models := make([dynamic]string)
		if res.ok && res.status >= 200 && res.status < 300 {
			if data, ok := json_parse(res.body); ok {
				defer json_free(data)
				if arr_val, ok_a := json_get(data, "data"); ok_a {
					if arr, ok_arr := json_value_as_array(arr_val); ok_arr {
						for item in arr {
							if id, ok_i := json_get_string(item, "id"); ok_i && len(id) > 0 {
								append(&models, strings.clone(id))
							}
						}
					}
				}
			}
		}
		http_response_free(&res)
		if len(models) > 0 {
			return models[:]
		}
		return provider_fallback_models(p)
	case .gemini:
		url := strings.concatenate({p.api_base, "/v1beta/models?key=", p.api_key})
		res := http_request("GET", url, nil, "", 5000)
		models := make([dynamic]string)
		if res.ok && res.status >= 200 && res.status < 300 {
			if data, ok := json_parse(res.body); ok {
				defer json_free(data)
				if arr_val, ok_a := json_get(data, "models"); ok_a {
					if arr, ok_arr := json_value_as_array(arr_val); ok_arr {
						for item in arr {
							if name, ok_n := json_get_string(item, "name"); ok_n {
								append(&models, strings.clone(strings.trim_prefix(name, "models/")))
							}
						}
					}
				}
			}
		}
		http_response_free(&res)
		if len(models) > 0 {
			return models[:]
		}
		return provider_fallback_models(p)
	}
	return provider_fallback_models(p)
}

@(private = "file")
provider_fallback_models :: proc(p: ^Llm_Provider) -> []string {
	base := strings.to_lower(p.api_base, context.temp_allocator)
	out := make([dynamic]string)
	append(&out, p.model)
	candidates: []string
	if strings.contains(base, "groq.com") {
		candidates = {"qwen/qwen3.8-27b"}
	} else if strings.contains(base, "nvidia.com") {
		candidates = {"deepseek/deepseek-v4.1-flash"}
	} else if strings.contains(base, "openrouter.ai") {
		candidates = {"anthropic/claude-sonnet-5.5", "openai/gpt-6.1-sol", "google/gemini-3.8-flash", "deepseek/deepseek-v4.1-flash"}
	} else if strings.contains(base, "openai.com") {
		candidates = {"gpt-6.1-sol", "free/gpt-6-luna"}
	} else if strings.contains(base, "apinex") {
		candidates = {
			"free/deepseek-v4.1-flash", "free/gemini-3.8-flash", "free/qwen-3.8-max", "free/kimi-k3",
			"free/glm-5.3-flash", "free/claude-sonnet-4.6", "free/claude-opus-4.6", "free/muse-spark-1.3",
			"free/minimax-m3.1-flash", "free/gpt-6-luna", "claude-sonnet-5.5", "gpt-6.1-sol",
			"deepseek-v4.1-flash", "kimi-k2.8", "jev-1.13",
		}
	}
	for c in candidates {
		if c != p.model {
			append(&out, c)
		}
	}
	return out[:]
}

// Unified chat entry point. Delivers complete-response tokens to callbacks.
provider_chat :: proc(p: ^Llm_Provider, messages: []Chat_Message, tools: []Tool_Definition_Schema, options: ^Chat_Options = nil) -> (Chat_Provider_Response, Provider_Error) {
	resp: Chat_Provider_Response
	err: Provider_Error
	switch p.kind {
	case .ollama:
		resp, err = chat_ollama(p, messages, tools, options)
	case .openai_compatible, .llama_cpp:
		resp, err = chat_openai_compatible(p, messages, tools, options)
	case .anthropic:
		resp, err = chat_anthropic(p, messages, tools, options)
	case .gemini:
		resp, err = chat_gemini(p, messages, tools, options)
	}
	if !provider_error_is_ok(err) {
		return resp, err
	}
	if options != nil {
		if rc, ok := resp.reasoning_content.?; ok && len(rc) > 0 && options.on_reasoning != nil {
			options.on_reasoning(options.on_reasoning_ctx, rc)
		}
		if len(resp.content) > 0 && options.on_token != nil {
			options.on_token(options.on_token_ctx, resp.content)
		}
	}
	return resp, err
}

// ---------- OpenAI-compatible ----------

chat_openai_compatible :: proc(p: ^Llm_Provider, messages: []Chat_Message, tools: []Tool_Definition_Schema, options: ^Chat_Options) -> (Chat_Provider_Response, Provider_Error) {
	resp: Chat_Provider_Response
	started := now_ms()

	is_local := strings.contains(p.api_base, "localhost") || strings.contains(p.api_base, "127.0.0.1") ||
		strings.contains(p.api_base, "0.0.0.0")
	max_tokens: i64 = is_local ? 4096 : 8192
	temperature := 0.2
	// Local (CPU-MoE / mmap) backends can prefill very slowly; give them room.
	timeout_ms := is_local ? 600_000 : 120_000
	if options != nil {
		if v, ok := options.max_tokens.?; ok { max_tokens = i64(v) }
		if v, ok := options.temperature.?; ok { temperature = v }
		if v, ok := options.timeout_ms.?; ok { timeout_ms = int(v) }
	}

	w: Json_Writer
	jw_init(&w)
	defer jw_destroy(&w)
	jw_begin_object(&w)
	jw_key(&w, "model"); jw_string_value(&w, p.model)
	jw_key(&w, "messages"); jw_begin_array(&w)
	for m in messages {
		jw_begin_object(&w)
		jw_key(&w, "role"); jw_string_value(&w, message_role_as_str(m.role))
		jw_key(&w, "content")
		images, has_images := m.images.?
		if has_images && len(images) > 0 {
			jw_begin_array(&w)
			jw_begin_object(&w)
			jw_key(&w, "type"); jw_string_value(&w, "text")
			jw_key(&w, "text"); { rs := redact_secrets(m.content); jw_string_value(&w, rs); delete(rs) }
			jw_end_object(&w)
			for img in images {
				jw_begin_object(&w)
				jw_key(&w, "type"); jw_string_value(&w, "image_url")
				jw_key(&w, "image_url"); jw_begin_object(&w)
				jw_key(&w, "url"); jw_string_value(&w, img.url)
				jw_end_object(&w)
				jw_end_object(&w)
			}
			jw_end_array(&w)
		} else {
			{ rs := redact_secrets(m.content); jw_string_value(&w, rs); delete(rs) }
		}
		if tcs, ok := m.tool_calls.?; ok && len(tcs) > 0 {
			jw_key(&w, "tool_calls"); jw_begin_array(&w)
			for tc in tcs {
				jw_begin_object(&w)
				jw_key(&w, "id"); jw_string_value(&w, tc.id.? or_else "")
				jw_key(&w, "type"); jw_string_value(&w, "function")
				jw_key(&w, "function"); jw_begin_object(&w)
				jw_key(&w, "name"); jw_string_value(&w, tc.function.name)
				jw_key(&w, "arguments"); { aj := tool_call_arguments_json_string(tc.function.arguments); jw_string_value(&w, aj); delete(aj) }
				jw_end_object(&w)
				jw_end_object(&w)
			}
			jw_end_array(&w)
		}
		if name, ok := m.name.?; ok {
			jw_key(&w, "name"); jw_string_value(&w, name)
		}
		if id, ok := m.tool_call_id.?; ok {
			jw_key(&w, "tool_call_id"); jw_string_value(&w, id)
		}
		jw_end_object(&w)
	}
	jw_end_array(&w)
	jw_key(&w, "temperature"); jw_float(&w, temperature)
	jw_key(&w, "max_tokens"); jw_int(&w, max_tokens)

	if len(tools) > 0 {
		jw_key(&w, "tools"); jw_begin_array(&w)
		for t in tools {
			jw_begin_object(&w)
			jw_key(&w, "type"); jw_string_value(&w, "function")
			jw_key(&w, "function"); jw_begin_object(&w)
			jw_key(&w, "name"); jw_string_value(&w, t.name)
			jw_key(&w, "description"); jw_string_value(&w, t.description)
			sch := tools_json_schema(t.parameters)
			jw_key(&w, "parameters"); jw_raw(&w, sch); delete(sch)
			jw_end_object(&w)
			jw_end_object(&w)
		}
		jw_end_array(&w)
	}
	if options != nil {
		if tc, ok := options.tool_choice.?; ok {
			jw_key(&w, "tool_choice")
			switch tc {
			case .auto:     jw_string_value(&w, "auto")
			case .no_tools: jw_string_value(&w, "none")
			case .required: jw_string_value(&w, "required")
			}
		}
		if th, ok := options.thinking.?; ok {
			effort := ""
			has_effort := false
			if en, ok_e := th.enabled.?; ok_e {
				if !en { effort = "none"; has_effort = true }
			} else {
				kind := th.kind.? or_else ""
				budget: u32 = 1
				has_budget := false
				if b, ok_b := th.budget_tokens.?; ok_b { budget = b; has_budget = true }
				if kind == "disabled" || (has_budget && budget == 0) || (th.effort.? or_else "") == "none" {
					effort = "none"; has_effort = true
				} else if e, ok_e := th.effort.?; ok_e {
					effort = e; has_effort = true
				}
			}
			if has_effort {
				jw_key(&w, "reasoning_effort"); jw_string_value(&w, effort)
			}
		}
	}
	jw_end_object(&w)
	body := jw_string(&w)

	url := strings.concatenate({p.api_base, "/chat/completions"})
	headers := openai_headers(p, true)
	res := http_request("POST", url, headers, body, timeout_ms)
	if len(res.error) > 0 {
		emsg := fmt.aprintf("OpenAI-compatible request failed: %s", res.error)
		http_response_free(&res)
		return resp, provider_err(.transport, emsg)
	}
	if res.status < 200 || res.status >= 300 {
		perr := format_openai_api_error(p, res.status, res.body)
		http_response_free(&res)
		return resp, perr
	}
	data, ok := json_parse(res.body)
	http_response_free(&res) // parser copied what it needs; body bytes are dead now
	if !ok {
		return resp, provider_err(.malformed_response, "OpenAI-compatible JSON parse error")
	}
	// Retained strings are cloned below so the parse tree can be destroyed.
	defer json_free(data)
	duration_ms := f64(now_ms() - started)

	choice: json.Value
	if choices_val, has := json_get(data, "choices"); has {
		if arr, ok_a := json_value_as_array(choices_val); ok_a && len(arr) > 0 {
			choice = arr[0]
		}
	}
	if message, has_msg := json_get(choice, "message"); has_msg {
		if s, ok_s := json_get_string(message, "content"); ok_s {
			resp.content = strings.clone(s)
		}
		if s, ok_s := json_get_string(message, "reasoning_content"); ok_s && len(s) > 0 {
			resp.reasoning_content = strings.clone(s)
		}
		if tcs_val, has_tc := json_get(message, "tool_calls"); has_tc {
			if arr, ok_a := json_value_as_array(tcs_val); ok_a && len(arr) > 0 {
				calls := make([dynamic]Provider_Tool_Call)
				for tc in arr {
					func_val, _ := json_get(tc, "function")
					name, _ := json_get_string(func_val, "name")
					args := make(map[string]json.Value)
					if av, has_a := json_get(func_val, "arguments"); has_a {
						#partial switch x in av {
						case json.Object:
							if cloned, is_obj := clone_json_value(av).(json.Object); is_obj {
								args = json_object_to_map(cloned)
							}
						case json.String:
							args = parse_arguments_string(string(x))
						}
					}
					call := Provider_Tool_Call{
						call_type = "function",
						function  = Provider_Tool_Call_Function{name = strings.clone(name), arguments = tool_args_from_map(args)},
					}
					if id, ok_i := json_get_string(tc, "id"); ok_i {
						call.id = strings.clone(id)
					}
					append(&calls, call)
				}
				resp.tool_calls = calls[:]
			}
		}
	}
	if sr, ok_sr := json_get_string(choice, "finish_reason"); ok_sr && len(sr) > 0 {
		resp.stop_reason = strings.clone(sr)
	}

	usage := Provider_Usage{duration_ms = duration_ms}
	if usage_val, has_u := json_get(data, "usage"); has_u {
		usage.prompt_tokens = json_get_u64(usage_val, "prompt_tokens")
		usage.completion_tokens = json_get_u64(usage_val, "completion_tokens")
		usage.total_tokens = json_get_u64(usage_val, "total_tokens")
		if usage.total_tokens == 0 {
			usage.total_tokens = usage.prompt_tokens + usage.completion_tokens
		}
		if details, has_d := json_get(usage_val, "prompt_tokens_details"); has_d {
			usage.cache_read_tokens = json_get_u64_maybe(details, "cached_tokens")
		}
		if details, has_d := json_get(usage_val, "completion_tokens_details"); has_d {
			usage.reasoning_tokens = json_get_u64_maybe(details, "reasoning_tokens")
		}
	}
	if usage.completion_tokens > 0 && duration_ms > 0 {
		usage.tokens_per_second = f64(usage.completion_tokens) / (duration_ms / 1000.0)
	}
	resp.usage = usage
	return resp, provider_ok()
}

// ---------- Ollama ----------

chat_ollama :: proc(p: ^Llm_Provider, messages: []Chat_Message, tools: []Tool_Definition_Schema, options: ^Chat_Options) -> (Chat_Provider_Response, Provider_Error) {
	resp: Chat_Provider_Response
	started := now_ms()

	temperature := 0.1
	repeat_penalty := 1.1
	num_predict: i64 = 4096
	timeout_ms := 0
	if options != nil {
		if v, ok := options.temperature.?; ok { temperature = v }
		if v, ok := options.repeat_penalty.?; ok { repeat_penalty = v }
		if v, ok := options.max_tokens.?; ok { num_predict = i64(v) }
		if v, ok := options.timeout_ms.?; ok { timeout_ms = int(v) }
	}

	w: Json_Writer
	jw_init(&w)
	defer jw_destroy(&w)
	jw_begin_object(&w)
	jw_key(&w, "model"); jw_string_value(&w, p.model)
	jw_key(&w, "messages"); jw_begin_array(&w)
	for m in messages {
		jw_begin_object(&w)
		jw_key(&w, "role"); jw_string_value(&w, message_role_as_str(m.role))
		jw_key(&w, "content"); { rs := redact_secrets(m.content); jw_string_value(&w, rs); delete(rs) }
		if images, ok := m.images.?; ok && len(images) > 0 {
			jw_key(&w, "images"); jw_begin_array(&w)
			for img in images {
				jw_string_value(&w, strip_data_url_prefix(img.url))
			}
			jw_end_array(&w)
		}
		if tcs, ok := m.tool_calls.?; ok && len(tcs) > 0 {
			jw_key(&w, "tool_calls"); jw_begin_array(&w)
			for tc in tcs {
				jw_begin_object(&w)
				jw_key(&w, "function"); jw_begin_object(&w)
				jw_key(&w, "name"); jw_string_value(&w, tc.function.name)
				jw_key(&w, "arguments"); jw_raw(&w, json_value_to_string(arguments_to_object_value(tc.function.arguments)))
				jw_end_object(&w)
				jw_end_object(&w)
			}
			jw_end_array(&w)
		}
		jw_end_object(&w)
	}
	jw_end_array(&w)
	jw_key(&w, "stream"); jw_bool(&w, false)
	jw_key(&w, "options"); jw_begin_object(&w)
	jw_key(&w, "num_ctx"); jw_uint(&w, u64(p.num_ctx))
	jw_key(&w, "temperature"); jw_float(&w, temperature)
	jw_key(&w, "repeat_penalty"); jw_float(&w, repeat_penalty)
	jw_key(&w, "num_predict"); jw_int(&w, num_predict)
	jw_end_object(&w)
	if len(tools) > 0 {
		jw_key(&w, "tools"); jw_begin_array(&w)
		for t in tools {
			jw_begin_object(&w)
			jw_key(&w, "type"); jw_string_value(&w, "function")
			jw_key(&w, "function"); jw_begin_object(&w)
			jw_key(&w, "name"); jw_string_value(&w, t.name)
			jw_key(&w, "description"); jw_string_value(&w, t.description)
			jw_key(&w, "parameters"); { sch := tools_json_schema(t.parameters); jw_raw(&w, sch); delete(sch) }
			jw_end_object(&w)
			jw_end_object(&w)
		}
		jw_end_array(&w)
	}
	if options != nil {
		if th, ok := options.thinking.?; ok {
			flag := false
			has_flag := false
			if en, ok_e := th.enabled.?; ok_e {
				flag = en; has_flag = true
			} else {
				kind := th.kind.? or_else ""
				budget: u32 = 1
				has_budget := false
				if b, ok_b := th.budget_tokens.?; ok_b { budget = b; has_budget = true }
				if kind == "disabled" || (has_budget && budget == 0) {
					flag = false; has_flag = true
				} else if kind == "enabled" {
					flag = true; has_flag = true
				}
			}
			if has_flag {
				jw_key(&w, "think"); jw_bool(&w, flag)
			}
		}
	}
	jw_end_object(&w)
	body := jw_string(&w)

	url := strings.concatenate({p.host, "/api/chat"})
	res := http_request("POST", url, nil, body, timeout_ms)
	if len(res.error) > 0 {
		emsg := fmt.aprintf("Ollama request failed: %s", res.error)
		http_response_free(&res)
		return resp, provider_err(.transport, emsg)
	}
	if res.status < 200 || res.status >= 300 {
		emsg := fmt.aprintf("Ollama API error (%d): %s", res.status, res.body)
		http_response_free(&res)
		return resp, provider_err(.request, emsg)
	}
	data, ok := json_parse(res.body)
	http_response_free(&res)
	if !ok {
		return resp, provider_err(.malformed_response, "Ollama JSON parse error")
	}
	defer json_free(data)
	duration_ms := f64(now_ms() - started)

	if msg, has_msg := json_get(data, "message"); has_msg {
		if s, ok_s := json_get_string(msg, "content"); ok_s {
			resp.content = strings.clone(s)
		}
		if s, ok_s := json_get_string(msg, "thinking"); ok_s && len(s) > 0 {
			resp.reasoning_content = strings.clone(s)
		}
		calls := make([dynamic]Provider_Tool_Call)
		for &ec in extract_ollama_tool_calls(msg) {
			ec.function.name = strings.clone(ec.function.name)
			if eid, eok := ec.id.?; eok {
				ec.id = strings.clone(eid)
			}
			append(&calls, ec)
		}
		if len(calls) == 0 && len(resp.content) > 0 {
			parsed := extract_tool_calls(resp.content)
			if parsed.has_tool_calls {
				for c in parsed.tool_calls {
					append(&calls, Provider_Tool_Call{
						id        = c.id,
						call_type = c.call_type,
						function  = Provider_Tool_Call_Function{name = c.function.name, arguments = tool_args_from_map(c.function.arguments)},
					})
				}
				resp.content = parsed.cleaned_text
			}
		}
		if len(calls) > 0 {
			resp.tool_calls = calls[:]
		}
	}

	if sr, ok_sr := json_get_string(data, "done_reason"); ok_sr && len(sr) > 0 {
		resp.stop_reason = strings.clone(sr)
	} else {
		resp.stop_reason = "stop"
	}

	prompt_tokens := json_get_u64(data, "prompt_eval_count")
	completion_tokens := json_get_u64(data, "eval_count")
	prompt_eval_ns := json_get_u64(data, "prompt_eval_duration")
	eval_ns := json_get_u64(data, "eval_duration")

	usage := Provider_Usage{
		prompt_tokens     = prompt_tokens,
		completion_tokens = completion_tokens,
		total_tokens      = prompt_tokens + completion_tokens,
		duration_ms       = duration_ms,
	}
	if eval_ns > 0 {
		usage.tokens_per_second = f64(completion_tokens) / (f64(eval_ns) / 1e9)
	} else if completion_tokens > 0 && duration_ms > 0 {
		usage.tokens_per_second = f64(completion_tokens) / (duration_ms / 1000.0)
	}
	if prompt_eval_ns > 0 && prompt_tokens > 0 {
		usage.prefill_tokens_per_second = f64(prompt_tokens) / (f64(prompt_eval_ns) / 1e9)
		usage.prompt_ms = f64(prompt_eval_ns) / 1e6
	}
	if eval_ns > 0 {
		usage.predicted_ms = f64(eval_ns) / 1e6
	}
	resp.usage = usage
	return resp, provider_ok()
}

@(private = "file")
extract_ollama_tool_calls :: proc(msg: json.Value) -> []Provider_Tool_Call {
	out := make([dynamic]Provider_Tool_Call)
	tcs_val, has := json_get(msg, "tool_calls")
	if !has {
		return out[:]
	}
	arr, ok := json_value_as_array(tcs_val)
	if !ok {
		return out[:]
	}
	for item in arr {
		func_val, has_f := json_get(item, "function")
		if !has_f {
			continue
		}
		name, has_n := json_get_string(func_val, "name")
		if !has_n {
			continue
		}
		args := make(map[string]json.Value)
		if av, has_a := json_get(func_val, "arguments"); has_a {
			#partial switch x in av {
			case json.Object:
				args = json_object_to_map(x)
			case json.String:
				args = parse_arguments_string(string(x))
			}
		}
		call := Provider_Tool_Call{
			call_type = "function",
			function  = Provider_Tool_Call_Function{name = name, arguments = tool_args_from_map(args)},
		}
		if id, ok_i := json_get_string(item, "id"); ok_i {
			call.id = id
		}
		append(&out, call)
	}
	return out[:]
}

// ---------- Anthropic ----------

@(private = "file")
Anth_Msg :: struct {
	role:   string,
	blocks: [dynamic]string,
}

@(private = "file")
anth_push_block :: proc(msgs: ^[dynamic]Anth_Msg, role: string, block_json: string) {
	if len(msgs^) > 0 && msgs^[len(msgs^) - 1].role == role {
		append(&msgs^[len(msgs^) - 1].blocks, block_json)
		return
	}
	m := Anth_Msg{role = role}
	append(&m.blocks, block_json)
	append(msgs, m)
}

@(private = "file")
json_text_block :: proc(text: string) -> string {
	w: Json_Writer
	jw_init(&w)
	jw_begin_object(&w)
	jw_key(&w, "type"); jw_string_value(&w, "text")
	jw_key(&w, "text"); jw_string_value(&w, text)
	jw_end_object(&w)
	s := strings.clone(jw_string(&w))
	jw_destroy(&w)
	return s
}

chat_anthropic :: proc(p: ^Llm_Provider, messages: []Chat_Message, tools: []Tool_Definition_Schema, options: ^Chat_Options) -> (Chat_Provider_Response, Provider_Error) {
	resp: Chat_Provider_Response
	started := now_ms()

	system_parts := make([dynamic]string)
	amsgs := make([dynamic]Anth_Msg)

	for m in messages {
		switch m.role {
		case .system:
			if len(m.content) > 0 {
				append(&system_parts, redact_secrets(m.content))
			}
		case .user:
			{ rs := redact_secrets(m.content); anth_push_block(&amsgs, "user", json_text_block(rs)); delete(rs) }
		case .assistant:
			if len(m.content) > 0 {
				rs := redact_secrets(m.content); anth_push_block(&amsgs, "assistant", json_text_block(rs)); delete(rs)
			}
			if tcs, ok := m.tool_calls.?; ok {
				ts := now_ms()
				for tc, i in tcs {
					w: Json_Writer
					jw_init(&w)
					jw_begin_object(&w)
					jw_key(&w, "type"); jw_string_value(&w, "tool_use")
					tool_id := tc.id.? or_else ""
					if len(tool_id) == 0 {
						tool_id = fmt.aprintf("call_%d_%d", i, ts)
					}
					jw_key(&w, "id"); jw_string_value(&w, tool_id)
					jw_key(&w, "name"); jw_string_value(&w, tc.function.name)
					jw_key(&w, "input")
					args_json := tool_call_arguments_json_string(tc.function.arguments)
					parsed, pok := json_parse(args_json)
					delete(args_json)
					if pok {
						if _, is_obj := parsed.(json.Object); is_obj {
							{ ms := json_value_to_string(parsed); jw_raw(&w, ms); delete(ms) }
						} else {
							jw_raw(&w, "{}")
						}
						json_free(parsed)
					} else {
						jw_raw(&w, "{}")
					}
					jw_end_object(&w)
					block := strings.clone(jw_string(&w))
					jw_destroy(&w)
					anth_push_block(&amsgs, "assistant", block)
				}
			}
			// Ensure an assistant turn exists even if empty.
			found := false
			if len(amsgs) > 0 && amsgs[len(amsgs) - 1].role == "assistant" {
				found = true
			}
			if !found {
				anth_push_block(&amsgs, "assistant", json_text_block(""))
			}
		case .tool:
			w: Json_Writer
			jw_init(&w)
			jw_begin_object(&w)
			jw_key(&w, "type"); jw_string_value(&w, "tool_result")
			jw_key(&w, "tool_use_id"); jw_string_value(&w, m.tool_call_id.? or_else "unknown")
			jw_key(&w, "content"); { rs := redact_secrets(m.content); jw_string_value(&w, rs); delete(rs) }
			jw_end_object(&w)
			block := strings.clone(jw_string(&w))
			jw_destroy(&w)
			anth_push_block(&amsgs, "user", block)
		}
	}

	max_tokens: i64 = 8192
	temperature := 0.2
	if options != nil {
		if v, ok := options.max_tokens.?; ok { max_tokens = i64(v) }
		if v, ok := options.temperature.?; ok { temperature = v }
	}

	w: Json_Writer
	jw_init(&w)
	defer jw_destroy(&w)
	jw_begin_object(&w)
	jw_key(&w, "model"); jw_string_value(&w, p.model)
	jw_key(&w, "messages"); jw_begin_array(&w)
	for m in amsgs {
		jw_begin_object(&w)
		jw_key(&w, "role"); jw_string_value(&w, m.role)
		jw_key(&w, "content"); jw_begin_array(&w)
		for b in m.blocks {
			jw_raw(&w, b)
		}
		jw_end_array(&w)
		jw_end_object(&w)
	}
	jw_end_array(&w)
	jw_key(&w, "max_tokens"); jw_int(&w, max_tokens)
	jw_key(&w, "temperature"); jw_float(&w, temperature)

	if len(system_parts) > 0 {
		joined := strings.join(system_parts[:], "\n\n")
		jw_key(&w, "system"); jw_begin_array(&w)
		jw_begin_object(&w)
		jw_key(&w, "type"); jw_string_value(&w, "text")
		jw_key(&w, "text"); jw_string_value(&w, joined); delete(joined)
		jw_key(&w, "cache_control"); jw_begin_object(&w)
		jw_key(&w, "type"); jw_string_value(&w, "ephemeral")
		jw_end_object(&w)
		jw_end_object(&w)
		jw_end_array(&w)
	}

	tool_choice_opt: Maybe(Tool_Choice)
	if options != nil {
		tool_choice_opt = options.tool_choice
	}
	tc_is_none := false
	if tc, ok := tool_choice_opt.?; ok && tc == .no_tools {
		tc_is_none = true
	}
	if !tc_is_none && len(tools) > 0 {
		jw_key(&w, "tools"); jw_begin_array(&w)
		for t, i in tools {
			jw_begin_object(&w)
			jw_key(&w, "name"); jw_string_value(&w, t.name)
			jw_key(&w, "description"); jw_string_value(&w, t.description)
			jw_key(&w, "input_schema"); jw_begin_object(&w)
			jw_key(&w, "type"); jw_string_value(&w, "object")
			jw_key(&w, "properties")
			if props := t.parameters.properties; len(props) > 0 {
				{ ms := json_marshal_string(props); jw_raw(&w, ms); delete(ms) }
			} else {
				jw_begin_object(&w); jw_end_object(&w)
			}
			jw_key(&w, "required")
			if req, ok := t.parameters.required.?; ok {
				jw_begin_array(&w)
				for r in req { jw_string_value(&w, r) }
				jw_end_array(&w)
			} else {
				jw_begin_array(&w); jw_end_array(&w)
			}
			jw_end_object(&w)
			if i == len(tools) - 1 {
				jw_key(&w, "cache_control"); jw_begin_object(&w)
				jw_key(&w, "type"); jw_string_value(&w, "ephemeral")
				jw_end_object(&w)
			}
			jw_end_object(&w)
		}
		jw_end_array(&w)
		if tc, ok := tool_choice_opt.?; ok {
			switch tc {
			case .required:
				jw_key(&w, "tool_choice"); jw_begin_object(&w)
				jw_key(&w, "type"); jw_string_value(&w, "any")
				jw_end_object(&w)
			case .auto:
				jw_key(&w, "tool_choice"); jw_begin_object(&w)
				jw_key(&w, "type"); jw_string_value(&w, "auto")
				jw_end_object(&w)
			case .no_tools:
			}
		}
	}

	if options != nil {
		if th, ok := options.thinking.?; ok {
			if en, ok_e := th.enabled.?; ok_e {
				jw_key(&w, "thinking"); jw_begin_object(&w)
				jw_key(&w, "type"); jw_string_value(&w, en ? "enabled" : "disabled")
				if en {
					jw_key(&w, "budget_tokens"); jw_int(&w, 2048)
				}
				jw_end_object(&w)
			} else {
				kind := th.kind.? or_else ""
				budget: u32 = 0
				has_budget := false
				if b, ok_b := th.budget_tokens.?; ok_b { budget = b; has_budget = true }
				if kind == "disabled" || (has_budget && budget == 0) {
					jw_key(&w, "thinking"); jw_begin_object(&w)
					jw_key(&w, "type"); jw_string_value(&w, "disabled")
					jw_end_object(&w)
				} else if kind == "enabled" {
					budget = max(budget, 1024)
					jw_key(&w, "thinking"); jw_begin_object(&w)
					jw_key(&w, "type"); jw_string_value(&w, "enabled")
					jw_key(&w, "budget_tokens"); jw_uint(&w, u64(budget))
					jw_end_object(&w)
					if max_tokens <= i64(budget) {
						max_tokens = i64(budget) + 4096
						jw_key(&w, "max_tokens"); jw_int(&w, max_tokens)
					}
				}
			}
		}
	}
	jw_end_object(&w)
	body := jw_string(&w)
	// Retained per-request strings are dead now that the body is built.
	for sp in system_parts { delete(sp) }
	delete(system_parts)
	for am in amsgs {
		for b in am.blocks { delete(b) }
		delete(am.blocks)
	}
	delete(amsgs)

	url := strings.concatenate({p.api_base, "/v1/messages"})
	headers := provider_header_set(p, true)
	timeout_ms := 120_000
	if options != nil {
		if t, ok := options.timeout_ms.?; ok { timeout_ms = int(t) }
	}
	res := http_request("POST", url, headers, body, timeout_ms)
	if len(res.error) > 0 {
		emsg := fmt.aprintf("Anthropic request failed: %s", res.error)
		http_response_free(&res)
		return resp, provider_err(.transport, emsg)
	}
	if res.status < 200 || res.status >= 300 {
		emsg := fmt.aprintf("Anthropic API error (%d): %s", res.status, res.body)
		http_response_free(&res)
		return resp, provider_err(.request, emsg)
	}
	data, ok := json_parse(res.body)
	http_response_free(&res)
	if !ok {
		return resp, provider_err(.malformed_response, "Anthropic JSON parse error")
	}
	defer json_free(data)
	duration_ms := f64(now_ms() - started)

	content_b := strings.builder_make()
	reasoning_b := strings.builder_make()
	calls := make([dynamic]Provider_Tool_Call)
	if content_val, has_c := json_get(data, "content"); has_c {
		if arr, ok_a := json_value_as_array(content_val); ok_a {
			for block in arr {
				btype, _ := json_get_string(block, "type")
				switch btype {
				case "text":
					if s, ok_s := json_get_string(block, "text"); ok_s {
						strings.write_string(&content_b, s)
					}
				case "thinking":
					if s, ok_s := json_get_string(block, "thinking"); ok_s {
						strings.write_string(&reasoning_b, s)
					}
				case "tool_use":
					name, _ := json_get_string(block, "name")
					args := make(map[string]json.Value)
					if input, has_i := json_get(block, "input"); has_i {
						if cloned, is_obj := clone_json_value(input).(json.Object); is_obj {
							args = json_object_to_map(cloned)
						}
					}
					call := Provider_Tool_Call{
						call_type = "tool_use",
						function  = Provider_Tool_Call_Function{name = strings.clone(name), arguments = tool_args_from_map(args)},
					}
					if id, ok_i := json_get_string(block, "id"); ok_i {
						call.id = strings.clone(id)
					}
					append(&calls, call)
				}
			}
		}
	}
	resp.content = strings.to_string(content_b)
	if len(reasoning_b.buf) > 0 {
		resp.reasoning_content = strings.to_string(reasoning_b)
	}
	if len(calls) > 0 {
		resp.tool_calls = calls[:]
	}
	if sr, ok_sr := json_get_string(data, "stop_reason"); ok_sr {
		resp.stop_reason = strings.clone(sr)
	}

	usage := Provider_Usage{duration_ms = duration_ms}
	if usage_val, has_u := json_get(data, "usage"); has_u {
		usage.prompt_tokens = json_get_u64(usage_val, "input_tokens")
		usage.completion_tokens = json_get_u64(usage_val, "output_tokens")
		usage.total_tokens = usage.prompt_tokens + usage.completion_tokens
		usage.cache_read_tokens = json_get_u64_maybe(usage_val, "cache_read_input_tokens")
		usage.cache_creation_tokens = json_get_u64_maybe(usage_val, "cache_creation_input_tokens")
	}
	if usage.completion_tokens > 0 && duration_ms > 0 {
		usage.tokens_per_second = f64(usage.completion_tokens) / (duration_ms / 1000.0)
	}
	resp.usage = usage
	return resp, provider_ok()
}

// ---------- Gemini ----------

@(private = "file")
Gem_Msg :: struct {
	role:  string,
	parts: [dynamic]string,
}

@(private = "file")
gem_push_part :: proc(msgs: ^[dynamic]Gem_Msg, role: string, part_json: string) {
	if len(msgs^) > 0 && msgs^[len(msgs^) - 1].role == role {
		append(&msgs^[len(msgs^) - 1].parts, part_json)
		return
	}
	m := Gem_Msg{role = role}
	append(&m.parts, part_json)
	append(msgs, m)
}

chat_gemini :: proc(p: ^Llm_Provider, messages: []Chat_Message, tools: []Tool_Definition_Schema, options: ^Chat_Options) -> (Chat_Provider_Response, Provider_Error) {
	resp: Chat_Provider_Response
	started := now_ms()

	system_parts := make([dynamic]string)
	gmsgs := make([dynamic]Gem_Msg)

	for m in messages {
		switch m.role {
		case .system:
			if len(m.content) > 0 {
				append(&system_parts, redact_secrets(m.content))
			}
		case .user:
			w: Json_Writer
			jw_init(&w)
			jw_begin_object(&w)
			jw_key(&w, "text"); { rs := redact_secrets(m.content); jw_string_value(&w, rs); delete(rs) }
			jw_end_object(&w)
			part := strings.clone(jw_string(&w))
			jw_destroy(&w)
			gem_push_part(&gmsgs, "user", part)
		case .assistant:
			if len(m.content) > 0 {
				w: Json_Writer
				jw_init(&w)
				jw_begin_object(&w)
				jw_key(&w, "text"); { rs := redact_secrets(m.content); jw_string_value(&w, rs); delete(rs) }
				jw_end_object(&w)
				part := strings.clone(jw_string(&w))
				jw_destroy(&w)
				gem_push_part(&gmsgs, "model", part)
			}
			if tcs, ok := m.tool_calls.?; ok {
				for tc in tcs {
					w: Json_Writer
					jw_init(&w)
					jw_begin_object(&w)
					jw_key(&w, "functionCall"); jw_begin_object(&w)
					jw_key(&w, "name"); jw_string_value(&w, tc.function.name)
					jw_key(&w, "args")
					{ ms := json_value_to_string(arguments_to_object_value(tc.function.arguments)); jw_raw(&w, ms); delete(ms) }
					jw_end_object(&w)
					jw_key(&w, "thoughtSignature"); jw_string_value(&w, "skip_thought_signature_validator")
					jw_end_object(&w)
					part := strings.clone(jw_string(&w))
					jw_destroy(&w)
					gem_push_part(&gmsgs, "model", part)
				}
			}
			found := false
			if len(gmsgs) > 0 && gmsgs[len(gmsgs) - 1].role == "model" {
				found = true
			}
			if !found {
				gem_push_part(&gmsgs, "model", `{"text":""}`)
			}
		case .tool:
			clean_content := redact_secrets(m.content)
			response_json := ""
			parsed, pok := json_parse(clean_content)
			if pok {
				if _, is_obj := parsed.(json.Object); is_obj {
					response_json = json_value_to_string(parsed)
				} else {
					{ ms := json_value_to_string(parsed); response_json = strings.concatenate({`{"result":`, ms, `}`}); delete(ms) }
				}
				json_free(parsed)
			} else {
				response_json = strings.concatenate({`{"result":`, json_quote(clean_content), `}`})
			}
			delete(clean_content)
			w: Json_Writer
			jw_init(&w)
			jw_begin_object(&w)
			jw_key(&w, "functionResponse"); jw_begin_object(&w)
			jw_key(&w, "name"); jw_string_value(&w, m.name.? or_else "tool")
			jw_key(&w, "response"); jw_raw(&w, response_json); delete(response_json)
			jw_end_object(&w)
			jw_end_object(&w)
			part := strings.clone(jw_string(&w))
			jw_destroy(&w)
			gem_push_part(&gmsgs, "user", part)
		}
	}

	temperature := 0.2
	max_output: i64 = 8192
	if options != nil {
		if v, ok := options.temperature.?; ok { temperature = v }
		if v, ok := options.max_tokens.?; ok { max_output = i64(v) }
	}

	w: Json_Writer
	jw_init(&w)
	defer jw_destroy(&w)
	jw_begin_object(&w)
	jw_key(&w, "contents"); jw_begin_array(&w)
	for m in gmsgs {
		jw_begin_object(&w)
		jw_key(&w, "role"); jw_string_value(&w, m.role)
		jw_key(&w, "parts"); jw_begin_array(&w)
		for part in m.parts {
			jw_raw(&w, part)
		}
		jw_end_array(&w)
		jw_end_object(&w)
	}
	jw_end_array(&w)
	jw_key(&w, "generationConfig"); jw_begin_object(&w)
	jw_key(&w, "temperature"); jw_float(&w, temperature)
	jw_key(&w, "maxOutputTokens"); jw_int(&w, max_output)
	if options != nil {
		if th, ok := options.thinking.?; ok {
			budget := 0
			set_budget := false
			if en, ok_e := th.enabled.?; ok_e {
				budget = en ? -1 : 0; set_budget = true
			} else {
				kind := th.kind.? or_else ""
				bval: u32 = 0
				has_b := false
				if b, ok_b := th.budget_tokens.?; ok_b { bval = b; has_b = true }
				if kind == "disabled" || (has_b && bval == 0) {
					budget = 0; set_budget = true
				} else if kind == "enabled" {
					budget = has_b && bval > 0 ? int(bval) : -1
					set_budget = true
				}
			}
			if set_budget {
				jw_key(&w, "thinkingConfig"); jw_begin_object(&w)
				jw_key(&w, "thinkingBudget"); jw_int(&w, i64(budget))
				jw_end_object(&w)
			}
		}
	}
	jw_end_object(&w)
	if len(system_parts) > 0 {
		jw_key(&w, "systemInstruction"); jw_begin_object(&w)
		jw_key(&w, "parts"); jw_begin_array(&w)
		jw_begin_object(&w)
		jw_key(&w, "text"); { joined := strings.join(system_parts[:], "\n\n"); jw_string_value(&w, joined); delete(joined) }
		jw_end_object(&w)
		jw_end_array(&w)
		jw_end_object(&w)
	}
	if len(tools) > 0 {
		jw_key(&w, "tools"); jw_begin_array(&w)
		jw_begin_object(&w)
		jw_key(&w, "functionDeclarations"); jw_begin_array(&w)
		for t in tools {
			jw_begin_object(&w)
			jw_key(&w, "name"); jw_string_value(&w, t.name)
			jw_key(&w, "description"); jw_string_value(&w, t.description)
			jw_key(&w, "parameters"); jw_begin_object(&w)
			jw_key(&w, "type"); jw_string_value(&w, "OBJECT")
			jw_key(&w, "properties")
			if len(t.parameters.properties) > 0 {
				{ ms := json_marshal_string(t.parameters.properties); jw_raw(&w, ms); delete(ms) }
			} else {
				jw_begin_object(&w); jw_end_object(&w)
			}
			jw_key(&w, "required")
			if req, ok := t.parameters.required.?; ok {
				jw_begin_array(&w)
				for r in req { jw_string_value(&w, r) }
				jw_end_array(&w)
			} else {
				jw_begin_array(&w); jw_end_array(&w)
			}
			jw_end_object(&w)
			jw_end_object(&w)
		}
		jw_end_array(&w)
		jw_end_object(&w)
		jw_end_array(&w)

		if options != nil {
			if tc, ok := options.tool_choice.?; ok {
				jw_key(&w, "toolConfig"); jw_begin_object(&w)
				jw_key(&w, "functionCallingConfig"); jw_begin_object(&w)
				jw_key(&w, "mode")
				switch tc {
				case .no_tools: jw_string_value(&w, "NONE")
				case .required: jw_string_value(&w, "ANY")
				case .auto:     jw_string_value(&w, "AUTO")
				}
				jw_end_object(&w)
				jw_end_object(&w)
			}
		}
	}
	jw_end_object(&w)
	body := jw_string(&w)
	for sp in system_parts { delete(sp) }
	delete(system_parts)
	for gm in gmsgs {
		for part in gm.parts { delete(part) }
		delete(gm.parts)
	}
	delete(gmsgs)

	url := fmt.aprintf("%s/v1beta/models/%s:generateContent?key=%s", p.api_base, p.model, p.api_key)
	timeout_ms := 120_000
	if options != nil {
		if t, ok := options.timeout_ms.?; ok { timeout_ms = int(t) }
	}
	res := http_request("POST", url, nil, body, timeout_ms)
	if len(res.error) > 0 {
		emsg := fmt.aprintf("Gemini request failed: %s", res.error)
		http_response_free(&res)
		return resp, provider_err(.transport, emsg)
	}
	if res.status < 200 || res.status >= 300 {
		emsg := fmt.aprintf("Gemini API error (%d): %s", res.status, res.body)
		http_response_free(&res)
		return resp, provider_err(.request, emsg)
	}
	data, ok := json_parse(res.body)
	http_response_free(&res)
	if !ok {
		return resp, provider_err(.malformed_response, "Gemini JSON parse error")
	}
	defer json_free(data)
	duration_ms := f64(now_ms() - started)

	content_b := strings.builder_make()
	reasoning_b := strings.builder_make()
	calls := make([dynamic]Provider_Tool_Call)

	candidate: json.Value
	if cands_val, has := json_get(data, "candidates"); has {
		if arr, ok_a := json_value_as_array(cands_val); ok_a && len(arr) > 0 {
			candidate = arr[0]
		}
	}
	if candidate != nil {
		if content_val, has_c := json_get(candidate, "content"); has_c {
			if parts_val, has_p := json_get(content_val, "parts"); has_p {
				if parts, ok_a := json_value_as_array(parts_val); ok_a {
					for part in parts {
						thought, _ := json_get_bool(part, "thought")
						if text, ok_t := json_get_string(part, "text"); ok_t {
							if thought {
								strings.write_string(&reasoning_b, text)
							} else {
								strings.write_string(&content_b, text)
							}
						}
						if fc, has_fc := json_get(part, "functionCall"); has_fc {
							name, _ := json_get_string(fc, "name")
							args := make(map[string]json.Value)
							if av, has_a := json_get(fc, "args"); has_a {
								if cloned, is_obj := clone_json_value(av).(json.Object); is_obj {
									args = json_object_to_map(cloned)
								}
							}
							call := Provider_Tool_Call{
								call_type = "function",
								function  = Provider_Tool_Call_Function{name = strings.clone(name), arguments = tool_args_from_map(args)},
							}
							if sig, ok_s := json_get_string(part, "thoughtSignature"); ok_s {
								call.thought_signature = strings.clone(sig)
							}
							append(&calls, call)
						}
					}
				}
			}
		}
		if fr, ok_fr := json_get_string(candidate, "finishReason"); ok_fr && len(fr) > 0 {
			resp.stop_reason = strings.clone(fr)
		}
	}
	resp.content = strings.to_string(content_b)
	if len(reasoning_b.buf) > 0 {
		resp.reasoning_content = strings.to_string(reasoning_b)
	}
	if len(calls) > 0 {
		resp.tool_calls = calls[:]
	}

	usage := Provider_Usage{duration_ms = duration_ms}
	if usage_val, has_u := json_get(data, "usageMetadata"); has_u {
		usage.prompt_tokens = json_get_u64(usage_val, "promptTokenCount")
		usage.completion_tokens = json_get_u64(usage_val, "candidatesTokenCount")
		usage.total_tokens = json_get_u64(usage_val, "totalTokenCount")
		if usage.total_tokens == 0 {
			usage.total_tokens = usage.prompt_tokens + usage.completion_tokens
		}
		usage.cache_read_tokens = json_get_u64_maybe(usage_val, "cachedContentTokenCount")
		usage.reasoning_tokens = json_get_u64_maybe(usage_val, "thoughtsTokenCount")
	}
	if usage.completion_tokens > 0 && duration_ms > 0 {
		usage.tokens_per_second = f64(usage.completion_tokens) / (duration_ms / 1000.0)
	}
	resp.usage = usage
	return resp, provider_ok()
}
