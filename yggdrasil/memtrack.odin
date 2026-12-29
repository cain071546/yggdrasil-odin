package yggdrasil

// Optional allocation tracking (env YGGDRASIL_TRACK_ALLOC=1): wraps the
// default heap allocator with mem.Tracking_Allocator and, on report,
// prints totals plus still-live allocations grouped by allocation site.
// Arena/temp allocations are not tracked (they are accounted separately by
// RSS measurements); this targets heap leaks (clones, parse trees, buffers
// that are never freed). Bad frees are counted instead of panicking.

import "core:fmt"
import "core:mem"
import "core:os"
import "base:runtime"
import "core:strings"
import "core:sync"

Mem_Track :: struct {
	tracking: mem.Tracking_Allocator,
	enabled:  bool,
	bad_frees: int,
}

@(private = "file")
g_memtrack_bad_frees := 0

@(private = "file")
memtrack_bad_free_cb :: proc(t: ^mem.Tracking_Allocator, memory: rawptr, location: runtime.Source_Code_Location) {
	sync.mutex_lock(&t.mutex)
	g_memtrack_bad_frees += 1
	sync.mutex_unlock(&t.mutex)
}

// Call at the very start of main(). Returns true when tracking is active;
// the caller must assign memtrack_allocator() to context.allocator itself
// (Odin passes context by value — assignments inside a callee don't stick).
memtrack_init :: proc(m: ^Mem_Track) -> bool {
	if _, ok := os.lookup_env("YGGDRASIL_TRACK_ALLOC", context.allocator); !ok {
		return false
	}
	g_memtrack_bad_frees = 0
	mem.tracking_allocator_init(&m.tracking, context.allocator)
	m.tracking.bad_free_callback = memtrack_bad_free_cb
	m.enabled = true
	return true
}

memtrack_allocator :: proc(m: ^Mem_Track) -> mem.Allocator {
	return mem.tracking_allocator(&m.tracking)
}

memtrack_report :: proc(m: ^Mem_Track, label: string) {
	if !m.enabled {
		return
	}
	t := &m.tracking
	sync.mutex_lock(&t.mutex)
	Site :: struct {
		file:  string,
		line:  int,
		bytes: i64,
		count: int,
	}
	sites := make(map[[2]string]Site, t.backing)
	for _, entry in t.allocation_map {
		kb := strings.builder_make(t.backing)
		fmt.sbprintf(&kb, "%d", entry.location.line)
		key := [2]string{entry.location.file_path, strings.to_string(kb)}
		s := sites[key]
		s.file = entry.location.file_path
		s.line = int(entry.location.line)
		s.bytes += i64(entry.size)
		s.count += 1
		sites[key] = s
	}
	ranked := make([]Site, len(sites), t.backing)
	ri := 0
	for _, agg in sites {
		ranked[ri] = agg
		ri += 1
	}
	sync.mutex_unlock(&t.mutex)
	// insertion sort desc by bytes (site count is modest)
	for i in 1..<len(ranked) {
		for j := i; j > 0 && ranked[j].bytes > ranked[j - 1].bytes; j -= 1 {
			ranked[j], ranked[j - 1] = ranked[j - 1], ranked[j]
		}
	}
	fmt.eprintfln("=== memtrack %s (alloc_data=%p tracking=%p) ===", label, context.allocator.data, &m.tracking)
	fmt.eprintfln("total_allocated=%d total_freed=%d peak_live=%d live_now=%d allocs=%d frees=%d bad_frees=%d",
		t.total_memory_allocated, t.total_memory_freed, t.peak_memory_allocated,
		t.current_memory_allocated, t.total_allocation_count, t.total_free_count, g_memtrack_bad_frees)
	fmt.eprintfln("live allocations still held at exit: %d (top sites by bytes)", len(ranked))
	shown := min(25, len(ranked))
	for i in 0..<shown {
		s := ranked[i]
		fmt.eprintfln("  %8d bytes (%4d allocs) %s:%d", s.bytes, s.count, s.file, s.line)
	}
}
