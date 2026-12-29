package ui

// Conversation view + composer (locode main.tsx / ChatEnhancements.tsx and
// opencode's composer, adapted to raylib):
// - user bubbles (click to reload into composer), assistant markdown-lite,
//   collapsible reasoning, grouped Agent Activity timeline with per-step
//   expandable output.
// - multiline composer: Enter send / Shift+Enter newline, Up/Down history,
//   @file and /slash mention popovers, prompt queue while busy, Stop.

import rl "vendor:raylib"
import "core:fmt"
import "core:math"
import "core:strings"

CHAT_FONT :: 16
CODE_FONT :: 14

// ---------- message layout cache ----------

row_height :: proc(style: Row_Style) -> int {
	switch style {
	case .heading: return 30
	case .code: return 20
	case .normal, .dim, .bullet: return 23
	}
	return 23
}

row_font :: proc(style: Row_Style) -> f32 {
	switch style {
	case .heading: return 20
	case .code: return CODE_FONT
	case .normal, .dim, .bullet: return CHAT_FONT
	}
	return CHAT_FONT
}

build_cache :: proc(msg: ^Message, width: int) {
	for row in msg.cache_rows {
		retire(row.text)
	}
	clear(&msg.cache_rows)
	msg.cache_w = width
	if width <= 0 {
		return
	}
	in_fence := false
	for raw_line in logical_lines(msg.text) {
		line := raw_line
		if strings.has_prefix(line, "```") {
			in_fence = !in_fence
			continue
		}
		if in_fence {
			for r in wrap_line(line, f32(width), CODE_FONT, true) {
				append(&msg.cache_rows, Cache_Row{text = strings.clone(r), style = .code})
			}
			continue
		}
		style: Row_Style = .normal
		body := line
		indent := ""
		if strings.has_prefix(line, "## ") {
			style = .heading
			body = line[3:]
		} else if strings.has_prefix(line, "# ") {
			style = .heading
			body = line[2:]
		} else if strings.has_prefix(line, "- ") || strings.has_prefix(line, "* ") {
			style = .bullet
			body = line[2:]
			indent = "• "
		} else if strings.has_prefix(line, "> ") {
			style = .dim
			body = line[2:]
		}
		if msg.kind == .reasoning || msg.kind == .notice {
			if style == .normal {
				style = .dim
			}
		}
		for r in wrap_line(strip_md_inline(body), f32(width), row_font(style), false, indent) {
			append(&msg.cache_rows, Cache_Row{text = strings.clone(r), style = style})
		}
	}
	if len(msg.cache_rows) == 0 {
		append(&msg.cache_rows, Cache_Row{text = "", style = .normal})
	}
}

msg_height :: proc(msg: ^Message, width: int) -> int {
	switch msg.kind {
	case .activity:
		h := 40
		if msg.expanded {
			h += 4
			for st in msg.steps {
				h += 26
				if st.expanded && st.done {
					h += step_output_rows(st, width - 70) * 17 + 14
				}
			}
			h += 6
		}
		return h
	case .reasoning:
		h := 32
		if msg.expanded {
			ensure_cache(msg, width - 44)
			for r in msg.cache_rows {
				h += row_height(r.style)
			}
			h += 8
		}
		return h
	case .user:
		bw := user_bubble_w(width)
		ensure_cache(msg, bw - 28)
		h := 16
		for r in msg.cache_rows {
			h += row_height(r.style)
		}
		return h
	case .assistant:
		ensure_cache(msg, width - 28)
		h := 0
		for r in msg.cache_rows {
			h += row_height(r.style)
		}
		return h + 14
	case .notice:
		ensure_cache(msg, width - 14)
		h := 0
		for r in msg.cache_rows {
			h += row_height(r.style)
		}
		return h + 14
	}
	return 20
}

ensure_cache :: proc(msg: ^Message, width: int) {
	if msg.cache_w != width {
		build_cache(msg, width)
	}
}

user_bubble_w :: proc(inner_w: int) -> int {
	w := int(f32(inner_w) * 0.82)
	if w < 160 {
		w = min(inner_w, 160)
	}
	return w
}

step_output_rows :: proc(st: Step, width: int) -> int {
	if width <= 0 || len(st.output) == 0 {
		return 1
	}
	out := st.output
	if len(out) > 6000 {
		out = out[:6000]
	}
	n := 0
	for line in logical_lines(out) {
		rows := wrap_line(line, f32(width), 12, true)
		n += len(rows)
		if n > 80 {
			return 81
		}
	}
	return max(1, n)
}

MESSAGE_GAP :: 14

draw_chat :: proc(app: ^App, x, y, w, h: int) {
	th := g_theme
	s := cur_session(app)
	mx, my := mouse_xy()
	// Centred reading column (locode/opencode cap their chat width too).
	inner_w := min(w - 36, 920)
	inner_x := x + (w - inner_w) / 2
	if s == nil || len(s.messages) == 0 {
		draw_chat_empty(app, inner_x, y + 14, inner_w)
		return
	}
	// total height
	total := 0
	for mi in 0..<len(s.messages) {
		total += msg_height(&s.messages[mi], inner_w) + MESSAGE_GAP
	}
	wheel := rl.GetMouseWheelMove()
	hover := in_rect(mx, my, f32(x), f32(y), f32(w), f32(h))
	if hover && wheel != 0 {
		app.chat_stick = false
		app.chat_scroll -= wheel * 52
	}
	max_scroll := max(0, total - h)
	if app.chat_stick {
		app.chat_scroll = f32(max_scroll)
	}
	app.chat_scroll = clampf(app.chat_scroll, 0, f32(max_scroll))
	if hover && wheel > 0 && app.chat_scroll >= f32(max_scroll) - 1 {
		app.chat_stick = true
	}

	rl.BeginScissorMode(ci(x), ci(y), ci(w), ci(h))
	cy := y - int(app.chat_scroll) + 6
	for mi in 0..<len(s.messages) {
		msg := &s.messages[mi]
		mh := msg_height(msg, inner_w)
		if cy + mh >= y && cy <= y + h {
			draw_message(app, msg, mi, inner_x, cy, inner_w)
		}
		cy += mh + MESSAGE_GAP
	}
	if is_busy(app) {
		// live status pill at the bottom of the transcript
		st := len(app.status_text) > 0 ? app.status_text : "Running…"
		st = fit_text(st, f32(max(40, inner_w - 70)), 13)
		pw := min(f32(int(text_w(st, 13)) + 50), f32(inner_w))
		px := f32(inner_x) + (f32(inner_w) - pw) / 2
		py := f32(y + h) - 36
		fill_round(px, py, pw, 28, 14, th.panel)
		stroke_round(px, py, pw, 28, 14, 1, th.border_strong)
		draw_spinner(px + 18, py + 14, 6, th.accent2, 1.8)
		draw_text(st, int(px + 32), int(py + 14 - text_h(st, 13) / 2), 13, th.fg_dim)
	}
	rl.EndScissorMode()

	if !app.chat_stick && app.chat_scroll < f32(max_scroll) - 1 {
		if ed_button_icon("Latest", .arrow_down, x + w / 2 - 48, y + h - 38, 96, 28, true, primary = true) {
			app.chat_stick = true
		}
	}

	// slim floating scrollbar
	if total > h {
		sb_x := f32(x + w - 9)
		thumb_h := max(28, f32(h) * f32(h) / f32(total))
		thumb_y := f32(y) + (app.chat_scroll / f32(total)) * (f32(h) - thumb_h)
		fill_round(sb_x, thumb_y, 4, thumb_h, 2, th.scrollbar)
	}
}

@(private)
draw_hint_row :: proc(hl: [][2]string, cx, sy: int) {
	th := g_theme
	total_w := 0
	for hp in hl {
		total_w += keycap(hp[0], -1, 0, 20, 10) + 5 + int(text_w(hp[1], 12)) + 16
	}
	total_w -= 16
	hx := cx - total_w / 2
	for hp in hl {
		kw := keycap(hp[0], hx, sy, 20, 10)
		draw_text(hp[1], hx + kw + 5, sy + 2, 12, th.muted)
		hx += kw + 5 + int(text_w(hp[1], 12)) + 16
	}
}

draw_chat_empty :: proc(app: ^App, x, y, w: int) {
	th := g_theme
	cx := x + w / 2
	cf := f32(cx)
	// brand tile
	tile := f32(46)
	fill_round(cf - tile / 2, f32(y), tile, tile, 13, th.accent)
	draw_text_c("Y", cf, f32(y) + tile / 2, 23, th.on_accent)
	// title + subtitle
	draw_text_c("Yggdrasil", cf, f32(y) + 76, 28, th.fg)
	sub := "Local-first coding agent — ask anything about this workspace."
	draw_text_c(sub, cf, f32(y) + 109, 15, th.muted)
	// provider · model pill
	mlabel := fmt.tprintf("%s · %s", app.provider_name, app.model)
	mw := int(text_w(mlabel, 12)) + 34
	mx0 := cx - mw / 2
	fill_round(f32(mx0), f32(y + 132), f32(mw), 24, 12, th.panel2)
	stroke_round(f32(mx0), f32(y + 132), f32(mw), 24, 12, 1, th.border)
	draw_icon(.sparkle, f32(mx0 + 15), f32(y + 144), 10, th.accent2)
	draw_text(mlabel, mx0 + 25, y + 132 + int((24 - text_h(mlabel, 12)) / 2), 12, th.fg_dim)

	// suggestion cards (2-column grid, click loads into composer)
	suggestions := []string{
		"Explain this codebase and how the main parts fit together",
		"Fix the failing tests in this project",
		"Review my recent changes for bugs",
		"Write tests for the most important module",
	}
	mx, my := mouse_xy()
	gap := 10
	col_w := (w - gap) / 2
	sy := y + 176
	for rowi in 0..<2 {
		row_texts: [2][dynamic]string
		row_n: [2]int
		card_h := 44
		for coli in 0..<2 {
			row_texts[coli] = wrap_line(suggestions[rowi * 2 + coli], f32(col_w - 46), 14, false)
			row_n[coli] = min(len(row_texts[coli]), 2)
			card_h = max(card_h, row_n[coli] * 20 + 24)
		}
		for coli in 0..<2 {
			sug := suggestions[rowi * 2 + coli]
			px := x + coli * (col_w + gap)
			hover := in_rect(mx, my, f32(px), f32(sy), f32(col_w), f32(card_h))
			fill_round(f32(px), f32(sy), f32(col_w), f32(card_h), 11, hover ? th.panel2 : th.panel)
			stroke_round(f32(px), f32(sy), f32(col_w), f32(card_h), 11, 1, hover ? th.accent : th.border)
			if hover { pointer_cursor() }
			draw_icon(.sparkle, f32(px + 20), f32(sy) + 21, 12, hover ? th.accent2 : th.muted)
			for ri in 0..<row_n[coli] {
				draw_text(row_texts[coli][ri], px + 36, sy + 12 + ri * 20, 14, hover ? th.fg : th.fg_dim)
			}
			draw_icon(.chevron_right, f32(px + col_w - 18), f32(sy) + f32(card_h) / 2, 12, hover ? th.accent2 : with_alpha(th.muted, 150))
			if hover && clicked() {
				composer_insert(app, sug)
				app.focus = .composer
				return
			}
		}
		sy += card_h + gap
	}
	// hint rows (keycap + label pairs, centred per line)
	hl1 := [4][2]string{{"Enter", "send"}, {"Shift+Enter", "new line"}, {"@file", "attach"}, {"/help", "commands"}}
	hl2 := [2][2]string{{"Ctrl+Shift+P", "command palette"}, {"Ctrl+G / Ctrl+F", "editor go-to-line / find"}}
	sy += 8
	draw_hint_row(hl1[:], cx, sy)
	draw_hint_row(hl2[:], cx, sy + 26)
}

draw_message :: proc(app: ^App, msg: ^Message, idx: int, x, y, w: int) {
	th := g_theme
	mx, my := mouse_xy()
	switch msg.kind {
	case .user:
		bw := user_bubble_w(w)
		bx := x + w - bw
		bh := msg_height(msg, w)
		ensure_cache(msg, bw - 28)
		fill_round(f32(bx), f32(y), f32(bw), f32(bh), 13, th.user_bubble)
		stroke_round(f32(bx), f32(y), f32(bw), f32(bh), 13, 1, with_alpha(th.accent, 70))
		cy := y + 6
		for r in msg.cache_rows {
			col := th.fg
			if r.style == .code {
				col = th.syn_str
			} else if r.style == .dim {
				col = th.fg_dim
			} else if r.style == .heading {
				col = th.accent2
			}
			draw_text(r.text, bx + 14, cy + 2, row_font(r.style), col, mono = r.style == .code)
			cy += row_height(r.style)
		}
		hover_bubble := in_rect(mx, my, f32(bx), f32(y), f32(bw), f32(bh))
		near_bubble := in_rect(mx, my, f32(bx - 40), f32(y), f32(bw + 40), f32(bh))
		if near_bubble {
			// Copy button floats just left of the bubble; checked before edit-load.
			if icon_button(.copy, bx - 36, y + 4, 30, 30, false, "Copy message", icon_size = 14) {
				cs, _ := strings.clone_to_cstring(msg.text, context.temp_allocator)
				rl.SetClipboardText(cs)
				toast(app, "Copied message to clipboard.")
				return
			}
		}
		if hover_bubble && clicked() && !is_busy(app) {
			app.composer = msg.text
			app.composer_cursor = len(msg.text)
			app.focus = .composer
			app.edit_from_idx = idx
			toast(app, "Loaded into composer — edit and press Enter to resend from here.")
		}
	case .assistant:
		ensure_cache(msg, w - 28)
		mh := msg_height(msg, w)
		cy := y
		i := 0
		rows := msg.cache_rows
		for i < len(rows) {
			r := rows[i]
			if r.style == .code {
				// contiguous fenced code -> rounded inset block
				j := i
				for j < len(rows) && rows[j].style == .code {
					j += 1
				}
				run_h := f32((j - i) * row_height(.code))
				fill_round(f32(x), f32(cy) - 3, f32(w), run_h + 6, 9, th.code_bg)
				stroke_round(f32(x), f32(cy) - 3, f32(w), run_h + 6, 9, 1, th.border)
				for k in i..<j {
					draw_text(rows[k].text, x + 14, cy + 2, CODE_FONT, th.syn_str, mono = true)
					cy += row_height(.code)
				}
				i = j
				continue
			}
			col := th.fg
			switch r.style {
			case .heading: col = th.accent2
			case .dim:     col = th.muted
			case .normal, .bullet, .code:
			}
			draw_text(r.text, x, cy + 2, row_font(r.style), col)
			cy += row_height(r.style)
			i += 1
		}
		// floating Copy pill on hover (top-right)
		if in_rect(mx, my, f32(x), f32(y), f32(w), f32(mh)) {
			cx2 := x + w - 68
			if hover_rect(f32(cx2), f32(y), 66, 24) {
				fill_round(f32(cx2), f32(y), 66, 24, 7, th.panel2)
				stroke_round(f32(cx2), f32(y), 66, 24, 7, 1, th.border_strong)
				draw_icon(.copy, f32(cx2 + 15), f32(y) + 12, 11, th.fg, th.panel2)
				draw_text("Copy", cx2 + 25, y + int(12 - text_h("Copy", 12) / 2), 12, th.fg)
				pointer_cursor()
				if clicked() {
					cs, _ := strings.clone_to_cstring(msg.text, context.temp_allocator)
					rl.SetClipboardText(cs)
					toast(app, "Copied message to clipboard.")
					return
				}
			}
		}
	case .reasoning:
		mh := msg_height(msg, w)
		hover_hdr := in_rect(mx, my, f32(x), f32(y), f32(w), 30)
		fill_round(f32(x), f32(y), f32(w), f32(mh), 10, th.panel)
		stroke_round(f32(x), f32(y), f32(w), f32(mh), 10, 1, hover_hdr ? th.border_strong : th.border)
		if hover_hdr { pointer_cursor() }
		draw_icon(msg.expanded ? .chevron_down : .chevron_right, f32(x + 17), f32(y) + 15, 11, th.purple)
		draw_text("Thought", x + 28, y + 6, 13, hover_hdr ? th.fg : th.purple)
		if hover_hdr && clicked() {
			msg.expanded = !msg.expanded
		}
		if msg.expanded {
			ensure_cache(msg, w - 44)
			cy := y + 30
			for r in msg.cache_rows {
				if r.style == .code {
					draw_text(r.text, x + 26, cy + 2, row_font(r.style), with_alpha(th.syn_str, 210), mono = true)
				} else {
					draw_text(r.text, x + 26, cy + 2, row_font(r.style), r.style == .heading ? th.fg_dim : th.muted)
				}
				cy += row_height(r.style)
			}
		}
	case .activity:
		draw_activity(app, msg, x, y, w)
	case .notice:
		ensure_cache(msg, w - 14)
		mh := msg_height(msg, w)
		is_err := strings.has_prefix(msg.text, "x ")
		// callout rail
		fill_round(f32(x + 2), f32(y) + 4, 3, f32(max(4, mh - 12)), 1.5, is_err ? with_alpha(th.err, 170) : th.border_strong)
		cy := y
		for r in msg.cache_rows {
			if r.style == .code {
				draw_text(r.text, x + 16, cy + 2, CODE_FONT, th.syn_str, mono = true)
			} else {
				draw_text(r.text, x + 14, cy + 2, CHAT_FONT, is_err ? th.err : th.muted)
			}
			cy += row_height(r.style)
		}
	}
}

draw_activity :: proc(app: ^App, msg: ^Message, x, y, w: int) {
	th := g_theme
	mx, my := mouse_xy()
	mh := msg_height(msg, w)
	done_count := 0
	for st in msg.steps {
		if st.done { done_count += 1 }
	}
	all_done := done_count == len(msg.steps)
	// card
	fill_round(f32(x), f32(y), f32(w), f32(mh), 11, th.panel)
	stroke_round(f32(x), f32(y), f32(w), f32(mh), 11, 1, th.border)
	// header row
	hover_hdr := in_rect(mx, my, f32(x), f32(y), f32(w), 40)
	if hover_hdr { pointer_cursor() }
	draw_icon(msg.expanded ? .chevron_down : .chevron_right, f32(x + 17), f32(y) + 20, 11, th.accent2)
	draw_text("Agent activity", x + 28, y + 11, 13, hover_hdr ? th.fg : th.fg_dim)
	// step-count pill on the right
	plabel := fmt.tprintf("%d/%d steps", done_count, len(msg.steps))
	pw := int(text_w(plabel, 11)) + 18
	px := x + w - 14 - pw
	fill_round(f32(px), f32(y) + 9, f32(pw), 22, 11, all_done ? with_alpha(th.ok, 34) : th.panel2)
	draw_text_c(plabel, f32(px) + f32(pw) / 2, f32(y) + 20, 11, all_done ? th.ok : th.muted)
	if !all_done {
		draw_spinner(f32(px) - 14, f32(y) + 20, 6, th.accent2, 1.8)
	}
	if hover_hdr && clicked() {
		msg.expanded = !msg.expanded
	}
	if !msg.expanded {
		return
	}
	cy := y + 44
	for si in 0..<len(msg.steps) {
		st := &msg.steps[si]
		row_hover := in_rect(mx, my, f32(x + 8), f32(cy), f32(w - 16), 26)
		if row_hover {
			fill_round(f32(x + 8), f32(cy), f32(w - 16), 26, 7, th.hover)
			pointer_cursor()
		}
		// status glyph
		iy := f32(cy) + 13
		if !st.done {
			draw_spinner(f32(x + 24), iy, 6, th.accent2, 1.8)
		} else if st.is_error {
			rl.DrawCircleV(rl.Vector2{f32(x + 24), iy}, 8, with_alpha(th.err, 36))
			draw_icon(.x, f32(x + 24), iy, 9, th.err)
		} else {
			rl.DrawCircleV(rl.Vector2{f32(x + 24), iy}, 8, with_alpha(th.ok, 34))
			draw_icon(.check, f32(x + 24), iy, 9, th.ok)
		}
		label := st.tool_name
		if len(st.args_text) > 0 {
			label = fmt.tprintf("%s(%s)", st.tool_name, st.args_text)
		}
		dur := st.done ? fmt.tprintf("%dms", st.duration_ms) : ""
		dur_w := len(dur) > 0 ? int(text_w(dur, 11, true)) + 12 : 0
		maxw := f32(max(60, w - 52 - dur_w - 24))
		label = fit_text(label, maxw, 13, mono = true)
		lcol := th.fg_dim
		if st.is_error && st.done {
			lcol = th.err
		}
		draw_text(label, x + 40, cy + int((26 - text_h(label, 13, true)) / 2), 13, lcol, mono = true)
		if len(dur) > 0 {
			draw_text(dur, x + w - 16 - int(text_w(dur, 11, true)), cy + int((26 - text_h(dur, 11, true)) / 2), 11, th.muted, mono = true)
		}
		if row_hover && clicked() {
			st.expanded = !st.expanded
		}
		cy += 26
		if st.expanded && st.done {
			out := st.output
			if len(strings.trim_space(out)) == 0 {
				out = "(no output)"
			}
			if len(out) > 6000 {
				out = strings.concatenate({out[:6000], "\n… (truncated)"}, context.temp_allocator)
			}
			rows_n := step_output_rows(st^, w - 70)
			blk_h := rows_n * 17 + 10
			fill_round(f32(x + 38), f32(cy + 2), f32(w - 54), f32(blk_h), 8, th.code_bg)
			stroke_round(f32(x + 38), f32(cy + 2), f32(w - 54), f32(blk_h), 8, 1, th.border)
			oy := cy + 8
			shown := 0
			for line in logical_lines(out) {
				for r in wrap_line(line, f32(w - 70), 12, true) {
					draw_text(r, x + 48, oy, 12, st.is_error ? th.err : th.fg_dim, mono = true)
					oy += 17
					shown += 1
					if shown > 85 { break }
				}
				if shown > 85 { break }
			}
			cy += rows_n * 17 + 14
		}
	}
}

// ---------- composer ----------

COMP_FONT :: 16

Slash_Item :: struct {
	name: string,
	desc: string,
}

SLASH_ITEMS := []Slash_Item{
	{"/new", "start a new chat"},
	{"/help", "show slash commands"},
	{"/auto", "toggle auto-approve"},
	{"/model", "switch model"},
	{"/models", "list served models"},
	{"/regen", "regenerate last reply"},
	{"/export", "export chat to markdown"},
	{"/provider", "switch provider"},
	{"/key", "set API key"},
	{"/context", "set context window"},
	{"/undo", "roll back last turn"},
	{"/diff", "git diff / changes panel"},
	{"/verify", "run tests/linters"},
	{"/stats", "session stats"},
	{"/tools", "list tools"},
	{"/memory", "project memory"},
	{"/hardware", "platform info"},
	{"/mcp", "MCP servers"},
	{"/journal", "replay run journal"},
	{"/diagnostics", "write diagnostics bundle"},
	{"/repomap", "workspace symbol map"},
	{"/engine", "assess local engines"},
	{"/autotune", "rank llama configs for a GGUF"},
	{"/clear", "clear conversation"},
	{"/exit", "quit"},
}

// Wrapped visual rows of the composer: byte ranges [start, end).
composer_rows :: proc(app: ^App, inner_w: int) -> [dynamic][2]int {
	rows := make([dynamic][2]int, context.temp_allocator)
	text := app.composer
	maxw := f32(inner_w)
	pos := 0
	for pos <= len(text) {
		// logical line range
		eol := pos
		for eol < len(text) && text[eol] != '\n' {
			eol += 1
		}
		line := text[pos:eol]
		if text_w(line, COMP_FONT) <= maxw || len(line) == 0 {
			append(&rows, [2]int{pos, eol})
		} else {
			// greedy word wrap with byte ranges
			row_start := pos
			i := pos
			cur_w: f32 = 0
			for i < eol {
				// word range
				ws := i
				for i < eol && text[i] != ' ' {
					i += 1
				}
				word := text[ws:i]
				ww := text_w(word, COMP_FONT)
				sep: f32 = 0
				if i > ws && cur_w > 0 {
					sep = text_w(" ", COMP_FONT)
				}
				if cur_w > 0 && cur_w + sep + ww > maxw {
					append(&rows, [2]int{row_start, ws})
					row_start = ws
					cur_w = ww
				} else {
					if ww > maxw && cur_w == 0 {
						// hard-break the word by runes
						j := ws
						for j < i {
							nb := next_boundary(text, j)
							if text_w(text[ws:nb], COMP_FONT) > maxw {
								append(&rows, [2]int{row_start, j})
								row_start = j
								ws = j
							}
							j = nb
						}
						cur_w = text_w(text[row_start:i], COMP_FONT)
					} else {
						cur_w += sep + ww
					}
				}
				// skip spaces (they belong to the gap between rows)
				for i < eol && text[i] == ' ' {
					i += 1
				}
				if i >= eol {
					append(&rows, [2]int{row_start, eol})
				}
			}
			if len(line) > 0 && (len(rows) == 0 || rows[len(rows) - 1][1] != eol) && row_start < eol {
				// trailing row already appended above in most paths; safety net
				if i >= eol && (len(rows) == 0 || rows[len(rows) - 1][0] != row_start) {
					append(&rows, [2]int{row_start, eol})
				}
			}
		}
		if eol >= len(text) {
			break
		}
		pos = eol + 1
	}
	if len(rows) == 0 {
		append(&rows, [2]int{0, 0})
	}
	return rows
}

composer_height :: proc(app: ^App, inner_w: int) -> int {
	rows := composer_rows(app, inner_w - 24)
	n := len(rows)
	h := n * int(line_h(COMP_FONT)) + 44
	if h < 72 { h = 72 }
	if h > 190 { h = 190 }
	return h
}

composer_insert :: proc(app: ^App, s: string) {
	cur := app.composer_cursor
	cur = clampi(cur, 0, len(app.composer))
	app.composer = strings.concatenate({app.composer[:cur], s, app.composer[cur:]})
	app.composer_cursor = cur + len(s)
	update_mention(app)
}

cursor_row_of :: proc(rows: [dynamic][2]int, cursor: int) -> int {
	for r, i in rows {
		if cursor >= r[0] && cursor <= r[1] {
			return i
		}
	}
	return len(rows) - 1
}

update_mention :: proc(app: ^App) {
	text := app.composer
	cur := clampi(app.composer_cursor, 0, len(text))
	if app.mention_dismissed_at == cur {
		app.mention_kind = 0
		return
	}
	// @ trigger: last '@' before cursor with only non-newline text after it
	kind := 0
	start := -1
	for i := cur - 1; i >= 0; i -= 1 {
		c := text[i]
		if c == '\n' {
			break
		}
		if c == ' ' || c == '\t' {
			break
		}
		if c == '@' {
			if i == 0 || text[i - 1] == ' ' || text[i - 1] == '\n' || text[i - 1] == '\t' || text[i - 1] == '(' {
				kind = 1
				start = i
			}
			break
		}
	}
	if kind == 0 {
		// / trigger at a word start (start of text or after whitespace)
		for i := cur - 1; i >= 0; i -= 1 {
			c := text[i]
			if c == '\n' || c == ' ' || c == '\t' {
				break
			}
			if c == '/' && (i == 0 || text[i - 1] == ' ' || text[i - 1] == '\n' || text[i - 1] == '\t') {
				kind = 2
				start = i
				break
			}
		}
	}
	if kind != app.mention_kind || start != app.mention_start {
		app.mention_idx = 0
	}
	app.mention_kind = kind
	app.mention_start = start
}

mention_query :: proc(app: ^App) -> string {
	if app.mention_kind == 0 || app.mention_start < 0 {
		return ""
	}
	return app.composer[app.mention_start + 1:app.composer_cursor]
}

Mention_Scored :: struct {
	s: int,
	p: string,
}

mention_items :: proc(app: ^App) -> [dynamic]string {
	items := make([dynamic]string, context.temp_allocator)
	q := mention_query(app)
	if app.mention_kind == 1 {
		best := make([dynamic]Mention_Scored, context.temp_allocator)
		for f in app.flat_files {
			sc := fuzzy_score(f, q)
			if sc >= 0 {
				append(&best, Mention_Scored{sc, f})
			}
		}
		// simple selection of top 8 by score (insertion into sorted small list)
		top := make([dynamic]Mention_Scored, context.temp_allocator)
		for b in best {
			inserted := false
			for ti in 0..<len(top) {
				if b.s > top[ti].s {
					inject_at(&top, ti, b)
					inserted = true
					break
				}
			}
			if !inserted {
				append(&top, b)
			}
			if len(top) > 8 {
				pop(&top)
			}
		}
		for t in top {
			append(&items, t.p)
		}
	} else if app.mention_kind == 2 {
		for it in SLASH_ITEMS {
			if len(q) == 0 || strings.contains(strings.to_lower(it.name, context.temp_allocator), strings.to_lower(q, context.temp_allocator)) {
				append(&items, it.name)
			}
		}
		if len(items) > 10 {
			resize(&items, 10)
		}
	}
	return items
}

apply_mention :: proc(app: ^App) -> bool {
	if app.mention_kind == 0 || app.mention_start < 0 {
		return false
	}
	it := mention_items(app)
	if len(it) == 0 {
		return false
	}
	idx := clampi(app.mention_idx, 0, len(it) - 1)
	choice := it[idx]
	repl := app.mention_kind == 1 ? strings.concatenate({"@\"", choice, "\" "}) : strings.concatenate({choice, " "})
	cur := app.composer_cursor
	app.composer = strings.concatenate({app.composer[:app.mention_start], repl, app.composer[cur:]})
	app.composer_cursor = app.mention_start + len(repl)
	app.mention_kind = 0
	app.mention_dismissed_at = -1
	return true
}

draw_mention_popover :: proc(app: ^App, x, y_top, w: int) {
	items := mention_items(app)
	if len(items) == 0 || app.mention_kind == 0 {
		return
	}
	row_h := 30
	max_show := min(len(items), 8)
	pop_h := max_show * row_h + 12
	py := y_top - pop_h - 8
	th := g_theme
	mx, my := mouse_xy()
	soft_shadow(f32(x), f32(py), f32(w), f32(pop_h), 12, 16, th.shadow, 6)
	fill_round(f32(x), f32(py), f32(w), f32(pop_h), 12, th.panel)
	stroke_round(f32(x), f32(py), f32(w), f32(pop_h), 12, 1, th.border_strong)
	for i in 0..<max_show {
		ry := py + 6 + i * row_h
		sel := i == app.mention_idx
		hov := in_rect(mx, my, f32(x + 6), f32(ry), f32(w - 12), f32(row_h - 2))
		if sel {
			fill_round(f32(x + 6), f32(ry), f32(w - 12), f32(row_h - 2), 8, th.accent_soft)
		} else if hov {
			fill_round(f32(x + 6), f32(ry), f32(w - 12), f32(row_h - 2), 8, th.hover)
		}
		if hov { pointer_cursor() }
		label := items[i]
		icy := f32(ry) + f32(row_h - 2) / 2
		if app.mention_kind == 2 {
			draw_icon(.sparkle, f32(x + 20), icy, 11, sel ? th.accent2 : th.muted)
			for it in SLASH_ITEMS {
				if it.name == label {
					draw_text(it.name, x + 34, ry + int((f32(row_h - 2) - text_h(it.name, 14)) / 2), 14, sel ? th.accent2 : th.fg)
					draw_text(fit_text(it.desc, f32(w - 150), 13), x + 128, ry + int((f32(row_h - 2) - text_h(it.desc, 13)) / 2), 13, th.muted)
					break
				}
			}
		} else {
			draw_icon(.file, f32(x + 20), icy, 12, sel ? th.accent2 : th.muted)
			draw_text(fit_text(label, f32(w - 46), 13, true), x + 34, ry + int((f32(row_h - 2) - text_h(label, 13, true)) / 2), 13, sel ? th.fg : th.fg_dim, mono = true)
		}
		if hov && clicked() {
			app.mention_idx = i
			apply_mention(app)
		}
	}
}

draw_composer :: proc(app: ^App, x, y, w, h: int) {
	th := g_theme
	mx, my := mouse_xy()
	inner_w := w - 24
	rows := composer_rows(app, inner_w)
	focused := app.focus == .composer
	// elevated rounded card with an accent focus ring
	soft_shadow(f32(x), f32(y) + 3, f32(w), f32(h), 14, 12, th.shadow, 4)
	fill_round(f32(x), f32(y), f32(w), f32(h), 14, focused ? mix_color(th.panel, th.accent, 0.03) : th.panel)
	stroke_round(f32(x), f32(y), f32(w), f32(h), 14, focused ? 1.5 : 1, focused ? th.accent : th.border_strong)
	// text (scroll so cursor row visible)
	lh := int(line_h(COMP_FONT))
	max_rows := (h - 44) / lh
	if max_rows < 1 { max_rows = 1 }
	cur_row := cursor_row_of(rows, app.composer_cursor)
	first := 0
	if cur_row >= max_rows {
		first = cur_row - max_rows + 1
	}
	rl.BeginScissorMode(ci(x + 2), ci(y + 2), ci(w - 4), ci(h - 42))
	cy := y + 11
	if len(app.composer) == 0 {
		draw_text("Ask Yggdrasil…  (@file  /command)", x + 14, cy, COMP_FONT, th.muted)
	}
	for ri in first..<len(rows) {
		if ri >= first + max_rows {
			break
		}
		r := rows[ri]
		seg := app.composer[r[0]:r[1]]
		field_highlight(app, .composer, x + 14, cy, seg, COMP_FONT)
		draw_text(seg, x + 14, cy, COMP_FONT, th.fg)
		cy += lh
	}
	// caret
	if focused && int(rl.GetTime() * 2) % 2 == 0 && cur_row >= first && cur_row < first + max_rows {
		r := rows[cur_row]
		before := app.composer[r[0]:app.composer_cursor]
		cx := x + 14 + int(text_w(before, COMP_FONT))
		cyy := y + 11 + (cur_row - first) * lh
		rl.DrawLineEx(rl.Vector2{f32(cx), f32(cyy + 2)}, rl.Vector2{f32(cx), f32(cyy + lh - 3)}, 1.6, th.accent2)
	}
	rl.EndScissorMode()
	if clicked() && in_rect(mx, my, f32(x), f32(y), f32(w), f32(h - 36)) {
		app.focus = .composer
		// place cursor near click (row by y, col by x measure — approximate)
		lh2 := int(line_h(COMP_FONT))
		ri := first + int((my - f32(y + 11)) / f32(lh2))
		ri = clampi(ri, 0, len(rows) - 1)
		r := rows[ri]
		seg := app.composer[r[0]:r[1]]
		target_x := mx - f32(x + 14)
		colb := r[1]
		for bi := r[0]; bi < r[1]; {
			nb := next_boundary(app.composer, bi)
			if text_w(app.composer[r[0]:nb], COMP_FONT) > target_x {
				colb = bi
				break
			}
			bi = nb
			colb = bi
		}
		_ = seg
		app.composer_cursor = colb
		update_mention(app)
	}
	// bottom row: model + auto pills left, attach / stop / send right
	by := y + h - 36
	bh := 26
	badge := fmt.tprintf("%s · %s", app.provider_name, app.model)
	badge = fit_text(badge, f32(w / 2 - 70), 12)
	bw := int(text_w(badge, 12)) + 34
	bx0 := x + 12
	bhov := hover_rect(f32(bx0), f32(by), f32(bw), f32(bh))
	fill_round(f32(bx0), f32(by), f32(bw), f32(bh), 8, bhov ? th.hover : th.panel2)
	if bhov { stroke_round(f32(bx0), f32(by), f32(bw), f32(bh), 8, 1, th.border_strong) }
	draw_icon(.cube, f32(bx0 + 15), f32(by) + f32(bh) / 2, 12, bhov ? th.accent2 : th.muted)
	draw_text(badge, bx0 + 26, by + int((f32(bh) - text_h(badge, 12)) / 2), 12, bhov ? th.fg : th.fg_dim)
	if bhov {
		pointer_cursor()
		set_tooltip("Change model")
		if clicked() {
			open_prompt(app, "Model name", app.model, .set_model, "")
		}
	}
	auto_label := app.auto_approve ? "Auto on" : "Ask first"
	aw := int(text_w(auto_label, 12)) + 30
	ax := bx0 + bw + 6
	ahov := hover_rect(f32(ax), f32(by), f32(aw), f32(bh))
	// pill with a status dot: accent fill when auto-approve is on
	if app.auto_approve {
		fill_round(f32(ax), f32(by), f32(aw), f32(bh), 8, ahov ? th.accent_hover : th.accent)
		draw_icon(.dot, f32(ax + 13), f32(by) + f32(bh) / 2, 7, th.on_accent)
		draw_text(auto_label, ax + 21, by + int((f32(bh) - text_h(auto_label, 12)) / 2), 12, th.on_accent)
	} else {
		fill_round(f32(ax), f32(by), f32(aw), f32(bh), 8, ahov ? th.hover : th.panel2)
		if ahov { stroke_round(f32(ax), f32(by), f32(aw), f32(bh), 8, 1, th.border_strong) }
		draw_icon(.dot, f32(ax + 13), f32(by) + f32(bh) / 2, 7, ahov ? th.warn : th.muted)
		draw_text(auto_label, ax + 21, by + int((f32(bh) - text_h(auto_label, 12)) / 2), 12, ahov ? th.fg : th.fg_dim)
	}
	if ahov {
		pointer_cursor()
		set_tooltip(app.auto_approve ? "Auto-approve is on — click to ask first" : "Ask before each tool call — click to auto-approve")
		if clicked() {
			apply_auto(app, !app.auto_approve)
		}
	}
	// attach (@) button: inserts "@" and opens the mention popover
	attach_x := ax + aw + 6
	if ghost_button("@", attach_x, by, 28, bh, app.mention_kind == 1) {
		composer_insert(app, "@")
		app.focus = .composer
	}
	if hover_rect(f32(attach_x), f32(by), 28, f32(bh)) {
		set_tooltip("Attach a file  (@)")
	}
	busy := is_busy(app)
	// Send / Queue button
	send_label := busy ? "Queue" : "Send"
	sw := 92
	sx := x + w - 12 - sw
	if ed_button_icon(send_label, .send, sx, by, sw, bh, true, primary = true) {
		composer_send(app)
	}
	if busy {
		if ed_button_icon("Stop", .stop, sx - 72, by, 66, bh, true) {
			request_cancel(app)
			toast(app, "Stop requested — takes effect between agent steps.")
		}
	}
}

composer_send :: proc(app: ^App) {
	if app.mention_kind != 0 && apply_mention(app) {
		return
	}
	text := strings.trim_space(app.composer)
	if len(text) == 0 {
		return
	}
	app.composer = ""
	app.composer_cursor = 0
	app.composer_draft = ""
	app.hist_idx = -1
	app.mention_kind = 0
	app.mention_dismissed_at = -1
	app.focus = .composer
	edit_idx := app.edit_from_idx
	app.edit_from_idx = -1
	if strings.has_prefix(text, "/") {
		handle_slash(app, text)
		return
	}
	if is_busy(app) || !app.startup_ready {
		append(&app.queued, Queued_Prompt{id = app.next_queue_id, text = strings.clone(text)})
		app.next_queue_id += 1
		toast(app, !app.startup_ready ? "Queued — still starting up…" : "Queued — will run when the current turn finishes.")
		return
	}
	if edit_idx >= 0 {
		// Edit-and-resend: drop everything from the original message on.
		truncate_session_from(app, edit_idx)
	}
	submit_prompt_text(app, text)
}

composer_handle_keys :: proc(app: ^App, inner_w: int) {
	// Ctrl combos
	if ctrl_down() {
		if rl.IsKeyPressed(rl.KeyboardKey.A) {
			select_all(app)
			app.composer_cursor = len(app.composer)
			app.mention_kind = 0
			return
		}
		if is_all_selected(app) && len(app.composer) > 0 {
			cut := rl.IsKeyPressed(rl.KeyboardKey.X)
			if cut || rl.IsKeyPressed(rl.KeyboardKey.C) {
				copy_to_clipboard(app.composer)
				if cut {
					composer_replace_selection(app)
				}
				return
			}
		}
		if rl.IsKeyPressed(rl.KeyboardKey.E) {
			cur := app.composer_cursor
			for cur < len(app.composer) && app.composer[cur] != '\n' {
				cur += 1
			}
			app.composer_cursor = cur
			g_select_all = false
			return
		}
		if rl.IsKeyPressed(rl.KeyboardKey.U) {
			app.composer = ""
			app.composer_cursor = 0
			app.mention_kind = 0
			return
		}
		if rl.IsKeyPressed(rl.KeyboardKey.V) {
			clip := rl.GetClipboardText()
			if clip != nil {
				composer_replace_selection(app)
				composer_insert(app, string(clip))
			}
			return
		}
		return
	}
	// Mention navigation first
	items := mention_items_if_active(app)
	if app.mention_kind != 0 && len(items) > 0 {
		if key_hit(rl.KeyboardKey.UP) {
			app.mention_idx = max(0, app.mention_idx - 1)
			return
		}
		if key_hit(rl.KeyboardKey.DOWN) {
			app.mention_idx = min(len(items) - 1, app.mention_idx + 1)
			return
		}
		if rl.IsKeyPressed(rl.KeyboardKey.ENTER) {
			apply_mention(app)
			return
		}
		if rl.IsKeyPressed(rl.KeyboardKey.ESCAPE) {
			app.mention_dismissed_at = app.composer_cursor
			app.mention_kind = 0
			return
		}
		if rl.IsKeyPressed(rl.KeyboardKey.TAB) {
			apply_mention(app)
			return
		}
	}
	if rl.IsKeyPressed(rl.KeyboardKey.ENTER) {
		if shift_down() {
			composer_replace_selection(app)
			composer_insert(app, "\n")
		} else {
			composer_send(app)
		}
		return
	}
	if is_all_selected(app) {
		if key_hit(rl.KeyboardKey.BACKSPACE) || key_hit(rl.KeyboardKey.DELETE) {
			composer_replace_selection(app)
			return
		}
		// moving the cursor drops the selection
		if key_hit(rl.KeyboardKey.LEFT) || rl.IsKeyPressed(rl.KeyboardKey.HOME) {
			app.composer_cursor = 0
			g_select_all = false
			return
		}
		if key_hit(rl.KeyboardKey.RIGHT) || rl.IsKeyPressed(rl.KeyboardKey.END) || key_hit(rl.KeyboardKey.UP) || key_hit(rl.KeyboardKey.DOWN) {
			app.composer_cursor = len(app.composer)
			g_select_all = false
			return
		}
	}
	rows := composer_rows(app, inner_w - 24)
	cur_row := cursor_row_of(rows, app.composer_cursor)
	if key_hit(rl.KeyboardKey.UP) {
		if cur_row > 0 {
			app.composer_cursor = move_row_cursor(app, rows, cur_row, -1)
			update_mention(app)
		} else if history_step(app, -1) {
			// replaced by history
		}
		return
	}
	if key_hit(rl.KeyboardKey.DOWN) {
		if cur_row + 1 < len(rows) {
			app.composer_cursor = move_row_cursor(app, rows, cur_row, 1)
			update_mention(app)
		} else {
			history_step(app, 1)
		}
		return
	}
	if key_hit(rl.KeyboardKey.LEFT) {
		app.composer_cursor = prev_boundary(app.composer, app.composer_cursor)
		update_mention(app)
		return
	}
	if key_hit(rl.KeyboardKey.RIGHT) {
		app.composer_cursor = next_boundary(app.composer, app.composer_cursor)
		update_mention(app)
		return
	}
	if rl.IsKeyPressed(rl.KeyboardKey.HOME) {
		cur := app.composer_cursor
		for cur > 0 && app.composer[cur - 1] != '\n' {
			cur -= 1
		}
		app.composer_cursor = cur
		return
	}
	if rl.IsKeyPressed(rl.KeyboardKey.END) {
		cur := app.composer_cursor
		for cur < len(app.composer) && app.composer[cur] != '\n' {
			cur += 1
		}
		app.composer_cursor = cur
		return
	}
	if key_hit(rl.KeyboardKey.BACKSPACE) {
		if app.composer_cursor > 0 {
			nc := prev_boundary(app.composer, app.composer_cursor)
			app.composer = strings.concatenate({app.composer[:nc], app.composer[app.composer_cursor:]})
			app.composer_cursor = nc
			app.hist_idx = -1
			update_mention(app)
		}
		return
	}
	if key_hit(rl.KeyboardKey.DELETE) {
		if app.composer_cursor < len(app.composer) {
			nb := next_boundary(app.composer, app.composer_cursor)
			app.composer = strings.concatenate({app.composer[:app.composer_cursor], app.composer[nb:]})
			update_mention(app)
		}
		return
	}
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
		composer_replace_selection(app)
		composer_insert(app, strings.to_string(b))
	}
}

composer_replace_selection :: proc(app: ^App) {
	if !is_all_selected(app) {
		return
	}
	g_select_all = false
	app.composer = ""
	app.composer_cursor = 0
	app.hist_idx = -1
	app.mention_kind = 0
}

mention_items_if_active :: proc(app: ^App) -> [dynamic]string {
	if app.mention_kind == 0 {
		return make([dynamic]string)
	}
	return mention_items(app)
}

move_row_cursor :: proc(app: ^App, rows: [dynamic][2]int, from: int, dir: int) -> int {
	if from < 0 || from >= len(rows) {
		return app.composer_cursor
	}
	target := from + dir
	if target < 0 || target >= len(rows) {
		return app.composer_cursor
	}
	src := rows[from]
	dst := rows[target]
	// rune column within source row
	col_runes := 0
	for bi := src[0]; bi < app.composer_cursor && bi < src[1]; {
		bi = next_boundary(app.composer, bi)
		col_runes += 1
	}
	pos := dst[0]
	for n := 0; n < col_runes && pos < dst[1]; n += 1 {
		pos = next_boundary(app.composer, pos)
	}
	return pos
}

history_step :: proc(app: ^App, dir: int) -> bool {
	if dir < 0 {
		if len(app.history) == 0 {
			return false
		}
		if app.hist_idx < 0 {
			app.composer_draft = app.composer
			app.hist_idx = len(app.history) - 1
		} else if app.hist_idx > 0 {
			app.hist_idx -= 1
		} else {
			return false
		}
		app.composer = app.history[app.hist_idx]
		app.composer_cursor = len(app.composer)
		update_mention(app)
		return true
	}
	// down
	if app.hist_idx < 0 {
		return false
	}
	if app.hist_idx + 1 < len(app.history) {
		app.hist_idx += 1
		app.composer = app.history[app.hist_idx]
	} else {
		app.hist_idx = -1
		app.composer = app.composer_draft
	}
	app.composer_cursor = len(app.composer)
	update_mention(app)
	return true
}

// ---------- question + queue + approval bars ----------

// Modal-ish card for the `question` tool: prompt text + free-text answer.
draw_question_bar :: proc(app: ^App, x, y, w, h: int, prompt: string) {
	th := g_theme
	soft_shadow(f32(x), f32(y), f32(w), f32(h), 12, 12, th.shadow, 4)
	fill_round(f32(x), f32(y), f32(w), f32(h), 12, th.panel)
	stroke_round(f32(x), f32(y), f32(w), f32(h), 12, 1, with_alpha(th.purple, 120))
	fill_round(f32(x + 1), f32(y + 12), 3, f32(h - 24), 1.5, th.purple)
	draw_icon(.info, f32(x + 24), f32(y + 17), 12, th.purple)
	draw_text("Question", x + 36, y + 9, 13, th.purple)
	draw_text_r("Enter answer · Esc dismiss", x + w - 16, y + 11, 11, th.muted)
	// prompt: first two logical lines, wrapped, clipped
	py := y + 30
	shown_rows := 0
	for line in logical_lines(prompt) {
		if shown_rows >= 2 {
			break
		}
		if len(strings.trim_space(line)) == 0 {
			continue
		}
		for r in wrap_line(line, f32(w - 36), 14, false) {
			if shown_rows >= 2 {
				break
			}
			shown := r
			draw_text(shown, x + 18, py, 14, th.fg)
			py += 19
			shown_rows += 1
		}
	}
	// answer input
	iy := y + h - 34
	ix, iw, ih := x + 14, w - 28, 26
	fill_round(f32(ix), f32(iy), f32(iw), f32(ih), 8, th.input_bg)
	stroke_round(f32(ix), f32(iy), f32(iw), f32(ih), 8, 1.5, th.purple)
	ty := iy + int((f32(ih) - text_h("Ag", 14)) / 2)
	field_highlight(app, .question_input, ix + 9, ty, app.question_text, 14)
	draw_text(app.question_text, ix + 9, ty, 14, th.fg)
	if int(rl.GetTime() * 2) % 2 == 0 {
		cx := ix + 9 + int(text_w(app.question_text, 14)) + 1
		rl.DrawLineEx(rl.Vector2{f32(cx), f32(iy + 6)}, rl.Vector2{f32(cx), f32(iy + ih - 6)}, 1.5, th.accent2)
	}
}

draw_queue_bar :: proc(app: ^App, x, y, w: int) -> int {
	if len(app.queued) == 0 {
		return 0
	}
	th := g_theme
	h := 36
	fill_round(f32(x), f32(y), f32(w), f32(h), 10, th.panel2)
	stroke_round(f32(x), f32(y), f32(w), f32(h), 10, 1, th.border)
	n := len(app.queued)
	draw_pill(fmt.tprintf("%d queued", n), x + 8, y + 7, 11, th.accent_soft, th.accent2, 8, 22)
	label := fit_text(app.queued[0].text, f32(w - 250), 13)
	draw_text(label, x + 8 + int(text_w(fmt.tprintf("%d queued", n), 11)) + 24, y + int((f32(h) - text_h(label, 13)) / 2), 13, th.fg_dim)
	bx := x + w - 164
	if ed_button("Send next", bx, y + 5, 76, 26, true) {
		nxt := app.queued[0]
		ordered_remove(&app.queued, 0)
		if !is_busy(app) {
			submit_prompt_text(app, nxt.text)
		} else {
			// move to front effect: requeue at front already; toast explains
			prepend_queue(app, nxt)
			toast(app, "Already first in queue — waiting for the current turn.")
		}
	}
	if ed_button("Discard", bx + 82, y + 5, 72, 26, true) {
		ordered_remove(&app.queued, 0)
	}
	return h + 8
}

prepend_queue :: proc(app: ^App, q: Queued_Prompt) {
	inject_at(&app.queued, 0, q)
}

APPROVAL_H :: 154

// Wrapped rows of the pending prompt, rebuilt only when it or the width changes.
g_appr: struct {
	prompt: string,
	rows:   [dynamic]string,
	width:  int,
	scale:  f32,
	scroll: int,
}

draw_approval_bar :: proc(app: ^App, x, y, w: int) -> int {
	prompt, pending := pending_approval(app)
	if !pending {
		return 0
	}
	th := g_theme
	h := APPROVAL_H
	if g_appr.prompt != prompt || g_appr.width != w || g_appr.scale != g_ui_scale {
		if g_appr.prompt != prompt {
			g_appr.scroll = 0
			delete(g_appr.prompt)
			g_appr.prompt = strings.clone(prompt)
		}
		g_appr.width = w
		g_appr.scale = g_ui_scale
		for r in g_appr.rows {
			delete(r)
		}
		clear(&g_appr.rows)
		lines := logical_lines(prompt)
		// line 0 is the headline, the last line the "[y/N]" hint; the rest are arguments
		for i in 1..<max(1, len(lines) - 1) {
			for r in wrap_line(strings.trim_space(lines[i]), f32(w - 48), 12, true) {
				append(&g_appr.rows, strings.clone(r))
			}
		}
	}
	soft_shadow(f32(x), f32(y), f32(w), f32(h), 12, 12, th.shadow, 4)
	fill_round(f32(x), f32(y), f32(w), f32(h), 12, th.panel)
	stroke_round(f32(x), f32(y), f32(w), f32(h), 12, 1, with_alpha(th.warn, 130))
	fill_round(f32(x + 1), f32(y + 12), 3, f32(h - 24), 1.5, th.warn)
	lines := logical_lines(prompt)
	draw_icon(.warning, f32(x + 24), f32(y + 18), 13, th.warn)
	draw_text(fit_text(len(lines) > 0 ? lines[0] : prompt, f32(w - 48), 14), x + 37, y + 10, 14, th.fg)

	body_y := y + 34
	body_h := h - 74
	row_h := max(1, int(line_h(12)))
	visible := max(1, body_h / row_h)
	max_scroll := max(0, len(g_appr.rows) - visible)
	mx, my := mouse_xy()
	if in_rect(mx, my, f32(x), f32(y), f32(w), f32(h)) {
		g_appr.scroll -= int(rl.GetMouseWheelMove() * 2)
	}
	g_appr.scroll = clampi(g_appr.scroll, 0, max_scroll)
	fill_round(f32(x + 12), f32(body_y), f32(w - 24), f32(body_h), 8, th.code_bg)
	stroke_round(f32(x + 12), f32(body_y), f32(w - 24), f32(body_h), 8, 1, th.border)
	rl.BeginScissorMode(ci(x + 12), ci(body_y), ci(w - 24), ci(body_h))
	for i in 0..<min(visible, len(g_appr.rows) - g_appr.scroll) {
		draw_text(g_appr.rows[g_appr.scroll + i], x + 20, body_y + 5 + i * row_h, 12, th.fg_dim, mono = true)
	}
	rl.EndScissorMode()

	by := y + h - 38
	hidden := len(g_appr.rows) - g_appr.scroll - visible
	if hidden > 0 {
		draw_icon(.arrow_down, f32(x + 23), f32(by) + 13, 11, th.warn)
		draw_text(fmt.tprintf("%d more lines below: scroll to read before allowing", hidden), x + 34, by + 6, 12, th.warn)
	} else {
		draw_icon(.info, f32(x + 23), f32(by) + 13, 11, th.muted)
		draw_text("Agent is paused until you decide.", x + 34, by + 6, 12, th.muted)
	}
	if ed_button("Allow (Alt+Y)", x + w - 238, by, 112, 28, true, primary = true) {
		resolve_approval(app, true)
	}
	if ed_button("Deny (Alt+N)", x + w - 120, by, 108, 28, true) {
		resolve_approval(app, false)
	}
	return h + 8
}
