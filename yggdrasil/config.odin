package yggdrasil

// Configuration, `.env` loading, API key helpers, and OpenCode compatibility.
// Faithful port of `crates/yggdrasil-core/src/config.rs`.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:unicode/utf8"

// Known API key environment variables whose empty/whitespace-only entries are discarded.
KNOWN_API_KEY_ENV_VARS :: []string{
	"GEMINI_API_KEY",
	"GOOGLE_API_KEY",
	"ANTHROPIC_API_KEY",
	"OPENAI_API_KEY",
	"OPENROUTER_API_KEY",
	"GROQ_API_KEY",
	"NVIDIA_API_KEY",
	"NVAPI_KEY",
	"APINEX_API_KEY",
	"APINEX_KEY",
}

// Errors produced while reading or persisting configuration files.
Config_Error :: enum {
	None,
	Home_Dir_Unavailable,
	Invalid_Env_Key_Name,
	Invalid_Env_Value,
	Io,
	Invalid_Json,
}

// A single parsed `.env` assignment.
Env_Entry :: struct {
	key:   string,
	value: string,
}

// Custom provider/model definition loaded from `opencode.json` or `~/.yggdrasil/config.json`.
External_Model_Config :: struct {
	provider_name: string,
	model_id:      string,
	display_name:  Maybe(string),
	base_url:      Maybe(string),
	api_key:       Maybe(string),
	context_limit: Maybe(u64),
	output_limit:  Maybe(u64),
}

// Resolves the current user's home directory from standard environment variables.
home_dir :: proc() -> (string, bool) {
	if v, ok := os.lookup_env("HOME", context.allocator); ok && len(v) > 0 {
		return v, true
	}
	if v, ok := os.lookup_env("USERPROFILE", context.allocator); ok && len(v) > 0 {
		return v, true
	}
	drive, ok_d := os.lookup_env("HOMEDRIVE", context.allocator)
	hpath, ok_p := os.lookup_env("HOMEPATH", context.allocator)
	if ok_d && ok_p && len(drive) > 0 && len(hpath) > 0 {
		return strings.concatenate({drive, hpath}), true
	}
	return "", false
}

// Returns `<home>/.yggdrasil`.
get_global_config_dir :: proc(home: string) -> string {
	return path_join(home, ".yggdrasil")
}

// Returns `<home>/.yggdrasil/.env`.
get_global_env_path :: proc(home: string) -> string {
	return path_join(get_global_config_dir(home), ".env")
}

// Returns `~/.yggdrasil` using the current environment's home directory.
default_global_config_dir :: proc() -> (string, bool) {
	home, ok := home_dir()
	if !ok {
		return "", false
	}
	return get_global_config_dir(home), true
}

// Returns `~/.yggdrasil/.env` using the current environment's home directory.
default_global_env_path :: proc() -> (string, bool) {
	home, ok := home_dir()
	if !ok {
		return "", false
	}
	return get_global_env_path(home), true
}

// Validates an environment variable key name (`^[A-Za-z_][A-Za-z0-9_]*$`).
is_valid_env_key_name :: proc(key: string) -> bool {
	if len(key) == 0 {
		return false
	}
	first := key[0]
	if !((first >= 'a' && first <= 'z') || (first >= 'A' && first <= 'Z') || first == '_') {
		return false
	}
	for i := 1; i < len(key); i += 1 {
		c := key[i]
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') {
			return false
		}
	}
	return true
}

// Parses `.env` content into ordered `(key, value)` pairs.
//
// Handles comments, blank lines, optional `export ` prefix, single/double quotes,
// basic escape sequences inside double quotes, and inline `#` comments on unquoted values.
parse_dotenv :: proc(content: string) -> []Env_Entry {
	entries := make([dynamic]Env_Entry)
	stripped := strings.trim_prefix(content, "\xEF\xBB\xBF")

	for raw_line in rust_lines(stripped) {
		line := strings.trim_space(raw_line)
		if len(line) == 0 || line[0] == '#' {
			continue
		}
		if rest, ok := cut_prefix(line, "export "); ok {
			line = strings.trim_left_space(rest)
		}
		eq := strings.index_byte(line, '=')
		if eq < 0 {
			continue
		}
		raw_key := line[:eq]
		raw_val := line[eq + 1:]
		key := strings.trim_space(raw_key)
		if !is_valid_env_key_name(key) {
			continue
		}
		val := parse_dotenv_value(strings.trim_left_space(raw_val))
		append(&entries, Env_Entry{key = key, value = val})
	}
	return entries[:]
}

parse_dotenv_value :: proc(raw: string) -> string {
	if len(raw) > 0 && raw[0] == '"' {
		rest := raw[1:]
		out := strings.builder_make()
		i := 0
		for i < len(rest) {
			ch := rest[i]
			if ch == '"' {
				break
			}
			if ch == '\\' {
				if i + 1 < len(rest) {
					next := rest[i + 1]
					switch next {
					case 'n':  strings.write_byte(&out, '\n')
					case 'r':  strings.write_byte(&out, '\r')
					case 't':  strings.write_byte(&out, '\t')
					case '"':  strings.write_byte(&out, '"')
					case '\\': strings.write_byte(&out, '\\')
					case:
						strings.write_byte(&out, '\\')
						strings.write_byte(&out, next)
					}
					i += 2
				} else {
					strings.write_byte(&out, '\\')
					i += 1
				}
			} else {
				strings.write_byte(&out, ch)
				i += 1
			}
		}
		return strings.to_string(out)
	}

	if len(raw) > 0 && raw[0] == '\'' {
		rest := raw[1:]
		idx := strings.index_byte(rest, '\'')
		if idx >= 0 {
			return rest[:idx]
		}
		return rest
	}

	// Unquoted value: strip inline comment preceded by whitespace.
	prev_ws := false
	end := len(raw)
	for i := 0; i < len(raw); i += 1 {
		ch := raw[i]
		if ch == '#' && prev_ws {
			end = i
			break
		}
		prev_ws = ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' || ch == '\v' || ch == '\f'
	}
	return strings.trim_right_space(raw[:end])
}

is_known_api_key :: proc(key: string) -> bool {
	for k in KNOWN_API_KEY_ENV_VARS {
		if k == key {
			return true
		}
	}
	return false
}

// Loads `.env` variables into a merged map without mutating the process environment.
//
// Precedence (lowest to highest): `<cwd>/.env.local`, `<cwd>/.env`, `<home>/.yggdrasil/.env`, process env.
// Empty or whitespace-only entries for known API key variables are removed.
load_dotenv_map :: proc(cwd: string, home: string, has_home: bool, process_env: map[string]string) -> (map[string]string, Config_Error) {
	merged := make(map[string]string)
	candidates := make([dynamic]string)
	append(&candidates, path_join(cwd, ".env.local"))
	append(&candidates, path_join(cwd, ".env"))
	if has_home {
		append(&candidates, get_global_env_path(home))
	}

	for env_path in candidates {
		data, err := os.read_entire_file(env_path, context.allocator)
		if err == .Not_Exist {
			continue
		}
		if err != nil {
			return merged, .Io
		}
		// Workspace files come with the repository and are untrusted: they may
		// supply API keys only, never trust flags, endpoints or binary paths.
		trusted := has_home && env_path == get_global_env_path(home)
		for entry in parse_dotenv(string(data)) {
			if !trusted && !is_known_api_key(entry.key) {
				continue
			}
			merged[entry.key] = entry.value
		}
	}

	for k, v in process_env {
		merged[k] = v
	}

	for key in KNOWN_API_KEY_ENV_VARS {
		if v, ok := merged[key]; ok && len(strings.trim_space(v)) == 0 {
			delete_key(&merged, key)
		}
	}
	return merged, .None
}

// Snapshot of the current process environment as a map.
process_env_map :: proc() -> map[string]string {
	result := make(map[string]string)
	env, err := os.environ(context.allocator)
	if err != nil {
		return result
	}
	for entry in env {
		eq := strings.index_byte(entry, '=')
		if eq < 0 {
			continue
		}
		result[entry[:eq]] = entry[eq + 1:]
	}
	return result
}

// Loads environment variables from workspace `.env.local`, workspace `.env`, and `~/.yggdrasil/.env`
// into the process environment without overwriting variables already set.
load_environment_variables :: proc(cwd: string) -> Config_Error {
	process_env := process_env_map()
	home, has_home := home_dir()
	merged, err := load_dotenv_map(cwd, home, has_home, process_env)
	if err != .None {
		return err
	}
	for k, v in merged {
		if _, exists := process_env[k]; !exists {
			_ = os.set_env(k, v)
		}
	}
	for key in KNOWN_API_KEY_ENV_VARS {
		if val, ok := os.lookup_env(key, context.temp_allocator); ok {
			if len(strings.trim_space(val)) == 0 {
				_ = os.set_env(key, "")
			}
		}
	}
	return .None
}

// Returns the primary environment variable name storing the API key for a provider.
get_env_key_name_for_provider :: proc(provider: string) -> string {
	lower := strings.to_lower(provider, context.temp_allocator)
	switch lower {
	case "gemini":     return "GEMINI_API_KEY"
	case "anthropic":  return "ANTHROPIC_API_KEY"
	case "apinex":     return "APINEX_API_KEY"
	case "openrouter": return "OPENROUTER_API_KEY"
	case "groq":       return "GROQ_API_KEY"
	case "nim", "nvidia": return "NVIDIA_API_KEY"
	case:              return "OPENAI_API_KEY"
	}
}

Env_Lookup :: #type proc(name: string) -> (string, bool)

env_lookup_first_non_empty :: proc(names: []string, lookup: Env_Lookup) -> (string, bool) {
	for name in names {
		if val, ok := lookup(name); ok {
			trimmed := strings.trim_space(val)
			if len(trimmed) > 0 {
				return trimmed, true
			}
		}
	}
	return "", false
}

// Resolves an API key using a caller-supplied environment lookup function.
get_api_key_for_provider_from :: proc(provider: string, explicit_key: Maybe(string), lookup: Env_Lookup) -> (string, bool) {
	if raw, has := explicit_key.?; has {
		trimmed := strings.trim_space(raw)
		if len(trimmed) > 0 && trimmed != "not-needed" {
			return trimmed, true
		}
	}

	lower := strings.to_lower(provider, context.temp_allocator)
	switch lower {
	case "gemini":     return env_lookup_first_non_empty({"GEMINI_API_KEY", "GOOGLE_API_KEY"}, lookup)
	case "anthropic":  return env_lookup_first_non_empty({"ANTHROPIC_API_KEY"}, lookup)
	case "apinex":     return env_lookup_first_non_empty({"APINEX_API_KEY", "APINEX_KEY"}, lookup)
	case "openrouter": return env_lookup_first_non_empty({"OPENROUTER_API_KEY"}, lookup)
	case "groq":       return env_lookup_first_non_empty({"GROQ_API_KEY"}, lookup)
	case "nim", "nvidia": return env_lookup_first_non_empty({"NVIDIA_API_KEY", "NVAPI_KEY"}, lookup)
	case "openai":     return env_lookup_first_non_empty({"OPENAI_API_KEY"}, lookup)
	case:              return "", false
	}
}

@(private = "file")
proc_env_lookup :: proc(name: string) -> (string, bool) {
	return os.lookup_env(name, context.allocator)
}

// Resolves an API key from explicit input or the current process environment.
get_api_key_for_provider :: proc(provider: string, explicit_key: Maybe(string)) -> (string, bool) {
	return get_api_key_for_provider_from(provider, explicit_key, proc_env_lookup)
}

strip_outer_quotes :: proc(s: string) -> string {
	if len(s) >= 2 {
		first := s[0]
		last := s[len(s) - 1]
		if (first == '"' && last == '"') || (first == '\'' && last == '\'') {
			return s[1:len(s) - 1]
		}
	}
	return s
}

// Identifies the LLM provider from API key structure and prefix conventions.
identify_provider_from_api_key :: proc(api_key: Maybe(string)) -> (Provider_Type, bool) {
	raw, has := api_key.?
	if !has {
		return .ollama, false
	}
	key := strip_outer_quotes(strings.trim_space(raw))
	if len(key) == 0 {
		return .ollama, false
	}

	if strings.has_prefix(key, "AIza") {
		return .gemini, true
	}
	if strings.has_prefix(key, "sk-ant-") {
		return .anthropic, true
	}
	if strings.has_prefix(key, "sk-apx") || strings.has_prefix(key, "apx-") {
		return .apinex, true
	}
	if strings.has_prefix(key, "gsk_") || strings.has_prefix(key, "gsk-") {
		return .groq, true
	}
	if strings.has_prefix(key, "sk-or-") || strings.has_prefix(key, "or-") {
		return .openrouter, true
	}
	if strings.has_prefix(key, "nvapi-") || strings.has_prefix(key, "nvapi_") {
		return .nim, true
	}
	if strings.has_prefix(key, "sk-proj-") || strings.has_prefix(key, "sk-svcacct-") ||
	   strings.has_prefix(key, "sk-admin-") ||
	   (strings.has_prefix(key, "sk-") && !strings.has_prefix(key, "sk-ant-") &&
	    !strings.has_prefix(key, "sk-or-") && !strings.has_prefix(key, "sk-apx")) {
		return .openai, true
	}
	return .ollama, false
}

// Safely masks an API key for display (e.g. `"AIzaSy...9XYZ"`).
mask_api_key :: proc(api_key: Maybe(string)) -> string {
	raw, has := api_key.?
	if !has {
		return ""
	}
	trimmed := strip_outer_quotes(strings.trim_space(raw))
	if len(trimmed) == 0 {
		return ""
	}
	count := utf8.rune_count_in_string(trimmed)
	if count <= 8 {
		return "****"
	}
	prefix_b := strings.builder_make()
	idx := 0
	for r in trimmed {
		if idx >= 6 {
			break
		}
		strings.write_rune(&prefix_b, r)
		idx += 1
	}
	suffix_b := strings.builder_make()
	skip := count - 4
	idx = 0
	for r in trimmed {
		if idx >= skip {
			strings.write_rune(&suffix_b, r)
		}
		idx += 1
	}
	return fmt.aprintf("%s...%s", strings.to_string(prefix_b), strings.to_string(suffix_b))
}

@(private = "file")
escape_dotenv_double_quoted :: proc(value: string) -> string {
	b := strings.builder_make_len_cap(0, len(value))
	for i := 0; i < len(value); i += 1 {
		ch := value[i]
		if ch == '\\' {
			strings.write_string(&b, `\\`)
		} else if ch == '"' {
			strings.write_string(&b, `\"`)
		} else {
			strings.write_byte(&b, ch)
		}
	}
	return strings.to_string(b)
}

// Atomically writes or updates a single `KEY="VALUE"` entry in the specified `.env` file.
save_api_key_to_env_file :: proc(file_path: string, key_name: string, key_value: string) -> Config_Error {
	if !is_valid_env_key_name(key_name) {
		return .Invalid_Env_Key_Name
	}
	trimmed_value := strings.trim_space(key_value)
	if strings.contains_any(trimmed_value, "\n\r") {
		return .Invalid_Env_Value
	}

	parent := filepath.dir(file_path)
	if parent != "" {
		if err := os.make_directory_all(parent); err != nil {
			return .Io
		}
	}

	existing := ""
	data, rerr := os.read_entire_file(file_path, context.allocator)
	if rerr == nil {
		existing = string(data)
	} else if rerr != .Not_Exist {
		return .Io
	}

	new_line := fmt.aprintf("%s=\"%s\"", key_name, escape_dotenv_double_quoted(trimmed_value))
	updated := upsert_env_line(existing, key_name, new_line)
	if err := write_file_atomic(file_path, transmute([]u8)updated, true); err != nil {
		return .Io
	}
	return .None
}

upsert_env_line :: proc(content: string, key_name: string, new_line: string) -> string {
	replaced := false
	lines := make([dynamic]string)
	for line in rust_lines(content) {
		if !replaced && matches_env_assignment(line, key_name) {
			replaced = true
			append(&lines, new_line)
		} else {
			append(&lines, line)
		}
	}
	if !replaced {
		for len(lines) > 0 && lines[len(lines) - 1] == "" {
			pop(&lines)
		}
		append(&lines, new_line)
	}
	joined := strings.join(lines[:], "\n")
	return strings.concatenate({joined, "\n"})
}

matches_env_assignment :: proc(line: string, key_name: string) -> bool {
	trimmed := strings.trim_left_space(line)
	without_comment := trimmed
	if rest, ok := cut_prefix(trimmed, "#"); ok {
		without_comment = strings.trim_left_space(rest)
	}
	without_export := without_comment
	if rest, ok := cut_prefix(without_comment, "export "); ok {
		without_export = strings.trim_left_space(rest)
	}
	if !strings.has_prefix(without_export, key_name) {
		return false
	}
	rest := strings.trim_left_space(without_export[len(key_name):])
	return len(rest) > 0 && rest[0] == '='
}

// Saves an API key into `~/.yggdrasil/.env` and sets it in the current process environment.
save_api_key_to_global_env :: proc(key_name: string, key_value: string) -> (string, Config_Error) {
	home, ok := home_dir()
	if !ok {
		return "", .Home_Dir_Unavailable
	}
	file_path := get_global_env_path(home)
	if err := save_api_key_to_env_file(file_path, key_name, key_value); err != .None {
		return "", err
	}
	_ = os.set_env(key_name, strings.trim_space(key_value))
	return file_path, .None
}

// Loads custom provider & model definitions from `<home>/.config/opencode/opencode.json`
// and `<home>/.yggdrasil/config.json`.
load_opencode_config :: proc(home: string) -> ([]External_Model_Config, Config_Error) {
	candidates := []string{
		path_join(home, ".config", "opencode", "opencode.json"),
		path_join(home, ".yggdrasil", "config.json"),
	}

	configs := make([dynamic]External_Model_Config)
	for path in candidates {
		data, rerr := os.read_entire_file(path, context.allocator)
		if rerr == .Not_Exist {
			continue
		}
		if rerr != nil {
			return configs[:], .Io
		}
		parsed, ok := json_parse(string(data))
		if !ok {
			return configs[:], .Invalid_Json
		}
		providers_val, has_providers := json_get(parsed, "provider")
		if !has_providers {
			continue
		}
		providers, is_obj := json_value_as_object(providers_val)
		if !is_obj {
			continue
		}

		for provider_key, p_val in providers {
			base_url: Maybe(string)
			api_key: Maybe(string)
			if options, ok_opts := json_get(p_val, "options"); ok_opts {
				if s, ok_s := json_get_string(options, "baseURL"); ok_s {
					base_url = s
				}
				if s, ok_s := json_get_string(options, "apiKey"); ok_s {
					api_key = s
				}
			}
			models_val, has_models := json_get(p_val, "models")
			if !has_models {
				continue
			}
			models, models_ok := json_value_as_object(models_val)
			if !models_ok {
				continue
			}
			for model_key, m_val in models {
				cfg := External_Model_Config{
					provider_name = provider_key,
					model_id      = model_key,
					base_url      = base_url,
					api_key       = api_key,
				}
				if s, ok_s := json_get_string(m_val, "name"); ok_s {
					cfg.display_name = s
				}
				if limit, ok_lim := json_get(m_val, "limit"); ok_lim {
					if c, ok_c := json_get_i64(limit, "context"); ok_c && c >= 0 {
						cfg.context_limit = u64(c)
					}
					if o, ok_o := json_get_i64(limit, "output"); ok_o && o >= 0 {
						cfg.output_limit = u64(o)
					}
				}
				append(&configs, cfg)
			}
		}
	}
	return configs[:], .None
}
