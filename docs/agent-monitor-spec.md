# tmux-revive AI Agent Monitor — Spec, Review & MVP Plan

Status: MVP built. Floating split-view panel, detection, state inference,
manual marks, jump-to-attention and snapshot exclusion are implemented and
tested (`tests/agentmon.bats`).
Last updated: 2026-12-21.

This document is the working spec. It folds together the original design, a
critical review against the actual `tmux-revive` codebase, and the locked MVP
decisions. Where the original design and the code conflict, the code wins and
this document records the correction.

---

## 1. Purpose

Add an optional AI-agent monitoring subsystem to `tmux-revive`.

Monitor AI coding agents running inside tmux panes, detect when they need
attention, and provide fast navigation to those panes from tmux-revive's
existing manage-mode workflow.

Supported initial agents:

```
Claude Code
OpenAI Codex CLI
OpenCode / opencode
GitHub Copilot CLI
```

The interface is a **movable floating panel**: a sidebar of agent sessions on
the left, a live preview of the selected pane filling the rest, in the style of
a chat client. It is fully tmux-native and integrated into `tmux-revive`.

This is an observability + navigation layer for AI-agent panes. It is NOT a new
multiplexer, NOT a replacement for tmux-revive, NOT an agent launcher.

Most important rule: **do not blindly restart AI agents during restore.** Agent
sessions are interactive, stateful, and depend on transient terminal/auth/model
state. Auto-restart would be unsafe and conflicts with tmux-revive's
conservative restore model.

---

## 2. Terminology

- **Agent pane** — a normal tmux pane running an AI agent (`claude`, `codex`,
  `opencode`, `gh copilot`). Auto-detected, manually marked, or restored as
  historical metadata.
- **Agent panel** — the floating split-view UI: a popup attached to a hidden
  session that runs the UI process (§6a). Launched from manage mode; Enter on a
  row switches to that agent's pane. This is the MVP interface.
- **Panel session** — the session hosting the panel process, on its own tmux
  server (§6a). Not an agent pane, and invisible to the user's server.
- **Agent monitor pane** — a dedicated *ordinary* pane showing the dashboard,
  for users who want it docked rather than floating. Deferred (§14, M3). Pane
  title `tmux-revive-agent-monitor`.
- **Live pane identity** — for navigation use `tmux_session_id`,
  `tmux_window_id`, `tmux_pane_id`; final switch uses `tmux_pane_id` (e.g. `%12`).
  Reliable only inside the currently running tmux server.
- **Restore identity** — pane IDs do NOT survive restore. For snapshot metadata
  store restore-stable context: `session_guid`, `session_name`, `window_index`,
  `window_name`, `pane_index`, `cwd`, `repo_root`, `git_branch`.

---

## 3. Grounding — what the repo actually provides

Verified against the codebase. Reuse these; do not reinvent.

| Design assumption | Reality in repo | Consequence |
|---|---|---|
| `runtime/agentmon/` (flat) | Runtime is per-socket: `tmux_revive_runtime_dir()` -> `runtime/<socket_key>/` | **Corrected** — use `runtime/<socket_key>/agentmon/` (see §4, review A) |
| jq may be missing; fail gracefully | `lib/state-common.sh:34` hard-exits if jq absent | jq is always present once state-common is sourced; drop jq-missing handling |
| fzf is a new-ish dependency | Already used by `pick.sh`, `choose-*.sh`; helper `tmux_revive_fzf_colors` | The panel is not fzf (§6a), but it reuses that helper's Tokyo Night palette so it looks like the rest of the plugin |
| Must write a process-tree walker | `tmux_revive_process_table` + `tmux_revive_capture_running_command` already walk pane_pid -> descendants and return deepest `args` | Reuse for detection |
| Must write idle-shell check for `m G` | `tmux_revive_command_is_shell` exists (`zsh\|bash\|sh\|fish`) | Reuse verbatim |
| Snapshot integration needs core edits | Post-save path already exports `TMUX_REVIVE_HOOK_SNAPSHOT_DIR` (`save-state.sh:267`) | Snapshot annotation is low-risk; see review B |
| Help lives in a file | Help is an inline `display-menu` in `revive.tmux:118-130` | Update that block + README |
| Manage keys `a A g G M d` may collide | Used set is `m t r b l s R q Escape x u U C 0-9 ?` — no collision | Keys are free; `d` (not `U`) for unmark is correct |

Reusable helpers (all in `lib/state-common.sh`):
`tmux_revive_runtime_dir`, `tmux_revive_socket_key`, `tmux_revive_process_table`,
`tmux_revive_capture_running_command`, `tmux_revive_command_is_shell`,
`tmux_revive_write_json_file`, `tmux_revive_read_json_string`,
`tmux_revive_read_json_bool`, `tmux_revive_write_runtime_value`,
`tmux_revive_read_runtime_value`, `tmux_revive_fzf_colors`.

---

## 4. Critical review of the original design

### A. Runtime path was wrong — must be per-server (BLOCKING) — FIXED
Original: `runtime/agentmon/state.json`. Agent state is keyed by `tmux_pane_id`
(`%12`), which is unique only **within one tmux server**. Two servers (different
sockets) reuse `%12` for different panes. A flat path corrupts across servers and
can jump to the wrong pane.

**Fix:** store under `$(tmux_revive_runtime_dir)/agentmon/` =
`runtime/<socket_key>/agentmon/`. Matches every other runtime file in the repo.
Non-negotiable.

### B. Snapshot annotation must not steal the post-save hook slot
The repo exposes exactly one post-save hook option
(`tmux_revive_post_save_hook_option`). Wiring agentmon as that hook would hijack
the user's own hook. **Fix:** add a direct, gated call inside `save-state.sh`
(~3 lines, guarded by `@tmux-revive-agent-monitor=on`) rather than consuming the
hook. Deferred to Milestone 6.

### C. Manual marks stay in a separate file
Tempting to fold marks into the existing per-pane metadata
(`tmux_revive_pane_meta_root`). Do NOT — pane-meta is restore-oriented and keyed
differently; mixing risks the save/restore path. Keep
`agent-pane-marks.json` separate.

### D. State model over-scoped for MVP
Original had 10 states / 9 glyphs. MVP needs 6:
`needs_input, running, idle, error, exited, unknown`. Collapse
`thinking`/`editing` into `running`.

### E. Go daemon (`bin/agentmon`) correctly deferred
Shell-first is right (repo is 100% bash). The only thing a daemon really buys is
cheap status-segment reads; MVP has no status segment, so no daemon needed.

### F. Status segment must not scan on refresh — and is not MVP
The "read state.json only, never scan on status refresh" rule is correct and
important (Milestone 4). Without a daemon, `state.json` only refreshes when
dashboard/jump runs, so the segment is stale-by-default — document that honestly,
do not pretend it is live.

### G. Screen-hash privacy oracle
Storing `sha256` of pane content risks a comparison oracle. For MVP, prefer a
change counter or short local-salted hash for activity detection; never expose
it outside local runtime state.

### H. Detection is brittle — manual marking is load-bearing
Agents run under `node`/`bun`/`npx`/`uvx` wrappers. Match against the full `args`
string (which `tmux_revive_capture_running_command` returns), not just `comm`.
Manual mark is the reliability backstop -> **build mark/unmark in the MVP**, not
as a later milestone.

---

## 5. Locked decisions

| Decision | Choice | Rationale |
|---|---|---|
| Runtime path | `runtime/<socket_key>/agentmon/` | Per-server; `%pane-id` is per-server (review A) |
| Manual marks | **In MVP** | Detection brittle; marks are the backstop (review H) |
| Detection strategy | Process-tree first + config `process_patterns`; pane content used only to infer state, never to discover agents | Same shape for MVP and long term |
| State model | 6 states: `needs_input, running, idle, error, exited, unknown` | Review D |
| jq / fzf | Assume present (repo already requires them) | §3 |
| Snapshot / status / monitor-pane / daemon | Deferred post-MVP | Reviews B, E, F |
| Dashboard UI | **Floating split-view panel**, not an fzf row picker | A row picker cannot show a live preview beside the list; fzf has no refresh timer (§6a) |
| Panel runtime | Python 3 + `curses`, invoked from bash | The split view needs cursor-addressed drawing and a ~0.5s preview refresh; gated so the rest of the plugin still works without python3 |
| Panel movement | Close and reopen the popup around a persistent UI session | tmux cannot reposition an open popup (§6a) |

Detection layering (most-reliable-first, degrades gracefully):
1. Manual mark — always wins.
2. Process tree — match agent name in full `args` of pane descendants.
3. tmux metadata — `pane_current_command`, pane/window title as supporting evidence.
4. Screen content — capture only on already-flagged panes, only to infer state,
   kept in memory and discarded.

---

## 6a. The floating panel (how "movable" works)

tmux has no movable popups. `display-popup` accepts `-x/-y` only at launch, and
running `display-popup` inside an existing popup **ignores** `-x -y -w -h`
(tmux 3.6 man page). There is no `move-popup` command and no mouse events on
popup borders. So a movable panel has to be constructed.

The panel is therefore two parts:

1. **A session on its own tmux server** (`@tmux-revive-agent-panel-session`,
   default `_revive_agent_inbox`) whose single pane runs
   `agent/agent-inbox.py --panel`. This process owns all observed state: the
   selected row, the filter, the scroll position and the per-pane activity
   history.
2. **A popup** whose only job is to attach a client to that session:
   `display-popup -E "unset TMUX; exec tmux -S <socket> attach -t =<panel>"`.
   `$TMUX` must be unset or tmux refuses to nest the attach.

Moving or resizing closes the popup and opens a new one at new coordinates.
Because the UI lives in the panel session, **the process is untouched by a
move** — nothing is rescanned and nothing is lost.

Ownership is deliberately single-threaded: the process that ran `--open` blocks
in `display-popup` for as long as the panel is visible. When the UI wants to
move, it writes `panel-request.json` and detaches the client; that closes the
popup and returns control to the owner, which recomputes the geometry and
reopens. Nothing else ever calls `display-popup`, so two popups cannot race.

Consequences worth knowing:

- `q`/`Escape` **hides** the panel (detaches the client) and leaves the process
  warm, so reopening is instant and keeps your place. `Q` stops it for real.
- While hidden, the pollers idle: the UI stops querying tmux entirely until a
  client attaches again.
- **The panel session is on a separate tmux server.** On the user's own server
  it was a first-class session, and `attach-session` with no target picks the
  most recently used one — so after opening the panel once, a plain `tmux a`
  landed in the agent inbox. tmux has no notion of a hidden session, so the only
  real fix is for the panel not to be a session on that server at all. A popup
  can attach a client across servers, so this costs nothing.

  The socket lives beside tmux's own
  (`${TMUX_TMPDIR:-/tmp}/tmux-<uid>/revive-agent-<socket_key>.sock`), *not* in
  the runtime directory: a unix socket path is limited to about 108 bytes, and a
  data directory nested a few levels deep exceeds that, failing with `File name
  too long`. The path falls back to a digest of the key if it would still be too
  long.

  The main server therefore never sees the session or its client, which is why
  `save-state.sh` and `maybe-show-startup-popup.sh` carry no agent-specific
  code: earlier revisions of this branch excluded the panel session by name in
  both, and once the panel moved servers those guards could no longer match
  anything except a user session that happened to share the name.

  **The panel's server must not read `~/.tmux.conf.`** It is started with
  `-f agent/panel.conf`. Without that it loads the user's plugin manager, which
  re-runs this plugin *inside the panel's own server*: measured on a real
  launch, 578 `tmux` exec calls, an autosave timer ticking every three minutes,
  a stream of snapshots with `"sessions": 0`, and the update checker — all
  against a server that holds nothing but the UI. `panel.conf` also supplies
  `status off` and `prefix None`, so there is no frame in which the panel is
  drawn with a status line. A server started before `panel.conf` existed is
  detected (it has this plugin's options set) and restarted sandboxed.
- A popup costs 2 cells of border each way, so the minimum geometry is 57x14
  for the UI's 55x12 interior. The "panel too small" screen still accepts the
  keys that make it bigger, so it is never a dead end.
- Worth knowing if you ever do target the panel session directly: `set-option`
  and `show-options` do *not* accept tmux's `=` exact-match prefix, although
  `has-session`, `list-clients`, `list-panes`, `kill-session` and `attach` all
  do, so `set-option -t "=_revive_agent_inbox" …` fails with `no such session`.
  `panel.conf` avoids the problem entirely by setting server options at
  start-up instead.
- **Centring is tmux's job, not ours.** While the panel has not been moved,
  `display-popup` is given `-x C -y C`; computing the centre from
  `#{client_height}` has to reason about the status line and was visibly off.
  `panel.json` records `centered`, and the first move switches to explicit
  coordinates (seeded from the computed centre).
- Attaching the popup's client fires `client-attached`, which is what triggers
  tmux-revive's startup restore prompt — but on the panel's own server, which
  `panel.conf` leaves without hooks. That is why the prompt no longer opens on
  top of the panel and why `maybe-show-startup-popup.sh` needs no guard.

## 6. MVP definition (build target)

Success when:
1. User runs Claude / Codex / OpenCode / Copilot in normal tmux panes.
2. `prefix + m a` opens (or hides) the floating panel.
3. The panel shows detected + manually-marked agent panes, with a live preview
   of the selected pane beside the list.
4. Pressing Enter switches to the correct pane via `tmux_pane_id`.
5. `prefix + m A` jumps to the highest-priority agent needing attention.
6. `prefix + m M` marks the current pane; `prefix + m d` unmarks it.
7. Normal shell panes are not classified as agents unless marked.
8. No raw terminal content persisted by default.

### Files as built (all under `agent/`; the shell scripts source `lib/state-common.sh`)

```
agent/agent-common.sh       # runtime dir = $(tmux_revive_runtime_dir)/agentmon,
                            #   options, python resolution, pane validation, log
agent/agent-panel.sh        # floating panel lifecycle: panel server, popup,
                            #   geometry maths, move/resize/centre, kill (§6a)
agent/panel.conf            # the panel server's entire configuration (§6a)
agent/agent-inbox.py        # detection, state inference, state.json, and the
                            #   split-view UI (--panel/--list/--scan/--jump)
agent/agent-scan.sh         # refresh state.json only, no UI
agent/agent-jump.sh         # jump to the agent most in need of attention
agent/agent-mark-pane.sh    # write agent-pane-marks.json
agent/agent-unmark-pane.sh  # remove from marks
```

Detection, state inference and pane switching all live in `agent-inbox.py` so
there is exactly one implementation of each; the shell scripts are thin entry
points for the key bindings. `agent-switch-pane.sh` from the original plan was
not needed: switching is one `switch-client` call, made after revalidating the
pane, and both the panel and `--jump` go through it.

The bash layer is the single source of truth for paths: it passes
`--runtime-dir` so the UI never has to re-derive the per-socket runtime
directory (and can never disagree with `lib/state-common.sh` about it).

---

## 7. Manage-mode keybindings

Add to the existing `revive` key table, gated on `@tmux-revive-agent-monitor=on`:

```
prefix + m a    Show/hide the floating agent panel   (built)
prefix + m A    Jump to agent needing attention      (built)
prefix + m M    Mark current pane as agent pane      (built)
prefix + m d    Unmark current pane's agent mark     (built)
prefix + m g    Open/focus persistent monitor pane   (deferred)
prefix + m G    Convert current shell pane to monitor (deferred)
```

Keys inside the panel:

```
j / k / Up / Down   Select agent          Enter        Interact with the agent
/                   Filter                Ctrl-Enter/o Open the selected pane
End                 Back to live          PgUp/PgDn    Scroll preview history
m                   Move mode             q / Esc      Hide the panel (warm)
Ctrl-]              Stop interacting      Q            Stop the panel process
```

**Interaction mode** forwards every key to the selected agent's pane with
`send-keys` and shows the result in the preview, which polls at 0.12s while
interacting instead of 0.55s. The client is never switched, so the agent is
driven from inside the panel. Printable keys are sent with `send-keys -l` so a
leading space survives; everything else is sent by tmux key name. `Ctrl-]`
leaves; it has to be a key no agent CLI wants, because `Escape`, `Tab`,
`Ctrl-C` and the arrows are all passed through. The mode ends by itself if the
agent disappears.

**Ctrl+Enter** needs `extended-keys always`, which `panel.conf` sets for the
panel's own server. A terminal sends plain CR for the chord otherwise, and
ncurses has no entry for the sequence tmux then reports (`CSI 27;5;13~`), so
`read_key` follows an Escape up briefly to recognise it -- handing back
anything else so a real Escape is never swallowed. Measured through the full
stack: with the user's own tmux at its default the chord still arrives as
`Enter`, because *their* server normalises it first, so `o` is kept as the
equivalent that always works.

In move mode the plain arrows and `hjkl` move the panel, `-`/`=` resize, `0`
re-centres, `Enter`/`Esc` leaves. `Shift`+arrows and `H J K L` also nudge
directly outside move mode.

Mouse: the wheel scrolls whichever side the pointer is over — the session list
or the preview history — a single click selects a row, and a double click opens
it. The sidebar's scroll position detaches from the selection when the wheel is
used (`sidebar_follow`), so the list can be scanned without changing the
preview; any keyboard navigation re-attaches it.

Two details worth keeping:

- **Click resolution belongs to ncurses.** With `mouseinterval(0)` the second
  press of a rapid pair can be dropped before the application ever sees it, so
  timing double clicks by hand is unreliable. `mouseinterval(250)` is used
  instead, and `BUTTON1_CLICKED` / `BUTTON1_DOUBLE_CLICKED` are handled (raw
  `BUTTON1_PRESSED` is also accepted, for terminals that deliver it).
- **Wheel buttons are added to the mask explicitly.** `ALL_MOUSE_EVENTS` omits
  `BUTTON4_PRESSED`/`BUTTON5_PRESSED` on some ncurses builds.

`row_at()` maps a mouse row to a sidebar index, and the drawing loop uses the
same `SIDEBAR_FIRST_ROW`/`SIDEBAR_ROW_HEIGHT` constants, so hit-testing cannot
drift away from the layout.

Move mode exists because the direct keys were not discoverable: lowercase
`hjkl` are the obvious thing to try, and `h`/`l` did nothing at all. Alt+<key>
is still avoided — it reaches curses as a bare `Escape` prefix, which would
collide with "hide".

Already-used revive keys to avoid: `m t r b l s R q Escape x u U C 0-9 ?`
(`C` and slot `0` arrived with the shortcut carousel; the agent keys still do
not collide).

Jump priority order (`prefix + m A`):
```
needs_input > error > exited_unexpectedly > completed > idle > running > unknown
```
Ties broken by oldest `last_activity_at`.

---

## 8. Runtime paths (CORRECTED)

Base: `$(tmux_revive_runtime_dir)/agentmon/` = `runtime/<socket_key>/agentmon/`.

```
state.json              # current derived state (see §11)
agent-pane-marks.json   # manual marks
panel.json              # panel geometry + the client it was opened on
panel-request.json      # transient: a pending move/resize/close (§6a)
agent.log               # panel lifecycle, geometry changes, UI stderr
events.jsonl            # deferred (Milestone 5)
monitor-pane.json       # deferred (Milestone 3)
```

`agent.log` captures the UI's stderr because the pane closes with the process: a
crash would otherwise leave nothing to diagnose. It is truncated to 200 lines.

Manual mark example (`agent-pane-marks.json`):
```json
{
  "%12": { "tool": "generic", "label": "manual agent", "manual": true, "created_at": 1783471200 }
}
```

---

## 9. tmux options

Implemented (defaults shown):

```tmux
set -g @tmux-revive-agent-monitor 'off'          # master switch; off by default
set -g @tmux-revive-agent-panel-session '_revive_agent_inbox'
set -g @tmux-revive-agent-panel-width '90%'
set -g @tmux-revive-agent-panel-height '80%'
set -g @tmux-revive-agent-panel-x 'C'            # cells, a percentage, or C
set -g @tmux-revive-agent-panel-y 'C'
set -g @tmux-revive-agent-sort 'attention'       # or 'location'
set -g @tmux-revive-agent-python ''              # override the interpreter

set -g @tmux-revive-agent-panel-key 'a'
set -g @tmux-revive-agent-jump-key 'A'
set -g @tmux-revive-agent-mark-key 'M'
set -g @tmux-revive-agent-unmark-key 'd'
```

The panel's live geometry is stored in `panel.json`, so a panel you moved stays
where you left it; the options above are only the starting point.

Still to come (post-MVP): `@tmux-revive-agent-status`,
`@tmux-revive-agent-scan-interval`, `@tmux-revive-agent-capture-lines`,
`@tmux-revive-agent-store-screen-excerpts`, `@tmux-revive-agent-notify-command`,
`@tmux-revive-agent-plain-icons`.

Bind agent keys only when `@tmux-revive-agent-monitor = on`, using the existing
`get_tmux_option` / `_E` / `bind-key -T revive` idiom from `revive.tmux`.

---

## 10. Detection

### Pane discovery
```bash
tmux list-panes -a -F '#{session_id}|#{window_id}|#{pane_id}|#{session_name}|#{window_index}|#{window_name}|#{pane_index}|#{pane_pid}|#{pane_current_command}|#{pane_current_path}|#{pane_title}|#{pane_active}|#{pane_dead}|#{pane_dead_status}'
```
Ignore panes whose `pane_title = tmux-revive-agent-monitor`.

### Process tree
Reuse `tmux_revive_process_table` + `tmux_revive_capture_running_command`. Match
agent patterns against the full `args`, not just `comm`.

As built, `PROVIDERS` in `agent-inbox.py` is the single source of truth:

```
claude, claude-code        -> Claude Code
codex, openai-codex        -> Codex
opencode, open-code        -> OpenCode
copilot, copilot-cli,
github-copilot-cli         -> Copilot
```

A pane is an agent when a **foreground** descendant of the pane process, on the
pane's own tty, matches one of those names. Three refinements matter:

- **Executable name, not argv.** `ps comm` reports the executable, so a renamed
  or wrapped binary needs one of the rules below. (This is also why tests must
  use a symlink rather than `exec -a` to fake an agent.)
- **Versioned native installs.** The official installer runs
  `~/.local/share/claude/versions/<version>`, whose process name is the *version
  number* — nothing in it says "claude". A path is therefore also matched on a
  `<provider>/versions/` component. The literal `versions` directory is
  required, so an unrelated `~/src/codex/...` binary is not misread.
- **Shell wrapper scripts.** The shipped launcher is a script
  (`bash ~/.local/bin/claude`), so shells count as launchers and `argv[1]` is
  matched as a path. `bash -c '...'` is skipped, because `argv[1]` is then a
  flag rather than a path, which keeps prompt text out of detection.
- **Node/Bun launchers.** When the process is `node`/`bun`/`deno`, only
  `argv[1]` is inspected — never prompt text or arbitrary shell words — and it
  is matched against known package paths (`/@anthropic-ai/claude-code/cli.js`,
  `/@openai/codex/codex.js`, `/@github/copilot/index.js`, `/opencode-ai/`).
- **`gh copilot`.** Recognised only when `argv[1]` is exactly `copilot`.

Everything else falls back to the manual mark, which is why marks are
load-bearing (review H).

### Manual marks
Always include marked panes even when process detection fails.

### Screen content
Only capture for panes already flagged by process/metadata/mark. Default:
```bash
tmux capture-pane -p -J -S -200 -t "$pane_id"
```
Do NOT persist raw text by default — infer state in memory, discard.

---

## 11. State model & inference

States (MVP): `unknown, running, idle, needs_input, error, exited`.
(Full model also has `thinking, editing, completed, exited_unexpectedly` —
collapse thinking/editing -> running for MVP.)

Icons (plain-text mode must be available):
```
unknown ·   running ▶   idle ○   needs_input ?   completed ✓   error !   exited ×
```

Inference is conservative — prefer `unknown` over false certainty.

Two sources of evidence, and they are kept strictly apart:

- **Screen text** is the only evidence for `needs_input`, `error` and
  `completed`. Only the last 40 lines are examined: an approval prompt that has
  scrolled away is not blocking anything. A `completed` banner under fresh
  output is treated as stale and ignored.
- **Output movement** is the only evidence for `running` vs `idle`, and it
  cannot be observed from a single sample. Until two samples exist the state is
  `unknown`, so one-shot callers (`--scan`, `--jump`, `--list`) take three
  samples ~0.6s apart rather than guessing. The panel accumulates this
  naturally as it polls.

`needs_input` deliberately requires more than a bare "waiting for": that phrase
appears constantly in ordinary progress output, so it only counts when followed
by something that implies the agent is blocked on the user (input, approval,
confirmation, permission, response).

- **needs_input** — prompt patterns: `Do you want to`, `Proceed?`, `Continue?`,
  `Approve`, `Allow`, `Accept`, `Confirm`, `press enter`, `y/n`, `[Y/n]`,
  `[y/N]`, `Waiting for`, `permission`, `approval`.
- **completed** — `Done`, `Completed`, `Task complete`, `Finished`,
  `No further changes`.
- **error** — `Error:`, `Failed`, `Exception`, `Traceback`, `panic:`,
  `permission denied`, `rate limit`, `authentication failed`, `API error`.
- **running** — agent process exists and pane content changed recently.
- **idle** — agent process exists, no change for threshold (default 60s), no prompt.
- **exited** — pane dead or previously-detected agent process gone.
- **exited_unexpectedly** — pane died / agent disappeared while previously
  running, or `pane_dead_status` non-zero.

### state.json schema (per-server)
```json
{
  "version": 1,
  "updated_at": "2026-07-07T22:30:00Z",
  "agents": [
    {
      "id": "ag_abc123", "tool": "claude", "display_name": "Claude Code",
      "state": "needs_input", "confidence": 92,
      "tmux_session_id": "$1", "tmux_window_id": "@3", "tmux_pane_id": "%12",
      "tmux_session_name": "dev", "tmux_window_index": 1, "tmux_window_name": "api",
      "tmux_pane_index": 2,
      "pane_pid": 1234, "agent_pid": 5678,
      "pane_current_command": "claude", "pane_current_path": "/home/me/src/billing-service",
      "repo_root": "/home/me/src/billing-service", "git_branch": "feat-auth",
      "first_seen_at": "...", "last_seen_at": "...", "last_activity_at": "...",
      "last_state_change_at": "...",
      "manual_mark": false, "user_label": "", "hidden": false,
      "blocked_reason": "approval prompt", "last_screen_hash": "sha256:..."
    }
  ]
}
```
No raw screen text stored by default.

---

## 12. Reliable pane switching (core correctness)

Rows carry their live IDs internally, so no ID is ever shown to the user or
parsed back out of the display.

Pane IDs are reused, so identity is **revalidated immediately before
switching**: the inventory is re-read and the pane must still have the same
`pane_pid`, the same provider and (when known) the same agent pid. If a shell
has replaced the agent in the meantime the switch is refused with
`Agent ended or changed; select it again after refresh.` rather than dropping
the user into an unrelated pane.

Switching takes all three steps, against the invoking client:
```
tmux switch-client -c <invoking-client> -t <session>
tmux select-window -t <session>:<window>
tmux select-pane   -t <pane>
```
`switch-client` alone only changes the *session*, and the active window/pane is
a property of that session — so selecting an agent in the session you are
already in appears to do nothing whatsoever. All three are required.

Targeting `-c` explicitly matters too: tmux's active pane belongs to a session,
so switching without naming the client can move somebody else's view. The client
is re-read from `panel.json` at switch time rather than cached at startup: the
UI process outlives individual popups, and on the very first open panel.json is
written only after the UI has already launched.

---

## 13. Privacy & security

Defaults: local only; no network; no cloud telemetry; no raw scrollback, prompts,
or terminal history persisted. Inspect pane text in memory only, compute derived
state, discard.

If `@tmux-revive-agent-store-screen-excerpts = on` (opt-in): redact first, store
short excerpts, document the risk. Redact common secrets:
`OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, `GITHUB_TOKEN`, `GH_TOKEN`, `*_TOKEN=`,
`*_SECRET=`, `*_PASSWORD=`, `Bearer <token>`, `sk-...`, `ghp_...`, `github_pat_...`.

Screen hashes: local-only activity detection acceptable for MVP; prefer a local
salt or change counter to avoid comparison-oracle leakage (review G).

---

## 14. Post-MVP milestones

Delivered in the MVP beyond the original plan: the floating split-view panel
(§6a), `opencode` detection including the wrapper-script and versioned-install
layouts, rich state inference, jump-to-attention, and mouse support.

Note that review B's concern — how to annotate snapshots without consuming the
user's post-save hook — never had to be answered: the panel's own tmux server
means `save-state.sh` has no agent-specific code at all. Snapshot annotation
(M6) will still need it.

- **M3 Persistent monitor pane** (`g`/`G`) — open/focus or convert an idle shell
  pane (`tmux_revive_command_is_shell` guard); title `tmux-revive-agent-monitor`;
  scanner ignores it; `monitor-pane.json`.
- **M4 Status segment** — `agent/agent-status.sh` reads `state.json` only, never
  scans on refresh; outputs e.g. `AI:4 ▶2 ?1 !1` or `AI:stale`. Not live without
  a daemon — document honestly.
- **M5 Events & notifications** — `events.jsonl`; `@tmux-revive-agent-notify-command`
  fed event JSON on stdin for `needs_input`/`error`/`exited_unexpectedly`;
  30s per-agent-per-type debounce.
- **M6 Snapshot annotations** — `agent/agent-save-snapshot.sh` writes
  `<snapshot>/agentmon.json` (metadata only, restore-stable identity,
  `restore_restartable: false`). Wire via a gated direct call in `save-state.sh`,
  NOT by consuming the post-save hook (review B). Restore behavior unchanged.
- **M7 Go daemon** (`bin/agentmon`) — periodic scan, transition tracking,
  debounce, socket API, cheap status reads. Shell scripts prefer the binary when
  present, fall back to shell.

---

## 15. Testing

`tests/agentmon.bats` (14 tests, wired into CI) covers:

- the monitor being off until enabled;
- state inference against the screen fixtures, both quiet and busy, plus the
  single-sample and no-process cases;
- jump priority ordering and the oldest-activity tie-break;
- detection of `claude` and `opencode` panes while ignoring plain shells, and
  the wrapper-script and versioned-install layouts with their negative cases;
- `state.json` written to the per-server runtime dir, versioned, and containing
  no captured screen text;
- manual mark/unmark round-trip, including a marked shell appearing and then
  disappearing again;
- the popup being opened at the configured geometry and attaching to the panel
  session rather than rerunning the UI;
- geometry clamped to the terminal and to the usable minimum;
- tmux centring an unmoved panel versus explicit coordinates once it is moved;
- mouse hit-testing, including that every drawn row maps back to itself;
- the panel never becoming a session on the user's server, and the socket
  staying inside the length a unix socket allows;
- the panel's server carrying none of the user's config, options or hooks.

Fixtures: `tests/fixtures/agent-screens/{claude-needs-input,codex-running,opencode-completed,copilot-error,quiet-shell}.txt`.

Fake agents must be created with a **symlink** named after the CLI, not
`exec -a`: `ps comm` reports the executable name, so `exec -a claude sleep` is
not detected (and some `coreutils` builds refuse to run under another name).

Not covered by bats, because it needs a real attached client and a real popup:
moving/resizing the live panel, the warm-process-across-moves guarantee, and
Enter actually switching the client. Those were verified manually against a
pty-attached tmux server (17 move/resize checks, 7 mouse checks, 10 panel-server
isolation checks) and should be re-run after changes to `agent-panel.sh`.

Fail gracefully when: tmux not running, no agents, pane vanishes mid-scan, agent
exits mid-scan, git fails, ps output differs by OS, runtime JSON corrupt,
dashboard opened outside tmux, selected pane stale.

---

## 16. README additions (when built)

Section "AI Agent Monitor": what it does / does not do, supported agents,
enable-disable options, manage-mode keys, dashboard usage, manual marking, direct
jump, privacy model, troubleshooting (no agents detected, wrong pane detected,
dashboard won't open, status slow/stale, macOS process-detection limits, monitor
pane self-detection, stale pane). Update the inline `display-menu` in
`revive.tmux`.
