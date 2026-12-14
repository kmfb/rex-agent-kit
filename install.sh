#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

mkdir -p \
  "$HOME/.local/bin" \
  "$HOME/.config/rex" \
  "$HOME/.gemini/antigravity-cli/config" \
  "$HOME/.gemini/antigravity-cli/skills" \
  "$HOME/.agents/skills"

for bin_file in rex-watch rex-dispatch rex-agy-status-hook rex-agy-resume-hook; do
  chmod +x "$REPO_ROOT/bin/$bin_file"
  ln -sfn "$REPO_ROOT/bin/$bin_file" "$HOME/.local/bin/$bin_file"
done

ln -sfn "$REPO_ROOT/rex/init.lua" "$HOME/.config/rex/init.lua"
ln -sfn "$REPO_ROOT/rex/resume.lua" "$HOME/.config/rex/resume.lua"
ln -sfn "$REPO_ROOT/zsh/08-rex.zsh" "$HOME/.config/rex/08-rex.zsh"

HOOKS_TARGET="$HOME/.gemini/antigravity-cli/config/hooks.json"
if [ ! -e "$HOOKS_TARGET" ] || [ -L "$HOOKS_TARGET" ]; then
  ln -sfn "$REPO_ROOT/config/hooks.json" "$HOOKS_TARGET"
else
  echo "WARN: $HOOKS_TARGET exists as a regular file; skipping symlink (merge manually if needed)." >&2
fi

ln -sfn "$REPO_ROOT/skills/rex-swarm-ops" "$HOME/.gemini/antigravity-cli/skills/rex-swarm-ops"
ln -sfn "$REPO_ROOT/skills/rex-swarm-ops" "$HOME/.agents/skills/rex-swarm-ops"

echo "Installed rex-agent-kit from $REPO_ROOT"
