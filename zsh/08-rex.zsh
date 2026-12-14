# Rex terminal integration: automatic OSC 7501 status for long-running commands + quick tab launchers
[[ "${TERM_PROGRAM:-}" == "rex" || -n "${REX_BLOCK:-}" ]] || return 0

zmodload -F zsh/datetime p:EPOCHSECONDS 2>/dev/null || true

_rex_osc7501_emit() {
  [[ -t 1 ]] || return 0
  local state="$1"
  local raw_msg="$2"
  local clean_msg="${raw_msg//$'\n'/ }"
  clean_msg="${clean_msg//$'\r'/ }"
  clean_msg="${clean_msg//$'\t'/ }"
  if (( ${#clean_msg} > 160 )); then
    clean_msg="${clean_msg[1,157]}..."
  fi
  local b64
  b64=$(printf '%s' "$clean_msg" | base64 | tr -d '\n') || return 0
  printf '\e]7501;state=%s:app=zsh:msg=%s\e\\' "$state" "$b64"
}

_rex_extract_cmd_bin() {
  local line="$1"
  local -a words
  words=(${(z)line})
  local w
  for w in "${words[@]}"; do
    case "$w" in
      *=*) continue ;;
      command|env|time|noglob|sudo|exec|builtin) continue ;;
      *)
        print -r -- "${w:t}"
        return 0
        ;;
    esac
  done
  return 0
}

_rex_preexec() {
  _REX_CMD_START="${EPOCHSECONDS:-$SECONDS}"
  _REX_CMD_RAW="$1"
  _REX_CMD_BIN="$(_rex_extract_cmd_bin "$1")"
}

_rex_precmd() {
  local rc=$?
  local start="${_REX_CMD_START:-}"
  local raw="${_REX_CMD_RAW:-}"
  local bin="${_REX_CMD_BIN:-}"
  unset _REX_CMD_START _REX_CMD_RAW _REX_CMD_BIN

  [[ -n "$start" ]] || return 0

  local now="${EPOCHSECONDS:-$SECONDS}"
  local elapsed=$(( now - start ))
  (( elapsed >= 10 )) || return 0
  (( rc != 130 )) || return 0

  case "$bin" in
    agy|claude|cl|cld|codex|cx|gemini|gmi|pi|opencode|oc|\
    vim|nvim|vi|nano|lazygit|gitg|htop|top|btop|less|more|man|\
    ssh|mosh|tmux|fg|watch|psql|harlequin|hsql|python|python3|node|irb)
      return 0
      ;;
  esac

  local summary="${raw%%$'\n'*}"
  if (( ${#summary} > 60 )); then
    summary="${summary[1,57]}..."
  fi

  if (( rc == 0 )); then
    _rex_osc7501_emit "done" "${summary} (${elapsed}s)"
  else
    _rex_osc7501_emit "error" "${summary} [exit ${rc}] (${elapsed}s)"
  fi
}

autoload -Uz add-zsh-hook
add-zsh-hook preexec _rex_preexec
add-zsh-hook precmd _rex_precmd

_rex_open_agent_tab() {
  local label_prefix="$1"
  shift
  local dir="$PWD"
  local base="${dir:t}"
  local cmd="${(j: :)${(@q)argv}}"
  local created block_id
  created=$(rex window new "${label_prefix} · ${base}" -c "$dir" --focus --json) || return 1
  block_id=$(printf '%s' "$created" | jq -er '.block_ids[0]') || return 1
  rex block rename "$block_id" "$label_prefix" >/dev/null 2>&1 || true
  rex send -b "$block_id" "$cmd" && rex send-key -b "$block_id" enter
}

rcl()  { _rex_open_agent_tab "cl"  cl "$@"; }
ragy() { _rex_open_agent_tab "agy" agy "$@"; }
rcx()  { _rex_open_agent_tab "cx"  cx "$@"; }
