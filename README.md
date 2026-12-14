# rex-agent-kit

Zero-daemon, event-driven multi-tab AI Agent orchestration toolkit for [Superlogical Rex](https://www.superlogical.com/rex/) and Antigravity CLI (`agy`). Built strictly with Python 3 stdlib, POSIX shell, and Lua so it runs cleanly even on low-RAM laptops with zero resident background servers.

## Architecture

```mermaid
flowchart LR
    W["Worker Tab (agy)"] -->|"Lifecycle hooks"| H["rex-agy-status-hook<br/>(classify_stop SSOT)"]
    H -->|"Terminal status"| O["OSC 7501<br/>(Tab LED)"]
    H -->|"NO_TOOL_CALL / error / ask_question"| N["rex-watch notify<br/>(flock + TTL + debounce + budget)"]
    N -->|"[WATCH-EVENT]"| C["Coordinator Tab (radar)"]
    C -->|"rex-dispatch<br/>(--mode, readiness, settle, watch)"| W
```

## Components

- **`bin/rex-watch`**: File-locked (`flock`) event-driven autopilot (`arm` / `add` / `remove` / `status` / `disarm` / `notify`) with 5-layer circuit breakers: self-loop & unwatched block rejection, TTL expiry, 15s per-block debounce, coordinator liveness check via `rex window ls --json`, and monotonic turn budget (`budget_exhausted`).
- **`bin/rex-dispatch`**: Safe single-line cross-tab prompt dispatcher enforcing explicit `--mode single|swarm`, justification (`--reason` for single mode), `agy` idle-prompt check, Enter settle delay, auto-registration into armed `rex-watch`, and post-submit `rex capture` verification.
- **`bin/rex-agy-status-hook` & `bin/rex-agy-resume-hook`**: Antigravity lifecycle hooks emitting OSC 7501 tab states and OSC 7577 session restore metadata, filtering intermediate `TERMINAL_CUSTOM_HOOK` stops via `classify_stop()` SSOT.
- **`config/hooks.json`**: Hook wiring for `~/.gemini/antigravity-cli/config/hooks.json`.
- **`rex/`**: Rex Lua helpers (`init.lua`, `resume.lua` for safe session auto-resume trust directories).
- **`zsh/08-rex.zsh`**: Automatic Zsh command OSC 7501 status integration.
- **`skills/rex-swarm-ops/SKILL.md`**: Operational playbook covering Rex slot boundaries, single-agent vs in-tab `/swarm` thresholds, `rex-dispatch`, and `rex-watch` hard-stop guardrails.

## Quick Start

```bash
git clone https://github.com/kmfb/rex-agent-kit.git
cd rex-agent-kit
./install.sh
```

Ensure `~/.local/bin` is on your `PATH`, and optionally source `~/.config/rex/08-rex.zsh` in `~/.zshrc`. Customize allowed directories in `rex/resume.lua` if needed.

## Core Commands

### Event-driven coordinator (`rex-watch`)

```bash
rex-watch arm --coordinator "$REX_BLOCK" --watch block:worker1 block:worker2 --max-turns 20 --ttl 8h --mode safe
rex-watch status
rex-watch add block:worker3
rex-watch remove block:worker1
rex-watch disarm
```

### Safe cross-tab dispatch (`rex-dispatch`)

```bash
rex-dispatch --block block:worker1 --mode single --reason "Run scoped lint check" --brief "Run project lint and summarize errors"
rex-dispatch --block block:worker2 --mode swarm --brief "Implement module A in isolated worktree"
rex-dispatch --block block:worker1 --mode single --reason "Preview plan" --brief "echo ok" --dry-run
```

## Safety & Hard-Stop Guardrails

- **No polling daemons**: `rex-watch` wakes the coordinator only on terminal events (`NO_TOOL_CALL`, errors, or `ask_question`).
- **Budget & TTL self-disarm**: automatically disarms on TTL expiration, coordinator window closure, or `remaining_turns == 0`.
- **Human-in-the-loop stops**: always stop and defer to the user before production deploys/tags, destructive deletions, secret edits, or `ask_question` product decisions.

## Testing & Security Checks

```bash
python3 tests/rex-watch.test.py
python3 tests/rex-dispatch.test.py
gitleaks detect --no-git -s .
```

## License

[MIT](LICENSE)
