#!/usr/bin/env bash
# Mark a pane as an agent pane.
#
# Process detection is heuristic: agents started through node/npx/bun wrappers
# or renamed binaries can be missed entirely.  A manual mark always wins, so
# this is the reliability backstop for the whole monitor.
set -uo pipefail
AGENT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
source "$AGENT_DIR/agent-common.sh"

tmux_revive_agent_require_enabled || exit 1

pane_id="$(tmux_revive_resolve_pane_id "${1:-}")"
label="${2:-}"
if ! tmux_revive_agent_pane_exists "$pane_id"; then
  tmux_revive_agent_message "no such pane to mark"
  exit 1
fi

tool="$(tmux display-message -p -t "$pane_id" '#{pane_current_command}' 2>/dev/null || printf 'generic')"

if ! tmux_revive_agent_read_marks \
  | jq --arg pane "$pane_id" \
       --arg tool "${tool:-generic}" \
       --arg label "$label" \
       --argjson now "$(date +%s)" \
       '.[$pane] = {tool: $tool, label: $label, manual: true, created_at: $now}' \
  | tmux_revive_agent_write_marks; then
  tmux_revive_agent_message "could not write agent pane marks"
  exit 1
fi

tmux_revive_agent_log "marked $pane_id as agent pane (${tool:-generic})"
tmux_revive_agent_message "marked $pane_id as an AI agent pane"
