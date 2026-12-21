#!/usr/bin/env bash
# tmux-revive floating agent panel.
#
# tmux cannot move a popup that is already open: display-popup takes -x/-y only
# at launch, and re-running it inside a popup explicitly ignores -x -y -w -h.
# So the panel is built from two parts:
#
#   1. a hidden session (@tmux-revive-agent-panel-session) that runs the inbox
#      UI process and is never destroyed by moving;
#   2. a popup whose only job is to attach a client to that session.
#
# Moving or resizing therefore means: detach the popup's client (which closes
# the popup) and open a new popup at the new geometry.  The UI process is left
# untouched, so selection, filter, scroll position and activity history all
# survive a move.
set -uo pipefail

PANEL_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
# shellcheck source=./agent-common.sh
source "$PANEL_DIR/agent-common.sh"

# The UI needs a 55x12 interior.  A popup's border costs 2 cells each way, and
# the panel session's status line can briefly occupy another row before
# ensure_panel turns it off, so keep a row of margin on the height.
MIN_WIDTH=57
MIN_HEIGHT=16

# Everything about the panel's own session goes to its own server; everything
# about the user's panes and the popup goes to the main one.
panel_tmux() {
  command tmux -S "$(tmux_revive_agent_panel_socket)" "$@"
}

usage() {
  cat <<'USAGE'
Usage: agent-panel.sh [--open|--toggle|--kill|--center]
                      [--nudge DX DY] [--resize DW DH]
                      [--client NAME]

  --open         Show the panel (creating the hidden UI session if needed)
  --toggle       Show it, or hide it when it is already visible
  --nudge DX DY  Move the panel by DX columns and DY rows
  --resize DW DH Grow/shrink the panel by DW columns and DH rows
  --center       Re-centre at the configured default size
  --kill         Stop the UI process and discard its state
USAGE
}

# ---------------------------------------------------------------------------
# Client and geometry
# ---------------------------------------------------------------------------

panel_session=""
client=""
PCENTER=0

resolve_client() {
  local panel candidates
  panel="$panel_session"
  [ -n "$client" ] && return 0
  # Prefer the client stored when the panel was last opened.
  client="$(jq -r '.client // ""' "$(tmux_revive_agent_panel_path)" 2>/dev/null || printf '')"
  if [ -n "$client" ] && tmux list-clients -F '#{client_name}' 2>/dev/null | grep -Fxq "$client"; then
    return 0
  fi
  client=""
  # Otherwise the single attached client that is not the panel popup itself.
  candidates="$(tmux list-clients -F '#{client_name}'$'\t''#{client_session}' 2>/dev/null \
    | awk -F'\t' -v panel="$panel" '$2 != panel { print $1 }')"
  if [ "$(printf '%s\n' "$candidates" | grep -c .)" = "1" ]; then
    client="$(printf '%s\n' "$candidates" | grep . | head -n 1)"
  fi
  [ -n "$client" ]
}

client_size() {
  local size
  size="$(tmux display-message -p -c "$client" \
    '#{client_width}'$'\t''#{client_height}' 2>/dev/null)"
  if [ -n "${size%%[[:space:]]*}" ]; then
    printf '%s\n' "$size"
    return 0
  fi
  # The client could not be measured (it may have just gone away).  The active
  # window is a far better guess than a hardcoded 80x24.
  tmux display-message -p '#{window_width}'$'\t''#{window_height}' 2>/dev/null
}

# Resolve a width/height/offset spec ("90%", "40", "C") against an extent.
resolve_span() {
  local spec="$1" extent="$2"
  case "$spec" in
    *%) printf '%s\n' $(( extent * ${spec%\%} / 100 )) ;;
    ''|*[!0-9-]*) printf '%s\n' "$extent" ;;
    *) printf '%s\n' "$spec" ;;
  esac
}

clamp() {
  local value="$1" low="$2" high="$3"
  [ "$high" -lt "$low" ] && high="$low"
  [ "$value" -lt "$low" ] && value="$low"
  [ "$value" -gt "$high" ] && value="$high"
  printf '%s\n' "$value"
}

# Load geometry into PW/PH/PX/PY, from panel.json when present, otherwise from
# the configured defaults.  Always returns absolute cell counts so that moving
# is plain arithmetic.
load_geometry() {
  local path cw ch spec_w spec_h spec_x spec_y
  path="$(tmux_revive_agent_panel_path)"
  IFS=$'\t' read -r cw ch < <(client_size)
  [ -n "${cw:-}" ] || { cw=80; ch=24; }

  if [ -f "$path" ] && [ "$(jq -r 'has("w")' "$path" 2>/dev/null)" = "true" ]; then
    IFS=$'\t' read -r PW PH PX PY PCENTER < <(jq -r \
      '[.w, .h, .x, .y, (if (.centered // true) then 1 else 0 end)] | @tsv' "$path")
  else
    IFS=$'\t' read -r spec_w spec_h spec_x spec_y < <(tmux_revive_agent_panel_geometry)
    PW="$(resolve_span "$spec_w" "$cw")"
    PH="$(resolve_span "$spec_h" "$ch")"
    case "$spec_x" in
      C|'') PX=$(( (cw - PW) / 2 )) ;;
      *%)   PX="$(resolve_span "$spec_x" "$cw")" ;;
      *)    PX="$spec_x" ;;
    esac
    case "$spec_y" in
      C|'') PY=$(( (ch - PH) / 2 )) ;;
      *%)   PY="$(resolve_span "$spec_y" "$ch")" ;;
      *)    PY="$spec_y" ;;
    esac
    # When both offsets are "C", hand the centring to tmux itself rather than
    # trusting arithmetic over the client height, which has to account for the
    # status line.  PX/PY above are only the starting point for a later nudge.
    if { [ "$spec_x" = "C" ] || [ -z "$spec_x" ]; } \
      && { [ "$spec_y" = "C" ] || [ -z "$spec_y" ]; }; then
      PCENTER=1
    else
      PCENTER=0
    fi
  fi

  PW="$(clamp "$PW" "$MIN_WIDTH" "$cw")"
  PH="$(clamp "$PH" "$MIN_HEIGHT" "$ch")"
  PX="$(clamp "$PX" 0 $(( cw - PW )) )"
  PY="$(clamp "$PY" 0 $(( ch - PH )) )"
  CW="$cw"
  CH="$ch"
}

save_geometry() {
  local placement="+${PX}+${PY}"
  [ "${PCENTER:-0}" = "1" ] && placement="centred"
  tmux_revive_agent_log "geometry client=$client term=${CW}x${CH} panel=${PW}x${PH} $placement"
  jq -n --arg client "$client" \
        --argjson w "$PW" --argjson h "$PH" \
        --argjson x "$PX" --argjson y "$PY" \
        --argjson centered "$([ "${PCENTER:-0}" = "1" ] && printf 'true' || printf 'false')" \
        '{client: $client, w: $w, h: $h, x: $x, y: $y, centered: $centered}' \
    | tmux_revive_write_json_file "$(tmux_revive_agent_panel_path)"
}

# ---------------------------------------------------------------------------
# Hidden UI session
# ---------------------------------------------------------------------------

# A move request is a note left by the UI for whichever process owns the popup.
request_path() {
  printf '%s/panel-request.json\n' "$(tmux_revive_agent_runtime_dir)"
}

write_request() {
  jq -n --arg action "$1" --argjson dx "${2:-0}" --argjson dy "${3:-0}" \
    '{action: $action, dx: $dx, dy: $dy}' \
    | tmux_revive_write_json_file "$(request_path)"
}

# Print "action<TAB>dx<TAB>dy" for the pending request and consume it.
take_request() {
  local path
  path="$(request_path)"
  if [ ! -f "$path" ]; then
    printf '\t0\t0\n'
    return 0
  fi
  jq -r '[(.action // ""), (.dx // 0), (.dy // 0)] | @tsv' "$path" 2>/dev/null \
    || printf '\t0\t0\n'
  rm -f "$path" 2>/dev/null || true
}

panel_alive() {
  panel_tmux has-session -t "=$panel_session" 2>/dev/null || return 1
  # A crashed UI leaves a dead pane behind; treat that as not alive.
  [ "$(panel_tmux list-panes -t "=$panel_session" -F '#{pane_dead}' 2>/dev/null | head -n 1)" != "1" ]
}

panel_visible() {
  [ -n "$(panel_tmux list-clients -t "=$panel_session" -F '#{client_name}' 2>/dev/null)" ]
}

# Earlier versions put the UI session on the user's own server, where a
# target-less `tmux attach` would land on it.  Remove such a leftover, but only
# when it really is our UI and not a session that happens to share the name.
migrate_legacy_panel_session() {
  tmux has-session -t "=$panel_session" 2>/dev/null || return 0
  if tmux list-panes -t "=$panel_session" \
       -F '#{pane_start_command}#{pane_current_command}' 2>/dev/null \
       | grep -q 'agent-inbox'; then
    tmux kill-session -t "=$panel_session" 2>/dev/null || true
    tmux_revive_agent_log "removed the legacy panel session from the main server"
  fi
}

ensure_panel() {
  local python socket command
  if panel_alive; then
    return 0
  fi
  panel_tmux kill-session -t "=$panel_session" 2>/dev/null || true

  python="$(tmux_revive_agent_python)" || {
    tmux display-message "tmux-revive: agent panel needs python3 (set @tmux-revive-agent-python)"
    return 1
  }
  socket="$(tmux_revive_agent_socket_path)"
  # Keep the UI's stderr: the pane closes with the process, so a crash would
  # otherwise leave nothing to diagnose.
  command="$(printf '%q %q --panel --socket %q --panel-socket %q --panel-session %q --runtime-dir %q --sort %q 2>>%q' \
    "$python" "$(tmux_revive_agent_inbox_bin)" "$socket" \
    "$(tmux_revive_agent_panel_socket)" "$panel_session" \
    "$(tmux_revive_agent_runtime_dir)" \
    "$(tmux_revive_get_global_option '@tmux-revive-agent-sort' 'attention')" \
    "$(tmux_revive_agent_log_path)")"

  local panel_id
  panel_id="$(panel_tmux new-session -d -P -F '#{session_id}' -s "$panel_session" \
    -x "$(( PW - 2 ))" -y "$(( PH - 2 ))" "$command" 2>/dev/null)" || panel_id=""
  if [ -z "$panel_id" ]; then
    tmux display-message "tmux-revive: could not start the agent panel"
    return 1
  fi

  # Session options have to be targeted by session id.  set-option and
  # show-options do NOT accept tmux's "=" exact-match prefix (has-session,
  # list-clients and list-panes do), so "=name" fails with "no such session"
  # -- silently, when errors are discarded.  That is what left the panel with a
  # status line inside the popup, eating a row of the UI.
  local opt
  for opt in 'status off' 'prefix None' 'prefix2 None'; do
    # shellcheck disable=SC2086
    if ! panel_tmux set-option -t "$panel_id" $opt 2>/dev/null; then
      tmux_revive_agent_log "could not set '$opt' on $panel_id"
    fi
  done
  tmux_revive_agent_log "started panel session $panel_session ($panel_id, ${PW}x${PH}) on its own server"
}

hide_panel() {
  panel_tmux detach-client -s "=$panel_session" 2>/dev/null || true
}

# Wait for the previous popup to actually go away, so the new one does not race
# it. Bounded; a stuck client must not wedge the panel permanently.
await_hidden() {
  local tries=0
  while panel_visible && [ "$tries" -lt 25 ]; do
    tries=$(( tries + 1 ))
    sleep 0.02
  done
}

show_popup() {
  local attach
  # The popup must not inherit $TMUX, or tmux refuses to nest the attach.
  # Attach errors would otherwise vanish with the popup, so keep them.
  attach="$(printf 'unset TMUX; exec tmux -S %q attach -t %q 2>>%q' \
    "$(tmux_revive_agent_panel_socket)" "=$panel_session" \
    "$(tmux_revive_agent_log_path)")"
  local err
  local pos_x="$PX" pos_y="$PY"
  if [ "${PCENTER:-0}" = "1" ]; then
    pos_x=C
    pos_y=C
  fi
  if ! err="$(tmux display-popup -c "$client" -E \
    -w "$PW" -h "$PH" -x "$pos_x" -y "$pos_y" \
    -T " AI agents " \
    -b rounded \
    sh -c "$attach" 2>&1)"; then
    tmux_revive_agent_log "display-popup failed (${PW}x${PH} at ${pos_x},${pos_y} on $client): $err"
    return 1
  fi
}

reopen() {
  await_hidden
  show_popup
}

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------
#
# Exactly one process owns the popup at a time: the one that ran --open.  It
# blocks in show_popup for as long as the panel is on screen.  When the UI
# wants to move, it leaves a request and detaches the client, which closes the
# popup and returns control here; the geometry is recalculated and the popup
# reopened.  Nothing else calls display-popup, so two popups can never race.

apply_move() {
  # Once the user moves the panel it has an explicit position; stop letting
  # tmux re-centre it on every open.
  PCENTER=0
  PX="$(clamp $(( PX + $1 )) 0 $(( CW - PW )) )"
  PY="$(clamp $(( PY + $2 )) 0 $(( CH - PH )) )"
}

apply_resize() {
  PW="$(clamp $(( PW + $1 )) "$MIN_WIDTH" "$CW")"
  PH="$(clamp $(( PH + $2 )) "$MIN_HEIGHT" "$CH")"
  # Keep the panel on screen when it grows against the right or bottom edge.
  PX="$(clamp "$PX" 0 $(( CW - PW )) )"
  PY="$(clamp "$PY" 0 $(( CH - PH )) )"
}

apply_center() {
  PCENTER=1
  local spec_w spec_h
  IFS=$'\t' read -r spec_w spec_h _ _ < <(tmux_revive_agent_panel_geometry)
  PW="$(clamp "$(resolve_span "$spec_w" "$CW")" "$MIN_WIDTH" "$CW")"
  PH="$(clamp "$(resolve_span "$spec_h" "$CH")" "$MIN_HEIGHT" "$CH")"
  PX=$(( (CW - PW) / 2 ))
  PY=$(( (CH - PH) / 2 ))
}

# Re-read the terminal size: it may have changed while the panel was open.
refresh_client_size() {
  local cw ch
  IFS=$'\t' read -r cw ch < <(client_size)
  if [ -n "${cw:-}" ] && [ -n "${ch:-}" ]; then
    CW="$cw"
    CH="$ch"
    PW="$(clamp "$PW" "$MIN_WIDTH" "$CW")"
    PH="$(clamp "$PH" "$MIN_HEIGHT" "$CH")"
    PX="$(clamp "$PX" 0 $(( CW - PW )) )"
    PY="$(clamp "$PY" 0 $(( CH - PH )) )"
  fi
}

action_open() {
  ensure_panel || return 1
  # Another process is already showing the panel; let it keep ownership.
  if panel_visible; then
    return 0
  fi
  rm -f "$(request_path)" 2>/dev/null || true

  local action dx dy
  while :; do
    save_geometry
    show_popup || return 1
    IFS=$'\t' read -r action dx dy < <(take_request)
    case "$action" in
      nudge)  refresh_client_size; apply_move "$dx" "$dy" ;;
      resize) refresh_client_size; apply_resize "$dx" "$dy" ;;
      center) refresh_client_size; apply_center ;;
      kill)   action_kill; return 0 ;;
      *)      return 0 ;;
    esac
  done
}

# Hand a request to the process that owns the popup, then close the popup so it
# acts on it.  Used by the UI and by the command line.
action_request() {
  write_request "$1" "${2:-0}" "${3:-0}"
  if panel_visible; then
    hide_panel
    return 0
  fi
  # Nothing is showing the panel, so apply the change and open it ourselves.
  local action dx dy
  IFS=$'\t' read -r action dx dy < <(take_request)
  case "$action" in
    nudge)  apply_move "$dx" "$dy" ;;
    resize) apply_resize "$dx" "$dy" ;;
    center) apply_center ;;
  esac
  action_open
}

action_kill() {
  # Leave no idle server behind: the panel's server exists only for this one
  # session.  The legacy same-server session is cleaned up too, so --kill is a
  # reliable "stop the panel" for anyone upgrading.
  migrate_legacy_panel_session
  panel_tmux kill-server 2>/dev/null || true
  rm -f "$(tmux_revive_agent_panel_path)" "$(request_path)" 2>/dev/null || true
  tmux_revive_agent_log "panel stopped"
}

# ---------------------------------------------------------------------------

main() {
  local mode="open" dx=0 dy=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --open) mode="open" ;;
      --toggle) mode="toggle" ;;
      --center) mode="center" ;;
      --kill) mode="kill" ;;
      --nudge) mode="move"; dx="${2:-0}"; dy="${3:-0}"; shift 2 ;;
      --resize) mode="resize"; dx="${2:-0}"; dy="${3:-0}"; shift 2 ;;
      --client) client="${2:-}"; shift ;;
      -h|--help) usage; return 0 ;;
      *) printf 'agent-panel.sh: unknown argument: %s\n' "$1" >&2; usage >&2; return 2 ;;
    esac
    shift
  done

  tmux_revive_agent_enabled || {
    tmux display-message "tmux-revive: set @tmux-revive-agent-monitor 'on' to use the agent panel"
    return 1
  }

  panel_session="$(tmux_revive_agent_panel_session)"
  # The panel and the UI both redirect into this directory; creating it lazily
  # would make those redirections fail and take the pane down with them.
  mkdir -p "$(tmux_revive_agent_runtime_dir)" 2>/dev/null || true
  migrate_legacy_panel_session

  if [ "$mode" = "kill" ]; then
    action_kill
    return 0
  fi

  resolve_client || {
    tmux display-message "tmux-revive: cannot tell which tmux client to open the agent panel on"
    return 1
  }

  if [ "$mode" = "toggle" ] && panel_visible; then
    hide_panel
    return 0
  fi

  load_geometry

  case "$mode" in
    open|toggle) action_open ;;
    move) action_request nudge "$dx" "$dy" ;;
    resize) action_request resize "$dx" "$dy" ;;
    center) action_request center ;;
  esac
}

main "$@"
