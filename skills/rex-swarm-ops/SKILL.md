---
name: rex-swarm-ops
description: Enforce multi-tab Rex slot boundaries, single-agent vs in-tab /swarm thresholds, rex-dispatch cross-tab handoff rules, and event-driven rex-watch autopilot. Use when coordinating Rex tabs, deciding whether to launch /swarm, dispatching prompts via rex-dispatch, or arming rex-watch.
---

# Rex + `/swarm` Operational Rules

Lightweight engineering rules for multi-tab Agent orchestration (`rex` + `rex-dispatch` + `rex-watch` + `agy /swarm`).

## 1. Rex Slot Boundaries

| Slot | Mode | Boundary |
|---|---|---|
| `radar` | `plan` (singleton) | **Read-only global observer & L1 coordinator** (never edits code, commits, or pushes). Dispatches contracts via `rex-dispatch`, opens/closes short-lived tabs, and steps back without micro-managing tab internals. |
| `feat:<name>` / `fix:<name>` | `auto` | **Isolated worktree per tab**; never share one dirty working tree across multiple active tabs; close tab & prune worktree right after merge. |
| `ops:<topic>` | `auto` | Releases, dotfile/infra convergence, and `< 1h` emergency fixes; rotate or close immediately when finished. |
| `plan:<topic>` | `plan` | Clean read-only design discussion; persist decision to repo SSOT and close immediately instead of coding in stale planning context. |
| `study` | clean-room | Isolated learning workspace; zero production credentials or private repo context. |

- **`radar` stateless discipline**:
  1. Always run live probes (`rex window ls` + `rex capture ... | tail -n 20` + `git status`) before dispatching or closing tabs; never act from memory.
  2. Keep captures bounded (`tail -n 20`) and delegate broad multi-file scans to a read-only `research` subagent.
  3. Rotate `radar` cleanly between major waves (`/compact` or fresh `radar` window).

## 2. Single Agent vs In-Tab `/swarm`

- **Single Agent**: `<= 25` files, tightly coupled linear work, or `< 1h` -> stay single-agent in current tab (do not spawn `/swarm` for small tasks).
- **26–35 file gray zone**: promote to `/swarm` only if work splits cleanly into disjoint write sets.
- **Promote to in-tab `/swarm`** when ANY applies: `> 35` files, `>= 2` orthogonal file/module slices, or `> 1h` parallelizable execution.
- **Role & Hardware Discipline**:
  - **Coordinator & Read-Only Verifier** (`workspace: "inherit"`): strong reasoning model; splits interfaces, enforces write-set isolation, runs independent verification, never writes bulk implementation directly.
  - **Writers** (`workspace: "share"`): fast medium model with strictly non-overlapping paths.
  - **Low-Memory Host Cap (e.g., 8GB RAM)**: limit concurrent active subagents/workers to **2–3 max** to avoid Swap thrashing.
- **Pre-`/swarm` WIP Checkpoint**: ensure `git status --porcelain` is clean (commit `wip:` checkpoint first if dirty) before spawning `workspace: "share"` workers.

## 3. Cross-Tab Dispatch (`rex-dispatch`)

- Always send prompts across tabs with `rex-dispatch` rather than raw `rex send` so single-line formatting, `--mode` gate (`--mode single --reason "..."` vs `--mode swarm`), idle-prompt readiness check, settle delay before Enter, auto-registration into `rex-watch`, and post-submit `rex capture` verification are enforced mechanically.
- Never interrupt a tab mid-turn without capturing its tail first (`rex capture -b <id> --trim | tail -n 20`).

## 4. Event-Driven Autopilot (`rex-watch`)

- **Zero-daemon architecture**: `rex-agy-status-hook` emits OSC 7501 and spawns `rex-watch notify` only when `~/.local/state/rex/radar-watch.json` is armed and hits a terminal event (`Stop` with `NO_TOOL_CALL` / `WATCH_ERR`, filtering intermediate `TERMINAL_CUSTOM_HOOK`, or `ask_question`).
- **5-layer circuit breaker**: `flock` serialization, self-loop & non-watched block rejection, TTL expiry, 15s debounce, live coordinator check via `rex window ls --json`, and monotonic turn budget (`budget_exhausted` auto-disarms).
- **Commands**:
  - Arm: `rex-watch arm --coordinator <radar_block> --watch <b1> [b2...] --max-turns 20 --ttl 8h --mode safe|overnight --debounce 15`
  - Manage: `rex-watch status`, `rex-watch add <b...>`, `rex-watch remove <b...>`, `rex-watch disarm`
- **Hard-Stop Rules (disarm immediately and wait for human)**:
  1. Production releases, tags, app store submissions, or production DB schema changes;
  2. Shared infrastructure, destructive deletions, or SOPS/secret vault edits;
  3. 2 consecutive identical failures in the same tab, or `state=budget_exhausted`;
  4. Any `state=blocked` (`ask_question`) requiring human product, security, or credential judgment.
