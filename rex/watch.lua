-- Event-driven Rex session watcher (Edge + 5s On-Demand Drain + Level Reconcile).
-- Run with: rex do ~/.config/rex/watch.lua -s "$REX_BLOCK" target="$REX_BLOCK" --for 8h

local function load_core()
  local ok, mod = pcall(require, "lib.core")
  if ok and type(mod) == "table" then
    return mod
  end
  local info = debug.getinfo(1, "S")
  local src = info and info.source or ""
  local dir = src:match("^@(.+)/[^/]+$") or "."
  return dofile(dir .. "/lib/core.lua")
end

local core = load_core()

local target_arg = rex.args.target or rex.block_id
if not target_arg or target_arg == "" then
  error("target block is required (pass target=<block_id>)", 0)
end

local function resolve_block_id(query, seen)
  if type(query) ~= "string" or query == "" then
    return nil
  end
  if seen[query] then
    return query
  end
  for bid, blk in pairs(seen) do
    local win_label = blk._window_label
    if bid:sub(-#query) == query or blk.label == query or win_label == query then
      return bid
    end
  end
  return nil
end

local initial_view = rex.session.view{}
local initial_seen = {}
for _, win in ipairs((initial_view and initial_view.windows) or {}) do
  for _, layer in ipairs(win.layers or {}) do
    for _, blk in ipairs(layer.blocks or {}) do
      if blk.block_id then
        blk._window_label = win.label
        initial_seen[blk.block_id] = blk
      end
    end
  end
end

local only_set = nil
if type(rex.args.only) == "string" and rex.args.only ~= "" then
  only_set = {}
  for item in rex.args.only:gmatch("[^,]+") do
    local trimmed = item:match("^%s*(.-)%s*$")
    if trimmed ~= "" then
      local resolved = resolve_block_id(trimmed, initial_seen)
      if resolved then
        only_set[resolved] = true
      elseif trimmed:find("^block:") then
        only_set[trimmed] = true
      else
        rex.log("watch: could not resolve only target '" .. trimmed .. "'")
      end
    end
  end
end

local target_id = resolve_block_id(target_arg, initial_seen) or target_arg
if not tostring(target_id):find("^block:") then
  error("target block not found: " .. tostring(target_arg), 0)
end

local mode = rex.args.mode or "safe"
local max_turns = tonumber(rex.args.max_turns) or 20
local debounce_sec = tonumber(rex.args.debounce) or 15
local drain_timeout_sec = tonumber(rex.args.drain_timeout) or 300
local reconcile_sec = tonumber(rex.args.reconcile_sec) or 120

local watcher = core.new_watcher({
  target = target_id,
  mode = mode,
  max_turns = max_turns,
  debounce_sec = debounce_sec,
  drain_timeout_sec = drain_timeout_sec,
  only = only_set,
})

local block_labels = {}
local drain_timers = {}

local function call_terminal(block_id, method, extra)
  local params = { block_id = block_id }
  if type(extra) == "table" then
    for k, v in pairs(extra) do
      params[k] = v
    end
  end
  return rex.block.call("com.superlogical.terminal", method, params)
end

local function refresh_labels()
  local view = rex.session.view{}
  if type(view) ~= "table" or type(view.windows) ~= "table" then
    return nil
  end
  local fresh = {}
  local seen = {}
  for _, win in ipairs(view.windows) do
    local wlabel = win.label or win.window_id or "window"
    for _, layer in ipairs(win.layers or {}) do
      for _, blk in ipairs(layer.blocks or {}) do
        if blk.block_id then
          fresh[blk.block_id] = wlabel
          seen[blk.block_id] = blk
        end
      end
    end
  end
  block_labels = fresh
  return seen
end

local function label_for(block_id)
  if block_labels[block_id] then
    return block_labels[block_id]
  end
  refresh_labels()
  return block_labels[block_id] or block_id
end

local function find_root_and_drain(records)
  local root_rec, has_drain = nil, false
  if type(records) ~= "table" then
    return nil, false
  end
  for _, rec in ipairs(records) do
    if rec.id == "drain" and rec.state == "working" then
      has_drain = true
    elseif rec.id == nil or rec.id == "" then
      root_rec = rec
    end
  end
  return root_rec, has_drain
end

local function query_conversation(conv_id)
  local addr = os.getenv("ANTIGRAVITY_LS_ADDRESS")
  local token = os.getenv("ANTIGRAVITY_CSRF_TOKEN")
  if not addr or addr == "" or not token or token == "" then
    return nil, nil
  end

  local function post(method, body_tbl)
    local res, err = rex.exec({
      "curl",
      "-sS",
      "--max-time",
      "4",
      "-X",
      "POST",
      "http://" .. addr .. "/product.v1.ConversationService/" .. method,
      "-H",
      "Content-Type: application/json",
      "-H",
      "Connect-Protocol-Version: 1",
      "-H",
      "x-antigravity-csrf-token: " .. token,
      "-d",
      rex.json.encode(body_tbl),
    })
    if not res or not res.ok or type(res.stdout) ~= "string" or res.stdout == "" then
      return nil, err or (res and res.stderr)
    end
    local ok, decoded = pcall(rex.json.decode, res.stdout)
    if not ok or type(decoded) ~= "table" then
      return nil, "json decode error"
    end
    return decoded, nil
  end

  local conv_res = post("GetConversation", { conversationId = conv_id })
  local conv_state = conv_res and conv_res.conversation and conv_res.conversation.state or nil
  if not conv_state then
    return nil, nil
  end

  local list_res = post("ListConversations", {
    parentConversationId = conv_id,
    pageSize = 50,
    includeArchived = false,
  })
  local child_states = {}
  if list_res and type(list_res.conversations) == "table" then
    for _, child in ipairs(list_res.conversations) do
      if type(child) == "table" and type(child.state) == "table" then
        table.insert(child_states, child.state)
      end
    end
  end
  return conv_state, child_states
end

local function cancel_drain_timer(block_id)
  local t = drain_timers[block_id]
  if t then
    t:cancel()
    drain_timers[block_id] = nil
  end
end

local schedule_drain

local function deliver_single(text)
  local ok, err = call_terminal(target_id, "write", { data = text })
  if not ok then
    rex.log("watch: failed to write to target " .. target_id .. ": " .. tostring(err))
    return
  end
  rex.after(0.35, function()
    call_terminal(target_id, "write", { data = "\r" })
  end)
end

local function run_actions(actions)
  if type(actions) ~= "table" then
    return
  end
  local deliver_idx = 0
  local should_stop = false
  for _, act in ipairs(actions) do
    if act.type == "deliver" then
      local offset = deliver_idx * 0.7
      deliver_idx = deliver_idx + 1
      if offset == 0 then
        deliver_single(act.text)
      else
        local msg = act.text
        rex.after(offset, function()
          deliver_single(msg)
        end)
      end
    elseif act.type == "start_drain" then
      schedule_drain(act.block_id)
    elseif act.type == "cancel_drain" then
      cancel_drain_timer(act.block_id)
    elseif act.type == "stop" then
      should_stop = true
    end
  end
  if should_stop then
    local delay = deliver_idx > 0 and (deliver_idx * 0.7 + 0.5) or 0.1
    rex.after(delay, function()
      rex.stop(0)
    end)
  end
end

local function resolve_conv_id(block_id)
  local res = call_terminal(block_id, "program_resume_records", {})
  if type(res) ~= "table" then
    return nil
  end
  return core.extract_conversation_id(res.records)
end

schedule_drain = function(block_id)
  cancel_drain_timer(block_id)
  drain_timers[block_id] = rex.after(5, function()
    drain_timers[block_id] = nil
    local cid = resolve_conv_id(block_id)
    local conv_state, child_states = nil, nil
    if cid then
      conv_state, child_states = query_conversation(cid)
    end
    local actions = watcher:evaluate_drain(block_id, label_for(block_id), conv_state, child_states)
    run_actions(actions)
    if watcher.drains[block_id] and not drain_timers[block_id] then
      schedule_drain(block_id)
    end
  end)
end

local function reconcile_all()
  local seen = refresh_labels()
  if not seen then
    return
  end
  local snapshot = {}
  for bid, blk in pairs(seen) do
    if bid ~= target_id and blk.creator_name == "com.superlogical.terminal" and (not only_set or only_set[bid]) then
      local ps = call_terminal(bid, "program_status", {})
      local root_rec, has_drain = find_root_and_drain(ps and ps.records)
      local app = root_rec and (root_rec.effective_app or root_rec.app)
      local conv_state, child_states = nil, nil
      if has_drain or (root_rec and root_rec.state == "working" and core.is_agy_app(app)) then
        local cid = resolve_conv_id(bid)
        if cid then
          conv_state, child_states = query_conversation(cid)
        end
      end
      table.insert(snapshot, {
        block_id = bid,
        label = label_for(bid),
        root_record = root_rec,
        has_drain = has_drain,
        conv_state = conv_state,
        child_states = child_states,
      })
    end
  end
  run_actions(watcher:on_reconcile_snapshot(snapshot))
  for bid, _ in pairs(watcher.drains) do
    if not drain_timers[bid] then
      schedule_drain(bid)
    end
  end
end

-- Bootstrap existing session blocks so prior done states are baselined rather than replayed.
do
  local seen = refresh_labels()
  if seen then
    for bid, blk in pairs(seen) do
      if blk.creator_name == "com.superlogical.terminal" then
        local ps = call_terminal(bid, "program_status", {})
        local root_rec, has_drain = find_root_and_drain(ps and ps.records)
        watcher:baseline_block(bid, root_rec)
        if bid ~= target_id and has_drain and (not only_set or only_set[bid]) then
          watcher:on_status_changed(bid, label_for(bid), "drain", {
            state = "working",
            app = root_rec and (root_rec.effective_app or root_rec.app) or "agy",
          })
          schedule_drain(bid)
        end
      end
    end
  end
  rex.log(string.format("watch: target=%s mode=%s max_turns=%d reconcile=%ds", target_id, mode, max_turns, reconcile_sec))
end

rex.on("terminal.program_status_changed", function(ctx, ev)
  local bid = ctx and ctx.block_id
  if not bid then
    return
  end
  local actions = watcher:on_status_changed(bid, label_for(bid), ev and ev.id, ev and ev.record)
  run_actions(actions)
end)

rex.on("terminal.program_status_removed", function(ctx, ev)
  local bid = ctx and ctx.block_id
  if not bid or type(ev and ev.ids) ~= "table" then
    return
  end
  for _, rid in ipairs(ev.ids) do
    if rid == "drain" then
      run_actions(watcher:on_status_changed(bid, label_for(bid), "drain", { state = "clear" }))
    end
  end
end)

rex.on("block_closed", function(ctx, ev)
  local bid = (ev and ev.block_id) or (ctx and ctx.block_id)
  if not bid then
    return
  end
  if bid == target_id then
    rex.log("watch: target block closed; stopping")
    rex.stop(0)
    return
  end
  block_labels[bid] = nil
  run_actions(watcher:on_block_closed(bid))
end)

rex.on("window_label_changed", function()
  refresh_labels()
end)

rex.every(reconcile_sec, reconcile_all)
