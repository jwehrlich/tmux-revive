#!/usr/bin/env bash
# Refresh the per-server agent state.json without opening any UI.
set -uo pipefail
AGENT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
source "$AGENT_DIR/agent-common.sh"

tmux_revive_agent_enabled || exit 0
tmux_revive_agent_inbox --scan "$@"
