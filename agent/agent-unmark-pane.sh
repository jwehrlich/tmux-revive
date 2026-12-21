#!/usr/bin/env bash
# Remove a pane's manual agent mark.
set -uo pipefail
AGENT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
source "$AGENT_DIR/agent-common.sh"

tmux_revive_agent_require_enabled || exit 1

pane_id="$(tmux_revive_resolve_pane_id "${1:-}")"

if [ "$(tmux_revive_agent_read_marks | jq -r --arg pane "$pane_id" 'has($pane)')" != "true" ]; then
  tmux_revive_agent_message "$pane_id is not manually marked"
  exit 0
fi

if ! tmux_revive_agent_read_marks \
  | jq --arg pane "$pane_id" 'del(.[$pane])' \
  | tmux_revive_agent_write_marks; then
  tmux_revive_agent_message "could not write agent pane marks"
  exit 1
fi

tmux_revive_agent_log "unmarked $pane_id"
tmux_revive_agent_message "removed the agent mark from $pane_id"
