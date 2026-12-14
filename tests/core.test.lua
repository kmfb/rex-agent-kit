-- Pure Lua 5.1 tests for rex/lib/core.lua.
-- Run with either:
--   rex do tests/core.test.lua
--   lua5.1 tests/core.test.lua

local function load_core()
  local info = debug.getinfo(1, "S")
  local src = info and info.source or ""
  local dir = src:match("^@(.+)/tests/[^/]+$")
  if dir then
    return dofile(dir .. "/rex/lib/core.lua")
  end
  return dofile("./rex/lib/core.lua")
end

local core = load_core()

local passed = 0
local function test(name, fn)
  fn()
  passed = passed + 1
  print("PASS: " .. name)
end

local function make_clock(start_ts)
  local ts = start_ts or 1000
  return function()
    return ts
  end, function(delta)
    ts = ts + delta
    return ts
  end
end

test("edge wakeup + updated_at dedupe + debounce", function()
  local now, advance = make_clock(1000)
  local w = core.new_watcher({
    target = "block:radar",
    mode = "safe",
    max_turns = 20,
    debounce_sec = 15,
    now = now,
  })

  local a1 = w:on_status_changed("block:w1", "feat:auth", nil, {
    state = "done",
    app = "antigravity",
    updated_at = "2026-12-14T10:00:00Z",
    msg = "NO_TOOL_CALL",
  })
  assert(#a1 == 1 and a1[1].type == "deliver")
  assert(a1[1].text:find("block=block:w1", 1, true))
  assert(a1[1].text:find("label=feat:auth", 1, true))
  assert(a1[1].text:find("state=done", 1, true))
  assert(a1[1].text:find("rem=19/20", 1, true))

  -- Different updated_at within 15s debounce is suppressed.
  advance(5)
  local a2 = w:on_status_changed("block:w1", "feat:auth", nil, {
    state = "error",
    app = "antigravity",
    updated_at = "2026-12-14T10:00:05Z",
    msg = "ERROR",
  })
  assert(#a2 == 0)

  -- Same updated_at watermark must dedupe even after debounce passes.
  advance(20)
  local a3 = w:on_status_changed("block:w1", "feat:auth", nil, {
    state = "done",
    app = "antigravity",
    updated_at = "2026-12-14T10:00:00Z",
    msg = "NO_TOOL_CALL",
  })
  assert(#a3 == 0)

  -- After debounce window elapses, new event delivers.
  advance(5)
  local a4 = w:on_status_changed("block:w1", "feat:auth", nil, {
    state = "error",
    app = "antigravity",
    updated_at = "2026-12-14T10:00:30Z",
    msg = "ERROR",
  })
  assert(#a4 == 1 and a4[1].text:find("state=error", 1, true))
  assert(a4[1].text:find("rem=18/20", 1, true))
end)

test("target busy queues notifications and flushes FIFO when idle", function()
  local now = make_clock(2000)
  local w = core.new_watcher({
    target = "block:radar",
    now = now,
  })

  assert(#w:on_status_changed("block:radar", "radar", nil, { state = "working", app = "antigravity" }) == 0)
  assert(w.target_busy == true)

  local a1 = w:on_status_changed("block:w1", "feat:a", nil, {
    state = "done",
    app = "antigravity",
    updated_at = "t1",
  })
  local a2 = w:on_status_changed("block:w2", "feat:b", nil, {
    state = "blocked",
    app = "claude-code",
    updated_at = "t2",
    msg = "Waiting for user answer",
  })
  assert(#a1 == 0 and #a2 == 0)
  assert(#w.queue == 2)

  local flushed = w:on_status_changed("block:radar", "radar", nil, { state = "done", app = "antigravity" })
  assert(#flushed == 2)
  assert(flushed[1].text:find("label=feat:a", 1, true))
  assert(flushed[2].text:find("label=feat:b", 1, true))
  assert(#w.queue == 0)
end)

test("lost wakeup regression: drain resolves to DRAIN_IDLE when parent+child turn idle", function()
  local now, advance = make_clock(3000)
  local w = core.new_watcher({
    target = "block:radar",
    now = now,
  })

  local a1 = w:on_status_changed("block:w1", "feat:swarm", "drain", {
    state = "working",
    app = "agy",
    msg = "awaiting-subagents",
  })
  assert(#a1 == 1 and a1[1].type == "start_drain")
  assert(w.drains["block:w1"] ~= nil)

  -- Child still running after 30s -> keep polling, 0 notifications.
  advance(30)
  local a2 = w:evaluate_drain(
    "block:w1",
    "feat:swarm",
    { runState = "RUN_STATE_IDLE", updateTime = "2026-12-14T10:01:00Z" },
    { { runState = "RUN_STATE_RUNNING" } }
  )
  assert(#a2 == 0 and w.drains["block:w1"] ~= nil)

  -- 60s later all idle -> cancel drain + deliver DRAIN_IDLE exactly once.
  advance(30)
  local a3 = w:evaluate_drain(
    "block:w1",
    "feat:swarm",
    { runState = "RUN_STATE_IDLE", updateTime = "2026-12-14T10:01:30Z" },
    { { runState = "RUN_STATE_IDLE" } }
  )
  assert(#a3 == 2)
  assert(a3[1].type == "cancel_drain")
  assert(a3[2].type == "deliver" and a3[2].text:find("msg=DRAIN_IDLE", 1, true))
  assert(w.drains["block:w1"] == nil)
end)

test("legitimate subagent wait returning parent to RUNNING cancels drain with 0 false positives", function()
  local now, advance = make_clock(4000)
  local w = core.new_watcher({
    target = "block:radar",
    drain_timeout_sec = 300,
    now = now,
  })

  w:on_status_changed("block:w1", "feat:swarm", "drain", { state = "working", app = "antigravity" })
  advance(10)
  local a = w:evaluate_drain(
    "block:w1",
    "feat:swarm",
    { runState = "RUN_STATE_RUNNING", updateTime = "t" },
    {}
  )
  assert(#a == 1 and a[1].type == "cancel_drain")
  assert(w.drains["block:w1"] == nil and w.turns_used == 0)

  -- Drain timeout also cancels cleanly without emitting false done.
  w:on_status_changed("block:w2", "feat:swarm2", "drain", { state = "working", app = "antigravity" })
  advance(305)
  local b = w:evaluate_drain("block:w2", "feat:swarm2", { runState = "RUN_STATE_IDLE", updateTime = "t2" }, { { runState = "RUN_STATE_RUNNING" } })
  assert(#b == 1 and b[1].type == "cancel_drain")
  assert(w.turns_used == 0)
end)

test("cross-agent OSC 7501, conversationId extraction, dispatch gate, and turn budget", function()
  local cid = core.extract_conversation_id({
    {
      command = { "agy", "--resume", "c0fc4368-b0ea-41ac-9b38-8440ad124662", "--mode", "plan" },
      reported_command = { "agy", "--resume", "c0fc4368-b0ea-41ac-9b38-8440ad124662" },
    },
  })
  assert(cid == "c0fc4368-b0ea-41ac-9b38-8440ad124662")

  local p1, err1 = core.build_dispatch_prompt({ mode = "single", prompt = "Fix\nbug" })
  assert(p1 == nil and err1:find("reason", 1, true))
  local p2, err2 = core.build_dispatch_prompt({ mode = "single", reason = "<=25 files", prompt = "Fix\n  bug" })
  assert(p2 == "Fix bug" and err2 == nil)
  local p3 = core.build_dispatch_prompt({ mode = "swarm", prompt = "Big refactor" })
  assert(p3:find("swarm(action='kill')", 1, true))

  local now, advance = make_clock(5000)
  local w = core.new_watcher({ target = "block:radar", max_turns = 1, debounce_sec = 0, now = now })

  -- Non-agy agent works natively via OSC 7501 and does not start drain.
  local d1 = w:on_status_changed("block:codex", "codex-tab", "drain", { state = "working", app = "codex" })
  assert(#d1 == 0)
  local d2 = w:on_status_changed("block:codex", "codex-tab", nil, { state = "done", app = "codex", updated_at = "c1" })
  assert(#d2 == 1 and d2[1].type == "deliver")

  -- Second event hits max_turns=1 -> emits budget_exhausted + stop.
  advance(1)
  local d3 = w:on_status_changed("block:claude", "claude-tab", nil, { state = "done", app = "claude-code", updated_at = "c2" })
  assert(#d3 == 2)
  assert(d3[1].text:find("state=budget_exhausted", 1, true))
  assert(d3[2].type == "stop" and d3[2].reason == "budget_exhausted")
end)

test("level reconcile baselines history and catches missed idle transitions", function()
  local now = make_clock(6000)
  local w = core.new_watcher({ target = "block:radar", now = now })

  w:baseline_block("block:old", { state = "done", app = "antigravity", updated_at = "old-ts" })

  local actions = w:on_reconcile_snapshot({
    {
      block_id = "block:old",
      label = "old-tab",
      root_record = { state = "done", app = "antigravity", updated_at = "old-ts" },
      has_drain = false,
    },
    {
      block_id = "block:missed",
      label = "ops:e2e",
      root_record = { state = "working", effective_app = "antigravity", updated_at = "w-ts" },
      has_drain = false,
      conv_state = { runState = "RUN_STATE_IDLE", updateTime = "2026-12-14T11:00:00Z" },
      child_states = {},
    },
  })

  assert(#actions == 1 and actions[1].type == "deliver")
  assert(actions[1].text:find("label=ops:e2e", 1, true))
  assert(actions[1].text:find("msg=RECONCILE_IDLE", 1, true))
end)

print(string.format("All %d tests passed.", passed))
return { passed = passed }
