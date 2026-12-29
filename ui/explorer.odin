package ui

// Workspace explorer: recursive tree with expansion state, .gitignore-aware
// filtering, flat search, and a right-click context menu.

import rl "vendor:raylib"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

Vis_Row :: struct {
	name:   string,
	rel:    string,
	is_dir: bool,
	depth:  int,
}

abs_of :: proc(app: ^App, rel: string) -> string {
	if len(rel) == 0 {
		return app.workspace
	}
	p, _ := filepath.join([]string{app.workspace, rel})
	return p
}

rel_of_abs :: proc(app: ^App, abs: string) -> string {
	rel, rerr := filepath.rel(app.workspace, abs)
	if rerr != nil {
		return abs
	}
	return rel
}

norm_slashes :: proc(s: string) -> string {
	r, _ := strings.replace_all(s, "\\", "/", context.temp_allocator)
	return r
}

basename_of :: proc(p: string) -> string {
	_, name := filepath.split(norm_slashes(p))
	// filepath.split on windows path with forward slashes returns whole; fall back manually.
	n := norm_slashes(p)
	if idx := strings.last_index_byte(n, '/'); idx >= 0 {
		return n[idx + 1:]
	}
	return name
}

// Wildcard match supporting '*' and '?'.
glob_match :: proc(pattern, text: string) -> bool {
	pi, ti := 0, 0
	star_p, star_t := -1, -1
	for ti < len(text) {
		if pi < len(pattern) && (pattern[pi] == '?' || pattern[pi] == text[ti]) {
			pi += 1
			ti += 1
		} else if pi < len(pattern) && pattern[pi] == '*' {
			star_p = pi
			star_t = ti
			pi += 1
		} else if star_p >= 0 {
			pi = star_p + 1
			star_t += 1
			ti = star_t
		} else {
			return false
		}
	}
	for pi < len(pattern) && pattern[pi] == '*' {
		pi += 1
	}
	return pi == len(pattern)
}

load_ignore_patterns :: proc(app: ^App) {
	clear(&app.ignore_pats)
	append(&app.ignore_pats, strings.clone(".git"))
	append(&app.ignore_pats, strings.clone("node_modules"))
	append(&app.ignore_pats, strings.clone("target"))
	append(&app.ignore_pats, strings.clone("__pycache__"))
	gi := abs_of(app, ".gitignore")
	data, err := os.read_entire_file(gi, context.temp_allocator)
	if err != nil {
		return
	}
	for line in strings.split_lines(string(data), context.temp_allocator) {
		l := strings.trim_space(line)
		if len(l) == 0 || strings.has_prefix(l, "#") || strings.has_prefix(l, "!") {
			continue
		}
		append(&app.ignore_pats, strings.clone(strings.trim_right(l, "/")))
	}
}

is_ignored :: proc(app: ^App, rel: string) -> bool {
	n := norm_slashes(rel)
	parts := strings.split(n, "/", context.temp_allocator)
	for pat in app.ignore_pats {
		p := norm_slashes(pat)
		p = strings.trim_prefix(p, "/")
		if strings.contains(p, "/") {
			if glob_match(p, n) || glob_match(p, strings.concatenate({n, "/x"}, context.temp_allocator)) && strings.has_prefix(n, strings.trim_suffix(p, "/*")) {
				return true
			}
			// directory prefix pattern like "build/**" or "dist/"
			base := strings.trim_suffix(p, "/**")
			base = strings.trim_suffix(base, "/*")
			if n == base || strings.has_prefix(n, strings.concatenate({base, "/"}, context.temp_allocator)) {
				if !strings.contains(base, "*") {
					return true
				}
			}
			continue
		}
		for part in parts {
			if glob_match(p, part) {
				return true
			}
		}
		if glob_match(p, basename_of(n)) {
			return true
		}
	}
	return false
}

sorted_entries :: proc(dir_abs: string) -> []os.File_Info {
	entries, err := os.read_all_directory_by_path(dir_abs, context.temp_allocator)
	if err != nil {
		return nil
	}
	out := make([]os.File_Info, len(entries), context.temp_allocator)
	for e, i in entries {
		out[i] = e
	}
	// insertion sort: directories first, then case-insensitive name
	for i in 1..<len(out) {
		for j := i; j > 0; j -= 1 {
			a, b := out[j - 1], out[j]
			a_dir := a.type == .Directory
			b_dir := b.type == .Directory
			swap := false
			if b_dir && !a_dir {
				swap = true
			} else if a_dir == b_dir {
				if strings.to_lower(b.name, context.temp_allocator) < strings.to_lower(a.name, context.temp_allocator) {
					swap = true
				}
			}
			if !swap {
				break
			}
			out[j - 1], out[j] = b, a
		}
	}
	return out
}

collect_flat :: proc(app: ^App, rel_dir: string, depth: int) {
	if depth > 14 || len(app.flat_files) >= 6000 {
		return
	}
	for e in sorted_entries(abs_of(app, rel_dir)) {
		rel := len(rel_dir) == 0 ? e.name : strings.concatenate({rel_dir, "\\", e.name}, context.temp_allocator)
		// Normalize separators to '/' for display/mentions consistency.
		rel = norm_slashes(rel)
		if is_ignored(app, rel) {
			continue
		}
		append(&app.flat_files, strings.clone(rel))
		if e.type == .Directory {
			collect_flat(app, rel, depth + 1)
		}
	}
}

build_tree_rows :: proc(app: ^App, rel_dir: string, depth: int) {
	if depth > 14 {
		return
	}
	for e in sorted_entries(abs_of(app, rel_dir)) {
		rel := len(rel_dir) == 0 ? e.name : strings.concatenate({rel_dir, "\\", e.name}, context.temp_allocator)
		rel = norm_slashes(rel)
		if is_ignored(app, rel) {
			continue
		}
		is_dir := e.type == .Directory
		append(&app.tree_rows, Tree_Row{name = strings.clone(e.name), rel = strings.clone(rel), is_dir = is_dir, depth = depth})
		if is_dir && app.expanded[rel] {
			build_tree_rows(app, rel, depth + 1)
		}
	}
}

// Map keys are not copied by Odin, so clone on first insert.
set_expanded :: proc(app: ^App, rel: string, open: bool) {
	if rel in app.expanded {
		app.expanded[rel] = open
	} else {
		app.expanded[strings.clone(rel)] = open
	}
}

clear_tree_rows :: proc(app: ^App) {
	for r in app.tree_rows {
		retire(r.name)
		retire(r.rel)
	}
	clear(&app.tree_rows)
}

clear_flat_files :: proc(app: ^App) {
	for f in app.flat_files {
		retire(f)
	}
	clear(&app.flat_files)
}

refresh_explorer :: proc(app: ^App) {
	if len(app.ignore_pats) == 0 {
		load_ignore_patterns(app)
	}
	clear_tree_rows(app)
	clear_flat_files(app)
	build_tree_rows(app, "", 0)
	collect_flat(app, "", 0)
}

draw_explorer :: proc(app: ^App, x, y, w, h: int) {
	th := g_theme
	mx, my := mouse_xy()
	// header: rounded filter input with search glyph + icon refresh button
	fx, fy, fh := x + 10, y + 8, 30
	fw := w - 20 - 36
	focused := app.focus == .explorer_filter
	fill_round(f32(fx), f32(fy), f32(fw), f32(fh), 8, th.input_bg)
	stroke_round(f32(fx), f32(fy), f32(fw), f32(fh), 8, focused ? 1.5 : 1, focused ? th.accent : th.border)
	draw_icon(.search, f32(fx + 16), f32(fy) + f32(fh) / 2, 12, focused ? th.fg_dim : th.muted)
	tx0 := fx + 29
	ty0 := fy + int((f32(fh) - text_h("Ag", 13)) / 2)
	if len(app.filter_text) == 0 && !focused {
		draw_text("Filter files…", tx0, ty0, 13, th.muted)
	} else {
		field_highlight(app, .explorer_filter, tx0, ty0, app.filter_text, 13)
		draw_text(app.filter_text, tx0, ty0, 13, th.fg)
		if focused && int(rl.GetTime() * 2) % 2 == 0 {
			cx := tx0 + int(text_w(app.filter_text, 13)) + 1
			rl.DrawLineEx(rl.Vector2{f32(cx), f32(fy + 7)}, rl.Vector2{f32(cx), f32(fy + fh - 7)}, 1.5, th.accent2)
		}
	}
	if clicked() && in_rect(mx, my, f32(fx), f32(fy), f32(fw), f32(fh)) {
		app.focus = .explorer_filter
	}
	// refresh button
	rbx := x + w - 42
	if icon_button(.refresh, rbx, fy, 30, fh, false, "Refresh files and git status", icon_size = 14) {
		load_ignore_patterns(app)
		refresh_explorer(app)
		refresh_git(app)
		app.revision += 1
	}

	body_y := fy + fh + 8
	body_h := h - (body_y - y) - 6
	if body_h < 40 {
		return
	}
	row_h := 26
	filtering := len(strings.trim_space(app.filter_text)) > 0

	// Build the visible row list.
	rows := make([dynamic]Vis_Row, context.temp_allocator)
	if filtering {
		for f in app.flat_files {
			if lower_contains(f, app.filter_text) {
				append(&rows, Vis_Row{name = basename_of(f), rel = f, is_dir = false, depth = 0})
			}
		}
	} else {
		for r in app.tree_rows {
			append(&rows, Vis_Row{name = r.name, rel = r.rel, is_dir = r.is_dir, depth = r.depth})
		}
	}

	wheel := rl.GetMouseWheelMove()
	if in_rect(mx, my, f32(x), f32(body_y), f32(w), f32(body_h)) && wheel != 0 {
		app.explorer_scroll -= wheel * 40
	}
	total_h := f32(len(rows) * row_h)
	max_scroll := total_h - f32(body_h)
	if max_scroll < 0 { max_scroll = 0 }
	app.explorer_scroll = clampf(app.explorer_scroll, 0, max_scroll)

	rl.BeginScissorMode(ci(x), ci(body_y), ci(w), ci(body_h))
	for row, i in rows {
		ry := int(f32(body_y) - app.explorer_scroll) + i * row_h
		if ry + row_h < body_y || ry > body_y + body_h {
			continue
		}
		hovered := in_rect(mx, my, f32(x), f32(ry), f32(w), f32(row_h))
		selected := row.rel == app.selected_rel
		if selected {
			fill_round(f32(x + 8), f32(ry), f32(w - 16), f32(row_h - 4), 7, th.accent_soft)
		} else if hovered {
			fill_round(f32(x + 8), f32(ry), f32(w - 16), f32(row_h - 4), 7, th.hover)
		}
		if hovered { pointer_cursor() }
		row_cy := f32(ry) + f32(row_h - 4) / 2
		base := x + 12 + row.depth * 14
		if row.is_dir && !filtering {
			open := app.expanded[row.rel]
			draw_icon(open ? .chevron_down : .chevron_right, f32(base + 6), row_cy, 10, selected ? th.accent2 : th.muted)
			draw_icon(open ? .folder_open : .folder, f32(base + 22), row_cy, 13, selected ? th.accent2 : th.fg_dim)
		} else {
			draw_icon(.file, f32(base + 22), row_cy, 13, selected ? th.accent2 : th.muted)
		}
		name_x := base + 34
		name_col := row.is_dir ? th.fg : th.fg_dim
		if selected {
			name_col = th.fg
		} else if hovered {
			name_col = row.is_dir ? th.fg : th.fg
		}
		label := row.name
		if filtering {
			label = row.rel
		}
		label = fit_text(label, f32(w - (name_x - x) - 10), 14)
		draw_text(label, name_x, ry + int((f32(row_h - 4) - text_h(label, 14)) / 2), 14, name_col)

		if hovered && clicked() {
			app.selected_rel = strings.clone(row.rel)
			if row.is_dir && !filtering {
				if app.expanded[row.rel] {
					delete_key(&app.expanded, row.rel)
				} else {
					set_expanded(app, row.rel, true)
				}
				clear_tree_rows(app)
				build_tree_rows(app, "", 0)
			} else if row.is_dir {
				set_expanded(app, row.rel, true)
				app.filter_text = ""
				app.explorer_scroll = 0
				clear_tree_rows(app)
				build_tree_rows(app, "", 0)
			} else {
				open_editor(app, row.rel)
			}
		}
		if hovered && rl.IsMouseButtonPressed(rl.MouseButton.RIGHT) {
			app.menu_open = true
			app.menu_x = int(mx)
			app.menu_y = int(my)
			app.menu_rel = strings.clone(row.rel)
			app.menu_is_dir = row.is_dir
			app.selected_rel = strings.clone(row.rel)
		}
	}
	rl.EndScissorMode()

	// slim floating scrollbar
	if total_h > f32(body_h) {
		sb_x := f32(x + w - 9)
		thumb_h := max(24, f32(body_h) * f32(body_h) / total_h)
		thumb_y := f32(body_y) + (app.explorer_scroll / total_h) * f32(body_h)
		fill_round(sb_x, thumb_y, 4, thumb_h, 2, th.scrollbar)
	}
	if len(rows) == 0 {
		draw_text_c(filtering ? "No matches." : "Empty folder.", f32(x) + f32(w) / 2, f32(body_y) + 30, 14, th.muted)
	}
}

explorer_menu_action :: proc(app: ^App, act: Menu_Action) {
	rel := app.menu_rel
	switch act {
	case .open:
		if !app.menu_is_dir {
			open_editor(app, rel)
		} else {
			set_expanded(app, rel, true)
			clear_tree_rows(app)
			build_tree_rows(app, "", 0)
		}
	case .attach:
		composer_insert(app, strings.concatenate({"@\"", rel, "\" "}))
		app.focus = .composer
	case .rename:
		open_prompt(app, "Rename to", basename_of(rel), .rename_file, rel)
	case .delete:
		open_prompt(app, fmt.aprintf("Type delete to remove %s", rel), "", .confirm_delete_file, rel)
	case .reveal:
		abs := abs_of(app, rel)
		cmd := make([dynamic]string)
		append(&cmd, "explorer.exe", fmt.aprintf("/select,%s", abs))
		desc := os.Process_Desc{command = cmd[:]}
		_, _, _, _ = os.process_exec(desc, context.temp_allocator)
	case .new_file_here:
		dir := app.menu_is_dir ? rel : parent_rel(rel)
		open_prompt(app, strings.concatenate({"New file path (relative to ", len(dir) > 0 ? dir : app.workspace, ")"}), "", .new_file, dir)
	case .new_folder_here:
		dir := app.menu_is_dir ? rel : parent_rel(rel)
		open_prompt(app, strings.concatenate({"New folder path (relative to ", len(dir) > 0 ? dir : app.workspace, ")"}), "", .new_folder, dir)
	case .terminal_here:
		dir := app.menu_is_dir ? rel : parent_rel(rel)
		app.term_cwd = abs_of(app, dir)
		app.show_term = true
		app.focus = .terminal
		toast(app, fmt.aprintf("Terminal cwd: %s", app.term_cwd))
	case .none:
	}
}

parent_rel :: proc(rel: string) -> string {
	n := norm_slashes(rel)
	if idx := strings.last_index_byte(n, '/'); idx >= 0 {
		return n[:idx]
	}
	return ""
}

do_delete_rel :: proc(app: ^App, rel: string) {
	abs := abs_of(app, rel)
	if os.is_dir(abs) {
		_ = os.remove_all(abs)
	} else {
		_ = os.remove(abs)
	}
	// Close any open tab for it.
	for i := len(app.tabs) - 1; i >= 0; i -= 1 {
		if app.tabs[i].rel == rel {
			close_tab(app, i, force = true)
		}
	}
	refresh_explorer(app)
	refresh_git(app)
	app.revision += 1
	toast(app, fmt.aprintf("Deleted %s", rel))
}

do_create :: proc(app: ^App, dir_rel, name_in: string, is_dir: bool) {
	name := strings.trim_space(name_in)
	if len(name) == 0 {
		return
	}
	rel := len(dir_rel) == 0 ? norm_slashes(name) : strings.concatenate({norm_slashes(dir_rel), "/", norm_slashes(name)})
	abs := abs_of(app, rel)
	if is_dir {
		_ = os.make_directory_all(abs)
		set_expanded(app, parent_rel(rel), len(parent_rel(rel)) > 0)
		if len(dir_rel) > 0 {
			set_expanded(app, dir_rel, true)
		}
	} else {
		parent := filepath.dir(abs)
		_ = os.make_directory_all(parent)
		_ = os.write_entire_file_from_string(abs, "")
	}
	refresh_explorer(app)
	app.revision += 1
	if !is_dir {
		open_editor(app, rel)
	}
	toast(app, fmt.aprintf("Created %s", rel))
}
