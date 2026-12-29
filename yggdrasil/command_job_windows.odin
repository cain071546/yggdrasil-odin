package yggdrasil

command_job_create :: proc(process_handle: uintptr) -> rawptr {
	job := CreateJobObjectW(nil, nil)
	if job != nil && AssignProcessToJobObject(job, rawptr(process_handle)) == 0 {
		_ = CloseHandle(job)
		return nil
	}
	return job
}

command_job_kill :: proc(job: rawptr) {
	if job != nil {
		_ = TerminateJobObject(job, 1)
	}
}

command_job_close :: proc(job: rawptr) {
	if job != nil {
		_ = CloseHandle(job)
	}
}
