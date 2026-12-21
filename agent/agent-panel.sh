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

AGENT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
# shellcheck source=./agent-common.sh
source "$AGENT_DIR/agent-common.sh"

# The UI needs a 55x12 interior and a popup's border costs 2 cells each way.
# The panel's server starts with the status line already off (panel.conf), so
# no extra row has to be reserved for it.
MIN_WIDTH=57
MIN_HEIGHT=14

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
  local candidates
  [ -n "$client" ] && return 0
  # Prefer the client stored when the panel was last opened.
  client="$(jq -r '.client // ""' "$(tmux_revive_agent_panel_path)" 2>/dev/null || printf '')"
  if [ -n "$client" ] && tmux list-clients -F '#{client_name}' 2>/dev/null | grep -Fxq "$client"; then
    return 0
  fi
  # Otherwise the single attached client.  The popup's own client lives on the
  # panel's server, so it is never in this list.
  candidates="$(tmux list-clients -F '#{client_name}' 2>/dev/null | grep -c .)"
  if [ "$candidates" = "1" ]; then
    client="$(tmux list-clients -F '#{client_name}' 2>/dev/null | grep . | head -n 1)"
  else
    client=""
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

  CW="$cw"
  CH="$ch"
  clamp_geometry
}

# Keep the panel at a usable size and fully on screen.  Every mutator ends
# here so the rule cannot be changed in one copy only.
clamp_geometry() {
  PW="$(clamp "$PW" "$MIN_WIDTH" "$CW")"
  PH="$(clamp "$PH" "$MIN_HEIGHT" "$CH")"
  PX="$(clamp "$PX" 0 $(( CW - PW )) )"
  PY="$(clamp "$PY" 0 $(( CH - PH )) )"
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
write_request() {
  jq -n --arg action "$1" --argjson dx "${2:-0}" --argjson dy "${3:-0}" \
    '{action: $action, dx: $dx, dy: $dy}' \
    | tmux_revive_write_json_file "$(tmux_revive_agent_request_path)"
}

# Print "action<TAB>dx<TAB>dy" for the pending request and consume it.
take_request() {
  local path
  path="$(tmux_revive_agent_request_path)"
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

# A panel server started before panel.conf existed read the user's ~/.tmux.conf
# and therefore has this plugin loaded inside it.  The socket path has not
# changed, so such a server would simply be reused and the sandbox would never
# take effect; recreate it instead.
panel_is_sandboxed() {
  [ -z "$(panel_tmux show-options -gv '@tmux-revive-agent-monitor' 2>/dev/null)" ]
}

ensure_panel() {
  local python socket command
  if panel_alive; then
    if panel_is_sandboxed; then
      return 0
    fi
    tmux_revive_agent_log "panel server predates panel.conf; restarting it sandboxed"
    panel_tmux kill-server 2>/dev/null || true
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

  # -f is what keeps this server a sandbox.  Without it the new server reads
  # ~/.tmux.conf, which loads the user's plugin manager, which re-runs
  # tmux-revive inside the panel's own server: an autosave timer, a stream of
  # empty snapshots and an update checker, all against a server that holds
  # nothing but this UI.  panel.conf also sets status/prefix, so there is no
  # window in which the panel is drawn with a status line.
  local panel_id
  panel_id="$(panel_tmux -f "$AGENT_DIR/panel.conf" \
    new-session -d -P -F '#{session_id}' -s "$panel_session" \
    -x "$(( PW - 2 ))" -y "$(( PH - 2 ))" "$command" 2>/dev/null)" || panel_id=""
  if [ -z "$panel_id" ]; then
    tmux display-message "tmux-revive: could not start the agent panel" 2>/dev/null || true
    return 1
  fi

  tmux_revive_agent_log "started panel session $panel_session ($panel_id, ${PW}x${PH}) on its own server"
}

hide_panel() {
  panel_tmux detach-client -s "=$panel_session" 2>/dev/null || true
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
  PX=$(( PX + $1 ))
  PY=$(( PY + $2 ))
  clamp_geometry
}

apply_resize() {
  PW=$(( PW + $1 ))
  PH=$(( PH + $2 ))
  clamp_geometry
}

apply_center() {
  PCENTER=1
  local spec_w spec_h
  IFS=$'\t' read -r spec_w spec_h _ _ < <(tmux_revive_agent_panel_geometry)
  PW="$(resolve_span "$spec_w" "$CW")"
  PH="$(resolve_span "$spec_h" "$CH")"
  clamp_geometry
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
    clamp_geometry
  fi
}

action_open() {
  ensure_panel || return 1
  # Another process is already showing the panel; let it keep ownership.
  if panel_visible; then
    return 0
  fi
  rm -f "$(tmux_revive_agent_request_path)" 2>/dev/null || true

  local action dx dy
  while :; do
    save_geometry
    show_popup || return 1
    IFS=$'\t' read -r action dx dy < <(take_request)
    if [ "$action" = "kill" ]; then
      action_kill
      return 0
    fi
    refresh_client_size
    apply_request "$action" "$dx" "$dy" || return 0
  done
}

# Apply one pending request to the geometry.  Returns 1 for anything that is
# not a geometry change, which ends the popup-owner loop.
apply_request() {
  case "$1" in
    nudge)  apply_move "$2" "$3" ;;
    resize) apply_resize "$2" "$3" ;;
    center) apply_center ;;
    *)      return 1 ;;
  esac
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
  apply_request "$action" "$dx" "$dy" || true
  action_open
}

action_kill() {
  # Leave no idle server behind: the panel's server exists only for this one
  # session.
  panel_tmux kill-server 2>/dev/null || true
  rm -f "$(tmux_revive_agent_panel_path)" "$(tmux_revive_agent_request_path)" 2>/dev/null || true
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

  tmux_revive_agent_require_enabled "agent panel" || return 1

  panel_session="$(tmux_revive_agent_panel_session)"
  # The panel and the UI both redirect into this directory; creating it lazily
  # would make those redirections fail and take the pane down with them.
  mkdir -p "$(tmux_revive_agent_runtime_dir)" 2>/dev/null || true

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
