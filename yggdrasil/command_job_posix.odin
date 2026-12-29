#+build !windows
package yggdrasil

command_job_create :: proc(process_handle: uintptr) -> rawptr { return nil }
command_job_kill :: proc(job: rawptr) {}
command_job_close :: proc(job: rawptr) {}
