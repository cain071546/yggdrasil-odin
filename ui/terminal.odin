package ui

// Terminal dock (locode Shell, simplified): one shell session at the bottom
// of the centre column. Commands run via cmd.exe capture on a background
// thread (each with its own scratch temp allocator, like the agent worker);
// output streams into the dock when the command finishes. Interactive PTY
// programs are not supported — use the agent's run_command tool or an
// external terminal for those.

import rl "vendor:raylib"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:thread"

import yggdrasil "../yggdrasil"

append_term_line :: proc(app: ^App, line: string) {
	append(&app.term_lines, strings.clone(line))
	if len(app.term_lines) > 600 {
		retire(app.term_lines[0])
		ordered_remove(&app.term_lines, 0)
	}
}

run_terminal_command :: proc(app: ^App) {
	line := strings.trim_space(app.term_input)
	app.term_input = ""
	app.term_cursor = 0
	if len(line) == 0 {
		return
	}
	append_term_line(app, strings.concatenate({"$ ", line}))
	parts := strings.split_n(line, " ", 2, context.temp_allocator)
	word := strings.to_lower(parts[0], context.temp_allocator)
	switch word {
	case "clear", "cls":
		for l in app.term_lines {
			retire(l)
		}
		clear(&app.term_lines)
		return
	case "pwd":
		append_term_line(app, app.term_cwd)
		return
	case "cd":
		rest := len(parts) > 1 ? strings.trim_space(parts[1]) : ""
		if len(rest) == 0 {
			append_term_line(app, app.term_cwd)
			return
		}
		target := rest
		if !filepath.is_abs(target) {
			joined, jerr := filepath.join([]string{app.term_cwd, target})
			if jerr == nil {
				target = joined
			}
		}
		if abs, aerr := filepath.abs(target); aerr == nil {
			target = abs
		}
		if clean, cerr := filepath.clean(target); cerr == nil {
			target = clean
		}
		if os_is_dir(target) {
			app.term_cwd = target
		} else {
			append_term_line(app, fmt.aprintf("cd: no such directory: %s", rest))
		}
		return
	case "exit", "quit":
		app.show_term = false
		app.focus = .composer
		return
	case "help":
		append_term_line(app, "Terminal runs each line via cmd.exe. Builtins: cd <path>, pwd, clear, exit.")
		append_term_line(app, "Long-running interactive programs need an external terminal.")
		return
	}
	if app.term_busy {
		append_term_line(app, "[terminal busy — wait for the current command]")
		return
	}
	scratch := new(mem.Scratch)
	_ = mem.scratch_init(scratch, 1_000_000)
	job := new(Term_Job)
	job.app = app
	job.cwd = strings.clone(app.term_cwd)
	job.cmd = strings.clone(line)
	job.scratch = scratch
	app.term_busy = true
	app.term_stick = true
	wctx := context
	wctx.temp_allocator = mem.scratch_allocator(scratch)
	thread.create_and_start_with_data(job, term_worker_proc, wctx)
}

os_is_dir :: proc(p: string) -> bool {
	return os.is_dir(p)
}

term_worker_proc :: proc(data: rawptr) {
	job := cast(^Term_Job)data
	app := job.app
	out, code, ok := run_shell_capture(job.cwd, job.cmd)
	text := out
	if !ok {
		text = strings.concatenate({out, "\n[failed to run command]"})
	} else if code != 0 {
		text = strings.concatenate({out, fmt.aprintf("\n[exit code: %d]", code)})
	}
	push_inbox(app, Inbox_Event{kind = .term, ev = yggdrasil.Agent_Event{kind = .info, text = strings.clone(text)}})
	if job.scratch != nil {
		mem.scratch_destroy(cast(^mem.Scratch)job.scratch)
		free(cast(^mem.Scratch)job.scratch)
	}
	free(job)
}

handle_term_output :: proc(app: ^App, text: string) {
	app.term_busy = false
	for line in strings.split_lines(text, context.temp_allocator) {
		append_term_line(app, line)
	}
	app.term_stick = true
}

draw_terminal :: proc(app: ^App, x, y, w, h: int) {
	th := g_theme
	mx, my := mouse_xy()
	// integrated bottom dock: rounded card, code-tinted body, compact toolbar
	soft_shadow(f32(x), f32(y), f32(w), f32(h), 12, 10, th.shadow, 3)
	fill_round(f32(x), f32(y), f32(w), f32(h), 12, th.code_bg)
	stroke_round(f32(x), f32(y), f32(w), f32(h), 12, 1, th.border)
	// header
	head_h := 36
	fill_round(f32(x + 1), f32(y + 1), f32(w - 2), f32(head_h - 1), 11, th.side)
	fill_rect(f32(x + 1), f32(y + head_h - 10), f32(w - 2), 10, th.side)
	hline(f32(x + 1), f32(y + head_h), f32(w - 2), th.border)
	draw_icon(.terminal, f32(x + 20), f32(y) + f32(head_h) / 2, 14, th.accent2)
	draw_text("Terminal", x + 34, y + int((f32(head_h) - text_h("Terminal", 13)) / 2), 13, th.fg)
	tw := int(text_w("Terminal", 13))
	if app.term_busy {
		pulse := f32(2.6 + 1.2 * math.sin_f32(f32(rl.GetTime()) * 6))
		rl.DrawCircleV(rl.Vector2{f32(x + 34 + tw + 14), f32(y) + f32(head_h) / 2}, pulse, th.accent2)
	}
	cwd_label := fit_text(app.term_cwd, f32(w - 420), 12)
	draw_text(cwd_label, x + 34 + tw + 26, y + int((f32(head_h) - text_h(cwd_label, 12)) / 2), 12, th.muted)
	if hover_rect(f32(x + 34 + tw + 26), f32(y + 4), f32(int(text_w(cwd_label, 12)) + 8), f32(head_h - 8)) {
		set_tooltip(app.term_cwd)
	}
	cx := x + w - 10 - 28
	if icon_button(.x, cx, y + 5, 28, 26, false, "Close terminal", icon_size = 13) {
		app.show_term = false
		if app.focus == .terminal {
			app.focus = .composer
		}
	}
	cx -= 56
	if ghost_button("Clear", cx, y + 5, 52, 26) {
		for l in app.term_lines {
			retire(l)
		}
		clear(&app.term_lines)
	}
	cx -= 106
	if ed_button_icon("To agent", .arrow_up, cx, y + 5, 100, 26, len(app.term_lines) > 0, tip = "Send the recent output to the agent as context") {
		terminal_send_tail_to_agent(app)
	}
	// output
	out_y := y + head_h + 1
	in_h := 34
	out_h := h - head_h - 1 - in_h
	lh := int(line_h(13))
	total := len(app.term_lines) * lh
	wheel := rl.GetMouseWheelMove()
	hover := in_rect(mx, my, f32(x), f32(out_y), f32(w), f32(out_h))
	if hover && wheel != 0 {
		app.term_stick = false
		app.term_scroll -= wheel * 52
	}
	max_scroll := max(0, total - out_h)
	if app.term_stick {
		app.term_scroll = f32(max_scroll)
	}
	app.term_scroll = clampf(app.term_scroll, 0, f32(max_scroll))
	rl.BeginScissorMode(ci(x + 2), ci(out_y), ci(w - 4), ci(out_h))
	cy := out_y - int(app.term_scroll) + 2
	if len(app.term_lines) == 0 {
		draw_text("Run a command below. Output stays local to this dock.", x + 14, out_y + 10, 12.5, th.muted)
	}
	for line in app.term_lines {
		if cy + lh >= out_y && cy <= out_y + out_h {
			draw_text(line, x + 14, cy + 1, 13, th.fg_dim, mono = true)
		}
		cy += lh
	}
	rl.EndScissorMode()
	if total > out_h {
		sb_x := f32(x + w - 10)
		thumb_h := max(20, f32(out_h) * f32(out_h) / f32(max(1, total)))
		thumb_y := f32(out_y) + (app.term_scroll / f32(max(1, total))) * (f32(out_h) - thumb_h)
		fill_round(sb_x, thumb_y, 4, thumb_h, 2, th.scrollbar)
	}
	// input row
	in_y := y + h - in_h
	hline(f32(x + 1), f32(in_y), f32(w - 2), th.border)
	in_focused := app.focus == .terminal
	draw_text("$", x + 14, in_y + 6, 14, th.accent2, mono = true)
	if clicked() && in_rect(mx, my, f32(x), f32(in_y), f32(w), f32(in_h)) {
		app.focus = .terminal
	}
	vis := app.term_input
	field_highlight(app, .terminal, x + 32, in_y + 6, vis, 14, mono = true)
	draw_text(vis, x + 32, in_y + 6, 14, th.fg, mono = true)
	if in_focused && int(rl.GetTime() * 2) % 2 == 0 {
		cx2 := x + 32 + int(text_w(app.term_input, 14, mono = true)) + 1
		rl.DrawLineEx(rl.Vector2{f32(cx2), f32(in_y + 6)}, rl.Vector2{f32(cx2), f32(in_y + in_h - 6)}, 1.6, th.accent2)
	}
	if len(vis) == 0 && !in_focused {
		draw_text("type a command…", x + 32, in_y + 6, 14, th.muted, mono = true)
	}
}

terminal_send_tail_to_agent :: proc(app: ^App) {
	if len(app.term_lines) == 0 {
		return
	}
	start := max(0, len(app.term_lines) - 40)
	b := strings.builder_make()
	for li in start..<len(app.term_lines) {
		strings.write_string(&b, app.term_lines[li])
		strings.write_string(&b, "\n")
	}
	composer_insert(app, fmt.aprintf("Regarding this terminal output:\n```\n%s```\n", strings.to_string(b)))
	app.focus = .composer
}
