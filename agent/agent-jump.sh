#!/usr/bin/env bash
# Switch straight to the agent most in need of attention.
#
# Priority (see docs/agent-monitor-spec.md): needs_input > error > exited >
# completed > idle > running > unknown, oldest activity first within a band.
set -uo pipefail
AGENT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
source "$AGENT_DIR/agent-common.sh"

tmux_revive_agent_require_enabled || exit 1

client="${1:-}"
args=()
[ -n "$client" ] && args=(--client "$client")

if ! output="$(tmux_revive_agent_inbox --jump "${args[@]}" 2>&1)"; then
  case "$output" in
    *'no agent panes found'*)
      tmux_revive_agent_message "no AI agent panes found" ;;
    *)
      tmux_revive_agent_message "${output#agent-inbox: }"
      tmux_revive_agent_log "jump failed: $output" ;;
  esac
  exit 1
fi
