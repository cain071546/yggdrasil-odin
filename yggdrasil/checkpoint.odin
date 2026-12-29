package yggdrasil

// In-memory file checkpoint manager backing `/undo`.
// Port of the session-undo portion of `git_checkpoint.rs` (simplified:
// snapshots modified files before each turn and restores them on undo).

import "core:os"
import "core:strings"

File_Snapshot :: struct {
	existed: bool,
	content: string,
}

Checkpoint :: struct {
	files: map[string]File_Snapshot,
}

Checkpoint_Manager :: struct {
	stack:            [dynamic]Checkpoint,
	max_checkpoints:  int,
	total_recorded:   int,
}

checkpoint_manager_init :: proc(cp: ^Checkpoint_Manager, max_checkpoints: int = 32) {
	cp.stack = make([dynamic]Checkpoint)
	cp.max_checkpoints = max_checkpoints
	cp.total_recorded = 0
}

// Starts a new checkpoint group (one per agent turn).
checkpoint_begin :: proc(cp: ^Checkpoint_Manager) {
	if cp.max_checkpoints <= 0 {
		cp.max_checkpoints = 32
	}
	if len(cp.stack) >= cp.max_checkpoints {
		// Drop oldest.
		ordered_remove(&cp.stack, 0)
	}
	append(&cp.stack, Checkpoint{files = make(map[string]File_Snapshot)})
}

// Records the pre-edit content of `path` in the current checkpoint group.
checkpoint_record :: proc(cp: ^Checkpoint_Manager, path, before, after: string) {
	if cp.max_checkpoints == 0 {
		cp.max_checkpoints = 32
	}
	if len(cp.stack) == 0 {
		checkpoint_begin(cp)
	}
	group := &cp.stack[len(cp.stack) - 1]
	if path in group.files {
		return
	}
	group.files[path] = File_Snapshot{existed = len(before) > 0, content = strings.clone(before)}
	cp.total_recorded += 1
}

// Returns the number of undoable checkpoint groups that changed files.
checkpoint_count :: proc(cp: ^Checkpoint_Manager) -> int {
	count := 0
	for g in cp.stack {
		if len(g.files) > 0 {
			count += 1
		}
	}
	return count
}

// Restores the most recent checkpoint group. Returns restored file paths and
// whether anything was undone.
checkpoint_undo :: proc(cp: ^Checkpoint_Manager) -> ([]string, bool) {
	restored := make([dynamic]string)
	for len(cp.stack) > 0 {
		group := pop(&cp.stack)
		if len(group.files) == 0 {
			delete(group.files)
			continue
		}
		for path, snap in group.files {
			if snap.existed {
				_ = os.write_entire_file(path, transmute([]u8)snap.content)
			} else {
				_ = os.remove(path)
			}
			append(&restored, path)
		}
		delete(group.files)
		return restored[:], true
	}
	return restored[:], false
}
