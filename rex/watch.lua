-- Event-driven Rex session watcher (OSC 7501 Edge + 120s Reconcile + 15m Stall Probe).
-- Usage: rex do ~/.config/rex/watch.lua -s "$REX_BLOCK" target="$REX_BLOCK" --for 8h

local function load_core()
  local ok, mod = pcall(require, "lib.core")
  if ok and type(mod) == "table" then
    return mod
  end
  local info = debug.getinfo(1, "S")
  local dir = ((info and info.source or ""):gsub("^@", "")):match("^(.+)/[^/]+$") or "."
  return dofile(dir .. "/lib/core.lua")
end

local core = load_core()
local target_arg = rex.args.target ~= nil and tostring(rex.args.target) or rex.block_id
if not target_arg or target_arg == "" then
  error("target block is required (pass target=<block_id>)", 0)
end

local initial_seen = core.parse_session_view_blocks(rex.session.view{})
local only_set, unresolved_only = core.parse_only_arg(rex.args.only, initial_seen)
for _, item in ipairs(unresolved_only) do
  rex.log("watch: could not resolve only target '" .. item .. "'")
end
local exclude_spec = core.parse_exclude_arg(rex.args.exclude, initial_seen)

local target_id = core.resolve_block_id(target_arg, initial_seen) or target_arg
if not tostring(target_id):find("^block:") then
  error("target block not found: " .. tostring(target_arg), 0)
end

local mode = rex.args.mode ~= nil and tostring(rex.args.mode) or "safe"
local max_turns = tonumber(rex.args.max_turns) or 20
local debounce_sec = tonumber(rex.args.debounce) or 15
local reconcile_sec = tonumber(rex.args.reconcile_sec) or 120
local stall_sec = tonumber(rex.args.stall_sec) or 900

local watcher = core.new_watcher({
  target = target_id,
  mode = mode,
  max_turns = max_turns,
  debounce_sec = debounce_sec,
  stall_threshold_sec = stall_sec,
  only = only_set,
  exclude = exclude_spec,
})
local block_labels = {}

local function call_terminal(block_id, method, extra)
  local params = { block_id = block_id }
  if type(extra) == "table" then
    for k, v in pairs(extra) do
      params[k] = v
    end
  end
  return rex.block.call("com.superlogical.terminal", method, params)
end

local delivery_q = core.new_delivery_queue(
  function(data)
    return call_terminal(target_id, "write", { data = data })
  end,
  rex.after,
  function()
    rex.stop(0)
  end,
  rex.log
)

local function refresh_labels()
  local view = rex.session.view{}
  if type(view) ~= "table" or type(view.windows) ~= "table" then
    return nil
  end
  local seen, fresh = core.parse_session_view_blocks(view), {}
  for bid, blk in pairs(seen) do
    fresh[bid] = blk.window_label or blk.label or bid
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

local function capture_tail_fp(block_id)
  return core.fingerprint_lines(
    core.read_terminal_tail(function(m, e)
      return call_terminal(block_id, m, e)
    end, 20)
  )
end

local function run_actions(actions)
  if type(actions) ~= "table" then
    return
  end
  for _, act in ipairs(actions) do
    if act.type == "deliver" then
      delivery_q:enqueue(act.text)
    elseif act.type == "stop" then
      delivery_q:request_stop()
    end
  end
end

local function reconcile_all()
  local seen = refresh_labels()
  if not seen then
    return
  end
  if not seen[target_id] then
    rex.log("watch: target block missing; stopping")
    rex.stop(0)
    return
  end
  local tps = call_terminal(target_id, "program_status", {})
  local troot = core.find_root_and_drain(tps and tps.records)
  run_actions(watcher:set_target_busy(troot ~= nil and troot.state == "working"))

  local snapshot = {}
  for bid, blk in pairs(seen) do
    local lbl = label_for(bid)
    if bid ~= target_id and blk.creator_name == "com.superlogical.terminal" and (not only_set or only_set[bid])
      and not core.is_block_excluded(exclude_spec, bid, lbl, nil) then
      local ps = call_terminal(bid, "program_status", {})
      local root_rec, drain_rec = core.find_root_and_drain(ps and ps.records)
      local app = root_rec and (root_rec.effective_app or root_rec.app)
      if not core.is_block_excluded(exclude_spec, bid, lbl, app) then
        local capture_fp = nil
        if (root_rec and root_rec.state == "working" and (only_set or core.is_agent_app(app))) or drain_rec then
          capture_fp = capture_tail_fp(bid)
        end
        snapshot[#snapshot + 1] = {
          block_id = bid,
          label = lbl,
          root_record = root_rec,
          has_drain = (drain_rec ~= nil),
          capture_fp = capture_fp,
        }
      end
    end
  end
  run_actions(watcher:on_reconcile_snapshot(snapshot))
end

-- Bootstrap existing session blocks so prior done states are baselined rather than replayed.
do
  local seen = refresh_labels()
  if seen then
    for bid, blk in pairs(seen) do
      if blk.creator_name == "com.superlogical.terminal" then
        local ps = call_terminal(bid, "program_status", {})
        local root_rec, drain_rec = core.find_root_and_drain(ps and ps.records)
        local app = root_rec and (root_rec.effective_app or root_rec.app)
        local excluded = core.is_block_excluded(exclude_spec, bid, label_for(bid), app)
        local watched = (bid ~= target_id)
          and (not excluded)
          and (not only_set or only_set[bid])
          and (only_set ~= nil or core.is_agent_app(app) or drain_rec ~= nil)
        local fp = (watched and ((root_rec and root_rec.state == "working") or drain_rec)) and capture_tail_fp(bid) or nil
        if not excluded then
          watcher:baseline_block(bid, root_rec, fp)
        end
      end
    end
  end
  rex.log(
    string.format(
      "watch: target=%s mode=%s max_turns=%d reconcile=%ds stall=%ds",
      target_id,
      mode,
      max_turns,
      reconcile_sec,
      stall_sec
    )
  )
end

rex.on("terminal.program_status_changed", function(ctx, ev)
  local bid = ctx and ctx.block_id
  if bid then
    run_actions(watcher:on_status_changed(bid, label_for(bid), ev and ev.id, ev and ev.record))
  end
end)

rex.on("terminal.program_status_removed", function(ctx, ev)
  local bid = ctx and ctx.block_id
  if bid and type(ev and ev.ids) == "table" then
    run_actions(watcher:on_status_removed(bid, ev.ids))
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
