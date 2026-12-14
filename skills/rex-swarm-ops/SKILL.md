---
name: rex-swarm-ops
description: Enforce multi-tab Rex slot boundaries, single-agent vs in-tab /swarm thresholds, gated Rex agent_dispatch actions, and Rex-native watch.lua event supervision. Use when coordinating Rex tabs, deciding whether to launch /swarm, dispatching tasks, or running agent_status.
---

# Rex + `/swarm` Operational Rules

Lightweight engineering rules for multi-tab Agent orchestration using Rex-native primitives (`rex do agent_dispatch`, `rex do agent_status`, `rex do watch.lua`, OSC 7501/7577, and `agy /swarm`).

## 1. Rex Slot Boundaries

| Slot | Mode | Boundary |
|---|---|---|
| `radar` | `plan` (singleton) | **Read-only global observer & L1 coordinator** (never edits code, commits, or pushes). Dispatches contracts via `rex do agent_dispatch`, opens/closes short-lived tabs, and steps back without micro-managing tab internals. |
| `feat:<name>` / `fix:<name>` | `auto` | **Isolated worktree per tab**; never share one dirty working tree across multiple active tabs; close tab & prune worktree right after merge. |
| `ops:<topic>` | `auto` | Releases, dotfile/infra convergence, and `< 1h` emergency fixes; rotate or close immediately when finished. |
| `plan:<topic>` | `plan` | Clean read-only design discussion; persist decision to repo SSOT and close immediately instead of coding in stale planning context. |
| `study` | clean-room | Isolated learning workspace; zero production credentials or private repo context. |

- **`radar` stateless discipline**:
  1. Always run live probes (`rex do agent_status --json` + `rex capture ... | tail -n 20` + `git status`) before dispatching or closing tabs; never act from memory.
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
- **Pre-Report Swarm Cleanup (CRITICAL)**: Before outputting your final summary, the coordinator MUST call `swarm(action="kill")` on finished/monitor workers so no orphan background tasks block `Stop` idle signaling (`fullyIdle: true`).

## 3. Cross-Tab Dispatch (`rex do agent_dispatch`)

- Dispatch tasks via Rex's `init.lua` action instead of raw `rex send` so single-line normalization, `--mode` gate (`mode=single reason="..."` vs `mode=swarm`), busy-tab rejection, and optional `watch.lua` startup are enforced natively:
  ```sh
  rex do agent_dispatch label=feat:auth mode=swarm ensure_watch=true cwd="$PWD" prompt="..." --json
  ```
- Inspect live session state via:
  ```sh
  rex do agent_status --json
  ```
- Never interrupt a tab mid-turn without checking `agent_status` and `rex capture -b <id> --trim | tail -n 20`.

## 4. Rex-Native Event Autopilot (`watch.lua`)

- **Zero state files, zero daemons**: `rex-agy-status-hook` writes OSC 7501 (`state=...`, plus `id=drain` when `fullyIdle=false`), `rex-agy-resume-hook` writes OSC 7577 (`conversationId`). Rex Server holds the single source of truth.
- **3-layer anti-lost-wakeup + busy queueing**:
  1. **Edge (`<1s`)**: `rex.on("terminal.program_status_changed")` emits `[WATCH-EVENT]`; queues while coordinator `target` is `working` and flushes FIFO when `target` becomes `idle`/`done`.
  2. **On-Demand Drain (`5s`)**: When `id=drain` arrives on an `agy` tab, `rex.after(5, ...)` polls `ConversationService` in-memory (`ANTIGRAVITY_CSRF_TOKEN` never touches disk); stops silently on `RUN_STATE_RUNNING`, emits `DRAIN_IDLE` once all children finish.
  3. **Level Reconcile (`120s`)**: `rex.every(120, ...)` scans `rex.session.view{}` to recover any missed transition.
- **Run manually**: `rex do ~/.config/rex/watch.lua -s "$REX_BLOCK" target="$REX_BLOCK" mode=safe max_turns=20 --for 8h`
- **Hard-Stop Rules (stop watch and wait for human)**:
  1. Production releases, tags, app store submissions, or production DB schema changes;
  2. Shared infrastructure, destructive deletions, or SOPS/secret vault edits;
  3. 2 consecutive identical failures in the same tab, or `state=budget_exhausted`;
  4. Any `state=blocked` (`ask_question`) requiring human product, security, or credential judgment.
