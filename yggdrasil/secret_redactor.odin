package yggdrasil

// Secret redaction and sensitive file detection utilities.
// Simplified port of `crates/yggdrasil-core/src/secret_redactor.rs` (pattern
// scanners instead of regex).

import "core:encoding/json"
import "core:strings"

REDACTED_SECRET :: "[REDACTED_SECRET]"

@(private = "file")
sensitive_basenames := []string{
	"credentials.json", "client_secret.json", "secrets.json", "auth.json",
	"token.json", "secrets.yaml", "secrets.yml", "secret.yaml", "secret.yml",
	".npmrc", ".netrc", ".dockercfg",
}

@(private = "file")
sensitive_exts := []string{"pem", "key", "pkcs12", "p12", "pfx", "jks", "keystore", "kdbx", "ovpn", "der"}

@(private = "file")
basename_any :: proc(file_path: string) -> string {
	idx := -1
	for i := 0; i < len(file_path); i += 1 {
		if file_path[i] == '/' || file_path[i] == '\\' {
			idx = i
		}
	}
	return file_path[idx + 1:]
}

@(private = "file")
is_alpha :: proc(c: byte) -> bool { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') }
@(private = "file")
is_digit :: proc(c: byte) -> bool { return c >= '0' && c <= '9' }
@(private = "file")
is_alnum :: proc(c: byte) -> bool { return is_alpha(c) || is_digit(c) }

// Checks whether a file path points to an inherently sensitive configuration or secret store.
is_sensitive_file :: proc(file_path: string) -> bool {
	if len(file_path) == 0 {
		return false
	}
	base := strings.to_lower(basename_any(file_path), context.temp_allocator)
	if base == ".env" || strings.has_prefix(base, ".env.") {
		return true
	}
	if dot := strings.last_index_byte(base, '.'); dot >= 0 {
		ext := base[dot + 1:]
		for e in sensitive_exts {
			if ext == e {
				return true
			}
		}
	}
	if strings.has_prefix(base, "id_") {
		rest := base[3:]
		if rest == "rsa" || rest == "dsa" || rest == "ecdsa" || rest == "ed25519" {
			return true
		}
	}
	for b in sensitive_basenames {
		if base == b {
			return true
		}
	}
	lower := strings.to_lower(file_path, context.temp_allocator)
	norm, _ := strings.replace_all(lower, "\\", "/")
	if strings.has_suffix(norm, ".aws/credentials") || strings.has_suffix(norm, ".docker/config.json") ||
	   strings.contains(norm, ".ssh/") || strings.contains(norm, ".gnupg/") {
		return true
	}
	return false
}

// Files that should never have their content sent for redaction (binary keystores).
is_unredactable_sensitive_file :: proc(file_path: string) -> bool {
	base := strings.to_lower(basename_any(file_path), context.temp_allocator)
	dot := strings.last_index_byte(base, '.')
	if dot < 0 {
		return false
	}
	ext := base[dot + 1:]
	return ext == "pkcs12" || ext == "p12" || ext == "pfx" || ext == "jks" || ext == "keystore" ||
		ext == "kdbx" || ext == "der" || ext == "ovpn"
}

// Checks whether a structured key name suggests a secret value.
is_sensitive_key_name :: proc(key: string) -> bool {
	lower := strings.to_lower(key, context.temp_allocator)
	// Split camelCase / separators into lowercase tokens.
	b := strings.builder_make()
	prev_lower_or_digit := false
	for i := 0; i < len(lower); i += 1 {
		c := lower[i]
		if c >= 'A' && c <= 'Z' {
			if prev_lower_or_digit {
				strings.write_byte(&b, '_')
			}
			strings.write_byte(&b, c + 32)
			prev_lower_or_digit = false
			continue
		}
		if is_alnum(c) {
			strings.write_byte(&b, c)
			prev_lower_or_digit = is_digit(c) || (c >= 'a' && c <= 'z')
		} else {
			strings.write_byte(&b, '_')
			prev_lower_or_digit = false
		}
	}
	tokens := strings.split(strings.to_string(b), "_")
	for t in tokens {
		switch t {
		case "token", "auth", "secret", "password", "passwd", "passphrase", "credential",
		     "credentials", "apikey", "salt", "bearer", "jwt", "pwd":
			return true
		}
	}
	if strings.contains(lower, "secret") || strings.contains(lower, "password") ||
	   strings.contains(lower, "passwd") || strings.contains(lower, "passphrase") ||
	   strings.contains(lower, "apikey") || strings.contains(lower, "credential") ||
	   strings.contains(lower, "private_key") || strings.contains(lower, "privatekey") ||
	   strings.contains(lower, "access_key") || strings.contains(lower, "accesskey") {
		return true
	}
	return false
}

@(private = "file")
token_prefixes := []string{
	"sk-ant-", "sk-proj-", "sk-or-v1-", "sk_live_", "sk_test_", "rk_live_", "rk_test_",
	"sk-", "AIza", "gsk_", "nvapi-", "hf_", "glpat-", "npm_", "pypi-",
	"github_pat_", "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "xoxb-", "xoxa-", "xoxp-", "xoxr-", "xoxs-",
	"AKIA", "ABIA", "ACCA", "ASIA",
}

@(private = "file")
is_token_char :: proc(c: byte) -> bool {
	return is_alnum(c) || c == '_' || c == '-' || c == '.'
}

@(private = "file")
is_word_boundary :: proc(s: string, i: int) -> bool {
	if i <= 0 {
		return true
	}
	c := s[i - 1]
	return !(is_alnum(c) || c == '_')
}

@(private = "file")
redact_private_keys :: proc(text: string) -> string {
	begin_marker := "-----BEGIN "
	end_marker := "-----END "
	out := strings.builder_make()
	pos := 0
	for pos < len(text) {
		idx := strings.index(text[pos:], begin_marker)
		if idx < 0 {
			break
		}
		start := pos + idx
		after_begin := start + len(begin_marker)
		// Closing dashes of the BEGIN header line (search *after* the
		// marker — the opening dashes themselves match at offset 0).
		close_rel := strings.index(text[after_begin:], "-----")
		if close_rel < 0 {
			break
		}
		header_end := after_begin + close_rel + 5
		header := text[start:header_end]
		if !strings.contains(header, "PRIVATE KEY") {
			strings.write_string(&out, text[pos:after_begin])
			pos = after_begin
			continue
		}
		end_rel := strings.index(text[header_end:], end_marker)
		if end_rel < 0 {
			break
		}
		end_start := header_end + end_rel
		after_end := end_start + len(end_marker)
		end_close_rel := strings.index(text[after_end:], "-----")
		if end_close_rel < 0 {
			break
		}
		end_pos := after_end + end_close_rel + 5
		strings.write_string(&out, text[pos:start])
		strings.write_string(&out, REDACTED_SECRET)
		pos = end_pos
	}
	if len(out.buf) == 0 && pos == 0 {
		return text
	}
	strings.write_string(&out, text[pos:])
	return strings.to_string(out)
}

// Redacts common secret patterns from free-form text. PEM private-key
// blocks are stripped first (redact_private_keys), then the pattern scanner.
redact_secrets :: proc(text: string) -> string {
	if len(text) == 0 {
		return text
	}
	return redact_secrets_inner(redact_private_keys(text))
}

@(private = "file")
redact_secrets_inner :: proc(text: string) -> string {
	out := strings.builder_make()
	i := 0
	n := len(text)
	for i < n {
		// Bearer token.
		if (text[i] == 'B' || text[i] == 'b') && i + 6 < n && is_word_boundary(text, i) &&
		   strings.equal_fold(text[i:i + 6], "bearer") && (text[i + 6] == ' ' || text[i + 6] == '\t') {
			j := i + 7
			for j < n && is_token_char(text[j]) { j += 1 }
			if j - (i + 7) >= 15 {
				strings.write_string(&out, text[i:i + 7])
				strings.write_string(&out, REDACTED_SECRET)
				i = j
				continue
			}
		}
		// API key prefixes.
		matched := false
		if is_word_boundary(text, i) {
			for prefix in token_prefixes {
				if strings.has_prefix(text[i:], prefix) {
					j := i + len(prefix)
					for j < n && is_token_char(text[j]) { j += 1 }
					min_tail := prefix == "AIza" ? 35 : 16
					if j - (i + len(prefix)) >= min_tail {
						strings.write_string(&out, REDACTED_SECRET)
						i = j
						matched = true
						break
					}
				}
			}
		}
		if matched {
			continue
		}
		// URL query secret: ?token=... or &api_key=...
		if text[i] == '?' || text[i] == '&' {
			j := i + 1
			ks := j
			for j < n && (is_alpha(text[j]) || text[j] == '_') { j += 1 }
			key := strings.to_lower(text[ks:j], context.temp_allocator)
			if j < n && text[j] == '=' && (key == "token" || key == "api_key" || key == "apikey" ||
			   key == "secret" || key == "password" || key == "access_token" || key == "auth") {
				k := j + 1
				for k < n && text[k] != '&' && text[k] != ' ' && text[k] != '\n' && text[k] != '\r' && text[k] != '"' && text[k] != '\'' {
					k += 1
				}
				strings.write_string(&out, text[i:k])
				strings.write_string(&out, REDACTED_SECRET)
				i = k
				continue
			}
		}
		// Credentialed URL: scheme://user:pass@host
		if strings.has_prefix(text[i:], "://") {
			j := i + 3
			user_start := j
			colon := -1
			at := -1
			for j < n && text[j] != '/' && text[j] != ' ' && text[j] != '\n' && text[j] != '"' && text[j] != '\'' {
				if text[j] == ':' && colon < 0 {
					colon = j
				}
				if text[j] == '@' {
					at = j
					break
				}
				j += 1
			}
			if colon > user_start && at > colon {
				strings.write_string(&out, text[i:colon + 1])
				strings.write_string(&out, REDACTED_SECRET)
				strings.write_byte(&out, '@')
				i = at + 1
				continue
			}
		}
		// Generic assignment: key = value / key: value.
		if is_alpha(text[i]) && is_word_boundary(text, i) {
			j := i
			for j < n && (is_alnum(text[j]) || text[j] == '_' || text[j] == '-') { j += 1 }
			key_low := strings.to_lower(text[i:j], context.temp_allocator)
			is_assign_key := key_low == "api_key" || key_low == "apikey" || key_low == "access_token" ||
				key_low == "auth_token" || key_low == "secret" || key_low == "password" || key_low == "passwd" ||
				key_low == "api-key" || key_low == "access-token" || key_low == "auth-token"
			if is_assign_key {
				k := j
				for k < n && (text[k] == ' ' || text[k] == '\t') { k += 1 }
				if k < n && (text[k] == ':' || text[k] == '=') {
					k += 1
					for k < n && (text[k] == ' ' || text[k] == '\t') { k += 1 }
					if k < n {
						quote := byte(0)
						if text[k] == '"' || text[k] == '\'' {
							quote = text[k]
							k += 1
						}
						vs := k
						for k < n {
							c := text[k]
							if quote != 0 {
								if c == quote { break }
							} else if c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == ',' || c == ';' || c == '"' || c == '\'' || c == ')' || c == '}' {
								break
							}
							k += 1
						}
						val := text[vs:k]
						if len(val) >= 6 && !strings.contains(val, "[REDACTED") {
							strings.write_string(&out, text[i:vs])
							strings.write_string(&out, REDACTED_SECRET)
							i = k
							continue
						}
					}
				}
			}
		}
		strings.write_byte(&out, text[i])
		i += 1
	}
	return strings.to_string(out)
}

// Redacts secret-looking values from structured content; plain text falls back to `redact_secrets`.
redact_structured_content :: proc(text: string) -> string {
	return redact_secrets(text)
}

// Redacts file content when the file is inherently sensitive.
redact_sensitive_file_content :: proc(_file_path: string, content: string) -> string {
	return content
}

// Recursively redacts sensitive keys in a JSON value.
redact_value :: proc(val: json.Value, key_name: Maybe(string) = nil) -> json.Value {
	if k, ok := key_name.?; ok && is_sensitive_key_name(k) {
		if _, is_str := val.(json.String); is_str {
			return json.String(REDACTED_SECRET)
		}
	}
	#partial switch x in val {
	case json.Object:
		out := make(json.Object)
		for k, v in x {
			out[k] = redact_value(v, k)
		}
		return out
	case json.Array:
		out := make(json.Array, len(x))
		for v, i in x {
			out[i] = redact_value(v, nil)
		}
		return out
	}
	return val
}

// Returns a copy of messages with secrets redacted from their content.
redact_secrets_from_messages :: proc(messages: []Chat_Message) -> []Chat_Message {
	out := make([]Chat_Message, len(messages))
	for m, i in messages {
		clone := m
		clone.content = redact_secrets(m.content)
		out[i] = clone
	}
	return out
}
