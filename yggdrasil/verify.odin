package yggdrasil

// Auto-verification (Yggdrasil analog of Locode's verifier integration):
// detect the project's test/build command from manifest files, run it with
// a timeout, and summarize filtered diagnostics for the agent loop to feed
// back to the model. Manual /verify (CLI + UI) uses the same detection.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

@(private = "file")
verify_probes := [][2]string{
	{"Cargo.toml", "cargo test"},
	{"package.json", "npm test"},
	{"go.mod", "go test ./..."},
	{"pyproject.toml", "pytest"},
	{"pytest.ini", "pytest"},
	{"pom.xml", "mvn -q test"},
	{"build.gradle", "gradle test"},
	{"Makefile", "make test"},
}

// Returns the detected verification command for a workspace, or "".
detect_verify_command :: proc(workspace: string) -> string {
	for p in verify_probes {
		if os.exists(path_join(workspace, p[0])) {
			return p[1]
		}
	}
	// Odin package fallback: a lone .odin file at the root (or odin.json).
	if os.exists(path_join(workspace, "odin.json")) {
		return "odin check . -no-entry-point"
	}
	return ""
}

Verify_Result :: struct {
	command:  string,
	output:   string, // filtered diagnostics (bounded)
	exit_code: int,
	passed:   bool,
	ran:      bool,
}

// Runs the verification command (override wins over detection) and returns
// filtered output: lines mentioning errors/failures plus head/tail context.
run_verify :: proc(workspace: string, override := "", timeout_ms := u64(180_000)) -> Verify_Result {
	cmd_str := strings.trim_space(override)
	if len(cmd_str) == 0 {
		cmd_str = detect_verify_command(workspace)
	}
	if len(cmd_str) == 0 {
		return Verify_Result{ran = false}
	}
	cmd := make([dynamic]string)
	when ODIN_OS == .Windows {
		append(&cmd, "cmd.exe", "/C", cmd_str)
	} else {
		append(&cmd, "/bin/sh", "-c", cmd_str)
	}
	state, stdout, stderr, timed_out, err := run_with_timeout(workspace, cmd[:], timeout_ms)
	if err != nil {
		return Verify_Result{command = cmd_str, output = fmt.aprintf("failed to run: %v", err), exit_code = -1, ran = true}
	}
	combined := strings.concatenate({string(stdout), string(stderr)})
	res := Verify_Result{
		command   = cmd_str,
		output    = filter_verify_diagnostics(combined),
		exit_code = state.exit_code,
		passed    = state.exit_code == 0 && !timed_out,
		ran       = true,
	}
	if timed_out {
		res.output = strings.concatenate({res.output, fmt.aprintf("\n[timed out after %d ms]", timeout_ms)})
		res.passed = false
	}
	return res
}

// Keeps error/failure-looking lines (plus a bounded head/tail) so a long
// build log does not flood the model's context.
filter_verify_diagnostics :: proc(output: string) -> string {
	lines := strings.split_lines(output, context.temp_allocator)
	keep := make([dynamic]string)
	interesting_keywords := []string{"error", "fail", "FAIL", "Error", "panic", "✗", "✕", "assert", "FAILED", "passed", "ok ", "test result"}
	for line in lines {
		hit := false
		for kw in interesting_keywords {
			if strings.contains(line, kw) {
				hit = true
				break
			}
		}
		if hit {
			append(&keep, line)
		}
		if len(keep) >= 60 {
			break
		}
	}
	b := strings.builder_make()
	if len(keep) > 0 {
		for k in keep {
			strings.write_string(&b, k)
			strings.write_string(&b, "\n")
		}
	} else {
		// Nothing matched: keep head + tail so the model sees something.
		head_n := min(15, len(lines))
		for i in 0..<head_n {
			strings.write_string(&b, lines[i])
			strings.write_string(&b, "\n")
		}
		if len(lines) > head_n + 10 {
			strings.write_string(&b, "...\n")
			for i in len(lines) - 10..<len(lines) {
				strings.write_string(&b, lines[i])
				strings.write_string(&b, "\n")
			}
		}
	}
	out := strings.trim_right(strings.to_string(b), "\r\n")
	if len(out) > 6000 {
		out = strings.concatenate({out[:6000], "\n... (diagnostics truncated)"})
	}
	return out
}

verify_summary_for_prompt :: proc(res: Verify_Result) -> string {
	if !res.ran {
		return ""
	}
	status := res.passed ? "PASSED" : "FAILED"
	return fmt.aprintf("Auto-verification ($ %s): %s (exit %d)\n%s", res.command, status, res.exit_code, res.output)
}

// Referenced to keep filepath import used on all platforms.
@(private = "file")
verify_path_exists :: proc(workspace: string, rel: string) -> bool {
	p, err := filepath.join([]string{workspace, rel})
	return err == nil && os.exists(p)
}
