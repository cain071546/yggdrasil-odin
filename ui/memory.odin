package ui

// Frame memory. Strings replaced in long-lived lists are retired here and freed
// after the frame, so code still drawing them this frame stays valid.

g_retired: [dynamic]string

retire :: proc(s: string) {
	if len(s) > 0 {
		append(&g_retired, s)
	}
}

end_frame :: proc() {
	for s in g_retired {
		delete(s)
	}
	clear(&g_retired)
	free_all(context.temp_allocator)
}
