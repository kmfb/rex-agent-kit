# rex-agent-kit

Rex-native multi-tab AI Agent orchestration toolkit for [Superlogical Rex](https://www.superlogical.com/rex/). Built on Rex Server as the single source of truth—using standard **OSC 7501** (Program Status), **OSC 7577** (Program Resume), and Rex's embedded **Lua 5.1** runtime (`rex.on`, `rex.after`, `rex.every`, `rex.action`). Zero external dependencies, zero state JSON files, zero file locks, zero cross-process Language Server polling.

## Architecture (Rex-Native v2.2)

```mermaid
flowchart LR
    W["Agent Tab (agy / Claude Code / Codex)"] -->|"OSC 7501 + OSC 7577"| R["Rex Server<br/>(program_status + program_resume_records)"]
    R -->|"rex.on(program_status_changed / removed)"| L["watch.lua<br/>(OSC Edge + 120s Reconcile + 15m Stall Probe)"]
    L -->|"format + blob_read tail fp"| W
    L -->|"Serialized FIFO [WATCH-EVENT] / [WATCH-STALL]"| C["Coordinator Tab (radar)"]
    C -->|"rex do agent_dispatch (stuck_warning check)"| W
```

## Design Philosophy

1. **Rex Server is the State Store**: No `watch-state.json`, no `flock`, no cross-tab LS polling. Each `agy` tab owns an isolated Language Server, so `watch.lua` treats Rex Server's native **OSC 7501** (`program_status`) as the authoritative event source across `agy`, Claude Code, and Codex.
2. **Protocol-Only Hooks (<10ms)**: `bin/rex-agy-status-hook` and `bin/rex-agy-resume-hook` match both `agy` and versioned `agy.*` binaries, translate stdin JSON into OSC 7501/7577 sequences on `/dev/tty`, emit child `id=drain` (preserving root task context) on `Stop(fullyIdle=false)`, and always exit `0`.
3. **Single-Process Event Bus (`rex/watch.lua` + `bin/rex-watch`)**:
   - **Edge (`<1s`) & Serialized Queue**: Reacts to `terminal.program_status_changed` / `terminal.program_status_removed`; queues while `target` is `working`, and drains FIFO through `new_delivery_queue` (`write` → `0.35s` → `\r`) so back-to-back events never collide.
   - **Level Reconcile (`120s`)**: `rex.every(120, ...)` audits `rex.session.view{}` to recover any missed terminal OSC 7501 edge.
   - **15m Stall Probe (`[WATCH-STALL]`)**: Reads the last 20 lines via `format` + `blob_read` and hashes them in pure Lua; emits a one-shot `[WATCH-STALL]` warning when a `working`/`drain` tab shows zero screen changes for `stall_sec=900` (never fakes `done`).
4. **Native Actions & Fail-Fast Dispatch (`rex/agent-kit.lua` + `bin/rex-guard`)**: `agent_dispatch` and `agent_status` live directly in `init.lua` (`rex.action`), supporting CLI (`rex do ...`), `dry_run=true`, **OSC 7501 post-condition assertions** (`working`/`completed` transition + 1 self-healing `\r` retry + non-zero failure if unsubmitted), keybindings, and the Rex Command Palette (`rex.ui.pick` / `rex.ui.input`). At the CLI boundary, `bin/rex-guard` (`~/.config/rex/bin/rex`) refuses raw unsubmitted `rex send` targeting any OSC 7501 agent pane (`agy`, `claude-code`, `codex`, `opencode`), making dispatch safety 100% Agent-agnostic.

## Components

- **`rex/lib/core.lua`**: Pure Lua 5.1 state machine, `new_delivery_queue`, `read_terminal_tail`, `is_stuck_in_input_bar`, `build_dispatch_prompt`, and `[WATCH-EVENT]` / `[WATCH-STALL]` formatters (zero Rex dependency).
- **`rex/watch.lua` & `bin/rex-watch`**: Event-driven session watcher + 65-line single-instance POSIX `arm|status|disarm` wrapper.
- **`rex/agent-kit.lua` & `rex/init.lua`**: Native `agent_dispatch` and `agent_status` actions loaded by `init.lua`.
- **`bin/rex-guard`**: Zero-dependency PATH guard (`~/.config/rex/bin/rex`) that refuses raw `rex send` prompts on OSC 7501 agent panes (`exit 2`) across all Agent CLIs.
- **`rex/resume.lua`**: Safe Session Restore trust rules for `agy`, Claude Code, and `lazygit`.
- **`bin/rex-agy-status-hook` & `bin/rex-agy-resume-hook`**: Stateless OSC 7501 & OSC 7577 hooks wired via `config/hooks.json`.
- **`zsh/08-rex.zsh`**: Automatic Zsh command OSC 7501 status integration.
- **`skills/rex-swarm-ops/SKILL.md`**: Operational playbook (slot boundaries, single vs `/swarm` thresholds, mandatory pre-report `swarm(action="kill")`, hard-stop rules).

## Quick Start

```bash
git clone https://github.com/kmfb/rex-agent-kit.git
cd rex-agent-kit
./install.sh
rex config check && rex config reload
```

Ensure `~/.config/rex/bin` precedes `~/.local/bin` on your `PATH` (for `bin/rex-guard`), and optionally source `~/.config/rex/08-rex.zsh` in `~/.zshrc`. Customize allowed directories in `rex/resume.lua` if needed.

## Core Usage

### Inspect & supervise session (`rex-watch` / `agent_status`)

```bash
rex-watch arm --coordinator "$REX_BLOCK" --exclude study plan:notes --mode safe --max-turns 20 --ttl 8h --stall-sec 900
rex-watch status
rex-watch disarm
```
Pass `--exclude <block|label|app>` to watch session-wide while ignoring unrelated tabs so newly opened worker tabs wake automatically without restarting the watcher.

### Dispatch tasks safely (`agent_dispatch`)

```bash
rex do agent_dispatch label=feat:auth mode=swarm ensure_watch=true cwd="$PWD" prompt="Implement auth module with unit tests" --json
rex do agent_dispatch block="$worker_block" mode=single reason="Run scoped lint check" prompt="Run lint and summarize errors" --json
rex do agent_dispatch mode=single reason="Preview gate" prompt="echo ok" dry_run=true --json
```

## Safety & Hard-Stop Guardrails

- **Fail-open hooks**: Hooks never block `agy` and never write CSRF tokens or credentials to disk.
- **Busy-coordinator queueing + FIFO serialization**: Notifications wait until the coordinator tab is idle and never interleave before `\r`.
- **Monotonic turn budget & human stops**: Automatically stops on `budget_exhausted`; `SKILL.md` forbids autonomous production deploys, tags, secret edits, or resolving `blocked` (`ask_question`) prompts without human approval.

## Testing & Security Checks

```bash
rex do tests/core.test.lua          # or: lua5.1 tests/core.test.lua
python3 tests/hooks.test.py
python3 tests/guard.test.py
shellcheck bin/rex-guard install.sh
rex config check
gitleaks detect --no-git -s .
```

## License

[MIT](LICENSE)
