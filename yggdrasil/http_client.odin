package yggdrasil

// Minimal blocking HTTP/1.1 client over `core:net` + `core:crypto/tls`.
// Supports http:// and https://, JSON bodies, chunked responses, and timeouts.

import "core:crypto/tls"
import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:time"

Http_Response :: struct {
	ok:      bool,
	status:  int,
	body:    string, // slice of raw_owned (or the decoded owned string when chunked)
	error:   string,
	headers: map[string]string, // lower-cased header names (nil on transport error)
	raw_owned: string, // allocation owning body; release with http_response_free
}

// Frees the response buffers (body allocation, headers, error string).
// Call after the body has been parsed/copied — json.parse copies strings,
// so bodies are dead once parsed. Safe to call on zero responses.
http_response_free :: proc(res: ^Http_Response) {
	if len(res.raw_owned) > 0 {
		delete(res.raw_owned)
		res.raw_owned = ""
	}
	if res.headers != nil {
		for k, v in res.headers {
			delete(k)
			delete(v)
		}
		delete(res.headers)
		res.headers = nil
	}
	if len(res.error) > 0 {
		delete(res.error)
		res.error = ""
	}
	res.body = ""
}

parse_http_url :: proc(url: string) -> (scheme, host: string, port: int, path: string, ok: bool) {
	idx := strings.index(url, "://")
	if idx < 0 {
		return "", "", 0, "", false
	}
	scheme = url[:idx]
	rest := url[idx + 3:]

	end := len(rest)
	for i := 0; i < len(rest); i += 1 {
		if rest[i] == '/' || rest[i] == '?' || rest[i] == '#' {
			end = i
			break
		}
	}
	authority := rest[:end]
	path = rest[end:]
	if fi := strings.index_byte(path, '#'); fi >= 0 {
		path = path[:fi]
	}
	if len(path) == 0 {
		path = "/"
	} else if path[0] == '?' {
		path = strings.concatenate({"/", path})
	}

	host = authority
	port_str := ""
	if len(authority) > 0 && authority[0] == '[' {
		rb := strings.index_byte(authority, ']')
		if rb > 0 {
			host = authority[1:rb]
			if rb + 1 < len(authority) && authority[rb + 1] == ':' {
				port_str = authority[rb + 2:]
			}
		}
	} else if ci := strings.last_index_byte(authority, ':'); ci >= 0 {
		host = authority[:ci]
		port_str = authority[ci + 1:]
	}
	if len(host) == 0 {
		return "", "", 0, "", false
	}

	is_https := strings.equal_fold(scheme, "https")
	if len(port_str) == 0 {
		port = is_https ? 443 : 80
	} else {
		p, pok := strconv.parse_int(port_str)
		if !pok || p <= 0 || p > 65535 {
			return "", "", 0, "", false
		}
		port = p
	}
	return scheme, host, port, path, true
}

@(private = "file")
decode_chunked :: proc(s: string) -> string {
	out := strings.builder_make()
	i := 0
	for i < len(s) {
		le := strings.index(s[i:], "\r\n")
		if le < 0 {
			break
		}
		size_str := strings.trim_space(s[i:i + le])
		if semi := strings.index_byte(size_str, ';'); semi >= 0 {
			size_str = size_str[:semi]
		}
		size, ok := strconv.parse_int(strings.trim_space(size_str), 16)
		if !ok {
			// tolerate LF-only line endings
			le = strings.index_byte(s[i:], '\n')
			break
		}
		i += le + 2
		if size <= 0 {
			break
		}
		if i + size > len(s) {
			size = len(s) - i
		}
		strings.write_string(&out, s[i:i + size])
		i += size
		if i + 1 < len(s) && s[i] == '\r' && s[i + 1] == '\n' {
			i += 2
		} else if i < len(s) && s[i] == '\n' {
			i += 1
		}
	}
	return strings.to_string(out)
}

@(private = "file")
http_parse_response :: proc(raw: string) -> (status: int, body: string, headers: map[string]string, owned: string, ok: bool) {
	owned = raw // caller frees via Http_Response.raw_owned (or on failure)
	header_end := strings.index(raw, "\r\n\r\n")
	sep_len := 4
	if header_end < 0 {
		header_end = strings.index(raw, "\n\n")
		sep_len = 2
	}
	if header_end < 0 {
		return 0, "", nil, owned, false
	}
	head := raw[:header_end]
	rest := raw[header_end + sep_len:]

	line_end := strings.index(head, "\r\n")
	status_line := line_end >= 0 ? head[:line_end] : head
	sp := strings.index_byte(status_line, ' ')
	if sp < 0 {
		return 0, "", nil, owned, false
	}
	rest_status := strings.trim_left_space(status_line[sp + 1:])
	code_end := 0
	for code_end < len(rest_status) && rest_status[code_end] >= '0' && rest_status[code_end] <= '9' {
		code_end += 1
	}
	code, sok := strconv.parse_int(rest_status[:code_end])
	if !sok {
		return 0, "", nil, owned, false
	}
	status = code

	// Response headers (lower-cased names) — MCP streamable-HTTP servers
	// hand back Mcp-Session-Id here, so callers need to see them.
	headers = make(map[string]string)
	for line in strings.split_lines(head, context.temp_allocator) {
		ci := strings.index_byte(line, ':')
		if ci <= 0 {
			continue // status line / junk
		}
		key := strings.to_lower(strings.trim_space(line[:ci]), context.temp_allocator)
		val := strings.trim_space(line[ci + 1:])
		if len(key) > 0 {
			headers[strings.clone(key)] = strings.clone(val)
		}
	}

	head_lower := strings.to_lower(head, context.temp_allocator)
	if strings.contains(head_lower, "transfer-encoding: chunked") || strings.contains(head_lower, "transfer-encoding:chunked") {
		decoded := decode_chunked(rest)
		delete(raw)
		owned = decoded
		rest = decoded
	}
	return status, rest, headers, owned, true
}

// Performs a blocking HTTP request and returns the response status and body.
// `url` must include the scheme (`http://` or `https://`). Extra headers are
// `name`, `value` pairs. `timeout_ms` (if > 0) sets socket send/receive timeouts.
http_request :: proc(method, url: string, headers: [][2]string = nil, body: string = "", timeout_ms: int = 0, extra_content_type: string = "") -> Http_Response {
	scheme, host, port, path, ok := parse_http_url(url)
	if !ok {
		return Http_Response{error = fmt.aprintf("invalid URL: %s", url)}
	}
	is_https := strings.equal_fold(scheme, "https")

	tcp, derr := net.dial_tcp_from_hostname_with_port_override(host, port)
	if derr != nil {
		return Http_Response{error = fmt.aprintf("connect %s:%d failed: %v", host, port, derr)}
	}
	if timeout_ms > 0 {
		dur := time.Duration(timeout_ms) * time.Millisecond
		_ = net.set_option(tcp, .Receive_Timeout, dur)
		_ = net.set_option(tcp, .Send_Timeout, dur)
	}

	b := strings.builder_make()
	strings.write_string(&b, method)
	strings.write_byte(&b, ' ')
	strings.write_string(&b, path)
	strings.write_string(&b, " HTTP/1.1\r\nHost: ")
	strings.write_string(&b, host)
	if (is_https && port != 443) || (!is_https && port != 80) {
		strings.write_byte(&b, ':')
		strings.write_string(&b, fmt.tprintf("%d", port))
	}
	strings.write_string(&b, "\r\nUser-Agent: yggdrasil/")
	strings.write_string(&b, YGGDRASIL_VERSION)
	strings.write_string(&b, "\r\nAccept-Encoding: identity\r\nConnection: close\r\n")

	has_content_type := false
	has_accept := false
	for h in headers {
		if strings.equal_fold(h[0], "Content-Type") {
			has_content_type = true
		}
		if strings.equal_fold(h[0], "Accept") {
			has_accept = true
		}
		if strings.equal_fold(h[0], "Host") || strings.equal_fold(h[0], "Connection") ||
		   strings.equal_fold(h[0], "Content-Length") || strings.equal_fold(h[0], "User-Agent") {
			continue
		}
		strings.write_string(&b, h[0])
		strings.write_string(&b, ": ")
		strings.write_string(&b, h[1])
		strings.write_string(&b, "\r\n")
	}
	if !has_accept {
		strings.write_string(&b, "Accept: application/json\r\n")
	}
	if !has_content_type && len(body) > 0 {
		ct := len(extra_content_type) > 0 ? extra_content_type : "application/json"
		strings.write_string(&b, "Content-Type: ")
		strings.write_string(&b, ct)
		strings.write_string(&b, "\r\n")
	}
	if len(body) > 0 || method == "POST" || method == "PUT" || method == "PATCH" {
		strings.write_string(&b, "Content-Length: ")
		strings.write_string(&b, fmt.tprintf("%d", len(body)))
		strings.write_string(&b, "\r\n")
	}
	strings.write_string(&b, "\r\n")
	strings.write_string(&b, body)
	request := strings.to_string(b)

	response := make([dynamic]u8)
	err_msg := ""

	if is_https {
		socket: tls.Socket
		herr := tls.client_handshake(&socket, tcp, host, nil)
		if herr != nil {
			net.close(tcp)
			return Http_Response{error = fmt.aprintf("TLS handshake with %s failed: %v", host, herr)}
		}
		defer tls.close(&socket)

		sent := 0
		for sent < len(request) {
			n, serr := tls.send(&socket, transmute([]u8)request[sent:])
			if serr != nil {
				err_msg = fmt.aprintf("send failed: %v", serr)
				break
			}
			if n <= 0 {
				break
			}
			sent += n
		}
		if len(err_msg) == 0 {
			chunk: [16384]u8
			for {
				n, _ := tls.recv(&socket, chunk[:])
				if n > 0 {
					append(&response, ..chunk[:n])
				}
				if n <= 0 {
					break
				}
			}
		}
	} else {
		defer net.close(tcp)
		sent := 0
		for sent < len(request) {
			n, serr := net.send_tcp(tcp, transmute([]u8)request[sent:])
			if serr != nil {
				err_msg = fmt.aprintf("send failed: %v", serr)
				break
			}
			if n <= 0 {
				break
			}
			sent += n
		}
		if len(err_msg) == 0 {
			chunk: [16384]u8
			for {
				n, _ := net.recv_tcp(tcp, chunk[:])
				if n > 0 {
					append(&response, ..chunk[:n])
				}
				if n <= 0 {
					break
				}
			}
		}
	}

	delete(request)
	if len(err_msg) > 0 {
		delete(response)
		return Http_Response{error = err_msg}
	}
	if len(response) == 0 {
		delete(response)
		return Http_Response{error = "empty response from server"}
	}
	raw_str := string(response[:]) // shares response backing; owned by the parse result now
	status, resp_body, resp_headers, owned, pok := http_parse_response(raw_str)
	if !pok {
		if len(owned) > 0 {
			delete(owned)
		}
		return Http_Response{error = "malformed HTTP response"}
	}
	return Http_Response{ok = true, status = status, body = resp_body, headers = resp_headers, raw_owned = owned}
}
