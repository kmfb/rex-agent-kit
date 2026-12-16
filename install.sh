#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

mkdir -p \
  "$HOME/.local/bin" \
  "$HOME/.config/rex/bin" \
  "$HOME/.gemini/antigravity-cli/config" \
  "$HOME/.gemini/antigravity-cli/skills" \
  "$HOME/.agents/skills"

for bin_file in rex-watch rex-agy-status-hook rex-agy-resume-hook; do
  chmod +x "$REPO_ROOT/bin/$bin_file"
  ln -sfn "$REPO_ROOT/bin/$bin_file" "$HOME/.local/bin/$bin_file"
done

chmod +x "$REPO_ROOT/bin/rex-guard"
ln -sfn "$REPO_ROOT/bin/rex-guard" "$HOME/.config/rex/bin/rex"

case ":$PATH:" in
  *":$HOME/.config/rex/bin:"*":$HOME/.local/bin:"*) ;;
  *)
    echo "NOTE: Add 'export PATH=\"\$HOME/.config/rex/bin:\$PATH\"' after ~/.local/bin exports so rex-guard wraps rex." >&2
    ;;
esac

# Clean up stale v1 symlink if it still points into this repository.
target="$HOME/.local/bin/rex-dispatch"
if [ -L "$target" ]; then
  resolved="$(readlink "$target" || true)"
  if [[ "$resolved" == "$REPO_ROOT/"* ]]; then
    rm -f "$target"
  fi
fi

ln -sfn "$REPO_ROOT/rex/init.lua" "$HOME/.config/rex/init.lua"
ln -sfn "$REPO_ROOT/rex/resume.lua" "$HOME/.config/rex/resume.lua"
ln -sfn "$REPO_ROOT/rex/agent-kit.lua" "$HOME/.config/rex/agent-kit.lua"
ln -sfn "$REPO_ROOT/rex/watch.lua" "$HOME/.config/rex/watch.lua"
ln -sfn "$REPO_ROOT/rex/lib" "$HOME/.config/rex/lib"
ln -sfn "$REPO_ROOT/zsh/08-rex.zsh" "$HOME/.config/rex/08-rex.zsh"

HOOKS_TARGET="$HOME/.gemini/antigravity-cli/config/hooks.json"
if [ ! -e "$HOOKS_TARGET" ] || [ -L "$HOOKS_TARGET" ]; then
  ln -sfn "$REPO_ROOT/config/hooks.json" "$HOOKS_TARGET"
else
  echo "WARN: $HOOKS_TARGET exists as a regular file; skipping symlink (merge manually if needed)." >&2
fi

ln -sfn "$REPO_ROOT/skills/rex-swarm-ops" "$HOME/.gemini/antigravity-cli/skills/rex-swarm-ops"
ln -sfn "$REPO_ROOT/skills/rex-swarm-ops" "$HOME/.agents/skills/rex-swarm-ops"

echo "Installed rex-agent-kit (v2.2 Rex-native) from $REPO_ROOT"
