-- Rex init.lua actions for multi-tab agent orchestration (agent_dispatch, agent_status).
-- Load via `require("agent-kit")` from ~/.config/rex/init.lua.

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
local SHELL_FLAVOR = "com.superlogical.terminal.shell"

local function shell_quote(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function call_terminal(block_id, method, extra)
  local params = { block_id = block_id }
  if type(extra) == "table" then
    for k, v in pairs(extra) do
      params[k] = v
    end
  end
  return rex.block.call("com.superlogical.terminal", method, params)
end

local function sleep_sec(sec)
  if type(rex.sleep) == "function" then
    rex.sleep(sec)
  else
    rex.exec({ "/bin/sleep", tostring(sec) }, { timeout = sec + 5 })
  end
end

local function capture_tail_lines(block_id, count)
  return core.read_terminal_tail(function(m, e)
    return call_terminal(block_id, m, e)
  end, count or 12)
end

local function resolve_active_block(view)
  if type(view) ~= "table" then
    return nil
  end
  for _, win in ipairs(view.windows or {}) do
    if win.window_id == view.active_window_id and win.focused_block_id then
      return win.focused_block_id
    end
  end
  return nil
end

rex.action({
  name = "agent_status",
  title = "Agents: Session Status",
  description = "Inspect program_status and conversationId for terminal blocks in the current session",
  category = "Agents",
  run = function(ctx)
    local view = rex.session.view({ session_id = ctx.session_id })
    local items = {}
    for _, win in ipairs((view and view.windows) or {}) do
      for _, layer in ipairs(win.layers or {}) do
        for _, blk in ipairs(layer.blocks or {}) do
          if blk.creator_name == "com.superlogical.terminal" then
            local ps = call_terminal(blk.block_id, "program_status", {})
            local pr = call_terminal(blk.block_id, "program_resume_records", {})
            local root, drain_rec = core.find_root_and_drain(ps and ps.records)
            items[#items + 1] = {
              window_id = win.window_id,
              window_label = win.label,
              block_id = blk.block_id,
              block_label = blk.label,
              state = root and root.state or nil,
              has_drain = (drain_rec ~= nil),
              app = root and (root.effective_app or root.app) or nil,
              msg = root and root.msg or nil,
              updated_at = root and root.updated_at or nil,
              conversation_id = core.extract_conversation_id(pr and pr.records),
            }
          end
        end
      end
    end
    return {
      session_id = view and view.session_id or nil,
      label = view and view.label or nil,
      blocks = items,
    }
  end,
})

rex.action({
  name = "agent_dispatch",
  title = "Agents: Dispatch Task…",
  description = "Send a gated single/swarm prompt to an existing pane or a new tab, optionally ensuring watch.lua",
  category = "Agents",
  args = {
    label = "string?",
    block = "string?",
    mode = "string?",
    reason = "string?",
    prompt = "string?",
    cwd = "string?",
    cmd = "string?",
    settle_sec = "number?",
    verify_sec = "number?",
    strict = "boolean?",
    dry_run = "boolean?",
    ensure_watch = "boolean?",
    target = "string?",
  },
  run = function(ctx, args)
    args = args or {}
    local mode, reason, prompt = args.mode, args.reason, args.prompt
    local interactive = (ctx.origin == "palette" or ctx.origin == "key") and rex.ui ~= nil

    if interactive then
      if not mode or mode == "" then
        mode = rex.ui.pick({
          title = "Dispatch Mode",
          items = {
            { id = "single", title = "single", subtitle = "Linear or <= 25 files", icon = "terminal" },
            { id = "swarm", title = "swarm", subtitle = "Parallelizable or > 25 files", icon = "branch" },
          },
        })
        if not mode then
          return nil
        end
      end
      if mode == "single" and (not reason or reason == "") then
        reason = rex.ui.input({
          title = "Why single-agent?",
          placeholder = "<= 25 files / linear task",
        })
        if not reason then
          return nil
        end
      end
      if not prompt or prompt == "" then
        prompt = rex.ui.input({
          title = "Task Prompt",
          placeholder = "One clear sentence describing goal and verification",
        })
        if not prompt then
          return nil
        end
      end
    end

    local built, err = core.build_dispatch_prompt({
      mode = mode,
      reason = reason,
      prompt = prompt,
    })
    if not built then
      error(err, 0)
    end

    local settle_sec = tonumber(args.settle_sec) or 1.5
    local verify_sec = tonumber(args.verify_sec) or 3.0
    local strict = (args.strict ~= false)
    if settle_sec < 0 or verify_sec < 0 then
      error("settle_sec and verify_sec must be >= 0", 0)
    end

    local view = rex.session.view({ session_id = ctx.session_id })
    local seen = core.parse_session_view_blocks(view)
    local dispatched_block = (args.block and args.block ~= "") and (core.resolve_block_id(args.block, seen) or args.block) or nil

    if args.dry_run then
      return {
        dry_run = true,
        block = dispatched_block,
        label = args.label,
        mode = built.mode,
        reason = built.reason,
        payload = built.payload,
        prefix_added = built.prefix_added,
        reminder_added = built.reminder_added,
        cleanup_reminder_added = built.cleanup_reminder_added,
        settle_sec = settle_sec,
        verify_sec = verify_sec,
      }
    end

    local target_block = args.target or ctx.block_id or resolve_active_block(view)
    local created_window_id, tail, stuck_warning = nil, {}, false
    local verified_by, retried_enter, post_state = nil, false, nil

    if dispatched_block and dispatched_block ~= "" then
      local ps = call_terminal(dispatched_block, "program_status", {})
      local root = core.find_root_and_drain(ps and ps.records)
      if root and root.state == "working" then
        error("target block is currently working; wait or open a new tab", 0)
      end
      local ok, werr = call_terminal(dispatched_block, "write", { data = built.payload })
      if not ok then
        error("write failed: " .. tostring(werr), 0)
      end
      if settle_sec > 0 then
        sleep_sec(settle_sec)
      end
      local kok, kerr = call_terminal(dispatched_block, "write", { data = "\r" })
      if not kok then
        error("enter write failed: " .. tostring(kerr), 0)
      end
      local vres = core.verify_dispatch_delivery({
        payload = built.payload,
        block_id = dispatched_block,
        pre_root = root,
        verify_sec = verify_sec,
        retry_sec = 2.0,
        strict = strict,
        read_status_fn = function()
          local cur = call_terminal(dispatched_block, "program_status", {})
          return core.find_root_and_drain(cur and cur.records)
        end,
        capture_tail_fn = function()
          return capture_tail_lines(dispatched_block, 12)
        end,
        send_enter_fn = function()
          return call_terminal(dispatched_block, "write", { data = "\r" })
        end,
        sleep_fn = sleep_sec,
      })
      tail = vres.tail or {}
      stuck_warning = (vres.stuck_warning == true)
      verified_by = vres.verified_by
      retried_enter = (vres.retried_enter == true)
      post_state = vres.post_state
      if not vres.ok and strict then
        error(vres.err or "dispatch post-condition failed", 0)
      end
    else
      local base_cmd = (args.cmd and args.cmd ~= "") and args.cmd or "agy --mode auto"
      local prog = base_cmd:match("^%s*(%S+)") or "agy"
      local launch = (prog == "agy" or prog:match("/agy$") or prog:match("/agy%."))
        and (base_cmd .. " -i " .. shell_quote(built.payload))
        or (base_cmd .. " " .. shell_quote(built.payload))
      local win, werr = rex.session.new_window({
        session_id = ctx.session_id,
        window_label = args.label or "agent",
        focus = false,
        layout = rex.layout.block({
          flavor = SHELL_FLAVOR,
          label = args.label or "agent",
          options = {
            cwd = args.cwd,
            interactive = true,
            command = { "sh", "-lc", launch .. "; exec ${SHELL:-zsh} -il" },
          },
        }),
      })
      if not win then
        error("new_window failed: " .. tostring(werr), 0)
      end
      dispatched_block = win.block_ids and win.block_ids[1]
      created_window_id = win.window_id
    end

    local watch_started = false
    if args.ensure_watch and target_block and target_block ~= "" then
      local has_watch = false
      for _, win in ipairs((view and view.windows) or {}) do
        if win.label == "watch" then
          has_watch = true
          break
        end
      end
      if not has_watch then
        local wres = rex.session.new_window({
          session_id = ctx.session_id,
          window_label = "watch",
          focus = false,
          layout = rex.layout.block({
            flavor = SHELL_FLAVOR,
            label = "watch",
            options = {
              command = {
                "sh",
                "-lc",
                string.format(
                  "rex do \"$HOME/.config/rex/watch.lua\" -s %s target=%s --for 8h",
                  shell_quote(view.session_id),
                  shell_quote(target_block)
                ),
              },
            },
          }),
        })
        watch_started = (wres ~= nil)
      end
    end

    return {
      block_id = dispatched_block,
      window_id = created_window_id,
      mode = built.mode,
      verified_by = verified_by,
      retried_enter = retried_enter,
      post_state = post_state,
      stuck_warning = stuck_warning,
      tail = tail,
      watch_started = watch_started,
    }
  end,
})
