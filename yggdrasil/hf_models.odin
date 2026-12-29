package yggdrasil

// HuggingFace model discovery/download + hardware fit estimation +
// llama-server benchmarking (locode model-picker feature set, simplified):
//  - search/list GGUF repos and files on huggingface.co
//  - download via the system curl.exe (redirects/resume/TLS handled there;
//    progress polled from the .part file size, SHA-256 verified when known)
//  - parse GGUF metadata headers (incl. from a 1 MiB range read) to size
//    KV-cache / GPU-layer estimates against detected CPU/RAM/VRAM
//  - benchmark a model through a managed llama-server using its /completion
//    timings (prompt_ms / predicted_ms), like locode's perf runs

import "core:c"
import "core:crypto/sha2"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

import "core:encoding/json"

import win32 "core:sys/windows"

when ODIN_OS == .Windows {
	foreign import hf_kernel32 "system:Kernel32.lib"
	foreign hf_kernel32 {
		@(link_name = "GlobalMemoryStatusEx") hf_GlobalMemoryStatusEx :: proc(buf: rawptr) -> c.int ---
	}
}

// ---------- HuggingFace search / listing ----------

Hf_Repo :: struct {
	id:           string,
	author:       string,
	downloads:    i64,
	likes:        i64,
	pipeline_tag: string,
	last_modified: string,
}

Hf_File :: struct {
	name:   string, // path within repo
	size:   i64,
	sha256: string, // lfs oid when available
}

hf_url_encode :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	hex := "0123456789ABCDEF"
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' || c == '~' {
			strings.write_byte(&b, c)
		} else {
			strings.write_byte(&b, '%')
			strings.write_byte(&b, hex[c >> 4])
			strings.write_byte(&b, hex[c & 0x0F])
		}
	}
	return strings.to_string(b)
}

hf_search :: proc(query: string, limit_in: int) -> ([]Hf_Repo, string) {
	limit := limit_in
	if limit <= 0 {
		limit = 20
	}
	url := fmt.aprintf("https://huggingface.co/api/models?search=%s&filter=gguf&sort=downloads&direction=-1&limit=%d", hf_url_encode(query), limit)
	res := http_request("GET", url, nil, "", 30_000)
	if len(res.error) > 0 {
		err_clone := strings.clone(res.error)
		http_response_free(&res)
		return nil, err_clone
	}
	if res.status != 200 {
		msg := fmt.aprintf("HuggingFace search failed (HTTP %d)", res.status)
		http_response_free(&res)
		return nil, msg
	}
	val, ok := json_parse(res.body)
	http_response_free(&res)
	if !ok {
		return nil, "HuggingFace search: invalid JSON response"
	}
	defer json_free(val)
	out := make([dynamic]Hf_Repo)
	arr, aok := json_value_as_array(val)
	if !aok {
		return out[:], ""
	}
	for item in arr {
		id, _ := json_get_string(item, "id")
		if len(id) == 0 {
			continue
		}
		repo := Hf_Repo{id = strings.clone(id)}
		if author, aok2 := id_author(id); aok2 {
			repo.author = strings.clone(author)
		}
		if dv, dok := json_get_i64(item, "downloads"); dok {
			repo.downloads = dv
		}
		if lv, lok := json_get_i64(item, "likes"); lok {
			repo.likes = lv
		}
		if pt, pok := json_get_string(item, "pipeline_tag"); pok {
			repo.pipeline_tag = strings.clone(pt)
		}
		if lm, lok := json_get_string(item, "lastModified"); lok {
			repo.last_modified = strings.clone(lm)
		}
		append(&out, repo)
	}
	return out[:], ""
}

id_author :: proc(id: string) -> (string, bool) {
	if idx := strings.index_byte(id, '/'); idx > 0 {
		return id[:idx], true
	}
	return "", false
}

hf_list_files :: proc(repo_id: string) -> ([]Hf_File, string) {
	url := fmt.aprintf("https://huggingface.co/api/models/%s?blobs=true", repo_id)
	res := http_request("GET", url, nil, "", 30_000)
	if len(res.error) > 0 {
		err_clone := strings.clone(res.error)
		http_response_free(&res)
		return nil, err_clone
	}
	if res.status != 200 {
		msg := fmt.aprintf("HuggingFace repo lookup failed (HTTP %d): %s", res.status, repo_id)
		http_response_free(&res)
		return nil, msg
	}
	val, ok := json_parse(res.body)
	http_response_free(&res)
	if !ok {
		return nil, "HuggingFace repo lookup: invalid JSON response"
	}
	defer json_free(val)
	out := make([dynamic]Hf_File)
	sib_v, sok := json_get(val, "siblings")
	if !sok {
		return out[:], ""
	}
	arr, aok := json_value_as_array(sib_v)
	if !aok {
		return out[:], ""
	}
	for item in arr {
		name, _ := json_get_string(item, "rfilename")
		if len(name) == 0 || !strings.has_suffix(strings.to_lower(name, context.temp_allocator), ".gguf") {
			continue
		}
		f := Hf_File{name = strings.clone(name)}
		if sv, svok := json_get_i64(item, "size"); svok {
			f.size = sv
		}
		if lv, lok := json_get(item, "lfs"); lok {
			if oid, ook := json_get_string(lv, "oid"); ook {
				f.sha256 = strings.clone(oid)
			}
			if f.size == 0 {
				if lsz, lok2 := json_get_i64(lv, "size"); lok2 {
					f.size = lsz
				}
			}
		}
		append(&out, f)
	}
	return out[:], ""
}

hf_default_models_dir :: proc() -> string {
	home, ok := home_dir()
	if !ok || len(home) == 0 {
		home = "."
	}
	return path_join(path_join(home, ".yggdrasil"), "models")
}

hf_download_url :: proc(repo_id, file: string) -> string {
	enc_file, _ := strings.replace_all(file, " ", "%20", context.temp_allocator)
	return fmt.aprintf("https://huggingface.co/%s/resolve/main/%s", repo_id, enc_file)
}

Hf_Progress_Cb :: #type proc(ctx: rawptr, done_bytes: i64, total_bytes: i64)

// Downloads repo/file into dest_dir via curl (-L -C - resume), verifying
// expected_sha256 when non-empty. dest ends up as dest_dir/<basename>;
// progress reported through cb (may be nil). cancel_flag checked between polls.
hf_download :: proc(repo_id, file, dest_dir_in, expected_sha256: string, expected_size: i64, cb: Hf_Progress_Cb, cb_ctx: rawptr, cancel_flag: ^bool) -> (string, string) {
	dest_dir := dest_dir_in
	if len(dest_dir) == 0 {
		dest_dir = hf_default_models_dir()
	}
	if err := os.make_directory_all(dest_dir); err != nil {
		return "", fmt.aprintf("cannot create models dir %s: %v", dest_dir, err)
	}
	// curl.exe ships with Windows 10+; fail loudly with guidance if absent.
	ver_args := make([dynamic]string)
	append(&ver_args, "curl.exe", "--version")
	vdesc := os.Process_Desc{command = ver_args[:]}
	if _, _, _, verr := os.process_exec(vdesc, context.temp_allocator); verr != nil {
		return "", "curl.exe not found (needed for resumable model downloads; install curl or download models manually from huggingface.co)"
	}
	dest := path_join(dest_dir, filepath.base(file))
	part := strings.concatenate({dest, ".part"})
	url := hf_download_url(repo_id, file)
	args := make([dynamic]string)
	append(&args, "curl.exe", "-s", "-L", "--fail", "-C", "-", "-o", part, url)
	desc := os.Process_Desc{command = args[:]}
	proc_h, serr := os.process_start(desc)
	if serr != nil {
		return "", fmt.aprintf("failed to start curl: %v", serr)
	}
	for {
		if cancel_flag != nil && cancel_flag^ {
			_ = os.process_kill(proc_h)
			_, _ = os.process_wait(proc_h, 3 * time.Second)
			return "", "download cancelled (partial .part file kept for resume)"
		}
		if cb != nil {
			done: i64 = 0
			if info, stat_err := os.stat(part, context.temp_allocator); stat_err == nil {
				done = info.size
			}
			cb(cb_ctx, done, expected_size)
		}
		if state, werr := os.process_wait(proc_h, 200 * time.Millisecond); werr == nil && state.exited {
			if state.exit_code != 0 {
				return "", fmt.aprintf("curl failed with exit code %d (network error, HTTP 4xx/5xx, or invalid repo/file?)", state.exit_code)
			}
			break
		}
	}
	if len(expected_sha256) == 64 {
		got, herr := hf_sha256_file(part)
		if len(herr) > 0 {
			return "", herr
		}
		if !strings.equal_fold(got, expected_sha256) {
			return "", fmt.aprintf("SHA-256 mismatch for %s (expected %s, got %s); corrupted download deleted", file, expected_sha256, got)
		}
	}
	_ = os.remove(dest)
	if rerr := os.rename(part, dest); rerr != nil {
		return "", fmt.aprintf("download finished but rename failed: %v", rerr)
	}
	if cb != nil {
		cb(cb_ctx, expected_size, expected_size)
	}
	return dest, ""
}

hf_sha256_file :: proc(path: string) -> (string, string) {
	f, err := os.open(path, os.O_RDONLY)
	if err != nil {
		return "", fmt.aprintf("cannot open %s: %v", path, err)
	}
	defer os.close(f)
	ctx: sha2.Context_256
	sha2.reset(&ctx)
	buf := make([]u8, 1 << 20)
	for {
		n, rerr := os.read(f, buf[:])
		if n > 0 {
			sha2.update(&ctx, buf[:n])
		}
		if rerr != nil || n <= 0 {
			break
		}
	}
	out: [32]u8
	sha2.final(&ctx, out[:])
	hexb := strings.builder_make(context.temp_allocator)
	hexchars := "0123456789abcdef"
	for b in out {
		strings.write_byte(&hexb, hexchars[b >> 4])
		strings.write_byte(&hexb, hexchars[b & 0x0F])
	}
	return strings.to_string(hexb), ""
}

// ---------- GGUF header parsing ----------

Gguf_Info :: struct {
	valid:           bool,
	version:         u32,
	arch:            string,
	name:            string,
	tensor_count:    u64,
	kv_count:        u64,
	context_length:  u32,
	block_count:     u32,
	embedding_length: u32,
	head_count:      u32,
	head_count_kv:   u32,
	key_length:      u32,
	value_length:    u32,
}

Gg_Reader :: struct {
	data: []u8,
	pos:  int,
	ok:   bool,
}

gg_u8 :: proc(g: ^Gg_Reader) -> u8 {
	if !g.ok || g.pos + 1 > len(g.data) {
		g.ok = false
		return 0
	}
	v := g.data[g.pos]
	g.pos += 1
	return v
}

gg_u16 :: proc(g: ^Gg_Reader) -> u16 {
	lo := u16(gg_u8(g))
	hi := u16(gg_u8(g))
	return lo | hi << 8
}

gg_u32 :: proc(g: ^Gg_Reader) -> u32 {
	b0 := u32(gg_u8(g))
	b1 := u32(gg_u8(g))
	b2 := u32(gg_u8(g))
	b3 := u32(gg_u8(g))
	return b0 | b1 << 8 | b2 << 16 | b3 << 24
}

gg_u64 :: proc(g: ^Gg_Reader) -> u64 {
	lo := u64(gg_u32(g))
	hi := u64(gg_u32(g))
	return lo | hi << 32
}

gg_str :: proc(g: ^Gg_Reader) -> string {
	n := gg_u64(g)
	if !g.ok || n > 1_048_576 {
		g.ok = false
		return ""
	}
	if g.pos + int(n) > len(g.data) {
		g.ok = false
		return ""
	}
	s := string(g.data[g.pos:g.pos + int(n)])
	g.pos += int(n)
	return s
}

// Reads one GGUF metadata value; returns numeric bits (ints) or string payload.
gg_value :: proc(g: ^Gg_Reader, vtype: u32) -> (u64, string) {
	switch vtype {
	case 0, 1, 7: // u8, i8, bool
		return u64(gg_u8(g)), ""
	case 2, 3: // u16, i16
		return u64(gg_u16(g)), ""
	case 4, 5: // u32, i32
		return u64(gg_u32(g)), ""
	case 6: // f32
		return u64(gg_u32(g)), ""
	case 8: // string
		return 0, gg_str(g)
	case 9: // array
		etype := gg_u32(g)
		count := gg_u64(g)
		for i: u64 = 0; i < count && g.ok; i += 1 {
			_, _ = gg_value(g, etype)
		}
		return 0, ""
	case 10: // u64
		return gg_u64(g), ""
	case 11: // i64
		return gg_u64(g), ""
	case 12: // f64
		return gg_u64(g), ""
	case:
		g.ok = false
		return 0, ""
	}
}

gguf_parse_header :: proc(data: []u8) -> Gguf_Info {
	info := Gguf_Info{}
	g := Gg_Reader{data = data, ok = true}
	if len(data) < 24 {
		return info
	}
	magic := gg_u32(&g)
	if magic != 0x46554747 { // "GGUF" little-endian
		return info
	}
	info.version = gg_u32(&g)
	if info.version != 2 && info.version != 3 {
		return info
	}
	info.tensor_count = gg_u64(&g)
	info.kv_count = gg_u64(&g)
	info.valid = true
	for i: u64 = 0; i < info.kv_count && g.ok; i += 1 {
		key := gg_str(&g)
		if !g.ok {
			break
		}
		vtype := gg_u32(&g)
		num, str := gg_value(&g, vtype)
		if !g.ok {
			break
		}
		switch key {
		case "general.architecture":
			info.arch = str
		case "general.name":
			info.name = str
		case:
			if strings.has_suffix(key, ".context_length") {
				info.context_length = u32(num)
			} else if strings.has_suffix(key, ".block_count") {
				info.block_count = u32(num)
			} else if strings.has_suffix(key, ".embedding_length") {
				info.embedding_length = u32(num)
			} else if strings.has_suffix(key, ".attention.head_count_kv") {
				info.head_count_kv = u32(num)
			} else if strings.has_suffix(key, ".attention.head_count") {
				info.head_count = u32(num)
			} else if strings.has_suffix(key, ".attention.key_length") {
				info.key_length = u32(num)
			} else if strings.has_suffix(key, ".attention.value_length") {
				info.value_length = u32(num)
			}
		}
	}
	return info
}

// Reads up to the first 1 MiB of a GGUF file and parses its header.
gguf_info_for_file :: proc(path: string) -> (Gguf_Info, i64) {
	info := Gguf_Info{}
	size: i64 = 0
	if st, serr := os.stat(path, context.temp_allocator); serr == nil {
		size = st.size
	}
	f, ferr := os.open(path, os.O_RDONLY)
	if ferr != nil {
		return info, size
	}
	defer os.close(f)
	buf := make([]u8, int(min(size, 1_048_576)))
	defer delete(buf)
	n_read := 0
	for n_read < len(buf) {
		n, rerr := os.read(f, buf[n_read:])
		if n <= 0 || rerr != nil {
			break
		}
		n_read += n
	}
	info = gguf_parse_header(buf[:n_read])
	// arch/name slice into buf; clone them so the buffer can be freed.
	if len(info.arch) > 0 {
		info.arch = strings.clone(info.arch)
	}
	if len(info.name) > 0 {
		info.name = strings.clone(info.name)
	}
	return info, size
}

// ---------- split shards & sidecars (mmproj / engram PLE) ----------

Split_Info :: struct {
	prefix:      string, // original-case prefix before -NNNNN-of-MMMMM
	index:       int,
	count:       int,
	index_width: int,
	count_str:   string,
	ok:          bool,
}

gg_digits_to_int :: proc(s: string) -> (int, bool) {
	if len(s) == 0 {
		return 0, false
	}
	v := 0
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		v = v * 10 + int(c - '0')
	}
	return v, true
}

// Parses *-NNNNN-of-MMMMM.gguf split-shard filenames.
gguf_parse_split_name :: proc(filename: string) -> Split_Info {
	info := Split_Info{}
	name := filepath.base(filename)
	lower := strings.to_lower(name, context.temp_allocator)
	if !strings.has_suffix(lower, ".gguf") {
		return info
	}
	stem := name[:len(name) - 5]
	of_pos := strings.last_index(stem, "-of-")
	if of_pos < 0 {
		return info
	}
	count_str := stem[of_pos + 4:]
	count, cok := gg_digits_to_int(count_str)
	if !cok || len(count_str) < 2 {
		return info
	}
	// scan backwards over index digits
	i := of_pos - 1
	for i >= 0 && stem[i] >= '0' && stem[i] <= '9' {
		i -= 1
	}
	idx_start := i + 1
	width := of_pos - idx_start
	if width < 2 || idx_start <= 0 || stem[idx_start - 1] != '-' {
		return info
	}
	index, iok := gg_digits_to_int(stem[idx_start:of_pos])
	if !iok || count < 2 || index < 1 || index > count {
		return info
	}
	info.prefix = stem[:idx_start - 1]
	if len(info.prefix) == 0 {
		return info
	}
	info.index = index
	info.count = count
	info.index_width = width
	info.count_str = count_str
	info.ok = true
	return info
}

gguf_first_shard_path :: proc(path: string) -> string {
	sp := gguf_parse_split_name(path)
	if !sp.ok || sp.index == 1 {
		return path
	}
	// rebuild part 1 filename preserving digit widths
	idx_digits := strings.builder_make(context.temp_allocator)
	for i := 1; i < sp.index_width; i += 1 {
		strings.write_byte(&idx_digits, '0')
	}
	strings.write_byte(&idx_digits, '1')
	name1 := fmt.aprintf("%s-%s-of-%s.gguf", sp.prefix, strings.to_string(idx_digits), sp.count_str)
	dir := filepath.dir(path)
	if len(dir) == 0 || dir == "." {
		return name1
	}
	return path_join(dir, name1)
}

gguf_split_total_size :: proc(path: string) -> i64 {
	sp := gguf_parse_split_name(path)
	if !sp.ok {
		if st, serr := os.stat(path, context.temp_allocator); serr == nil {
			return st.size
		}
		return 0
	}
	dir := filepath.dir(path)
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil {
		return 0
	}
	total: i64 = 0
	for e in entries {
		ep := gguf_parse_split_name(e.name)
		if ep.ok && ep.count == sp.count && strings.equal_fold(ep.prefix, sp.prefix) {
			total += e.size
		}
	}
	if total == 0 {
		if st, serr := os.stat(path, context.temp_allocator); serr == nil {
			return st.size
		}
	}
	return total
}

gguf_is_mmproj_name :: proc(filename: string) -> bool {
	name := filepath.base(filename)
	lower := strings.to_lower(name, context.temp_allocator)
	if !strings.has_suffix(lower, ".gguf") {
		return false
	}
	stem := lower[:len(lower) - 5]
	for i := 0; i + 6 <= len(stem); i += 1 {
		if stem[i:i + 6] == "mmproj" {
			before_ok := i == 0 || stem[i - 1] == '-' || stem[i - 1] == '_' || stem[i - 1] == '.'
			after_idx := i + 6
			after_ok := after_idx == len(stem) || stem[after_idx] == '-' || stem[after_idx] == '_' || stem[after_idx] == '.'
			if before_ok && after_ok {
				return true
			}
		}
	}
	return false
}

// Returns the lowercased prefix for *-engram-*.gguf filenames.
gguf_is_engram_name :: proc(filename: string) -> (string, bool) {
	name := filepath.base(filename)
	lower := strings.to_lower(name, context.temp_allocator)
	if !strings.has_suffix(lower, ".gguf") || strings.has_prefix(name, ".") {
		return "", false
	}
	if strings.contains(lower, ".part") || strings.contains(lower, ".tmp") || strings.contains(lower, "download") {
		return "", false
	}
	stem := lower[:len(lower) - 5]
	idx := strings.index(stem, "-engram-")
	if idx <= 0 {
		return "", false
	}
	rest := stem[idx + 8:]
	if len(strings.trim_space(rest)) == 0 {
		return "", false
	}
	return stem[:idx], true
}

gguf_quant_like :: proc(tail_upper: string) -> bool {
	switch tail_upper {
	case "BF16", "F16", "F32", "Q8_0", "MXFP4", "MXFP8", "NVFP4", "F8_E4M3", "F8_E5M2":
		return true
	}
	if len(tail_upper) >= 3 && tail_upper[0] == 'I' && tail_upper[1] == 'Q' && tail_upper[2] >= '1' && tail_upper[2] <= '4' {
		rest := tail_upper[3:]
		switch rest {
		case "", "_XXS", "_XS", "_S", "_M", "_L", "_NL":
			return true
		}
		return false
	}
	if len(tail_upper) >= 2 && tail_upper[0] == 'Q' && tail_upper[1] >= '2' && tail_upper[1] <= '8' {
		rest := tail_upper[2:]
		switch rest {
		case "", "_0", "_1", "_K", "_K_S", "_K_M", "_K_L", "_K_XL", "_K_XXL":
			return true
		}
		return false
	}
	return false
}

// exact = stem minus .gguf minus split suffix; base = exact minus quant suffix.
gguf_model_stems :: proc(filename: string) -> (exact: string, base: string, ok: bool) {
	name := filepath.base(filename)
	lower := strings.to_lower(name, context.temp_allocator)
	if !strings.has_suffix(lower, ".gguf") {
		return "", "", false
	}
	stem_lower := lower[:len(lower) - 5]
	exact = stem_lower
	if sp := gguf_parse_split_name(name); sp.ok {
		exact = strings.to_lower(sp.prefix, context.temp_allocator)
	}
	if len(exact) == 0 {
		return "", "", false
	}
	base = exact
	for _ in 0..<2 {
		sep := -1
		for i := len(base) - 1; i >= 0; i -= 1 {
			if base[i] == '-' || base[i] == '_' || base[i] == '.' {
				sep = i
				break
			}
		}
		if sep < 0 {
			break
		}
		tail := strings.to_upper(base[sep + 1:], context.temp_allocator)
		if !gguf_quant_like(tail) {
			break
		}
		base = base[:sep]
		if strings.has_suffix(base, "-ud") {
			base = base[:len(base) - 3]
		}
	}
	if len(base) == 0 {
		base = exact
	}
	return exact, base, true
}

gguf_vision_arch :: proc(arch: string) -> bool {
	a := strings.to_lower(arch, context.temp_allocator)
	if strings.contains(a, "vl") || strings.contains(a, "vision") {
		return true
	}
	switch a {
	case "clip", "qwen35moe", "qwen3moe", "qwen2moe", "llava", "mllama", "llama4", "gemma3", "pixtral", "internvl", "aya_vision", "moondream", "phi3v", "phi4mm", "smolvlm", "minicpmv":
		return true
	}
	return false
}

gguf_tokens :: proc(s: string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	cur := strings.builder_make(context.temp_allocator)
	flush :: proc(cur: ^strings.Builder, out: ^[dynamic]string) {
		t := strings.to_string(cur^)
		if len(t) >= 2 {
			append(out, t)
		}
		cur^ = strings.builder_make(context.temp_allocator)
	}
	_ = flush
	lower := strings.to_lower(s, context.temp_allocator)
	for i := 0; i < len(lower); i += 1 {
		c := lower[i]
		if (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') {
			strings.write_byte(&cur, c)
		} else {
			t := strings.to_string(cur)
			if len(t) >= 2 {
				append(&out, t)
			}
			cur = strings.builder_make(context.temp_allocator)
		}
	}
	t := strings.to_string(cur)
	if len(t) >= 2 {
		append(&out, t)
	}
	return out[:]
}

gguf_token_score :: proc(a, b: string) -> int {
	at := gguf_tokens(a)
	bt := gguf_tokens(b)
	score := 0
	for tok in bt {
		for atok in at {
			if atok == tok {
				score += 1
				break
			}
		}
	}
	return score
}

// Finds an associated vision projector for a model file (same directory).
// Single candidate: attached when the model arch looks vision-capable or
// filename/arch tokens overlap. Multiple: best token overlap, unique winner only.
find_mmproj_for_model :: proc(model_path: string) -> (string, bool) {
	dir := filepath.dir(model_path)
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil {
		return "", false
	}
	self_lower := strings.to_lower(filepath.base(model_path), context.temp_allocator)
	cands := make([dynamic]string, context.temp_allocator)
	for e in entries {
		if e.type == .Directory {
			continue
		}
		if !gguf_is_mmproj_name(e.name) {
			continue
		}
		if strings.to_lower(e.name, context.temp_allocator) == self_lower {
			continue
		}
		gi, _ := gguf_info_for_file(e.fullpath)
		if !gi.valid {
			continue
		}
		append(&cands, e.fullpath)
	}
	if len(cands) == 0 {
		return "", false
	}
	model_name := filepath.base(model_path)
	if len(cands) == 1 {
		gg, _ := gguf_info_for_file(model_path)
		cand := cands[0]
		if gguf_vision_arch(gg.arch) || gguf_token_score(model_name, filepath.base(cand)) > 0 || gguf_token_score(strings.concatenate({gg.arch, " ", gg.name}), filepath.base(cand)) > 0 {
			return cand, true
		}
		return "", false
	}
	best := ""
	best_score := 0
	tied := false
	for cand in cands {
		score := gguf_token_score(model_name, filepath.base(cand))
		if score > best_score {
			best = cand
			best_score = score
			tied = false
		} else if score == best_score && score > 0 {
			tied = true
		}
	}
	if best_score > 0 && !tied {
		return best, true
	}
	return "", false
}

Engram_Cand :: struct {
	path: string,
	size: i64,
	rank: int, // 0 exact stem, 1 quant-stripped stem
	loc:  int, // 0 sibling, 1 engram/ subdir
	name: string,
}

// Finds a standalone *-engram-*.gguf PLE table for a model (sibling or engram/ subdir).
find_engram_for_model :: proc(model_path: string) -> (string, i64, bool) {
	exact, base_stem, ok := gguf_model_stems(model_path)
	if !ok {
		return "", 0, false
	}
	dir := filepath.dir(model_path)
	cands := make([dynamic]Engram_Cand)
	collect_engram :: proc(search_dir: string, loc: int, exact: string, base_stem: string, model_path: string, cands: ^[dynamic]Engram_Cand) {
		entries, err := os.read_all_directory_by_path(search_dir, context.temp_allocator)
		if err != nil {
			return
		}
		for e in entries {
			if e.type == .Directory || e.size == 0 {
				continue
			}
			prefix, pok := gguf_is_engram_name(e.name)
			if !pok {
				continue
			}
			rank := -1
			if prefix == exact {
				rank = 0
			} else if prefix == base_stem {
				rank = 1
			} else {
				continue
			}
			if strings.equal_fold(e.fullpath, model_path) {
				continue
			}
			gi, _ := gguf_info_for_file(e.fullpath)
			if !gi.valid {
				continue
			}
			append(cands, Engram_Cand{path = e.fullpath, size = e.size, rank = rank, loc = loc, name = e.name})
		}
	}
	collect_engram(dir, 0, exact, base_stem, model_path, &cands)
	collect_engram(path_join(dir, "engram"), 1, exact, base_stem, model_path, &cands)
	if len(cands) == 0 {
		return "", 0, false
	}
	// sort by (rank, loc, name)
	for i in 1..<len(cands) {
		for j := i; j > 0; j -= 1 {
			a, b := cands[j - 1], cands[j]
			swap := b.rank < a.rank || (b.rank == a.rank && b.loc < a.loc) || (b.rank == a.rank && b.loc == a.loc && strings.to_lower(b.name, context.temp_allocator) < strings.to_lower(a.name, context.temp_allocator))
			if !swap {
				break
			}
			cands[j - 1], cands[j] = b, a
		}
	}
	return cands[0].path, cands[0].size, true
}

// ---------- hardware detection ----------

Hardware_Info :: struct {
	cpu_cores:  int,
	cpu_name:   string,
	total_ram:  i64,
	free_ram:   i64,
	gpu_name:   string,
	vram_total: i64, // 0 = unknown
}

hf_wide_to_string :: proc(w: []u16) -> string {
	b := strings.builder_make(context.temp_allocator)
	for c in w {
		if c == 0 {
			break
		}
		strings.write_rune(&b, rune(c))
	}
	return strings.to_string(b)
}

hf_str_to_wide :: proc(s: string) -> []u16 {
	out := make([dynamic]u16, context.temp_allocator)
	for r in s {
		append(&out, u16(r))
	}
	append(&out, 0)
	return out[:]
}

hf_reg_string :: proc(subkey, value: string) -> string {
	when ODIN_OS == .Windows {
		dbuf := make([]u16, 256, context.temp_allocator)
		dsz: win32.DWORD = win32.DWORD(len(dbuf) * 2)
		dtype: win32.DWORD = 0
		st := win32.RegGetValueW(
			win32.HKEY_LOCAL_MACHINE,
			cast(win32.LPCWSTR)raw_data(hf_str_to_wide(subkey)),
			cast(win32.LPCWSTR)raw_data(hf_str_to_wide(value)),
			win32.RRF_RT_REG_SZ, &dtype, cast(rawptr)raw_data(dbuf), &dsz)
		if st != 0 {
			return ""
		}
		return hf_wide_to_string(dbuf[:int(dsz) / 2])
	} else {
		return ""
	}
}

detect_hardware :: proc() -> Hardware_Info {
	info := Hardware_Info{cpu_cores = os.get_processor_core_count()}
	when ODIN_OS == .Windows {
		// RAM via GlobalMemoryStatusEx (raw 64-byte buffer; offsets fixed by Win32 ABI).
		buf: [64]u8
		dwords := transmute([^]u32)raw_data(buf[:])
		dwords[0] = 64
		if hf_GlobalMemoryStatusEx(raw_data(buf[:])) != 0 {
			qwords := transmute([^]u64)raw_data(buf[:])
			info.total_ram = i64(qwords[1])
			info.free_ram = i64(qwords[2])
		}
		// GPU VRAM + CPU name via registry (nvidia-smi absent on AMD systems).
		// NOTE: must use win32's own RegGetValueW bindings — redeclaring the
		// advapi32 foreign procs clashes with core:os's transitive win32 imports.
		class_key := "SYSTEM\\CurrentControlSet\\Control\\Class\\{4d36e968-e325-11ce-bfc1-08002be10318}"
		for idx in 0..<10 {
			sub := fmt.aprintf("%s\\000%d", class_key, idx)
			mem_size: u64 = 0
			mem_type: win32.DWORD = 0
			msz: win32.DWORD = 8
			st := win32.RegGetValueW(win32.HKEY_LOCAL_MACHINE, cast(win32.LPCWSTR)raw_data(hf_str_to_wide(sub)), cast(win32.LPCWSTR)raw_data(hf_str_to_wide("HardwareInformation.qwMemorySize")), win32.RRF_RT_QWORD, &mem_type, cast(rawptr)&mem_size, &msz)
			if st != 0 {
				continue
			}
			desc := hf_reg_string(sub, "DriverDesc")
			if mem_size > u64(info.vram_total) && !strings.contains(strings.to_lower(desc, context.temp_allocator), "basic") {
				info.vram_total = i64(mem_size)
				info.gpu_name = strings.clone(desc)
			}
		}
		info.cpu_name = strings.clone(strings.trim_space(hf_reg_string("HARDWARE\\DESCRIPTION\\System\\CentralProcessor\\0", "ProcessorNameString")))
	}
	return info
}

// ---------- fit estimation ----------

Fit_Assessment :: struct {
	label:        string, // "Fits VRAM" | "Tight VRAM" | "RAM offload" | "Very tight" | "RAM OK (GPU unknown)"
	weights:      i64,
	kv_bytes:     i64,
	compute:      i64,
	total_vram:   i64,
	ctx:          u32,
	kv_type:      string, // "f16" | "q8_0"
	gpu_layers:   int,    // suggested -ngl (-1 = all/server default)
	threads:      int,
	notes:        string,
}

fmt_bytes :: proc(n: i64) -> string {
	if n < 1024 {
		return fmt.aprintf("%d B", n)
	}
	if n < 1024 * 1024 {
		return fmt.aprintf("%.0f MB", f64(n) / 1024 / 1024)
	}
	if n < 1024 * 1024 * 1024 {
		return fmt.aprintf("%.0f MB", f64(n) / 1024 / 1024)
	}
	return fmt.aprintf("%.1f GB", f64(n) / 1024 / 1024 / 1024)
}

assess_fit :: proc(hw: Hardware_Info, file_size: i64, gg: Gguf_Info, ctx_want: u32) -> Fit_Assessment {
	a := Fit_Assessment{weights = file_size, compute = 256 * 1024 * 1024, gpu_layers = -1}
	ctx := ctx_want
	if ctx == 0 {
		ctx = 32_768
	}
	if gg.context_length > 0 && ctx > gg.context_length {
		ctx = gg.context_length
	}
	a.ctx = ctx
	// KV bytes/token estimate.
	head_dim: u32 = gg.key_length
	if head_dim == 0 && gg.value_length > 0 {
		head_dim = gg.value_length
	}
	if head_dim == 0 && gg.head_count > 0 && gg.embedding_length > 0 {
		head_dim = gg.embedding_length / gg.head_count
	}
	kv_heads := gg.head_count_kv
	if kv_heads == 0 {
		kv_heads = gg.head_count
	}
	kv_per_token_f16: f64 = 8192 // heuristic fallback (~layers×kv_heads×head_dim×2×2)
	if gg.block_count > 0 && kv_heads > 0 && head_dim > 0 {
		kv_per_token_f16 = f64(gg.block_count) * f64(kv_heads) * f64(head_dim) * 2 * 2
	}
	kv_f16 := i64(f64(ctx) * kv_per_token_f16)
	a.kv_type = "f16"
	a.kv_bytes = kv_f16
	avail_ram := hw.free_ram
	if avail_ram <= 0 {
		avail_ram = hw.total_ram
	}
	if hw.vram_total > 0 && kv_f16 > i64(f64(hw.vram_total) * 0.35) {
		// KV pressure high: suggest q8_0 (~half the bytes).
		a.kv_type = "q8_0"
		a.kv_bytes = i64(f64(kv_f16) * 0.53)
	}
	a.total_vram = a.weights + a.kv_bytes + a.compute
	// suggested gpu layers from remaining VRAM budget
	suggest_ngl :: proc(a: ^Fit_Assessment, hw: Hardware_Info, gg: Gguf_Info) {
		if gg.block_count == 0 || hw.vram_total <= 0 {
			a.gpu_layers = -1
			return
		}
		budget := i64(f64(hw.vram_total) * 0.92) - a.kv_bytes - a.compute
		if budget <= 0 {
			a.gpu_layers = 0
			return
		}
		per_layer := f64(a.weights) / f64(gg.block_count + 2)
		if per_layer <= 0 {
			a.gpu_layers = -1
			return
		}
		layers := int(f64(budget) / per_layer)
		if layers >= int(gg.block_count) {
			a.gpu_layers = -1
		} else {
			a.gpu_layers = max(0, layers)
		}
	}
	cores := hw.cpu_cores
	a.threads = cores > 4 ? cores - 2 : max(1, cores)
	if hw.vram_total > 0 {
		switch {
		case a.total_vram <= i64(f64(hw.vram_total) * 0.92):
			a.label = "Fits VRAM"
			a.gpu_layers = -1
		case a.weights/2 + a.kv_bytes + a.compute <= i64(f64(hw.vram_total) * 0.92):
			a.label = "Tight VRAM"
			suggest_ngl(&a, hw, gg)
		case avail_ram > 0 && a.weights + a.kv_bytes <= i64(f64(avail_ram) * 0.85):
			a.label = "RAM offload"
			suggest_ngl(&a, hw, gg)
		case:
			a.label = "Very tight"
			suggest_ngl(&a, hw, gg)
		}
	} else if avail_ram > 0 && a.weights + a.kv_bytes <= i64(f64(avail_ram) * 0.7) {
		a.label = "RAM OK (GPU unknown)"
	} else {
		a.label = "Very tight"
	}
	a.notes = fmt.aprintf("weights %s · KV %s @%d ctx (%s) · +compute %s", fmt_bytes(a.weights), fmt_bytes(a.kv_bytes), a.ctx, a.kv_type, fmt_bytes(a.compute))
	return a
}

// ---------- benchmark ----------

Bench_Result :: struct {
	model_path:     string,
	ctx:            u32,
	load_ms:        i64,
	prompt_tokens:  i64,
	prompt_ms:      f64,
	predicted_tokens: i64,
	predicted_ms:   f64,
	prefill_tps:    f64,
	gen_tps:        f64,
	error:          string,
}

json_get_f64 :: proc(v: json.Value, key: string) -> (f64, bool) {
	inner, ok := json_get(v, key)
	if !ok {
		return 0, false
	}
	#partial switch x in inner {
	case json.Float:
		return f64(x), true
	case json.Integer:
		return f64(x), true
	}
	return 0, false
}

// Benchmarks a model through a managed llama-server using /completion
// server timings (locode-style). Uses a dedicated bench port by default so a
// user's running server is never disturbed (owned servers are stopped after).
llama_bench_model :: proc(cfg_in: Llama_Config) -> Bench_Result {
	cfg := cfg_in
	if cfg.port <= 0 {
		cfg.port = 18099
	}
	if cfg.ctx_size == 0 {
		cfg.ctx_size = 8192
	}
	res := Bench_Result{model_path = cfg.model_path, ctx = cfg.ctx_size}
	start := now_ms()
	rt, err := llama_runtime_ensure(cfg)
	res.load_ms = i64(now_ms() - start)
	if len(err) > 0 {
		res.error = err
		return res
	}
	defer llama_runtime_stop(rt)
	b := strings.builder_make()
	for i in 0..<48 {
		strings.write_string(&b, "The quick brown fox jumps over the lazy dog. ")
	}
	w: Json_Writer
	jw_init(&w)
	defer jw_destroy(&w)
	jw_begin_object(&w)
	jw_key(&w, "prompt"); jw_string_value(&w, strings.to_string(b))
	jw_key(&w, "n_predict"); jw_int(&w, 128)
	jw_key(&w, "cache_prompt"); jw_bool(&w, false)
	jw_key(&w, "temperature"); jw_float(&w, 0)
	jw_end_object(&w)
	body := strings.clone(jw_string(&w))
	url := fmt.aprintf("http://%s:%d/completion", rt.host, rt.port)
	resp := http_request("POST", url, nil, body, 300_000)
	delete(body)
	if len(resp.error) > 0 {
		res.error = strings.clone(resp.error)
		http_response_free(&resp)
		return res
	}
	if resp.status < 200 || resp.status >= 300 {
		res.error = fmt.aprintf("benchmark request failed (HTTP %d)", resp.status)
		http_response_free(&resp)
		return res
	}
	val, ok := json_parse(resp.body)
	http_response_free(&resp)
	if !ok {
		res.error = "benchmark: invalid response JSON"
		return res
	}
	defer json_free(val)
	timings, tok := json_get(val, "timings")
	if !tok {
		res.error = "benchmark: response had no timings (server too old?)"
		return res
	}
	if v, vok := json_get_i64(timings, "prompt_n"); vok {
		res.prompt_tokens = v
	}
	if v, vok := json_get_f64(timings, "prompt_ms"); vok {
		res.prompt_ms = v
	}
	if v, vok := json_get_i64(timings, "predicted_n"); vok {
		res.predicted_tokens = v
	}
	if v, vok := json_get_f64(timings, "predicted_ms"); vok {
		res.predicted_ms = v
	}
	if res.prompt_ms > 0 {
		res.prefill_tps = f64(res.prompt_tokens) * 1000.0 / res.prompt_ms
	}
	if res.predicted_ms > 0 {
		res.gen_tps = f64(res.predicted_tokens) * 1000.0 / res.predicted_ms
	}
	return res
}
