#!/usr/bin/env bash
# Shared helpers for the tmux-revive AI agent monitor.
#
# Everything here is per-tmux-server: agent state is keyed by tmux pane id
# (%12), which is only unique within one server, so the runtime directory must
# be the per-socket one (runtime/<socket_key>/agentmon/).

AGENT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
# shellcheck source=../lib/state-common.sh
source "$AGENT_DIR/../lib/state-common.sh"

# run-shell and display-popup children do not inherit the exported state root
# that revive.tmux set up, so recover it from the tmux global environment.
if [ -z "${TMUX_REVIVE_STATE_ROOT:-}" ]; then
  _agent_state_root="$(tmux show-environment -g TMUX_REVIVE_STATE_ROOT 2>/dev/null \
    | sed -n 's/^TMUX_REVIVE_STATE_ROOT=//p')"
  if [ -n "$_agent_state_root" ]; then
    export TMUX_REVIVE_STATE_ROOT="$_agent_state_root"
  fi
  unset _agent_state_root
fi

# ---------------------------------------------------------------------------
# Runtime paths (per tmux server)
# ---------------------------------------------------------------------------

# Memoised: resolving this walks tmux_revive_runtime_dir -> socket_key, which
# can fork tmux and tr, and agent-panel.sh asks for it five or six times per
# run (once per *_path helper call).
_tmux_revive_agent_runtime_dir=""
tmux_revive_agent_runtime_dir() {
  if [ -z "$_tmux_revive_agent_runtime_dir" ]; then
    _tmux_revive_agent_runtime_dir="$(tmux_revive_runtime_dir)/agentmon"
  fi
  printf '%s\n' "$_tmux_revive_agent_runtime_dir"
}

tmux_revive_agent_marks_path() {
  printf '%s/agent-pane-marks.json\n' "$(tmux_revive_agent_runtime_dir)"
}

tmux_revive_agent_panel_path() {
  printf '%s/panel.json\n' "$(tmux_revive_agent_runtime_dir)"
}

tmux_revive_agent_request_path() {
  printf '%s/panel-request.json\n' "$(tmux_revive_agent_runtime_dir)"
}

# The panel's UI session lives on its own tmux server, so it never shows up in
# the user's session list and a target-less `tmux attach` can never land on it.
# One socket per main server, kept alongside tmux's own sockets rather than in
# the runtime directory: a unix socket path is limited to about 108 bytes, and
# a data directory nested a few levels deep blows straight past that.
# Memoised for the same reason, and because it forks id(1) and mkdir(1):
# panel_tmux asks for it on every tmux call it makes.
_tmux_revive_agent_panel_socket=""
tmux_revive_agent_panel_socket() {
  local dir key path
  if [ -z "$_tmux_revive_agent_panel_socket" ]; then
    dir="${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)"
    key="$(tmux_revive_socket_key)"
    path="$dir/revive-agent-$key.sock"
    if [ "${#path}" -gt 100 ]; then
      key="$(printf '%s' "$key" | cksum | cut -d' ' -f1)"
      path="$dir/revive-agent-$key.sock"
    fi
    mkdir -p "$dir" 2>/dev/null || true
    _tmux_revive_agent_panel_socket="$path"
  fi
  printf '%s\n' "$_tmux_revive_agent_panel_socket"
}

tmux_revive_agent_log_path() {
  printf '%s/agent.log\n' "$(tmux_revive_agent_runtime_dir)"
}

# Deliberately fork-free: this is called from the interactive move path, and
# date/dirname/wc per line added up to ~15ms a call.
tmux_revive_agent_log() {
  local log_path
  log_path="$(tmux_revive_agent_log_path)"
  # ${var%/*} rather than dirname: bash 4.0 is the floor here, so printf's
  # %(...)T is not available for the timestamp, but a fork for dirname is easy
  # to avoid.
  mkdir -p "${log_path%/*}" 2>/dev/null || return 0
  printf '[%s] %s\n' "$(date +%Y-%m-%dT%H:%M:%S)" "$*" >>"$log_path" 2>/dev/null || true
  # Trim by size rather than counting lines on every write; 200 lines of this
  # log is on the order of 16KB.
  if [ -n "$(find "$log_path" -size +32k -print -quit 2>/dev/null)" ]; then
    tmux_revive_truncate_log "$log_path" 200
  fi
}

# ---------------------------------------------------------------------------
# Options
# ---------------------------------------------------------------------------

tmux_revive_agent_enabled() {
  tmux_revive_option_enabled \
    "$(tmux_revive_get_global_option '@tmux-revive-agent-monitor' 'off')"
}

# Same guard, same message, in every interactive entry point.  agent-scan.sh
# deliberately does not use this: a background scan should stay silent.
# Every pre-existing script in the repo guards display-message; a failing one
# (no client attached, or the client already gone) would otherwise become the
# script's exit status.
tmux_revive_agent_message() {
  tmux display-message "tmux-revive: $*" 2>/dev/null || true
}

tmux_revive_agent_require_enabled() {
  tmux_revive_agent_enabled && return 0
  tmux display-message \
    "tmux-revive: set @tmux-revive-agent-monitor 'on' to use the ${1:-agent monitor}" \
    2>/dev/null || true
  return 1
}

# Read and write the manual marks file, on the model of pane-shortcut.sh's
# read_shortcuts/write_shortcuts: a missing or corrupt file reads as empty
# rather than failing the command.
tmux_revive_agent_read_marks() {
  local path
  path="$(tmux_revive_agent_marks_path)"
  if [ -f "$path" ]; then
    jq '.' "$path" 2>/dev/null || printf '{}\n'
  else
    printf '{}\n'
  fi
}

tmux_revive_agent_write_marks() {
  local path
  path="$(tmux_revive_agent_marks_path)"
  mkdir -p "${path%/*}"
  jq '.' | tmux_revive_write_json_file "$path"
}

# Name of the hidden session that hosts the floating panel process.  Excluded
# from snapshots (save-state.sh) and from agent discovery (agent-inbox.py).
tmux_revive_agent_panel_session() {
  tmux_revive_get_global_option '@tmux-revive-agent-panel-session' '_revive_agent_inbox'
}

tmux_revive_agent_panel_geometry() {
  # width<TAB>height<TAB>x<TAB>y  — tmux display-popup syntax for each field.
  printf '%s\t%s\t%s\t%s\n' \
    "$(tmux_revive_get_global_option '@tmux-revive-agent-panel-width' '90%')" \
    "$(tmux_revive_get_global_option '@tmux-revive-agent-panel-height' '80%')" \
    "$(tmux_revive_get_global_option '@tmux-revive-agent-panel-x' 'C')" \
    "$(tmux_revive_get_global_option '@tmux-revive-agent-panel-y' 'C')"
}

# ---------------------------------------------------------------------------
# Python (the panel UI is the only part of tmux-revive that needs it)
# ---------------------------------------------------------------------------

tmux_revive_agent_python() {
  local candidate
  candidate="$(tmux_revive_get_env_or_global_option \
    'TMUX_REVIVE_AGENT_PYTHON' '@tmux-revive-agent-python' '')"
  if [ -n "$candidate" ] && command -v "$candidate" >/dev/null 2>&1; then
    printf '%s\n' "$candidate"
    return 0
  fi
  for candidate in python3 python; do
    if command -v "$candidate" >/dev/null 2>&1; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

tmux_revive_agent_inbox_bin() {
  printf '%s/agent-inbox.py\n' "$AGENT_DIR"
}

# Run agent-inbox.py, forwarding the resolved socket so every subprocess talks
# to the same tmux server this plugin was loaded on.
tmux_revive_agent_inbox() {
  local python socket
  python="$(tmux_revive_agent_python)" || {
    tmux display-message "tmux-revive: agent monitor needs python3 (set @tmux-revive-agent-python)" 2>/dev/null || true
    return 1
  }
  socket="$(tmux_revive_agent_socket_path)"
  "$python" "$(tmux_revive_agent_inbox_bin)" \
    --socket "$socket" \
    --runtime-dir "$(tmux_revive_agent_runtime_dir)" \
    --panel-session "$(tmux_revive_agent_panel_session)" \
    --panel-socket "$(tmux_revive_agent_panel_socket)" \
    "$@"
}

tmux_revive_agent_socket_path() {
  if [ -n "${TMUX_REVIVE_SOCKET_PATH:-}" ] && \
     [ "${TMUX_REVIVE_SOCKET_PATH#\#\{}" = "$TMUX_REVIVE_SOCKET_PATH" ]; then
    printf '%s\n' "$TMUX_REVIVE_SOCKET_PATH"
    return 0
  fi
  if [ -n "${TMUX:-}" ]; then
    printf '%s\n' "${TMUX%%,*}"
    return 0
  fi
  tmux display-message -p '#{socket_path}' 2>/dev/null || printf '\n'
}

# ---------------------------------------------------------------------------
# Pane validation — pane ids are reused, so never switch to an unverified one
# ---------------------------------------------------------------------------

tmux_revive_agent_pane_exists() {
  local pane_id="${1:-}"
  [ -n "$pane_id" ] || return 1
  tmux list-panes -a -F '#{pane_id}' 2>/dev/null | grep -Fxq "$pane_id"
}
