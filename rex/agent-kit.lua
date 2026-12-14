-- Rex init.lua actions for multi-tab agent orchestration (agent_dispatch, agent_status).
-- Load via `require("agent-kit")` from ~/.config/rex/init.lua.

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

local function find_root_status(records)
  if type(records) ~= "table" then
    return nil
  end
  for _, rec in ipairs(records) do
    if rec.id == nil or rec.id == "" then
      return rec
    end
  end
  return nil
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
    for _, win in ipairs(view.windows or {}) do
      for _, layer in ipairs(win.layers or {}) do
        for _, blk in ipairs(layer.blocks or {}) do
          if blk.creator_name == "com.superlogical.terminal" then
            local ps = call_terminal(blk.block_id, "program_status", {})
            local pr = call_terminal(blk.block_id, "program_resume_records", {})
            local root = find_root_status(ps and ps.records)
            table.insert(items, {
              window_id = win.window_id,
              window_label = win.label,
              block_id = blk.block_id,
              block_label = blk.label,
              state = root and root.state or nil,
              app = root and (root.effective_app or root.app) or nil,
              msg = root and root.msg or nil,
              updated_at = root and root.updated_at or nil,
              conversation_id = core.extract_conversation_id(pr and pr.records),
            })
          end
        end
      end
    end
    return {
      session_id = view.session_id,
      label = view.label,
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
    ensure_watch = "boolean?",
    target = "string?",
  },
  run = function(ctx, args)
    args = args or {}
    local mode = args.mode
    local reason = args.reason
    local prompt = args.prompt

    if (not mode or mode == "") and (ctx.origin == "palette" or ctx.origin == "key") and rex.ui then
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

    if mode == "single" and (not reason or reason == "") and (ctx.origin == "palette" or ctx.origin == "key") and rex.ui then
      reason = rex.ui.input({
        title = "Why single-agent?",
        placeholder = "<= 25 files / linear task",
      })
      if not reason then
        return nil
      end
    end

    if (not prompt or prompt == "") and (ctx.origin == "palette" or ctx.origin == "key") and rex.ui then
      prompt = rex.ui.input({
        title = "Task Prompt",
        placeholder = "One clear sentence describing goal and verification",
      })
      if not prompt then
        return nil
      end
    end

    local final_prompt, err = core.build_dispatch_prompt({
      mode = mode,
      reason = reason,
      prompt = prompt,
    })
    if not final_prompt then
      error(err, 0)
    end

    local view = rex.session.view({ session_id = ctx.session_id })
    local target_block = args.target or ctx.block_id or resolve_active_block(view)
    local dispatched_block = args.block
    local created_window_id = nil

    if dispatched_block and dispatched_block ~= "" then
      local ps = call_terminal(dispatched_block, "program_status", {})
      local root = find_root_status(ps and ps.records)
      if root and root.state == "working" then
        error("target block is currently working; wait or open a new tab", 0)
      end
      local ok, werr = call_terminal(dispatched_block, "write", { data = final_prompt })
      if not ok then
        error("write failed: " .. tostring(werr), 0)
      end
      rex.exec({ "sleep", "0.35" })
      call_terminal(dispatched_block, "write", { data = "\r" })
    else
      local base_cmd = (args.cmd and args.cmd ~= "") and args.cmd or "agy --mode auto"
      local prog = base_cmd:match("^%s*(%S+)") or "agy"
      local launch
      if prog == "agy" or prog:match("/agy$") then
        launch = base_cmd .. " -i " .. shell_quote(final_prompt)
      else
        launch = base_cmd .. " " .. shell_quote(final_prompt)
      end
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
      for _, win in ipairs(view.windows or {}) do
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
      watch_started = watch_started,
    }
  end,
})
