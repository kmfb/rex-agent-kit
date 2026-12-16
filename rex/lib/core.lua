-- Pure Lua 5.1 state machine, view/tail helpers, and dispatch gate for rex-agent-kit.
-- Zero Rex runtime dependency so it runs identically under `rex do` and `lua5.1`.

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

M.SWARM_WIP_REMINDER =
  "[SWARM-WIP: verify `git status --porcelain` is clean (commit a wip: checkpoint first if dirty) before spawning workspace=share workers.]"
M.SWARM_CLEANUP_REMINDER =
  "[SWARM-CLEANUP: before sending your final report, call swarm(action='kill') on finished or monitor workers so no orphan tasks block idle signaling.]"

function M.is_agent_app(app)
  return type(app) == "string" and M.AGENT_APPS[app] == true
end

function M.is_agy_app(app)
  return type(app) == "string" and M.AGY_APPS[app] == true
end

function M.is_terminal_state(state)
  return state == "done" or state == "blocked" or state == "error"
end

--- Count non-whitespace UTF-8 characters.
function M.utf8_non_ws_len(text)
  if type(text) ~= "string" or text == "" then
    return 0
  end
  local compact, count = text:gsub("%s+", ""), 0
  for i = 1, #compact do
    local b = compact:byte(i)
    if b < 0x80 or b >= 0xC0 then
      count = count + 1
    end
  end
  return count
end

--- Return up to `max_chars` UTF-8 characters without splitting multibyte sequences.
function M.utf8_prefix(text, max_chars)
  if type(text) ~= "string" or text == "" or not max_chars or max_chars <= 0 then
    return ""
  end
  local count = 0
  for i = 1, #text do
    local b = text:byte(i)
    if b < 0x80 or b >= 0xC0 then
      count = count + 1
      if count > max_chars then
        return text:sub(1, i - 1)
      end
    end
  end
  return text
end

--- Collapse ASCII/C1 control chars and whitespace to a single line, truncating cleanly with "...".
function M.sanitize_single_line(text, max_len)
  if type(text) ~= "string" or text == "" then
    return ""
  end
  local cleaned = text
    :gsub("[%c]", " ")
    :gsub("\194[\128-\159]", " ")
    :gsub("%s+", " ")
    :gsub("^%s+", "")
    :gsub("%s+$", "")
  if max_len and max_len > 3 and #M.utf8_prefix(cleaned, max_len) < #cleaned then
    return M.utf8_prefix(cleaned, max_len - 3) .. "..."
  end
  return cleaned
end

local function is_uuid(s)
  return type(s) == "string"
    and #s == 36
    and s:sub(9, 9) == "-"
    and s:sub(14, 14) == "-"
    and s:sub(19, 19) == "-"
    and s:sub(24, 24) == "-"
    and s:match("^[0-9a-fA-F%-]+$") ~= nil
end

local function scan_argv_for_conv_id(argv)
  if type(argv) ~= "table" or #argv == 0 then
    return nil
  end
  local prog = tostring(argv[1]):match("([^/]+)$") or ""
  if prog ~= "agy" and not prog:match("^agy%.") then
    return nil
  end
  for i = 2, #argv do
    local arg = argv[i]
    if (arg == "--resume" or arg == "-r") and is_uuid(argv[i + 1]) then
      return argv[i + 1]
    end
    local val = type(arg) == "string" and (arg:match("^%-%-resume=(.+)$") or arg:match("^%-r=(.+)$"))
    if val and is_uuid(val) then
      return val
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

--- Return `(root_record, active_drain_record)` from `program_status.records`.
function M.find_root_and_drain(records)
  local root_rec, drain_rec = nil, nil
  if type(records) ~= "table" then
    return nil, nil
  end
  for _, rec in ipairs(records) do
    if rec.id == "drain" and rec.state == "working" then
      drain_rec = rec
    elseif rec.id == nil or rec.id == "" then
      root_rec = rec
    end
  end
  return root_rec, drain_rec
end

--- Parse `rex.session.view{}` into a block_id-keyed map.
function M.parse_session_view_blocks(view)
  local seen = {}
  if type(view) ~= "table" or type(view.windows) ~= "table" then
    return seen
  end
  for _, win in ipairs(view.windows) do
    local wlabel = win.label or win.window_id or "window"
    for _, layer in ipairs(win.layers or {}) do
      for _, blk in ipairs(layer.blocks or {}) do
        if type(blk.block_id) == "string" and blk.block_id ~= "" then
          seen[blk.block_id] = {
            block_id = blk.block_id,
            label = blk.label,
            creator_name = blk.creator_name,
            flavor = blk.flavor,
            window_id = win.window_id,
            window_label = wlabel,
          }
        end
      end
    end
  end
  return seen
end

--- Resolve a block query (full ID, >=6-char suffix, window label, or block label) against `seen`.
function M.resolve_block_id(query, seen)
  if query == nil or type(seen) ~= "table" then
    return nil
  end
  query = tostring(query)
  if query == "" then
    return nil
  end
  if seen[query] then
    return query
  end
  for bid, blk in pairs(seen) do
    if (#query >= 6 and bid:sub(-#query) == query) or blk.window_label == query or blk.label == query then
      return bid
    end
  end
  return nil
end

--- Parse `only` argument into a block-ID set plus unresolved entries.
function M.parse_only_arg(raw_only, seen)
  if raw_only == nil or raw_only == false then
    return nil, {}
  end
  local s = tostring(raw_only)
  if s:match("^%s*$") then
    return nil, {}
  end
  local only_set, unresolved, count = {}, {}, 0
  for item in s:gmatch("[^,]+") do
    local trimmed = item:match("^%s*(.-)%s*$")
    if trimmed ~= "" then
      local resolved = M.resolve_block_id(trimmed, seen)
      if resolved then
        only_set[resolved] = true
        count = count + 1
      elseif trimmed:find("^block:") then
        only_set[trimmed] = true
        count = count + 1
      else
        unresolved[#unresolved + 1] = trimmed
      end
    end
  end
  if count == 0 and #unresolved == 0 then
    return nil, {}
  end
  return only_set, unresolved
end

--- Parse `exclude` CLI/rex argument into `{ ids = { [bid] = true }, labels = { [token] = true } }`.
function M.parse_exclude_arg(raw_exclude, seen)
  if raw_exclude == nil or raw_exclude == false then
    return nil
  end
  local s = tostring(raw_exclude)
  if s:match("^%s*$") then
    return nil
  end
  local ids, labels, count = {}, {}, 0
  for item in s:gmatch("[^,]+") do
    local trimmed = item:match("^%s*(.-)%s*$")
    if trimmed ~= "" then
      count = count + 1
      local resolved = M.resolve_block_id(trimmed, seen)
      if resolved then
        ids[resolved] = true
      end
      if trimmed:find("^block:") then
        ids[trimmed] = true
      else
        labels[trimmed] = true
      end
    end
  end
  if count == 0 then
    return nil
  end
  return { ids = ids, labels = labels }
end

--- Return true when a block matches any configured exclude ID, window/block label, or app name.
function M.is_block_excluded(exclude, block_id, label, app)
  if type(exclude) ~= "table" then
    return false
  end
  if block_id and exclude.ids and exclude.ids[block_id] then
    return true
  end
  if exclude.labels then
    if label and exclude.labels[label] then
      return true
    end
    if app and exclude.labels[app] then
      return true
    end
  end
  return false
end

--- Split terminal text into trimmed trailing non-empty lines.
function M.split_tail_lines(text, max_lines)
  if type(text) ~= "string" or text == "" then
    return {}
  end
  local lines = {}
  for line in (text:gsub("\r\n", "\n"):gsub("\r", "\n") .. "\n"):gmatch("([^\n]*)\n") do
    lines[#lines + 1] = line:gsub("%s+$", "")
  end
  while #lines > 0 and lines[#lines] == "" do
    lines[#lines] = nil
  end
  if #lines == 0 then
    return {}
  end
  local slice, start_idx = {}, math.max(1, #lines - (max_lines or #lines) + 1)
  for i = start_idx, #lines do
    slice[#slice + 1] = lines[i]
  end
  return slice
end

--- Compute a pure Lua 5.1 dual-hash fingerprint over an array of lines.
function M.fingerprint_lines(lines)
  if type(lines) ~= "table" or #lines == 0 then
    return nil
  end
  local tail, h1, h2 = table.concat(lines, "\n"), 2166136261, 5381
  for i = 1, #tail do
    local b = tail:byte(i)
    h1 = (h1 * 131 + b) % 4294967296
    h2 = (h2 * 33 + b + i) % 4294967296
  end
  return string.format("%08x%08x:%d", h1, h2, #tail)
end

--- Read terminal tail via `format(max_bytes=8192)` + `blob_read` loop until `eof=true`.
function M.read_terminal_tail(call_fn, max_lines)
  local res = call_fn("format", { format = "text", trim = true, max_bytes = 8192 })
  if type(res) ~= "table" then
    return {}
  end
  local text = res.content
  if res.id and type(res.total) == "number" and res.total > #(text or "") then
    local offset, chunks = math.max(0, res.total - 8192), {}
    for _ = 1, 8 do
      local blob = call_fn("blob_read", { id = res.id, offset = offset, max_bytes = 49152 })
      if type(blob) ~= "table" or type(blob.data) ~= "string" then
        break
      end
      if blob.data ~= "" then
        chunks[#chunks + 1] = blob.data
        offset = offset + #blob.data
      end
      if blob.eof == true or blob.data == "" or (type(blob.total) == "number" and offset >= blob.total) then
        break
      end
    end
    if #chunks > 0 then
      text = table.concat(chunks)
    end
  end
  return M.split_tail_lines(text, max_lines)
end

function M.tail_fingerprint(text, max_lines)
  return M.fingerprint_lines(M.split_tail_lines(text, max_lines or 20))
end

local function strip_prompt_prefix(s)
  local t = tostring(s or ""):gsub("^%s+", "")
  if t:sub(1, 1) == ">" then
    return t:sub(2):gsub("^%s+", ""):gsub("%s+$", "")
  end
  if t:sub(1, 3) == "❯" or t:sub(1, 3) == "›" then
    return t:sub(4):gsub("^%s+", ""):gsub("%s+$", "")
  end
  return nil
end

--- Detect whether a dispatched payload appears stuck inside the TUI input bar (UTF-8 safe).
function M.is_stuck_in_input_bar(tail_lines, payload)
  if type(tail_lines) ~= "table" or type(payload) ~= "string" then
    return false
  end
  local snippet = M.utf8_prefix(payload:gsub("^%s+", ""):gsub("%s+$", ""), 24):gsub("%s+$", "")
  local compact = M.utf8_prefix(snippet:gsub("%s+", ""), 16)
  local function matches(s)
    return s ~= nil
      and s ~= ""
      and (
        s:find("[Pasted text", 1, true) ~= nil
        or (snippet ~= "" and s:find(snippet, 1, true) ~= nil)
        or (compact ~= "" and s:gsub("%s+", ""):find(compact, 1, true) ~= nil)
      )
  end

  local divs = {}
  for i = 1, #tail_lines do
    local t = tostring(tail_lines[i] or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if #t >= 10 and t:gsub("─", ""):gsub("━", ""):gsub("═", ""):gsub("%-", "") == "" then
      divs[#divs + 1] = i
    end
  end
  if #divs >= 2 then
    local box = {}
    for i = divs[#divs - 1] + 1, divs[#divs] - 1 do
      local ln = tostring(tail_lines[i] or ""):gsub("^%s+", ""):gsub("%s+$", "")
      if ln ~= "" then
        box[#box + 1] = ln
      end
    end
    local joined = table.concat(box, " ")
    return #box > 0 and matches(strip_prompt_prefix(joined) or joined:gsub("^%s+", ""):gsub("%s+$", ""))
  end

  for i = math.max(1, #tail_lines - 2), #tail_lines do
    if matches(strip_prompt_prefix(tail_lines[i])) then
      return true
    end
  end
  return false
end

--- Verify dispatch delivery via OSC 7501 transition + 1 self-healing Enter retry + tail check.
-- Keeps zero Rex runtime deps via injectable callbacks so lua5.1 unit tests exercise every branch.
function M.verify_dispatch_delivery(opts)
  opts = opts or {}
  local payload = opts.payload or ""
  local block_id = tostring(opts.block_id or "")
  local pre_root = opts.pre_root
  local had_osc7501 = (type(pre_root) == "table")
  local pre_updated_at = had_osc7501 and pre_root.updated_at or nil
  local verify_sec = tonumber(opts.verify_sec)
  if verify_sec == nil then
    verify_sec = 3.0
  end
  local retry_sec = tonumber(opts.retry_sec)
  if retry_sec == nil then
    retry_sec = 2.0
  end
  local poll_interval = tonumber(opts.poll_interval) or 0.4
  if poll_interval <= 0 then
    poll_interval = 0.4
  end
  local strict = (opts.strict ~= false)

  local read_status_fn = opts.read_status_fn or function()
    return nil, nil
  end
  local capture_tail_fn = opts.capture_tail_fn or function()
    return {}
  end
  local send_enter_fn = opts.send_enter_fn or function()
    return true, nil
  end
  local sleep_fn = opts.sleep_fn or function() end

  local last_state = had_osc7501 and pre_root.state or nil

  local function check_osc_transition()
    local root, drain = read_status_fn()
    if type(root) == "table" and root.state ~= nil then
      last_state = root.state
    end
    if (type(root) == "table" and root.state == "working") or drain ~= nil then
      return "osc7501_working", root
    end
    if
      had_osc7501
      and type(root) == "table"
      and M.is_terminal_state(root.state)
      and type(root.updated_at) == "string"
      and root.updated_at ~= ""
      and root.updated_at ~= pre_updated_at
    then
      return "osc7501_completed", root
    end
    return nil, root
  end

  local function poll_for_transition(budget_sec)
    local elapsed = 0
    local kind, root = check_osc_transition()
    if kind then
      return kind, root
    end
    while elapsed < budget_sec do
      local step = math.min(poll_interval, budget_sec - elapsed)
      if step <= 0 then
        break
      end
      sleep_fn(step)
      elapsed = elapsed + step
      kind, root = check_osc_transition()
      if kind then
        return kind, root
      end
    end
    return nil, root
  end

  if had_osc7501 and verify_sec > 0 then
    local kind = poll_for_transition(verify_sec)
    if kind then
      return {
        ok = true,
        verified_by = kind,
        retried_enter = false,
        stuck_warning = false,
        post_state = last_state,
        tail = capture_tail_fn(),
      }
    end
  elseif not had_osc7501 and verify_sec > 0 then
    sleep_fn(verify_sec)
  end

  local tail = capture_tail_fn()
  local stuck = M.is_stuck_in_input_bar(tail, payload)
  local retried = false

  if stuck or had_osc7501 then
    retried = true
    local eok, eerr = send_enter_fn()
    if not eok then
      return {
        ok = false,
        err = "enter retry failed: " .. tostring(eerr),
        verified_by = "retry_write_failed",
        retried_enter = true,
        stuck_warning = true,
        post_state = last_state,
        tail = tail,
      }
    end

    if had_osc7501 and retry_sec > 0 then
      local kind = poll_for_transition(retry_sec)
      if kind then
        return {
          ok = true,
          verified_by = kind .. "_after_retry",
          retried_enter = true,
          stuck_warning = false,
          post_state = last_state,
          tail = capture_tail_fn(),
        }
      end
    elseif retry_sec > 0 then
      sleep_fn(retry_sec)
    end

    tail = capture_tail_fn()
    stuck = M.is_stuck_in_input_bar(tail, payload)
  end

  if stuck then
    return {
      ok = false,
      err = "dispatch post-condition failed: payload still stuck in input bar after enter retry (block="
        .. block_id
        .. ")",
      verified_by = "stuck_in_input_bar",
      retried_enter = retried,
      stuck_warning = true,
      post_state = last_state,
      tail = tail,
    }
  end

  if had_osc7501 then
    local msg = "dispatch post-condition failed: OSC 7501 pane did not transition to working (state="
      .. tostring(last_state)
      .. ", block="
      .. block_id
      .. ")"
    return {
      ok = not strict,
      err = msg,
      verified_by = strict and "no_osc7501_transition" or "unverified_lenient",
      retried_enter = retried,
      stuck_warning = true,
      post_state = last_state,
      tail = tail,
    }
  end

  return {
    ok = true,
    verified_by = "tail_clear",
    retried_enter = retried,
    stuck_warning = false,
    post_state = last_state,
    tail = tail,
  }
end

local function format_watch_line(tag, field, val, ev)
  local label = M.sanitize_single_line(ev.label or ev.block_id or "unknown", 48)
  local msg = M.sanitize_single_line(ev.msg or "", 120)
  if msg == "" then
    msg = tostring(val)
  end
  return string.format(
    "[%s] block=%s label=%s %s=%s rem=%d/%d mode=%s msg=%s",
    tag,
    tostring(ev.block_id),
    label,
    field,
    tostring(val),
    tonumber(ev.rem) or 0,
    tonumber(ev.max) or 0,
    tostring(ev.mode or "safe"),
    msg
  )
end

function M.format_watch_event(ev)
  return format_watch_line("WATCH-EVENT", "state", ev.state, ev)
end

function M.format_watch_stall(ev)
  return format_watch_line("WATCH-STALL", "idle_min", tonumber(ev.idle_min) or 15, {
    block_id = ev.block_id,
    label = ev.label,
    rem = ev.rem,
    max = ev.max,
    mode = ev.mode,
    msg = ev.msg or "working screen unchanged",
  })
end

--- Validate generic dispatch gates and normalize single-line payload.
function M.build_dispatch_prompt(opts)
  opts = opts or {}
  local raw = opts.prompt
  if type(raw) ~= "string" then
    return nil, "prompt is required"
  end
  if raw:find("[\r\n]") then
    return nil, "prompt must be a single line with no newline or carriage return"
  end
  local payload = raw:gsub("^%s+", ""):gsub("%s+$", "")
  if payload == "" then
    return nil, "prompt must not be empty"
  end

  local mode = opts.mode or ""
  if mode ~= "single" and mode ~= "swarm" then
    return nil, "mode must be 'single' or 'swarm'"
  end

  local reason = type(opts.reason) == "string" and M.sanitize_single_line(opts.reason) or ""
  if mode == "single" and reason == "" then
    return nil, "reason is required when mode='single'"
  end

  local prefix_added, reminder_added, cleanup_added = false, false, false
  if mode == "swarm" then
    if not payload:match("^/swarm$") and not payload:match("^/swarm%s") then
      payload = "/swarm " .. payload
      prefix_added = true
    end
    local lower = payload:lower()
    if not lower:find("wip:", 1, true) and not lower:find("git status --porcelain", 1, true) then
      payload = payload .. " " .. M.SWARM_WIP_REMINDER
      reminder_added = true
    end
    local lower_after = payload:lower()
    if
      not lower_after:find("swarm(action=kill)", 1, true)
      and not lower_after:find("swarm(action='kill')", 1, true)
      and not lower_after:find('swarm(action="kill")', 1, true)
    then
      payload = payload .. " " .. M.SWARM_CLEANUP_REMINDER
      cleanup_added = true
    end
  end

  return {
    payload = payload,
    mode = mode,
    reason = reason ~= "" and reason or nil,
    prefix_added = prefix_added,
    reminder_added = reminder_added,
    cleanup_reminder_added = cleanup_added,
  }, nil
end

--- Strictly serialized FIFO delivery queue so back-to-back writes never interleave before `\r`.
function M.new_delivery_queue(write_fn, after_fn, stop_fn, log_fn)
  local q = { items = {}, busy = false, pending_stop = false }
  local function pump()
    if #q.items == 0 then
      q.busy = false
      if q.pending_stop then
        q.pending_stop = false
        after_fn(0.1, stop_fn)
      end
      return
    end
    q.busy = true
    local ok, err = write_fn(table.remove(q.items, 1))
    if not ok then
      if log_fn then
        log_fn("watch: failed to write to target: " .. tostring(err))
      end
      after_fn(0.1, pump)
      return
    end
    after_fn(0.35, function()
      write_fn("\r")
      after_fn(0.35, pump)
    end)
  end

  function q:enqueue(text)
    q.items[#q.items + 1] = text
    if not q.busy then
      pump()
    end
  end

  function q:request_stop()
    q.pending_stop = true
    if not q.busy and #q.items == 0 then
      q.pending_stop = false
      after_fn(0.1, stop_fn)
    end
  end

  return q
end

--- Create a pure watcher state machine (OSC 7501 Edge + Level Reconcile + Stall Probe).
-- opts: { target, mode?, max_turns?, debounce_sec?, stall_threshold_sec?, only?, exclude?, now? }
function M.new_watcher(opts)
  assert(opts and type(opts.target) == "string" and opts.target ~= "", "target is required")

  local w = {
    target = opts.target,
    mode = opts.mode or "safe",
    max_turns = opts.max_turns or 20,
    debounce_sec = opts.debounce_sec or 15,
    stall_threshold_sec = opts.stall_threshold_sec or 900,
    only = opts.only,
    exclude = opts.exclude,
    now = opts.now or os.time,
    notified_at = {},
    last_sent_at = {},
    turns_used = 0,
    exhausted = false,
    pending_stop = false,
    target_busy = false,
    queue = {},
    stalls = {},
  }

  local function push_delivery(actions, text)
    if w.target_busy then
      w.queue[#w.queue + 1] = text
    else
      actions[#actions + 1] = { type = "deliver", text = text }
    end
  end

  local function consume_turn_and_deliver(actions, block_id, label, build_line)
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
        if w.target_busy then
          w.pending_stop = true
        else
          actions[#actions + 1] = { type = "stop", reason = "budget_exhausted" }
        end
      end
      return false
    end

    w.turns_used = w.turns_used + 1
    local rem = w.max_turns - w.turns_used
    push_delivery(actions, build_line(rem))
    return true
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
    return consume_turn_and_deliver(actions, block_id, label, function(rem)
      w.notified_at[block_id] = (watermark and watermark ~= "") and watermark or tostring(w.now())
      w.last_sent_at[block_id] = w.now()
      return M.format_watch_event({
        block_id = block_id,
        label = label,
        state = state,
        rem = rem,
        max = w.max_turns,
        mode = w.mode,
        msg = msg,
      })
    end)
  end

  function w:set_target_busy(is_busy)
    w.target_busy = (is_busy == true)
    local actions = {}
    if not w.target_busy then
      for _, text in ipairs(w.queue) do
        actions[#actions + 1] = { type = "deliver", text = text }
      end
      w.queue = {}
      if w.pending_stop then
        w.pending_stop = false
        actions[#actions + 1] = { type = "stop", reason = "budget_exhausted" }
      end
    end
    return actions
  end

  function w:baseline_block(block_id, record, capture_fp)
    if block_id == w.target then
      w.target_busy = (type(record) == "table" and record.state == "working")
      return
    end
    if type(record) ~= "table" then
      return
    end
    if M.is_terminal_state(record.state) then
      if type(record.updated_at) == "string" and record.updated_at ~= "" then
        w.notified_at[block_id] = record.updated_at
      end
    elseif record.state == "working" and type(capture_fp) == "string" and capture_fp ~= "" then
      w.stalls[block_id] = { fp = capture_fp, since = w.now(), alerted = false }
    end
  end

  --- Handle `terminal.program_status_removed` without requiring `app` metadata.
  function w:on_status_removed(block_id, ids)
    if type(ids) ~= "table" then
      return {}
    end
    local root_removed = false
    for _, rid in ipairs(ids) do
      if rid == "" then
        root_removed = true
        break
      end
    end
    if block_id == w.target then
      return root_removed and w:set_target_busy(false) or {}
    end
    if w.only and not w.only[block_id] then
      return {}
    end
    if root_removed then
      w.stalls[block_id] = nil
    end
    return {}
  end

  function w:on_status_changed(block_id, label, id, record)
    if type(record) ~= "table" then
      return {}
    end
    if block_id == w.target then
      return (id == nil or id == "") and w:set_target_busy(record.state == "working") or {}
    end
    local app = record.effective_app or record.app
    if M.is_block_excluded(w.exclude, block_id, label, app) then
      return {}
    end
    if w.only and not w.only[block_id] then
      return {}
    end
    if not w.only and not M.is_agent_app(app) then
      return {}
    end

    -- Non-root status (such as `id=drain`) only marks subagent wait; owning tab emits root `done` when idle.
    if id ~= nil and id ~= "" then
      return {}
    end

    w.stalls[block_id] = nil
    local actions = {}
    if M.is_terminal_state(record.state) then
      emit_terminal(actions, block_id, label, record.state, record.msg, record.updated_at, true)
    end
    return actions
  end

  function w:on_block_closed(block_id)
    w.notified_at[block_id] = nil
    w.last_sent_at[block_id] = nil
    w.stalls[block_id] = nil
    return {}
  end

  function w:evaluate_stall(block_id, label, capture_fp)
    if type(capture_fp) ~= "string" or capture_fp == "" then
      return {}
    end
    local now, st = w.now(), w.stalls[block_id]
    if not st or st.fp ~= capture_fp then
      w.stalls[block_id] = { fp = capture_fp, since = now, alerted = false }
      return {}
    end
    local elapsed = now - st.since
    if st.alerted or elapsed < w.stall_threshold_sec then
      return {}
    end
    st.alerted = true
    local actions = {}
    consume_turn_and_deliver(actions, block_id, label, function(rem)
      return M.format_watch_stall({
        block_id = block_id,
        label = label,
        idle_min = math.floor(elapsed / 60),
        rem = rem,
        max = w.max_turns,
        mode = w.mode,
      })
    end)
    return actions
  end

  function w:on_reconcile_snapshot(items)
    local actions = {}
    if type(items) ~= "table" then
      return actions
    end
    for _, item in ipairs(items) do
      local bid = item.block_id
      local root = item.root_record
      local app = root and (root.effective_app or root.app)
      if bid and bid ~= w.target and (not w.only or w.only[bid]) and not M.is_block_excluded(w.exclude, bid, item.label, app) then
        local resolved = false

        if root and M.is_terminal_state(root.state) and not item.has_drain then
          w.stalls[bid] = nil
          for _, act in ipairs(w:on_status_changed(bid, item.label, nil, root)) do
            actions[#actions + 1] = act
          end
          resolved = true
        end

        if not resolved then
          local is_working = (root and root.state == "working") or (item.has_drain == true)
          if
            is_working
            and (w.only or M.is_agent_app(app) or item.has_drain)
            and type(item.capture_fp) == "string"
            and item.capture_fp ~= ""
          then
            for _, act in ipairs(w:evaluate_stall(bid, item.label, item.capture_fp)) do
              actions[#actions + 1] = act
            end
          elseif not is_working then
            w.stalls[bid] = nil
          end
        end
      end
    end
    return actions
  end

  return w
end

return M
