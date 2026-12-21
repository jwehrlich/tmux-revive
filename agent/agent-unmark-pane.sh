#!/usr/bin/env bash
# Remove a pane's manual agent mark.
set -uo pipefail
AGENT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
source "$AGENT_DIR/agent-common.sh"

tmux_revive_agent_enabled || {
  tmux display-message "tmux-revive: set @tmux-revive-agent-monitor 'on' to use the agent monitor"
  exit 1
}

pane_id="${1:-}"
if [ -z "$pane_id" ]; then
  pane_id="$(tmux display-message -p '#{pane_id}' 2>/dev/null || printf '')"
fi

marks_path="$(tmux_revive_agent_marks_path)"
if [ ! -f "$marks_path" ] || [ "$(jq -r --arg pane "$pane_id" 'has($pane)' "$marks_path" 2>/dev/null)" != "true" ]; then
  tmux display-message "tmux-revive: $pane_id is not manually marked"
  exit 0
fi

if ! jq --arg pane "$pane_id" 'del(.[$pane])' "$marks_path" \
     | tmux_revive_write_json_file "$marks_path"; then
  tmux display-message "tmux-revive: could not write agent pane marks"
  exit 1
fi

tmux_revive_agent_log "unmarked $pane_id"
tmux display-message "tmux-revive: removed the agent mark from $pane_id"
