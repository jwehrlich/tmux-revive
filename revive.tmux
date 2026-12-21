#!/usr/bin/env bash
# tmux-revive plugin entry point (TPM-compatible)

CURRENT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"

source "$CURRENT_DIR/lib/state-common.sh"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

get_tmux_option() {
  local option="$1"
  local default_value="$2"
  local value
  value="$(tmux show-option -gqv "$option" 2>/dev/null || true)"
  if [ -n "$value" ]; then
    printf '%s' "$value"
  else
    printf '%s' "$default_value"
  fi
}

# ---------------------------------------------------------------------------
# Read user configuration
# ---------------------------------------------------------------------------

autosave="$(get_tmux_option "@tmux-revive-autosave" "on")"
autosave_interval="$(get_tmux_option "@tmux-revive-autosave-interval" "900")"
startup_restore="$(get_tmux_option "@tmux-revive-startup-restore" "prompt")"
save_key="$(get_tmux_option "@tmux-revive-save-key" "S")"
restore_key="$(get_tmux_option "@tmux-revive-restore-key" "R")"
manage_key="$(get_tmux_option "@tmux-revive-manage-key" "m")"

# Retention
tmux set-option -gq "@tmux-revive-retention-enabled" \
  "$(get_tmux_option "@tmux-revive-retention-enabled" "on")"
tmux set-option -gq "@tmux-revive-retention-auto-count" \
  "$(get_tmux_option "@tmux-revive-retention-auto-count" "20")"
tmux set-option -gq "@tmux-revive-retention-manual-count" \
  "$(get_tmux_option "@tmux-revive-retention-manual-count" "60")"
tmux set-option -gq "@tmux-revive-retention-auto-age-days" \
  "$(get_tmux_option "@tmux-revive-retention-auto-age-days" "14")"
tmux set-option -gq "@tmux-revive-retention-manual-age-days" \
  "$(get_tmux_option "@tmux-revive-retention-manual-age-days" "90")"

# AI agent monitor (off by default; the panel UI additionally needs python3).
# Everything below the enabled check is skipped in the default configuration:
# publishing the defaults costs a tmux round-trip per option, and the agent
# scripts apply the same defaults themselves when the option is unset.
agent_monitor="$(get_tmux_option "@tmux-revive-agent-monitor" "off")"
if tmux_revive_option_enabled "$agent_monitor"; then
  agent_monitor_enabled=1
else
  agent_monitor_enabled=0
fi

if [ "$agent_monitor_enabled" = "1" ]; then
  agent_panel_key="$(get_tmux_option "@tmux-revive-agent-panel-key" "a")"
  agent_jump_key="$(get_tmux_option "@tmux-revive-agent-jump-key" "A")"
  agent_mark_key="$(get_tmux_option "@tmux-revive-agent-mark-key" "M")"
  agent_unmark_key="$(get_tmux_option "@tmux-revive-agent-unmark-key" "d")"

  # One invocation rather than seven, so the defaults are still visible in
  # `tmux show-options -g` without seven round-trips.
  tmux set-option -gq "@tmux-revive-agent-monitor" "$agent_monitor" \; \
    set-option -gq "@tmux-revive-agent-panel-session" \
      "$(get_tmux_option "@tmux-revive-agent-panel-session" "_revive_agent_inbox")" \; \
    set-option -gq "@tmux-revive-agent-panel-width" \
      "$(get_tmux_option "@tmux-revive-agent-panel-width" "90%")" \; \
    set-option -gq "@tmux-revive-agent-panel-height" \
      "$(get_tmux_option "@tmux-revive-agent-panel-height" "80%")" \; \
    set-option -gq "@tmux-revive-agent-panel-x" \
      "$(get_tmux_option "@tmux-revive-agent-panel-x" "C")" \; \
    set-option -gq "@tmux-revive-agent-panel-y" \
      "$(get_tmux_option "@tmux-revive-agent-panel-y" "C")" \; \
    set-option -gq "@tmux-revive-agent-sort" \
      "$(get_tmux_option "@tmux-revive-agent-sort" "attention")"
fi

# ---------------------------------------------------------------------------
# Data directory — resolve once, propagate to all child scripts
# ---------------------------------------------------------------------------

# User override via tmux option; empty string → auto-detect in state-common.sh
data_dir="$(get_tmux_option "@tmux-revive-data-dir" "")"
if [ -z "$data_dir" ]; then
  data_dir="$(tmux_revive_state_root)"
fi
# Expand ~ and $HOME so tmux run-shell commands get an absolute path
data_dir="${data_dir/#\~/$HOME}"

export TMUX_REVIVE_STATE_ROOT="$data_dir"
tmux set-environment -g TMUX_REVIVE_STATE_ROOT "$data_dir"

# Migrate from legacy ~/.tmux/tmp/sessions if it exists and new dir is empty
_legacy_dir="$HOME/.tmux/tmp/sessions"
if [ -d "$_legacy_dir" ] && [ "$data_dir" != "$_legacy_dir" ] && [ ! -d "$data_dir/snapshots" ]; then
  if [ -d "$_legacy_dir/snapshots" ] || [ -d "$_legacy_dir/templates" ]; then
    mkdir -p "$data_dir"
    cp -a "$_legacy_dir"/. "$data_dir"/ 2>/dev/null || true
    tmux display-message "tmux-revive: migrated data from $_legacy_dir → $data_dir" 2>/dev/null || true
  fi
fi
unset _legacy_dir

# Env prefix for all run-shell invocations
_E="TMUX_REVIVE_SOCKET_PATH=#{socket_path} TMUX_REVIVE_STATE_ROOT='$data_dir'"

# ---------------------------------------------------------------------------
# Register keybindings
# ---------------------------------------------------------------------------

# Manual save & restore
tmux bind-key "$save_key" run-shell -b \
  "$_E '$CURRENT_DIR/save-state.sh' --reason manual"
tmux bind-key "$restore_key" run-shell -b \
  "$_E '$CURRENT_DIR/restore-state.sh' --latest --yes"

# Manage mode key table
tmux bind-key "$manage_key" switch-client -T revive

tmux bind-key -T revive m display-popup -E -w 80% -h 70% \
  "$_E '$CURRENT_DIR/pick.sh'"
tmux bind-key -T revive t choose-tree -Zw
tmux bind-key -T revive r display-popup -E -w 80% -h 70% \
  "$_E '$CURRENT_DIR/pick.sh'"
tmux bind-key -T revive b display-popup -E -w 80% -h 70% \
  "$_E '$CURRENT_DIR/pick.sh' --show-snapshots"
tmux bind-key -T revive l run-shell \
  "$_E '$CURRENT_DIR/set-session-label.sh'"
tmux bind-key -T revive s run-shell -b \
  "$_E '$CURRENT_DIR/save-state.sh' --reason manage-mode"
tmux bind-key -T revive R run-shell -b \
  "$_E '$CURRENT_DIR/restore-state.sh' --latest --yes"
tmux bind-key -T revive q switch-client -T root
tmux bind-key -T revive Escape switch-client -T root
tmux bind-key -T revive x run-shell -b \
  "$_E '$CURRENT_DIR/clear-save-lock.sh'"
tmux bind-key -T revive u run-shell -b \
  "$_E '$CURRENT_DIR/check-updates.sh --interactive'"
tmux bind-key -T revive U run-shell -b \
  "$_E '$CURRENT_DIR/apply-updates.sh'"

# Pane shortcuts (0-9)
for _slot in 0 1 2 3 4 5 6 7 8 9; do
  tmux bind-key -T revive "$_slot" run-shell -b \
    "$_E '$CURRENT_DIR/pane-shortcut.sh' --jump $_slot"
done
unset _slot
tmux bind-key -T revive C run-shell -b \
  "$_E '$CURRENT_DIR/pane-shortcut.sh' --toggle-carousel --client-tty #{q:client_tty}"

# AI agent monitor keys
if [ "$agent_monitor_enabled" = "1" ]; then
  tmux bind-key -T revive "$agent_panel_key" run-shell -b \
    "$_E '$CURRENT_DIR/agent/agent-panel.sh' --toggle --client '#{client_name}'"
  tmux bind-key -T revive "$agent_jump_key" run-shell -b \
    "$_E '$CURRENT_DIR/agent/agent-jump.sh' '#{client_name}'"
  tmux bind-key -T revive "$agent_mark_key" run-shell -b \
    "$_E '$CURRENT_DIR/agent/agent-mark-pane.sh' '#{pane_id}'"
  tmux bind-key -T revive "$agent_unmark_key" run-shell -b \
    "$_E '$CURRENT_DIR/agent/agent-unmark-pane.sh' '#{pane_id}'"
fi

# Help menu — agent entries only appear when the monitor is enabled
_menu=(
  "Revive picker"        m "display-popup -E -w 80% -h 70% '$_E $CURRENT_DIR/pick.sh'"
  "Tree chooser"         t "choose-tree -Zw"
  "Browse snapshots"     b "display-popup -E -w 80% -h 70% '$_E $CURRENT_DIR/pick.sh --show-snapshots'"
  "Set session label"    l "run-shell '$_E $CURRENT_DIR/set-session-label.sh'"
  "Save"                 s "run-shell -b '$_E $CURRENT_DIR/save-state.sh --reason manage-mode'"
  "Restore latest"       R "run-shell -b '$_E $CURRENT_DIR/restore-state.sh --latest --yes'"
  "Pane shortcuts 0-9"   "" ""
  "Rotate shortcuts"     C "run-shell -b '$_E $CURRENT_DIR/pane-shortcut.sh --toggle-carousel --client-tty #{q:client_tty}'"
)
if [ "$agent_monitor_enabled" = "1" ]; then
  _menu+=(
    ""
    "AI agent panel"       "$agent_panel_key"  "run-shell -b '$_E $CURRENT_DIR/agent/agent-panel.sh --toggle --client #{client_name}'"
    "Jump to agent"        "$agent_jump_key"   "run-shell -b '$_E $CURRENT_DIR/agent/agent-jump.sh #{client_name}'"
    "Mark pane as agent"   "$agent_mark_key"   "run-shell -b '$_E $CURRENT_DIR/agent/agent-mark-pane.sh #{pane_id}'"
    "Unmark agent pane"    "$agent_unmark_key" "run-shell -b '$_E $CURRENT_DIR/agent/agent-unmark-pane.sh #{pane_id}'"
  )
fi
_menu+=(
  ""
  "Clear save lock"      x "run-shell -b '$_E $CURRENT_DIR/clear-save-lock.sh'"
  "Check for updates"    u "run-shell -b '$_E $CURRENT_DIR/check-updates.sh --interactive'"
  "Apply update"         U "run-shell -b '$_E $CURRENT_DIR/apply-updates.sh'"
  ""
  "Close"                q ""
)
tmux bind-key -T revive '?' display-menu -T "tmux-revive" "${_menu[@]}"
unset _menu

# ---------------------------------------------------------------------------
# Hooks
# ---------------------------------------------------------------------------

tmux set-hook -g client-attached \
  "run-shell -b '$_E \"$CURRENT_DIR/maybe-show-startup-popup.sh\" #{client_tty}'"

tmux set-hook -g after-new-session[0] \
  "run-shell '$CURRENT_DIR/fill-session-gap.sh #{q:session_id}'"

tmux set-hook -g after-new-session[1] \
  "run-shell -b '$_E \"$CURRENT_DIR/maybe-show-startup-popup.sh\" --context new-session --session-target #{q:session_id} --client-tty #{client_tty}'"

tmux set-hook -g client-detached \
  "run-shell -b '$_E \"$CURRENT_DIR/save-state.sh\" --auto --reason client-detached'"

tmux set-hook -g session-closed \
  "run-shell -b '$_E \"$CURRENT_DIR/save-state.sh\" --auto --reason session-closed'"

# ---------------------------------------------------------------------------
# Autosave timer
# ---------------------------------------------------------------------------

if [ "$autosave" = "on" ]; then
  # Resolve socket path now — #{socket_path} is a tmux format string and
  # won't be expanded inside a shell backgrounded with &.
  _resolved_socket="$(tmux display-message -p '#{socket_path}' 2>/dev/null || true)"
  "$CURRENT_DIR/autosave-timer-init.sh" "$_resolved_socket" &
fi

# ---------------------------------------------------------------------------
# Store plugin metadata for other tools to reference
# ---------------------------------------------------------------------------

tmux set-option -gq "@tmux-revive-script-dir" "$CURRENT_DIR"
tmux set-option -gq "@tmux-revive-data-dir" "$data_dir"
