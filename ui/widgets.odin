package ui

// Modern UI kit for the raylib front end: rounded-rect primitives, soft
// shadows, text helpers, procedurally drawn vector icons, tooltips and
// restyled buttons / chips. Everything here is pure raylib drawing — no
// fonts or image assets beyond the ones already loaded in theme.odin.

import rl "vendor:raylib"
import "core:c"
import "core:math"
import "core:strings"

// ---------- primitives ----------

fill_rect :: proc(x, y, w, h: f32, color: rl.Color) {
	if w <= 0 || h <= 0 { return }
	rl.DrawRectangleRec(rl.Rectangle{x, y, w, h}, color)
}

// Filled rectangle with pixel corner radius r. raylib's rounded primitives
// take a 0..1 roundness relative to the shorter side: radius = min(w,h)*roundness/2.
fill_round :: proc(x, y, w, h, r: f32, color: rl.Color) {
	if w <= 0 || h <= 0 { return }
	m := min(w, h)
	rr := clampf(r, 0, m / 2)
	if rr < 0.5 {
		rl.DrawRectangleRec(rl.Rectangle{x, y, w, h}, color)
		return
	}
	roundness := clampf(2 * rr / m, 0, 1)
	seg: c.int = m < 14 ? 6 : 10
	rl.DrawRectangleRounded(rl.Rectangle{x, y, w, h}, roundness, seg, color)
}

// Rounded outline with pixel radius r and thickness thick.
stroke_round :: proc(x, y, w, h, r, thick: f32, color: rl.Color) {
	if w <= 0 || h <= 0 { return }
	m := min(w, h)
	rr := clampf(r, 0, m / 2)
	if rr < 0.5 {
		rl.DrawRectangleLinesEx(rl.Rectangle{x, y, w, h}, thick, color)
		return
	}
	roundness := clampf(2 * rr / m, 0, 1)
	seg: c.int = m < 14 ? 6 : 10
	rl.DrawRectangleRoundedLinesEx(rl.Rectangle{x, y, w, h}, roundness, seg, thick, color)
}

// Layered translucent rounded rects: a cheap soft drop shadow.
soft_shadow :: proc(x, y, w, h, r, spread: f32, color: rl.Color, y_off: f32 = 6) {
	if color.a == 0 { return }
	N :: 5
	for i in 0..<N {
		f := f32(i + 1) / f32(N)
		grow := spread * f
		a := u8(f32(color.a) * 0.26 * (1.15 - f * 0.6))
		fill_round(x - grow, y - grow + y_off * f, w + grow * 2, h + grow * 2, r + grow, with_alpha(color, a))
	}
}

hline :: proc(x, y, w: f32, color: rl.Color, thick: f32 = 1) {
	if w <= 0 { return }
	rl.DrawRectangleRec(rl.Rectangle{x, y, w, thick}, color)
}

vline :: proc(x, y, h: f32, color: rl.Color, thick: f32 = 1) {
	if h <= 0 { return }
	rl.DrawRectangleRec(rl.Rectangle{x, y, thick, h}, color)
}

// ---------- text helpers ----------

text_measure :: proc(s: string, size: f32, mono := false) -> (w, h: f32) {
	f := g_font
	if mono { f = g_font_mono }
	cs, _ := strings.clone_to_cstring(s, context.temp_allocator)
	v := rl.MeasureTextEx(f, cs, size * g_ui_scale, 0)
	return v.x, v.y
}

// Scaled height of a single line of text.
text_h :: proc(s: string, size: f32, mono := false) -> f32 {
	_, h := text_measure(s, size, mono)
	return h
}

// Draws text centred on (cx, cy).
draw_text_c :: proc(s: string, cx, cy: f32, size: f32, color: rl.Color, mono := false) {
	w, h := text_measure(s, size, mono)
	draw_text(s, int(cx - w / 2), int(cy - h / 2), size, color, mono)
}

// Draws text right-aligned so that it ends at rx.
draw_text_r :: proc(s: string, rx, y: int, size: f32, color: rl.Color, mono := false) {
	draw_text(s, rx - int(text_w(s, size, mono)), y, size, color, mono)
}

// Truncates s with an ellipsis so it fits max_w.
fit_text :: proc(s: string, max_w, size: f32, mono := false) -> string {
	if max_w <= 0 { return "" }
	if text_w(s, size, mono) <= max_w { return s }
	ell :: "…"
	ew := text_w(ell, size, mono)
	end := len(s)
	for end > 0 {
		start := end - 1
		for start > 0 && (s[start] & 0xC0) == 0x80 { start -= 1 }
		end = start
		if text_w(s[:end], size, mono) + ew <= max_w {
			return strings.concatenate({s[:end], ell}, context.temp_allocator)
		}
	}
	return ell
}

// ---------- hover / cursor / tooltip ----------

hover_rect :: proc(x, y, w, h: f32) -> bool {
	mx, my := mouse_xy()
	return in_rect(mx, my, x, y, w, h)
}

pointer_cursor :: proc() {
	rl.SetMouseCursor(rl.MouseCursor.POINTING_HAND)
}

g_tip_text: string
g_modal_open: bool // true while a modal overlay (palette/prompt/settings/models) is up

set_tooltip :: proc(text: string) {
	if g_modal_open { return }
	g_tip_text = text
}

// Hover tooltip for plain (non-button) elements.
tip_on_hover :: proc(x, y, w, h: f32, text: string, interact := false) {
	if hover_rect(x, y, w, h) {
		set_tooltip(text)
		if interact { pointer_cursor() }
	}
}

draw_tooltip_floating :: proc(L: Layout) {
	if len(g_tip_text) == 0 { return }
	th := g_theme
	mx, my := mouse_xy()
	size := f32(12)
	tw := int(text_w(g_tip_text, size))
	th_ := text_h(g_tip_text, size)
	w := f32(tw + 20)
	h := th_ + 10
	if h < 26 { h = 26 }
	x := mx + 14
	y := my + 24
	if x + w > f32(L.w) - 6 { x = mx - w - 10 }
	if y + h > f32(L.h) - 6 { y = my - h - 10 }
	if x < 4 { x = 4 }
	soft_shadow(x, y, w, h, 8, 8, th.shadow, 3)
	fill_round(x, y, w, h, 8, th.tip_bg)
	stroke_round(x, y, w, h, 8, 1, th.tip_border)
	draw_text_c(g_tip_text, x + w / 2, y + h / 2, size, th.tip_fg)
}

// ---------- vector icons ----------

Icon :: enum {
	none,
	menu,
	plus,
	code,
	terminal,
	cube,
	search,
	sliders,
	sun,
	moon,
	chevron_right,
	chevron_down,
	refresh,
	x,
	check,
	arrow_up,
	stop,
	pin,
	pencil,
	branch,
	archive,
	trash,
	info,
	warning,
	sparkle,
	file,
	folder,
	folder_open,
	dot,
	copy,
	arrow_down,
	send,
}

@(private)
ip :: proc(cx, cy, s, ux, uy: f32) -> rl.Vector2 {
	return rl.Vector2{cx + ux * s, cy + uy * s}
}

@(private)
il :: proc(cx, cy, s, ux1, uy1, ux2, uy2, th: f32, c: rl.Color) {
	rl.DrawLineEx(ip(cx, cy, s, ux1, uy1), ip(cx, cy, s, ux2, uy2), th, c)
}

@(private)
ipoly :: proc(cx, cy, s: f32, pts: [][2]f32, th: f32, c: rl.Color, closed := false, joints := true) {
	n := len(pts)
	if n < 2 { return }
	for i in 0..<n - 1 {
		rl.DrawLineEx(ip(cx, cy, s, pts[i][0], pts[i][1]), ip(cx, cy, s, pts[i + 1][0], pts[i + 1][1]), th, c)
	}
	if closed {
		rl.DrawLineEx(ip(cx, cy, s, pts[n - 1][0], pts[n - 1][1]), ip(cx, cy, s, pts[0][0], pts[0][1]), th, c)
	}
	if joints {
		for p in pts {
			rl.DrawCircleV(ip(cx, cy, s, p[0], p[1]), th * 0.48, c)
		}
	}
}

@(private)
idot :: proc(cx, cy, s, ux, uy, r: f32, c: rl.Color) {
	rl.DrawCircleV(ip(cx, cy, s, ux, uy), r * s, c)
}

@(private)
iring :: proc(cx, cy, s, ux, uy, r, th: f32, c: rl.Color) {
	ctr := ip(cx, cy, s, ux, uy)
	rp := r * s
	rl.DrawRing(ctr, max(0, rp - th * 0.5), rp + th * 0.5, 0, 360, 24, c)
}

// Draws a stroke-style vector icon in a size×size box centred at (cx, cy).
// bg is only needed by icons that "erase" part of their shape (moon).
draw_icon :: proc(icon: Icon, cx, cy, size: f32, color: rl.Color, bg := rl.Color{0, 0, 0, 0}) {
	if icon == .none || size <= 0 { return }
	s := size * 0.5
	th := max(1.35, size * 0.1)
	if g_ui_scale > 1.05 {
		th = max(1.5, size * 0.11)
	}
	switch icon {
	case .none:
	case .menu:
		stroke_round(cx - 0.9 * s, cy - 0.78 * s, 1.8 * s, 1.56 * s, 0.34 * s, th, color)
		il(cx, cy, s, -0.28, -0.78, -0.28, 0.78, th, color)
	case .plus:
		il(cx, cy, s, -0.55, 0, 0.55, 0, th, color)
		il(cx, cy, s, 0, -0.55, 0, 0.55, th, color)
	case .code:
		ipoly(cx, cy, s, [][2]f32{{-0.2, -0.52}, {-0.78, 0}, {-0.2, 0.52}}, th, color)
		ipoly(cx, cy, s, [][2]f32{{0.2, -0.52}, {0.78, 0}, {0.2, 0.52}}, th, color)
	case .terminal:
		stroke_round(cx - 0.9 * s, cy - 0.72 * s, 1.8 * s, 1.44 * s, 0.32 * s, th, color)
		ipoly(cx, cy, s, [][2]f32{{-0.48, -0.2}, {-0.18, 0.06}, {-0.48, 0.32}}, th, color)
		il(cx, cy, s, 0.04, 0.3, 0.5, 0.3, th, color)
	case .cube:
		ipoly(cx, cy, s, [][2]f32{{0, -0.86}, {0.76, -0.42}, {0.76, 0.42}, {0, 0.86}, {-0.76, 0.42}, {-0.76, -0.42}}, th, color, closed = true)
		ipoly(cx, cy, s, [][2]f32{{-0.76, -0.42}, {0, 0}, {0.76, -0.42}}, th, color)
		il(cx, cy, s, 0, 0, 0, 0.86, th, color)
	case .search:
		iring(cx, cy, s, -0.14, -0.14, 0.56, th, color)
		il(cx, cy, s, 0.28, 0.28, 0.82, 0.82, th, color)
	case .sliders:
		for i in 0..<3 {
			uy := f32(i - 1) * 0.58
			il(cx, cy, s, -0.88, uy, 0.88, uy, th, color)
		}
		idot(cx, cy, s, 0.3, -0.58, 0.24, color)
		idot(cx, cy, s, -0.34, 0, 0.24, color)
		idot(cx, cy, s, 0.1, 0.58, 0.24, color)
	case .sun:
		iring(cx, cy, s, 0, 0, 0.4, th, color)
		for i in 0..<8 {
			a := f32(i) * math.PI / 4
			ca := math.cos_f32(a)
			sa := math.sin_f32(a)
			il(cx, cy, s, ca * 0.64, sa * 0.64, ca * 0.94, sa * 0.94, th, color)
		}
	case .moon:
		idot(cx, cy, s, 0.1, 0.05, 0.78, color)
		erase := bg
		if erase.a == 0 { erase = g_theme.side }
		idot(cx, cy, s, 0.46, -0.26, 0.62, erase)
	case .chevron_right:
		ipoly(cx, cy, s, [][2]f32{{-0.26, -0.5}, {0.24, 0}, {-0.26, 0.5}}, th, color)
	case .chevron_down:
		ipoly(cx, cy, s, [][2]f32{{-0.46, -0.22}, {0, 0.24}, {0.46, -0.22}}, th, color)
	case .refresh:
		r := 0.64 * s
		rl.DrawRing(rl.Vector2{cx, cy}, max(0, r - th * 0.5), r + th * 0.5, 35, 305, 22, color)
		// arrowhead at the start of the arc (upper right)
		a := f32(35) * math.PI / 180
		ex := cx + math.cos_f32(a) * r
		ey := cy + math.sin_f32(a) * r
		// tangent in decreasing-angle direction
		tx := math.sin_f32(a)
		ty := -math.cos_f32(a)
		tipx := ex + tx * 0.34 * s
		tipy := ey + ty * 0.34 * s
		rl.DrawLineEx(rl.Vector2{tipx, tipy}, rl.Vector2{ex - tx * 0.18 * s + math.cos_f32(a) * 0.32 * s, ey - ty * 0.18 * s + math.sin_f32(a) * 0.32 * s}, th, color)
		rl.DrawLineEx(rl.Vector2{tipx, tipy}, rl.Vector2{ex - tx * 0.18 * s - math.cos_f32(a) * 0.32 * s, ey - ty * 0.18 * s - math.sin_f32(a) * 0.32 * s}, th, color)
	case .x:
		il(cx, cy, s, -0.48, -0.48, 0.48, 0.48, th, color)
		il(cx, cy, s, 0.48, -0.48, -0.48, 0.48, th, color)
	case .check:
		ipoly(cx, cy, s, [][2]f32{{-0.6, 0.02}, {-0.18, 0.42}, {0.62, -0.42}}, th, color)
	case .arrow_up:
		il(cx, cy, s, 0, 0.6, 0, -0.6, th, color)
		ipoly(cx, cy, s, [][2]f32{{-0.46, -0.14}, {0, -0.6}, {0.46, -0.14}}, th, color)
	case .stop:
		fill_round(cx - 0.42 * s, cy - 0.42 * s, 0.84 * s, 0.84 * s, 0.18 * s, color)
	case .pin:
		// thumbtack-style pushpin
		iring(cx, cy, s, 0, -0.36, 0.4, th, color)
		il(cx, cy, s, 0, 0.04, 0, 0.86, th, color)
		il(cx, cy, s, -0.36, -0.36, 0.36, -0.36, th, color)
	case .pencil:
		ipoly(cx, cy, s, [][2]f32{{-0.68, 0.68}, {-0.52, 0.24}, {0.38, -0.66}, {0.66, -0.38}, {-0.24, 0.52}}, th, color, closed = true)
		il(cx, cy, s, -0.52, 0.24, -0.24, 0.52, th * 0.8, color)
	case .branch:
		iring(cx, cy, s, -0.5, 0.52, 0.22, th, color)
		iring(cx, cy, s, 0.48, -0.5, 0.22, th, color)
		il(cx, cy, s, -0.5, -0.72, -0.5, 0.3, th, color)
		ipoly(cx, cy, s, [][2]f32{{0.48, -0.28}, {0.46, 0.06}, {0.34, 0.3}, {0.08, 0.46}, {-0.28, 0.52}}, th, color)
	case .archive:
		stroke_round(cx - 0.84 * s, cy - 0.7 * s, 1.68 * s, 1.5 * s, 0.26 * s, th, color)
		il(cx, cy, s, -0.84, -0.24, 0.84, -0.24, th, color)
		il(cx, cy, s, -0.26, 0.2, 0.26, 0.2, th, color)
	case .trash:
		il(cx, cy, s, -0.7, -0.52, 0.7, -0.52, th, color)
		ipoly(cx, cy, s, [][2]f32{{-0.26, -0.52}, {-0.26, -0.74}, {0.26, -0.74}, {0.26, -0.52}}, th, color)
		ipoly(cx, cy, s, [][2]f32{{-0.52, -0.52}, {-0.46, 0.76}, {0.46, 0.76}, {0.52, -0.52}}, th, color)
		il(cx, cy, s, -0.18, -0.2, -0.18, 0.46, th * 0.85, color)
		il(cx, cy, s, 0.18, -0.2, 0.18, 0.46, th * 0.85, color)
	case .info:
		iring(cx, cy, s, 0, 0, 0.8, th, color)
		il(cx, cy, s, 0, -0.3, 0, 0.36, th, color)
		idot(cx, cy, s, 0, -0.54, 0.09, color)
	case .warning:
		ipoly(cx, cy, s, [][2]f32{{0, -0.72}, {0.82, 0.66}, {-0.82, 0.66}}, th, color, closed = true)
		il(cx, cy, s, 0, -0.22, 0, 0.2, th, color)
		idot(cx, cy, s, 0, 0.42, 0.085, color)
	case .sparkle:
		ipoly(cx, cy, s, [][2]f32{{0, -0.84}, {0.26, -0.26}, {0.84, 0}, {0.26, 0.26}, {0, 0.84}, {-0.26, 0.26}, {-0.84, 0}, {-0.26, -0.26}}, th * 0.9, color, closed = true)
	case .file:
		stroke_round(cx - 0.6 * s, cy - 0.86 * s, 1.2 * s, 1.72 * s, 0.24 * s, th, color)
		ipoly(cx, cy, s, [][2]f32{{0.08, -0.86}, {0.08, -0.4}, {0.6, -0.4}}, th * 0.85, color, joints = false)
	case .folder:
		ipoly(cx, cy, s, [][2]f32{{-0.9, 0.66}, {-0.9, -0.6}, {-0.34, -0.6}, {-0.12, -0.36}, {0.9, -0.36}, {0.9, 0.66}}, th, color, closed = true)
	case .folder_open:
		ipoly(cx, cy, s, [][2]f32{{-0.9, 0.66}, {-0.9, -0.6}, {-0.34, -0.6}, {-0.12, -0.36}, {0.86, -0.36}, {0.86, 0.02}}, th, color)
		ipoly(cx, cy, s, [][2]f32{{-0.9, 0.66}, {-0.62, -0.06}, {0.96, -0.06}, {0.72, 0.66}}, th, color, closed = true)
	case .dot:
		idot(cx, cy, s, 0, 0, 0.46, color)
	case .copy:
		// two overlapping sheets: back (top-left) and front (bottom-right)
		stroke_round(cx - 0.72 * s, cy - 0.72 * s, 1.0 * s, 1.14 * s, 0.24 * s, th * 0.92, color)
		erase := bg
		if erase.a == 0 { erase = g_theme.panel }
		fill_round(cx - 0.3 * s + th * 0.5, cy - 0.42 * s + th * 0.5, 1.0 * s - th, 1.14 * s - th, 0.22 * s, erase)
		stroke_round(cx - 0.28 * s, cy - 0.42 * s, 1.0 * s, 1.14 * s, 0.24 * s, th * 0.92, color)
	case .arrow_down:
		il(cx, cy, s, 0, -0.6, 0, 0.6, th, color)
		ipoly(cx, cy, s, [][2]f32{{-0.46, 0.14}, {0, 0.6}, {0.46, 0.14}}, th, color)
	case .send:
		il(cx, cy, s, 0, -0.66, 0, 0.66, th, color)
		ipoly(cx, cy, s, [][2]f32{{-0.48, -0.18}, {0, -0.66}, {0.48, -0.18}}, th, color)
		il(cx, cy, s, -0.4, 0.55, 0.4, 0.55, th, color)
	}
}

// ---------- buttons / chips ----------

// Standard button (signature kept from the original UI so every call site
// picks up the modern styling automatically).
ed_button :: proc(label: string, x, y, w, h: int, enabled: bool, primary := false) -> bool {
	th := g_theme
	hover := enabled && hover_rect(f32(x), f32(y), f32(w), f32(h))
	r := clampf(f32(h) * 0.3, 5, 9)
	bg := th.panel2
	fg := th.fg_dim
	bordered := true
	if primary {
		bg = hover ? th.accent_hover : th.accent
		fg = th.on_accent
		bordered = false
	} else if hover {
		bg = mix_color(th.panel2, th.fg, 0.1)
		fg = th.fg
	}
	if !enabled {
		bg = with_alpha(th.panel2, 110)
		fg = with_alpha(th.muted, 150)
	}
	fill_round(f32(x), f32(y), f32(w), f32(h), r, bg)
	if bordered {
		stroke_round(f32(x), f32(y), f32(w), f32(h), r, 1, with_alpha(th.border_strong, enabled ? 110 : 60))
	}
	if hover { pointer_cursor() }
	size: f32 = h >= 28 ? 14 : 13
	draw_text_c(label, f32(x) + f32(w) / 2, f32(y) + f32(h) / 2, size, fg)
	return hover && clicked()
}

// Button with a vector icon placed before the label (Send, Latest↓, …).
ed_button_icon :: proc(label: string, icon: Icon, x, y, w, h: int, enabled: bool, primary := false, tip := "") -> bool {
	th := g_theme
	hover := enabled && hover_rect(f32(x), f32(y), f32(w), f32(h))
	r := clampf(f32(h) * 0.3, 5, 9)
	bg := th.panel2
	fg := th.fg_dim
	bordered := true
	if primary {
		bg = hover ? th.accent_hover : th.accent
		fg = th.on_accent
		bordered = false
	} else if hover {
		bg = mix_color(th.panel2, th.fg, 0.1)
		fg = th.fg
	}
	if !enabled {
		bg = with_alpha(th.panel2, 110)
		fg = with_alpha(th.muted, 150)
	}
	fill_round(f32(x), f32(y), f32(w), f32(h), r, bg)
	if bordered {
		stroke_round(f32(x), f32(y), f32(w), f32(h), r, 1, with_alpha(th.border_strong, enabled ? 110 : 60))
	}
	size: f32 = h >= 28 ? 14 : 13
	isz: f32 = 13
	tw := text_w(label, size)
	gap: f32 = 7
	total := isz + gap + tw
	sx := f32(x) + (f32(w) - total) / 2
	cyv := f32(y) + f32(h) / 2
	ic := primary ? fg : (enabled ? fg : with_alpha(fg, 150))
	draw_icon(icon, sx + isz / 2, cyv, isz, ic, bg)
	draw_text(label, int(sx + isz + gap), int(cyv - text_h(label, size) / 2), size, fg)
	if hover {
		pointer_cursor()
		if len(tip) > 0 { set_tooltip(tip) }
	}
	return hover && clicked()
}

// Soft tinted pill with a small status dot; used for chips inside cards.
draw_dot_pill :: proc(label: string, x, y: int, size: f32, dot, bg, fg: rl.Color, h: int = 22) -> int {
	tw := int(text_w(label, size))
	w := tw + 30
	fill_round(f32(x), f32(y), f32(w), f32(h), f32(h) * 0.5, bg)
	draw_icon(.dot, f32(x + 11), f32(y) + f32(h) / 2, 7, dot)
	draw_text(label, x + 19, y + int((f32(h) - text_h(label, size)) / 2), size, fg)
	return w
}

// Borderless text button: hover wash, accent tint when active.
ghost_button :: proc(label: string, x, y, w, h: int, active := false, enabled := true) -> bool {
	th := g_theme
	hover := enabled && hover_rect(f32(x), f32(y), f32(w), f32(h))
	r := clampf(f32(h) * 0.3, 5, 9)
	if active {
		fill_round(f32(x), f32(y), f32(w), f32(h), r, th.accent_soft)
	} else if hover {
		fill_round(f32(x), f32(y), f32(w), f32(h), r, th.hover)
	}
	if hover { pointer_cursor() }
	col := with_alpha(th.muted, 160)
	if enabled {
		col = active ? th.accent2 : (hover ? th.fg : th.fg_dim)
	}
	draw_text_c(label, f32(x) + f32(w) / 2, f32(y) + f32(h) / 2, h >= 28 ? 14 : 13, col)
	return hover && clicked()
}

// Compact square icon button (header controls, row actions, dock tools).
icon_button :: proc(
	icon: Icon,
	x, y, w, h: int,
	active := false,
	tip := "",
	enabled := true,
	primary := false,
	icon_size: f32 = 17,
) -> bool {
	th := g_theme
	hover := enabled && hover_rect(f32(x), f32(y), f32(w), f32(h))
	r: f32 = 9
	if primary {
		fill_round(f32(x), f32(y), f32(w), f32(h), r, hover ? th.accent_hover : th.accent)
	} else if active {
		fill_round(f32(x), f32(y), f32(w), f32(h), r, th.accent_soft)
		stroke_round(f32(x), f32(y), f32(w), f32(h), r, 1, with_alpha(th.accent2, 70))
	} else if hover {
		fill_round(f32(x), f32(y), f32(w), f32(h), r, th.hover)
	}
	col := primary ? th.on_accent : (active ? th.accent2 : (hover ? th.fg : th.fg_dim))
	if !enabled { col = with_alpha(th.muted, 130) }
	solid := th.side
	if primary {
		solid = hover ? th.accent_hover : th.accent
	} else if active {
		solid = mix_color(th.side, th.accent, 0.2)
	} else if hover {
		solid = mix_color(th.side, th.fg, 0.08)
	}
	draw_icon(icon, f32(x) + f32(w) / 2, f32(y) + f32(h) / 2, icon_size, col, solid)
	if hover {
		pointer_cursor()
		if len(tip) > 0 { set_tooltip(tip) }
	}
	return hover && clicked()
}

// Draws a rounded chip/pill and returns its width. Size 12 chips look best.
draw_pill :: proc(label: string, x, y: int, size: f32, bg, fg: rl.Color, pad_x: int = 9, h: int = 22, mono := false) -> int {
	w := int(text_w(label, size, mono)) + pad_x * 2
	fill_round(f32(x), f32(y), f32(w), f32(h), f32(h) * 0.5, bg)
	draw_text_c(label, f32(x) + f32(w) / 2, f32(y) + f32(h) / 2, size, fg, mono)
	return w
}

// Keyboard keycap chip, returns its width. If x < 0 only the width is measured.
keycap :: proc(label: string, x, y: int, h: int = 20, size: f32 = 11) -> int {
	w := int(text_w(label, size, true)) + 14
	if x < 0 { return w }
	th := g_theme
	fill_round(f32(x), f32(y), f32(w), f32(h), 5, th.panel2)
	stroke_round(f32(x), f32(y), f32(w), f32(h), 5, 1, th.border_strong)
	draw_text_c(label, f32(x) + f32(w) / 2, f32(y) + f32(h) / 2, size, th.fg_dim, true)
	return w
}

// Rotating arc used for running steps / busy indicators.
draw_spinner :: proc(cx, cy, radius: f32, color: rl.Color, thick: f32 = 2) {
	t := f32(rl.GetTime())
	deg := t * 290
	deg = deg - math.floor_f32(deg / 360) * 360
	rl.DrawRing(rl.Vector2{cx, cy}, max(0, radius - thick), radius, deg, deg + 250, 20, color)
}

// Section label used in the sidebar / modals.
draw_section_label :: proc(label: string, x, y: int, color: rl.Color) {
	draw_text(label, x, y, 11, color)
}
