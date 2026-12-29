package yggdrasil

// MCP (Model Context Protocol) client: connects to servers configured in
// OpenCode-compatible config (`mcp.servers` in opencode.json, global and
// trust-gated project), lists their tools, exposes them to the model next
// to the built-in tools as `<server>_<tool>`, and routes calls back over
// stdio (local) or HTTP JSON-RPC (remote). Inspired by locode/OpenCode
// behavior; servers the user already runs in OpenCode work unchanged here.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

Mcp_Server_Config :: struct {
	name:       string,
	remote:     bool,
	command:    []string,
	cwd:        string,
	environment: map[string]string,
	url:        string,
	headers:    map[string]string,
	timeout_ms: int,
}

Mcp_Tool :: struct {
	raw_name:     string,
	exposed_name: string,
	description:  string,
	read_only:    bool,
	schema:       Tool_Definition_Schema,
}

Mcp_Client :: struct {
	cfg:         Mcp_Server_Config,
	connected:   bool,
	error:       string,
	tools:       [dynamic]Mcp_Tool,
	child_process: os.Process,
	has_proc:    bool,
	job:         rawptr,
	stdin_w:     ^os.File,
	stdout_r:    ^os.File,
	log_file:    ^os.File,
	read_buf:    [dynamic]u8,
	pending:     [dynamic]string,
	next_id:     i64,
	session_id:  string, // remote streamable-HTTP: Mcp-Session-Id from initialize
}

Mcp_Manager :: struct {
	clients:   [dynamic]^Mcp_Client,
	schemas:   []Tool_Definition_Schema,
	errors:    [dynamic]string,
	tool_count: int,
}

// ---------- config discovery ----------

mcp_subst_env :: proc(s: string) -> string {
	out := s
	for {
		i := strings.index(out, "{env:")
		if i < 0 {
			return out
		}
		j := strings.index_byte(out[i:], '}')
		if j < 0 {
			return out
		}
		name := out[i + 5:i + j]
		val := ""
		if v, ok := os.lookup_env(name, context.temp_allocator); ok {
			val = v
		}
		out = strings.concatenate({out[:i], val, out[i + j + 1:]}, context.temp_allocator)
	}
}

mcp_obj_string_map :: proc(v: json.Value) -> map[string]string {
	out := make(map[string]string)
	obj, is_obj := v.(json.Object)
	if !is_obj {
		return out
	}
	for k, val in obj {
		if s, ok := json_value_as_string(val); ok {
			out[k] = mcp_subst_env(s)
		}
	}
	return out
}

// Parses one config file's MCP servers into `into` by name (later sources win).
mcp_parse_config_file :: proc(path: string, into: ^map[string]Mcp_Server_Config) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return
	}
	root, ok := json_parse(string(data))
	if !ok {
		return
	}
	servers_val: json.Value
	found := false
	if mv, has := json_get(root, "mcp"); has {
		if sv, has_s := json_get(mv, "servers"); has_s {
			servers_val = sv
			found = true
		} else {
			servers_val = mv
			found = true
		}
	} else if sv, has_s := json_get(root, "servers"); has_s {
		servers_val = sv
		found = true
	} else {
		servers_val = root
		found = true
	}
	if !found {
		return
	}
	servers, is_obj := servers_val.(json.Object)
	if !is_obj {
		return
	}
	for name, entry in servers {
		cfg := Mcp_Server_Config{name = name, environment = make(map[string]string), headers = make(map[string]string), timeout_ms = 30_000}
		if en, eok := json_get_bool(entry, "enabled"); eok && !en {
			delete_key(into, name)
			continue
		}
		type_str := ""
		if ts, tok := json_get_string(entry, "type"); tok {
			type_str = strings.to_lower(ts, context.temp_allocator)
		}
		if url, uok := json_get_string(entry, "url"); uok && len(url) > 0 {
			cfg.remote = true
			cfg.url = mcp_subst_env(url)
		}
		if type_str == "remote" {
			cfg.remote = true
		}
		if cmd_val, cok := json_get(entry, "command"); cok {
			cmd_d := make([dynamic]string)
			if arr, aok := json_value_as_array(cmd_val); aok {
				for item in arr {
					if s, sok := json_value_as_string(item); sok {
						append(&cmd_d, mcp_subst_env(s))
					}
				}
			} else if s, sok := json_value_as_string(cmd_val); sok {
				for part in strings.split(mcp_subst_env(s), " ", context.temp_allocator) {
					if len(part) > 0 {
						append(&cmd_d, part)
					}
				}
			}
			cfg.command = cmd_d[:]
		}
		if cw, cok := json_get_string(entry, "cwd"); cok {
			cfg.cwd = mcp_subst_env(cw)
		}
		if env_val, eok := json_get(entry, "environment"); eok {
			cfg.environment = mcp_obj_string_map(env_val)
		}
		if env_val, eok := json_get(entry, "env"); eok {
			for k, v in mcp_obj_string_map(env_val) {
				cfg.environment[k] = v
			}
		}
		if hdr_val, hok := json_get(entry, "headers"); hok {
			cfg.headers = mcp_obj_string_map(hdr_val)
		}
		if tmo, tok := json_get_i64(entry, "timeout"); tok && tmo > 0 {
			cfg.timeout_ms = int(tmo)
		}
		if !cfg.remote && len(cfg.command) == 0 {
			continue
		}
		if cfg.remote && len(cfg.url) == 0 {
			continue
		}
		into^[name] = cfg
	}
}

mcp_discover_configs :: proc(workspace: string, trust_project: bool) -> []Mcp_Server_Config {
	by_name := make(map[string]Mcp_Server_Config)
	home, _ := home_dir()
	// Global OpenCode config (XDG or OPENCODE_CONFIG_DIR).
	global_paths := make([dynamic]string, context.temp_allocator)
	if dir, ok := os.lookup_env("OPENCODE_CONFIG_DIR", context.temp_allocator); ok && len(dir) > 0 {
		append(&global_paths, path_join(dir, "opencode.json"))
	}
	if len(home) > 0 {
		append(&global_paths, path_join(path_join(path_join(home, ".config"), "opencode"), "opencode.json"))
		append(&global_paths, path_join(path_join(home, ".yggdrasil"), "mcp.json"))
	}
	for p in global_paths {
		mcp_parse_config_file(p, &by_name)
	}
	// Project config only when trusted (mirrors OpenCode's trust prompt).
	if trust_project && len(workspace) > 0 {
		for rel in ([]string{"opencode.json", ".opencode/opencode.json", ".opencode/opencode.jsonc", ".yggdrasil/mcp.json"}) {
			mcp_parse_config_file(path_join(workspace, rel), &by_name)
		}
	}
	out := make([dynamic]Mcp_Server_Config)
	names := make([dynamic]string, context.temp_allocator)
	for name in by_name {
		append(&names, name)
	}
	// deterministic order: sort by name (insertion sort)
	for i in 1..<len(names) {
		for j := i; j > 0; j -= 1 {
			if names[j] < names[j - 1] {
				names[j], names[j - 1] = names[j - 1], names[j]
			} else {
				break
			}
		}
	}
	for name in names {
		append(&out, by_name[name])
	}
	return out[:]
}

// ---------- names / schemas ----------

mcp_sanitize_name :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-' {
			strings.write_byte(&b, c)
		} else {
			strings.write_byte(&b, '_')
		}
	}
	return strings.to_string(b)
}

mcp_prop_from_schema :: proc(v: json.Value) -> Tool_Parameter_Property {
	// anyOf/oneOf: use the first option
	for key in ([]string{"anyOf", "oneOf"}) {
		if arr_v, ok := json_get(v, key); ok {
			if arr, aok := json_value_as_array(arr_v); aok && len(arr) > 0 {
				return mcp_prop_from_schema(arr[0])
			}
		}
	}
	p := Tool_Parameter_Property{}
	p.param_type = "string"
	if ts, ok := json_get_string(v, "type"); ok {
		if arr_v, aok := json_get(v, "type"); aok {
			if arr, is_arr := json_value_as_array(arr_v); is_arr {
				for item in arr {
					if s, sok := json_value_as_string(item); sok && s != "null" {
						ts = s
						break
					}
				}
			}
		}
		if len(ts) > 0 {
			p.param_type = ts
		}
	}
	if ds, ok := json_get_string(v, "description"); ok && len(ds) > 0 {
		p.description = ds
	}
	if ev, ok := json_get(v, "enum"); ok {
		if arr, aok := json_value_as_array(ev); aok {
			vals := make([dynamic]string)
			for item in arr {
				if s, sok := json_value_as_string(item); sok {
					append(&vals, s)
				}
			}
			if len(vals) > 0 {
				p.enum_values = vals[:]
			}
		}
	}
	if iv, ok := json_get(v, "items"); ok {
		sub := mcp_prop_from_schema(iv)
		p.items = new_prop(sub)
	}
	if pv, ok := json_get(v, "properties"); ok {
		props := make(map[string]Tool_Parameter_Property)
		if obj, ook := pv.(json.Object); ook {
			for k, sub_v in obj {
				props[k] = mcp_prop_from_schema(sub_v)
			}
		}
		if len(props) > 0 {
			p.properties = props
		}
	}
	if rv, ok := json_get(v, "required"); ok {
		if arr, aok := json_value_as_array(rv); aok {
			req := make([dynamic]string)
			for item in arr {
				if s, sok := json_value_as_string(item); sok {
					append(&req, s)
				}
			}
			if len(req) > 0 {
				p.required = req[:]
			}
		}
	}
	if len(p.param_type) == 0 {
		p.param_type = "string"
	}
	return p
}

mcp_tool_schema :: proc(server_name: string, tool: Mcp_Tool, input_schema: json.Value) -> Tool_Definition_Schema {
	props := make(map[string]Tool_Parameter_Property)
	req: []string
	if pv, ok := json_get(input_schema, "properties"); ok {
		if obj, ook := pv.(json.Object); ook {
			for k, sub_v in obj {
				props[k] = mcp_prop_from_schema(sub_v)
			}
		}
	}
	if rv, ok := json_get(input_schema, "required"); ok {
		if arr, aok := json_value_as_array(rv); aok {
			vals := make([dynamic]string)
			for item in arr {
				if s, sok := json_value_as_string(item); sok {
					append(&vals, s)
				}
			}
			if len(vals) > 0 {
				req = vals[:]
			}
		}
	}
	desc := tool.description
	if len(desc) == 0 {
		desc = tool.raw_name
	}
	desc = fmt.aprintf("%s [MCP %s]", desc, server_name)
	s := Tool_Definition_Schema{
		name = tool.exposed_name,
		description = desc,
		parameters = Tool_Parameters{schema_type = "object", properties = props},
	}
	if len(req) > 0 {
		s.parameters.required = req
	}
	return s
}

// ---------- transports ----------

mcp_read_line_local :: proc(cl: ^Mcp_Client) -> (string, bool) {
	if len(cl.pending) > 0 {
		line := cl.pending[0]
		ordered_remove(&cl.pending, 0)
		return line, true
	}
	for {
		// split buffered content on '\n'
		for i in 0..<len(cl.read_buf) {
			if cl.read_buf[i] == '\n' {
				line := string(cl.read_buf[:i])
				rest := make([dynamic]u8)
				append(&rest, ..cl.read_buf[i + 1:])
				cl.read_buf = rest
				return strings.trim_space(line), true
			}
		}
		chunk: [4096]u8
		n, rerr := os.read(cl.stdout_r, chunk[:])
		if rerr != nil || n <= 0 {
			if len(cl.read_buf) > 0 {
				line := string(cl.read_buf[:])
				clear(&cl.read_buf)
				return strings.trim_space(line), true
			}
			return "", false
		}
		append(&cl.read_buf, ..chunk[:n])
	}
}

mcp_write_local :: proc(cl: ^Mcp_Client, line: string) -> bool {
	data := transmute([]u8)strings.concatenate({line, "\n"})
	_, werr := os.write(cl.stdin_w, data)
	return werr == nil
}

@(private = "file")
mcp_rpc_request_json :: proc(id: i64, method: string, params: json.Value) -> string {
	w: Json_Writer
	jw_init(&w)
	defer jw_destroy(&w)
	jw_begin_object(&w)
	jw_key(&w, "jsonrpc"); jw_string_value(&w, "2.0")
	jw_key(&w, "id"); jw_int(&w, id)
	jw_key(&w, "method"); jw_string_value(&w, method)
	jw_key(&w, "params"); jw_raw(&w, json_marshal_string(params))
	jw_end_object(&w)
	return strings.clone(jw_string(&w))
}

// Extracts a JSON-RPC response payload from an HTTP body (plain JSON or SSE).
mcp_unwrap_http_body :: proc(body: string) -> string {
	trimmed := strings.trim_space(body)
	if strings.has_prefix(trimmed, "{") {
		return trimmed
	}
	// SSE: keep the last non-empty data: payload
	last := ""
	for line in strings.split_lines(trimmed, context.temp_allocator) {
		if strings.has_prefix(line, "data:") {
			d := strings.trim_space(line[5:])
			if len(d) > 0 {
				last = d
			}
		}
	}
	return last
}

mcp_rpc_remote :: proc(cl: ^Mcp_Client, body: string) -> (string, string) {
	headers := make([dynamic][2]string)
	append(&headers, [2]string{"Content-Type", "application/json"})
	append(&headers, [2]string{"Accept", "application/json, text/event-stream"})
	for k, v in cl.cfg.headers {
		append(&headers, [2]string{k, v})
	}
	// Streamable-HTTP session: after initialize the server expects this on
	// every request (Siftdog etc. 400 with "Missing session ID" without it).
	if len(cl.session_id) > 0 {
		append(&headers, [2]string{"Mcp-Session-Id", cl.session_id})
	}
	timeout := cl.cfg.timeout_ms
	if timeout <= 0 {
		timeout = 30_000
	}
	res := http_request("POST", cl.cfg.url, headers[:], body, timeout)
	if len(res.error) > 0 {
		err_clone := strings.clone(res.error)
		http_response_free(&res)
		return "", err_clone
	}
	if res.headers != nil {
		if sid, sok := res.headers["mcp-session-id"]; sok && len(sid) > 0 && sid != cl.session_id {
			cl.session_id = strings.clone(sid)
		}
	}
	payload := mcp_unwrap_http_body(res.body)
	if len(payload) == 0 {
		status := res.status
		http_response_free(&res)
		return "", fmt.aprintf("empty response (HTTP %d)", status)
	}
	cloned := strings.clone(payload)
	http_response_free(&res)
	return cloned, ""
}

// Sends one JSON-RPC request and returns the parsed response message.
mcp_rpc :: proc(cl: ^Mcp_Client, method: string, params: json.Value) -> (json.Value, string) {
	cl.next_id += 1
	id := cl.next_id
	req := mcp_rpc_request_json(id, method, params)
	if cl.cfg.remote {
		payload, herr := mcp_rpc_remote(cl, req)
		delete(req)
		if len(herr) > 0 {
			return {}, herr
		}
		val, ok := json_parse(payload)
		delete(payload) // parser copied the strings it keeps
		if !ok {
			return {}, "invalid JSON-RPC response"
		}
		return mcp_rpc_check(val, id)
	}
	wrote := mcp_write_local(cl, req)
	delete(req)
	if !wrote {
		return {}, "failed to write to MCP server stdin"
	}
	for {
		line, ok := mcp_read_line_local(cl)
		if !ok || len(line) == 0 {
			return {}, "MCP server closed the connection"
		}
		val, pok := json_parse(line)
		if !pok {
			continue // non-JSON noise on stdout: skip
		}
		if rid, rok := json_get_i64(val, "id"); rok && rid == id {
			return mcp_rpc_check(val, id)
		}
		json_free(val) // notification or out-of-order response: skip (v1: no server-initiated requests)
	}
}

mcp_rpc_check :: proc(val: json.Value, id: i64) -> (json.Value, string) {
	_ = id
	if ev, eok := json_get(val, "error"); eok {
		msg := "MCP error"
		if ms, mok := json_get_string(ev, "message"); mok && len(ms) > 0 {
			msg = ms
		}
		return {}, msg
	}
	if rv, rok := json_get(val, "result"); rok {
		return rv, ""
	}
	return val, ""
}

mcp_notify_local :: proc(cl: ^Mcp_Client) {
	if cl.cfg.remote {
		// Best-effort initialized notification for streamable HTTP servers.
		_, _ = mcp_rpc_remote(cl, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}")
		return
	}
	_ = mcp_write_local(cl, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}")
}

// ---------- client lifecycle ----------

mcp_init_params :: proc() -> json.Value {
	info := make(json.Object)
	info["name"] = json.Value("yggdrasil")
	info["version"] = json.Value(YGGDRASIL_VERSION)
	params := make(json.Object)
	params["protocolVersion"] = json.Value("2024-11-05")
	params["capabilities"] = json.Value(json.Object{})
	params["clientInfo"] = json.Value(info)
	return json.Value(params)
}

mcp_client_connect :: proc(cfg: Mcp_Server_Config, workspace: string) -> (^Mcp_Client, string) {
	cl := new(Mcp_Client)
	cl.cfg = cfg
	cl.next_id = 0
	if cfg.remote {
		// initialize (response needed for session-aware servers; errors non-fatal here,
		// tools/list below is the real gate)
		_, _ = mcp_rpc(cl, "initialize", mcp_init_params())
		mcp_notify_local(cl)
	} else {
		// spawn stdio process
		stdin_r, stdin_w, perr1 := os.pipe()
		stdout_r, stdout_w, perr2 := os.pipe()
		if perr1 != nil || perr2 != nil {
			return nil, "failed to create MCP pipes"
		}
		log_path := path_join(path_join(path_join(home_dir_or_dot(), ".yggdrasil"), "logs"), fmt.aprintf("mcp-%s.log", mcp_sanitize_name(cfg.name)))
		if dir := filepath.dir(log_path); len(dir) > 0 {
			_ = os.make_directory_all(dir)
		}
		if f, ferr := os.open(log_path, os.O_WRONLY | os.O_CREATE | os.O_TRUNC | os.O_INHERITABLE); ferr == nil {
			cl.log_file = f
		}
		cwd := workspace
		if len(cfg.cwd) > 0 {
			c := cfg.cwd
			if !filepath.is_abs(c) {
				if joined, jerr := filepath.join([]string{workspace, c}); jerr == nil {
					c = joined
				}
			}
			cwd = c
		}
		desc := os.Process_Desc{
			working_dir = cwd,
			command     = cfg.command,
			stdin       = stdin_r,
			stdout      = stdout_w,
			stderr      = cl.log_file,
		}
		child, serr := os.process_start(desc)
		_ = os.close(stdin_r)
		_ = os.close(stdout_w)
		if serr != nil {
			if cl.log_file != nil {
				_ = os.close(cl.log_file)
			}
			return nil, fmt.aprintf("failed to start %v: %v", cfg.command, serr)
		}
		cl.child_process = child
		cl.has_proc = true
		cl.stdin_w = stdin_w
		cl.stdout_r = stdout_r
		cl.job = llama_job_assign(child.handle)
		if _, ierr := mcp_rpc(cl, "initialize", mcp_init_params()); len(ierr) > 0 {
			// some minimal servers never answer initialize; tools/list is the gate
			_ = ierr
		}
		mcp_notify_local(cl)
	}
	// tools/list
	result, terr := mcp_rpc(cl, "tools/list", json.Value(json.Object{}))
	if len(terr) > 0 {
		mcp_client_disconnect(cl)
		return nil, terr
	}
	tools_val, tok := json_get(result, "tools")
	if tok {
		if arr, aok := json_value_as_array(tools_val); aok {
			for item in arr {
				raw_name, _ := json_get_string(item, "name")
				if len(raw_name) == 0 {
					continue
				}
				desc, _ := json_get_string(item, "description")
				read_only := false
				if ann, aok2 := json_get(item, "annotations"); aok2 {
					if ro, rok := json_get_bool(ann, "readOnlyHint"); rok {
						read_only = ro
					}
				}
				tool := Mcp_Tool{
					raw_name = raw_name,
					exposed_name = strings.concatenate({mcp_sanitize_name(cfg.name), "_", mcp_sanitize_name(raw_name)}),
					description = desc,
					read_only = read_only,
				}
				if schema_v, sok := json_get(item, "inputSchema"); sok {
					tool.schema = mcp_tool_schema(cfg.name, tool, schema_v)
				} else {
					tool.schema = mcp_tool_schema(cfg.name, tool, json.Value(json.Object{}))
				}
				append(&cl.tools, tool)
			}
		}
	}
	cl.connected = true
	return cl, ""
}

home_dir_or_dot :: proc() -> string {
	h, ok := home_dir()
	return ok && len(h) > 0 ? h : "."
}

mcp_client_disconnect :: proc(cl: ^Mcp_Client) {
	if cl == nil {
		return
	}
	if cl.stdin_w != nil {
		_ = os.close(cl.stdin_w)
		cl.stdin_w = nil
	}
	if cl.has_proc {
		_ = os.process_kill(cl.child_process)
		_, _ = os.process_wait(cl.child_process, 3 * time.Second)
		cl.has_proc = false
	}
	when ODIN_OS == .Windows {
		if cl.job != nil {
			_ = CloseHandle(cl.job)
			cl.job = nil
		}
	}
	if cl.stdout_r != nil {
		_ = os.close(cl.stdout_r)
		cl.stdout_r = nil
	}
	if cl.log_file != nil {
		_ = os.close(cl.log_file)
		cl.log_file = nil
	}
	cl.connected = false
}

// ---------- manager ----------

mcp_manager_load :: proc(workspace: string, trust_project: bool) -> ^Mcp_Manager {
	mgr := new(Mcp_Manager)
	cfgs := mcp_discover_configs(workspace, trust_project)
	schemas := make([dynamic]Tool_Definition_Schema)
	for cfg in cfgs {
		cl, err := mcp_client_connect(cfg, workspace)
		if cl == nil {
			append(&mgr.errors, fmt.aprintf("%s: %s", cfg.name, err))
			continue
		}
		append(&mgr.clients, cl)
		// re-fetch schemas per tool (need inputSchema retained): tools/list again is wasteful;
		// schemas were built during connect via stored raw list — see mcp_client_connect.
		for t in cl.tools {
			append(&schemas, t.schema)
			mgr.tool_count += 1
		}
	}
	mgr.schemas = schemas[:]
	return mgr
}

mcp_manager_stop :: proc(mgr: ^Mcp_Manager) {
	if mgr == nil {
		return
	}
	for cl in mgr.clients {
		mcp_client_disconnect(cl)
		free(cl)
	}
	free(mgr)
}

// Routes a tool call to the owning MCP server. handled=false if not an MCP tool.
mcp_manager_call :: proc(mgr: ^Mcp_Manager, exposed_name: string, args: map[string]json.Value) -> (output: string, is_error: bool, handled: bool) {
	if mgr == nil {
		return "", false, false
	}
	for cl in mgr.clients {
		for t in cl.tools {
			if t.exposed_name != exposed_name {
				continue
			}
			params := make(json.Object)
			params["name"] = json.Value(t.raw_name)
			arg_obj := make(json.Object)
			for k, v in args {
				arg_obj[k] = v
			}
			params["arguments"] = json.Value(arg_obj)
			result, rerr := mcp_rpc(cl, "tools/call", json.Value(params))
			if len(rerr) > 0 {
				return fmt.aprintf("MCP tool %s error: %s", exposed_name, rerr), true, true
			}
			is_err := false
			if ev, eok := json_get_bool(result, "isError"); eok && ev {
				is_err = true
			}
			return mcp_result_text(result), is_err, true
		}
	}
	return "", false, false
}

mcp_result_text :: proc(result: json.Value) -> string {
	b := strings.builder_make()
	if cv, ok := json_get(result, "content"); ok {
		if arr, aok := json_value_as_array(cv); aok {
			for item in arr {
				typ := ""
				if ts, tok := json_get_string(item, "type"); tok {
					typ = ts
				}
				switch typ {
				case "text":
					if txt, tok := json_get_string(item, "text"); tok {
						if len(b.buf) > 0 {
							strings.write_byte(&b, '\n')
						}
						strings.write_string(&b, txt)
					}
				case "image":
					strings.write_string(&b, "[image content]")
				case "resource":
					if rv, rok := json_get(item, "resource"); rok {
						if txt, tok := json_get_string(rv, "text"); tok {
							if len(b.buf) > 0 {
								strings.write_byte(&b, '\n')
							}
							strings.write_string(&b, txt)
						}
					}
				case:
					s := json_marshal_string(item)
					if len(b.buf) > 0 {
						strings.write_byte(&b, '\n')
					}
					strings.write_string(&b, s)
				}
			}
		}
	}
	out := strings.to_string(b)
	if len(strings.trim_space(out)) == 0 {
		out = json_marshal_string(result)
	}
	if len(out) > 30_000 {
		out = strings.concatenate({out[:30_000], "\n... (MCP output truncated)"})
	}
	return out
}

// Human-readable status for /mcp commands.
mcp_status_text :: proc(mgr: ^Mcp_Manager) -> string {
	if mgr == nil || len(mgr.clients) == 0 && len(mgr.errors) == 0 {
		return "No MCP servers configured. Add your OpenCode `mcp.servers` config (~/.config/opencode/opencode.json) or ~/.yggdrasil/mcp.json — yggdrasil loads both."
	}
	b := strings.builder_make()
	fmt.sbprintf(&b, "MCP servers: %d connected, %d tools, %d failed\n", len(mgr.clients), mgr.tool_count, len(mgr.errors))
	for cl in mgr.clients {
		fmt.sbprintf(&b, "\n%s (%s): %d tools\n", cl.cfg.name, cl.cfg.remote ? "remote" : "local", len(cl.tools))
		for t in cl.tools {
			fmt.sbprintf(&b, "  %s\n", t.exposed_name)
		}
	}
	for e in mgr.errors {
		fmt.sbprintf(&b, "\nfailed: %s\n", e)
	}
	return strings.to_string(b)
}
