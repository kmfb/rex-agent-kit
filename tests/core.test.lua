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

test("target busy queues FIFO and flushes on root done or status_removed", function()
  local now = make_clock(2000)
  local w = core.new_watcher({ target = "block:radar", now = now })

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
  assert(#a1 == 0 and #a2 == 0 and #w.queue == 2)

  local flushed = w:on_status_changed("block:radar", "radar", nil, { state = "done", app = "antigravity" })
  assert(#flushed == 2)
  assert(flushed[1].text:find("label=feat:a", 1, true))
  assert(flushed[2].text:find("label=feat:b", 1, true))
  assert(#w.queue == 0 and w.target_busy == false)

  -- Verify program_status_removed on root resets target_busy and flushes queued messages.
  w:on_status_changed("block:radar", "radar", nil, { state = "working", app = "antigravity" })
  assert(w.target_busy == true)
  w:on_status_changed("block:w3", "feat:c", nil, { state = "done", app = "codex", updated_at = "t3" })
  assert(#w.queue == 1)
  local unflushed = w:on_status_removed("block:radar", { "drain" })
  assert(#unflushed == 0 and w.target_busy == true)
  local unblocked = w:on_status_removed("block:radar", { "" })
  assert(#unblocked == 1 and unblocked[1].text:find("label=feat:c", 1, true))
  assert(w.target_busy == false)
end)

test("new_delivery_queue serializes writes before \\r and defers request_stop", function()
  local ops, timers, stopped = {}, {}, false
  local q = core.new_delivery_queue(
    function(data)
      ops[#ops + 1] = data
      return true
    end,
    function(delay, fn)
      timers[#timers + 1] = { delay = delay, fn = fn }
    end,
    function()
      stopped = true
    end
  )

  q:enqueue("msg1")
  q:enqueue("msg2")
  q:request_stop()

  -- First item written, second NOT written yet until first `\r` + settle completes.
  assert(#ops == 1 and ops[1] == "msg1" and stopped == false)
  assert(#timers == 1 and timers[1].delay == 0.35)

  table.remove(timers, 1).fn() -- writes "\r"
  assert(#ops == 2 and ops[2] == "\r" and stopped == false)
  table.remove(timers, 1).fn() -- pumps msg2
  assert(#ops == 3 and ops[3] == "msg2" and stopped == false)
  table.remove(timers, 1).fn() -- writes "\r" for msg2
  assert(#ops == 4 and ops[4] == "\r" and stopped == false)
  table.remove(timers, 1).fn() -- queue empty -> schedules stop
  assert(stopped == false and #timers == 1)
  table.remove(timers, 1).fn()
  assert(stopped == true)
end)

test("15m WATCH-STALL detection and read_terminal_tail pagination", function()
  local now, advance = make_clock(4000)
  local w = core.new_watcher({
    target = "block:radar",
    stall_threshold_sec = 900,
    now = now,
  })

  local fp1 = core.tail_fingerprint("working...\nstep 1\n")
  w:baseline_block("block:w1", { state = "working", app = "antigravity" }, fp1)

  -- Unchanged at 899s -> no alert.
  advance(899)
  assert(#w:evaluate_stall("block:w1", "feat:x", fp1) == 0)

  -- Unchanged at 900s -> emits WATCH-STALL once.
  advance(1)
  local a1 = w:evaluate_stall("block:w1", "feat:x", fp1)
  assert(#a1 == 1 and a1[1].text:find("[WATCH-STALL]", 1, true))
  assert(a1[1].text:find("idle_min=15", 1, true))

  -- Does not spam repeat stall alerts on unchanged screen.
  advance(300)
  assert(#w:evaluate_stall("block:w1", "feat:x", fp1) == 0)

  -- Changing screen output resets timer; after another 900s triggers again.
  local fp2 = core.tail_fingerprint("working...\nstep 2\n")
  assert(#w:evaluate_stall("block:w1", "feat:x", fp2) == 0)
  advance(900)
  local a2 = w:evaluate_stall("block:w1", "feat:x", fp2)
  assert(#a2 == 1 and a2[1].text:find("[WATCH-STALL]", 1, true))

  -- Test read_terminal_tail blob_read pagination.
  local calls = {}
  local tail = core.read_terminal_tail(function(method, args)
    calls[#calls + 1] = method
    if method == "format" then
      return { id = "blob-1", content = "short", total = 100 }
    elseif method == "blob_read" then
      if args.offset == 0 then
        return { data = "line1\nline2\n", eof = false, total = 100 }
      else
        return { data = "line3\n", eof = true, total = 100 }
      end
    end
  end, 2)
  assert(#tail == 2 and tail[1] == "line2" and tail[2] == "line3")
end)

test("is_stuck_in_input_bar, build_dispatch_prompt, conversationId, deferred budget stop", function()
  assert(core.is_stuck_in_input_bar({
    "──────────────────────────",
    "> 任务同步：[Pasted text 120 chars]",
    "──────────────────────────",
  }, "任务同步：继续排查") == true)
  assert(core.is_stuck_in_input_bar({
    "Running tests...",
    "All checks passed.",
  }, "Run tests") == false)

  local cid = core.extract_conversation_id({
    {
      command = { "agy", "--resume", "c0fc4368-b0ea-41ac-9b38-8440ad124662", "--mode", "plan" },
      reported_command = { "agy", "--resume", "c0fc4368-b0ea-41ac-9b38-8440ad124662" },
    },
  })
  assert(cid == "c0fc4368-b0ea-41ac-9b38-8440ad124662")

  local b1, e1 = core.build_dispatch_prompt({ mode = "single", prompt = "Fix\nbug" })
  assert(b1 == nil and e1:find("single line", 1, true))
  local b2, e2 = core.build_dispatch_prompt({ mode = "single", prompt = "Fix bug" })
  assert(b2 == nil and e2:find("reason", 1, true))
  local b3 = core.build_dispatch_prompt({ mode = "swarm", prompt = "Big refactor" })
  assert(b3.prefix_added == true and b3.reminder_added == true and b3.cleanup_reminder_added == true)
  assert(b3.payload:match("^/swarm Big refactor") and b3.payload:find("swarm(action='kill')", 1, true))

  -- Turn budget exhaustion while target_busy defers stop until target flushes.
  local now, advance = make_clock(5000)
  local w = core.new_watcher({ target = "block:radar", max_turns = 1, debounce_sec = 0, now = now })
  local d1 = w:on_status_changed("block:codex", "codex-tab", "drain", { state = "working", app = "codex" })
  assert(#d1 == 0)
  local d2 = w:on_status_changed("block:codex", "codex-tab", nil, { state = "done", app = "codex", updated_at = "c1" })
  assert(#d2 == 1 and d2[1].type == "deliver")

  w:on_status_changed("block:radar", "radar", nil, { state = "working", app = "antigravity" })
  advance(1)
  local d3 = w:on_status_changed("block:claude", "claude-tab", nil, { state = "done", app = "claude-code", updated_at = "c2" })
  assert(#d3 == 0 and #w.queue == 1 and w.pending_stop == true)
  local flushed = w:set_target_busy(false)
  assert(#flushed == 2 and flushed[1].text:find("state=budget_exhausted", 1, true) and flushed[2].type == "stop")
end)

test("level reconcile catches missed terminal edge (unless drain) and triggers stall", function()
  local now, advance = make_clock(6000)
  local w = core.new_watcher({ target = "block:radar", stall_threshold_sec = 900, now = now })

  w:baseline_block("block:old", { state = "done", app = "antigravity", updated_at = "old-ts" })
  local working_fp = core.tail_fingerprint("building...")
  w:baseline_block("block:stalled", { state = "working", app = "agy" }, working_fp)

  advance(900)
  local actions = w:on_reconcile_snapshot({
    {
      block_id = "block:old",
      label = "old-tab",
      root_record = { state = "done", app = "antigravity", updated_at = "old-ts" },
      has_drain = false,
    },
    {
      block_id = "block:missed",
      label = "feat:missed",
      root_record = { state = "done", app = "antigravity", updated_at = "new-ts", msg = "NO_TOOL_CALL" },
      has_drain = false,
    },
    {
      block_id = "block:drain_active",
      label = "feat:swarm",
      root_record = { state = "working", app = "antigravity" },
      has_drain = true,
      capture_fp = core.tail_fingerprint("subagent running " .. tostring(now())),
    },
    {
      block_id = "block:stalled",
      label = "feat:hung",
      root_record = { state = "working", effective_app = "agy" },
      has_drain = false,
      capture_fp = working_fp,
    },
  })

  assert(#actions == 2)
  assert(actions[1].type == "deliver" and actions[1].text:find("label=feat:missed", 1, true))
  assert(actions[2].type == "deliver" and actions[2].text:find("[WATCH-STALL]", 1, true) and actions[2].text:find("label=feat:hung", 1, true))
end)

test("exclude blocks by ID, label, and app while dynamic new agy tabs wake without restart", function()
  local seen = {
    ["block:cli1"] = { block_id = "block:cli1", window_label = "worker:main", label = "worker:main" },
    ["block:study1"] = { block_id = "block:study1", window_label = "study", label = "study" },
  }
  local excl = core.parse_exclude_arg("block:cli1,study,droid", seen)
  assert(excl ~= nil)
  assert(core.is_block_excluded(excl, "block:cli1", "other", "antigravity") == true)
  assert(core.is_block_excluded(excl, "block:other", "study", "agy") == true)
  assert(core.is_block_excluded(excl, "block:any", "worker:main", "droid") == true)
  assert(core.is_block_excluded(excl, "block:new1", "feat:new-tab", "agy") == false)

  local now = make_clock(6000)
  local w = core.new_watcher({ target = "block:radar", exclude = excl, debounce_sec = 0, now = now })

  assert(#w:on_status_changed("block:cli1", "worker:main", nil, { state = "done", app = "droid", updated_at = "d1" }) == 0)
  assert(#w:on_status_changed("block:new1", "feat:new-tab", nil, { state = "done", app = "agy", updated_at = "n1", msg = "NO_TOOL_CALL" }) == 1)

  local rec = w:on_reconcile_snapshot({
    { block_id = "block:cli1", label = "worker:main", root_record = { state = "done", app = "droid", updated_at = "d2" }, has_drain = false },
    { block_id = "block:study1", label = "study", root_record = { state = "done", app = "agy", updated_at = "s1" }, has_drain = false },
    { block_id = "block:new2", label = "feat:later-tab", root_record = { state = "done", app = "agy", updated_at = "n2", msg = "NO_TOOL_CALL" }, has_drain = false },
  })
  assert(#rec == 1 and rec[1].text:find("block=block:new2", 1, true))
end)

test("verify_dispatch_delivery passes on immediate OSC 7501 working transition", function()
  local polls = 0
  local enters = 0
  local res = core.verify_dispatch_delivery({
    payload = "Build 5 iOS",
    block_id = "block:w1",
    pre_root = { state = "done", updated_at = "t0" },
    verify_sec = 2.0,
    read_status_fn = function()
      polls = polls + 1
      if polls >= 2 then
        return { state = "working", updated_at = "t1" }, nil
      end
      return { state = "done", updated_at = "t0" }, nil
    end,
    capture_tail_fn = function()
      return { "Working..." }
    end,
    send_enter_fn = function()
      enters = enters + 1
      return true, nil
    end,
  })
  assert(res.ok == true and res.verified_by == "osc7501_working")
  assert(res.retried_enter == false and res.stuck_warning == false and enters == 0)
end)

test("verify_dispatch_delivery auto-retries Enter when stuck then transitions to working", function()
  local retried = false
  local res = core.verify_dispatch_delivery({
    payload = "Build 5 iOS long instruction",
    block_id = "block:w2",
    pre_root = { state = "done", updated_at = "t0" },
    verify_sec = 0.8,
    retry_sec = 0.8,
    read_status_fn = function()
      if retried then
        return { state = "working", updated_at = "t1" }, nil
      end
      return { state = "done", updated_at = "t0" }, nil
    end,
    capture_tail_fn = function()
      if retried then
        return { "Generating..." }
      end
      return { "> Build 5 iOS long instruction" }
    end,
    send_enter_fn = function()
      retried = true
      return true, nil
    end,
  })
  assert(res.ok == true and res.verified_by == "osc7501_working_after_retry")
  assert(res.retried_enter == true and res.stuck_warning == false)
end)

test("verify_dispatch_delivery fails non-ok when OSC 7501 pane never transitions after retry", function()
  local enters = 0
  local res = core.verify_dispatch_delivery({
    payload = "Fix tests",
    block_id = "block:w3",
    pre_root = { state = "done", updated_at = "t0" },
    verify_sec = 0.8,
    retry_sec = 0.8,
    read_status_fn = function()
      return { state = "done", updated_at = "t0" }, nil
    end,
    capture_tail_fn = function()
      return { "ready" }
    end,
    send_enter_fn = function()
      enters = enters + 1
      return true, nil
    end,
  })
  assert(res.ok == false and enters == 1)
  assert(res.err:find("did not transition to working", 1, true))
end)

test("verify_dispatch_delivery fails non-ok when non-OSC pane stays stuck in input bar", function()
  local enters = 0
  local res = core.verify_dispatch_delivery({
    payload = "Run build and test",
    block_id = "block:plain",
    pre_root = nil,
    verify_sec = 0.5,
    retry_sec = 0.5,
    capture_tail_fn = function()
      return { "> Run build and test" }
    end,
    send_enter_fn = function()
      enters = enters + 1
      return true, nil
    end,
  })
  assert(res.ok == false and enters == 1)
  assert(res.err:find("still stuck in input bar", 1, true))
end)

test("verify_dispatch_delivery accepts fast OSC completion and clean non-OSC tail", function()
  local res_fast = core.verify_dispatch_delivery({
    payload = "Quick question",
    block_id = "block:w4",
    pre_root = { state = "done", updated_at = "t0" },
    verify_sec = 0.8,
    read_status_fn = function()
      return { state = "done", updated_at = "t1" }, nil
    end,
    capture_tail_fn = function()
      return { "Done" }
    end,
  })
  assert(res_fast.ok == true and res_fast.verified_by == "osc7501_completed")

  local res_plain = core.verify_dispatch_delivery({
    payload = "echo hello",
    block_id = "block:plain2",
    pre_root = nil,
    verify_sec = 0.5,
    capture_tail_fn = function()
      return { "hello", "$ " }
    end,
  })
  assert(res_plain.ok == true and res_plain.verified_by == "tail_clear" and res_plain.retried_enter == false)
end)

print(string.format("All %d tests passed.", passed))
return { passed = passed }
