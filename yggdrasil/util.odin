package yggdrasil

// Shared utility helpers: SHA-256 hashing, hex encoding,
// UTC ISO-8601 formatting, and atomic temp-write + sync + rename.
// Port of `crates/yggdrasil-core/src/util.rs`.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

@(private = "file")
temp_counter: u64 = 1

@(private = "file")
sha256_k := [64]u32{
	0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
	0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
	0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
	0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
	0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
	0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
	0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
	0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}

@(private = "file")
rotr32 :: #force_inline proc(x: u32, n: u32) -> u32 {
	return (x >> n) | (x << (32 - n))
}

// Computes the raw 32-byte SHA-256 digest of `data` (FIPS 180-4).
sha256 :: proc(data: []u8) -> [32]u8 {
	h := [8]u32{
		0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
		0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
	}

	bit_len := u64(len(data)) * 8
	padded := make([dynamic]u8, 0, ((len(data) + 9 + 63) / 64) * 64)
	defer delete(padded)
	append(&padded, ..data)
	append(&padded, 0x80)
	for len(padded) % 64 != 56 {
		append(&padded, 0)
	}
	for i := 7; i >= 0; i -= 1 {
		append(&padded, u8(bit_len >> (u32(i) * 8)))
	}

	for off := 0; off < len(padded); off += 64 {
		chunk := padded[off:off + 64]
		w: [64]u32
		for i in 0 ..< 16 {
			w[i] = (u32(chunk[i * 4]) << 24) | (u32(chunk[i * 4 + 1]) << 16) |
				(u32(chunk[i * 4 + 2]) << 8) | u32(chunk[i * 4 + 3])
		}
		for i in 16 ..< 64 {
			s0 := rotr32(w[i - 15], 7) ~ rotr32(w[i - 15], 18) ~ (w[i - 15] >> 3)
			s1 := rotr32(w[i - 2], 17) ~ rotr32(w[i - 2], 19) ~ (w[i - 2] >> 10)
			w[i] = w[i - 16] + s0 + w[i - 7] + s1
		}

		a, b, c, d, e, f, g, hh := h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7]
		for i in 0 ..< 64 {
			s1 := rotr32(e, 6) ~ rotr32(e, 11) ~ rotr32(e, 25)
			ch := (e & f) ~ ((~e) & g)
			temp1 := hh + s1 + ch + sha256_k[i] + w[i]
			s0 := rotr32(a, 2) ~ rotr32(a, 13) ~ rotr32(a, 22)
			maj := (a & b) ~ (a & c) ~ (b & c)
			temp2 := s0 + maj

			hh = g
			g = f
			f = e
			e = d + temp1
			d = c
			c = b
			b = a
			a = temp1 + temp2
		}

		h[0] += a
		h[1] += b
		h[2] += c
		h[3] += d
		h[4] += e
		h[5] += f
		h[6] += g
		h[7] += hh
	}

	out: [32]u8
	for i in 0 ..< 8 {
		out[i * 4 + 0] = u8(h[i] >> 24)
		out[i * 4 + 1] = u8(h[i] >> 16)
		out[i * 4 + 2] = u8(h[i] >> 8)
		out[i * 4 + 3] = u8(h[i])
	}
	return out
}

// Encodes raw bytes as lowercase hexadecimal.
hex_encode :: proc(bytes: []u8) -> string {
	hex := "0123456789abcdef"
	b := strings.builder_make_len_cap(0, len(bytes) * 2)
	for x in bytes {
		strings.write_byte(&b, hex[x >> 4])
		strings.write_byte(&b, hex[x & 0x0f])
	}
	return strings.to_string(b)
}

@(private = "file")
hex_decode_digit :: proc(c: u8) -> (u8, bool) {
	switch c {
	case '0' ..= '9': return c - '0', true
	case 'a' ..= 'f': return c - 'a' + 10, true
	case 'A' ..= 'F': return c - 'A' + 10, true
	}
	return 0, false
}

// Decodes a hexadecimal string into raw bytes. Returns ok=false on malformed input.
hex_decode :: proc(s: string) -> ([]u8, bool) {
	if len(s) % 2 != 0 {
		return nil, false
	}
	out := make([]u8, len(s) / 2)
	for i in 0 ..< len(out) {
		hi, ok1 := hex_decode_digit(s[i * 2])
		lo, ok2 := hex_decode_digit(s[i * 2 + 1])
		if !ok1 || !ok2 {
			delete(out)
			return nil, false
		}
		out[i] = (hi << 4) | lo
	}
	return out, true
}

// Computes the lowercase hexadecimal SHA-256 digest of `data` (FIPS 180-4).
sha256_hex :: proc(data: []u8) -> string {
	digest := sha256(data)
	return hex_encode(digest[:])
}

// Formats a UTC timestamp in milliseconds since the Unix epoch as RFC 3339 /
// ISO-8601 (`YYYY-MM-DDTHH:MM:SS.sssZ`), matching JavaScript `Date.prototype.toISOString()`.
iso8601_utc :: proc(ms: u64) -> string {
	total_secs := ms / 1000
	millis := ms % 1000
	days := i64(total_secs / 86400)
	secs_of_day := total_secs % 86400
	hour := secs_of_day / 3600
	minute := (secs_of_day % 3600) / 60
	second := secs_of_day % 60

	// Howard Hinnant's civil_from_days algorithm (proleptic Gregorian calendar).
	z := days + 719468
	era := (z >= 0 ? z : z - 146096) / 146097
	doe := u64(z - era * 146097)
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	y := i64(yoe) + era * 400
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	day := doy - (153 * mp + 2) / 5 + 1
	month := mp < 10 ? mp + 3 : mp - 9
	year := month <= 2 ? y + 1 : y

	return fmt.aprintf("%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
		year, month, day, hour, minute, second, millis)
}

// Formats the current UTC time as RFC 3339 / ISO-8601 (`YYYY-MM-DDTHH:MM:SS.sssZ`).
iso8601_now_utc :: proc() -> string {
	ns := time.time_to_unix_nano(time.now())
	ms := ns > 0 ? u64(ns) / 1_000_000 : u64(0)
	return iso8601_utc(ms)
}

// Current wall-clock time in milliseconds since the Unix epoch.
now_ms :: proc() -> u64 {
	ns := time.time_to_unix_nano(time.now())
	return ns > 0 ? u64(ns) / 1_000_000 : 0
}

// Atomically writes `bytes` to `target` via sibling temp file, sync, and rename.
// Creates missing parent directories. On failure before the rename, the temp
// file is removed and any existing `target` is left untouched.
write_file_atomic :: proc(target: string, bytes: []u8, private := false) -> os.Error {
	parent := filepath.dir(target)
	if parent == "" {
		parent = "."
	}
	if err := os.make_directory_all(parent); err != nil {
		return err
	}

	base := filepath.base(target)
	if base == "" {
		base = "file"
	}
	nonce := u64(max(time.time_to_unix_nano(time.now()), 0))
	seq := temp_counter
	temp_counter += 1
	tmp_path := fmt.aprintf(".%s.%d.%d.%d.tmp", base, os.get_pid(), nonce, seq)
	defer delete(tmp_path)

	f, oerr := os.open(tmp_path, os.O_WRONLY | os.O_CREATE | os.O_EXCL)
	if oerr != nil {
		return oerr
	}
	_, werr := os.write(f, bytes)
	serr := os.sync(f)
	cerr := os.close(f)
	if werr != nil || serr != nil || cerr != nil {
		_ = os.remove(tmp_path)
		if werr != nil {
			return werr
		}
		if serr != nil {
			return serr
		}
		return cerr
	}
	if rerr := os.rename(tmp_path, target); rerr != nil {
		_ = os.remove(tmp_path)
		return rerr
	}
	_ = private
	return nil
}

// Reads an entire file, returning (data, true) on success.
read_file_string :: proc(path: string) -> (string, bool) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return "", false
	}
	return string(data), true
}

// Splits `s` into lines like Rust's `str::lines()`: on '\n', stripping a trailing '\r',
// and without a trailing empty line for text ending in a newline.
rust_lines :: proc(s: string) -> []string {
	out := make([dynamic]string)
	i := 0
	for i < len(s) {
		start := i
		for i < len(s) && s[i] != '\n' {
			i += 1
		}
		line := s[start:i]
		if len(line) > 0 && line[len(line) - 1] == '\r' {
			line = line[:len(line) - 1]
		}
		append(&out, line)
		if i < len(s) {
			i += 1
		}
	}
	return out[:]
}

// Removes `prefix` from `s` if present, reporting whether it was present.
cut_prefix :: proc(s: string, prefix: string) -> (string, bool) {
	if strings.has_prefix(s, prefix) {
		return s[len(prefix):], true
	}
	return s, false
}

// Removes `suffix` from `s` if present, reporting whether it was present.
cut_suffix :: proc(s: string, suffix: string) -> (string, bool) {
	if strings.has_suffix(s, suffix) {
		return s[:len(s) - len(suffix)], true
	}
	return s, false
}

// Joins path segments with the platform separator.
path_join :: proc(parts: ..string) -> string {
	res, err := filepath.join(parts)
	_ = err
	return res
}
