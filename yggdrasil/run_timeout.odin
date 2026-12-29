package yggdrasil

// Runs a command with a deadline. Output goes to temp files, not pipes, so a
// grandchild that keeps a handle open cannot block the caller.

import "core:os"
import "core:time"

COMMAND_OUTPUT_LIMIT :: 30_001

run_with_timeout :: proc(cwd: string, command: []string, timeout_ms: u64) -> (state: os.Process_State, stdout, stderr: []byte, timed_out: bool, err: os.Error) {
	// .Inheritable is required: without it the child's std handles are
	// invalid on Windows and cmd.exe exits 1 with no output.
	out_f := os.create_temp_file("", "ygg-out-*", {.Inheritable}) or_return
	out_path := clone_path(os.name(out_f))
	defer { _ = os.close(out_f); _ = os.remove(out_path); delete(out_path) }
	err_f := os.create_temp_file("", "ygg-err-*", {.Inheritable}) or_return
	err_path := clone_path(os.name(err_f))
	defer { _ = os.close(err_f); _ = os.remove(err_path); delete(err_path) }

	p := os.process_start(os.Process_Desc{working_dir = cwd, command = command, stdout = out_f, stderr = err_f}) or_return
	job := command_job_create(p.handle)
	defer command_job_close(job)

	// Cap the value so a huge timeout cannot overflow the Duration.
	limit := time.Duration(min(timeout_ms, 24 * 60 * 60 * 1000)) * time.Millisecond
	wait_err: os.Error
	state, wait_err = os.process_wait(p, limit)
	if wait_err == os.General_Error.Timeout {
		timed_out = true
		command_job_kill(job)
		_ = os.process_kill(p)
		state, _ = os.process_wait(p, 5 * time.Second)
	} else if wait_err != nil {
		err = wait_err
		return
	}
	stdout = read_head(out_path)
	stderr = read_head(err_path)
	return
}

@(private = "file")
clone_path :: proc(s: string) -> string {
	b := make([]byte, len(s))
	copy(b, s)
	return string(b)
}

@(private = "file")
read_head :: proc(path: string) -> []byte {
	f, oerr := os.open(path)
	if oerr != nil {
		return nil
	}
	defer { _ = os.close(f) }
	buf := make([]byte, COMMAND_OUTPUT_LIMIT)
	total := 0
	for total < len(buf) {
		n, rerr := os.read(f, buf[total:])
		total += max(n, 0)
		if rerr != nil || n <= 0 {
			break
		}
	}
	return buf[:total]
}
