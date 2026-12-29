package ui

// Code viewer/editor dock (locode Code.tsx, adapted to raylib):
// tabs with dirty dots and close guards, line numbers, current-line +
// selection highlighting, simple syntax tinting, Ctrl+S save, Ctrl+F find,
// Ctrl+G go-to-line, markdown/image preview, ask-agent-about-selection.
// Sensitive files (.env, *.key, credentials) and very large files are read-only.

import rl "vendor:raylib"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:unicode/utf8"

import yggdrasil "../yggdrasil"

LARGE_FILE_BYTES :: 250_000
ED_FONT :: 16

ext_of :: proc(p: string) -> string {
	n := norm_slashes(p)
	if idx := strings.last_index_byte(n, '.'); idx >= 0 {
		return strings.to_lower(n[idx + 1:], context.temp_allocator)
	}
	return ""
}

is_sensitive_rel :: proc(rel: string) -> bool {
	base := strings.to_lower(basename_of(rel), context.temp_allocator)
	if base == ".env" || strings.has_prefix(base, ".env.") || strings.has_suffix(base, ".key") ||
	   strings.has_suffix(base, ".pem") || base == "id_rsa" || base == "id_dsa" ||
	   strings.contains(base, "credential") {
		return true
	}
	return false
}

is_image_rel :: proc(rel: string) -> bool {
	switch ext_of(rel) {
	case "png", "jpg", "jpeg", "gif", "webp", "bmp", "ico":
		return true
	}
	return false
}

is_markdown_rel :: proc(rel: string) -> bool {
	switch ext_of(rel) {
	case "md", "mdx", "markdown":
		return true
	}
	return false
}

active_tab :: proc(app: ^App) -> ^Editor_Tab {
	if app.active_tab < 0 || app.active_tab >= len(app.tabs) {
		return nil
	}
	return &app.tabs[app.active_tab]
}

joined_text :: proc(tab: ^Editor_Tab, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for i in 0..<len(tab.lines) {
		if i > 0 {
			strings.write_string(&b, tab.newline)
		}
		strings.write_string(&b, tab.lines[i])
	}
	return strings.to_string(b)
}

tab_content_sync :: proc(tab: ^Editor_Tab) {
	tab.baseline = joined_text(tab)
	tab.dirty = false
}

load_tab_content :: proc(tab: ^Editor_Tab) {
	if tab.is_image {
		if !tab.tex_loaded {
			cs, _ := strings.clone_to_cstring(tab.abs, context.temp_allocator)
			tab.texture = rl.LoadTexture(cs)
			rl.SetTextureFilter(tab.texture, rl.TextureFilter.BILINEAR)
			if tab.texture.id != 0 {
				tab.tex_loaded = true
				tab.tex_w = int(tab.texture.width)
				tab.tex_h = int(tab.texture.height)
			}
		}
		return
	}
	data, err := os.read_entire_file(tab.abs, context.allocator)
	if err != nil {
		clear(&tab.lines)
		append(&tab.lines, strings.clone(fmt.aprintf("Could not read file: %v", err)))
		tab.read_only = true
		return
	}
	tab.size_bytes = len(data)
	text := string(data)
	tab.newline = strings.contains(text, "\r\n") ? "\r\n" : "\n"
	clear(&tab.lines)
	for line in logical_lines(text) {
		append(&tab.lines, strings.clone(line))
	}
	if len(tab.lines) == 0 {
		append(&tab.lines, "")
	}
	tab.baseline = joined_text(tab) // canonical form so dirty checks match snapshots
	tab.dirty = false
	if tab.cursor_line >= len(tab.lines) {
		tab.cursor_line = 0
		tab.cursor_col = 0
	}
	if tab.size_bytes > LARGE_FILE_BYTES {
		tab.read_only = true
	}
}

open_editor :: proc(app: ^App, rel_in: string) {
	rel := norm_slashes(rel_in)
	for ti in 0..<len(app.tabs) {
		if app.tabs[ti].rel == rel {
			app.active_tab = ti
			app.show_right = true
			app.right_mode = .editor
			app.focus = .editor
			return
		}
	}
	abs := abs_of(app, rel)
	if !os.exists(abs) || os.is_dir(abs) {
		toast(app, fmt.aprintf("Cannot open %s", rel))
		return
	}
	tab := Editor_Tab{
		rel         = strings.clone(rel),
		abs         = abs,
		lines       = make([dynamic]string),
		newline     = "\n",
		is_markdown = is_markdown_rel(rel),
		is_image    = is_image_rel(rel),
		read_only   = is_sensitive_rel(rel),
	}
	if !tab.is_image {
		info, ierr := os.stat(abs, context.allocator)
		if ierr == nil {
			tab.size_bytes = int(info.size)
			if info.size > LARGE_FILE_BYTES {
				tab.read_only = true
			}
		}
		load_tab_content(&tab)
	} else {
		load_tab_content(&tab)
	}
	append(&app.tabs, tab)
	app.active_tab = len(app.tabs) - 1
	app.show_right = true
	app.right_mode = .editor
	app.focus = .editor
	app.selected_rel = strings.clone(rel)
}

close_tab :: proc(app: ^App, idx: int, force := false) -> bool {
	if idx < 0 || idx >= len(app.tabs) {
		return false
	}
	tab := &app.tabs[idx]
	if tab.dirty && !force {
		open_prompt(app, fmt.aprintf("Discard unsaved changes in %s? Type discard to confirm.", tab.rel), "", .confirm_close_tab, tab.rel, fmt.aprintf("%d", idx))
		return false
	}
	if tab.tex_loaded {
		rl.UnloadTexture(tab.texture)
	}
	ordered_remove(&app.tabs, idx)
	if len(app.tabs) == 0 {
		app.active_tab = -1
	} else if app.active_tab >= len(app.tabs) {
		app.active_tab = len(app.tabs) - 1
	} else if idx < app.active_tab {
		app.active_tab -= 1
	}
	return true
}

save_tab :: proc(app: ^App, tab: ^Editor_Tab) {
	if tab == nil || tab.read_only || tab.is_image {
		return
	}
	text := joined_text(tab)
	if os.write_entire_file_from_string(tab.abs, text) == nil {
		tab.baseline = text
		tab.dirty = false
		toast(app, fmt.aprintf("Saved %s", tab.rel))
		refresh_git(app)
	} else {
		toast(app, fmt.aprintf("Failed to save %s", tab.rel))
	}
}

// ---------- undo/redo (snapshot-based, time-coalesced) ----------

snapshot_tab :: proc(tab: ^Editor_Tab) {
	tab.folds_dirty = true
	now := now_ms_local()
	if now - tab.last_snap_ms < 600 && len(tab.undo_stack) > 0 {
		return // coalesce typing bursts into one undo step
	}
	tab.last_snap_ms = now
	append(&tab.undo_stack, joined_text(tab))
	total := 0
	for t in tab.undo_stack {
		total += len(t)
	}
	for len(tab.undo_stack) > 1 && (len(tab.undo_stack) > 100 || total > UNDO_BYTE_LIMIT) {
		total -= len(tab.undo_stack[0])
		retire(tab.undo_stack[0])
		ordered_remove(&tab.undo_stack, 0)
	}
	for t in tab.redo_stack {
		retire(t)
	}
	clear(&tab.redo_stack)
}

UNDO_BYTE_LIMIT :: 8 * 1024 * 1024

now_ms_local :: proc() -> u64 {
	return yggdrasil.now_ms()
}

restore_tab_text :: proc(tab: ^Editor_Tab, text: string) {
	clear(&tab.lines)
	for line in logical_lines(text, context.allocator) {
		append(&tab.lines, line)
	}
	if len(tab.lines) == 0 {
		append(&tab.lines, "")
	}
	tab.sel_active = false
	tab.folds_dirty = true
	clear(&tab.fold_collapsed)
	clamp_cursor(tab)
	tab.dirty = joined_text(tab, context.temp_allocator) != tab.baseline
}

undo_tab :: proc(tab: ^Editor_Tab) {
	if len(tab.undo_stack) == 0 {
		return
	}
	append(&tab.redo_stack, joined_text(tab))
	text := pop(&tab.undo_stack)
	restore_tab_text(tab, text)
	retire(text)
}

redo_tab :: proc(tab: ^Editor_Tab) {
	if len(tab.redo_stack) == 0 {
		return
	}
	append(&tab.undo_stack, joined_text(tab))
	text := pop(&tab.redo_stack)
	restore_tab_text(tab, text)
	retire(text)
}

// ---------- text buffer primitives ----------

clamp_cursor :: proc(tab: ^Editor_Tab) {
	if len(tab.lines) == 0 {
		return
	}
	tab.cursor_line = clampi(tab.cursor_line, 0, len(tab.lines) - 1)
	tab.cursor_col = clampi(tab.cursor_col, 0, len(tab.lines[tab.cursor_line]))
	if tab.sel_active {
		tab.sel_line = clampi(tab.sel_line, 0, len(tab.lines) - 1)
		tab.sel_col = clampi(tab.sel_col, 0, len(tab.lines[tab.sel_line]))
	}
	// Never leave the cursor on a folded-away line.
	if tab.folds_computed && is_fold_hidden(tab, tab.cursor_line) {
		tab.cursor_line = fold_containing(tab, tab.cursor_line)
		tab.cursor_col = min(tab.cursor_col, len(tab.lines[tab.cursor_line]))
	}
}

// ---------- folding (indent-based) ----------

fold_indent_of :: proc(line: string) -> int {
	n := 0
	for i in 0..<len(line) {
		if line[i] == ' ' {
			n += 1
		} else if line[i] == '\t' {
			n += 4
		} else {
			break
		}
	}
	return n
}

compute_folds :: proc(tab: ^Editor_Tab) {
	clear(&tab.folds)
	for i in 0..<len(tab.lines) {
		if len(strings.trim_space(tab.lines[i])) == 0 {
			continue
		}
		ind := fold_indent_of(tab.lines[i])
		last := i
		j := i + 1
		for j < len(tab.lines) {
			if len(strings.trim_space(tab.lines[j])) == 0 {
				j += 1
				continue
			}
			if fold_indent_of(tab.lines[j]) > ind {
				last = j
				j += 1
			} else {
				break
			}
		}
		if last - i >= 2 {
			append(&tab.folds, Fold_Range{start = i, end = last})
		}
	}
	tab.folds_computed = true
	tab.folds_dirty = false
	// Prune collapsed state for folds that no longer exist.
	if len(tab.fold_collapsed) > 0 {
		stale := make([dynamic]int, context.temp_allocator)
		for k in tab.fold_collapsed {
			if _, found := fold_at(tab, k); !found {
				append(&stale, k)
			}
		}
		for k in stale {
			delete_key(&tab.fold_collapsed, k)
		}
	}
}

fold_at :: proc(tab: ^Editor_Tab, line: int) -> (Fold_Range, bool) {
	for f in tab.folds {
		if f.start == line {
			return f, true
		}
	}
	return Fold_Range{}, false
}

fold_is_collapsed :: proc(tab: ^Editor_Tab, start: int) -> bool {
	if tab.fold_collapsed == nil {
		return false
	}
	v, ok := tab.fold_collapsed[start]
	return ok && v
}

is_fold_hidden :: proc(tab: ^Editor_Tab, line: int) -> bool {
	if !tab.folds_computed {
		return false
	}
	for f in tab.folds {
		if line > f.start && line <= f.end && fold_is_collapsed(tab, f.start) {
			return true
		}
	}
	return false
}

// Start line of the collapsed fold hiding `line`, or the line itself.
fold_containing :: proc(tab: ^Editor_Tab, line: int) -> int {
	for f in tab.folds {
		if line > f.start && line <= f.end && fold_is_collapsed(tab, f.start) {
			return f.start
		}
	}
	return line
}

visible_line_indices :: proc(tab: ^Editor_Tab) -> [dynamic]int {
	// Mark hidden lines from every collapsed fold first (folds nest, so a
	// single advancing pointer would miss inner collapsed folds).
	hidden := make([]bool, len(tab.lines), context.temp_allocator)
	for f in tab.folds {
		if fold_is_collapsed(tab, f.start) {
			for li in f.start + 1..=min(f.end, len(tab.lines) - 1) {
				hidden[li] = true
			}
		}
	}
	vis := make([dynamic]int, context.temp_allocator)
	for li in 0..<len(tab.lines) {
		if !hidden[li] {
			append(&vis, li)
		}
	}
	return vis
}

visible_index_of :: proc(vis: [dynamic]int, line: int) -> int {
	for v, i in vis {
		if v == line {
			return i
		}
	}
	return -1
}

// Nearest visible line at or below `from` scanning downward (dir=-1) or
// upward (dir=+1); returns -1 when none exists in that direction.
next_visible_from :: proc(tab: ^Editor_Tab, from: int, dir: int) -> int {
	i := from
	for i >= 0 && i < len(tab.lines) {
		if !is_fold_hidden(tab, i) {
			return i
		}
		i += dir
	}
	return -1
}

toggle_fold :: proc(tab: ^Editor_Tab, start: int) {
	if tab.fold_collapsed == nil {
		tab.fold_collapsed = make(map[int]bool)
	}
	tab.fold_collapsed[start] = !fold_is_collapsed(tab, start)
	if fold_is_collapsed(tab, start) && is_fold_hidden(tab, tab.cursor_line) {
		tab.cursor_line = start
		tab.cursor_col = min(tab.cursor_col, len(tab.lines[start]))
	}
}

prev_boundary :: proc(line: string, col: int) -> int {
	if col <= 0 {
		return 0
	}
	i := col - 1
	for i > 0 && (line[i] & 0xC0) == 0x80 {
		i -= 1
	}
	return i
}

next_boundary :: proc(line: string, col: int) -> int {
	if col >= len(line) {
		return len(line)
	}
	_, sz := utf8.decode_rune_in_string(line[col:])
	if sz <= 0 {
		sz = 1
	}
	return col + sz
}

sel_range :: proc(tab: ^Editor_Tab) -> (sl, sc, el, ec: int, active: bool) {
	if !tab.sel_active {
		return tab.cursor_line, tab.cursor_col, tab.cursor_line, tab.cursor_col, false
	}
	if tab.sel_line < tab.cursor_line || (tab.sel_line == tab.cursor_line && tab.sel_col <= tab.cursor_col) {
		return tab.sel_line, tab.sel_col, tab.cursor_line, tab.cursor_col, true
	}
	return tab.cursor_line, tab.cursor_col, tab.sel_line, tab.sel_col, true
}

selection_text :: proc(tab: ^Editor_Tab) -> (string, int, int) {
	sl, sc, el, ec, active := sel_range(tab)
	if !active {
		return "", tab.cursor_line, tab.cursor_line
	}
	b := strings.builder_make()
	for li in sl..=el {
		if li > sl {
			strings.write_string(&b, "\n")
		}
		line := tab.lines[li]
		a := li == sl ? sc : 0
		z := li == el ? ec : len(line)
		strings.write_string(&b, line[a:z])
	}
	return strings.to_string(b), sl, el
}

delete_selection :: proc(tab: ^Editor_Tab) -> bool {
	sl, sc, el, ec, active := sel_range(tab)
	if !active {
		return false
	}
	if sl == el {
		line := tab.lines[sl]
		tab.lines[sl] = strings.concatenate({line[:sc], line[ec:]})
	} else {
		head := tab.lines[sl][:sc]
		tail := tab.lines[el][ec:]
		merged := strings.concatenate({head, tail})
		for _ in sl..<el {
			ordered_remove(&tab.lines, sl + 1)
		}
		tab.lines[sl] = merged
	}
	tab.cursor_line = sl
	tab.cursor_col = sc
	tab.sel_active = false
	clamp_cursor(tab)
	return true
}

insert_into_tab :: proc(tab: ^Editor_Tab, s: string) -> bool {
	if tab.read_only || tab.is_image {
		return false
	}
	snapshot_tab(tab)
	delete_selection(tab)
	parts := logical_lines(s)
	if len(parts) == 0 {
		return true
	}
	line := tab.lines[tab.cursor_line]
	col := tab.cursor_col
	head := line[:col]
	tail := line[col:]
	if len(parts) == 1 {
		tab.lines[tab.cursor_line] = strings.concatenate({head, parts[0], tail})
		tab.cursor_col = col + len(parts[0])
	} else {
		tab.lines[tab.cursor_line] = strings.concatenate({head, parts[0]})
		// Inject middle + final lines after the current line (reversed order
		// of injection keeps indices simple).
		for pi := len(parts) - 1; pi >= 1; pi -= 1 {
			txt := pi == len(parts) - 1 ? strings.concatenate({parts[pi], tail}) : strings.clone(parts[pi])
			inject_at(&tab.lines, tab.cursor_line + 1, txt)
		}
		tab.cursor_line += len(parts) - 1
		tab.cursor_col = len(parts[len(parts) - 1])
	}
	tab.sel_active = false
	tab.dirty = joined_text(tab, context.temp_allocator) != tab.baseline
	clamp_cursor(tab)
	return true
}

set_anchor :: proc(tab: ^Editor_Tab, extend: bool) {
	if extend {
		if !tab.sel_active {
			tab.sel_line = tab.cursor_line
			tab.sel_col = tab.cursor_col
			tab.sel_active = true
		}
	} else {
		tab.sel_active = false
	}
}

// ---------- keyboard ----------

ctrl_down :: proc() -> bool {
	return rl.IsKeyDown(rl.KeyboardKey.LEFT_CONTROL) || rl.IsKeyDown(rl.KeyboardKey.RIGHT_CONTROL)
}
shift_down :: proc() -> bool {
	return rl.IsKeyDown(rl.KeyboardKey.LEFT_SHIFT) || rl.IsKeyDown(rl.KeyboardKey.RIGHT_SHIFT)
}

editor_handle_keys :: proc(app: ^App) {
	tab := active_tab(app)
	if tab == nil || tab.is_image {
		return
	}
	// Ctrl combos first.
	if ctrl_down() {
		if rl.IsKeyPressed(rl.KeyboardKey.Z) && !tab.read_only {
			undo_tab(tab)
			return
		}
		if rl.IsKeyPressed(rl.KeyboardKey.Y) && !tab.read_only {
			redo_tab(tab)
			return
		}
		if rl.IsKeyPressed(rl.KeyboardKey.S) && !tab.read_only {
			save_tab(app, tab)
			return
		}
		if rl.IsKeyPressed(rl.KeyboardKey.F) {
			app.find_open = true
			app.focus = .find_input
			app.find_cursor = len(app.find_text)
			app.find_idx = 0
			return
		}
		if rl.IsKeyPressed(rl.KeyboardKey.G) {
			open_prompt(app, "Go to line", "", .goto_line, tab.rel)
			return
		}
		if rl.IsKeyPressed(rl.KeyboardKey.A) {
			tab.sel_line = 0
			tab.sel_col = 0
			tab.cursor_line = len(tab.lines) - 1
			tab.cursor_col = len(tab.lines[len(tab.lines) - 1])
			tab.sel_active = true
			return
		}
		if rl.IsKeyPressed(rl.KeyboardKey.C) {
			txt, _, _ := selection_text(tab)
			if len(txt) > 0 {
				cs, _ := strings.clone_to_cstring(txt, context.temp_allocator)
				rl.SetClipboardText(cs)
			}
			return
		}
		if rl.IsKeyPressed(rl.KeyboardKey.X) && !tab.read_only {
			txt, _, _ := selection_text(tab)
			if len(txt) > 0 {
				cs, _ := strings.clone_to_cstring(txt, context.temp_allocator)
				rl.SetClipboardText(cs)
				snapshot_tab(tab)
				if delete_selection(tab) {
					tab.dirty = joined_text(tab, context.temp_allocator) != tab.baseline
				}
			}
			return
		}
		if rl.IsKeyPressed(rl.KeyboardKey.V) && !tab.read_only {
			clip := rl.GetClipboardText()
			if clip != nil {
				insert_into_tab(tab, string(clip))
			}
			return
		}
		return // other Ctrl combos ignored in editor
	}

	extend := shift_down()

	if key_hit(rl.KeyboardKey.BACKSPACE) && !tab.read_only {
		snapshot_tab(tab)
		if !delete_selection(tab) && tab.cursor_col > 0 {
			line := tab.lines[tab.cursor_line]
			nc := prev_boundary(line, tab.cursor_col)
			tab.lines[tab.cursor_line] = strings.concatenate({line[:nc], line[tab.cursor_col:]})
			tab.cursor_col = nc
		} else if !tab.sel_active && tab.cursor_col == 0 && tab.cursor_line > 0 {
			prev_len := len(tab.lines[tab.cursor_line - 1])
			tab.lines[tab.cursor_line - 1] = strings.concatenate({tab.lines[tab.cursor_line - 1], tab.lines[tab.cursor_line]})
			ordered_remove(&tab.lines, tab.cursor_line)
			tab.cursor_line -= 1
			tab.cursor_col = prev_len
		}
		tab.dirty = joined_text(tab, context.temp_allocator) != tab.baseline
		clamp_cursor(tab)
		return
	}
	if key_hit(rl.KeyboardKey.DELETE) && !tab.read_only {
		snapshot_tab(tab)
		if !delete_selection(tab) {
			line := tab.lines[tab.cursor_line]
			if tab.cursor_col < len(line) {
				nc := next_boundary(line, tab.cursor_col)
				tab.lines[tab.cursor_line] = strings.concatenate({line[:tab.cursor_col], line[nc:]})
			} else if tab.cursor_line + 1 < len(tab.lines) {
				tab.lines[tab.cursor_line] = strings.concatenate({line, tab.lines[tab.cursor_line + 1]})
				ordered_remove(&tab.lines, tab.cursor_line + 1)
			}
		}
		tab.dirty = joined_text(tab, context.temp_allocator) != tab.baseline
		clamp_cursor(tab)
		return
	}
	if key_hit(rl.KeyboardKey.ENTER) && !tab.read_only {
		snapshot_tab(tab)
		if delete_selection(tab) {
			// fall through to split at collapsed cursor
		}
		line := tab.lines[tab.cursor_line]
		ind_len := 0
		for ind_len < len(line) && (line[ind_len] == ' ' || line[ind_len] == '\t') {
			ind_len += 1
		}
		indent := line[:ind_len]
		head := line[:tab.cursor_col]
		tail := strings.concatenate({indent, line[tab.cursor_col:]})
		tab.lines[tab.cursor_line] = head
		inject_at(&tab.lines, tab.cursor_line + 1, tail)
		tab.cursor_line += 1
		tab.cursor_col = len(indent)
		tab.dirty = joined_text(tab, context.temp_allocator) != tab.baseline
		return
	}
	if key_hit(rl.KeyboardKey.TAB) && !tab.read_only {
		sl, _, el, _, active := sel_range(tab)
		if active && sl != el {
			snapshot_tab(tab)
			for li in sl..=el {
				tab.lines[li] = strings.concatenate({"    ", tab.lines[li]})
			}
			tab.sel_active = false
		} else {
			insert_into_tab(tab, "    ")
		}
		tab.dirty = joined_text(tab, context.temp_allocator) != tab.baseline
		return
	}
	// Navigation.
	moved := true
	switch {
	case key_hit(rl.KeyboardKey.LEFT):
		set_anchor(tab, extend)
		line := tab.lines[tab.cursor_line]
		if tab.cursor_col > 0 {
			tab.cursor_col = prev_boundary(line, tab.cursor_col)
		} else if tab.cursor_line > 0 && !extend {
			if nl := next_visible_from(tab, tab.cursor_line - 1, -1); nl >= 0 {
				tab.cursor_line = nl
			}
			tab.cursor_col = len(tab.lines[tab.cursor_line])
		}
	case key_hit(rl.KeyboardKey.RIGHT):
		set_anchor(tab, extend)
		line := tab.lines[tab.cursor_line]
		if tab.cursor_col < len(line) {
			tab.cursor_col = next_boundary(line, tab.cursor_col)
		} else if tab.cursor_line + 1 < len(tab.lines) && !extend {
			if nl := next_visible_from(tab, tab.cursor_line + 1, 1); nl >= 0 {
				tab.cursor_line = nl
			}
			tab.cursor_col = 0
		}
	case key_hit(rl.KeyboardKey.UP):
		set_anchor(tab, extend)
		if tab.cursor_line > 0 {
			if nl := next_visible_from(tab, tab.cursor_line - 1, -1); nl >= 0 {
				tab.cursor_line = nl
			}
			tab.cursor_col = min(tab.cursor_col, len(tab.lines[tab.cursor_line]))
			for tab.cursor_col > 0 && (tab.lines[tab.cursor_line][tab.cursor_col] & 0xC0) == 0x80 {
				tab.cursor_col -= 1
			}
		}
	case key_hit(rl.KeyboardKey.DOWN):
		set_anchor(tab, extend)
		if tab.cursor_line + 1 < len(tab.lines) {
			if nl := next_visible_from(tab, tab.cursor_line + 1, 1); nl >= 0 {
				tab.cursor_line = nl
			}
			tab.cursor_col = min(tab.cursor_col, len(tab.lines[tab.cursor_line]))
		}
	case rl.IsKeyPressed(rl.KeyboardKey.HOME):
		set_anchor(tab, extend)
		tab.cursor_col = 0
	case rl.IsKeyPressed(rl.KeyboardKey.END):
		set_anchor(tab, extend)
		tab.cursor_col = len(tab.lines[tab.cursor_line])
	case key_hit(rl.KeyboardKey.PAGE_UP):
		set_anchor(tab, extend)
		tab.cursor_line = max(0, tab.cursor_line - 20)
		tab.cursor_col = min(tab.cursor_col, len(tab.lines[tab.cursor_line]))
	case key_hit(rl.KeyboardKey.PAGE_DOWN):
		set_anchor(tab, extend)
		tab.cursor_line = min(len(tab.lines) - 1, tab.cursor_line + 20)
		tab.cursor_col = min(tab.cursor_col, len(tab.lines[tab.cursor_line]))
	case:
		moved = false
	}
	if moved {
		clamp_cursor(tab)
		return
	}
	// Mouse-wheel and plain character insertion.
	for {
		c := rl.GetCharPressed()
		if c == 0 {
			break
		}
		if c == '\n' || c == '\r' || c == '\t' {
			continue
		}
		if !tab.read_only {
			b := strings.builder_make(context.temp_allocator)
			strings.write_rune(&b, c)
			insert_into_tab(tab, strings.to_string(b))
		}
	}
}

// first_line is an offset into the *visible* line list (fold-aware).
ensure_visible :: proc(tab: ^Editor_Tab, body_h: int, vis: [dynamic]int) {
	lh := int(line_h(ED_FONT))
	visible := max(1, body_h / lh)
	vi := visible_index_of(vis, tab.cursor_line)
	if vi >= 0 {
		if vi < tab.first_line {
			tab.first_line = vi
		}
		if vi >= tab.first_line + visible {
			tab.first_line = vi - visible + 1
		}
	}
	if tab.first_line < 0 {
		tab.first_line = 0
	}
	max_first := max(0, len(vis) - visible)
	if tab.first_line > max_first {
		tab.first_line = max_first
	}
}

// ---------- find ----------

find_matches :: proc(tab: ^Editor_Tab, query: string) -> [dynamic][2]int {
	out := make([dynamic][2]int, context.temp_allocator)
	if len(query) == 0 {
		return out
	}
	q := strings.to_lower(query, context.temp_allocator)
	for li in 0..<len(tab.lines) {
		line := strings.to_lower(tab.lines[li], context.temp_allocator)
		start := 0
		for {
			idx := strings.index(line[start:], q)
			if idx < 0 {
				break
			}
			pos := start + idx
			append(&out, [2]int{li, pos})
			start = pos + max(1, len(q))
		}
	}
	return out
}

find_step :: proc(app: ^App, dir: int) {
	tab := active_tab(app)
	if tab == nil {
		return
	}
	matches := find_matches(tab, app.find_text)
	if len(matches) == 0 {
		app.find_idx = 0
		return
	}
	sel_l, sel_c, _, _, active := sel_range(tab)
	target := -1
	if dir > 0 {
		for i in 0..<len(matches) {
			m := matches[i]
			if active {
				if m[0] > sel_l || (m[0] == sel_l && m[1] >= sel_c) {
					if !(m[0] == sel_l && m[1] == sel_c && (sel_l == tab.cursor_line)) {
						target = i
						break
					}
					// skip the match already selected head-at-end handled below
					if m[0] == sel_l && m[1] + len(app.find_text) == tab.cursor_col {
						continue
					}
					target = i
					break
				}
			} else if m[0] > tab.cursor_line || (m[0] == tab.cursor_line && m[1] >= tab.cursor_col) {
				target = i
				break
			}
		}
		if target < 0 {
			target = 0
		}
	} else {
		for i := len(matches) - 1; i >= 0; i -= 1 {
			m := matches[i]
			if m[0] < sel_l || (m[0] == sel_l && m[1] < sel_c) || (!active && (m[0] < tab.cursor_line || (m[0] == tab.cursor_line && m[1] < tab.cursor_col))) {
				target = i
				break
			}
		}
		if target < 0 {
			target = len(matches) - 1
		}
	}
	m := matches[target]
	tab.sel_line = m[0]
	tab.sel_col = m[1]
	tab.cursor_line = m[0]
	tab.cursor_col = m[1] + len(app.find_text)
	tab.sel_active = true
	app.find_idx = target + 1
}

// ---------- drawing ----------

KEYWORDS := []string{
	"proc", "struct", "enum", "union", "import", "package", "return", "if", "else", "for", "switch", "case",
	"when", "defer", "break", "continue", "in", "not_in", "distinct", "type", "constant", "inline", "no_inline",
	"fn", "let", "mut", "const", "var", "func", "class", "interface", "impl", "trait", "pub", "use", "new", "delete",
	"clone", "make", "append", "len", "nil", "true", "false", "this", "self", "static", "async", "await", "yield",
	"from", "as", "do", "while", "loop", "match", "try", "catch", "throw", "throws", "extends", "super", "void",
	"int", "string", "bool", "float", "char", "byte", "u8", "u16", "u32", "u64", "i8", "i16", "i32", "i64", "f32", "f64",
	"print", "println", "echo", "def",
}

is_keyword :: proc(s: string) -> bool {
	for kw in KEYWORDS {
		if kw == s {
			return true
		}
	}
	return false
}

draw_syntax_line :: proc(line: string, x, y: int, scroll_x: f32, ext: string, tab: ^Editor_Tab) {
	th := g_theme
	xf := f32(x) - scroll_x
	i := 0
	hash_comment := ext == "sh" || ext == "py" || ext == "rb" || ext == "pl" || ext == "yaml" || ext == "yml" || ext == "toml"
	for i < len(line) {
		c := line[i]
		// comment to end of line
		if (c == '/' && i + 1 < len(line) && line[i + 1] == '/') || (hash_comment && c == '#') {
			draw_text(line[i:], int(xf), y, ED_FONT, th.syn_comment, mono = true)
			return
		}
		// string literal
		if c == '"' || c == '\'' || c == '`' {
			j := i + 1
			for j < len(line) {
				if line[j] == '\\' && c != '`' {
					j += 2
					continue
				}
				if line[j] == c {
					j += 1
					break
				}
				j += 1
			}
			if j > len(line) { j = len(line) }
			seg := line[i:j]
			draw_text(seg, int(xf), y, ED_FONT, th.syn_str, mono = true)
			xf += text_w(seg, ED_FONT, mono = true)
			i = j
			continue
		}
		// number
		if c >= '0' && c <= '9' {
			j := i
			for j < len(line) && ((line[j] >= '0' && line[j] <= '9') || line[j] == '.' || line[j] == 'x' || line[j] == 'X' || line[j] == '_' || (line[j] >= 'a' && line[j] <= 'f')) {
				j += 1
			}
			seg := line[i:j]
			draw_text(seg, int(xf), y, ED_FONT, th.syn_num, mono = true)
			xf += text_w(seg, ED_FONT, mono = true)
			i = j
			continue
		}
		// identifier / keyword
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c == '$' {
			j := i
			for j < len(line) && ((line[j] >= 'a' && line[j] <= 'z') || (line[j] >= 'A' && line[j] <= 'Z') || (line[j] >= '0' && line[j] <= '9') || line[j] == '_') {
				j += 1
			}
			seg := line[i:j]
			col := th.fg
			if is_keyword(seg) {
				col = th.syn_kw
			} else if seg[0] >= 'A' && seg[0] <= 'Z' {
				col = th.syn_type
			} else {
				k := j
				for k < len(line) && line[k] == ' ' { k += 1 }
				if k < len(line) && line[k] == '(' {
					col = th.syn_fn
				}
			}
			draw_text(seg, int(xf), y, ED_FONT, col, mono = true)
			xf += text_w(seg, ED_FONT, mono = true)
			i = j
			continue
		}
		// single char (space/punct)
		_, sz := utf8.decode_rune_in_string(line[i:])
		if sz <= 0 { sz = 1 }
		seg := line[i:i + sz]
		col := c == ' ' ? th.fg : th.fg_dim
		draw_text(seg, int(xf), y, ED_FONT, col, mono = true)
		xf += text_w(seg, ED_FONT, mono = true)
		i += sz
	}
	_ = tab
}

draw_editor :: proc(app: ^App, x, y, w, h: int) {
	th := g_theme
	mx, my := mouse_xy()
	tab := active_tab(app)
	// tab bar
	tab_y := y
	tab_h := 34
	fill_rect(f32(x), f32(tab_y), f32(w), f32(tab_h), th.side)
	hline(f32(x), f32(tab_y + tab_h), f32(w), th.border)
	// toolbar geometry is computed first so tabs never slide underneath it.
	tb_h := 26
	toolbar_y := tab_y + (tab_h - tb_h) / 2 + 1
	tool_w := 62
	ask_w := 94
	sel_w := 0
	if tab != nil {
		_, _, _, _, sel_active := sel_range(tab)
		if sel_active { sel_w = ask_w + 6 }
	}
	reserve := 8 + 3 * (tool_w + 6) + sel_w + 4
	tab_limit := x + w - reserve
	tx := x + 8
	for ti in 0..<len(app.tabs) {
		tabp := &app.tabs[ti]
		tw := int(text_w(tabp.rel, 13)) + 44
		if tw > 200 { tw = 200 }
		if tx + 48 > tab_limit { break }
		if tx + tw > tab_limit { tw = tab_limit - tx }
		active := ti == app.active_tab
		hover := in_rect(mx, my, f32(tx), f32(tab_y + 4), f32(tw), f32(tab_h - 8))
		if active {
			fill_round(f32(tx), f32(tab_y + 4), f32(tw), f32(tab_h - 8), 8, th.panel)
			stroke_round(f32(tx), f32(tab_y + 4), f32(tw), f32(tab_h - 8), 8, 1, th.border)
		} else if hover {
			fill_round(f32(tx), f32(tab_y + 4), f32(tw), f32(tab_h - 8), 8, th.hover)
		}
		cx := tx + 11
		if tabp.dirty {
			draw_icon(.dot, f32(cx + 3), f32(tab_y) + f32(tab_h - 4) / 2, 7, th.orange)
			cx += 11
		}
		close_cx := tx + tw - 15
		close_x0 := close_cx - 10
		close_y0 := tab_y + 7
		close_h0 := tab_h - 14
		close_hov := in_rect(mx, my, f32(close_x0), f32(close_y0), 20, f32(close_h0))
		max_lbl := f32(close_x0 - cx - 2)
		if max_lbl < 10 { max_lbl = 10 }
		label := fit_text(tabp.rel, max_lbl, 13)
		draw_text(label, cx, tab_y + int((f32(tab_h - 4) - text_h(label, 13)) / 2), 13, active || hover ? th.fg : th.fg_dim)
		if active || hover || close_hov {
			if close_hov {
				fill_round(f32(close_x0), f32(close_y0), 20, f32(close_h0), 6, th.hover)
			}
			draw_icon(.x, f32(close_cx), f32(close_y0) + f32(close_h0) / 2, 10, close_hov ? th.fg : th.muted)
		}
		if close_hov { pointer_cursor() }
		// close button
		if clicked() && in_rect(mx, my, f32(close_x0), f32(close_y0), 20, f32(close_h0)) {
			if ti == app.active_tab {
				close_tab(app, ti)
			} else {
				prev := app.active_tab
				close_tab(app, ti)
				if prev > ti {
					app.active_tab = prev - 1
				}
			}
			return
		}
		if hover && clicked() {
			app.active_tab = ti
			app.focus = .editor
			return
		}
		tx += tw + 4
	}
	// toolbar (right-aligned in tab bar)
	if tab != nil {
		tool_x := x + w - 8 - tool_w
		_, _, _, _, sel_active := sel_range(tab)
		if sel_active {
			if ed_button("Ask agent", tool_x - ask_w - 6, toolbar_y, ask_w, tb_h, true, primary = true) {
				ask_about_selection(app, tab)
			}
		}
		if ed_button("Go to", tool_x, toolbar_y, tool_w, tb_h, !tab.is_image) {
			open_prompt(app, "Go to line", "", .goto_line, tab.rel)
		}
		tool_x -= tool_w + 6
		if ed_button("Find", tool_x, toolbar_y, tool_w, tb_h, !tab.is_image) {
			app.find_open = true
			app.focus = .find_input
			app.find_cursor = len(app.find_text)
		}
		tool_x -= tool_w + 6
		if ed_button("Save", tool_x, toolbar_y, tool_w, tb_h, tab.dirty && !tab.read_only, primary = tab.dirty) {
			save_tab(app, tab)
		}
	}

	body_y := tab_y + tab_h + 1
	body_h := h - (body_y - y)
	find_h := 0
	if app.find_open && tab != nil {
		find_h = 40
		body_h -= find_h
	}
	if tab == nil {
		fcx := f32(x) + f32(w) / 2
		fill_round(fcx - 24, f32(body_y) + 30, 48, 48, 12, th.panel2)
		draw_icon(.code, fcx, f32(body_y) + 54, 22, th.muted)
		draw_text_c("No file open", fcx, f32(body_y) + 100, 15, th.fg_dim)
		draw_text_c("Pick a file in the Files panel, or press Ctrl+Shift+P.", fcx, f32(body_y) + 122, 13, th.muted)
		return
	}

	// Large / sensitive notice (locode Code.tsx).
	if tab.read_only && !tab.is_image {
		ny := body_y + 8
		notice := tab.size_bytes > LARGE_FILE_BYTES ? fmt.tprintf("Large file (%d bytes) — editing paused for performance.", tab.size_bytes) : "Sensitive file — read-only."
		notice = fit_text(notice, f32(w - 68), 13)
		fill_round(f32(x + 10), f32(ny), f32(w - 20), 28, 8, with_alpha(th.warn, 26))
		stroke_round(f32(x + 10), f32(ny), f32(w - 20), 28, 8, 1, with_alpha(th.warn, 90))
		draw_icon(.warning, f32(x + 26), f32(ny) + 14, 12, th.warn)
		draw_text(notice, x + 40, ny + int((f32(28) - text_h(notice, 13)) / 2), 13, th.fg)
		body_y += 36
		body_h -= 36
	}

	if tab.is_image {
		draw_image_preview(app, tab, x, body_y, w, body_h)
	} else if tab.is_markdown && tab.preview_md {
		draw_markdown_preview(app, tab, x, body_y, w, body_h)
	} else {
		draw_code_view(app, tab, x, body_y, w, body_h)
	}

	if app.find_open {
		fy := y + h - find_h
		fill_rect(f32(x), f32(fy), f32(w), f32(find_h), th.side)
		hline(f32(x), f32(fy), f32(w), th.border)
		draw_text("Find", x + 14, fy + int((f32(find_h) - text_h("Find", 12)) / 2), 12, th.muted)
		fx := x + 50
		fw := clampi(w - 50 - 8 - 3 * 52 - 2 * 6 - 62 - 8, 80, 240)
		iy := fy + 6
		ih := 28
		focused := app.focus == .find_input
		fill_round(f32(fx), f32(iy), f32(fw), f32(ih), 8, th.input_bg)
		stroke_round(f32(fx), f32(iy), f32(fw), f32(ih), 8, focused ? 1.5 : 1, focused ? th.accent : th.border)
		draw_icon(.search, f32(fx + 15), f32(iy) + f32(ih) / 2, 11, focused ? th.fg_dim : th.muted)
		vis := fit_text(app.find_text, f32(fw - 36), 13)
		htx := fx + 27
		hty := iy + int((f32(ih) - text_h("Ag", 13)) / 2)
		field_highlight(app, .find_input, htx, hty, vis, 13)
		draw_text(vis, htx, hty, 13, th.fg)
		if focused && int(rl.GetTime() * 2) % 2 == 0 {
			cx := htx + int(text_w(vis, 13)) + 1
			rl.DrawLineEx(rl.Vector2{f32(cx), f32(iy + 6)}, rl.Vector2{f32(cx), f32(iy + ih - 6)}, 1.5, th.accent2)
		}
		if clicked() && in_rect(mx, my, f32(fx), f32(iy), f32(fw), f32(ih)) {
			app.focus = .find_input
			app.find_cursor = len(app.find_text)
		}
		matches := find_matches(tab, app.find_text)
		info := ""
		if len(app.find_text) > 0 {
			info = len(matches) == 1 ? "1 match" : fmt.tprintf("%d matches", len(matches))
		}
		if len(matches) > 0 && app.find_idx > 0 {
			info = fmt.tprintf("%d/%d", app.find_idx, len(matches))
		}
		bx_close := x + w - 8 - 52
		bx_next := bx_close - 58
		bx_prev := bx_next - 58
		info_max := f32(bx_prev - (fx + fw) - 18)
		if info_max > 24 {
			draw_text(fit_text(info, info_max, 12), fx + fw + 8, fy + int((f32(find_h) - text_h(info, 12)) / 2), 12, th.muted)
		}
		if ed_button("Prev", bx_prev, iy, 52, ih, len(matches) > 0) {
			find_step(app, -1)
		}
		if ed_button("Next", bx_next, iy, 52, ih, len(matches) > 0) {
			find_step(app, 1)
		}
		if ed_button("Close", bx_close, iy, 52, ih, true) {
			app.find_open = false
			app.focus = .editor
		}
	}
}

draw_image_preview :: proc(app: ^App, tab: ^Editor_Tab, x, y, w, h: int) {
	th := g_theme
	rl.BeginScissorMode(ci(x), ci(y), ci(w), ci(h - 22))
	if tab.tex_loaded && tab.tex_w > 0 {
		scale := min(f32(w - 32) / f32(tab.tex_w), f32(h - 54) / f32(tab.tex_h))
		if scale > 1 { scale = 1 }
		dw := int(f32(tab.tex_w) * scale)
		dh := int(f32(tab.tex_h) * scale)
		dx := x + (w - dw) / 2
		dy := y + (h - 22 - dh) / 2
		rl.DrawTexturePro(tab.texture, rl.Rectangle{0, 0, f32(tab.tex_w), f32(tab.tex_h)},
			rl.Rectangle{f32(dx), f32(dy), f32(dw), f32(dh)}, rl.Vector2{0, 0}, 0, rl.WHITE)
	} else {
		draw_text("Image preview unavailable.", x + 16, y + 16, 14, th.muted)
	}
	rl.EndScissorMode()
	draw_text(fmt.tprintf("%s · %d×%d · %s", tab.rel, tab.tex_w, tab.tex_h, format_bytes(tab.size_bytes)), x + 8, y + h - 18, 13, th.muted)
}

format_bytes :: proc(n: int) -> string {
	if n < 1024 {
		return fmt.tprintf("%d B", n)
	}
	if n < 1024 * 1024 {
		return fmt.tprintf("%.1f KB", f32(n) / 1024)
	}
	return fmt.tprintf("%.2f MB", f32(n) / 1024 / 1024)
}

@(private)
draw_md_code_block :: proc(code_buf: []string, lang: string, x, top, w: int) -> int {
	th := g_theme
	blk_lh := 20
	head := len(lang) > 0 ? 26 : 10
	blk_h := head + len(code_buf) * blk_lh + 8
	fill_round(f32(x), f32(top), f32(w), f32(blk_h), 10, th.code_bg)
	stroke_round(f32(x), f32(top), f32(w), f32(blk_h), 10, 1, th.border)
	if len(lang) > 0 {
		draw_text(lang, x + 13, top + 7, 11, th.muted, mono = true)
	}
	oy := top + head
	for cl in code_buf {
		draw_text(cl, x + 13, oy, 14, th.syn_str, mono = true)
		oy += blk_lh
	}
	return blk_h
}

draw_markdown_preview :: proc(app: ^App, tab: ^Editor_Tab, x, y, w, h: int) {
	th := g_theme
	mx, my := mouse_xy()
	wheel := rl.GetMouseWheelMove()
	if in_rect(mx, my, f32(x), f32(y), f32(w), f32(h)) && wheel != 0 {
		tab.scroll_x -= wheel * 48
		if tab.scroll_x < 0 { tab.scroll_x = 0 }
	}
	pad := 18
	rl.BeginScissorMode(ci(x), ci(y), ci(w), ci(h))
	cy := y + 14 - int(tab.scroll_x)
	in_fence := false
	code_buf := make([dynamic]string, context.temp_allocator)
	fence_lang := ""
	for line in tab.lines {
		if strings.has_prefix(line, "```") {
			if !in_fence {
				fence_lang = strings.trim_space(line[3:])
				clear(&code_buf)
				in_fence = true
			} else {
				// flush the whole fenced block as one rounded code card
				in_fence = false
				if len(code_buf) > 0 {
					top := cy - 4
					bh := draw_md_code_block(code_buf[:], fence_lang, x + pad - 8, top, w - (pad - 8) * 2)
					cy = top + bh + 16
				}
			}
			continue
		}
		if cy > y + h + 60 {
			break
		}
		if in_fence {
			append(&code_buf, line)
			continue
		}
		if strings.has_prefix(line, "# ") {
			draw_text(strip_md_inline(line[2:]), x + pad, cy, 22, th.fg)
			cy += 34
			continue
		}
		if strings.has_prefix(line, "## ") {
			draw_text(strip_md_inline(line[3:]), x + pad, cy + 6, 18, th.accent2)
			cy += 32
			continue
		}
		if strings.has_prefix(line, "### ") {
			draw_text(strip_md_inline(line[4:]), x + pad, cy + 4, 16, th.fg)
			cy += 27
			continue
		}
		prefix := ""
		body := line
		if strings.has_prefix(line, "- ") || strings.has_prefix(line, "* ") {
			prefix = "•  "
			body = line[2:]
		}
		rows := wrap_line(strip_md_inline(body), f32(w - pad * 2), 15, false, prefix)
		for r in rows {
			draw_text(r, x + pad, cy, 15, th.fg_dim)
			cy += 22
		}
		if len(line) == 0 {
			cy += 8
		}
	}
	// unclosed fence at EOF: still render what we collected
	if in_fence && len(code_buf) > 0 {
		draw_md_code_block(code_buf[:], fence_lang, x + pad - 8, cy - 4, w - (pad - 8) * 2)
	}
	rl.EndScissorMode()
}

// Strips **bold**, `code`, and [label](url) -> label markers (v1 markdown-lite).
strip_md_inline :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	i := 0
	for i < len(s) {
		c := s[i]
		if c == '*' && i + 1 < len(s) && s[i + 1] == '*' {
			i += 2
			continue
		}
		if c == '`' {
			i += 1
			continue
		}
		if c == '[' {
			if close := strings.index_byte(s[i:], ']'); close > 0 {
				rest := s[i + close + 1:]
				if strings.has_prefix(rest, "(") {
					if pend := strings.index_byte(rest, ')'); pend >= 0 {
						strings.write_string(&b, s[i + 1:i + close])
						i += close + 1 + pend + 1
						continue
					}
				}
			}
		}
		strings.write_byte(&b, c)
		i += 1
	}
	return strings.to_string(b)
}

draw_code_view :: proc(app: ^App, tab: ^Editor_Tab, x, y, w, h: int) {
	th := g_theme
	lh := int(line_h(ED_FONT))
	digits := len(fmt.tprintf("%d", len(tab.lines)))
	gutter_w := (digits + 2) * 10 + 8
	mx, my := mouse_xy()
	if tab.folds_dirty || (!tab.folds_computed && len(tab.lines) > 0) {
		compute_folds(tab)
	}
	vis := visible_line_indices(tab)

	wheel := rl.GetMouseWheelMove()
	if in_rect(mx, my, f32(x), f32(y), f32(w), f32(h)) && wheel != 0 {
		tab.first_line -= int(wheel * 3)
		if tab.first_line < 0 { tab.first_line = 0 }
	}
	ensure_visible(tab, h, vis)
	char_w := text_w("M", ED_FONT, mono = true)
	if char_w <= 0 { char_w = 8 }
	text_x := x + gutter_w + 8

	// current-line highlight + gutter background
	fill_rect(f32(x), f32(y), f32(gutter_w), f32(h), th.side)
	vline(f32(x + gutter_w), f32(y), f32(h), th.border)

	rl.BeginScissorMode(ci(x), ci(y), ci(w), ci(h))
	cursor_vi := visible_index_of(vis, tab.cursor_line)
	cy_cursor := y + (cursor_vi - tab.first_line) * lh
	if cursor_vi >= tab.first_line {
		fill_rect(f32(x + gutter_w + 1), f32(cy_cursor), f32(w - gutter_w - 1), f32(lh), mix_color(th.panel, th.fg, 0.035))
	}
	sl, sc, el, ec, sel_active := sel_range(tab)
	matches := app.find_open ? find_matches(tab, app.find_text) : make([dynamic][2]int, context.temp_allocator)
	for vi in tab.first_line..<len(vis) {
		li := vis[vi]
		ly := y + (vi - tab.first_line) * lh
		if ly > y + h {
			break
		}
		line := tab.lines[li]
		// selection segment
		if sel_active && li >= sl && li <= el {
			a := li == sl ? sc : 0
			z := li == el ? ec : len(line)
			if z > a {
				sx := text_x - int(tab.scroll_x) + int(text_w(line[:a], ED_FONT, mono = true))
				sw := int(text_w(line[a:z], ED_FONT, mono = true))
				fill_round(f32(sx), f32(ly + 1), f32(max(1, sw)), f32(lh - 2), 3, th.sel_bg)
			}
		}
		// find match highlights
		for m in matches {
			if m[0] == li {
				sx := text_x - int(tab.scroll_x) + int(text_w(line[:m[1]], ED_FONT, mono = true))
				sw := int(text_w(line[m[1]:min(len(line), m[1] + len(app.find_text))], ED_FONT, mono = true))
				fill_round(f32(sx), f32(ly + 1), f32(max(1, sw)), f32(lh - 2), 3, with_alpha(th.warn, 70))
				fill_rect(f32(sx), f32(ly + lh - 3), f32(max(1, sw)), 2, th.warn)
			}
		}
		draw_syntax_line(line, text_x, ly + 1, tab.scroll_x, ext_of(tab.rel), tab)
		// line number
		num_col := li == tab.cursor_line ? th.fg : th.muted
		draw_text(fmt.tprintf("%d", li + 1), x + gutter_w - 8 - int(text_w(fmt.tprintf("%d", li + 1), ED_FONT, mono = true)), ly + 1, ED_FONT, num_col, mono = true)
		// fold marker + collapsed-range suffix
		if fr, is_fold := fold_at(tab, li); is_fold {
			collapsed := fold_is_collapsed(tab, li)
			marker := collapsed ? "▸" : "▾"
			mhot := in_rect(mx, my, f32(x + 2), f32(ly), f32(14), f32(lh))
			draw_text(marker, x + 3, ly + 2, 11, mhot ? th.accent2 : th.muted, mono = true)
			if collapsed {
				suffix := fmt.tprintf(" … %d lines", fr.end - fr.start)
				sx_end := text_x - int(tab.scroll_x) + int(text_w(line, ED_FONT, mono = true)) + 8
				if sx_end < x + w - 90 {
					draw_text(suffix, sx_end, ly + 1, ED_FONT, th.muted, mono = true)
				}
			}
		}
	}
	// caret
	if app.focus == .editor && int(rl.GetTime() * 2) % 2 == 0 {
		cx := text_x - int(tab.scroll_x) + int(text_w(tab.lines[tab.cursor_line][:tab.cursor_col], ED_FONT, mono = true))
		if cx >= x + gutter_w && cx < x + w {
			rl.DrawLineEx(rl.Vector2{f32(cx), f32(cy_cursor + 2)}, rl.Vector2{f32(cx), f32(cy_cursor + lh - 2)}, 1.6, th.accent2)
		}
	}
	rl.EndScissorMode()

	// Horizontal scroll follows caret.
	caret_x := int(text_w(tab.lines[tab.cursor_line][:tab.cursor_col], ED_FONT, mono = true))
	if f32(caret_x) - tab.scroll_x > f32(w - gutter_w - 24) {
		tab.scroll_x = f32(caret_x) - f32(w-gutter_w-24)
	}
	if f32(caret_x) < tab.scroll_x {
		tab.scroll_x = f32(caret_x)
	}
	if tab.scroll_x < 0 { tab.scroll_x = 0 }

	// Mouse selection / placement.
	hover_body := in_rect(mx, my, f32(x + gutter_w), f32(y), f32(w - gutter_w), f32(h))
	// Fold gutter clicks toggle folds (marker column at the gutter's left).
	if clicked() && in_rect(mx, my, f32(x + 2), f32(y), f32(16), f32(h)) {
		vi := clampi(tab.first_line + int((my - f32(y)) / f32(lh)), 0, max(0, len(vis) - 1))
		if len(vis) > 0 {
			li := vis[vi]
			if _, is_fold := fold_at(tab, li); is_fold {
				toggle_fold(tab, li)
				vis = visible_line_indices(tab)
				ensure_visible(tab, h, vis)
			}
		}
	}
	if hover_body && clicked() {
		app.focus = .editor
		vi := clampi(tab.first_line + int((my - f32(y)) / f32(lh)), 0, max(0, len(vis) - 1))
		li := len(vis) > 0 ? vis[vi] : 0
		col := pos_to_col(tab.lines[li], (mx - f32(text_x) + tab.scroll_x) / char_w)
		tab.cursor_line = li
		tab.cursor_col = col
		tab.sel_line = li
		tab.sel_col = col
		tab.sel_active = false
		tab.dragging = true
	}
	if tab.dragging {
		if rl.IsMouseButtonDown(rl.MouseButton.LEFT) && hover_body {
			vi := clampi(tab.first_line + int((my - f32(y)) / f32(lh)), 0, max(0, len(vis) - 1))
			li := len(vis) > 0 ? vis[vi] : 0
			col := pos_to_col(tab.lines[li], (mx - f32(text_x) + tab.scroll_x) / char_w)
			tab.cursor_line = li
			tab.cursor_col = col
			tab.sel_active = !(li == tab.sel_line && col == tab.sel_col)
		}
		if rl.IsMouseButtonReleased(rl.MouseButton.LEFT) {
			tab.dragging = false
		}
	}
}

pos_to_col :: proc(line: string, chars: f32) -> int {
	if chars <= 0 {
		return 0
	}
	target := int(chars + 0.5)
	col := 0
	count := 0
	for col < len(line) {
		if count >= target {
			break
		}
		col = next_boundary(line, col)
		count += 1
	}
	return col
}

ask_about_selection :: proc(app: ^App, tab: ^Editor_Tab) {
	text, sl, el := selection_text(tab)
	if len(text) == 0 {
		return
	}
	range := sl == el ? fmt.aprintf("L%d", sl + 1) : fmt.aprintf("L%d-L%d", sl + 1, el + 1)
	snippet := fmt.aprintf("About @\"%s\" (%s):\n```\n%s\n```\n", tab.rel, range, text)
	composer_insert(app, snippet)
	app.focus = .composer
	toast(app, "Selection attached to composer — press Enter to send.")
}

editor_status :: proc(app: ^App) -> string {
	tab := active_tab(app)
	if tab == nil {
		return ""
	}
	if tab.read_only {
		return fmt.tprintf("Ln %d, Col %d · read-only", tab.cursor_line + 1, tab.cursor_col + 1)
	}
	return fmt.tprintf("Ln %d, Col %d%s", tab.cursor_line + 1, tab.cursor_col + 1, tab.dirty ? " · unsaved" : "")
}

tab_basename :: proc(tab: ^Editor_Tab) -> string {
	return basename_of(tab.rel)
}
