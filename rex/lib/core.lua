-- Pure Lua 5.1 state machine and protocol helpers for rex-agent-kit.
-- Has zero dependency on the Rex runtime so it runs under both `rex do` and `lua5.1`.

local M = {}

M.AGENT_APPS = {
  antigravity = true,
  agy = true,
  ["claude-code"] = true,
  claude = true,
  codex = true,
  opencode = true,
}

M.AGY_APPS = {
  antigravity = true,
  agy = true,
}

M.SWARM_REMINDER =
  " [SWARM-DISCIPLINE: ensure git status is clean (commit wip checkpoint first) before spawning workspace=share workers; before sending your final report, call swarm(action='kill') on finished/monitor workers so no orphan tasks block idle signaling.]"

function M.is_agent_app(app)
  return type(app) == "string" and M.AGENT_APPS[app] == true
end

function M.is_agy_app(app)
  return type(app) == "string" and M.AGY_APPS[app] == true
end

function M.is_terminal_state(state)
  return state == "done" or state == "blocked" or state == "error"
end

--- Collapse control chars and whitespace to a single line and truncate with "...".
function M.sanitize_single_line(text, max_len)
  if type(text) ~= "string" or text == "" then
    return ""
  end
  local cleaned = text:gsub("[%c]", " "):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if max_len and max_len > 3 and #cleaned > max_len then
    return cleaned:sub(1, max_len - 3) .. "..."
  end
  return cleaned
end

local function is_uuid(s)
  if type(s) ~= "string" or #s ~= 36 then
    return false
  end
  if s:sub(9, 9) ~= "-" or s:sub(14, 14) ~= "-" or s:sub(19, 19) ~= "-" or s:sub(24, 24) ~= "-" then
    return false
  end
  return s:match("^[0-9a-fA-F%-]+$") ~= nil
end

local function basename(path)
  if type(path) ~= "string" then
    return ""
  end
  return path:match("([^/]+)$") or path
end

local function scan_argv_for_conv_id(argv)
  if type(argv) ~= "table" or #argv == 0 then
    return nil
  end
  if basename(argv[1]) ~= "agy" then
    return nil
  end
  for i = 2, #argv do
    local arg = argv[i]
    if (arg == "--resume" or arg == "-r") and is_uuid(argv[i + 1]) then
      return argv[i + 1]
    end
    if type(arg) == "string" then
      local val = arg:match("^%-%-resume=(.+)$") or arg:match("^%-r=(.+)$")
      if val and is_uuid(val) then
        return val
      end
    end
  end
  return nil
end

--- Extract an agy conversation UUID from `program_resume_records.records`.
function M.extract_conversation_id(records)
  if type(records) ~= "table" then
    return nil
  end
  for _, rec in ipairs(records) do
    if type(rec) == "table" then
      local cid = scan_argv_for_conv_id(rec.reported_command) or scan_argv_for_conv_id(rec.command)
      if cid then
        return cid
      end
    end
  end
  return nil
end

--- Format a structured [WATCH-EVENT] line for coordinator injection.
function M.format_watch_event(ev)
  local msg = M.sanitize_single_line(ev.msg or "", 120)
  if msg == "" then
    msg = ev.state or ""
  end
  local label = M.sanitize_single_line(ev.label or ev.block_id or "unknown", 48)
  return string.format(
    "[WATCH-EVENT] block=%s label=%s state=%s rem=%d/%d mode=%s msg=%s",
    tostring(ev.block_id),
    label,
    tostring(ev.state),
    tonumber(ev.rem) or 0,
    tonumber(ev.max) or 0,
    tostring(ev.mode or "safe"),
    msg
  )
end

--- Validate dispatch gate and normalize prompt to a single line.
function M.build_dispatch_prompt(opts)
  opts = opts or {}
  local prompt = M.sanitize_single_line(opts.prompt or "")
  if prompt == "" then
    return nil, "prompt is required"
  end
  local mode = opts.mode or ""
  if mode ~= "single" and mode ~= "swarm" then
    return nil, "mode must be 'single' or 'swarm'"
  end
  if mode == "single" then
    local reason = M.sanitize_single_line(opts.reason or "")
    if reason == "" then
      return nil, "reason is required when mode='single'"
    end
  elseif mode == "swarm" then
    prompt = prompt .. M.SWARM_REMINDER
  end
  return prompt, nil
end

local function all_children_idle(child_states)
  if type(child_states) ~= "table" then
    return true
  end
  for _, child in ipairs(child_states) do
    if type(child) == "table" and child.runState ~= "RUN_STATE_IDLE" then
      return false
    end
  end
  return true
end

--- Create a pure watcher state machine.
-- opts: { target, mode?, max_turns?, debounce_sec?, drain_timeout_sec?, only?, now? }
function M.new_watcher(opts)
  assert(opts and type(opts.target) == "string" and opts.target ~= "", "target is required")

  local w = {
    target = opts.target,
    mode = opts.mode or "safe",
    max_turns = opts.max_turns or 20,
    debounce_sec = opts.debounce_sec or 15,
    drain_timeout_sec = opts.drain_timeout_sec or 300,
    only = opts.only,
    now = opts.now or os.time,
    notified_at = {},
    last_sent_at = {},
    turns_used = 0,
    exhausted = false,
    target_busy = false,
    queue = {},
    drains = {},
  }

  local function push_delivery(actions, text)
    if w.target_busy then
      table.insert(w.queue, text)
    else
      table.insert(actions, { type = "deliver", text = text })
    end
  end

  local function emit_terminal(actions, block_id, label, state, msg, watermark, check_debounce)
    if watermark and watermark ~= "" and w.notified_at[block_id] == watermark then
      return false
    end
    if check_debounce and w.last_sent_at[block_id] then
      if (w.now() - w.last_sent_at[block_id]) < w.debounce_sec then
        return false
      end
    end

    if w.turns_used >= w.max_turns then
      if not w.exhausted then
        w.exhausted = true
        local line = M.format_watch_event({
          block_id = block_id,
          label = label,
          state = "budget_exhausted",
          rem = 0,
          max = w.max_turns,
          mode = w.mode,
          msg = "turn budget exhausted",
        })
        push_delivery(actions, line)
        table.insert(actions, { type = "stop", reason = "budget_exhausted" })
      end
      return false
    end

    w.turns_used = w.turns_used + 1
    local rem = w.max_turns - w.turns_used
    w.notified_at[block_id] = (watermark and watermark ~= "") and watermark or tostring(w.now())
    w.last_sent_at[block_id] = w.now()

    local line = M.format_watch_event({
      block_id = block_id,
      label = label,
      state = state,
      rem = rem,
      max = w.max_turns,
      mode = w.mode,
      msg = msg,
    })
    push_delivery(actions, line)
    return true
  end

  local function cancel_drain(actions, block_id)
    if w.drains[block_id] then
      w.drains[block_id] = nil
      table.insert(actions, { type = "cancel_drain", block_id = block_id })
    end
  end

  function w:set_target_busy(is_busy)
    w.target_busy = (is_busy == true)
    local actions = {}
    if not w.target_busy and #w.queue > 0 then
      for _, text in ipairs(w.queue) do
        table.insert(actions, { type = "deliver", text = text })
      end
      w.queue = {}
    end
    return actions
  end

  function w:baseline_block(block_id, record)
    if block_id == w.target then
      w.target_busy = (type(record) == "table" and record.state == "working")
      return
    end
    if type(record) == "table" and M.is_terminal_state(record.state) then
      if type(record.updated_at) == "string" and record.updated_at ~= "" then
        w.notified_at[block_id] = record.updated_at
      end
    end
  end

  function w:on_status_changed(block_id, label, id, record)
    if type(record) ~= "table" then
      return {}
    end
    if block_id == w.target then
      if id == nil or id == "" then
        return w:set_target_busy(record.state == "working")
      end
      return {}
    end

    if w.only and not w.only[block_id] then
      return {}
    end

    local app = record.effective_app or record.app
    if not w.only and not M.is_agent_app(app) then
      return {}
    end

    local actions = {}

    if id == "drain" then
      if record.state == "working" and M.is_agy_app(app) then
        if not w.drains[block_id] then
          w.drains[block_id] = { started_at = w.now(), label = label }
          table.insert(actions, { type = "start_drain", block_id = block_id })
        end
      else
        cancel_drain(actions, block_id)
      end
      return actions
    end

    if id ~= nil and id ~= "" then
      return {}
    end

    if record.state == "working" or record.state == "idle" then
      cancel_drain(actions, block_id)
      return actions
    end

    if M.is_terminal_state(record.state) then
      cancel_drain(actions, block_id)
      emit_terminal(actions, block_id, label, record.state, record.msg, record.updated_at, true)
    end

    return actions
  end

  function w:on_block_closed(block_id)
    local actions = {}
    cancel_drain(actions, block_id)
    w.notified_at[block_id] = nil
    w.last_sent_at[block_id] = nil
    return actions
  end

  function w:evaluate_drain(block_id, label, conv_state, child_states)
    local drain = w.drains[block_id]
    if not drain then
      return {}
    end
    local actions = {}
    if (w.now() - drain.started_at) >= w.drain_timeout_sec then
      cancel_drain(actions, block_id)
      return actions
    end
    if type(conv_state) ~= "table" then
      return actions
    end
    if conv_state.runState == "RUN_STATE_RUNNING" then
      cancel_drain(actions, block_id)
      return actions
    end
    if conv_state.runState == "RUN_STATE_IDLE" and all_children_idle(child_states) then
      cancel_drain(actions, block_id)
      emit_terminal(
        actions,
        block_id,
        label or drain.label,
        "done",
        "DRAIN_IDLE",
        conv_state.updateTime,
        false
      )
    end
    return actions
  end

  function w:on_reconcile_snapshot(items)
    local actions = {}
    if type(items) ~= "table" then
      return actions
    end
    for _, item in ipairs(items) do
      local bid = item.block_id
      if bid and bid ~= w.target and (not w.only or w.only[bid]) then
        local root = item.root_record
        local app = root and (root.effective_app or root.app)
        if item.has_drain then
          if not w.drains[bid] then
            w.drains[bid] = { started_at = w.now(), label = item.label }
          end
          for _, act in ipairs(w:evaluate_drain(bid, item.label, item.conv_state, item.child_states)) do
            table.insert(actions, act)
          end
        elseif root and M.is_terminal_state(root.state) then
          for _, act in ipairs(w:on_status_changed(bid, item.label, nil, root)) do
            table.insert(actions, act)
          end
        elseif
          root
          and root.state == "working"
          and M.is_agy_app(app)
          and type(item.conv_state) == "table"
          and item.conv_state.runState == "RUN_STATE_IDLE"
          and all_children_idle(item.child_states)
        then
          emit_terminal(
            actions,
            bid,
            item.label,
            "done",
            "RECONCILE_IDLE",
            item.conv_state.updateTime,
            false
          )
        end
      end
    end
    return actions
  end

  return w
end

return M
