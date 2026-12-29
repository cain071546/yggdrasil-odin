package ui

// Refined Nord theme — polar-night greys and frost blues, modern app feel:
// layered surfaces (canvas / sidebar / cards / chips), hairline borders,
// soft shadows, rounded geometry. Matching snow-storm light theme.
// Palette family: https://www.nordtheme.com

import rl "vendor:raylib"
import "core:c"
import "core:os"
import "core:strings"
import "core:unicode/utf8"

Theme :: struct {
	dark:          bool,
	bg:            rl.Color, // app canvas
	side:          rl.Color, // sidebar / header / status bar
	panel:         rl.Color, // raised panels, cards, composer
	panel2:        rl.Color, // chips, secondary controls
	hover:         rl.Color, // hovered rows / buttons
	active:        rl.Color, // selected row / pressed control
	border:        rl.Color, // hairline separators / outlines
	border_strong: rl.Color, // inputs, focused containers
	fg:            rl.Color,
	fg_dim:        rl.Color,
	muted:         rl.Color,
	accent:        rl.Color, // frost blue — primary actions
	accent_hover:  rl.Color,
	accent2:       rl.Color, // frost cyan — highlights
	accent_soft:   rl.Color, // translucent accent wash
	on_accent:     rl.Color,
	ok:            rl.Color,
	warn:          rl.Color,
	err:           rl.Color,
	orange:        rl.Color,
	teal:          rl.Color,
	purple:        rl.Color,
	sel_bg:        rl.Color,
	code_bg:       rl.Color, // inset code surfaces
	user_bubble:   rl.Color, // frost wash behind user messages
	input_bg:      rl.Color, // text fields
	shadow:        rl.Color, // shadow base colour (alpha used by soft_shadow)
	overlay:       rl.Color, // modal backdrop tint
	scrollbar:     rl.Color,
	tip_bg:        rl.Color, // tooltip card
	tip_border:    rl.Color,
	tip_fg:        rl.Color,
	syn_kw:        rl.Color,
	syn_str:       rl.Color,
	syn_num:       rl.Color,
	syn_comment:   rl.Color,
	syn_fn:        rl.Color,
	syn_type:      rl.Color,
}

g_theme: Theme
g_font: rl.Font
g_font_mono: rl.Font
g_ui_scale: f32 = 1.0 // UI text scale (100% / 125% / 150%), applied in text_w/draw_text/line_h

col :: proc(r, g, b: u8, a: u8 = 255) -> rl.Color {
	return rl.Color{r, g, b, a}
}

// Returns a copy of c with a new alpha.
with_alpha :: proc(c: rl.Color, a: u8) -> rl.Color {
	return rl.Color{c.r, c.g, c.b, a}
}

// Linear-ish blend of two colours (t = 0 -> a, t = 1 -> b).
mix_color :: proc(a, b: rl.Color, t: f32) -> rl.Color {
	tt := clampf(t, 0, 1)
	return rl.Color{
		u8(f32(a.r) + (f32(b.r) - f32(a.r)) * tt),
		u8(f32(a.g) + (f32(b.g) - f32(a.g)) * tt),
		u8(f32(a.b) + (f32(b.b) - f32(a.b)) * tt),
		u8(f32(a.a) + (f32(b.a) - f32(a.a)) * tt),
	}
}

make_theme :: proc(dark: bool) -> Theme {
	if dark {
		// "Nord midnight": polar night pulled darker so frosted surfaces and
		// the frost-blue accent pop, with crisp hairline borders.
		return Theme{
			dark          = true,
			bg            = col(23, 27, 35),
			side          = col(30, 35, 46),
			panel         = col(36, 42, 54),
			panel2        = col(45, 53, 68),
			hover         = col(255, 255, 255, 20),
			active        = col(255, 255, 255, 34),
			border        = col(255, 255, 255, 22),
			border_strong = col(255, 255, 255, 46),
			fg            = col(230, 235, 243),
			fg_dim        = col(191, 200, 216),
			muted         = col(136, 147, 168),
			accent        = col(107, 147, 209),
			accent_hover  = col(123, 162, 222),
			accent2       = col(136, 192, 208),
			accent_soft   = col(107, 147, 209, 48),
			on_accent     = col(246, 250, 255),
			ok            = col(163, 190, 140),
			warn          = col(235, 203, 139),
			err           = col(214, 132, 143),
			orange        = col(217, 146, 117),
			teal          = col(143, 188, 187),
			purple        = col(183, 143, 176),
			sel_bg        = col(107, 147, 209, 92),
			code_bg       = col(19, 23, 30),
			user_bubble   = col(107, 147, 209, 34),
			input_bg      = col(22, 26, 34),
			shadow        = col(0, 0, 0, 150),
			overlay       = col(10, 13, 19, 168),
			scrollbar     = col(255, 255, 255, 34),
			tip_bg        = col(52, 61, 78),
			tip_border    = col(255, 255, 255, 40),
			tip_fg        = col(234, 238, 246),
			syn_kw        = col(129, 169, 214),
			syn_str       = col(163, 190, 140),
			syn_num       = col(198, 155, 191),
			syn_comment   = col(110, 122, 143),
			syn_fn        = col(136, 192, 208),
			syn_type      = col(143, 188, 187),
		}
	}
	// "Nord snow": cool paper-white canvas, white cards, frost-blue accents.
	return Theme{
		dark          = false,
		bg            = col(244, 246, 250),
		side          = col(236, 240, 246),
		panel         = col(255, 255, 255),
		panel2        = col(233, 238, 245),
		hover         = col(23, 35, 58, 20),
		active        = col(23, 35, 58, 38),
		border        = col(23, 35, 58, 26),
		border_strong = col(23, 35, 58, 52),
		fg            = col(31, 39, 51),
		fg_dim        = col(67, 81, 106),
		muted         = col(111, 124, 147),
		accent        = col(78, 127, 191),
		accent_hover  = col(65, 113, 177),
		accent2       = col(55, 134, 162),
		accent_soft   = col(78, 127, 191, 34),
		on_accent     = col(255, 255, 255),
		ok            = col(86, 134, 73),
		warn          = col(154, 107, 31),
		err           = col(190, 78, 94),
		orange        = col(181, 101, 74),
		teal          = col(63, 138, 136),
		purple        = col(138, 92, 153),
		sel_bg        = col(78, 127, 191, 70),
		code_bg       = col(237, 241, 247),
		user_bubble   = col(78, 127, 191, 26),
		input_bg      = col(247, 249, 252),
		shadow        = col(23, 35, 58, 60),
		overlay       = col(20, 28, 42, 110),
		scrollbar     = col(23, 35, 58, 46),
		tip_bg        = col(31, 39, 51),
		tip_border    = col(31, 39, 51),
		tip_fg        = col(244, 246, 250),
		syn_kw        = col(78, 127, 191),
		syn_str       = col(77, 127, 68),
		syn_num       = col(138, 92, 153),
		syn_comment   = col(140, 147, 163),
		syn_fn        = col(55, 127, 166),
		syn_type      = col(63, 138, 136),
	}
}

init_theme :: proc(dark: bool) {
	g_theme = make_theme(dark)
	g_theme.dark = dark
}

// ---------- fonts ----------

font_codepoints :: proc() -> [dynamic]rune {
	// LoadFontEx with a nil codepoint set only gets ASCII (95 glyphs), which
	// drops ·, —, ✓, ✕, ◆, arrows etc. Request the ranges the UI uses.
	cps := make([dynamic]rune)
	// Keep ranges tight: fonts only contain ~430–500 of these, and the
	// block-element range (U+2580+) produces "glyph bigger than font size"
	// + invalid-rect warnings in raylib. Only request what the UI draws.
	ranges := [][2]rune{
		{32, 383},      // ASCII + Latin-1 + Latin Extended-A (·, ×)
		{8192, 8303},   // general punctuation (—, –, •, …)
		{8592, 8626},   // arrows used (↑↓←→↔↕↖↗↘↙)
		{8800, 8803},   // ≡ (8801, sidebar toggle)
		{9650, 9670},   // geometric basics (▲▼●○◆)
		{10003, 10005}, // ✓ ✕ in old persisted transcripts
	}
	for r in ranges {
		for cp := r[0]; cp <= r[1]; cp += 1 {
			append(&cps, cp)
		}
	}
	return cps
}

// Atlas size the TTF glyphs are rasterised at. UI text is drawn at
// 11–34px, i.e. always downscaled from this atlas: a large atlas plus
// mipmaps + trilinear filtering gives smooth, even strokes instead of the
// jagged/thin result you get from point-sampled small atlases.
FONT_ATLAS_SIZE :: 48

finish_font :: proc(f: ^rl.Font) {
	if f.texture.id == 0 {
		return
	}
	rl.GenTextureMipmaps(&f.texture)
	rl.SetTextureFilter(f.texture, rl.TextureFilter.TRILINEAR)
}

// Filters the candidate codepoints down to the glyphs this font actually
// has (missing ones are silently dropped by raylib anyway, but asking for
// them logs "[388/527]" warnings), and drops zero-advance / empty-bitmap
// glyphs (ZWSP, bidi controls, …) whose atlas rects raylib then rejects
// with "ImageFromImage(), rectangle provided not valid".
present_codepoints :: proc(path: string, candidates: [dynamic]rune) -> [dynamic]rune {
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil || len(data) == 0 {
		return candidates
	}
	gcount: c.int = 0
	glyphs := rl.LoadFontData(raw_data(data), c.int(len(data)), FONT_ATLAS_SIZE, cast([^]rune)raw_data(candidates[:]), c.int(len(candidates)), rl.FontType.DEFAULT, &gcount)
	if glyphs == nil || gcount == 0 {
		return candidates
	}
	defer rl.UnloadFontData(glyphs, gcount)
	out := make([dynamic]rune)
	for i in 0..<int(gcount) {
		g := glyphs[i]
		if g.advanceX > 0 && g.image.width > 0 && g.image.height > 0 {
			append(&out, g.value)
		}
	}
	if len(out) == 0 {
		return candidates
	}
	return out
}

load_fonts :: proc() {
	g_font = rl.GetFontDefault()
	g_font_mono = rl.GetFontDefault()
	// Even the fallback default font looks better bilinear-filtered.
	rl.SetTextureFilter(g_font.texture, rl.TextureFilter.BILINEAR)
	when ODIN_OS == .Windows {
		cps := font_codepoints()
		// The coverage probe below (and any residual atlas warning) is
		// expected noise for a font that simply lacks some candidates;
		// keep WARNINGs from other parts of the app visible afterwards.
		rl.SetTraceLogLevel(rl.TraceLogLevel.ERROR)
		defer rl.SetTraceLogLevel(rl.TraceLogLevel.INFO)
		if os.exists(`C:\Windows\Fonts\segoeui.ttf`) {
			fcps := present_codepoints(`C:\Windows\Fonts\segoeui.ttf`, cps)
			f := rl.LoadFontEx(`C:\Windows\Fonts\segoeui.ttf`, FONT_ATLAS_SIZE, cast([^]rune)raw_data(fcps[:]), c.int(len(fcps)))
			if f.texture.id != 0 {
				g_font = f
				finish_font(&g_font)
			}
		}
		for cand in ([]string{`C:\Windows\Fonts\CascadiaMono.ttf`, `C:\Windows\Fonts\CascadiaCode.ttf`, `C:\Windows\Fonts\consola.ttf`}) {
			if os.exists(cand) {
				fcps := present_codepoints(cand, cps)
				cs, _ := strings.clone_to_cstring(cand, context.temp_allocator)
				f := rl.LoadFontEx(cs, FONT_ATLAS_SIZE, cast([^]rune)raw_data(fcps[:]), c.int(len(fcps)))
				if f.texture.id != 0 {
					g_font_mono = f
					finish_font(&g_font_mono)
				}
				break
			}
		}
	}
}

ci :: proc(x: int) -> c.int { return cast(c.int)x }
cf :: proc(x: f32) -> f32 { return x }

text_w :: proc(s: string, size: f32, mono := false) -> f32 {
	f := g_font
	if mono {
		f = g_font_mono
	}
	cs, _ := strings.clone_to_cstring(s, context.temp_allocator)
	v := rl.MeasureTextEx(f, cs, size * g_ui_scale, 0)
	return v.x
}

draw_text :: proc(s: string, x, y: int, size: f32, color: rl.Color, mono := false) {
	f := g_font
	if mono {
		f = g_font_mono
	}
	cs, _ := strings.clone_to_cstring(s, context.temp_allocator)
	rl.DrawTextEx(f, cs, rl.Vector2{f32(x), f32(y)}, size * g_ui_scale, 0, color)
}

line_h :: proc(size: f32) -> f32 { return (size + 5) * g_ui_scale }

// ---------- small helpers ----------

clampi :: proc(v, lo, hi: int) -> int {
	if v < lo { return lo }
	if v > hi { return hi }
	return v
}

clampf :: proc(v, lo, hi: f32) -> f32 {
	if v < lo { return lo }
	if v > hi { return hi }
	return v
}

in_rect :: proc(mx, my: f32, x, y, w, h: f32) -> bool {
	return mx >= x && mx < x + w && my >= y && my < y + h
}

mouse_xy :: proc() -> (f32, f32) {
	p := rl.GetMousePosition()
	return p.x, p.y
}

g_swallow_click: bool

clicked :: proc() -> bool {
	if g_swallow_click {
		g_swallow_click = false
		return false
	}
	return rl.IsMouseButtonPressed(rl.MouseButton.LEFT)
}

// ---------- text wrapping ----------

// Hard-breaks a single long word so it fits max_w (by rune prefix measure).
hard_break_word :: proc(word: string, max_w, size: f32, mono: bool, out: ^[dynamic]string) {
	rest := word
	for len(rest) > 0 && text_w(rest, size, mono) > max_w {
		// longest prefix that fits
		best := 0
		i := 0
		for i < len(rest) {
			_, sz := utf8.decode_rune_in_string(rest[i:])
			if sz <= 0 { sz = 1 }
			i += sz
			if text_w(rest[:i], size, mono) <= max_w {
				best = i
			} else {
				break
			}
		}
		if best == 0 { best = i }
		append(out, strings.clone(rest[:best], context.temp_allocator))
		rest = rest[best:]
	}
	if len(rest) > 0 {
		append(out, strings.clone(rest, context.temp_allocator))
	}
}

// Wraps one logical line (no '\n') into visual rows, greedy by words.
wrap_line :: proc(line: string, max_w, size: f32, mono: bool, indent: string = "") -> [dynamic]string {
	rows := make([dynamic]string, context.temp_allocator)
	if max_w <= 0 {
		append(&rows, strings.concatenate({indent, line}, context.temp_allocator))
		return rows
	}
	// tokenize by spaces (consecutive spaces collapse to one separator)
	words := make([dynamic]string, context.temp_allocator)
	start := -1
	for i := 0; i <= len(line); i += 1 {
		if i == len(line) || line[i] == ' ' {
			if start >= 0 {
				append(&words, line[start:i])
				start = -1
			}
		} else if start < 0 {
			start = i
		}
	}
	if len(words) == 0 {
		append(&rows, strings.clone(indent, context.temp_allocator))
		return rows
	}
	cur := strings.clone(indent, context.temp_allocator)
	space_w := text_w(" ", size, mono)
	for w in words {
		ww := text_w(w, size, mono)
		avail := max_w - text_w(cur, size, mono) - (len(cur) > len(indent) ? space_w : 0)
		if len(cur) > len(indent) && ww > avail {
			append(&rows, cur)
			cur = strings.clone(indent, context.temp_allocator)
			avail = max_w - text_w(cur, size, mono)
		}
		if ww > avail {
			parts := make([dynamic]string, context.temp_allocator)
			hard_break_word(w, avail, size, mono, &parts)
			cur = strings.concatenate({cur, len(cur) > len(indent) ? " " : "", parts[0]}, context.temp_allocator)
			for pi in 1..<len(parts) {
				append(&rows, cur)
				cur = strings.concatenate({indent, parts[pi]}, context.temp_allocator)
			}
			continue
		}
		if len(cur) > len(indent) {
			cur = strings.concatenate({cur, " ", w}, context.temp_allocator)
		} else {
			cur = strings.concatenate({cur, w}, context.temp_allocator)
		}
	}
	append(&rows, cur)
	return rows
}

// Splits text into logical lines (handles \r\n).
logical_lines :: proc(text: string, allocator := context.temp_allocator) -> [dynamic]string {
	lines := make([dynamic]string, allocator)
	start := 0
	for i := 0; i < len(text); i += 1 {
		if text[i] == '\n' {
			end := i
			if end > start && text[end - 1] == '\r' { end -= 1 }
			append(&lines, strings.clone(text[start:end], allocator))
			start = i + 1
		}
	}
	end := len(text)
	if end > start && text[end - 1] == '\r' { end -= 1 }
	append(&lines, strings.clone(text[start:end], allocator))
	return lines
}

lower_contains :: proc(haystack, needle: string) -> bool {
	if len(needle) == 0 { return true }
	h := strings.to_lower(haystack, context.temp_allocator)
	n := strings.to_lower(needle, context.temp_allocator)
	return strings.contains(h, n)
}

// Fuzzy subsequence score: -1 no match, higher is better.
fuzzy_score :: proc(text, query: string) -> int {
	if len(strings.trim_space(query)) == 0 { return 0 }
	t := strings.to_lower(text, context.temp_allocator)
	q := strings.to_lower(query, context.temp_allocator)
	score := 0
	ti := 0
	qi := 0
	consecutive := 0
	word_start := true
	for ti < len(t) && qi < len(q) {
		if t[ti] == q[qi] {
			score += 1 + consecutive * 2
			if word_start { score += 3 }
			consecutive += 1
			qi += 1
			word_start = false
		} else {
			consecutive = 0
			word_start = t[ti] == '/' || t[ti] == '\\' || t[ti] == '_' || t[ti] == ' ' || t[ti] == '.'
		}
		ti += 1
	}
	if qi < len(q) { return -1 }
	return score - len(t) / 16
}
