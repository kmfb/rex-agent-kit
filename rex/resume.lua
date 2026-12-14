-- Session Restore trust rules for coding agents and TUI tools
-- Customize allowed_dirs to match your workspace roots.

local allowed_dirs = {
  "~/repos",
  "~/Projects",
  "~/Documents",
  "/private/tmp",
}

-- Preserve side-view image rendering env var when Claude Code resumes
rex.set("resume.trust.claude.env.CLAUDE_CODE_FORCE_TERMINAL_IMAGES", "keep")
rex.set("resume.trust.claude.dir", allowed_dirs)

-- Antigravity CLI (agy) via SessionStart OSC 7577 hook (~/.local/bin/rex-agy-resume-hook)
rex.set("resume.trust.agy", {
  command = { "agy", "--resume", rex.match.uuid },
  dir = allowed_dirs,
  except = {
    "acp",
    "agent",
    "agents",
    "changelog",
    "conversations",
    "help",
    "install",
    "login",
    "logout",
    "mcp",
    "mic-serve",
    "models",
    "plugin",
    "plugins",
    "remote-control",
    "update",
    "usage",
  },
  flags = {
    ["--add-dir"] = { "keep", values = 1 },
    ["--agent"] = { "keep", values = 1 },
    ["--dangerously-skip-permissions"] = "keep",
    ["--effort"] = { "keep", values = 1 },
    ["--log-file"] = { "keep", values = 1 },
    ["--mode"] = { "keep", values = 1 },
    ["--model"] = { "keep", values = 1 },
    ["--new-project"] = "keep",
    ["--project"] = { "keep", values = 1 },
    ["--remote-agent"] = "keep",
    ["--remote-control"] = "keep",
    ["--sandbox"] = "keep",
    ["--settings"] = { "keep", values = 1 },
    ["-c"] = "drop",
    ["--continue"] = "drop",
    ["--conversation"] = { "drop", values = 1 },
    ["-r"] = { "drop", values = "optional" },
    ["--resume"] = { "drop", values = "optional" },
    ["-i"] = { "drop", values = 1 },
    ["--prompt-interactive"] = { "drop", values = 1 },
  },
})

-- Safe process detection for lazygit in trusted directories
rex.set("resume.trust.lazygit", {
  command = { "lazygit" },
  dir = allowed_dirs,
  detect = true,
})
