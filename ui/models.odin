package ui

// Models modal (locode Library-style): search HuggingFace for GGUF models,
// pick a quant file with a hardware-fit assessment, download it (resumable,
// SHA-256 verified), load local models into the current provider/swap, and
// benchmark models in-place via llama-server timings. All slow work runs on
// background threads with per-job scratch allocators and reports back
// through the UI inbox (kind .hf).

import rl "vendor:raylib"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"

import yggdrasil "../yggdrasil"

Hf_Job :: struct {
	app:        ^App,
	kind:       int, // 0 search, 1 list, 2 download, 3 load, 4 bench
	scratch:    rawptr,
	query:      string,
	repo:       string,
	file_name:  string,
	file_size:  i64,
	sha256:     string,
	parts:      []yggdrasil.Hf_File, // split-shard group for downloads (kind 2)
	dest_dir:   string,
	model_path: string,
	cfg:        yggdrasil.Llama_Config,
	old_rt:     ^yggdrasil.Llama_Runtime,
	new_rt:     ^yggdrasil.Llama_Runtime,
	bench:      yggdrasil.Bench_Result,
	err:        string,
}

Dl_Parts_Ctx :: struct {
	app:   ^App,
	base:  i64,
	total: i64,
}

ui_dl_progress_parts_cb :: proc(ctx: rawptr, done: i64, total: i64) {
	c := cast(^Dl_Parts_Ctx)ctx
	sync.mutex_lock(&c.app.mtx)
	c.app.dl_done = c.base + done
	if c.total > 0 {
		c.app.dl_total = c.total
	} else {
		c.app.dl_total = total
	}
	sync.mutex_unlock(&c.app.mtx)
}

new_hf_job :: proc(app: ^App, kind: int) -> ^Hf_Job {
	job := new(Hf_Job)
	job.app = app
	job.kind = kind
	scratch := new(mem.Scratch)
	_ = mem.scratch_init(scratch, 4_000_000)
	job.scratch = scratch
	return job
}

start_hf_thread :: proc(job: ^Hf_Job) {
	wctx := context
	wctx.temp_allocator = mem.scratch_allocator(cast(^mem.Scratch)job.scratch)
	thread.create_and_start_with_data(job, hf_job_proc, wctx)
}

hf_job_finish :: proc(job: ^Hf_Job) {
	if job.scratch != nil {
		mem.scratch_destroy(cast(^mem.Scratch)job.scratch)
		free(cast(^mem.Scratch)job.scratch)
		job.scratch = nil
	}
	push_inbox(job.app, Inbox_Event{kind = .hf, job = job})
}

hf_job_proc :: proc(data: rawptr) {
	job := cast(^Hf_Job)data
	app := job.app
	switch job.kind {
	case 0:
		repos, err := yggdrasil.hf_search(job.query, 30)
		sync.mutex_lock(&app.mtx)
		app.hf_results = repos
		job.err = err
		sync.mutex_unlock(&app.mtx)
	case 1:
		files, err := yggdrasil.hf_list_files(job.repo)
		sync.mutex_lock(&app.mtx)
		app.hf_files = files
		job.err = err
		sync.mutex_unlock(&app.mtx)
	case 2:
		if len(job.parts) > 1 {
			// split shard set: sequential parts, cumulative progress
			base: i64 = 0
			total: i64 = 0
			for p in job.parts {
				total += p.size
			}
			for p in job.parts {
				dctx := Dl_Parts_Ctx{app = app, base = base, total = total}
				_, derr := yggdrasil.hf_download(job.repo, p.name, job.dest_dir, p.sha256, p.size, ui_dl_progress_parts_cb, &dctx, &app.dl_cancel)
				if len(derr) > 0 {
					job.err = derr
					break
				}
				base += p.size
			}
		} else {
			_, derr := yggdrasil.hf_download(job.repo, job.file_name, job.dest_dir, job.sha256, job.file_size, ui_dl_progress_cb, app, &app.dl_cancel)
			job.err = derr
		}
	case 3:
		if job.old_rt != nil && job.old_rt.owned {
			yggdrasil.llama_runtime_stop(job.old_rt)
			job.old_rt = nil
		}
		rt, lerr := yggdrasil.llama_runtime_ensure(job.cfg)
		job.new_rt = rt
		job.err = lerr
	case 4:
		job.bench = yggdrasil.llama_bench_model(job.cfg)
		if len(job.bench.error) > 0 {
			job.err = job.bench.error
		}
	}
	hf_job_finish(job)
}

ui_dl_progress_cb :: proc(ctx: rawptr, done: i64, total: i64) {
	app := cast(^App)ctx
	sync.mutex_lock(&app.mtx)
	app.dl_done = done
	if total > 0 {
		app.dl_total = total
	}
	sync.mutex_unlock(&app.mtx)
}

start_hf_search :: proc(app: ^App) {
	if len(app.hf_busy) > 0 {
		return
	}
	job := new_hf_job(app, 0)
	job.query = strings.trim_space(app.hf_query)
	app.hf_busy = "Searching HuggingFace…"
	app.hf_error = ""
	app.hf_results = nil
	app.hf_files = nil
	app.hf_selected_repo = ""
	start_hf_thread(job)
}

start_hf_list :: proc(app: ^App, repo: string) {
	if len(app.hf_busy) > 0 {
		return
	}
	app.hf_selected_repo = repo
	app.hf_files = nil
	app.hf_busy = "Listing files…"
	app.hf_error = ""
	job := new_hf_job(app, 1)
	job.repo = repo
	start_hf_thread(job)
}

hf_split_group_files :: proc(files: []yggdrasil.Hf_File, wanted: yggdrasil.Hf_File) -> []yggdrasil.Hf_File {
	sp := yggdrasil.gguf_parse_split_name(wanted.name)
	if !sp.ok {
		one := make([dynamic]yggdrasil.Hf_File)
		append(&one, wanted)
		return one[:]
	}
	parts := make([dynamic]yggdrasil.Hf_File)
	for f in files {
		fp := yggdrasil.gguf_parse_split_name(f.name)
		if fp.ok && fp.count == sp.count && strings.equal_fold(fp.prefix, sp.prefix) {
			append(&parts, f)
		}
	}
	if len(parts) == 0 {
		append(&parts, wanted)
	}
	// sort by shard index
	for i in 1..<len(parts) {
		for j := i; j > 0; j -= 1 {
			if yggdrasil.gguf_parse_split_name(parts[j].name).index < yggdrasil.gguf_parse_split_name(parts[j - 1].name).index {
				parts[j], parts[j - 1] = parts[j - 1], parts[j]
			} else {
				break
			}
		}
	}
	return parts[:]
}

start_hf_download :: proc(app: ^App, f: yggdrasil.Hf_File) {
	if app.dl_active || len(app.hf_busy) > 0 {
		toast(app, "Another model task is already running.")
		return
	}
	parts := hf_split_group_files(app.hf_files, f)
	total: i64 = 0
	for p in parts {
		total += p.size
	}
	app.dl_active = true
	app.dl_cancel = false
	app.dl_name = len(parts) > 1 ? fmt.aprintf("%s (+%d parts)", f.name, len(parts) - 1) : f.name
	app.dl_done = 0
	app.dl_total = total > 0 ? total : f.size
	app.dl_last_done = 0
	app.dl_last_ms = yggdrasil.now_ms()
	app.dl_speed = 0
	app.hf_busy = "Downloading…"
	job := new_hf_job(app, 2)
	job.repo = app.hf_selected_repo
	job.file_name = f.name
	job.file_size = f.size
	job.sha256 = f.sha256
	job.parts = parts
	job.dest_dir = app.models_dir
	start_hf_thread(job)
}

start_load_model :: proc(app: ^App, lm: Local_Model_View) {
	if is_busy(app) {
		toast(app, "Stop the running task before loading a model.")
		return
	}
	if app.swap_mode {
		names := yggdrasil.llama_swap_model_names(app.provider.api_base)
		for n in names {
			if n == lm.name {
				yggdrasil.provider_set_model(&app.provider, n)
				app.model = n
				app.ctx.model = n
				toast(app, fmt.aprintf("Switched model to %s (swap hot-swaps on next request)", n))
				return
			}
		}
		toast(app, fmt.aprintf("x '%s' is not in the running llama-swap config. Restart with --swap --models-dir <dir> containing it.", lm.name))
		return
	}
	if len(app.hf_busy) > 0 {
		toast(app, "Another model task is already running.")
		return
	}
	cfg := yggdrasil.llama_config_defaults()
	cfg.model_path = lm.path
	cfg.ctx_size = lm.ctx
	cfg.gpu_layers = lm.ngl
	cfg.kv_type = lm.kv_type
	cfg.threads = lm.threads
	cfg.mmproj_path = lm.mmproj_path
	cfg.engram_path = lm.engram_path
	if app.llama_rt != nil {
		cfg.port = app.llama_rt.port
	}
	job := new_hf_job(app, 3)
	job.cfg = cfg
	job.old_rt = app.llama_rt
	app.llama_rt = nil
	app.hf_busy = "Loading model…"
	start_hf_thread(job)
}

start_bench_model :: proc(app: ^App, lm: Local_Model_View) {
	if len(app.hf_busy) > 0 {
		toast(app, "Another model task is already running.")
		return
	}
	cfg := yggdrasil.llama_config_defaults()
	cfg.model_path = lm.path
	cfg.ctx_size = lm.ctx > 0 ? lm.ctx : 8192
	cfg.gpu_layers = lm.ngl
	cfg.kv_type = lm.kv_type
	cfg.threads = lm.threads
	cfg.mmproj_path = lm.mmproj_path
	cfg.engram_path = lm.engram_path
	cfg.port = 18099
	job := new_hf_job(app, 4)
	job.cfg = cfg
	app.hf_busy = "Benchmarking…"
	start_hf_thread(job)
}

handle_hf_job :: proc(app: ^App, raw: rawptr) {
	job := cast(^Hf_Job)raw
	defer {
		free(job)
	}
	switch job.kind {
	case 0, 1:
		app.hf_busy = ""
		if len(job.err) > 0 {
			app.hf_error = job.err
		}
	case 2:
		app.hf_busy = ""
		app.dl_active = false
		if len(job.err) > 0 {
			if job.err == "download cancelled (partial .part file kept for resume)" {
				toast(app, "Download cancelled — partial file kept for resume.")
			} else {
				app.hf_error = job.err
				toast(app, fmt.aprintf("x Download failed: %s", job.err))
			}
		} else {
			toast(app, fmt.aprintf("Downloaded %s", job.file_name))
			refresh_local_models(app)
		}
	case 3:
		app.hf_busy = ""
		if len(job.err) > 0 || job.new_rt == nil {
			app.hf_error = job.err
			toast(app, fmt.aprintf("x Model load failed: %s", job.err))
			// note: any previously owned runtime was already stopped by the job
			app.llama_rt = nil
			break
		}
		rt := job.new_rt
		app.llama_rt = rt
		app.swap_mode = false
		app.provider_type = .llamacpp
		app.provider_name = "llamacpp"
		app.ctx.provider = yggdrasil.Provider_Type.llamacpp
		app.ctx.api_base = rt.api_base
		app.ctx.model = rt.alias
		app.ctx.num_ctx = job.cfg.ctx_size
		app.ctx_window = job.cfg.ctx_size
		app.model = rt.alias
		app.provider = yggdrasil.build_llm_provider(&app.ctx)
		app.model = yggdrasil.provider_get_model(&app.provider)
		toast(app, fmt.aprintf("Loaded model %s on %s", rt.alias, rt.api_base))
	case 4:
		app.hf_busy = ""
		if len(job.err) > 0 && job.bench.gen_tps == 0 {
			app.hf_error = job.err
			toast(app, fmt.aprintf("x Benchmark failed: %s", job.err))
			break
		}
		arr := make([dynamic]yggdrasil.Bench_Result)
		append(&arr, ..app.bench_results)
		append(&arr, job.bench)
		app.bench_results = arr[:]
		toast(app, fmt.aprintf("Bench %s: prefill %.0f tok/s · gen %.0f tok/s", filepath_base(job.bench.model_path), job.bench.prefill_tps, job.bench.gen_tps))
	}
}

filepath_base :: proc(p: string) -> string {
	n := norm_slashes(p)
	if idx := strings.last_index_byte(n, '/'); idx >= 0 {
		return n[idx + 1:]
	}
	return n
}

refresh_local_models :: proc(app: ^App) {
	if !app.hw_loaded {
		app.hw_info = yggdrasil.detect_hardware()
		app.hw_loaded = true
	}
	clear(&app.local_models)
	seen := make(map[string]bool)
	seen_names := make(map[string]bool)
	// Same discovery dirs as startup auto-local (app dir + C:\models etc.)
	// so every model startup can load is also listed/settable here.
	dirs := yggdrasil.llama_local_model_dirs(app.models_dir)
	for d in dirs {
		if len(d) == 0 {
			continue
		}
		for m in yggdrasil.llama_swap_scan_models(d) {
			if seen[m.model_path] {
				continue
			}
			seen[m.model_path] = true
			gg, _ := yggdrasil.gguf_info_for_file(m.model_path)
			total_size := m.size
			if total_size == 0 {
				total_size = yggdrasil.gguf_split_total_size(m.model_path)
			}
			mm_size: i64 = 0
			if len(m.mmproj) > 0 {
				if st, sok := os_stat_size(m.mmproj); sok {
					mm_size = st
				}
			}
			ctx_override: u32 = 0
			if app.model_ctx != nil {
				ctx_override = app.model_ctx[m.model_path]
			}
			fit := yggdrasil.assess_fit(app.hw_info, total_size + mm_size, gg, ctx_override)
			name := m.name
			if len(gg.name) > 0 && !seen_names[gg.name] {
				name = gg.name
			}
			seen_names[name] = true
			notes := fit.notes
			if len(m.mmproj) > 0 {
				notes = strings.concatenate({notes, " · vision projector attached"})
			}
			if len(m.engram_path) > 0 {
				notes = strings.concatenate({notes, " · engram on SSD (--ple)"})
			}
			append(&app.local_models, Local_Model_View{
				name = strings.clone(name), path = strings.clone(m.model_path), size = total_size,
				fit_label = strings.clone(fit.label), notes = strings.clone(notes),
				ctx = fit.ctx, ctx_max = gg.context_length, ctx_override = ctx_override,
				kv_type = strings.clone(fit.kv_type), ngl = fit.gpu_layers, threads = fit.threads,
				mmproj_path = strings.clone(m.mmproj), mmproj_size = mm_size, engram_path = strings.clone(m.engram_path),
			})
		}
	}
	// sort by name (insertion)
	for i in 1..<len(app.local_models) {
		for j := i; j > 0 && app.local_models[j].name < app.local_models[j - 1].name; j -= 1 {
			app.local_models[j], app.local_models[j - 1] = app.local_models[j - 1], app.local_models[j]
		}
	}
}

open_models :: proc(app: ^App) {
	app.models_open = true
	if !app.hw_loaded {
		app.hw_info = yggdrasil.detect_hardware()
		app.hw_loaded = true
	}
	refresh_local_models(app)
	app.focus = .models_search
	app.hf_query_cursor = len(app.hf_query)
}

fmt_ctx_label :: proc(v: u32) -> string {
	if v >= 1024 && v % 1024 == 0 {
		return fmt.tprintf("%dk", v / 1024)
	}
	return fmt.tprintf("%d", v)
}

// Cycles per-model ctx override: auto → presets (≤ native max) → auto.
cycle_model_ctx :: proc(app: ^App, idx: int) {
	if idx < 0 || idx >= len(app.local_models) {
		return
	}
	lm := app.local_models[idx]
	presets := [7]u32{4096, 8192, 16384, 32768, 65536, 131072, 262144}
	cur := lm.ctx_override != 0 ? lm.ctx_override : lm.ctx
	next: u32 = 0
	for p in presets {
		if p > cur && (lm.ctx_max == 0 || p <= lm.ctx_max) {
			next = p
			break
		}
	}
	if app.model_ctx == nil {
		app.model_ctx = make(map[string]u32)
	}
	if next == 0 {
		delete_key(&app.model_ctx, lm.path)
		toast(app, fmt.aprintf("Ctx for %s: auto", lm.name))
	} else {
		app.model_ctx[lm.path] = next
		toast(app, fmt.aprintf("Ctx for %s: %s (applies on next load)", lm.name, fmt_ctx_label(next)))
	}
	app.persist_dirty = true
	refresh_local_models(app)
}

os_stat_size :: proc(p: string) -> (i64, bool) {
	st, err := os.stat(p, context.temp_allocator)
	if err != nil {
		return 0, false
	}
	return st.size, true
}

fit_color :: proc(label: string) -> rl.Color {
	th := g_theme
	switch label {
	case "Fits VRAM": return th.ok
	case "Tight VRAM": return th.warn
	case "RAM offload": return th.accent2
	case "RAM OK (GPU unknown)": return th.accent2
	case: return th.err
	}
}

draw_models_modal :: proc(app: ^App, L: Layout) {
	th := g_theme
	mx, my := mouse_xy()
	fill_rect(0, 0, f32(L.w), f32(L.h), th.overlay)
	pw := min(880, L.w - 32)
	ph := min(620, L.h - 48)
	px := (L.w - pw) / 2
	py := (L.h - ph) / 2
	soft_shadow(f32(px), f32(py), f32(pw), f32(ph), 14, 28, th.shadow, 10)
	fill_round(f32(px), f32(py), f32(pw), f32(ph), 14, th.panel)
	stroke_round(f32(px), f32(py), f32(pw), f32(ph), 14, 1, th.border_strong)
	// header
	fill_round(f32(px + 18), f32(py + 12), 30, 30, 8, th.accent_soft)
	draw_icon(.cube, f32(px + 33), f32(py + 27), 15, th.accent2)
	draw_text("Models", px + 58, py + 17, 17, th.fg)
	hw := app.hw_info
	hw_line := fmt.tprintf("%s · %d cores · RAM %s (free %s) · %s (%s VRAM)", hw.cpu_name, hw.cpu_cores, yggdrasil.fmt_bytes(hw.total_ram), yggdrasil.fmt_bytes(hw.free_ram), hw.gpu_name, hw.vram_total > 0 ? yggdrasil.fmt_bytes(hw.vram_total) : "?")
	draw_text(fit_text(hw_line, f32(pw - 136 - 54), 12), px + 136, py + 21, 12, th.muted)
	if icon_button(.x, px + pw - 42, py + 12, 28, 28, false, "Close  (Esc)", icon_size = 13) {
		app.models_open = false
		app.focus = .composer
		return
	}
	hline(f32(px + 1), f32(py + 52), f32(pw - 2), th.border)
	// search row
	sy := py + 64
	sx, sw, sh := px + 18, pw - 140, 32
	s_focused := app.focus == .models_search
	fill_round(f32(sx), f32(sy), f32(sw), f32(sh), 9, th.input_bg)
	stroke_round(f32(sx), f32(sy), f32(sw), f32(sh), 9, s_focused ? 1.5 : 1, s_focused ? th.accent : th.border)
	draw_icon(.search, f32(sx + 17), f32(sy) + f32(sh) / 2, 13, s_focused ? th.fg_dim : th.muted)
	htx := sx + 32
	hty := sy + int((f32(sh) - text_h("Ag", 14)) / 2)
	if len(app.hf_query) == 0 && !s_focused {
		draw_text("Search HuggingFace GGUF models… (e.g. qwen3 4b gguf)", htx, hty, 14, th.muted)
	} else {
		vis_q := fit_text(app.hf_query, f32(sw - 50), 14)
		field_highlight(app, .models_search, htx, hty, vis_q, 14)
		draw_text(vis_q, htx, hty, 14, th.fg)
		if s_focused && int(rl.GetTime() * 2) % 2 == 0 {
			cx := htx + int(text_w(vis_q, 14)) + 1
			rl.DrawLineEx(rl.Vector2{f32(cx), f32(sy + 7)}, rl.Vector2{f32(cx), f32(sy + sh - 7)}, 1.6, th.accent2)
		}
	}
	if clicked() && in_rect(mx, my, f32(sx), f32(sy), f32(sw), f32(sh)) {
		app.focus = .models_search
		app.hf_query_cursor = len(app.hf_query)
	}
	if ed_button_icon("Search", .search, px + pw - 104, sy, 86, sh, len(app.hf_busy) == 0, primary = true) {
		start_hf_search(app)
	}
	// status / error line
	status_y := sy + sh + 6
	status := app.hf_busy
	if len(status) == 0 && len(app.hf_error) > 0 {
		status = app.hf_error
	}
	if len(status) > 0 {
		is_err := len(app.hf_error) > 0 && len(app.hf_busy) == 0
		s2 := fit_text(status, f32(pw - 68), 12)
		if is_err {
			draw_icon(.warning, f32(px + 25), f32(status_y) + 8, 11, th.err)
			draw_text(s2, px + 38, status_y + 1, 12, th.err)
		} else {
			draw_spinner(f32(px + 25), f32(status_y) + 8, 5, th.accent2, 1.6)
			draw_text(s2, px + 38, status_y + 1, 12, th.muted)
		}
	}

	panes_y := status_y + 26
	panes_h := ph - (panes_y - py) - 92
	left_x := px + 18
	left_w := 290
	right_x := left_x + left_w + 12
	right_w := pw - (right_x - px) - 18

	// ---- left: HF results ----
	draw_section_label("HuggingFace results", left_x + 2, panes_y, th.muted)
	list_y := panes_y + 20
	list_h := panes_h - 20
	well_in := 4
	fill_round(f32(left_x), f32(list_y), f32(left_w), f32(list_h), 10, th.input_bg)
	stroke_round(f32(left_x), f32(list_y), f32(left_w), f32(list_h), 10, 1, th.border)
	inner_y := list_y + well_in
	inner_h := max(20, list_h - well_in * 2)
	inner_x := left_x + well_in
	inner_w := left_w - well_in * 2
	wheel := rl.GetMouseWheelMove()
	if in_rect(mx, my, f32(left_x), f32(list_y), f32(left_w), f32(list_h)) && wheel != 0 {
		app.hf_scroll -= wheel * 48
		if app.hf_scroll < 0 { app.hf_scroll = 0 }
	}
	row_h := 42
	total_h := f32(len(app.hf_results) * row_h)
	if total_h > f32(inner_h) {
		app.hf_scroll = clampf(app.hf_scroll, 0, total_h - f32(inner_h))
	} else {
		app.hf_scroll = 0
	}
	rl.BeginScissorMode(ci(left_x + 2), ci(inner_y), ci(left_w - 4), ci(inner_h))
	for ri in 0..<len(app.hf_results) {
		r := app.hf_results[ri]
		ry := inner_y - int(app.hf_scroll) + ri * row_h
		if ry + row_h < inner_y || ry > inner_y + inner_h {
			continue
		}
		hover := in_rect(mx, my, f32(inner_x), f32(ry), f32(inner_w), f32(row_h))
		sel := r.id == app.hf_selected_repo
		if sel {
			fill_round(f32(inner_x), f32(ry), f32(inner_w), f32(row_h - 4), 7, th.accent_soft)
			fill_round(f32(inner_x + 2), f32(ry + 8), 3, f32(row_h - 20), 1.5, th.accent2)
		} else if hover {
			fill_round(f32(inner_x), f32(ry), f32(inner_w), f32(row_h - 4), 7, th.hover)
		}
		if hover { pointer_cursor() }
		lbl := fit_text(r.id, f32(inner_w - 26), 13, true)
		draw_text(lbl, inner_x + 13, ry + 6, 13, sel || hover ? th.fg : th.fg_dim, mono = true)
		draw_text(fmt.tprintf("%d downloads · %d likes", r.downloads, r.likes), inner_x + 13, ry + 24, 11, th.muted)
		if hover && clicked() {
			start_hf_list(app, r.id)
		}
	}
	rl.EndScissorMode()
	if total_h > f32(inner_h) {
		thumb_h := max(20, f32(inner_h) * f32(inner_h) / total_h)
		thumb_y := f32(inner_y) + (app.hf_scroll / total_h) * (f32(inner_h) - thumb_h)
		fill_round(f32(left_x + left_w - 7), thumb_y, 3.5, thumb_h, 1.75, th.scrollbar)
	}
	if len(app.hf_results) == 0 && len(app.hf_busy) == 0 {
		draw_icon(.search, f32(left_x) + f32(left_w) / 2, f32(list_y) + f32(list_h) / 2 - 12, 20, with_alpha(th.muted, 150))
		draw_text_c("Search to browse GGUF repos.", f32(left_x) + f32(left_w) / 2, f32(list_y) + f32(list_h) / 2 + 14, 12, th.muted)
	}

	// ---- right: files for selected repo ----
	files_title := app.hf_selected_repo == "" ? "Files" : fmt.tprintf("Files — %s", app.hf_selected_repo)
	draw_section_label(fit_text(files_title, f32(right_w - 4), 11), right_x + 2, panes_y, th.muted)
	files_y := panes_y + 20
	files_h := clampi(panes_h - 260, 92, 172)
	fill_round(f32(right_x), f32(files_y), f32(right_w), f32(files_h), 10, th.input_bg)
	stroke_round(f32(right_x), f32(files_y), f32(right_w), f32(files_h), 10, 1, th.border)
	f_inner_x := right_x + well_in
	f_inner_w := right_w - well_in * 2
	f_inner_y := files_y + well_in
	f_inner_h := max(20, files_h - well_in * 2)
	if in_rect(mx, my, f32(right_x), f32(files_y), f32(right_w), f32(files_h)) && wheel != 0 {
		app.hf_files_scroll -= wheel * 48
		if app.hf_files_scroll < 0 { app.hf_files_scroll = 0 }
	}
	frow_h := 34
	// visible rows: split sets collapse to their shard-1 row (total size)
	vis_files := make([dynamic]yggdrasil.Hf_File, context.temp_allocator)
	for f in app.hf_files {
		if sp := yggdrasil.gguf_parse_split_name(f.name); sp.ok && sp.index > 1 {
			continue
		}
		append(&vis_files, f)
	}
	ftotal := f32(len(vis_files) * frow_h)
	if ftotal > f32(f_inner_h) {
		app.hf_files_scroll = clampf(app.hf_files_scroll, 0, ftotal - f32(f_inner_h))
	} else {
		app.hf_files_scroll = 0
	}
	rl.BeginScissorMode(ci(right_x + 2), ci(f_inner_y), ci(right_w - 4), ci(f_inner_h))
	for fi in 0..<len(vis_files) {
		f := vis_files[fi]
		ry := f_inner_y - int(app.hf_files_scroll) + fi * frow_h
		if ry + frow_h < f_inner_y || ry > f_inner_y + f_inner_h {
			continue
		}
		hover := in_rect(mx, my, f32(f_inner_x), f32(ry), f32(f_inner_w), f32(frow_h))
		if hover {
			fill_round(f32(f_inner_x), f32(ry), f32(f_inner_w), f32(frow_h - 4), 7, th.hover)
		}
		// group totals for split sets
		group_total := f.size
		group_n := 1
		sp := yggdrasil.gguf_parse_split_name(f.name)
		if sp.ok {
			group_total = 0
			group_n = 0
			for of in app.hf_files {
				fp := yggdrasil.gguf_parse_split_name(of.name)
				if fp.ok && fp.count == sp.count && strings.equal_fold(fp.prefix, sp.prefix) {
					group_total += of.size
					group_n += 1
				}
			}
		}
		chip := ""
		chip_col := th.muted
		if yggdrasil.gguf_is_mmproj_name(f.name) {
			chip = "vision projector"
			chip_col = th.accent2
		} else if _, is_eng := yggdrasil.gguf_is_engram_name(f.name); is_eng {
			chip = "engram table"
			chip_col = th.teal
		} else {
			fit := yggdrasil.assess_fit(app.hw_info, group_total, yggdrasil.Gguf_Info{}, 0)
			chip = fit.label
			chip_col = fit_color(fit.label)
		}
		btn_w := 80
		btn_x := f_inner_x + f_inner_w - 5 - btn_w
		size_s := yggdrasil.fmt_bytes(group_total)
		size_x := btn_x - 10 - int(text_w(size_s, 12))
		chip_w := int(text_w(chip, 12))
		label_x := size_x - 10 - chip_w
		lbl := filepath_base(f.name)
		if sp.ok && group_n > 1 {
			lbl = fmt.tprintf("%s (+%d parts)", lbl, group_n - 1)
		}
		max_name_w := f32(max(20, label_x - 8 - (f_inner_x + 10)))
		lbl = fit_text(lbl, max_name_w, 12.5, true)
		row_cy := f32(ry) + f32(frow_h - 4) / 2
		draw_text(lbl, f_inner_x + 10, int(row_cy - text_h(lbl, 12.5, true) / 2), 12.5, th.fg, mono = true)
		draw_pill(chip, label_x, int(row_cy - 10), 11, with_alpha(chip_col, 30), chip_col, 7, 20)
		draw_text(size_s, size_x, int(row_cy - text_h(size_s, 12) / 2), 12, th.muted)
		if ed_button("Download", btn_x, int(row_cy - 13), btn_w, 26, !app.dl_active, primary = true) {
			start_hf_download(app, f)
		}
	}
	rl.EndScissorMode()
	if ftotal > f32(f_inner_h) {
		thumb_h := max(20, f32(f_inner_h) * f32(f_inner_h) / ftotal)
		thumb_y := f32(f_inner_y) + (app.hf_files_scroll / ftotal) * (f32(f_inner_h) - thumb_h)
		fill_round(f32(right_x + right_w - 7), thumb_y, 3.5, thumb_h, 1.75, th.scrollbar)
	}
	if len(app.hf_files) == 0 && len(app.hf_selected_repo) > 0 {
		draw_text_c("(no .gguf files listed)", f32(right_x) + f32(right_w) / 2, f32(files_y) + f32(files_h) / 2, 12, th.muted)
	}
	if len(app.hf_selected_repo) == 0 {
		draw_text_c("(select a repo on the left)", f32(right_x) + f32(right_w) / 2, f32(files_y) + f32(files_h) / 2, 12, th.muted)
	}

	// ---- right: local models ----
	local_y := files_y + files_h + 14
	draw_section_label(fit_text(fmt.tprintf("Local models — %s", app.models_dir), f32(right_w - 4), 11), right_x + 2, local_y, th.muted)
	llist_y := local_y + 20
	llist_h := panes_y + panes_h - llist_y - 64
	fill_round(f32(right_x), f32(llist_y), f32(right_w), f32(llist_h), 10, th.input_bg)
	stroke_round(f32(right_x), f32(llist_y), f32(right_w), f32(llist_h), 10, 1, th.border)
	l_inner_y := llist_y + well_in
	l_inner_h := max(20, llist_h - well_in * 2)
	if in_rect(mx, my, f32(right_x), f32(llist_y), f32(right_w), f32(llist_h)) && wheel != 0 {
		app.models_scroll -= wheel * 48
		if app.models_scroll < 0 { app.models_scroll = 0 }
	}
	lrow_h := 46
	ltotal := f32(len(app.local_models) * lrow_h)
	if ltotal > f32(l_inner_h) {
		app.models_scroll = clampf(app.models_scroll, 0, ltotal - f32(l_inner_h))
	} else {
		app.models_scroll = 0
	}
	rl.BeginScissorMode(ci(right_x + 2), ci(l_inner_y), ci(right_w - 4), ci(l_inner_h))
	for li in 0..<len(app.local_models) {
		lm := app.local_models[li]
		ry := l_inner_y - int(app.models_scroll) + li * lrow_h
		if ry + lrow_h < l_inner_y || ry > l_inner_y + l_inner_h {
			continue
		}
		hover := in_rect(mx, my, f32(f_inner_x), f32(ry), f32(f_inner_w), f32(lrow_h))
		if hover {
			fill_round(f32(f_inner_x), f32(ry), f32(f_inner_w), f32(lrow_h - 4), 7, th.hover)
		}
		name_w := f32(max(60, right_w - 276))
		nm := fit_text(lm.name, name_w, 12.5, true)
		note := fit_text(fmt.tprintf("%s · %s", lm.fit_label, lm.notes), name_w, 11)
		draw_text(nm, f_inner_x + 10, ry + 6, 12.5, th.fg, mono = true)
		draw_text(note, f_inner_x + 10, ry + 25, 11, fit_color(lm.fit_label))
		is_default := len(app.default_model_path) > 0 && lm.path == app.default_model_path
		bx := f_inner_x + f_inner_w - 4 - 238
		by2 := ry + 8
		bh2 := 26
		ctx_label := fmt_ctx_label(lm.ctx)
		if lm.ctx_override > 0 {
			ctx_label = strings.concatenate({ctx_label, "*"}, context.temp_allocator)
		}
		if ed_button(ctx_label, bx, by2, 52, bh2, true) {
			cycle_model_ctx(app, li)
			return
		}
		bx += 56
		if ed_button("Bench", bx, by2, 56, bh2, len(app.hf_busy) == 0) {
			start_bench_model(app, lm)
		}
		bx += 60
		if ed_button("Load", bx, by2, 56, bh2, len(app.hf_busy) == 0, primary = true) {
			start_load_model(app, lm)
		}
		bx += 60
		if ed_button(is_default ? "Default" : "Def", bx, by2, 62, bh2, true, primary = is_default) {
			if is_default {
				app.default_model_path = ""
				toast(app, "Cleared default startup model.")
			} else {
				app.default_model_path = lm.path
				toast(app, fmt.aprintf("Default startup model: %s", lm.name))
			}
			app.persist_dirty = true
			return
		}
	}
	rl.EndScissorMode()
	if ltotal > f32(l_inner_h) {
		thumb_h := max(20, f32(l_inner_h) * f32(l_inner_h) / ltotal)
		thumb_y := f32(l_inner_y) + (app.models_scroll / ltotal) * (f32(l_inner_h) - thumb_h)
		fill_round(f32(right_x + right_w - 7), thumb_y, 3.5, thumb_h, 1.75, th.scrollbar)
	}
	if len(app.local_models) == 0 {
		draw_text_c("(none yet — download one above)", f32(right_x) + f32(right_w) / 2, f32(llist_y) + f32(llist_h) / 2, 12, th.muted)
	}
	// bench results (last three)
	bench_y := llist_y + llist_h + 6
	if len(app.bench_results) > 0 {
		start_i := max(0, len(app.bench_results) - 3)
		for bi in start_i..<len(app.bench_results) {
			br := app.bench_results[bi]
			line := fmt.tprintf("Bench %s: load %.1fs · prefill %.0f tok/s · gen %.0f tok/s", filepath_base(br.model_path), f64(br.load_ms) / 1000.0, br.prefill_tps, br.gen_tps)
			line = fit_text(line, f32(right_w - 8), 12, true)
			draw_text(line, right_x + 4, bench_y, 12, th.accent2, mono = true)
			bench_y += 16
		}
	}
	// download progress
	if app.dl_active {
		py2 := py + ph - 28
		pct := app.dl_total > 0 ? int(app.dl_done * 100 / app.dl_total) : 0
		now := yggdrasil.now_ms()
		if now > app.dl_last_ms {
			dt := f64(now - app.dl_last_ms) / 1000.0
			if dt > 0 {
				inst_speed := f64(app.dl_done - app.dl_last_done) / dt
				app.dl_speed = app.dl_speed * 0.6 + inst_speed * 0.4
			}
			app.dl_last_done = app.dl_done
			app.dl_last_ms = now
		}
		lbl := fmt.tprintf("Downloading %s — %s / %s (%d%%) · %s/s", app.dl_name, yggdrasil.fmt_bytes(app.dl_done), yggdrasil.fmt_bytes(app.dl_total), pct, yggdrasil.fmt_bytes(i64(app.dl_speed)))
		lbl = fit_text(lbl, f32(pw - 160), 12)
		draw_text(lbl, px + 18, py2 - 20, 12, th.fg_dim)
		track_w := f32(pw - 160)
		fill_round(f32(px + 18), f32(py2), track_w, 10, 5, th.panel2)
		fw2 := track_w * clampf(f32(pct) / 100.0, 0, 1)
		if fw2 > 2 {
			fill_round(f32(px + 18), f32(py2), max(fw2, 10), 10, 5, th.accent2)
		}
		hline(f32(px + 1), f32(py + ph - 60), f32(pw - 2), th.border)
		if ed_button("Cancel", px + pw - 100, py2 - 12, 82, 26, true) {
			sync.mutex_lock(&app.mtx)
			app.dl_cancel = true
			sync.mutex_unlock(&app.mtx)
			// dl_cancel is read by the download thread through the same flag
			// pointer passed at spawn (app.dl_cancel address is stable:
			// App is heap-allocated and never moves).
		}
	}
	_ = mx
	_ = my
}
