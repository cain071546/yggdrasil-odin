package ui

// Data model for the rebuilt raylib UI: sessions, chat messages,
// activity steps, editor tabs, explorer rows and cross-thread queues.

import rl "vendor:raylib"
import "core:fmt"
import "core:sync"
import "core:thread"

import yggdrasil "../yggdrasil"

Focus :: enum { none, composer, editor, find_input, explorer_filter, palette, prompt_input, terminal, session_filter, settings_input, question_input, models_search }

Local_Model_View :: struct {
	name:         string,
	path:         string,
	size:         i64, // total incl. split parts
	fit_label:    string,
	notes:        string,
	ctx:          u32, // effective ctx (override or fit-suggested)
	ctx_max:      u32, // GGUF native context length (0 = unknown)
	ctx_override: u32, // per-model user override (0 = auto)
	kv_type:      string,
	ngl:          int,
	threads:      int,
	mmproj_path:  string,
	mmproj_size:  i64,
	engram_path:  string,
}

Panel_Kind :: enum { files, sessions, changes }

Right_Mode :: enum { editor, diff }

Drag_Kind :: enum { none, left_split, right_split }

Msg_Kind :: enum { user, assistant, reasoning, activity, notice }

Row_Style :: enum { normal, heading, code, dim, bullet }

Step :: struct {
	call_id:     string,
	tool_name:   string,
	args_text:   string,
	output:      string,
	is_error:    bool,
	done:        bool,
	duration_ms: u64,
	expanded:    bool,
}

Cache_Row :: struct {
	text:  string,
	style: Row_Style,
}

Message :: struct {
	kind:      Msg_Kind,
	text:      string,
	steps:     [dynamic]Step,
	expanded:  bool, // reasoning / activity group open
	time_ms:   u64,
	cache_rows: [dynamic]Cache_Row,
	cache_w:   int,
}

Session :: struct {
	id:             int,
	title:          string,
	pinned:         bool,
	archived:       bool,
	created_ms:     u64,
	updated_ms:     u64,
	messages:       [dynamic]Message,
	loop_messages:  [dynamic]yggdrasil.Chat_Message, // saved provider history while inactive
	prompt_tokens:  u64,
	completion_tokens: u64,
	total_tokens:   u64,
	tool_calls:     u64,
}

Editor_Tab :: struct {
	rel:         string,
	abs:         string,
	lines:       [dynamic]string,
	newline:     string,
	baseline:    string,
	dirty:       bool,
	read_only:   bool,
	is_markdown: bool,
	preview_md:  bool, // markdown rendered preview instead of source
	is_image:    bool,
	texture:     rl.Texture2D,
	tex_loaded:  bool,
	tex_w:       int,
	tex_h:       int,
	size_bytes:  int,
	cursor_line: int,
	cursor_col:  int, // byte column in line
	sel_line:    int, // selection anchor (valid when sel_active)
	sel_col:     int,
	sel_active:  bool,
	dragging:    bool,
	first_line:  int,
	scroll_x:    f32,
	undo_stack:  [dynamic]string,
	redo_stack:  [dynamic]string,
	last_snap_ms: u64,
	// indent-based code folding (editor analog of CodeMirror folding)
	folds:          [dynamic]Fold_Range,
	fold_collapsed: map[int]bool, // fold start line -> collapsed?
	folds_dirty:    bool,
	folds_computed: bool,
}

Fold_Range :: struct {
	start: int, // first line (header, always visible)
	end:   int, // last hidden line when collapsed
}

Tree_Row :: struct {
	name:  string,
	rel:   string,
	is_dir: bool,
	depth: int,
}

Git_Change :: struct {
	code: string, // two-char XY status
	path: string,
}

Queued_Prompt :: struct {
	id:   int,
	text: string,
}

Inbox_Kind :: enum { agent, done, file_change, term, hf, startup }

Term_Job :: struct {
	app:     ^App,
	cwd:     string,
	cmd:     string,
	shell:   string,
	scratch: rawptr, // ^mem.Scratch owned by this job's thread context
}

// One terminal tab's saved state (the App's term_* fields hold the active
// session; snapshots are swapped in/out on tab switch).
Term_Session :: struct {
	name:   string,
	shell:  string, // cmd | powershell | pwsh | git-bash | wsl
	lines:  [dynamic]string,
	input:  string,
	cursor: int,
	cwd:    string,
	scroll: f32,
	stick:  bool,
}

Inbox_Event :: struct {
	kind: Inbox_Kind,
	ev:   yggdrasil.Agent_Event,
	sub:  bool, // from a delegate subagent
	ok:   bool, // run success (kind == done)
	path: string, // file_change path
	job:  rawptr, // hf job payload (kind == hf)
}

Prompt_Action :: enum {
	none,
	goto_line,
	rename_session,
	new_file,
	new_folder,
	rename_file,
	confirm_delete_file,
	confirm_close_tab,
	set_model,
	set_provider,
	git_commit,
	git_branch,
	search_replace_hint,
}

Palette_Action :: enum {
	none,
	new_chat,
	toggle_theme,
	toggle_left,
	toggle_right,
	toggle_auto,
	save_file,
	undo,
	clear_chat,
	open_changes,
	focus_files,
	toggle_terminal,
	cycle_scale,
	export_chat,
	regenerate,
	open_settings,
	open_models,
}

Menu_Action :: enum { none, open, attach, rename, delete, reveal, new_file_here, new_folder_here, terminal_here }

App :: struct {
	// core wiring
	workspace:     string,
	cwd:           string,
	ctx:           yggdrasil.Agent_Context,
	provider:      yggdrasil.Llm_Provider,
	provider_type: yggdrasil.Provider_Type,
	provider_name: string,
	model:         string,
	mode:          yggdrasil.Agent_Mode,
	loop:          yggdrasil.Agent_Loop,
	tool_ctx:      yggdrasil.Tool_Context,
	perm_engine:   ^yggdrasil.Permission_Engine,
	checkpoints:   yggdrasil.Checkpoint_Manager,
	auto_approve:  bool,
	cancel_flag:   bool,
	llama_rt:      ^yggdrasil.Llama_Runtime,
	llama_error:   string,
	swap_mode:     bool,
	auto_local:    bool,
	mcp:           ^yggdrasil.Mcp_Manager,
	question_prompt: string,
	question_state:  int, // 0 none, 1 pending, 2 answered
	question_answer: string,
	question_dismissed: bool,
	question_text:   string,
	question_cursor: int,
	question_prev_focus: Focus,
	ui_scale:      f32,
	ctx_window:    u32,
	started_ms:    u64,
	turns:         u64,
	tool_ok:       u64,
	tool_failed:   u64,

	// threading (worker owns the agent loop while busy; UI drains inbox)
	worker_thread: ^thread.Thread,
	mtx:           sync.Mutex,
	inbox:         [dynamic]Inbox_Event,
	busy:          bool,
	quit:          bool,
	pending_prompt: string,
	has_pending:   bool,
	approval_prompt: string,
	approval_state:  int, // 0 none, 1 pending, 2 allow, 3 deny
	status_text:     string,

	// sessions
	sessions:    [dynamic]Session,
	cur:         int, // index into sessions, -1 = none yet
	next_id:     int,
	rename_idx:  int, // session being renamed inline, -1 none

	// layout / theme
	theme_dark:  bool,
	show_left:   bool,
	show_right:  bool,
	panel:       Panel_Kind,
	left_w:      int,
	right_w:     int,
	right_mode:  Right_Mode,
	drag:        Drag_Kind,
	drag_start_x: int,
	drag_start_w: int,

	// explorer
	tree_rows:     [dynamic]Tree_Row,
	flat_files:    [dynamic]string,
	expanded:      map[string]bool,
	ignore_pats:   [dynamic]string,
	explorer_scroll: f32,
	filter_text:   string,
	filter_cursor: int,
	selected_rel:  string,
	revision:      int,

	// git changes
	git_changes:   [dynamic]Git_Change,
	git_branch:    string,
	diff_path:     string,
	diff_lines:    [dynamic]string,
	diff_scroll:   f32,

	// chat
	chat_scroll:   f32,
	chat_stick:    bool,
	turn_activity_idx: int, // message index of current activity group, -1 none

	// composer
	composer:      string,
	composer_cursor: int,
	composer_draft: string,
	history:       [dynamic]string,
	hist_idx:      int,
	queued:        [dynamic]Queued_Prompt,
	next_queue_id: int,

	// mentions (@file / /slash popover)
	mention_kind:  int, // 0 none, 1 file (@), 2 slash (/)
	mention_start: int,
	mention_idx:   int,
	mention_dismissed_at: int, // composer cursor pos when dismissed (-1 = never)

	// editor
	tabs:       [dynamic]Editor_Tab,
	active_tab: int,
	find_open:  bool,
	find_text:  string,
	find_cursor: int,
	find_idx:   int, // current match ordinal (1-based cycle state)

	// overlays
	focus:         Focus,
	palette_open:  bool,
	palette_text:  string,
	palette_idx:   int,
	prompt_open:   bool,
	prompt_label:  string,
	prompt_text:   string,
	prompt_cursor: int,
	prompt_action: Prompt_Action,
	prompt_arg:    string,
	prompt_arg2:   string,
	// set_model prompt dropdown: selectable model names (served swap ids
	// or installed local models), click fills prompt_text
	prompt_models:        [dynamic]string,
	prompt_models_scroll: f32,
	menu_open:     bool,
	menu_x:        int,
	menu_y:        int,
	menu_rel:      string,
	menu_is_dir:   bool,

	notice: string, // transient toast/status line text
	notice_ms: u64,

	// terminal dock
	show_term:      bool,
	term_lines:     [dynamic]string,
	term_input:     string,
	term_cursor:    int,
	term_cwd:       string,
	term_scroll:    f32,
	term_stick:     bool,
	term_busy:      bool,
	term_sessions:  [dynamic]Term_Session,
	term_cur:       int,
	term_shell:     string,

	// sessions filter / edit-resend
	session_filter: string,
	session_filter_cursor: int,
	edit_from_idx:  int,

	// settings overlay
	settings_open:  bool,
	set_field:      int, // 0 provider, 1 model, 2 api key, 3 models folder
	set_text:       [4]string,
	set_cur:        [4]int,

	// git actions
	git_log_lines:  [dynamic]string,
	show_git_log:   bool,

	// models modal (HuggingFace + local fit/bench)
	models_open:      bool,
	models_dir:       string, // effective dir (CLI arg > persisted pref > default)
	models_dir_pref:  string, // persisted Settings choice ("" = default)
	hf_query:         string,
	hf_query_cursor:  int,
	hf_results:       []yggdrasil.Hf_Repo,
	hf_files:         []yggdrasil.Hf_File,
	hf_selected_repo: string,
	hf_busy:          string,
	hf_error:         string,
	hf_scroll:        f32,
	hf_files_scroll:  f32,
	models_scroll:    f32,
	hw_info:          yggdrasil.Hardware_Info,
	hw_loaded:        bool,
	local_models:     [dynamic]Local_Model_View,
	bench_results:    []yggdrasil.Bench_Result,
	dl_active:        bool,
	dl_name:          string,
	dl_done:          i64,
	dl_total:         i64,
	dl_cancel:        bool,
	dl_last_done:     i64,
	dl_last_ms:       u64,
	dl_speed:         f64,
	startup_ready:    bool,
	default_model_path: string,
	model_ctx:        map[string]u32, // per-model ctx overrides by abs path

	// persistence
	persist_dirty: bool,
	last_persist_ms: u64,
}

g_app: ^App

is_busy :: proc(app: ^App) -> bool {
	sync.mutex_lock(&app.mtx)
	defer sync.mutex_unlock(&app.mtx)
	return app.busy
}

cur_session :: proc(app: ^App) -> ^Session {
	if app.cur < 0 || app.cur >= len(app.sessions) {
		return nil
	}
	return &app.sessions[app.cur]
}

toast :: proc(app: ^App, msg: string) {
	app.notice = msg
	app.notice_ms = yggdrasil.now_ms()
}

set_ui_scale :: proc(app: ^App, s: f32) {
	app.ui_scale = s
	g_ui_scale = s
	app.persist_dirty = true
}

cycle_ui_scale :: proc(app: ^App, dir: int) {
	steps := [4]f32{1.0, 1.25, 1.5, 1.75}
	idx := 0
	for v, i in steps {
		if v == app.ui_scale {
			idx = i
			break
		}
		if v < app.ui_scale {
			idx = i
		}
	}
	idx = clampi(idx + dir, 0, len(steps) - 1)
	set_ui_scale(app, steps[idx])
	toast(app, fmt.aprintf("UI scale %d%% (Ctrl+= / Ctrl+-)", int(steps[idx] * 100)))
}
