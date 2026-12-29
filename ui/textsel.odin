package ui

// Key repeat and select-all for the text fields.

import rl "vendor:raylib"
import "core:strings"

// True on the first press and on every auto-repeat while the key is held.
key_hit :: proc(key: rl.KeyboardKey) -> bool {
	return rl.IsKeyPressed(key) || rl.IsKeyPressedRepeat(key)
}

g_select_all: bool
g_select_focus: Focus

select_all :: proc(app: ^App) {
	g_select_all = true
	g_select_focus = app.focus
}

is_all_selected :: proc(app: ^App) -> bool {
	return g_select_all && g_select_focus == app.focus
}

// A click or a change of field drops the selection.
update_selection :: proc(app: ^App) {
	if app.focus != g_select_focus || rl.IsMouseButtonPressed(rl.MouseButton.LEFT) || rl.IsKeyPressed(rl.KeyboardKey.TAB) {
		g_select_all = false
	}
}

copy_to_clipboard :: proc(s: string) {
	rl.SetClipboardText(strings.clone_to_cstring(s, context.temp_allocator))
}

// Highlight behind a single-line field; call before drawing its text.
field_highlight :: proc(app: ^App, focus: Focus, x, y: int, shown: string, size: f32, mono := false) {
	if app.focus != focus || !is_all_selected(app) || len(shown) == 0 {
		return
	}
	rl.DrawRectangle(ci(x), ci(y), ci(int(text_w(shown, size, mono))), ci(int(line_h(size))), g_theme.sel_bg)
}
