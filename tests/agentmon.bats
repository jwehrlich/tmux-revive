setup() {
  load test_helper/common-setup
  load test_helper/assertions
  load test_helper/fake-wrappers
  _common_setup
  _setup_case

  agent_dir="$tmux_revive_dir/agent"
  agent_panel="$agent_dir/agent-panel.sh"
  agent_jump="$agent_dir/agent-jump.sh"
  agent_mark="$agent_dir/agent-mark-pane.sh"
  agent_unmark="$agent_dir/agent-unmark-pane.sh"
  agent_scan="$agent_dir/agent-scan.sh"
  agent_inbox="$agent_dir/agent-inbox.py"
  fixtures="$tmux_revive_dir/tests/fixtures/agent-screens"
}

teardown() {
  # The panel runs on its own tmux server, which _teardown_case knows nothing
  # about.  Left running, its UI process keeps bats' output pipe open and the
  # run never finishes.
  local psock
  psock="$(_panel_socket 2>/dev/null || printf '')"
  if [ -n "$psock" ]; then
    "$real_tmux" -S "$psock" kill-server >/dev/null 2>&1 || true
    rm -f "$psock" 2>/dev/null || true
  fi
  "$real_tmux" -L "$socket_name" kill-session -t "=_revive_agent_inbox" >/dev/null 2>&1 || true
  _teardown_case
}

# Where the panel's own server lives, asked of the code that decides it.
_panel_socket() {
  bash -c "source '$tmux_revive_dir/agent/agent-common.sh'; \
    tmux_revive_agent_panel_socket"
}

# Run a tmux command against the panel's own server.
_panel_tmux() {
  "$real_tmux" -S "$(_panel_socket)" "$@"
}

# Resolve the per-server agentmon runtime directory the scripts will use.
_agentmon_dir() {
  TMUX_REVIVE_STATE_ROOT="$TMUX_REVIVE_STATE_ROOT" bash -c \
    "source '$tmux_revive_dir/agent/agent-common.sh'; tmux_revive_agent_runtime_dir"
}

_require_python() {
  command -v python3 >/dev/null 2>&1 || skip "python3 is not installed"
}

# Start a pane whose process name matches an agent CLI.  `exec -a` is not
# enough: ps reports the executable name, so a symlink is required.
_start_fake_agent() {
  local name="$1" window="$2" text="${3:-ready}"
  ln -sf "$(readlink -f "$(command -v python3)")" "$case_root/bin/$name"
  tmux new-window -t work -n "$window" \
    "$case_root/bin/$name -c 'import time,sys; sys.stdout.write(\"$text\\n\"); sys.stdout.flush(); time.sleep(600)'"
}

@test "agent monitor is off unless enabled" {
  tmux new-session -d -s work
  run "$agent_panel" --open --client "%dummy"
  [ "$status" -ne 0 ]
  assert_contains "$(cat "$TMUX_TEST_COMMAND_LOG")" "@tmux-revive-agent-monitor" \
    "panel tells the user how to enable it"
  [ ! -d "$(_agentmon_dir)" ] || [ -z "$(ls -A "$(_agentmon_dir)" 2>/dev/null)" ]
}

@test "state inference matches the screen fixtures" {
  _require_python
  run python3 - "$agent_inbox" "$fixtures" <<'PY'
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location('agent_inbox', sys.argv[1])
m = importlib.util.module_from_spec(spec)
sys.modules['agent_inbox'] = m
spec.loader.exec_module(m)
screens = pathlib.Path(sys.argv[2])
# (fixture, quiet result, busy result)
cases = [
    ('claude-needs-input.txt', 'needs_input', 'needs_input'),
    ('copilot-error.txt', 'error', 'error'),
    ('opencode-completed.txt', 'completed', 'running'),
    ('codex-running.txt', 'idle', 'running'),
    ('quiet-shell.txt', 'idle', 'running'),
]
for name, quiet, busy in cases:
    text = (screens / name).read_text()
    got_quiet = m.infer_state(text, False, 120.0, True, True, 3)
    got_busy = m.infer_state(text, True, 1.0, True, True, 3)
    assert got_quiet == quiet, f'{name} quiet: expected {quiet}, got {got_quiet}'
    assert got_busy == busy, f'{name} busy: expected {busy}, got {got_busy}'
# A single sample cannot show movement, and a marked pane with no agent
# process is not evidence of anything.
assert m.infer_state('nothing notable', False, 0.0, False, True, 1) == 'unknown'
assert m.infer_state('nothing notable', False, 99.0, True, False, 3) == 'unknown'
print('ok')
PY
  [ "$status" -eq 0 ] || fail "inference mismatch: $output"
  assert_contains "$output" "ok" "fixtures classified as expected"
}

@test "jump priority puts attention first" {
  _require_python
  run python3 - "$agent_inbox" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location('agent_inbox', sys.argv[1])
m = importlib.util.module_from_spec(spec)
sys.modules['agent_inbox'] = m
spec.loader.exec_module(m)
order = sorted(m.STATE_PRIORITY, key=m.STATE_PRIORITY.get)
expected = ['needs_input', 'error', 'exited', 'completed', 'idle', 'running', 'unknown']
assert order == expected, order

def pane(pane_id, state, activity):
    return m.Pane(f'$0', '@0', pane_id, 1, False, '', 'claude', 's', 'w', '0', '0',
                  '/tmp', '/dev/pts/0', '', 'Claude Code', 2, state, False, '', activity)

rows = m.sort_rows([pane('%1', 'running', 10.0), pane('%2', 'needs_input', 50.0),
                    pane('%3', 'error', 5.0), pane('%4', 'needs_input', 20.0)])
assert [r.pane_id for r in rows] == ['%4', '%2', '%3', '%1'], [r.pane_id for r in rows]
print('ok')
PY
  [ "$status" -eq 0 ] || fail "priority mismatch: $output"
}

@test "detects agent panes and ignores plain shells" {
  _require_python
  tmux new-session -d -s work
  tmux set-option -g @tmux-revive-agent-monitor on
  _start_fake_agent claude agentwin
  _start_fake_agent opencode ocwin
  tmux new-window -t work -n plainwin
  sleep 1

  run python3 "$agent_inbox" --runtime-dir "$(_agentmon_dir)" --list
  [ "$status" -eq 0 ] || fail "list failed: $output"

  local providers windows
  providers="$(printf '%s' "$output" | jq -r '[.[].provider] | sort | join(",")')"
  windows="$(printf '%s' "$output" | jq -r '[.[].window] | sort | join(",")')"
  assert_eq "Claude Code,OpenCode" "$providers" "both agent CLIs detected"
  assert_not_contains "$windows" "plainwin" "a plain shell is not an agent"
}

@test "scan writes per-server state with no screen text" {
  _require_python
  tmux new-session -d -s work
  tmux set-option -g @tmux-revive-agent-monitor on
  _start_fake_agent claude agentwin "Do you want to proceed? (y/n)"
  sleep 1

  run "$agent_scan"
  [ "$status" -eq 0 ] || fail "scan failed: $output"

  local state_path
  state_path="$(_agentmon_dir)/state.json"
  [ -f "$state_path" ] || fail "state.json was not written to the per-server runtime dir"
  assert_eq "needs_input" "$(jq -r '.agents[0].state' "$state_path")" \
    "an approval prompt is reported as needs_input"
  assert_eq "1" "$(jq -r '.version' "$state_path")" "state document is versioned"
  # Screen text must never be persisted.
  assert_not_contains "$(cat "$state_path")" "Do you want to" \
    "captured screen text is not stored"
}

@test "manual marks round-trip and surface unrecognised panes" {
  _require_python
  tmux new-session -d -s work
  tmux set-option -g @tmux-revive-agent-monitor on
  tmux new-window -t work -n plainwin
  local pane_id marks
  pane_id="$(tmux display-message -p -t work:plainwin '#{pane_id}')"
  marks="$(_agentmon_dir)/agent-pane-marks.json"

  run "$agent_mark" "$pane_id"
  [ "$status" -eq 0 ] || fail "mark failed: $output"
  assert_eq "true" "$(jq -r --arg p "$pane_id" '.[$p].manual' "$marks")" "mark recorded"

  run python3 "$agent_inbox" --runtime-dir "$(_agentmon_dir)" --list
  assert_contains "$output" "$pane_id" "marked pane appears even without detection"
  assert_eq "true" "$(printf '%s' "$output" | jq -r --arg p "$pane_id" \
    'map(select(.pane_id == $p)) | .[0].manual_mark')" "marked pane is flagged"

  run "$agent_unmark" "$pane_id"
  [ "$status" -eq 0 ] || fail "unmark failed: $output"
  assert_eq "false" "$(jq -r --arg p "$pane_id" 'has($p)' "$marks")" "mark removed"

  run python3 "$agent_inbox" --runtime-dir "$(_agentmon_dir)" --list
  assert_not_contains "$output" "$pane_id" "unmarked pane disappears again"
}

@test "panel opens a popup sized and placed from the options" {
  tmux new-session -d -s work -x 200 -y 60
  tmux set-option -g @tmux-revive-agent-monitor on
  tmux set-option -g @tmux-revive-agent-panel-width 120
  tmux set-option -g @tmux-revive-agent-panel-height 30
  tmux set-option -g @tmux-revive-agent-panel-x 3
  tmux set-option -g @tmux-revive-agent-panel-y 4

  run "$agent_panel" --open --client fake-client
  local popup
  popup="$(cat "$TMUX_TEST_DISPLAY_POPUP_LOG" 2>/dev/null || printf '')"
  assert_contains "$popup" "-w 120" "popup uses the configured width"
  assert_contains "$popup" "-h 30" "popup uses the configured height"
  assert_contains "$popup" "-x 3" "popup uses the configured x"
  assert_contains "$popup" "-y 4" "popup uses the configured y"
  assert_contains "$popup" "attach -t =_revive_agent_inbox" \
    "popup attaches to the hidden panel session rather than rerunning the UI"
}

@test "panel geometry is clamped to the terminal and to a usable minimum" {
  tmux new-session -d -s work -x 200 -y 60
  tmux set-option -g @tmux-revive-agent-monitor on
  tmux set-option -g @tmux-revive-agent-panel-width 10
  tmux set-option -g @tmux-revive-agent-panel-height 2
  tmux set-option -g @tmux-revive-agent-panel-x 9999
  tmux set-option -g @tmux-revive-agent-panel-y 9999

  run "$agent_panel" --open --client fake-client
  local panel_json w h x y
  panel_json="$(_agentmon_dir)/panel.json"
  [ -f "$panel_json" ] || fail "panel.json was not written"
  w="$(jq -r '.w' "$panel_json")"; h="$(jq -r '.h' "$panel_json")"
  x="$(jq -r '.x' "$panel_json")"; y="$(jq -r '.y' "$panel_json")"
  [ "$w" -ge 57 ] || fail "width $w is below the usable minimum"
  [ "$h" -ge 16 ] || fail "height $h is below the usable minimum"
  [ $(( x + w )) -le 200 ] || fail "panel runs off the right edge ($x + $w)"
  [ $(( y + h )) -le 60 ] || fail "panel runs off the bottom edge ($y + $h)"
  [ "$x" -ge 0 ] && [ "$y" -ge 0 ] || fail "panel placed at a negative offset"
}

@test "snapshots exclude the hidden agent panel session" {
  tmux new-session -d -s work
  tmux set-option -g @tmux-revive-agent-monitor on
  tmux new-session -d -s _revive_agent_inbox

  run "$save_state" --reason test
  [ "$status" -eq 0 ] || fail "save failed: $output"

  local manifest names
  manifest="$(find "$TMUX_REVIVE_STATE_ROOT/snapshots" -name manifest.json | head -n 1)"
  [ -n "$manifest" ] || fail "no manifest was written"
  names="$(jq -r '[.sessions[].tmux_session_name] | join(",")' "$manifest")"
  assert_contains "$names" "work" "real sessions are still saved"
  assert_not_contains "$names" "_revive_agent_inbox" \
    "the panel's hidden session is not snapshotted"
}

@test "detects wrapper scripts and versioned native installs" {
  _require_python
  run python3 - "$agent_inbox" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location('agent_inbox', sys.argv[1])
m = importlib.util.module_from_spec(spec)
sys.modules['agent_inbox'] = m
spec.loader.exec_module(m)
P = m.Process
# (comm, args, expected provider).  The native installer runs a binary named
# after its version, and the shipped launcher is a shell wrapper script, so
# neither process is called "claude" anywhere.
cases = [
    ('bash', 'bash /home/u/.local/safe-bin/claude -r', 'Claude Code'),
    ('2.1.274', '/home/u/.local/share/claude/versions/2.1.274 -r', 'Claude Code'),
    ('node', 'node /usr/lib/node_modules/@anthropic-ai/claude-code/cli.js', 'Claude Code'),
    ('codex', 'codex', 'Codex'),
    ('opencode', '/usr/local/bin/opencode', 'OpenCode'),
    ('gh', 'gh copilot explain', 'Copilot'),
    # Negatives: a shell, a prompt mentioning an agent, a project directory
    # that happens to share a name, and a file name that does.
    ('zsh', 'zsh', ''),
    ('bash', 'bash -c "echo claude"', ''),
    ('python3', '/home/u/src/codex/tool.py', ''),
    ('nvim', '/usr/bin/nvim notes-about-claude.md', ''),
]
for comm, args, want in cases:
    got = m.provider_for(P(1, 0, 1, 1, 'pts/1', comm, args))
    assert got == want, f'{comm} {args!r}: expected {want!r}, got {got!r}'
print('ok')
PY
  [ "$status" -eq 0 ] || fail "detection mismatch: $output"
}

@test "panel is centred by tmux when it has not been moved" {
  tmux new-session -d -s work -x 200 -y 60
  tmux set-option -g @tmux-revive-agent-monitor on
  tmux set-option -g @tmux-revive-agent-panel-x C
  tmux set-option -g @tmux-revive-agent-panel-y C

  run "$agent_panel" --open --client fake-client
  local popup
  popup="$(cat "$TMUX_TEST_DISPLAY_POPUP_LOG" 2>/dev/null || printf '')"
  # Centring is handed to tmux rather than computed, so the status line cannot
  # throw the vertical position off.
  assert_contains "$popup" "-x C" "tmux centres the panel horizontally"
  assert_contains "$popup" "-y C" "tmux centres the panel vertically"
  assert_eq "true" "$(jq -r '.centered' "$(_agentmon_dir)/panel.json")" \
    "panel is recorded as centred"
}

@test "moving the panel gives it an explicit position" {
  tmux new-session -d -s work -x 200 -y 60
  tmux set-option -g @tmux-revive-agent-monitor on

  "$agent_panel" --open --client fake-client >/dev/null 2>&1 || true
  : >"$TMUX_TEST_DISPLAY_POPUP_LOG"
  run "$agent_panel" --nudge 6 3 --client fake-client

  local panel_json popup
  panel_json="$(_agentmon_dir)/panel.json"
  popup="$(cat "$TMUX_TEST_DISPLAY_POPUP_LOG" 2>/dev/null || printf '')"
  assert_eq "false" "$(jq -r '.centered' "$panel_json")" \
    "a moved panel is no longer centred"
  assert_not_contains "$popup" "-x C" "a moved panel is placed by coordinate"
}

@test "the restore prompt does not open on the agent panel's client" {
  tmux new-session -d -s work
  tmux set-option -g @tmux-revive-agent-monitor on
  tmux new-session -d -s _revive_agent_inbox
  # Pretend the attaching client belongs to the panel session, which is what
  # the popup's own attach looks like to the client-attached hook.
  cat >"$case_root/bin/tmux" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "display-message" ] && [ "\${4:-}" = "panel-client" ]; then
  printf '_revive_agent_inbox\n'
  exit 0
fi
exec "$real_tmux" -f /dev/null -L "$socket_name" "\$@"
EOF
  chmod +x "$case_root/bin/tmux"

  run "$startup_restore" panel-client
  [ "$status" -eq 0 ] || fail "startup check failed: $output"
  [ ! -s "$TMUX_TEST_DISPLAY_POPUP_LOG" ] || \
    fail "restore prompt opened over the agent panel: $(cat "$TMUX_TEST_DISPLAY_POPUP_LOG")"
}

@test "the panel session carries no status line of its own" {
  tmux new-session -d -s work -x 200 -y 60
  tmux set-option -g status on
  tmux set-option -g @tmux-revive-agent-monitor on

  run "$agent_panel" --open --client fake-client

  # Session options must be targeted by session id: set-option and show-options
  # reject tmux's "=" exact-match prefix, so "=name" fails with "no such
  # session".  When that failure was discarded the panel kept the global status
  # line inside the popup and lost a row of the UI to it.
  local sid
  sid="$(_panel_tmux list-sessions -F '#{session_id} #{session_name}' \
    | awk '$2 == "_revive_agent_inbox" { print $1 }')"
  [ -n "$sid" ] || fail "the hidden panel session was not created"

  assert_eq "off" "$(_panel_tmux show-options -t "$sid" -v status)" \
    "the panel hides the status line even though the global default is on"
  assert_eq "None" "$(_panel_tmux show-options -t "$sid" -v prefix)" \
    "keys typed in the panel reach the UI rather than tmux"
}

@test "the panel never becomes a session on the user's server" {
  tmux new-session -d -s work -x 200 -y 60
  tmux set-option -g @tmux-revive-agent-monitor on

  run "$agent_panel" --open --client fake-client

  # A target-less `tmux attach` picks the most recently used session, so a
  # panel session on the user's own server would be what `tmux a` lands on.
  local sessions
  sessions="$(tmux list-sessions -F '#{session_name}' | tr '\n' ' ')"
  assert_contains "$sessions" "work" "the user's own session is still there"
  assert_not_contains "$sessions" "_revive_agent_inbox" \
    "the panel session is not on the user's server"

  # It does exist, on its own server.
  assert_contains "$(_panel_tmux list-sessions -F '#{session_name}')" \
    "_revive_agent_inbox" "the panel session runs on its own server"

  # And the socket has to fit in sockaddr_un, whatever the data directory is.
  local psock
  psock="$(_panel_socket)"
  [ "${#psock}" -le 100 ] || fail "panel socket path is too long: ${#psock}"
}

@test "a panel session left on the user's server by an older version is removed" {
  tmux new-session -d -s work -x 200 -y 60
  tmux set-option -g @tmux-revive-agent-monitor on
  # Older versions put the UI on the user's own server.  Imitate one, including
  # the command it ran, since that is how it is told apart from a user session
  # that merely shares the name.
  tmux new-session -d -s _revive_agent_inbox "sh -c 'echo agent-inbox.py; sleep 60'"

  run "$agent_panel" --open --client fake-client

  assert_not_contains "$(tmux list-sessions -F '#{session_name}' | tr '\n' ' ')" \
    "_revive_agent_inbox" "the stale same-server session is cleaned up"
}

@test "a user session that merely shares the panel name is left alone" {
  tmux new-session -d -s work -x 200 -y 60
  tmux set-option -g @tmux-revive-agent-monitor on
  tmux new-session -d -s _revive_agent_inbox

  run "$agent_panel" --open --client fake-client

  assert_contains "$(tmux list-sessions -F '#{session_name}' | tr '\n' ' ')" \
    "_revive_agent_inbox" "a session that is not our UI is not killed"
}

@test "mouse hit-testing maps screen rows to sidebar entries" {
  _require_python
  run python3 - "$agent_inbox" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location('agent_inbox', sys.argv[1])
m = importlib.util.module_from_spec(spec)
sys.modules['agent_inbox'] = m
spec.loader.exec_module(m)
# Rows start at SIDEBAR_FIRST_ROW and are SIDEBAR_ROW_HEIGHT lines apart; the
# drawing loop and the click handler share those constants.
assert m.SIDEBAR_FIRST_ROW == 3 and m.SIDEBAR_ROW_HEIGHT == 4
for y in range(3, 7):
    assert m.row_at(y, 0) == 0, y
for y in range(7, 11):
    assert m.row_at(y, 0) == 1, y
# Anything above the first row is not a row at all.
for y in (0, 1, 2):
    assert m.row_at(y, 0) == -1, y
# A scrolled list offsets every hit by the same amount.
assert m.row_at(3, 5) == 5
assert m.row_at(11, 2) == 4
# Every drawn row must hit-test back to itself.
for top in (0, 3, 17):
    for i in range(top, top + 6):
        y = m.SIDEBAR_FIRST_ROW + (i - top) * m.SIDEBAR_ROW_HEIGHT
        assert m.row_at(y, top) == i, (top, i, y)
print('ok')
PY
  [ "$status" -eq 0 ] || fail "hit-testing mismatch: $output"
}
