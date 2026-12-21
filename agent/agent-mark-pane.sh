#!/usr/bin/env bash
# Mark a pane as an agent pane.
#
# Process detection is heuristic: agents started through node/npx/bun wrappers
# or renamed binaries can be missed entirely.  A manual mark always wins, so
# this is the reliability backstop for the whole monitor.
set -uo pipefail
AGENT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
source "$AGENT_DIR/agent-common.sh"

tmux_revive_agent_enabled || {
  tmux display-message "tmux-revive: set @tmux-revive-agent-monitor 'on' to use the agent monitor"
  exit 1
}

pane_id="${1:-}"
label="${2:-}"
if [ -z "$pane_id" ]; then
  pane_id="$(tmux display-message -p '#{pane_id}' 2>/dev/null || printf '')"
fi
if ! tmux_revive_agent_pane_exists "$pane_id"; then
  tmux display-message "tmux-revive: no such pane to mark"
  exit 1
fi

marks_path="$(tmux_revive_agent_marks_path)"
mkdir -p "$(dirname "$marks_path")"
[ -f "$marks_path" ] || printf '{}\n' >"$marks_path"

tool="$(tmux display-message -p -t "$pane_id" '#{pane_current_command}' 2>/dev/null || printf 'generic')"

if ! jq --arg pane "$pane_id" \
        --arg tool "${tool:-generic}" \
        --arg label "$label" \
        --argjson now "$(date +%s)" \
        '.[$pane] = {tool: $tool, label: $label, manual: true, created_at: $now}' \
        "$marks_path" | tmux_revive_write_json_file "$marks_path"; then
  tmux display-message "tmux-revive: could not write agent pane marks"
  exit 1
fi

tmux_revive_agent_log "marked $pane_id as agent pane (${tool:-generic})"
tmux display-message "tmux-revive: marked $pane_id as an AI agent pane"
