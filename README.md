# Yggdrasil (Odin port)

Odin coding agent inspired by [Locode](https://github.com/octavia-23/locode)
(Rust core + Tauri/React desktop, v0.6.0) — reimplemented as a single Odin
core library with a CLI and a native raylib desktop UI. This is **not** a 1:1
port: Locode's desktop-store and custom inference engines and React
frontend were dropped or replaced, and several subsystems (journal,
autotune, verification, RepoMap…) exist as deliberately simplified
Yggdrasil-native analogs (see below); llama-swap multi-model management
plus open HuggingFace model search were added instead.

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

MCP servers from your OpenCode config are loaded automatically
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

## Simplifications vs. the Rust original

- Non-streaming provider responses.
- Manual scanners instead of regex-driven tool parsing / secret redaction.
- TF-IDF `semantic_search` instead of neural vector embeddings.
- Simplified agent loop: guard analogs above are deliberately lightweight
  (no full journal/event-replay, repair coordinator, or assertion guard;
  `--resume` is accepted with a notice).
- `/undo` uses in-memory file snapshots instead of git checkpoints.
- No custom inference-engine settings (CUDA/Strata), live hardware
  monitor, or desktop store; MCP client and llama-server/llama-swap lifecycle
  are managed, and model downloads with hardware-aware fit/quant selection
  are included (open HuggingFace search instead of a curated catalog).
  MCP remote transport handles streamable-HTTP sessions (`Mcp-Session-Id`).

## Attribution & license

Inspired by and partially ported from [Locode](https://github.com/octavia-23/locode)
by Akshat Yadav, used under the MIT License — see `LICENSE`. The bundled
`llama/` runtime binaries (llama.cpp, llama-swap) are upstream releases and
are not distributed in this repo.
