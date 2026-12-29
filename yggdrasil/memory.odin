package yggdrasil

// Project memory loading and system prompt construction.
// Simplified port of `agent/prompt.rs` and `memory.rs`.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

@(private = "file")
memory_candidate_files := []string{
	"YGGDRASIL.md",
	"AGENTS.md",
	".yggdrasil/AGENTS.md",
	".yggdrasil/memory.md",
	"CLAUDE.md",
}

// Loads project memory / instructions files from the workspace.
// Returns the combined text (bounded) and the list of files that were read.
load_project_memory :: proc(workspace: string) -> (text: string, sources: []string) {
	b := strings.builder_make()
	used := make([dynamic]string)
	for rel in memory_candidate_files {
		joined, err := filepath.join([]string{workspace, rel})
		if err != nil {
			continue
		}
		data, rerr := os.read_entire_file(joined, context.allocator)
		if rerr != nil || len(data) == 0 {
			continue
		}
		content := strings.trim_space(string(data))
		if len(content) == 0 {
			continue
		}
		if len(content) > 6000 {
			content = strings.concatenate({content[:6000], "\n... (memory truncated)"})
		}
		if len(b.buf) > 0 {
			strings.write_string(&b, "\n\n")
		}
		fmt.sbprintf(&b, "<!-- %s -->\n%s", rel, content)
		append(&used, rel)
	}
	return strings.to_string(b), used[:]
}

// Builds the system prompt for the agent, including workspace memory.
build_system_prompt :: proc(workspace: string, mode: Agent_Mode, extra: string = "") -> string {
	b := strings.builder_make()
	strings.write_string(&b, `You are Yggdrasil, an autonomous AI software engineering agent working directly in the user's workspace.

## Environment
- Workspace root: `)
	strings.write_string(&b, workspace)
	strings.write_string(&b, "\n")
	if mode == .architect {
		strings.write_string(&b, `- Operating mode: architect (plan carefully, inspect before editing, explain tradeoffs)
`)
	} else {
		strings.write_string(&b, `- Operating mode: worker (implement changes directly and verify them)
`)
	}

	strings.write_string(&b, `
## Tools
You can call tools to inspect and modify the workspace:
- view_file / batch_read_files: read files (use outline=true for very large files).
- list_dir / search_code / semantic_search: explore the codebase.
- write_file / edit_file / multi_edit_file: create or modify files. Always read a file before editing it and provide exact target text.
- run_command: execute shell commands (builds, tests, git, etc.).
- fetch_web / search_web: look up information online.
- delegate_task: hand a scoped read-only investigation to a subagent.

## Guidelines
- Never guess file contents; inspect with tools first.
- Make minimal, focused changes that solve the user's request.
- After editing code, run the relevant build or tests with run_command when practical.
- Do not modify test assertions to make tests pass unless the user explicitly asks.
- If a tool call fails, read the error, adjust, and retry.
- When the task is complete, summarize what you changed and any remaining issues.
`)

	memory, sources := load_project_memory(workspace)
	if len(memory) > 0 {
		strings.write_string(&b, "\n## Project memory (from ")
		strings.write_string(&b, strings.join(sources, ", "))
		strings.write_string(&b, ")\n")
		strings.write_string(&b, memory)
		strings.write_string(&b, "\n")
	}
	if len(extra) > 0 {
		strings.write_string(&b, "\n## Additional instructions\n")
		strings.write_string(&b, extra)
		strings.write_string(&b, "\n")
	}
	// RepoMap analog: compact symbol map for non-trivial workspaces.
	if rm := build_repo_map(workspace); len(rm) > 0 {
		strings.write_string(&b, "\n## Codebase map (RepoMap)\n")
		strings.write_string(&b, rm)
	}
	return strings.to_string(b)
}
