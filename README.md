<h1 align="center">Yggdrasil</h1>

<p align="center">
  <b>Odin coding agent — CLI + native raylib desktop UI</b><br>
  with <a href="https://github.com/octavia-23/locode">Locode</a> as its ancestor and inspiration
</p>

<p align="center">
  <a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/github/license/cain071546/yggdrasil-odin"></a>
  <a href="https://github.com/cain071546/yggdrasil-odin/releases"><img alt="Latest release" src="https://img.shields.io/github/v/release/cain071546/yggdrasil-odin"></a>
  <img alt="Last commit" src="https://img.shields.io/github/last-commit/cain071546/yggdrasil-odin">
  <a href="https://github.com/cain071546/yggdrasil-odin/releases"><img alt="Release downloads" src="https://img.shields.io/github/downloads/cain071546/yggdrasil-odin/total"></a>
  <img alt="Platform: Windows x64" src="https://img.shields.io/badge/platform-Windows%20x64-0078D6">
  <img alt="Language: Odin" src="https://img.shields.io/badge/language-Odin-5a4fcf">
</p>

![Yggdrasil desktop UI](docs/screenshot.png)

## Origins: Locode lineage

Yggdrasil began from Locode's Rust workspace (v0.6.0): the same core
architecture — agent loop, context engine, tools, providers, permission
engine, secret redactor, MCP client, pinned llama.cpp runtime management —
and the same version lineage (this repo's Odin port carried 0.6.0 forward
before cutting 1.0.0). It was then **reimplemented in Odin**, not ported
mechanically:

| Locode (Rust ancestor) | Yggdrasil (this repo) |
| --- | --- |
| `crates/locode-core` (Rust agent/tools/providers/runtime) | `yggdrasil/` Odin core library (`package yggdrasil`) — modules merged and simplified; several files cite their Rust origin in header comments |
| `crates/locode-cli` | `cmd/` Odin CLI (`yggdrasil.exe`) |
| `desktop/` Tauri shell + React/TypeScript/CodeMirror frontend | `ui/` native raylib UI (`ui.exe`) — no WebView, no Node, no external assets |
| Curated 8-model GGUF catalog, single managed `llama-server` (+ CUDA/Strata engine options) | Open HuggingFace search for any GGUF repo, managed `llama-server` **and** llama-swap multi-model hot-swap proxy |
| `desktop_store` (workspace/journal/metrics subsystems), full autotune, event-replay journal | Distributed into the UI modules + core; journal/autotune/RepoMap/verification exist as deliberately simplified analogs (see below) |

OpenCode is the second influence: MCP config discovery is OpenCode-compatible
(`~/.config/opencode/opencode.json`) and the built-in tool catalog mirrors
OpenCode's, layered on top of the Locode-derived core. See
[Differences from Locode](#differences-from-locode-the-rust-ancestor) for what
was dropped, replaced, or simplified.

## Layout

- `yggdrasil/` - core library (`package yggdrasil`):
  - `types.odin`, `version.odin`, `util.odin`, `json_util.odin`, `config.odin`
  - `http_client.odin`, `json_writer.odin`, `provider_types.odin`,
    `providers_factory.odin`, `providers_chat.odin`
  - `tool_parser.odin`, `secret_redactor.odin`
  - `engine_types.odin`, `schema_validator.odin`, `permission_engine.odin`,
    `tool_dispatcher.odin`, `tools.odin`, `memory.odin`, `agent_loop.odin`,
    `checkpoint.odin`, `llama_runtime.odin`, `llama_swap.odin`, `run_timeout.odin`
  - analog subsystems: `verify.odin` (auto-verification), `journal.odin`,
    `repomap.odin`, `vector_index.odin` (TF-IDF), `pricing.odin`,
    `diagnostics.odin` (metrics + bundles), `autotune.odin` (autotune-lite +
    engine selection), `hf_models.odin` (HF search/download, GGUF fit, bench)
- `llama/` - local-inference runtime, **not in this repo** (gitignored): put
  `llama-server.exe` (llama.cpp Vulkan build, with DLLs) and `llama-swap.exe`
  here for local-model / `--swap` modes.
- `cmd/` - CLI (`package main`):
  - `main.odin` - flag parsing, provider/workspace setup, REPL, single-prompt mode
  - `commands.odin` - 18 slash commands, `parse_context_option`, `format_help`
- `ui/` - desktop UI (`package ui`, raylib, refined Nord dark/light themes):
  `theme.odin`, `widgets.odin` (vector icons, buttons, pills, tooltips),
  `model.odin`, `agent.odin`, `explorer.odin`, `editor.odin`, `chat.odin`,
  `terminal.odin`, `models.odin`, `memory.odin`, `textsel.odin`, `main.odin`
- `yggdrasil.exe` / `ui.exe` - built CLI/UI binaries (gitignored; see Build).

## Build

Requires the Odin toolchain (developed on `dev-2026-12a` nightly; raylib comes
from Odin's vendor packages). `build.bat` uses `..\odin\dist\odin.exe` when
present, otherwise `odin` from PATH. With Odin on PATH:

```powershell
$env:Path = "C:\Users\mrgre\Desktop\yggdrasil\odin\dist;" + $env:Path
$env:ODIN_ROOT = "C:\Users\mrgre\Desktop\yggdrasil\odin\dist"

odin check yggdrasil -no-entry-point      # check the library
odin build cmd -out:yggdrasil.exe         # build the CLI
odin build ui -out:ui.exe                 # build the UI (uses vendor:raylib)
```

## Run

```powershell
.\yggdrasil.exe --version
.\yggdrasil.exe --help
.\yggdrasil.exe -y -p ollama -m qwen3.6:35b-a3b "list the files in this project"
.\yggdrasil.exe -d C:\path\to\workspace          # interactive REPL (type /help)
```

CLI flags: `-V/--version`, `-p/--provider`, `-m/--model`, `-c/--ctx`,
`--profile`, `--model-path`, `--llama-server`, `--port`, `--no-auto-start`,
`--api-base`, `--api-key`, `-y/--yes`, `--auto`, `--resume`, `-f/--file`,
`-d/--dir`, `--architect`, `--allow-test-edits`, `--mode`, `--host`, `[PROMPT]...`.

Slash commands: `/key` (`/apikey`, `/auth`), `/provider`, `/model`,
`/auto` (`/yes`), `/verify`, `/undo`, `/diff`, `/commit`, `/stats`,
`/context` (`/ctx`), `/profile`, `/hardware`, `/mcp`, `/tools`, `/memory`,
`/journal`, `/diagnostics`, `/repomap`, `/engine`, `/autotune`,
`/clear`, `/help`, `/exit` (`/quit`).

## Tooling

Built-in tools: `view_file`, `batch_read_files`, `write_file`, `edit_file`,
`multi_edit_file`, `list_dir`, `search_code`, `semantic_search`,
`run_command`, `fetch_web`, `search_web`, `delegate_task`.

`delegate_task` runs a read-only subagent loop (`explorer`, `architect`,
`verifier`; verifier may run commands) against the active provider.

## UI

```powershell
.\ui.exe -d C:\path\to\workspace        # flags mirror the CLI (-p/-m/--api-base/--api-key/-y/--mode/--host)
```

Three-pane workspace with a refined Nord look: dark "Nord midnight" and a
snow light theme, toggled from the header or the command palette. A slim
header holds the workspace chip, centred session title, New chat, code /
terminal / models toggles, command palette (`Ctrl+K`), settings, UI scale
and theme; the sidebar switches between Files (tree + context menu),
Sessions (filter, rename/pin/export/delete actions) and Changes (git
actions, log, diff), and the right dock hosts the editor (rounded tabs, find
bar, go-to-line, save, syntax highlighting), image/markdown preview and
diffs. The centred chat has an empty-state launcher, grouped Agent Activity
timeline and a card composer; the terminal dock, Models modal (HuggingFace
GGUF search, local models, fit badges, ctx, bench, load) and Settings overlay
share one pure-raylib widget kit (Segoe UI / Cascadia Mono, hand-drawn vector
icons, pills, keycaps, tooltips — no external assets). The agent loop runs
on a worker thread — the window stays responsive, tool approvals appear as
an in-app bar (Ask-first unless `-y`), prompts queued while busy auto-run
afterwards, and Stop takes effect between provider steps. Sessions persist to
`~/.yggdrasil/ui-sessions.json`.

## Providers

Ollama, LM Studio, vLLM, llama.cpp, OpenAI, OpenRouter, Groq, NIM/NVIDIA,
Gemini, Anthropic, APINEX via the factory in `providers_factory.odin`.
Providers are non-streaming: responses are delivered in full to the event
sink once the HTTP request completes.

### MCP servers & tool parity

Locode's core already carried an MCP client; Yggdrasil kept that architecture
and made discovery OpenCode-compatible: MCP servers from your OpenCode config are loaded automatically
(`~/.config/opencode/opencode.json` `mcp.servers`, plus `~/.yggdrasil/mcp.json`;
project configs need `YGGDRASIL_TRUST_PROJECT_MCP=1`). Stdio (`local`) and
streamable-HTTP (`remote`, incl. `{env:VAR}` substitution) servers are
supported; their tools appear as `<server>_<tool>` alongside the built-ins
(see `/mcp`). Built-ins now mirror OpenCode's catalog: `view_file`,
`batch_read_files`, `write_file`, `edit_file`, `multi_edit_file`, `list_dir`,
`glob`, `search_code`, `semantic_search`, `apply_patch` (OpenCode `***` patch
format), `run_command` (incl. `background`), `fetch_web`, `search_web`,
`todowrite`/`todoread`, `question`, `skill`, `delegate_task`. Not included:
OpenCode Code Mode (`execute`), browser namespace, worktree/session tools,
LSP tools, and image generation.

### Local GGUF models (bundled llama.cpp + llama-swap)

The `llama/` folder (downloaded locally, not in this repo) holds a Vulkan
`llama-server` and the `llama-swap` proxy;
both CLI and UI manage them (localhost only, WebUI off, killed on exit via a
Windows Job Object; logs in `~/.yggdrasil/logs/`):

```powershell
# single model, auto-started (port 8081)
.\yggdrasil.exe -y -p llamacpp --model-path C:\models\qwen3\model.gguf -c 8192 "hello"

# many models behind one endpoint; switch with /model <name> in the REPL/UI
.\yggdrasil.exe -y -p llamacpp --swap --models-dir C:\models\qwen3 -c 8192
.\ui.exe -y -p llamacpp --swap --models-dir C:\models\qwen3
```

`--swap` registers every `.gguf` under `--models-dir` (recursive, `mmproj-*`
skipped) in a generated `~/.yggdrasil/llama-swap.generated.yaml` — or pass
`--swap-config <your.yaml>` to use your own. Only one backend runs at a time;
llama-swap hot-swaps on the next request after `/model <name>`. Use
`--no-auto-start` to reuse an already-running server (never killed by us),
`--llama-server <path>` / `YGGDRASIL_LLAMA_SERVER` and `YGGDRASIL_LLAMA_SWAP`
to override the bundled binaries.

### Finding models on HuggingFace

```powershell
.\yggdrasil.exe --hf-search "qwen3 4b gguf"
.\yggdrasil.exe --hf-download "unsloth/Qwen3-4B-GGUF:Qwen3-4B-Q4_K_M.gguf"   # resumable, SHA-256 verified
.\yggdrasil.exe --benchmark C:\models\qwen3\model.gguf -c 8192               # prefill/gen tok/s
.\yggdrasil.exe --autotune C:\models\qwen3\model.gguf                        # ranked configs (fit-based)
.\yggdrasil.exe --autotune C:\models\qwen3\model.gguf --autotune-bench       # measure top configs, save winner
```

The UI's **Models** modal (header button) does the same graphically: search
repos, pick a quant with a hardware-fit label (weights + KV + compute vs
detected CPU/RAM/VRAM, with suggested ctx/KV/ngl/threads), download with
progress, then **Load** it into the current provider/swap or **Bench** it
in-place. Downloads land in `--models-dir` or `~/.yggdrasil/models` and use
the system `curl.exe`.

### Agent guards, verification, journal & routing

Yggdrasil-native analogs of Locode subsystems (simplified, no extra deps):

- **Auto-verification:** after a successful edit batch the loop runs the
  detected test command (`npm test`, `pytest`, `cargo test`, `go test`,
  Maven/Gradle, `make test`, or `odin check`) with a timeout and feeds
  filtered diagnostics back to the model. Disable with `--no-auto-verify`.
  Manual `/verify [cmd]` also exists in CLI and UI.
- **Stagnation / recovery / repair guards:** repeated identical tool calls
  trigger a one-time nudge; transient provider errors (429/5xx/timeouts)
  retry with backoff; truncated tool-argument JSON is repaired (balanced
  braces/quotes) at parse time.
- **Architect + small-model routing:** `--architect <model>` escalates the
  main loop to that model on stagnation/repeated errors (restored after
  the turn); `--small-model <model>` routes `explorer` subagents to the
  cheap model (`architect` subagents prefer the architect model).
- **Journal:** append-only, hash-chained JSONL audit log at
  `<workspace>/.yggdrasil/journal.jsonl` (turn/tool/verify events, secrets
  redacted). `/journal` replays a summary with chain verification.
  Session snapshots remain the source of truth — this is not event sourcing.
- **RepoMap:** a token-budgeted symbol map of the workspace (line-scanned
  declarations, prompt-mention ranked) injected into the system prompt for
  larger workspaces; `/repomap [focus]` prints it.
- **TF-IDF index:** `semantic_search` now ranks by tf-idf with a
  document-level bonus (still no neural embeddings or external index).
- **Pricing:** `/stats` shows an estimated USD cost from a built-in
  per-model price table (local providers = 0; approximate list prices).
- **Metrics & diagnostics:** per-turn token/tool metrics append to
  `~/.yggdrasil/metrics.jsonl`; `/diagnostics` writes a redacted
  JSON+Markdown bundle (versions, hardware, engine assessment, stats,
  journal summary).
- **Autotune-lite & engine selection:** `--autotune <model.gguf>` ranks
  llama.cpp configs from the fit estimator; `--autotune-bench` measures
  the top candidates on a scratch port and persists the winner per
  (model, GPU) in `~/.yggdrasil/autotune.json`. `/engine` and
  `/autotune <path>` expose the same assessment in-app. There is no
  Strata engine — selection is over llama-swap / llama.cpp / Ollama as
  actually present on the machine.
- **Editor folding:** indent-based folds in the UI editor (gutter
  ▾/▸ markers, collapsed-range suffix, fold-aware navigation/clicks).
- **Terminal tabs & shells:** multiple terminal tabs, each with its own
  shell (cmd / powershell / pwsh / git-bash / wsl, cycled from the tab
  strip) in capture mode — no PTY.

## Differences from Locode (the Rust ancestor)

This is a reimplementation, not a 1:1 port. Deliberate divergences:

- **No Tauri/React/CodeMirror:** the desktop is hand-drawn raylib (custom
  editor with indent folding instead of CodeMirror; capture-mode terminal
  tabs instead of a PTY/multi-shell subsystem).
- **Non-streaming provider responses:** Locode streams reasoning/tool events;
  Yggdrasil delivers each provider response in full.
- **Manual scanners** instead of regex-driven tool parsing / secret
  redaction, and keyword/TF-IDF `semantic_search` instead of Locode's
  vector index + neural embeddings.
- **Simplified agent loop:** the guard analogs above are deliberately
  lightweight (no full journal/event-replay, stagnation/recovery/repair
  coordinators, or assertion guard; `--resume` is accepted with a notice).
- **`/undo`** uses in-memory file snapshots instead of git checkpoints.
- **Inference:** no custom-engine settings (CUDA/Strata), autotune-lite
  instead of Locode's full autotune/calibration, no live hardware monitor;
  llama-swap multi-model hot-swapping and open HuggingFace search replace
  the curated catalog + single-server management. MCP remote transport
  handles streamable-HTTP sessions (`Mcp-Session-Id`).
- **No automated test suite** (Locode ships hundreds of Rust tests); this
  repo is verified by builds and end-to-end mock runs.

## Attribution & license

[Locode](https://github.com/octavia-23/locode) by Akshat Yadav is Yggdrasil's
ancestor: the original Rust implementation this project grew from, used under
the MIT License — see `LICENSE`. Several core modules here are ports or
simplifications of Locode core modules (individual file headers cite their
origin); the Odin core, raylib UI, llama-swap integration, and the analog
subsystems above are Yggdrasil's own work. The `llama/` runtime binaries
(llama.cpp, llama-swap) are upstream releases and are not distributed in
this repo (release zips bundle them for convenience).

### Bundled third-party binaries (release zips only)

| Component | Version bundled | License |
| --- | --- | --- |
| [llama.cpp](https://github.com/ggml-org/llama.cpp) `llama-server` + ggml DLLs | b13598 (Vulkan) | MIT — © The ggml authors |
| [llama-swap](https://github.com/mostlygeek/llama-swap) proxy | v286 | MIT — © 2024 Benson Wong |
| LLVM OpenMP runtime (`libomp.dll`, shipped with the llama.cpp Vulkan build) | — | Apache-2.0 with LLVM Exceptions |

All three are permissive licenses that allow redistribution, including in
binary form. Their full license texts ship inside `llama/` in release zips
(`LICENSE-llama.cpp`, `LICENSE-llama-swap.md`, `LICENSE-LLVM-OpenMP`), and
source-tree copies are kept in `third_party/` so a re-pack can never drop
them. Yggdrasil is not affiliated with or endorsed by these projects;
`llama.cpp` and `llama-swap` are used purely as local inference engines.
