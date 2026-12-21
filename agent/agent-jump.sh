#!/usr/bin/env bash
# Switch straight to the agent most in need of attention.
#
# Priority (see docs/agent-monitor-spec.md): needs_input > error > exited >
# completed > idle > running > unknown, oldest activity first within a band.
set -uo pipefail
AGENT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
source "$AGENT_DIR/agent-common.sh"

tmux_revive_agent_enabled || {
  tmux display-message "tmux-revive: set @tmux-revive-agent-monitor 'on' to use the agent monitor"
  exit 1
}

client="${1:-}"
args=()
[ -n "$client" ] && args=(--client "$client")

if ! output="$(tmux_revive_agent_inbox --jump "${args[@]}" 2>&1)"; then
  case "$output" in
    *'no agent panes found'*)
      tmux display-message "tmux-revive: no AI agent panes found" ;;
    *)
      tmux display-message "tmux-revive: ${output#agent-inbox: }"
      tmux_revive_agent_log "jump failed: $output" ;;
  esac
  exit 1
fi
