#+build !windows
package yggdrasil

import "core:os"

real_existing_path :: proc(path: string) -> (string, bool) {
	real, err := os.get_absolute_path(path, context.allocator)
	return real, err == nil
}
