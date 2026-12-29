package yggdrasil

import win32 "core:sys/windows"
import "core:strings"

real_existing_path :: proc(path: string) -> (string, bool) {
	wide := win32.utf8_to_wstring(path, context.temp_allocator)
	h := win32.CreateFileW(wide, 0, win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE,
		nil, win32.OPEN_EXISTING, win32.FILE_FLAG_BACKUP_SEMANTICS, nil)
	if h == win32.INVALID_HANDLE_VALUE {
		return "", false
	}
	defer win32.CloseHandle(h)
	buf := make([]u16, 32768, context.temp_allocator)
	n := win32.GetFinalPathNameByHandleW(h, cstring16(raw_data(buf)), u32(len(buf)), 0)
	if n == 0 || int(n) >= len(buf) {
		return "", false
	}
	s, err := win32.utf16_to_utf8(buf[:n], context.allocator)
	if err != nil {
		return "", false
	}
	if strings.has_prefix(s, `\\?\UNC\`) {
		return strings.concatenate({`\\`, s[8:]}), true
	}
	return strings.trim_prefix(s, `\\?\`), true
}
