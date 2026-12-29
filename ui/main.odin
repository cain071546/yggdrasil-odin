package ui

// Yggdrasil desktop UI (raylib): locode-style three-pane workspace with an
// opencode-style composer, in a Nord palette (dark grey / frost blue).
//
// Layout: header | Files|Sessions|Changes sidebar | chat + composer | code
// or diff dock | status bar. The agent loop runs on a worker thread; the UI
// thread drains an inbox of cloned events every frame.

import rl "vendor:raylib"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

import yggdrasil "../yggdrasil"

HEADER_H :: 52
STATUS_H :: 28

main :: proc() {
	mtrack: yggdrasil.Mem_Track
	tracking_on := yggdrasil.memtrack_init(&mtrack)
	defer yggdrasil.memtrack_report(&mtrack, "ui") // no-op when disabled; must be proc-level (defer is block-scoped)
	// Top-level assignment (not in a block) so it sticks for the whole proc.
	context.allocator = tracking_on ? yggdrasil.memtrack_allocator(&mtrack) : context.allocator
	args := parse_ui_args(os.args[1:])
	if args.help {
		print_ui_usage()
		return
	}
	if args.version {
		fmt.println(yggdrasil.YGGDRASIL_VERSION)
		return
	}

	app := new(App)
	g_app = app
	setup_app(app, args)

	rl.SetConfigFlags(rl.ConfigFlags{rl.ConfigFlag.WINDOW_RESIZABLE, rl.ConfigFlag.MSAA_4X_HINT})
	rl.SetWindowMinSize(900, 560)
	rl.InitWindow(1280, 800, "yggdrasil")
	rl.SetTargetFPS(60)
	rl.SetExitKey(cast(rl.KeyboardKey)0)
	init_theme(true)
	load_fonts()

	load_ignore_patterns(app)
	refresh_explorer(app)
	load_sessions(app)
	// Persisted Settings models folder applies unless --models-dir was given.
	if len(args.models_dir) == 0 && len(app.models_dir_pref) > 0 {
		app.models_dir = app.models_dir_pref
	}
	had_sessions := len(app.sessions) > 0
	if cur_session(app) == nil {
		new_session(app, silent = true)
	}
	refresh_git(app)
	start_worker(app)
	// Backend/MCP startup runs on a background thread so the window opens
	// instantly; results arrive via inbox (.startup) and are applied there.
	start_startup_thread(app, args)

	if !had_sessions {
		append_notice(app, fmt.aprintf("Yggdrasil UI ready — %s · %s · workspace %s\nType a prompt below, @ to mention a file, / for commands, or press Ctrl+Shift+P.", app.provider_name, app.model, app.workspace))
	}
	if len(strings.trim_space(args.prompt)) > 0 {
		if app.startup_ready {
			submit_prompt_text(app, args.prompt)
		} else {
			append(&app.queued, Queued_Prompt{id = app.next_queue_id, text = strings.clone(args.prompt)})
			app.next_queue_id += 1
		}
	}

	target_fps: i32 = 60 // last value passed to SetTargetFPS (it logs every call)
	for !rl.WindowShouldClose() && !app.quit {
		// NOTE: do not call rl.PollInputEvents() here. EndDrawing polls events
		// automatically for the next frame; polling again at the top resets
		// the edge-triggered pressed-key/mouse/char state before we read it,
		// which makes clicks and typing appear dead.
		drain_inbox(app)
		handle_dropped_files(app)
		screen_w := int(rl.GetScreenWidth())
		screen_h := int(rl.GetScreenHeight())
		layout := compute_layout(app, screen_w, screen_h)
		handle_global_keys(app, layout)
		handle_focus_keys(app, layout)
		update_splitters(app, layout)
		if app.persist_dirty && yggdrasil.now_ms() - app.last_persist_ms > 800 {
			save_sessions(app)
		}

		rl.BeginDrawing()
		rl.ClearBackground(g_theme.bg)
		draw_all(app, layout)
		rl.EndDrawing()
		end_frame()

		// Idle in the background at a low frame rate to save CPU. Only call
		// on change: raylib logs "TIMER: Target time per frame" every call.
		want_fps: i32 = rl.IsWindowFocused() || is_busy(app) ? 60 : 15
		if want_fps != target_fps {
			target_fps = want_fps
			rl.SetTargetFPS(want_fps)
		}
	}

	save_sessions(app)
	stop_worker(app)
	yggdrasil.llama_runtime_stop(app.llama_rt)
	yggdrasil.mcp_manager_stop(app.mcp)
	rl.CloseWindow()
}

handle_dropped_files :: proc(app: ^App) {
	if !rl.IsFileDropped() {
		return
	}
	dropped := rl.LoadDroppedFiles()
	for i in 0..<int(dropped.count) {
		p := string(dropped.paths[i])
		rel := rel_of_abs(app, p)
		ins := rel
		if strings.has_prefix(rel, "..") || filepath.is_abs(rel) {
			ins = p
		}
		composer_insert(app, strings.concatenate({"@\"", norm_slashes(ins), "\" "}))
	}
	rl.UnloadDroppedFiles(dropped)
	app.focus = .composer
	toast(app, "Attached dropped file(s) to composer.")
}

Layout :: struct {
	w, h:       int,
	left_x:     int,
	left_w:     int,
	centre_x:   int,
	centre_w:   int,
	right_x:    int,
	right_w:    int,
	header_h:   int,
	status_y:   int,
	body_y:     int,
	body_h:     int,
	composer_h: int,
	approval_h: int,
	queue_h:    int,
	term_h:     int,
	chat_y:     int,
	chat_h:     int,
}

compute_layout :: proc(app: ^App, sw, sh: int) -> Layout {
	_, pending := pending_approval(app)
	lw := app.show_left ? clampi(app.left_w, 180, 420) : 0
	rw := app.show_right ? clampi(app.right_w, 300, max(320, sw * 55 / 100)) : 0
	cx := lw
	cw := sw - lw - rw
	if cw < 280 {
		cw = 280
	}
	comp_h := composer_height(app, min(cw - 20, 940))
	approval_h := pending ? APPROVAL_H + 6 : 0
	queue_h := len(app.queued) > 0 ? 36 : 0
	term_h := app.show_term ? 222 : 0
	body_y := HEADER_H
	body_h := sh - HEADER_H - STATUS_H
	chat_h := body_h - comp_h - approval_h - queue_h - term_h - 18
	if chat_h < 80 {
		chat_h = 80
	}
	return Layout{
		w = sw, h = sh,
		left_x = 0, left_w = lw,
		centre_x = cx, centre_w = cw,
		right_x = cx + cw, right_w = rw,
		header_h = HEADER_H,
		status_y = sh - STATUS_H,
		body_y = body_y, body_h = body_h,
		composer_h = comp_h, approval_h = approval_h, queue_h = queue_h, term_h = term_h,
		chat_y = body_y + 6, chat_h = chat_h,
	}
}

draw_all :: proc(app: ^App, L: Layout) {
	g_tip_text = ""
	g_modal_open = app.palette_open || app.prompt_open || app.settings_open || app.models_open
	rl.SetMouseCursor(rl.MouseCursor.DEFAULT)
	// Left sidebar
	if app.show_left && L.left_w > 0 {
		rl.DrawRectangle(ci(L.left_x), ci(L.body_y), ci(L.left_w), ci(L.body_h), g_theme.side)
		vline(f32(L.left_x + L.left_w - 1), f32(L.body_y), f32(L.body_h), g_theme.border)
		draw_left_panel(app, L.left_x, L.body_y, L.left_w, L.body_h)
	}
	// Centre column
	cx := L.centre_x
	draw_chat(app, cx, L.chat_y, L.centre_w, L.chat_h)
	cy := L.chat_y + L.chat_h + 6
	if L.term_h > 0 {
		term_w := min(L.centre_w - 20, 940)
		term_x := cx + (L.centre_w - term_w) / 2
		draw_terminal(app, term_x, cy, term_w, L.term_h - 6)
		cy += L.term_h
	}
	// Composer column capped + centred like the chat column.
	comp_w := min(L.centre_w - 20, 940)
	comp_x := cx + (L.centre_w - comp_w) / 2
	if L.approval_h > 0 {
		draw_approval_bar(app, comp_x, cy, comp_w)
		cy += L.approval_h
	}
	if L.queue_h > 0 {
		draw_queue_bar(app, comp_x, cy, comp_w)
		cy += L.queue_h
	}
	composer_y := L.status_y - L.composer_h - 8
	draw_composer(app, comp_x, composer_y, comp_w, L.composer_h)
	if app.mention_kind != 0 && app.focus == .composer {
		draw_mention_popover(app, comp_x, composer_y, comp_w)
	}
	if qp, qpend := pending_question(app); qpend {
		draw_question_bar(app, comp_x, composer_y - 104, comp_w, 98, qp)
	}
	// Right dock
	if app.show_right && L.right_w > 0 {
		rl.DrawRectangle(ci(L.right_x), ci(L.body_y), ci(L.right_w), ci(L.body_h), g_theme.panel)
		vline(f32(L.right_x), f32(L.body_y), f32(L.body_h), g_theme.border)
		if app.right_mode == .diff {
			draw_diff(app, L.right_x, L.body_y, L.right_w, L.body_h)
		} else {
			draw_editor(app, L.right_x, L.body_y, L.right_w, L.body_h)
		}
	}
	draw_header(app, L)
	draw_status_bar(app, L)
	draw_splitters(app, L)
	if app.palette_open {
		draw_palette(app, L)
	}
	if app.prompt_open {
		draw_prompt_modal(app, L)
	}
	if app.menu_open {
		draw_context_menu(app, L)
	}
	if app.settings_open {
		draw_settings(app, L)
	}
	if app.models_open {
		draw_models_modal(app, L)
	}
	draw_tooltip_floating(L)
}

// ---------- header / status ----------

draw_header :: proc(app: ^App, L: Layout) {
	th := g_theme
	hh := f32(HEADER_H)
	fill_rect(0, 0, f32(L.w), hh, th.side)
	hline(0, hh - 1, f32(L.w), th.border)
	cy := hh / 2

	// ---- left: sidebar toggle · brand tile · workspace chip ----
	if icon_button(.menu, 10, 10, 32, 32, false, "Toggle sidebar  (Ctrl+B)") {
		app.show_left = !app.show_left
	}
	tile := f32(26)
	tx := f32(50)
	ty := cy - tile / 2
	fill_round(tx, ty, tile, tile, 8, th.accent)
	draw_text_c("Y", tx + tile / 2, ty + tile / 2, 15, th.on_accent)
	brand_x := tx + tile + 9
	_, brand_h := text_measure("Yggdrasil", 16)
	draw_text("Yggdrasil", int(brand_x), int(cy - brand_h / 2), 16, th.fg)
	ws_name := basename_of(app.workspace)
	wsw := f32(int(text_w(ws_name, 13)) + 36)
	wsx := brand_x + text_w("Yggdrasil", 16) + 14
	if wsx + wsw < f32(L.w) - 520 {
		fill_round(wsx, cy - 13, wsw, 26, 8, th.hover)
		draw_icon(.folder, wsx + 15, cy, 13, th.muted)
		draw_text(ws_name, int(wsx + 26), int(cy - text_h(ws_name, 13) * 0.5), 13, th.fg_dim)
		if hover_rect(wsx, cy - 13, wsw, 26) {
			set_tooltip(app.workspace)
		}
		left_end := wsx + wsw
		_ = left_end
	}
	left_end := wsx + wsw

	// ---- right cluster, laid out from the right edge leftwards ----
	rx := L.w - 10
	rx -= 32
	if icon_button(app.theme_dark ? .sun : .moon, rx, 10, 32, 32, false, app.theme_dark ? "Switch to snow light theme" : "Switch to Nord dark theme") {
		app.theme_dark = !app.theme_dark
		init_theme(app.theme_dark)
		app.persist_dirty = true
	}
	rx -= 4
	rx -= 50
	if ghost_button(fmt.tprintf("%d%%", int(app.ui_scale * 100)), rx, 12, 50, 28) {
		cycle_ui_scale(app, 1)
	}
	if hover_rect(f32(rx), 12, 50, 28) {
		set_tooltip("UI scale  (Ctrl+= / Ctrl+- / Ctrl+0)")
	}
	rx -= 4
	rx -= 32
	if icon_button(.sliders, rx, 10, 32, 32, app.settings_open, "Settings") {
		open_settings(app)
	}
	rx -= 4
	// command palette: compact search pill with keycap hint
	sp_w := 136
	sp_h := 30
	spx := rx - sp_w
	spy := (HEADER_H - sp_h) / 2
	sp_hover := hover_rect(f32(spx), f32(spy), f32(sp_w), f32(sp_h))
	fill_round(f32(spx), f32(spy), f32(sp_w), f32(sp_h), 9, sp_hover ? th.panel2 : th.input_bg)
	stroke_round(f32(spx), f32(spy), f32(sp_w), f32(sp_h), 9, 1, sp_hover ? th.accent : th.border)
	draw_icon(.search, f32(spx + 16), cy, 13, sp_hover ? th.fg : th.muted)
	draw_text_c("Search", f32(spx + 27) + text_w("Search", 13) / 2, cy, 13, sp_hover ? th.fg_dim : th.muted)
	kw := keycap("Ctrl K", -1, 0, 18, 10)
	keycap("Ctrl K", spx + sp_w - 7 - kw, spy + 6, 18, 10)
	if sp_hover {
		pointer_cursor()
		set_tooltip("Command palette  (Ctrl+Shift+P)")
		if clicked() {
			open_palette(app)
		}
	}
	rx = spx - 4
	rx -= 32
	if icon_button(.cube, rx, 10, 32, 32, app.models_open, "Models — HuggingFace + local") {
		app.models_open = !app.models_open
		if app.models_open {
			open_models(app)
		} else {
			app.focus = .composer
		}
	}
	rx -= 4
	rx -= 32
	if icon_button(.terminal, rx, 10, 32, 32, app.show_term, "Terminal  (Ctrl+`)") {
		app.show_term = !app.show_term
		if app.show_term {
			app.focus = .terminal
		}
	}
	rx -= 4
	rx -= 32
	if icon_button(.code, rx, 10, 32, 32, app.show_right, "Code dock") {
		app.show_right = !app.show_right
		if app.show_right {
			app.right_mode = .editor
		}
	}
	rx -= 10
	vline(f32(rx), cy - 12, 24, th.border_strong)
	rx -= 10
	// primary action: New chat
	nc_w := 102
	nx := rx - nc_w
	ny := 10
	nh := 32
	nc_hover := hover_rect(f32(nx), f32(ny), f32(nc_w), f32(nh))
	fill_round(f32(nx), f32(ny), f32(nc_w), f32(nh), 9, nc_hover ? th.accent_hover : th.accent)
	draw_icon(.plus, f32(nx + 17), f32(ny) + f32(nh) / 2, 13, th.on_accent)
	draw_text_c("New chat", f32(nx + 28) + text_w("New chat", 13) / 2, f32(ny) + f32(nh) / 2, 13, th.on_accent)
	if nc_hover {
		pointer_cursor()
		if clicked() {
			new_session(app)
			app.focus = .composer
		}
	}

	// ---- centre: session title between the two clusters ----
	if s := cur_session(app); s != nil {
		gap_l := left_end + 18
		gap_r := f32(nx) - 14
		if gap_r - gap_l > 80 {
			title := fit_text(s.title, gap_r - gap_l, 14)
			tw := text_w(title, 14)
			draw_text(title, int((gap_l + gap_r) / 2 - tw / 2), int(cy - text_h(title, 14) * 0.5), 14, th.fg_dim)
		}
	}
}

draw_status_bar :: proc(app: ^App, L: Layout) {
	th := g_theme
	sy := f32(L.status_y)
	fill_rect(0, sy, f32(L.w), f32(STATUS_H), th.side)
	hline(0, sy, f32(L.w), th.border)
	cy := sy + f32(STATUS_H) / 2

	// left: branch + workspace
	x := f32(12)
	if len(app.git_branch) > 0 {
		bw := text_w(app.git_branch, 12)
		draw_icon(.branch, x + 6, cy, 12, th.accent2)
		draw_text(app.git_branch, int(x + 16), int(cy - text_h(app.git_branch, 12) * 0.5), 12, th.fg_dim)
		x += 16 + bw + 10
		draw_icon(.dot, x, cy, 7, th.muted)
		x += 12
	}
	ws_budget := f32(L.w) / 3 - x
	if ws_budget > 30 {
		ws := fit_text(app.workspace, ws_budget, 12)
		draw_text(ws, int(x), int(cy - text_h(ws, 12) * 0.5), 12, th.muted)
	}

	// centre: live status > editor position > transient notice
	mid := ""
	is_err_notice := false
	if len(app.status_text) > 0 {
		mid = app.status_text
	} else if app.focus == .editor {
		mid = editor_status(app)
	} else if len(app.notice) > 0 && yggdrasil.now_ms() - app.notice_ms < 6000 {
		mid = app.notice
		is_err_notice = strings.has_prefix(mid, "x ")
	}
	if len(mid) > 0 {
		mid = fit_text(mid, f32(L.centre_w - 40), 12)
		mw := text_w(mid, 12)
		mx := f32(L.centre_x) + (f32(L.centre_w) - mw) / 2
		if is_err_notice {
			draw_icon(.warning, mx - 11, cy, 11, th.err)
		}
		draw_text(mid, int(mx), int(cy - text_h(mid, 12) * 0.5), 12, is_err_notice ? th.err : th.muted)
	}

	// right: provider · model · tokens · turns, with the context meter just left of it
	rx := f32(L.w) - 12
	right := fmt.tprintf("%s · %s · %d tokens · %d turns", app.provider_name, app.model, app.loop.total_tokens, app.turns)
	right = fit_text(right, max(f32(120), f32(L.w) / 2 - 40), 12)
	rw := text_w(right, 12)
	draw_text(right, int(rx - rw), int(cy - text_h(right, 12) * 0.5), 12, th.muted)
	if app.ctx_window > 0 {
		pct := clampf(f32(app.loop.total_tokens) / f32(app.ctx_window), 0, 1)
		pct_label := fmt.tprintf("%d%%", int(pct * 100))
		bar_w := f32(84)
		bar_h := f32(5)
		bar_x := rx - rw - 12 - text_w(pct_label, 12) - 8 - bar_w
		if bar_x > f32(L.centre_x) + f32(L.centre_w) / 2 {
			by0 := cy - bar_h / 2
			fill_round(bar_x, by0, bar_w, bar_h, bar_h / 2, th.panel2)
			fill_col := pct > 0.9 ? th.err : (pct > 0.7 ? th.warn : th.accent2)
			if pct > 0.01 {
				fill_round(bar_x, by0, bar_w * pct, bar_h, bar_h / 2, fill_col)
			}
			draw_text(pct_label, int(bar_x + bar_w + 8), int(cy - text_h(pct_label, 12) * 0.5), 12, th.muted)
		}
	}
}

draw_splitters :: proc(app: ^App, L: Layout) {
	th := g_theme
	mx, my := mouse_xy()
	if app.show_left && L.left_w > 0 {
		hover := in_rect(mx, my, f32(L.left_w - 3), f32(L.body_y), 6, f32(L.body_h))
		if hover || app.drag == .left_split {
			fill_round(f32(L.left_w) - 2, f32(L.body_y) + 10, 3, f32(L.body_h) - 20, 1.5, th.accent)
			rl.SetMouseCursor(rl.MouseCursor.RESIZE_EW)
		}
	}
	if app.show_right && L.right_w > 0 {
		hover := in_rect(mx, my, f32(L.right_x - 3), f32(L.body_y), 6, f32(L.body_h))
		if hover || app.drag == .right_split {
			fill_round(f32(L.right_x) - 2, f32(L.body_y) + 10, 3, f32(L.body_h) - 20, 1.5, th.accent)
			rl.SetMouseCursor(rl.MouseCursor.RESIZE_EW)
		}
	}
}

hover_any_splitter :: proc(app: ^App, L: Layout, mx, my: f32) -> bool {
	if app.show_left && in_rect(mx, my, f32(L.left_w - 3), f32(L.body_y), 6, f32(L.body_h)) {
		return true
	}
	if app.show_right && in_rect(mx, my, f32(L.right_x - 3), f32(L.body_y), 6, f32(L.body_h)) {
		return true
	}
	return false
}

update_splitters :: proc(app: ^App, L: Layout) {
	mx, _ := mouse_xy()
	if app.drag == .none && clicked() {
		if app.show_left && in_rect(mx, rl.GetMousePosition().y, f32(L.left_w - 3), f32(L.body_y), 6, f32(L.body_h)) {
			app.drag = .left_split
			app.drag_start_x = int(mx)
			app.drag_start_w = app.left_w
		} else if app.show_right && in_rect(mx, rl.GetMousePosition().y, f32(L.right_x - 3), f32(L.body_y), 6, f32(L.body_h)) {
			app.drag = .right_split
			app.drag_start_x = int(mx)
			app.drag_start_w = app.right_w
		}
	}
	if app.drag == .left_split {
		if rl.IsMouseButtonDown(rl.MouseButton.LEFT) {
			app.left_w = clampi(app.drag_start_w + (int(mx) - app.drag_start_x), 180, 420)
		} else {
			app.drag = .none
		}
	} else if app.drag == .right_split {
		if rl.IsMouseButtonDown(rl.MouseButton.LEFT) {
			app.right_w = clampi(app.drag_start_w - (int(mx) - app.drag_start_x), 300, max(320, L.w * 60 / 100))
		} else {
			app.drag = .none
		}
	}
}

// ---------- left panel (Files / Sessions / Changes) ----------

draw_left_panel :: proc(app: ^App, x, y, w, h: int) {
	th := g_theme
	mx, my := mouse_xy()
	// segmented panel switch: pill track with a raised active segment
	seg_y := y + 10
	seg_h := 32
	track_x := x + 10
	track_w := w - 20
	fill_round(f32(track_x), f32(seg_y), f32(track_w), f32(seg_h), 10, th.input_bg)
	stroke_round(f32(track_x), f32(seg_y), f32(track_w), f32(seg_h), 10, 1, th.border)
	seg_w := (track_w - 4) / 3
	labels := [3]string{"Files", "Sessions", "Changes"}
	kinds := [3]Panel_Kind{.files, .sessions, .changes}
	for i in 0..<3 {
		sx := track_x + 2 + i * seg_w
		active := app.panel == kinds[i]
		hov := in_rect(mx, my, f32(sx), f32(seg_y + 2), f32(seg_w), f32(seg_h - 4))
		if active {
			fill_round(f32(sx), f32(seg_y + 2), f32(seg_w), f32(seg_h - 4), 8, th.panel)
			stroke_round(f32(sx), f32(seg_y + 2), f32(seg_w), f32(seg_h - 4), 8, 1, th.border_strong)
		} else if hov {
			fill_round(f32(sx), f32(seg_y + 2), f32(seg_w), f32(seg_h - 4), 8, th.hover)
		}
		if hov && !active { pointer_cursor() }
		draw_text_c(labels[i], f32(sx) + f32(seg_w) / 2, f32(seg_y) + f32(seg_h) / 2, 13, active ? th.fg : (hov ? th.fg_dim : th.muted))
		if hov && clicked() {
			app.panel = kinds[i]
			if kinds[i] == .changes {
				refresh_git(app)
			}
		}
	}
	body_y := seg_y + seg_h + 10
	body_h := h - (body_y - y) - 4
	switch app.panel {
	case .files:
		draw_explorer(app, x, body_y, w, body_h)
	case .sessions:
		draw_sessions(app, x, body_y, w, body_h)
	case .changes:
		draw_changes(app, x, body_y, w, body_h)
	}
}

draw_sessions :: proc(app: ^App, x, y, w, h: int) {
	th := g_theme
	mx, my := mouse_xy()
	if ed_button("+ New chat", x + 10, y, w - 20, 32, true, primary = true) {
		new_session(app)
		app.focus = .composer
	}
	// session title filter
	fx, fy, fw, fh := x + 10, y + 40, w - 20, 32
	focused := app.focus == .session_filter
	fill_round(f32(fx), f32(fy), f32(fw), f32(fh), 9, th.input_bg)
	stroke_round(f32(fx), f32(fy), f32(fw), f32(fh), 9, 1, focused ? th.accent : th.border)
	draw_icon(.search, f32(fx + 15), f32(fy) + f32(fh) / 2, 12, focused ? th.fg_dim : th.muted)
	tx := fx + 27
	ty := fy + int((f32(fh) - text_h("Ag", 13)) / 2)
	if len(app.session_filter) == 0 && !focused {
		draw_text("Filter sessions…", tx, ty, 13, th.muted)
	} else {
		field_highlight(app, .session_filter, tx, ty, app.session_filter, 13)
		draw_text(app.session_filter, tx, ty, 13, th.fg)
		if focused && int(rl.GetTime() * 2) % 2 == 0 {
			cx := tx + int(text_w(app.session_filter, 13)) + 1
			rl.DrawLineEx(rl.Vector2{f32(cx), f32(fy + 7)}, rl.Vector2{f32(cx), f32(fy + fh - 7)}, 1.5, th.accent2)
		}
	}
	if clicked() && in_rect(mx, my, f32(fx), f32(fy), f32(fw), f32(fh)) {
		app.focus = .session_filter
		app.session_filter_cursor = len(app.session_filter)
	}
	list_y := y + 82
	list_h := h - 82 - 26
	// display order: pinned first, then most recently updated; archived hidden
	order := make([dynamic]int, context.temp_allocator)
	for si in 0..<len(app.sessions) {
		s := &app.sessions[si]
		if s.archived {
			continue
		}
		if len(strings.trim_space(app.session_filter)) > 0 && !lower_contains(s.title, app.session_filter) {
			continue
		}
		inserted := false
		for oi in 0..<len(order) {
			o := &app.sessions[order[oi]]
			rank_before := (s.pinned && !o.pinned) || (s.pinned == o.pinned && s.updated_ms > o.updated_ms)
			if rank_before {
				inject_at(&order, oi, si)
				inserted = true
				break
			}
		}
		if !inserted {
			append(&order, si)
		}
	}
	row_h := 44
	for oi in 0..<len(order) {
		si := order[oi]
		s := &app.sessions[si]
		ry := list_y + oi * row_h - int(app.diff_scroll)
		if ry + row_h < list_y || ry > list_y + list_h {
			continue
		}
		active := si == app.cur
		hover_row := in_rect(mx, my, f32(x), f32(ry), f32(w), f32(row_h))
		if active {
			fill_round(f32(x + 8), f32(ry), f32(w - 16), f32(row_h - 6), 9, th.accent_soft)
			stroke_round(f32(x + 8), f32(ry), f32(w - 16), f32(row_h - 6), 9, 1, with_alpha(th.accent2, 60))
			fill_round(f32(x + 8), f32(ry + 9), 3, f32(row_h - 24), 1.5, th.accent2)
		} else if hover_row {
			fill_round(f32(x + 8), f32(ry), f32(w - 16), f32(row_h - 6), 9, th.hover)
		}
		// hover / active row actions (vector icons): rename, pin, fork, archive, delete
		actions := [5]struct {
			icon: Icon,
			kind: int,
			tip:  string,
		}{
			{.pencil, 0, "Rename session"},
			{.pin, 1, "Pin / unpin session"},
			{.branch, 2, "Fork conversation"},
			{.archive, 3, "Archive / unarchive"},
			{.trash, 4, "Delete session"},
		}
		ax := x + w - 12 - 5 * 21
		acted := false
		if hover_row || active {
			for ai in 0..<5 {
				act := actions[ai]
				abx := ax + ai * 21
				pin_on := act.kind == 1 && s.pinned
				if icon_button(act.icon, abx, ry + 9, 20, 20, pin_on, act.tip, icon_size = 12) {
					acted = true
					switch act.kind {
					case 0: // rename
						open_prompt(app, "Rename session", s.title, .rename_session, fmt.tprintf("%d", s.id))
					case 1: // pin
						s.pinned = !s.pinned
						app.persist_dirty = true
					case 2: // fork at end
						fork_session(app, si, len(s.messages) - 1)
						switch_session(app, len(app.sessions) - 1)
					case 3: // archive/unarchive
						s.archived = !s.archived
						app.persist_dirty = true
					case 4: // delete
						delete_session(app, si)
					}
					break
				}
			}
		}
		if acted {
			return
		}
		title_x := x + 20
		if s.pinned {
			draw_icon(.pin, f32(x + 26), f32(ry + 18), 11, th.accent2)
			title_x = x + 38
		}
		tcol := active ? th.fg : th.fg_dim
		actions_w := f32(hover_row || active ? 110 : 0)
		max_tw := f32(w - (title_x - x) - 12) - actions_w
		title := fit_text(s.title, max_tw, 14)
		draw_text(title, title_x, ry + 5, 14, tcol)
		sub := fmt.tprintf("%d msgs · %d tok", len(s.messages), s.total_tokens)
		if s.id == cur_id_of(app) && is_busy(app) {
			sub = strings.concatenate({sub, " · running…"}, context.temp_allocator)
		}
		draw_text(sub, title_x, ry + 24, 11, active ? th.fg_dim : th.muted)
		if hover_row && !acted && clicked() {
			switch_session(app, si)
			app.focus = .composer
			return
		}
		if hover_row && rl.IsMouseButtonPressed(rl.MouseButton.RIGHT) {
			app.menu_open = true
			app.menu_x = int(mx)
			app.menu_y = int(my)
			app.menu_rel = fmt.aprintf("session:%d", s.id)
			app.menu_is_dir = false
			return
		}
	}
	wheel := rl.GetMouseWheelMove()
	if in_rect(mx, my, f32(x), f32(list_y), f32(w), f32(list_h)) && wheel != 0 {
		app.diff_scroll -= wheel * 60
		if app.diff_scroll < 0 { app.diff_scroll = 0 }
	}
	// archived toggle footer
	archived_n := 0
	for s in app.sessions {
		if s.archived { archived_n += 1 }
	}
	if archived_n > 0 {
		fl := fit_text(fmt.tprintf("Archived (%d) — rename / unarchive via right-click", archived_n), f32(w - 20), 11)
		draw_text(fl, x + 12, y + h - 20, 11, th.muted)
	}
	if len(order) == 0 {
		msg := len(app.sessions) == 0 ? "No sessions yet." : "No matching sessions."
		draw_text(msg, x + 14, list_y + 10, 14, th.muted)
	}
}

draw_changes :: proc(app: ^App, x, y, w, h: int) {
	th := g_theme
	mx, my := mouse_xy()
	if app.show_git_log {
		draw_git_log(app, x, y, w, h)
		return
	}
	// header: branch chip + change count + refresh
	hx := x + 10
	if len(app.git_branch) > 0 {
		bl := fit_text(app.git_branch, f32(w - 150), 12)
		bw := int(text_w(bl, 12)) + 34
		fill_round(f32(hx), f32(y + 1), f32(bw), 24, 7, th.accent_soft)
		draw_icon(.branch, f32(hx + 12), f32(y + 13), 11, th.accent2)
		draw_text(bl, hx + 24, y + 5, 12, th.accent2)
		hx += bw + 8
	}
	cnt := fmt.tprintf("%d changed", len(app.git_changes))
	draw_text(cnt, hx, y + 6, 13, th.fg_dim)
	if icon_button(.refresh, x + w - 38, y, 28, 26, false, "Refresh git status", icon_size = 14) {
		refresh_git(app)
	}
	// git actions (stage / unstage / stash / commit / log / branch)
	ay := y + 32
	ax := x + 10
	if ed_button("Stage all", ax, ay, 74, 26, true) {
		git_run_notice(app, "git add -A", "git add -A")
	}
	ax += 80
	if ed_button("Unstage", ax, ay, 68, 26, true) {
		git_run_notice(app, "git reset", "git reset")
	}
	ax += 74
	if ed_button("Stash", ax, ay, max(48, x + w - 10 - ax), 26, true) {
		git_run_notice(app, "git stash", "git stash push -m yggdrasil-ui")
	}
	ay += 32
	ax = x + 10
	if ed_button("Commit…", ax, ay, 82, 26, len(app.git_changes) > 0, primary = len(app.git_changes) > 0) {
		open_prompt(app, "Commit message", "", .git_commit, "")
	}
	ax += 88
	if ed_button("Log", ax, ay, 46, 26, true) {
		out, code, ok := run_shell_capture(app.workspace, "git log --oneline -12")
		if ok && code == 0 {
			for l in app.git_log_lines {
				retire(l)
			}
			clear(&app.git_log_lines)
			for line in strings.split_lines(out, context.temp_allocator) {
				if len(strings.trim_space(line)) > 0 {
					append(&app.git_log_lines, strings.clone(line))
				}
			}
			app.show_git_log = true
		} else {
			toast(app, "x git log failed (not a git repository?)")
		}
	}
	ax += 52
	branch_label := len(app.git_branch) > 0 ? app.git_branch : "branch…"
	bw := x + w - 10 - ax
	if bw >= 40 {
		trunc := fit_text(branch_label, f32(bw - 16), 13)
		if ed_button(trunc, ax, ay, bw, 26, true) {
			open_prompt(app, "Branch name (existing to switch, new to create)", app.git_branch, .git_branch, "")
		}
		if hover_rect(f32(ax), f32(ay), f32(bw), 26) {
			set_tooltip("Switch or create branch")
		}
	}
	list_y := y + 100
	row_h := 28
	for gi in 0..<len(app.git_changes) {
		g := &app.git_changes[gi]
		ry := list_y + gi * row_h
		if ry > y + h - row_h {
			break
		}
		hover := in_rect(mx, my, f32(x), f32(ry), f32(w), f32(row_h))
		if hover {
			fill_round(f32(x + 8), f32(ry), f32(w - 16), f32(row_h - 3), 7, th.hover)
			pointer_cursor()
		}
		code := strings.trim_space(g.code)
		bcol := th.muted
		if strings.contains(g.code, "M") && !strings.contains(g.code, "A") {
			bcol = th.warn
		}
		if strings.contains(code, "A") || strings.contains(code, "??") {
			bcol = th.ok
		}
		if strings.contains(code, "D") {
			bcol = th.err
		}
		// status badge
		code_show := fit_text(code, 24, 11, mono = true)
		badge_w := max(24, int(text_w(code_show, 11, true)) + 12)
		fill_round(f32(x + 10), f32(ry + 3), f32(badge_w), f32(row_h - 9), 5, with_alpha(bcol, 34))
		draw_text_c(code_show, f32(x + 10) + f32(badge_w) / 2, f32(ry) + f32(row_h - 3) / 2, 11, bcol, true)
		label := fit_text(g.path, f32(w - 52 - badge_w), 13)
		draw_text(label, x + 18 + badge_w, ry + 5, 13, hover ? th.fg : th.fg_dim)
		if hover && clicked() {
			open_diff(app, g.path)
		}
	}
	if len(app.git_changes) == 0 {
		ic_y := y + 132
		ring := th.ok
		rl.DrawCircleLinesV(rl.Vector2{f32(x + w / 2), f32(ic_y)}, 15, with_alpha(ring, 120))
		draw_icon(.check, f32(x + w / 2), f32(ic_y), 15, ring)
		draw_text_c("Working tree clean", f32(x + w / 2), f32(ic_y) + 32, 14, th.fg_dim)
		draw_text_c("(or not a git repository)", f32(x + w / 2), f32(ic_y) + 52, 12, th.muted)
	}
}

draw_git_log :: proc(app: ^App, x, y, w, h: int) {
	th := g_theme
	mx, my := mouse_xy()
	draw_text("Recent commits", x + 12, y + 5, 13, th.fg_dim)
	if ed_button("Back", x + w - 66, y, 56, 26, true) {
		app.show_git_log = false
		return
	}
	list_y := y + 36
	row_h := 30
	for li in 0..<len(app.git_log_lines) {
		ry := list_y + li * row_h
		if ry > y + h - row_h {
			break
		}
		label := app.git_log_lines[li]
		hover := in_rect(mx, my, f32(x), f32(ry), f32(w), f32(row_h))
		if hover {
			fill_round(f32(x + 8), f32(ry), f32(w - 16), f32(row_h - 3), 7, th.hover)
			pointer_cursor()
		}
		// "hash message" -> accent hash + muted message
		hash := label
		msg := ""
		if sp := strings.index_byte(label, ' '); sp > 0 {
			hash = label[:sp]
			msg = strings.trim_space(label[sp:])
		}
		hw := text_w(hash, 12, true)
		draw_text(hash, x + 12, ry + 8, 12, th.accent2, mono = true)
		if len(msg) > 0 {
			mm := fit_text(msg, f32(w - 30) - hw, 13)
			draw_text(mm, x + 12 + int(hw) + 8, ry + 6, 13, hover ? th.fg : th.fg_dim)
		}
		if hover && clicked() {
			hash_cut := strings.split_n(label, " ", 2, context.temp_allocator)[0]
			open_commit_diff(app, hash_cut)
		}
	}
	if len(app.git_log_lines) == 0 {
		draw_text("No commits.", x + 12, list_y + 6, 13, th.muted)
	}
	draw_text("Click a commit to view its diff", x + 12, y + h - 20, 12, th.muted)
}

draw_diff :: proc(app: ^App, x, y, w, h: int) {
	th := g_theme
	mx, my := mouse_xy()
	bar_h := 38
	fill_rect(f32(x), f32(y), f32(w), f32(bar_h), th.side)
	hline(f32(x), f32(y + bar_h), f32(w), th.border)
	name := fit_text(app.diff_path, f32(w - 190), 14)
	draw_text(name, x + 12, y + 9, 14, th.fg)
	nw := int(text_w(name, 14))
	if nw < w - 170 {
		draw_pill("diff", x + 12 + nw + 8, y + 9, 11, th.panel2, th.muted, 7, 19)
	}
	if icon_button(.refresh, x + w - 70, y + 5, 28, 28, false, "Reload diff", icon_size = 14) {
		open_diff(app, app.diff_path)
	}
	if icon_button(.x, x + w - 38, y + 5, 28, 28, false, "Close diff  (Esc)", icon_size = 14) {
		app.right_mode = .editor
		if len(app.tabs) == 0 {
			app.show_right = false
		}
		return
	}
	body_y := y + bar_h + 1
	body_h := h - bar_h - 26
	wheel := rl.GetMouseWheelMove()
	if in_rect(mx, my, f32(x), f32(body_y), f32(w), f32(body_h)) && wheel != 0 {
		app.diff_scroll -= wheel * 54
	}
	lh := 20
	total := len(app.diff_lines) * lh
	max_scroll := max(0, total - body_h)
	app.diff_scroll = clampf(app.diff_scroll, 0, f32(max_scroll))
	rl.BeginScissorMode(ci(x), ci(body_y), ci(w), ci(body_h))
	cy := body_y - int(app.diff_scroll) + 4
	for line in app.diff_lines {
		if cy > body_y + body_h {
			break
		}
		col := th.fg_dim
		if strings.has_prefix(line, "+++") || strings.has_prefix(line, "---") || strings.has_prefix(line, "diff --git") {
			col = th.muted
		} else if strings.has_prefix(line, "+") {
			fill_round(f32(x + 6), f32(cy), f32(w - 12), f32(lh - 2), 4, with_alpha(th.ok, 30))
			col = th.ok
		} else if strings.has_prefix(line, "-") {
			fill_round(f32(x + 6), f32(cy), f32(w - 12), f32(lh - 2), 4, with_alpha(th.err, 34))
			col = th.orange
		} else if strings.has_prefix(line, "@@") {
			col = th.accent2
		}
		draw_text(line, x + 12, cy + 2, 12.5, col, mono = true)
		cy += lh
	}
	rl.EndScissorMode()
	// slim scrollbar
	if max_scroll > 0 {
		frac := f32(body_h) / f32(total)
		thumb_h := max(24, f32(body_h) * frac)
		thumb_y := f32(body_y) + (f32(body_h) - thumb_h) * clampf(app.diff_scroll / f32(max_scroll), 0, 1)
		fill_round(f32(x + w - 7), thumb_y, 4, thumb_h, 2, th.scrollbar)
	}
	// footer hints
	kx := x + 12
	kx += keycap("n", kx, y + h - 22, 17, 10) + 4
	kx += keycap("p", kx, y + h - 22, 17, 10) + 6
	draw_text("next / previous hunk", kx, y + h - 21, 12, th.muted)
}

col_alpha :: proc(c: rl.Color, a: u8) -> rl.Color {
	return rl.Color{c.r, c.g, c.b, a}
}

diff_jump_hunk :: proc(app: ^App, dir: int) {
	lh := 18
	cur_line := int(app.diff_scroll) / lh
	if dir > 0 {
		for i := cur_line + 1; i < len(app.diff_lines); i += 1 {
			if strings.has_prefix(app.diff_lines[i], "@@") {
				app.diff_scroll = f32(i * lh)
				return
			}
		}
	} else {
		for i := cur_line - 1; i >= 0; i -= 1 {
			if strings.has_prefix(app.diff_lines[i], "@@") {
				app.diff_scroll = f32(i * lh)
				return
			}
		}
	}
}

// ---------- overlays: palette, prompt modal, context menu ----------

open_palette :: proc(app: ^App) {
	app.palette_open = true
	app.palette_text = ""
	app.palette_idx = 0
	app.focus = .palette
}

Palette_Item :: struct {
	label:  string,
	group:  string,
	action: Palette_Action,
	file:   string, // non-empty => open this file
}

palette_items :: proc(app: ^App) -> [dynamic]Palette_Item {
	items := make([dynamic]Palette_Item, context.temp_allocator)
	q := app.palette_text
	add := proc(items: ^[dynamic]Palette_Item, app: ^App, q, label, group: string, act: Palette_Action) {
		if fuzzy_score(label, q) >= 0 {
			append(items, Palette_Item{label = label, group = group, action = act})
		}
	}
	add(&items, app, q, "New chat", "Chat", .new_chat)
	add(&items, app, q, "Toggle theme (Nord dark/light)", "View", .toggle_theme)
	add(&items, app, q, "Toggle sidebar", "View", .toggle_left)
	add(&items, app, q, "Toggle code dock", "View", .toggle_right)
	add(&items, app, q, "Toggle auto-approve", "Chat", .toggle_auto)
	add(&items, app, q, "Save current file", "Editor", .save_file)
	add(&items, app, q, "Undo last turn (checkpoints)", "Chat", .undo)
	add(&items, app, q, "Clear conversation", "Chat", .clear_chat)
	add(&items, app, q, "Show git changes", "Git", .open_changes)
	add(&items, app, q, "Focus file filter", "Files", .focus_files)
	add(&items, app, q, "Toggle terminal", "View", .toggle_terminal)
	add(&items, app, q, "Cycle UI scale", "View", .cycle_scale)
	add(&items, app, q, "Open settings", "View", .open_settings)
	add(&items, app, q, "Open models (HuggingFace + local)", "Models", .open_models)
	add(&items, app, q, "Export chat to markdown", "Chat", .export_chat)
	add(&items, app, q, "Regenerate last reply", "Chat", .regenerate)
	// file matches, best first (cap 14)
	best := make([dynamic]Mention_Scored, context.temp_allocator)
	for f in app.flat_files {
		sc := fuzzy_score(f, q)
		if sc >= 0 {
			append(&best, Mention_Scored{sc, f})
		}
	}
	for len(best) > 14 {
		worst := 0
		for i in 1..<len(best) {
			if best[i].s < best[worst].s {
				worst = i
			}
		}
		ordered_remove(&best, worst)
	}
	// sort descending by score (insertion)
	for i in 1..<len(best) {
		for j := i; j > 0 && best[j].s > best[j - 1].s; j -= 1 {
			best[j], best[j - 1] = best[j - 1], best[j]
		}
	}
	for b in best {
		append(&items, Palette_Item{label = b.p, group = "Files", file = b.p})
	}
	return items
}

run_palette_item :: proc(app: ^App, item: Palette_Item) {
	app.palette_open = false
	if len(item.file) > 0 {
		open_editor(app, item.file)
		return
	}
	switch item.action {
	case .new_chat:
		new_session(app)
		app.focus = .composer
	case .toggle_theme:
		app.theme_dark = !app.theme_dark
		init_theme(app.theme_dark)
	case .toggle_left:
		app.show_left = !app.show_left
	case .toggle_right:
		app.show_right = !app.show_right
	case .toggle_auto:
		apply_auto(app, !app.auto_approve)
		toast(app, fmt.aprintf("Auto-approve: %s", app.auto_approve ? "ON" : "OFF"))
	case .save_file:
		save_tab(app, active_tab(app))
	case .undo:
		if is_busy(app) {
			toast(app, "Stop the running task before undo.")
			break
		}
		restored, ok := yggdrasil.checkpoint_undo(&app.checkpoints)
		if ok {
			for p in restored {
				handle_file_changed(app, p)
			}
			refresh_explorer(app)
			refresh_git(app)
			toast(app, fmt.aprintf("Undid %d file(s)", len(restored)))
		} else {
			toast(app, "Nothing to undo.")
		}
	case .clear_chat:
		if !is_busy(app) {
			if s := cur_session(app); s != nil {
				clear(&s.messages)
			}
			yggdrasil.agent_loop_reset(&app.loop)
			toast(app, "Conversation cleared.")
		}
	case .open_changes:
		app.panel = .changes
		app.show_left = true
		refresh_git(app)
	case .focus_files:
		app.panel = .files
		app.show_left = true
		app.focus = .explorer_filter
	case .toggle_terminal:
		app.show_term = !app.show_term
		if app.show_term {
			app.focus = .terminal
		}
	case .cycle_scale:
		cycle_ui_scale(app, 1)
	case .export_chat:
		do_export_chat(app)
	case .regenerate:
		handle_slash(app, "/regen")
	case .open_settings:
		open_settings(app)
	case .open_models:
		open_models(app)
	case .none:
	}
	if app.focus != .terminal && app.focus != .settings_input && app.focus != .explorer_filter && app.focus != .models_search {
		app.focus = .composer
	}
}

draw_palette :: proc(app: ^App, L: Layout) {
	th := g_theme
	fill_rect(0, 0, f32(L.w), f32(L.h), th.overlay)
	pw := min(640, L.w - 40)
	ph := min(460, L.h - 130)
	px := (L.w - pw) / 2
	py := 64
	soft_shadow(f32(px), f32(py), f32(pw), f32(ph), 14, 26, th.shadow, 10)
	fill_round(f32(px), f32(py), f32(pw), f32(ph), 14, th.panel)
	stroke_round(f32(px), f32(py), f32(pw), f32(ph), 14, 1, th.border_strong)
	// search header
	sh := 52
	draw_icon(.search, f32(px + 23), f32(py) + f32(sh) / 2, 16, th.accent2)
	vis := app.palette_text
	ty := py + int((f32(sh) - text_h("Ag", 16)) / 2)
	field_highlight(app, .palette, px + 40, ty, vis, 16)
	draw_text(len(vis) > 0 ? vis : "Type a command or file name…", px + 40, ty, 16, len(vis) > 0 ? th.fg : th.muted)
	if int(rl.GetTime() * 2) % 2 == 0 {
		cx := px + 40 + int(text_w(vis, 16)) + 1
		rl.DrawLineEx(rl.Vector2{f32(cx), f32(py + 15)}, rl.Vector2{f32(cx), f32(py + sh - 15)}, 1.5, th.accent2)
	}
	keycap("Esc", px + pw - 16 - keycap("Esc", -1, 0, 20, 10), py + 16, 20, 10)
	hline(f32(px), f32(py + sh), f32(pw), th.border)

	items := palette_items(app)
	app.palette_idx = clampi(app.palette_idx, 0, max(0, len(items) - 1))
	row_h := 34
	group_h := 26
	ly := py + sh + 6
	lh := ph - sh - 6 - 38
	mx, my := mouse_xy()
	rl.BeginScissorMode(ci(px + 2), ci(ly), ci(pw - 4), ci(lh))
	last_group := ""
	cy := ly
	for ii in 0..<len(items) {
		it := items[ii]
		if it.group != last_group {
			if len(last_group) > 0 { cy += 6 }
			draw_text(it.group, px + 22, cy + 6, 11, th.muted)
			cy += group_h
			last_group = it.group
		}
		hover := in_rect(mx, my, f32(px + 8), f32(cy), f32(pw - 16), f32(row_h))
		sel := ii == app.palette_idx
		if sel {
			fill_round(f32(px + 8), f32(cy), f32(pw - 16), f32(row_h - 4), 8, th.accent_soft)
			fill_round(f32(px + 8), f32(cy + 7), 3, f32(row_h - 18), 1.5, th.accent2)
		} else if hover {
			fill_round(f32(px + 8), f32(cy), f32(pw - 16), f32(row_h - 4), 8, th.hover)
		}
		if hover { pointer_cursor() }
		ic_y := f32(cy) + f32(row_h - 4) / 2
		if len(it.file) > 0 {
			draw_icon(.file, f32(px + 28), ic_y, 13, sel ? th.accent2 : th.muted)
		} else {
			draw_icon(.sparkle, f32(px + 28), ic_y, 12, sel ? th.accent2 : th.muted)
		}
		draw_text(fit_text(it.label, f32(pw - 140), 14), px + 44, cy + int((f32(row_h - 4) - text_h("Ag", 14)) / 2), 14, sel || hover ? th.fg : th.fg_dim)
		if sel {
			keycap("Enter", px + pw - 18 - keycap("Enter", -1, 0, 20, 10), cy + 5, 20, 10)
		}
		if hover && clicked() {
			app.palette_idx = ii
			run_palette_item(app, it)
			rl.EndScissorMode()
			return
		}
		cy += row_h
	}
	rl.EndScissorMode()
	if len(items) == 0 {
		draw_icon(.search, f32(px) + f32(pw) / 2, f32(ly) + 36, 22, th.muted)
		draw_text_c("No matches", f32(px) + f32(pw) / 2, f32(ly) + 66, 14, th.muted)
	}
	// footer legend
	hline(f32(px), f32(py + ph - 36), f32(pw), th.border)
	fy := py + ph - 27
	if !app.palette_open {
		return
	}
	kx := px + 14
	kx += keycap("↑↓", kx, fy, 20, 10) + 5
	draw_text("navigate", kx, fy + 2, 12, th.muted)
	kx += int(text_w("navigate", 12)) + 14
	kx += keycap("Enter", kx, fy, 20, 10) + 5
	draw_text("run", kx, fy + 2, 12, th.muted)
	kx += int(text_w("run", 12)) + 14
	kx += keycap("Esc", kx, fy, 20, 10) + 5
	draw_text("close", kx, fy + 2, 12, th.muted)
	draw_text_r("Ctrl+Shift+P", px + pw - 14, fy + 2, 12, th.muted)
}

open_prompt :: proc(app: ^App, label, initial: string, action: Prompt_Action, arg := "", arg2 := "") {
	app.prompt_open = true
	app.prompt_label = strings.clone(label)
	app.prompt_text = strings.clone(initial)
	app.prompt_cursor = len(initial)
	app.prompt_action = action
	app.prompt_arg = strings.clone(arg)
	app.prompt_arg2 = strings.clone(arg2)
	app.focus = .prompt_input
	if action == .set_model {
		populate_prompt_models(app)
	} else {
		clear(&app.prompt_models)
	}
}

// Fills the set_model prompt dropdown with selectable names: ids served by
// the running llama-swap when in swap mode (authoritative — external swaps
// name models differently from file stems), else installed local models.
populate_prompt_models :: proc(app: ^App) -> int {
	clear(&app.prompt_models)
	app.prompt_models_scroll = 0
	seen := make(map[string]bool)
	add_name :: proc(app: ^App, seen: ^map[string]bool, n: string) {
		if len(n) > 0 && !seen^[n] {
			seen^[n] = true
			append(&app.prompt_models, strings.clone(n))
		}
	}
	if app.swap_mode {
		for n in yggdrasil.llama_swap_model_names(app.provider.api_base) {
			add_name(app, &seen, n)
		}
		if len(app.prompt_models) > 0 {
			return len(app.prompt_models)
		}
	}
	refresh_local_models(app)
	for lm in app.local_models {
		add_name(app, &seen, lm.name)
	}
	return len(app.prompt_models)
}

draw_prompt_modal :: proc(app: ^App, L: Layout) {
	th := g_theme
	fill_rect(0, 0, f32(L.w), f32(L.h), th.overlay)
	pw := min(520, L.w - 40)
	// set_model gets a dropdown of installed/served models under the input
	show_models := app.prompt_action == .set_model && len(app.prompt_models) > 0
	model_list_h: f32 = 0
	if show_models {
		model_list_h = min(240, f32(len(app.prompt_models) * 30))
		if model_list_h < 30 {
			model_list_h = 30
		}
	}
	ph := 184 + (show_models ? int(model_list_h) + 36 : 0)
	px := (L.w - pw) / 2
	py := (L.h - ph) / 2
	soft_shadow(f32(px), f32(py), f32(pw), f32(ph), 14, 26, th.shadow, 10)
	fill_round(f32(px), f32(py), f32(pw), f32(ph), 14, th.panel)
	stroke_round(f32(px), f32(py), f32(pw), f32(ph), 14, 1, th.border_strong)
	// label
	label := fit_text(app.prompt_label, f32(pw - 40), 16)
	draw_text(label, px + 22, py + 20, 16, th.fg)
	// input
	iy := py + 56
	ix := px + 22
	iw := pw - 44
	ih := 38
	fill_round(f32(ix), f32(iy), f32(iw), f32(ih), 10, th.input_bg)
	stroke_round(f32(ix), f32(iy), f32(iw), f32(ih), 10, 1.5, th.accent)
	vis := app.prompt_text
	for len(vis) > 0 && text_w(vis, 15) > f32(iw - 24) {
		vis = vis[1:]
	}
	ty := iy + int((f32(ih) - text_h("Ag", 15)) / 2)
	field_highlight(app, .prompt_input, ix + 12, ty, vis, 15)
	draw_text(vis, ix + 12, ty, 15, th.fg)
	if int(rl.GetTime() * 2) % 2 == 0 {
		before := app.prompt_text[:app.prompt_cursor]
		// approximate caret within visible (tail-clipped) text
		cx := ix + 12 + int(text_w(before, 15))
		if cx > px + pw - 28 {
			cx = px + pw - 28
		}
		rl.DrawLineEx(rl.Vector2{f32(cx), f32(iy + 9)}, rl.Vector2{f32(cx), f32(iy + ih - 9)}, 1.5, th.accent2)
	}
	if show_models {
		mx, my := mouse_xy()
		ly := py + 132
		draw_section_label("Installed models — click to fill", ix, ly - 20, th.muted)
		fill_round(f32(ix), f32(ly), f32(iw), model_list_h, 10, th.input_bg)
		stroke_round(f32(ix), f32(ly), f32(iw), model_list_h, 10, 1, th.border)
		wheel := rl.GetMouseWheelMove()
		if in_rect(mx, my, f32(ix), f32(ly), f32(iw), model_list_h) && wheel != 0 {
			app.prompt_models_scroll -= wheel * 48
		}
		total_h := f32(len(app.prompt_models) * 30)
		if total_h > model_list_h {
			app.prompt_models_scroll = clampf(app.prompt_models_scroll, 0, total_h - model_list_h)
		} else {
			app.prompt_models_scroll = 0
		}
		rl.BeginScissorMode(ci(ix + 2), ci(ly + 2), ci(iw - 4), ci(int(model_list_h) - 4))
		for mi in 0..<len(app.prompt_models) {
			name := app.prompt_models[mi]
			ry := ly + 2 - int(app.prompt_models_scroll) + mi * 30
			if ry + 30 < ly || ry > ly + int(model_list_h) {
				continue
			}
			hover := in_rect(mx, my, f32(ix + 3), f32(ry), f32(iw - 6), 28)
			is_cur := name == app.model
			is_filled := name == app.prompt_text
			if is_filled {
				fill_round(f32(ix + 3), f32(ry), f32(iw - 6), 28, 7, th.accent_soft)
			} else if hover {
				fill_round(f32(ix + 3), f32(ry), f32(iw - 6), 28, 7, th.hover)
			}
			if hover {
				pointer_cursor()
			}
			lbl := fit_text(name, f32(iw - 120), 13, true)
			draw_text(lbl, ix + 14, ry + 7, 13, is_cur || is_filled || hover ? th.fg : th.fg_dim, mono = true)
			if is_cur {
				draw_text("active", ix + iw - 58, ry + 8, 11, th.accent2)
			}
			if hover && clicked() {
				app.prompt_text = strings.clone(name)
				app.prompt_cursor = len(name)
			}
		}
		rl.EndScissorMode()
		if total_h > model_list_h {
			thumb_h := max(20, model_list_h * model_list_h / total_h)
			thumb_y := f32(ly) + (app.prompt_models_scroll / total_h) * (model_list_h - thumb_h)
			fill_round(f32(ix + iw - 7), thumb_y, 3.5, thumb_h, 1.75, th.scrollbar)
		}
	}
	by := py + ph - 52
	if ed_button("Cancel", px + pw - 196, by, 82, 32, true) {
		close_prompt(app)
	}
	if ed_button("Confirm", px + pw - 106, by, 84, 32, true, primary = true) {
		submit_prompt(app)
	}
	hx := px + 22
	hx += keycap("Enter", hx, by + 6, 20, 10) + 5
	draw_text("confirm", hx, by + 8, 12, th.muted)
	hx += int(text_w("confirm", 12)) + 12
	hx += keycap("Esc", hx, by + 6, 20, 10) + 5
	draw_text("cancel", hx, by + 8, 12, th.muted)
}

close_prompt :: proc(app: ^App) {
	app.prompt_open = false
	clear(&app.prompt_models)
	app.focus = .composer
}

submit_prompt :: proc(app: ^App) {
	text := strings.trim_space(app.prompt_text)
	act := app.prompt_action
	arg := app.prompt_arg
	arg2 := app.prompt_arg2
	app.prompt_open = false
	switch act {
	case .goto_line:
		tab := active_tab(app)
		n := parse_int(text)
		if tab != nil && n > 0 {
			tab.cursor_line = clampi(n - 1, 0, len(tab.lines) - 1)
			tab.cursor_col = 0
			tab.sel_active = false
			app.focus = .editor
		} else {
			app.focus = .composer
		}
		return
	case .rename_session:
		id := parse_int(arg)
		for si in 0..<len(app.sessions) {
			if app.sessions[si].id == id && len(text) > 0 {
				app.sessions[si].title = text
				app.persist_dirty = true
			}
		}
	case .new_file:
		do_create(app, arg, text, false)
	case .new_folder:
		do_create(app, arg, text, true)
	case .rename_file:
		old_rel := arg
		dir := parent_rel(old_rel)
		new_rel := len(dir) == 0 ? norm_slashes(text) : strings.concatenate({norm_slashes(dir), "/", norm_slashes(text)})
		new_abs := abs_of(app, new_rel)
		if os.rename(abs_of(app, old_rel), new_abs) == nil {
			for ti in 0..<len(app.tabs) {
				if app.tabs[ti].rel == old_rel {
					app.tabs[ti].rel = strings.clone(new_rel)
					app.tabs[ti].abs = new_abs
				}
			}
			if app.selected_rel == old_rel {
				app.selected_rel = strings.clone(new_rel)
			}
			refresh_explorer(app)
			refresh_git(app)
			toast(app, fmt.aprintf("Renamed to %s", new_rel))
		} else {
			toast(app, fmt.aprintf("Rename failed: %s", old_rel))
		}
	case .confirm_delete_file:
		if strings.to_lower(text, context.temp_allocator) == "delete" {
			do_delete_rel(app, arg)
		} else {
			toast(app, "Deletion cancelled.")
		}
	case .confirm_close_tab:
		if text == "discard" {
			close_tab(app, parse_int(arg2), force = true)
		} else {
			toast(app, "Close cancelled — tab kept.")
		}
	case .set_model:
		if length_no_space(text) > 0 && !is_busy(app) {
			yggdrasil.provider_set_model(&app.provider, text)
			app.model = text
			app.ctx.model = text
			toast(app, fmt.aprintf("Model: %s", text))
		}
	case .set_provider:
		set_provider_by_name(app, text)
	case .git_commit:
		msg := len(text) > 0 ? text : "yggdrasil: checkpoint"
		safe_msg, _ := strings.replace_all(msg, "\"", "'", context.temp_allocator)
		git_run_notice(app, "git add -A", "git add -A")
		git_run_notice(app, "git commit", fmt.aprintf("git commit -m \"%s\"", safe_msg))
	case .git_branch:
		if len(text) > 0 {
			_, code, _ := run_shell_capture(app.workspace, fmt.aprintf("git checkout %s", text))
			if code != 0 {
				git_run_notice(app, fmt.aprintf("git checkout -b %s", text), fmt.aprintf("git checkout -b %s", text))
			} else {
				refresh_git(app)
				toast(app, fmt.aprintf("Switched to branch %s", text))
			}
		}
	case .none, .search_replace_hint:
	}
	app.focus = .composer
}

length_no_space :: proc(s: string) -> int {
	return len(strings.trim_space(s))
}

set_provider_by_name :: proc(app: ^App, name: string) {
	if is_busy(app) {
		toast(app, "Stop the running task before switching providers.")
		return
	}
	pt, pok := yggdrasil.parse_provider_type(name)
	if !pok {
		toast(app, fmt.aprintf("Unknown provider \"%s\"", name))
		return
	}
	prev_default := yggdrasil.get_default_model_for_provider(app.provider_type)
	if pt != .llamacpp && app.llama_rt != nil {
		// leaving llamacpp: stop any owned llama-server/swap we spawned
		yggdrasil.llama_runtime_stop(app.llama_rt)
		app.llama_rt = nil
		app.swap_mode = false
	}
	app.provider_type = pt
	app.provider_name = yggdrasil.provider_type_as_str(pt)
	app.ctx.provider = pt
	if app.model == prev_default {
		app.ctx.model = yggdrasil.get_default_model_for_provider(pt)
	} else {
		app.ctx.model = app.model
	}
	if key, kok := yggdrasil.get_api_key_for_provider(app.provider_name, nil); kok {
		app.ctx.api_key = key
	}
	app.provider = yggdrasil.build_llm_provider(&app.ctx)
	app.model = yggdrasil.provider_get_model(&app.provider)
	toast(app, fmt.aprintf("Provider: %s (model: %s)", app.provider_name, app.model))
}

parse_int :: proc(s: string) -> int {
	t := strings.trim_space(s)
	if len(t) == 0 {
		return 0
	}
	neg := false
	i := 0
	if t[0] == '-' {
		neg = true
		i = 1
	}
	v := 0
	for i < len(t) {
		c := t[i]
		if c < '0' || c > '9' {
			break
		}
		v = v * 10 + int(c - '0')
		i += 1
	}
	return neg ? -v : v
}

draw_context_menu :: proc(app: ^App, L: Layout) {
	th := g_theme
	items := menu_items(app)
	row_h := 30
	mw := 224
	mh := len(items) * row_h + 12
	mx := clampi(app.menu_x, 4, max(4, L.w - mw - 4))
	my := clampi(app.menu_y, 4, max(4, L.h - mh - 4))
	soft_shadow(f32(mx), f32(my), f32(mw), f32(mh), 10, 16, th.shadow, 6)
	fill_round(f32(mx), f32(my), f32(mw), f32(mh), 10, th.panel)
	stroke_round(f32(mx), f32(my), f32(mw), f32(mh), 10, 1, th.border_strong)
	mx_mouse, my_mouse := mouse_xy()
	for i in 0..<len(items) {
		it := items[i]
		ry := my + 6 + i * row_h
		if it.action == .none && len(it.label) == 0 {
			hline(f32(mx + 12), f32(ry + row_h / 2), f32(mw - 24), th.border)
			continue
		}
		hover := in_rect(mx_mouse, my_mouse, f32(mx), f32(ry), f32(mw), f32(row_h))
		danger := strings.has_prefix(it.label, "Delete")
		if hover {
			fill_round(f32(mx + 5), f32(ry), f32(mw - 10), f32(row_h - 2), 7, danger ? with_alpha(th.err, 40) : th.accent_soft)
			pointer_cursor()
		}
		lbl := fit_text(it.label, f32(mw - 28), 13)
		lcol := hover ? (danger ? th.err : th.fg) : (danger ? with_alpha(th.err, 210) : th.fg_dim)
		draw_text(lbl, mx + 14, ry + int((f32(row_h - 2) - text_h("Ag", 13)) / 2), 13, lcol)
		if hover && clicked() {
			app.menu_open = false
			if strings.has_prefix(app.menu_rel, "session:") {
				// session context menu (rename/delete/fork) handled by action names below
				session_menu_action(app, it.action)
			} else {
				explorer_menu_action(app, it.action)
			}
			return
		}
	}
}

Menu_Item :: struct {
	label:  string,
	action: Menu_Action,
}

menu_items :: proc(app: ^App) -> [dynamic]Menu_Item {
	items := make([dynamic]Menu_Item, context.temp_allocator)
	if strings.has_prefix(app.menu_rel, "session:") {
		append(&items, Menu_Item{"Rename…", .rename})
		append(&items, Menu_Item{"Fork conversation", .new_file_here})
		append(&items, Menu_Item{"", .none})
		append(&items, Menu_Item{"Delete session", .delete})
		return items
	}
	if app.menu_is_dir {
		append(&items, Menu_Item{"Open (expand)", .open})
		append(&items, Menu_Item{"Open terminal here", .terminal_here})
		append(&items, Menu_Item{"New file here…", .new_file_here})
		append(&items, Menu_Item{"New folder here…", .new_folder_here})
	} else {
		append(&items, Menu_Item{"Open", .open})
		append(&items, Menu_Item{"Attach to chat (@)", .attach})
		append(&items, Menu_Item{"New file here…", .new_file_here})
	}
	append(&items, Menu_Item{"", .none})
	append(&items, Menu_Item{"Rename…", .rename})
	append(&items, Menu_Item{"Delete…", .delete})
	append(&items, Menu_Item{"Reveal in Explorer", .reveal})
	return items
}

session_menu_action :: proc(app: ^App, act: Menu_Action) {
	id := parse_int(app.menu_rel[len("session:"):])
	idx := -1
	for si in 0..<len(app.sessions) {
		if app.sessions[si].id == id {
			idx = si
			break
		}
	}
	if idx < 0 {
		return
	}
	switch act {
	case .rename:
		open_prompt(app, "Rename session", app.sessions[idx].title, .rename_session, fmt.aprintf("%d", id))
	case .new_file_here: // fork (menu label above)
		fork_session(app, idx, len(app.sessions[idx].messages) - 1)
		switch_session(app, len(app.sessions) - 1)
	case .delete:
		delete_session(app, idx)
	case .open, .attach, .reveal, .new_folder_here, .terminal_here, .none:
	}
}

// ---------- settings overlay ----------

open_settings :: proc(app: ^App) {
	app.settings_open = true
	app.set_field = 0
	app.set_text[0] = app.provider_name
	app.set_text[1] = app.model
	key := ""
	if k, ok := app.ctx.api_key.?; ok {
		key = k
	}
	app.set_text[2] = key
	app.set_text[3] = app.models_dir
	for i in 0..<4 {
		app.set_cur[i] = len(app.set_text[i])
	}
	app.focus = .settings_input
}

close_settings :: proc(app: ^App) {
	app.settings_open = false
	app.focus = .composer
}

settings_handle_keys :: proc(app: ^App) {
	if rl.IsKeyPressed(rl.KeyboardKey.TAB) {
		app.set_field = (app.set_field + 1) % 4
		return
	}
	f := app.set_field
	if edit_line(&app.set_text[f], &app.set_cur[f], app, .settings_input) == .enter {
		apply_settings(app)
	}
}

apply_settings :: proc(app: ^App) {
	app.settings_open = false
	app.focus = .composer
	prov := strings.trim_space(app.set_text[0])
	model := strings.trim_space(app.set_text[1])
	key := strings.trim_space(app.set_text[2])
	if len(prov) > 0 && !strings.equal_fold(prov, app.provider_name) {
		set_provider_by_name(app, prov)
	}
	if len(key) > 0 {
		cur_key := ""
		if k, ok := app.ctx.api_key.?; ok {
			cur_key = k
		}
		if key != cur_key {
			if detected, dok := yggdrasil.identify_provider_from_api_key(key); dok {
				env_name := yggdrasil.get_env_key_name_for_provider(yggdrasil.provider_type_as_str(detected))
				_, cerr := yggdrasil.save_api_key_to_global_env(env_name, key)
				if cerr == nil {
					if detected != .llamacpp && app.llama_rt != nil {
						yggdrasil.llama_runtime_stop(app.llama_rt)
						app.llama_rt = nil
						app.swap_mode = false
					}
					app.provider_type = detected
					app.provider_name = yggdrasil.provider_type_as_str(detected)
					app.ctx.provider = detected
					app.ctx.api_key = key
					app.provider = yggdrasil.build_llm_provider(&app.ctx)
					app.model = yggdrasil.provider_get_model(&app.provider)
				} else {
					toast(app, fmt.aprintf("x Could not persist API key: %v", cerr))
				}
			} else {
				toast(app, "x Could not identify provider from key format.")
			}
		}
	}
	if len(model) > 0 && model != app.model && !is_busy(app) {
		yggdrasil.provider_set_model(&app.provider, model)
		app.model = model
		app.ctx.model = model
	}
	// Models folder: point discovery/downloads at any directory. Persisted;
	// takes effect in the Models modal immediately and for the backend
	// scan on next launch (a running llama-swap keeps its current config).
	mdir := strings.trim_space(app.set_text[3])
	mdir = strings.trim_suffix(mdir, "\"")
	mdir = strings.trim_prefix(mdir, "\"")
	if len(mdir) > 0 && mdir != app.models_dir {
		if !os.is_dir(mdir) {
			if cerr := os.make_directory_all(mdir); cerr != nil {
				toast(app, fmt.aprintf("x Models folder %s is not a directory and could not be created.", mdir))
				mdir = ""
			}
		}
		if len(mdir) > 0 {
			app.models_dir = strings.clone(mdir)
			app.models_dir_pref = strings.clone(mdir)
			app.persist_dirty = true
			refresh_local_models(app)
			toast(app, fmt.aprintf("Models folder: %s (restart app for backend rescan)", mdir))
		}
	}
	toast(app, "Settings applied.")
}

draw_settings :: proc(app: ^App, L: Layout) {
	th := g_theme
	fill_rect(0, 0, f32(L.w), f32(L.h), th.overlay)
	pw := min(600, L.w - 40)
	ph := 472
	px := (L.w - pw) / 2
	py := (L.h - ph) / 2
	soft_shadow(f32(px), f32(py), f32(pw), f32(ph), 14, 26, th.shadow, 10)
	fill_round(f32(px), f32(py), f32(pw), f32(ph), 14, th.panel)
	stroke_round(f32(px), f32(py), f32(pw), f32(ph), 14, 1, th.border_strong)
	draw_text("Settings", px + 22, py + 18, 18, th.fg)
	draw_text("Provider, model, models folder and appearance", px + 22 + int(text_w("Settings", 18)) + 12, py + 24, 12, th.muted)
	if icon_button(.x, px + pw - 42, py + 14, 28, 28, false, "Close  (Esc)", icon_size = 14) {
		close_settings(app)
		return
	}
	hline(f32(px), f32(py + 58), f32(pw), th.border)
	mx, my := mouse_xy()
	// theme row
	ty := py + 74
	draw_text("Theme", px + 22, ty + 7, 14, th.fg_dim)
	if ed_button("Nord dark", px + 150, ty, 116, 30, true, primary = app.theme_dark) {
		app.theme_dark = true
		init_theme(true)
		app.persist_dirty = true
	}
	if ed_button("Snow light", px + 272, ty, 116, 30, true, primary = !app.theme_dark) {
		app.theme_dark = false
		init_theme(false)
		app.persist_dirty = true
	}
	// scale row
	sy := py + 116
	draw_text("UI scale", px + 22, sy + 7, 14, th.fg_dim)
	scales := [3]f32{1.0, 1.25, 1.5}
	for si in 0..<3 {
		active := int(app.ui_scale * 100) == int(scales[si] * 100)
		if ed_button(fmt.tprintf("%d%%", int(scales[si] * 100)), px + 150 + si * 82, sy, 76, 30, true, primary = active) {
			set_ui_scale(app, scales[si])
		}
	}
	// auto-approve row
	ay := py + 158
	draw_text("Auto-approve", px + 22, ay + 7, 14, th.fg_dim)
	if ed_button("Ask first", px + 150, ay, 104, 30, true, primary = !app.auto_approve) {
		apply_auto(app, false)
	}
	if ed_button("Auto", px + 260, ay, 84, 30, true, primary = app.auto_approve) {
		apply_auto(app, true)
	}
	hline(f32(px + 22), f32(py + 204), f32(pw - 44), th.border)
	// text fields: provider / model / api key / models folder
	labels := [4]string{"Provider", "Model", "API key", "Models folder"}
	for fi in 0..<4 {
		fy := py + 218 + fi * 48
		draw_text(labels[fi], px + 22, fy + 8, 14, th.fg_dim)
		fx := px + 150
		fw := pw - 172
		fh := 34
		focused := app.focus == .settings_input && app.set_field == fi
		fill_round(f32(fx), f32(fy), f32(fw), f32(fh), 9, th.input_bg)
		stroke_round(f32(fx), f32(fy), f32(fw), f32(fh), 9, focused ? 1.5 : 1, focused ? th.accent : th.border)
		shown := app.set_text[fi]
		if fi == 2 && len(shown) > 0 {
			b := strings.builder_make(context.temp_allocator)
			for i in 0..<len(shown) {
				strings.write_string(&b, "•")
			}
			shown = strings.to_string(b)
		}
		for len(shown) > 0 && text_w(shown, 14) > f32(fw - 22) {
			shown = shown[1:]
		}
		ty2 := fy + int((f32(fh) - text_h("Ag", 14)) / 2)
		if app.set_field == fi do field_highlight(app, .settings_input, fx + 11, ty2, shown, 14)
		draw_text(shown, fx + 11, ty2, 14, th.fg)
		if focused && int(rl.GetTime() * 2) % 2 == 0 {
			cx := fx + 11 + int(text_w(shown, 14)) + 1
			if fi == 2 {
				cx = fx + 11 + int(text_w("•", 14)) * app.set_cur[fi] + 1
			}
			if cx < fx + fw - 6 {
				rl.DrawLineEx(rl.Vector2{f32(cx), f32(fy + 8)}, rl.Vector2{f32(cx), f32(fy + fh - 8)}, 1.5, th.accent2)
			}
		}
		if clicked() && in_rect(mx, my, f32(fx), f32(fy), f32(fw), f32(fh)) {
			app.set_field = fi
			app.focus = .settings_input
		}
	}
	by := py + ph - 54
	hx := px + 22
	hx += keycap("Tab", hx, by + 7, 20, 10) + 5
	draw_text("next field", hx, by + 9, 12, th.muted)
	hx += int(text_w("next field", 12)) + 12
	hx += keycap("Enter", hx, by + 7, 20, 10) + 5
	draw_text("apply", hx, by + 9, 12, th.muted)
	hx += int(text_w("apply", 12)) + 12
	hx += keycap("Esc", hx, by + 7, 20, 10) + 5
	draw_text("cancel", hx, by + 9, 12, th.muted)
	if ed_button("Cancel", px + pw - 200, by, 86, 32, true) {
		close_settings(app)
	}
	if ed_button("Apply", px + pw - 106, by, 84, 32, true, primary = true) {
		apply_settings(app)
	}
}

// ---------- keyboard routing ----------

handle_global_keys :: proc(app: ^App, L: Layout) {
	// Context menu: click-away closes (swallow that click for panels below).
	if app.menu_open && clicked() {
		// Let draw_context_menu handle inside clicks; clicks outside close here
		// but still let the menu see this press first via a second check:
		// we simply close if the click is far from the menu anchor cluster.
		mx, my := mouse_xy()
		if abs(int(mx) - app.menu_x) > 230 || abs(int(my) - app.menu_y) > 230 {
			app.menu_open = false
			g_swallow_click = true
		}
	}
	// Approval Y/N (not while typing in editor/find/palette/prompt fields).
	if _, pending := pending_approval(app); pending {
		if app.focus != .editor && app.focus != .find_input && app.focus != .palette && app.focus != .prompt_input {
			alt := rl.IsKeyDown(rl.KeyboardKey.LEFT_ALT) || rl.IsKeyDown(rl.KeyboardKey.RIGHT_ALT)
			if alt && rl.IsKeyPressed(rl.KeyboardKey.Y) {
				resolve_approval(app, true)
				return
			}
			if (alt && rl.IsKeyPressed(rl.KeyboardKey.N)) || rl.IsKeyPressed(rl.KeyboardKey.ESCAPE) {
				resolve_approval(app, false)
				return
			}
		}
	}
	if rl.IsKeyPressed(rl.KeyboardKey.ESCAPE) {
		if app.models_open {
			app.models_open = false
			app.focus = .composer
			return
		}
		if app.settings_open {
			app.settings_open = false
			app.focus = .composer
			return
		}
		if app.palette_open {
			app.palette_open = false
			app.focus = .composer
			return
		}
		if app.prompt_open {
			close_prompt(app)
			return
		}
		if app.menu_open {
			app.menu_open = false
			return
		}
		if app.find_open {
			app.find_open = false
			app.focus = .editor
			return
		}
		if app.right_mode == .diff && app.show_right {
			app.right_mode = .editor
			if len(app.tabs) == 0 {
				app.show_right = false
			}
			return
		}
	}
	ctrl := ctrl_down()
	shift := shift_down()
	if ctrl && shift && rl.IsKeyPressed(rl.KeyboardKey.P) {
		if app.palette_open {
			app.palette_open = false
			app.focus = .composer
		} else {
			open_palette(app)
		}
		return
	}
	if app.palette_open || app.prompt_open || app.settings_open || app.models_open {
		return
	}
	if ctrl && rl.IsKeyPressed(rl.KeyboardKey.EQUAL) {
		cycle_ui_scale(app, 1)
		return
	}
	if ctrl && rl.IsKeyPressed(rl.KeyboardKey.MINUS) {
		cycle_ui_scale(app, -1)
		return
	}
	if ctrl && rl.IsKeyPressed(rl.KeyboardKey.ZERO) {
		set_ui_scale(app, 1.0)
		toast(app, "UI scale 100%")
		return
	}
	if ctrl && rl.IsKeyPressed(rl.KeyboardKey.B) && !shift {
		app.show_left = !app.show_left
		return
	}
	if ctrl && shift && rl.IsKeyPressed(rl.KeyboardKey.E) {
		app.panel = .files
		app.show_left = true
		app.focus = .explorer_filter
		return
	}
	if ctrl && rl.IsKeyPressed(rl.KeyboardKey.N) && !shift {
		new_session(app)
		app.focus = .composer
		return
	}
	if ctrl && rl.IsKeyPressed(rl.KeyboardKey.K) && !shift {
		open_palette(app)
		return
	}
	if ctrl && rl.IsKeyPressed(rl.KeyboardKey.GRAVE) {
		app.show_term = !app.show_term
		if app.show_term {
			app.focus = .terminal
		}
		return
	}
	if app.right_mode == .diff && app.show_right {
		if rl.IsKeyPressed(rl.KeyboardKey.N) {
			diff_jump_hunk(app, 1)
		}
		if rl.IsKeyPressed(rl.KeyboardKey.P) {
			diff_jump_hunk(app, -1)
		}
	}
}

abs :: proc(v: int) -> int {
	return v < 0 ? -v : v
}

handle_focus_keys :: proc(app: ^App, L: Layout) {
	update_selection(app)
	if app.palette_open {
		if edit_line(&app.palette_text, nil, app, .palette) == .enter {
			items := palette_items(app)
			if len(items) > 0 {
				run_palette_item(app, items[clampi(app.palette_idx, 0, len(items) - 1)])
			}
		}
		return
	}
	if app.prompt_open {
		if edit_line(&app.prompt_text, &app.prompt_cursor, app, .prompt_input) == .enter {
			submit_prompt(app)
		}
		return
	}
	if app.settings_open {
		settings_handle_keys(app)
		return
	}
	if _, qpend := pending_question(app); qpend {
		if app.focus != .question_input {
			app.question_prev_focus = app.focus
			app.focus = .question_input
		}
		res := edit_line(&app.question_text, &app.question_cursor, app, .question_input)
		if res == .enter {
			resolve_question(app, app.question_text, false)
			app.focus = app.question_prev_focus == .question_input ? .composer : app.question_prev_focus
		} else if res == .escape {
			resolve_question(app, "", true)
			app.focus = app.question_prev_focus == .question_input ? .composer : app.question_prev_focus
		}
		return
	}
	switch app.focus {
	case .composer:
		composer_handle_keys(app, L.centre_w - 20)
	case .editor:
		if app.right_mode == .diff {
			// n/p handled globally; ignore editor keys while diff is showing
		} else {
			editor_handle_keys(app)
		}
	case .find_input:
		if edit_line(&app.find_text, &app.find_cursor, app, .find_input) == .enter {
			find_step(app, 1)
		}
	case .explorer_filter:
		if edit_line(&app.filter_text, &app.filter_cursor, app, .explorer_filter) == .enter {
			app.focus = .composer
		}
	case .terminal:
		if edit_line(&app.term_input, &app.term_cursor, app, .terminal) == .enter {
			run_terminal_command(app)
		}
	case .session_filter:
		if edit_line(&app.session_filter, &app.session_filter_cursor, app, .session_filter) == .enter {
			app.focus = .composer
		}
	case .models_search:
		if edit_line(&app.hf_query, &app.hf_query_cursor, app, .models_search) == .enter {
			start_hf_search(app)
		}
	case .palette, .prompt_input, .settings_input, .question_input, .none:
	}
}

Edit_Result :: enum { none, enter, escape }

// Single-line field editor (runes insert at cursor; cursor nil => end-only).
edit_line :: proc(text: ^string, cursor: ^int, app: ^App, which: Focus) -> Edit_Result {
	_ = which
	cur := cursor != nil ? cursor^ : len(text^)
	cur = clampi(cur, 0, len(text^))
	if rl.IsKeyPressed(rl.KeyboardKey.ENTER) {
		if cursor != nil { cursor^ = cur }
		return .enter
	}
	if rl.IsKeyPressed(rl.KeyboardKey.ESCAPE) {
		if cursor != nil { cursor^ = cur }
		return .escape
	}
	if ctrl_down() {
		if rl.IsKeyPressed(rl.KeyboardKey.A) {
			select_all(app)
			cur = len(text^)
		} else if is_all_selected(app) && (rl.IsKeyPressed(rl.KeyboardKey.C) || rl.IsKeyPressed(rl.KeyboardKey.X)) {
			copy_to_clipboard(text^)
			if rl.IsKeyPressed(rl.KeyboardKey.X) {
				text^ = ""
				cur = 0
				g_select_all = false
			}
		} else if rl.IsKeyPressed(rl.KeyboardKey.V) {
			if clip := rl.GetClipboardText(); clip != nil {
				if is_all_selected(app) {
					text^ = ""
					cur = 0
					g_select_all = false
				}
				flat, _ := strings.replace_all(string(clip), "\r", "", context.temp_allocator)
				flat, _ = strings.replace_all(flat, "\n", " ", context.temp_allocator)
				text^ = strings.concatenate({text^[:cur], flat, text^[cur:]})
				cur += len(flat)
			}
		}
		if cursor != nil { cursor^ = cur }
		return .none
	}
	if is_all_selected(app) {
		if key_hit(rl.KeyboardKey.BACKSPACE) || key_hit(rl.KeyboardKey.DELETE) {
			text^ = ""
			g_select_all = false
			if cursor != nil { cursor^ = 0 }
			return .none
		}
		if key_hit(rl.KeyboardKey.LEFT) || rl.IsKeyPressed(rl.KeyboardKey.HOME) {
			g_select_all = false
			if cursor != nil { cursor^ = 0 }
			return .none
		}
		if key_hit(rl.KeyboardKey.RIGHT) || rl.IsKeyPressed(rl.KeyboardKey.END) {
			g_select_all = false
			if cursor != nil { cursor^ = len(text^) }
			return .none
		}
	}
	if key_hit(rl.KeyboardKey.BACKSPACE) {
		if cur > 0 {
			nc := prev_boundary(text^, cur)
			text^ = strings.concatenate({text^[:nc], text^[cur:]})
			cur = nc
		}
	} else if key_hit(rl.KeyboardKey.DELETE) {
		if cur < len(text^) {
			nb := next_boundary(text^, cur)
			text^ = strings.concatenate({text^[:cur], text^[nb:]})
		}
	} else if key_hit(rl.KeyboardKey.LEFT) {
		cur = prev_boundary(text^, cur)
	} else if key_hit(rl.KeyboardKey.RIGHT) {
		cur = next_boundary(text^, cur)
	} else if rl.IsKeyPressed(rl.KeyboardKey.HOME) {
		cur = 0
	} else if rl.IsKeyPressed(rl.KeyboardKey.END) {
		cur = len(text^)
	} else if key_hit(rl.KeyboardKey.UP) && which == .palette {
		app.palette_idx = max(0, app.palette_idx - 1)
	} else if key_hit(rl.KeyboardKey.DOWN) && which == .palette {
		app.palette_idx += 1
	} else if key_hit(rl.KeyboardKey.UP) && which == .find_input {
		find_step(app, -1)
	} else {
		// consume queued runes (unless a Ctrl combo is being held)
		if !ctrl_down() {
			for {
				c := rl.GetCharPressed()
				if c == 0 {
					break
				}
				if c == '\n' || c == '\r' {
					continue
				}
				b := strings.builder_make(context.temp_allocator)
				strings.write_rune(&b, c)
				s := strings.to_string(b)
				if is_all_selected(app) {
					text^ = ""
					cur = 0
					g_select_all = false
				}
				text^ = strings.concatenate({text^[:cur], s, text^[cur:]})
				cur += len(s)
			}
		}
	}
	if cursor != nil {
		cursor^ = cur
	}
	return .none
}
