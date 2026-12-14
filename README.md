# rex-agent-kit

Rex-native multi-tab AI Agent orchestration toolkit for [Superlogical Rex](https://www.superlogical.com/rex/). Built on Rex Server as the single source of truth—using standard **OSC 7501** (Program Status), **OSC 7577** (Program Resume), and Rex's embedded **Lua 5.1** runtime (`rex.on`, `rex.after`, `rex.every`, `rex.action`). Zero external dependencies, zero state JSON files, zero file locks, zero detached daemons.

## Architecture (Rex-Native v2)

```mermaid
flowchart LR
    W["Agent Tab (agy / Claude Code / Codex)"] -->|"OSC 7501 + OSC 7577"| R["Rex Server<br/>(program_status + program_resume_records)"]
    R -->|"rex.on(program_status_changed)"| L["watch.lua<br/>(Edge + 5s Drain + 120s Reconcile)"]
    L -->|"In-memory ConversationService<br/>(when id=drain)"| W
    L -->|"[WATCH-EVENT] (queues while target busy)"| C["Coordinator Tab (radar)"]
    C -->|"rex do agent_dispatch"| W
```

## Design Philosophy

1. **Rex Server is the State Store**: No `watch-state.json`, no `flock`, no screen scraping. Tabs publish standard OSC 7501 (`state`, `app`, `id`, `msg`) and OSC 7577 (`--resume <conversationId>`). Works out of the box across Antigravity (`agy`), Claude Code, and Codex.
2. **Protocol-Only Hooks (<10ms)**: `bin/rex-agy-status-hook` and `bin/rex-agy-resume-hook` only translate `agy` stdin JSON into escape sequences on `/dev/tty` and exit `0`.
3. **Single-Process Event Bus (`rex/watch.lua`)**:
   - **Edge (`<1s`)**: Reacts immediately to `terminal.program_status_changed`. If the coordinator (`target`) is `working`, notifications queue in memory and flush FIFO when `target` returns to `idle`/`done`.
   - **On-Demand Drain (`5s`)**: When `agy` stops with `fullyIdle=false` (e.g., pending `/swarm` subagents), the hook emits child record `id=drain` (`state=working`). `watch.lua` extracts `conversationId` from `program_resume_records` and polls `ConversationService` (`GetConversation` + `ListConversations`) in-memory (`ANTIGRAVITY_CSRF_TOKEN` never hits disk), cancelling silently if the parent resumes `RUN_STATE_RUNNING` or emitting `DRAIN_IDLE` once all children settle.
   - **Level Reconcile (`120s`)**: `rex.every(120, ...)` audits `rex.session.view{}` to catch any missed transitions.
4. **Native Actions (`rex/agent-kit.lua`)**: `agent_dispatch` and `agent_status` live directly in `init.lua` (`rex.action`), usable from CLI (`rex do ...`), keybindings, and the Rex Command Palette (`rex.ui.pick` / `rex.ui.input`).

## Components

- **`rex/lib/core.lua`**: Pure Lua 5.1 state machine, `conversationId` extractor, dispatch gate validator, and `[WATCH-EVENT]` formatter (zero Rex runtime dependency).
- **`rex/watch.lua`**: Event-driven session watcher (`rex do ~/.config/rex/watch.lua -s "$REX_BLOCK" target="$REX_BLOCK" --for 8h`).
- **`rex/agent-kit.lua` & `rex/init.lua`**: Native `agent_dispatch` and `agent_status` actions loaded by `init.lua`.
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

Ensure `~/.local/bin` is on your `PATH`, and optionally source `~/.config/rex/08-rex.zsh` in `~/.zshrc`. Customize allowed directories in `rex/resume.lua` if needed.

## Core Usage

### Inspect session status

```bash
rex do agent_status --json
```

### Dispatch tasks safely (`agent_dispatch`)

```bash
rex do agent_dispatch label=feat:auth mode=swarm ensure_watch=true cwd="$PWD" prompt="Implement auth module with unit tests" --json
rex do agent_dispatch block="$worker_block" mode=single reason="Run scoped lint check" prompt="Run lint and summarize errors" --json
```

### Run the session watcher (`watch.lua`)

```bash
rex do ~/.config/rex/watch.lua -s "$REX_BLOCK" target="$REX_BLOCK" mode=safe max_turns=20 debounce=15 --for 8h
```

## Safety & Hard-Stop Guardrails

- **Fail-open hooks**: Hooks never block `agy` and never write CSRF tokens or credentials to disk.
- **Busy-coordinator queueing**: Notifications wait until the coordinator tab is idle instead of colliding mid-turn.
- **Monotonic turn budget & human stops**: Automatically stops on `budget_exhausted`; `SKILL.md` forbids autonomous production deploys, tags, secret edits, or resolving `blocked` (`ask_question`) prompts without human approval.

## Testing & Security Checks

```bash
rex do tests/core.test.lua          # or: lua5.1 tests/core.test.lua
python3 tests/hooks.test.py
rex config check
gitleaks detect --no-git -s .
```

## License

[MIT](LICENSE)
