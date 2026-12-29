package yggdrasil

// Workspace containment on the real location, so symlinks and junctions
// inside the workspace cannot lead outside it.

import "core:os"
import "core:path/filepath"
import "core:strings"

// Resolves the longest existing prefix of an absolute path, then re-appends the
// rest. Fails for a link whose target cannot be resolved.
resolve_links :: proc(path: string) -> (string, bool) {
	cur := path
	rest := ""
	for {
		if real, ok := real_existing_path(cur); ok {
			if len(rest) == 0 {
				return real, true
			}
			joined, jerr := filepath.join([]string{real, rest})
			return joined, jerr == nil
		}
		if _, lerr := os.lstat(cur, context.temp_allocator); lerr == nil {
			return "", false // exists but unresolvable: dangling or unreadable link
		}
		parent := filepath.dir(cur)
		if parent == cur || len(parent) == 0 {
			return "", false
		}
		base := filepath.base(cur)
		if len(rest) == 0 {
			rest = strings.clone(base)
		} else {
			joined, jerr := filepath.join([]string{base, rest})
			if jerr != nil {
				return "", false
			}
			rest = joined
		}
		cur = parent
	}
}

path_is_within_real :: proc(workspace, path: string) -> bool {
	if !path_is_within(workspace, path) {
		return false
	}
	ws, ws_ok := resolve_links(workspace)
	p, p_ok := resolve_links(path)
	return ws_ok && p_ok && path_is_within(ws, p)
}
