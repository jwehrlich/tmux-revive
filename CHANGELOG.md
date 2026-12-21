# tmux-revive Changelog

## 2026-12-21 — AI Agent Panel

### New Feature

- **AI agent panel** — a movable floating panel listing every Claude Code,
  Codex, OpenCode and GitHub Copilot CLI pane on the server, with the session
  list on the left and a live preview of the selected agent filling the rest.
  `Enter` talks to that agent in place, `Ctrl+Enter` (or `o`) opens its real
  pane. Opt-in via `@tmux-revive-agent-monitor 'on'`; needs python 3.9+ with
  `curses`, and the rest of the plugin is unaffected without it.
  - Manage-mode keys: `a` show/hide the panel, `A` jump to the agent needing
    attention, `M` mark the current pane as an agent pane, `d` unmark it.
  - Panel keys: `j`/`k` select, `/` filter, `PgUp`/`PgDn` preview history,
    `m` move/resize mode, `q` hide, `Q` stop. Mouse: wheel scrolls either
    side, click selects, double click opens.
- **Movable popup** — tmux cannot reposition an open popup, so the panel is a
  popup attached to a session, on its own tmux server, that holds the UI
  process. Moving closes
  and reopens the popup around that process, so selection, filter, scroll
  position and activity history all survive a move. Hiding keeps the process
  warm and stops it querying tmux, so reopening is instant and idling is free.
  The panel's position is remembered per tmux server.
- **Observed agent states** — `needs_input`, `error`, `exited`, `completed`,
  `running`, `idle`, `unknown`, inferred from screen text and output movement.
  Rows sort attention-first by default (`@tmux-revive-agent-sort`). A single
  sample cannot show movement, so one-shot callers take three samples rather
  than guessing.
- **Manual pane marks** — detection reads the pane's foreground process name,
  which wrappers and renamed binaries can hide, so a marked pane always appears
  whether or not it is recognised. Stored separately from pane metadata so the
  save/restore path is untouched.

### Behaviour

- `save-state.sh` skips the agent panel's session by name, so a session left
  by an earlier version is never snapshotted and never returns on restore.
- Agent state lives in `runtime/<socket>/agentmon/`, keyed per tmux server
  because tmux pane ids are only unique within one server.

### Privacy

- No terminal text, scrollback or prompt is persisted: `state.json` holds only
  derived state and tmux/process identity. Activity detection hashes pane
  contents with a per-run salt, so stored state cannot be used to test guesses
  about what a pane contained. Nothing leaves the machine.

### Interaction mode

- **`Enter` now talks to the agent from inside the panel.** Keys are forwarded
  to its pane and the output comes back in the preview, which polls at 0.12s
  while interacting. The client never switches, so the agent stays put and the
  list stays in view. `Ctrl-]` stops; everything else, including `Escape`,
  `Tab`, `Ctrl-C` and the arrows, is passed through.
- **`Ctrl+Enter` (or `o`) opens the agent's pane**, which is what `Enter` used
  to do. A terminal sends plain CR for the chord, so the panel's server asks
  tmux to report modified keys; the user's own tmux needs
  `set -s extended-keys always` for it to survive, and `o` does the same job
  without it. Mouse behaviour is unchanged -- a double click still opens the
  pane.

### Mouse support

- The wheel scrolls whichever side the pointer is over: the session list, or the
  selected agent's output history. The list's scroll position detaches from the
  selection while the wheel is used, so it can be scanned without changing the
  preview; keyboard navigation re-attaches it.
- A single click selects a session, a double click opens its pane. Click
  resolution is left to ncurses (`mouseinterval(250)`), because with
  `mouseinterval(0)` the second press of a rapid pair can be dropped before the
  application sees it. Works with tmux's own `mouse` option either on or off.

### Fixes (same day, from first real use)

- **`tmux a` opened the agent panel** — the UI session was a first-class session
  on the user's own server, and a target-less `attach-session` picks the most
  recently used session, so after opening the panel once a plain `tmux a` landed
  in it. tmux has no hidden sessions, so the panel now runs on its own tmux
  server: it no longer appears in `tmux ls` and cannot be attached by accident.
  The socket is kept next to tmux's own rather than in the runtime directory,
  because a unix socket path cannot exceed about 108 bytes.
- **The panel's server re-ran the whole plugin inside itself** — it was started
  without `-f`, so it read `~/.tmux.conf`, loaded the user's plugin manager and
  initialised tmux-revive *within the panel's own server*: 578 `tmux` exec calls
  per launch, an autosave timer every three minutes, a stream of snapshots
  containing no sessions, and the update checker, all against a server holding
  nothing but the UI. It now starts with `agent/panel.conf`, which also supplies
  `status off` and `prefix None`. A server started before that config existed is
  detected and restarted.

- **Claude Code was not detected** — the official installer runs
  `~/.local/share/claude/versions/<version>`, whose process name is the version
  number, started from a shell wrapper script. Neither process is named
  `claude`, so only Codex (which really is called `codex`) showed up. Detection
  now also matches a `<provider>/versions/` path component and treats shells as
  launchers, inspecting `argv[1]` as a script path.
- **`Enter` did not open the pane** — `switch-client` only changes the session,
  and the active window/pane belongs to that session, so selecting an agent in
  the session you were already in did nothing visible. Now followed by
  `select-window` and `select-pane`. The target client is also re-read from
  `panel.json` at switch time instead of being cached when the UI started.
- **The panel was not centred** — centring is now handed to tmux (`-x C -y C`)
  while the panel has not been moved, instead of computing it from
  `#{client_height}`, which has to account for the status line.
- **The panel could not be moved** — the direct keys were undiscoverable
  (lowercase `h`/`l` did nothing). Added move mode: `m`, then plain arrows or
  `hjkl` to move, `-`/`=` to resize, `0` to re-centre, `Enter`/`Esc` to leave.
- **The restore prompt opened over the panel** — attaching the popup's client
  fires `client-attached`, the same hook that offers to restore a session. The
  panel's own server has no hooks, which fixes this at the source.
- **The panel drew a status line inside the popup** — `set-option` and
  `show-options` reject tmux's `=` exact-match prefix (unlike `has-session`,
  `list-clients` and `attach`), so every `set-option -t "=_revive_agent_inbox"`
  failed with `no such session`. With the errors discarded this was silent: the
  panel inherited the global status line, which cost it a row of UI. `panel.conf`
  now sets it at server start-up, so the question does not arise.
- **A hidden panel kept working** — the UI rebuilt its entire frame four times a
  second and both poll loops asked tmux independently whether a client was
  attached (~169 invocations a minute), measured at 3.8% of a core while nothing
  was on screen. It now idles until a client comes back, and the attachment
  answer is cached for a second.

### Tests

- `tests/agentmon.bats` (16 tests, wired into CI) covering detection including
  the wrapper-script and versioned-install layouts, the fixtures in
  `tests/fixtures/agent-screens/`, state inference, jump priority, mark
  round-trip, popup geometry and clamping, tmux centring versus an explicitly
  moved panel, state-file privacy, mouse hit-testing, the panel never becoming a
  session on the user's server, the panel's server not reading the user's tmux
  config, the key mapping used to forward keystrokes to an agent, and Ctrl+Enter
  being recognised without swallowing a real Escape.
- **Neovim is pinned in CI and tested across versions** — the workflow used to
  install whatever `releases/latest` pointed at, which is how 0.13 broke the
  suite on an unrelated commit. Dependency setup moved to a composite action
  taking the Neovim tag, and a matrix job runs `tests/nvim.bats` plus the
  history-ignore case against 0.11.7, 0.12.7 and 0.13.0.
- **Dropped the nvim persistence-policy case** — it `dofile`d
  `nvim/lua/core/{options,autocmds}.lua`, which this repo does not ship, and
  asserted swapfile/undofile/undodir and save-on-`InsertLeave`. None of that is
  tmux-revive's: `send_to_nvim.lua` sets no such option and registers no such
  autocommand, so the case could only ever pass against the author's personal
  config and was skipped everywhere else.

## 2026-05-12 — Shortcut Carousel

### New Features

- **Shortcut carousel toggle** — `prefix m C` now starts and stops a
  rotating carousel across all live pane shortcuts, and the same action
  is available from the tmux-revive manage menu as **Rotate shortcuts**.
- **Shortcut slot 0 support** — pane shortcuts now cover `0–9` instead
  of `1–9`, including picker prompts, manage-mode bindings, and
  manifest restore.
- **Configurable carousel speed** — `@tmux-revive-shortcut-carousel-interval`
  controls the seconds between carousel rotations.


## 2026-04-20 — Pane Shortcuts

### New Feature

- **Pane shortcuts (1–9)** — assign numbered bookmarks to any pane via
  `Ctrl-g` in the picker. Jump to a bookmarked pane with `prefix m <N>`.
  Shortcuts are per-server and persist across save/restore. Stored as
  GUID + window/pane coordinates so they survive session renames and
  snapshot restores.

## 2026-03-22 — Phase 8: Hardening, Upstream Parity, and Robustness

Comprehensive audit and hardening pass comparing tmux-revive against
tmux-resurrect and tmux-continuum. All 40 items completed. Test suite
grew from 72 to 86 tests.

### Critical Bug Fixes

- **TOCTOU race on save lock** — `mkdir` is now used as the atomic
  test-and-set after stale lock removal; two processes can no longer
  both believe they hold the lock.
- **Unquoted heredoc in AWK** — fixed shell expansion inside AWK
  heredoc that could corrupt process-tree output.
- **jq failure corrupts session index** — all jq writes now go through
  atomic tmp+mv so a jq crash never leaves a truncated file.
- **EOF infinite loop in restore popup** — added explicit EOF guard to
  the read loop so a closed stdin no longer spins.
- **Silent queued auto-save failures** — queued saves now log errors
  instead of silently swallowing them.
- **pick.sh nested read bug** — fixed fd collision when pick.sh read
  from stdin inside a while-read loop.

### High-Impact Fixes

- **Zoom state save/restore** — window zoom flag is now saved and
  restored.
- **First-load save delay guard** — first autosave after server start
  is deferred by the full interval instead of firing immediately.
- **Restore pane_field type mismatch** — pane field lookups no longer
  fail silently on type mismatches.
- **Manifest validation before restore** — restore now validates
  manifest structure before acting.
- **jq dependency check** — state-common.sh exits early with a clear
  message if jq is not installed.
- **Window automatic-rename option** — restored windows disable
  automatic-rename so saved names stay stable.
- **Save mkdir error check** — save aborts cleanly if the snapshot
  directory cannot be created.
- **Pane count mismatch fallback** — when split-window fails, restore
  records fallbacks for all affected panes and continues.
- **Export/import error checks** — both scripts now validate inputs and
  report clear errors.

### New Features

- **Grouped session support** — tmux grouped sessions (created with
  `new-session -t`) are now saved and restored. Leaders restore
  normally; followers are deferred to a second pass and linked via
  `new-session -t <leader>`.
- **Multi-server auto-restore guard** — startup restore skips
  automatically when multiple tmux servers are detected, preventing
  duplicate restores.
- **Save-on-server-exit** — `session-closed` hook triggers an auto-save
  so the last session state is always captured.
- **Configurable restartable commands** — users can extend the
  auto-restart allowlist via the tmux option
  `@tmux-revive-restartable-commands`.
- **Status line style customization** — `@tmux-revive-status-style`
  lets users style the save/auto-save status indicator.
- **Process detection fallback** — when the AWK process-tree walker
  returns empty, save falls back to `pane_current_command`.
- **Boot/system integration** — new `system/` directory with
  launchd (macOS) and systemd (Linux) enable/disable scripts for
  auto-starting tmux on login.
- **Configurable save notice duration** —
  `@tmux-revive-save-notice-duration` controls how long the status
  bar indicator stays visible.

### Robustness Improvements

- **Hostname fallback** — `hostname -s` falls back to `hostname` then
  `'unknown'` for portability.
- **Hook log directory** — hook error logging now creates the log
  directory if it doesn't exist.
- **Halt file** — placing `~/.tmux_revive_no_restore` disables startup
  restore entirely.
- **Transient session collision re-check** — after killing a transient
  session during restore, the name is re-checked before reuse.
- **stat portability** — snapshot pruning uses `stat -c` with
  `stat -f` fallback for macOS/Linux compatibility.
- **mktemp error check** — start-restored-pane.sh validates mktemp
  succeeded.
- **cd failure warning** — restored panes warn about missing cwd
  instead of silently falling back.
- **bash profile fallback** — restored bash panes try `.bash_profile`
  when `.bashrc` doesn't exist.
- **tmux option as IPC** — autosave timestamp is cached in a tmux
  global option to avoid file I/O on every status tick.
- **`tmux_revive_get_global_option` empty fallback** — fixed a bug
  where `tmux show-option -gqv` returning empty (exit 0) for unset
  options prevented the default value from being used.
- **`autosave-tick.sh` local-outside-function** — removed invalid
  `local` declarations at script top level.

### Test Coverage

86 tests covering:

- Save/restore round-trips, idempotent restore, partial restore
- Grouped session save and restore
- Snapshot browser, saved-session chooser, Revive integration
- Retention policies (count, age, AND logic, boundary values)
- Autosave policy and status line notice timing
- Neovim snapshot/restore, persistence policy, unsupported metadata
- Export/import round-trip and error paths
- Hooks, stale lock recovery, lock contention
- Special characters in session names and pane titles
- Corrupted manifest handling, empty sessions manifest
- Pane split failure graceful degradation
- Startup prompt modes, dismiss/reappear, transient session replacement
- Bounded history capture, server flag isolation

### Research

- **Alternate screen capture** — investigated `capture-pane -a` for
  alternate screen content. tmux-resurrect doesn't use it either.
  Programs using the alternate screen (vim, less, man) are already
  handled by process-tree detection and restart-command strategy.
  No benefit to adding `-a`.

---

## 2026-03-20 — Intervention Plan and Revive Restore

Comprehensive code audit (claude-intervention.md) identifying 27
issues across 7 categories. 17 items implemented, remaining deferred
to Phase 8.

### Key Changes

- Fixed Revive picker socket-path propagation
- Removed dead scripts (show-command-preview.sh, replay-transcript.sh)
- Fixed start-restored-pane.sh env-arg fallback for non-zsh/non-bash
- Fixed save-state.sh orphan cleanup and save hang recovery
- Added configurable notice duration
- Initial restore support in Revive (saved-session rows with resume)

---

## 2026-03-20 — Initial Restore in Revive

- Revive fuzzy picker now shows saved sessions from the latest
  snapshot alongside live sessions
- Saved rows trigger resume-session flow
- Current session sorts first, then other live sessions, then saved

---

## 2026-03-17 — Core Restore Stack (Phases 1–9)

Full implementation of the tmux session save/restore system built
from scratch, informed by tmux-resurrect and tmux-continuum but using
a structured JSON snapshot format.

### Phase 1–2: Foundation

- JSON-based snapshot format with sessions, windows, panes, layout
- Durable session GUIDs for reliable restore targeting
- Save and restore scripts with atomic file writes

### Phase 3: Shell History and Pane Context

- Bounded pane transcript capture (last 500 lines)
- Restored zsh/bash panes load shared shell history

### Phase 4: Command Restore

- Process-tree walking to detect running commands
- Conservative auto-restart allowlist (tail, make, npm, cargo, etc.)
- Unapproved commands preloaded at prompt, never auto-executed

### Phase 5: Neovim Integration

- Neovim session state snapshot (tabs, windows, cursor, cwd)
- Restore relaunches nvim with saved file-backed session state
- Integration with send_to_nvim.lua

### Phase 6: Startup and Profiles

- Startup restore modes: prompt, auto, off
- Named restore profiles (safe, all) with JSON config
- Profile precedence: CLI flags > profile > tmux options > defaults

### Phase 7: Snapshot Management

- Snapshot browser with fzf preview
- Saved-session chooser with rich metadata
- Export/import as portable tar.gz bundles
- Session archiving (hide from default views)
- Retention policies (count + age limits per snapshot class)

### Phase 8: Autosave

- Autosave via tmux status-line tick
- Configurable interval (`@tmux-revive-autosave-interval`)
- Status bar indicator with spinner during save

### Phase 9: Interactive Restore UX

- Restore preview plan (dry-run summary)
- Post-restore report popup with health warnings
- Startup prompt with attach/no-attach/choose/preview actions
- New-session prompt replaces transient sessions on attach

### Test Suite

72 tests covering the full restore stack, Neovim integration,
hooks, lock recovery, and interactive flows.

---

## 2026-03-10 — Revive

- Initial Revive fuzzy session picker
- tmux choose-tree integration
- Manage mode key table (prefix + m)
