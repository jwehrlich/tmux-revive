#!/usr/bin/env python3
"""tmux-revive AI agent inbox.

A read-only split-view browser for AI coding agents running in tmux panes:
sessions on the left, a live preview of the selected pane on the right.  The
agents stay where they are; this reads terminal snapshots and, only on an
explicit Enter, switches the invoking tmux client to the chosen pane.

Runs as the process inside the tmux-revive floating panel (see agent-panel.sh),
and also provides --list / --scan / --jump for the shell entry points.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import curses
import dataclasses
import hashlib
import json
import os
import re
import secrets
import shlex
import subprocess
import sys
import threading
import time
import unicodedata
from pathlib import Path

SEP = '\x1f'
FIELDS = ['session_id', 'window_id', 'pane_id', 'pane_pid', 'pane_dead',
          'pane_dead_status', 'pane_current_command', 'session_name',
          'window_name', 'window_index', 'pane_index', 'pane_current_path',
          'pane_tty', 'pane_title']

# Executable basename -> display name.  Keep this the single source of truth;
# the detectors in the spec are expressed here.
PROVIDERS = {
    'codex': 'Codex', 'openai-codex': 'Codex',
    'claude': 'Claude Code', 'claude-code': 'Claude Code',
    'copilot': 'Copilot', 'github-copilot-cli': 'Copilot', 'copilot-cli': 'Copilot',
    'opencode': 'OpenCode', 'open-code': 'OpenCode',
}

# Launchers that run an agent from a script path in argv[1].  Only argv[1] is
# ever inspected, and only when it looks like a path — never prompt text or
# arbitrary shell words.  Shells are included because the common installers
# ship a wrapper script (e.g. `bash ~/.local/bin/claude`).
NODE_LAUNCHERS = {'node', 'nodejs', 'bun', 'deno',
                  'bash', 'sh', 'zsh', 'dash', 'fish', 'ksh'}

NODE_SCRIPT_PACKAGES = [
    ('/@openai/codex/', {'codex.js', 'codex.mjs'}, 'Codex'),
    ('/@anthropic-ai/claude-code/', {'cli.js', 'cli.mjs'}, 'Claude Code'),
    ('/@github/copilot/', {'index.js', 'index.mjs', 'cli.js', 'cli.mjs',
                           'copilot.js', 'copilot.mjs'}, 'Copilot'),
    ('/opencode-ai/', {'index.js', 'index.mjs', 'opencode.js', 'opencode.mjs'}, 'OpenCode'),
]

# ---------------------------------------------------------------------------
# State inference
# ---------------------------------------------------------------------------

# Ordered most-specific-first; the first matching group wins.  Patterns are
# matched against the tail of the captured screen only, because an approval
# prompt scrolled off the top is no longer blocking anything.
STATE_PATTERNS = [
    ('needs_input', re.compile(
        r'do you want to|proceed\?|continue\?|\bapprove\b|\ballow\b|\baccept\b'
        r'|\bconfirm\b|press enter|\(y/n\)|\by/n\b|\[y/n\]'
        # Bare "waiting for" matches ordinary progress output, so require an
        # object that actually implies the agent is blocked on the user.
        r'|waiting for (your )?(input|approval|confirmation|permission|response)'
        r'|permission to|approval|overwrite\?|select an option', re.I)),
    ('error', re.compile(
        r'\berror:|\bfailed\b|\bexception\b|traceback \(most recent'
        r'|^panic:|permission denied|rate limit|authentication failed|api error',
        re.I | re.M)),
    ('completed', re.compile(
        r'\bdone\b|\bcompleted\b|task complete|\bfinished\b|no further changes', re.I)),
]

# How long ncurses waits to decide whether a click is part of a double click.
# A single click is held back by this much, which is the usual trade-off for
# click-to-select plus double-click-to-open.
DOUBLE_CLICK_MS = 250
# Fallback window for pairing two clicks ourselves, in case a terminal delivers
# raw presses instead of resolved click events.
DOUBLE_CLICK_SECONDS = DOUBLE_CLICK_MS / 1000 * 2
# How far one wheel notch moves, per region.
WHEEL_LIST_ROWS = 1
WHEEL_PREVIEW_LINES = 3
# Sidebar layout: the first row starts below the header, and each entry takes
# three lines of text plus a blank separator.  Drawing and hit-testing share
# these so they cannot drift apart.
SIDEBAR_FIRST_ROW = 3
SIDEBAR_ROW_HEIGHT = 4

STATE_TAIL_LINES = 40
IDLE_AFTER_SECONDS = 60.0
ACTIVE_WINDOW_SECONDS = 8.0
# Two screen samples are the minimum needed to say anything about movement.
MIN_SAMPLES_FOR_ACTIVITY = 2

# Jump order and sidebar "attention first" order (spec section 7).
STATE_PRIORITY = {
    'needs_input': 0, 'error': 1, 'exited': 2, 'completed': 3,
    'idle': 4, 'running': 5, 'unknown': 6,
}

STATE_LABEL = {
    'needs_input': 'Needs input', 'error': 'Error', 'exited': 'Exited',
    'completed': 'Completed', 'idle': 'Idle', 'running': 'Running',
    'unknown': 'Unknown',
}

STATE_GLYPH = {
    'needs_input': '?', 'error': '!', 'exited': '×', 'completed': '✓',
    'idle': '○', 'running': '▶', 'unknown': '·',
}


@dataclasses.dataclass(frozen=True)
class Process:
    pid: int
    ppid: int
    pgid: int
    tpgid: int
    tty: str
    command: str
    args: str


@dataclasses.dataclass(frozen=True)
class Pane:
    session_id: str
    window_id: str
    pane_id: str
    pane_pid: int
    dead: bool
    dead_status: str
    command: str
    session: str
    window: str
    window_index: str
    pane_index: str
    cwd: str
    tty: str
    title: str
    provider: str = ''
    agent_pid: int = 0
    state: str = 'unknown'
    manual_mark: bool = False
    user_label: str = ''
    last_activity: float = 0.0

    @property
    def project(self) -> str:
        return Path(self.cwd).name or self.cwd or self.window

    @property
    def location(self) -> str:
        return f'{self.session}:{self.window_index}.{self.pane_index}'

    @property
    def label(self) -> str:
        return self.user_label or self.provider

    @property
    def priority(self) -> int:
        return STATE_PRIORITY.get(self.state, STATE_PRIORITY['unknown'])


class BackendError(RuntimeError):
    pass


# No tmux query the UI makes should ever take this long.
TMUX_TIMEOUT = 2.5
# "Is anyone looking?" is asked from both poll loops and the draw loop; one
# answer per second is plenty and saves ~100 tmux invocations a minute.
ATTACHED_TTL = 1.0


def run(argv) -> str:
    try:
        p = subprocess.run(argv, text=True, encoding='utf-8', errors='replace',
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           timeout=TMUX_TIMEOUT)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise BackendError(str(exc)) from exc
    if p.returncode:
        raise BackendError(p.stderr.strip() or f'{argv[0]} exited {p.returncode}')
    return p.stdout


# ---------------------------------------------------------------------------
# Process discovery
# ---------------------------------------------------------------------------

def parse_ps(raw: str, foreground: bool = True) -> list:
    out = []
    for line in raw.splitlines():
        parts = line.split(None, 6 if foreground else 5)
        try:
            if foreground:
                pid, ppid, pgid, tpgid, tty, command, args = parts
            else:
                pid, ppid, pgid, tty, command, args = parts
                tpgid = '-1'
            out.append(Process(int(pid), int(ppid), int(pgid), int(tpgid),
                               tty, command, args))
        except (ValueError, TypeError):
            continue
    return out


def processes() -> list:
    try:
        return parse_ps(run(['ps', '-axo', 'pid=,ppid=,pgid=,tpgid=,tty=,comm=,args=']))
    except BackendError:
        # Some ps implementations lack tpgid; fall back to ancestry + tty only.
        return parse_ps(run(['ps', '-axo', 'pid=,ppid=,pgid=,tty=,comm=,args=']), False)


def provider_from_path(path: str) -> str:
    """Map an executable or script path to a provider.

    Matches the basename first, then a versioned install directory: the native
    installers run a binary named after its version (``.../claude/versions/
    2.1.274``), so the process name carries no hint of the tool at all.
    """
    parts = [seg for seg in path.replace('\\', '/').lower().split('/') if seg]
    if not parts:
        return ''
    if parts[-1] in PROVIDERS:
        return PROVIDERS[parts[-1]]
    # Require the literal "versions" directory rather than any directory that
    # happens to be named after a tool, so an unrelated ~/src/codex/... binary
    # is not mistaken for the real thing.
    for i, seg in enumerate(parts[:-1]):
        if seg == 'versions' and i and parts[i - 1] in PROVIDERS:
            return PROVIDERS[parts[i - 1]]
    return ''


def provider_for(p: Process) -> str:
    name = os.path.basename(p.command).lower().lstrip('-')
    if name in PROVIDERS:
        return PROVIDERS[name]
    try:
        args = shlex.split(p.args)
    except ValueError:
        args = p.args.split()
    # The process name can be a version number, so judge argv[0] by its path.
    if args:
        from_argv0 = provider_from_path(args[0])
        if from_argv0:
            return from_argv0
    # `gh copilot ...` — only trust an exact argv[1], never free text.
    if name == 'gh' and len(args) > 1 and args[1].lower() == 'copilot':
        return 'Copilot'
    # Some CLIs ship as node/bun launchers.  Inspect only the first script
    # argument, never arbitrary prompt text or shell commands.
    if name not in NODE_LAUNCHERS or len(args) < 2:
        return ''
    script = args[1].lower().replace('\\', '/')
    if script.startswith('-'):
        return ''
    from_script = provider_from_path(script)
    if from_script:
        return from_script
    base = script.rsplit('/', 1)[-1]
    for needle, bases, display in NODE_SCRIPT_PACKAGES:
        if needle in script and base in bases:
            return display
    return ''


def tty_key(tty: str) -> str:
    return tty[5:] if tty.startswith('/dev/') else tty


def parse_panes(raw: str):
    for line in raw.splitlines():
        parts = line.split(SEP)
        if len(parts) != len(FIELDS):
            continue
        try:
            (sid, wid, pid, root, dead, dead_status, cmd, s, w, wi, pi,
             cwd, tty, title) = parts
            if not (re.fullmatch(r'\$\d+', sid) and re.fullmatch(r'@\d+', wid)
                    and re.fullmatch(r'%\d+', pid)):
                continue
            yield Pane(sid, wid, pid, int(root), dead == '1', dead_status, cmd,
                       s, w, wi, pi, cwd, tty, title)
        except ValueError:
            continue


def identify(panes, ps, current_session='', marks=None, exclude_sessions=()):
    """Pick one foreground interactive agent per pane; keep manually marked panes."""
    marks = marks or {}
    by_parent: dict = {}
    for proc in ps:
        by_parent.setdefault(proc.ppid, []).append(proc)
    by_pid = {p.pid: p for p in ps}

    unique: dict = {}
    for pane in panes:
        if pane.session in exclude_sessions:
            continue
        # Linked windows surface the same pane more than once; prefer the
        # invoking client's session as its canonical location.
        if pane.pane_id not in unique or pane.session_id == current_session:
            unique[pane.pane_id] = pane

    results = []
    for pane in unique.values():
        mark = marks.get(pane.pane_id) or {}
        candidates = []
        queue = [(pane.pane_pid, 0)]
        visited = set()
        for pid, depth in queue:
            if pid in visited:
                continue
            visited.add(pid)
            proc = by_pid.get(pid)
            if proc:
                provider = provider_for(proc)
                same_tty = tty_key(proc.tty) == tty_key(pane.tty)
                foreground = proc.tpgid <= 0 or proc.pgid == proc.tpgid
                if provider and same_tty and foreground:
                    candidates.append((depth, proc.pid, provider))
            queue.extend((child.pid, depth + 1) for child in by_parent.get(pid, []))

        if candidates:
            _, agent_pid, provider = min(candidates)
        else:
            # Platform-specific ps naming fallback: tmux reports the current
            # foreground command for the pane.
            provider = PROVIDERS.get(os.path.basename(pane.command).lower(), '')
            agent_pid = 0

        manual = bool(mark)
        if not provider and not manual:
            continue
        if not provider:
            provider = mark.get('tool') or 'Marked'
        # The real state is inferred by the poller, which can watch for change
        # over time; a single pass only knows whether the pane is already gone.
        results.append(dataclasses.replace(
            pane, provider=provider, agent_pid=agent_pid,
            state='exited' if pane.dead else 'unknown',
            manual_mark=manual, user_label=mark.get('label', '')))
    return results


def sort_rows(rows, mode='attention'):
    def location_key(p):
        return (p.session.casefold(),
                int(p.window_index) if p.window_index.isdigit() else 0,
                int(p.pane_index) if p.pane_index.isdigit() else 0,
                p.pane_id)
    if mode == 'attention':
        # Within a priority band, the agent that has been waiting longest first.
        return sorted(rows, key=lambda p: (p.priority, p.last_activity or 0.0,
                                           location_key(p)))
    return sorted(rows, key=location_key)


# ---------------------------------------------------------------------------
# tmux backends
# ---------------------------------------------------------------------------

class Tmux:
    def __init__(self, runtime: Path, socket='', client='', panel_session='',
                 panel_socket=''):
        self.runtime = runtime
        self.base = ['tmux'] + (['-S', socket] if socket else [])
        # The panel's own session lives on a separate server so it never shows
        # up in the user's session list, and `tmux attach` with no target can
        # never land on it.  Agent discovery and switching stay on the main
        # server; only the panel's own lifecycle uses this one.
        self.panel_base = ['tmux'] + (['-S', panel_socket] if panel_socket
                                      else ['-S', socket] if socket else [])
        self.client = client
        self.panel_session = panel_session
        self.current_session = ''
        self._attached = (0.0, True)

    def call(self, *args) -> str:
        return run(self.base + list(args))

    def panel_call(self, *args) -> str:
        """Run a command against the server hosting the panel's own session."""
        return run(self.panel_base + list(args))

    def resolve_client(self, required=True):
        if not self.client:
            clients = [c for c in self.call('list-clients', '-F',
                                            '#{client_name}' + SEP + '#{session_name}'
                                            ).splitlines()]
            names = [c.split(SEP)[0] for c in clients
                     if c.split(SEP)[-1] != self.panel_session]
            if len(names) != 1:
                if required:
                    raise BackendError(
                        'Specify --client or use the tmux key binding '
                        '(multiple or no attached clients).')
                return
            self.client = names[0]
        if self.client:
            self.current_session = self.call(
                'display-message', '-p', '-c', self.client, '#{session_id}').strip()

    def marks(self) -> dict:
        path = self.runtime / MARKS_FILE
        try:
            with open(path, encoding='utf-8') as fh:
                data = json.load(fh)
            return data if isinstance(data, dict) else {}
        except (OSError, ValueError):
            return {}

    def inventory(self) -> list:
        fmt = SEP.join('#{' + name + '}' for name in FIELDS)
        panes = list(parse_panes(self.call('list-panes', '-a', '-F', fmt)))
        try:
            ps = processes()
        except BackendError:
            ps = []
        exclude = {self.panel_session} if self.panel_session else set()
        return identify(panes, ps, self.current_session, self.marks(), exclude)

    def capture(self, pane: Pane, history: int) -> str:
        args = ['capture-pane', '-p', '-J', '-t', pane.pane_id]
        if history:
            args += ['-S', str(-history)]
        return self.call(*args)

    def panel_client(self) -> str:
        """Re-read the client the panel was opened on.

        The UI process outlives individual popups, so the client recorded when
        it started can be stale — or missing entirely, because the very first
        open writes panel.json only after the UI has already launched.
        """
        if not self.panel_session:
            return self.client
        return read_panel(self.runtime).get('client', '') or self.client

    def attached(self) -> bool:
        """Is anyone looking at the panel right now?

        Used to idle the pollers while the panel is hidden.  A failed query
        must never latch this off, or the UI silently stops scanning: only a
        session that positively exists with no clients counts as hidden.
        """
        if not self.panel_session:
            return True
        asked_at, was_attached = self._attached
        now = time.monotonic()
        if now - asked_at < ATTACHED_TTL:
            return was_attached
        try:
            clients = self.panel_call('list-clients', '-t', '=' + self.panel_session,
                                      '-F', '#{client_name}')
        except BackendError:
            attached = True
        else:
            attached = bool(clients.strip())
        self._attached = (now, attached)
        return attached

    def jump(self, pane: Pane) -> bool:
        # Revalidate just before switching: pane ids are stable within a server,
        # but a shell may have replaced the agent in the meantime.
        fresh = next((p for p in self.inventory() if p.pane_id == pane.pane_id), None)
        if (not fresh or fresh.pane_pid != pane.pane_pid
                or fresh.provider != pane.provider
                or (fresh.agent_pid and pane.agent_pid
                    and fresh.agent_pid != pane.agent_pid)):
            raise BackendError('Agent ended or changed; select it again after refresh.')
        client = self.panel_client()
        if not client:
            self.resolve_client(required=False)
            client = self.client
        if not client:
            raise BackendError('No tmux client to switch; reopen the panel with prefix + m a.')
        # switch-client only changes the session, and the active window/pane is
        # a property of that session — so landing on the right pane takes all
        # three steps.  Without them, selecting an agent in the session you are
        # already in appears to do nothing at all.
        self.call('switch-client', '-c', client, '-t', fresh.session_id)
        self.call('select-window', '-t', f'{fresh.session_id}:{fresh.window_id}')
        self.call('select-pane', '-t', fresh.pane_id)
        return True

    def send_key(self, pane_id: str, key) -> None:
        """Forward one keypress to an agent's pane."""
        argument = tmux_key_argument(key)
        if argument is None:
            return
        kind, value = argument
        if kind == 'literal':
            self.call('send-keys', '-t', pane_id, '-l', '--', value)
        else:
            self.call('send-keys', '-t', pane_id, value)

    def hide_panel(self):
        if not self.panel_session:
            return
        try:
            self.panel_call('detach-client', '-s', '=' + self.panel_session)
        except BackendError:
            pass

    def request_panel(self, action: str, dx: int = 0, dy: int = 0):
        """Ask whichever process owns the popup to move, resize or close it.

        tmux cannot reposition a popup that is already open, so the panel moves
        by closing and reopening at new coordinates.  Leaving a request and
        detaching keeps all of that in agent-panel.sh, and leaves this process
        (and everything it has observed) running.
        """
        write_json_atomic(self.runtime / REQUEST_FILE,
                          {'action': action, 'dx': dx, 'dy': dy})
        self.hide_panel()


# ---------------------------------------------------------------------------
# Runtime paths (mirrors agent-common.sh)
# ---------------------------------------------------------------------------

# agent-common.sh owns where runtime state lives and passes the directory in,
# so there is exactly one implementation of that rule (lib/state-common.sh).
MARKS_FILE = 'agent-pane-marks.json'
PANEL_FILE = 'panel.json'
REQUEST_FILE = 'panel-request.json'
STATE_FILE = 'state.json'


def write_json_atomic(path: Path, payload) -> None:
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp = path.with_suffix(path.suffix + f'.tmp.{os.getpid()}')
        with open(tmp, 'w', encoding='utf-8') as fh:
            json.dump(payload, fh, indent=2)
        os.replace(tmp, path)
    except OSError:
        pass


def iso(ts: float, now_mono: float, now_wall: float) -> str:
    if not ts:
        return ''
    wall = now_wall - (now_mono - ts)
    return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(wall))


def state_document(rows, now_mono: float) -> dict:
    now_wall = time.time()
    return {
        'version': 1,
        'updated_at': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(now_wall)),
        'agents': [{
            'tool': p.provider,
            'display_name': p.label,
            'state': p.state,
            'tmux_session_id': p.session_id,
            'tmux_window_id': p.window_id,
            'tmux_pane_id': p.pane_id,
            'tmux_session_name': p.session,
            'tmux_window_index': p.window_index,
            'tmux_window_name': p.window,
            'tmux_pane_index': p.pane_index,
            'pane_pid': p.pane_pid,
            'agent_pid': p.agent_pid,
            'pane_current_command': p.command,
            'pane_current_path': p.cwd,
            'project': p.project,
            'manual_mark': p.manual_mark,
            'user_label': p.user_label,
            'last_activity_at': iso(p.last_activity, now_mono, now_wall),
        } for p in rows],
    }


# ---------------------------------------------------------------------------
# Polling
# ---------------------------------------------------------------------------

@dataclasses.dataclass
class Snapshot:
    panes: list = dataclasses.field(default_factory=list)
    error: str = ''
    ready: bool = False


def infer_state(text: str, changed_recently: bool, quiet_for: float,
                ever_changed: bool, has_process: bool, samples: int) -> str:
    """Conservative inference: prefer 'unknown' over false certainty.

    Screen text is the only evidence for needs_input/error/completed, and
    output movement is the only evidence for running/idle.  Movement cannot be
    observed from a single sample, so a first look reports 'unknown' rather
    than guessing.
    """
    tail = '\n'.join(text.rstrip('\n').splitlines()[-STATE_TAIL_LINES:])
    for state, pattern in STATE_PATTERNS:
        if pattern.search(tail):
            # A completion banner sitting under fresh output is stale.
            if state == 'completed' and changed_recently:
                continue
            return state
    if not has_process:
        return 'unknown'
    if samples < MIN_SAMPLES_FOR_ACTIVITY:
        return 'unknown'
    if changed_recently:
        return 'running'
    if quiet_for >= IDLE_AFTER_SECONDS:
        return 'idle'
    # Seen moving within the last minute, just not in the active window.
    return 'running' if ever_changed else 'idle'


class Poller:
    def __init__(self, backend, runtime: Path, write_state=True,
                 sort_mode='attention'):
        self.backend = backend
        self.runtime = runtime
        self.write_state = write_state
        self.sort_mode = sort_mode
        # While a key is being typed into an agent the preview is the only
        # feedback there is, so it is polled harder.
        self.interactive = False
        self.lock = threading.Lock()
        self.stop = threading.Event()
        self.snapshot = Snapshot()
        self.selected = None
        self.previews: dict = {}
        self.seen: dict = {}
        # Salt the activity digest so the stored/derived value can never act as
        # a comparison oracle for pane contents.
        self.salt = secrets.token_bytes(16)
        self.threads = [threading.Thread(target=self.inventory_loop, daemon=True),
                        threading.Thread(target=self.preview_loop, daemon=True)]

    def start(self):
        for t in self.threads:
            t.start()

    def close(self):
        self.stop.set()

    def select(self, pane):
        with self.lock:
            self.selected = pane

    def set_interactive(self, interactive: bool):
        self.interactive = interactive

    def get(self):
        with self.lock:
            return self.snapshot, dict(self.previews)

    def digest(self, text: str) -> bytes:
        return hashlib.blake2s(text.encode('utf-8', 'replace'), key=self.salt).digest()

    def inventory_loop(self):
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
            while not self.stop.is_set():
                if not self.backend.attached():
                    # Panel is hidden: nothing to refresh for.
                    self.stop.wait(1.0)
                    continue
                try:
                    self.refresh(pool)
                except BackendError as exc:
                    with self.lock:
                        self.snapshot = Snapshot(self.snapshot.panes, str(exc), True)
                self.stop.wait(1.5)

    def refresh(self, pool):
        panes = self.backend.inventory()

        def grab(p):
            if self.stop.is_set():
                return None
            try:
                return self.backend.capture(p, 0)
            except BackendError:
                return None

        screens = list(pool.map(grab, panes))
        now = time.monotonic()
        updated, new_seen = [], {}
        for pane, screen in zip(panes, screens):
            key = (pane.pane_id, pane.pane_pid, pane.agent_pid, pane.provider)
            old = self.seen.get(key)
            digest = self.digest(screen) if screen is not None else None
            if old and digest is not None and digest != old[0]:
                changed = now
            else:
                changed = old[1] if old else 0.0
            first = old[2] if old else now
            samples = (old[3] if old else 0) + (1 if screen is not None else 0)
            new_seen[key] = (digest if digest is not None else (old[0] if old else None),
                             changed, first, samples)

            if pane.dead or pane.dead_status:
                state = 'exited'
            elif screen is None:
                state = 'unknown'
            else:
                # A marked pane with no agent process found is not evidence of
                # anything; detected panes always have a live agent behind them.
                has_process = bool(pane.agent_pid) or not pane.manual_mark
                state = infer_state(
                    screen,
                    bool(changed) and now - changed < ACTIVE_WINDOW_SECONDS,
                    now - (changed or first), bool(changed), has_process, samples)
            updated.append(dataclasses.replace(
                pane, state=state, last_activity=changed or first))

        self.seen = new_seen
        updated = sort_rows(updated, self.sort_mode)
        with self.lock:
            self.snapshot = Snapshot(updated, '', True)
            live = {identity(p) for p in updated}
            self.previews = {k: v for k, v in self.previews.items() if k in live}
        if self.write_state:
            write_json_atomic(self.runtime / STATE_FILE,
                              state_document(updated, now))

    def preview_loop(self):
        while not self.stop.is_set():
            with self.lock:
                pane = self.selected
            if pane and self.backend.attached():
                try:
                    result = (self.backend.capture(pane, 200), '')
                except BackendError as exc:
                    result = ('', str(exc))
                with self.lock:
                    self.previews[identity(pane)] = result
            self.stop.wait(INTERACT_PREVIEW_SECONDS if self.interactive else 0.55)


def identity(p):
    return (p.pane_id, p.pane_pid, p.agent_pid, p.provider) if p else None


# ---------------------------------------------------------------------------
# Text helpers
# ---------------------------------------------------------------------------

def safe(s: str) -> str:
    """Neutralise captured control codes and bidi overrides before drawing."""
    return ''.join(' ' if c == '\t' else
                   c if unicodedata.category(c) not in {'Cc', 'Cf', 'Cs'} else '�'
                   for c in s)


def cell_width(c: str) -> int:
    if unicodedata.combining(c):
        return 0
    return 2 if unicodedata.east_asian_width(c) in {'W', 'F'} else 1


def clip(s: str, w: int) -> str:
    out, used = [], 0
    for c in safe(s):
        width = cell_width(c)
        if used + width > w:
            break
        out.append(c)
        used += width
    return ''.join(out)


def wrap(s: str, w: int) -> list:
    if w <= 0:
        return []
    out, cur, used = [], [], 0
    for c in safe(s):
        width = cell_width(c)
        if used + width > w and cur:
            out.append(''.join(cur))
            cur, used = [], 0
        if width > w:
            continue
        cur.append(c)
        used += width
    out.append(''.join(cur))
    return out


def row_at(mouse_y: int, sidebar_top: int) -> int:
    """Sidebar row index under a mouse position, or -1 above the first row."""
    if mouse_y < SIDEBAR_FIRST_ROW:
        return -1
    return sidebar_top + (mouse_y - SIDEBAR_FIRST_ROW) // SIDEBAR_ROW_HEIGHT


def filtered(panes, query: str) -> list:
    terms = query.casefold().split()
    if not terms:
        return list(panes)
    out = []
    for p in panes:
        haystack = ' '.join([p.provider, p.user_label, p.project, p.location,
                             p.cwd, p.window, p.title,
                             STATE_LABEL.get(p.state, '')]).casefold()
        if all(t in haystack for t in terms):
            out.append(p)
    return out


# ---------------------------------------------------------------------------
# Rendering
# ---------------------------------------------------------------------------

# Tokyo Night, to match the plugin's fzf theme (tmux_revive_fzf_colors).
PALETTE = [
    ('accent', 111, -1), ('quiet', 103, -1), ('running', 149, -1),
    ('attention', 215, -1), ('error', 210, -1), ('selected', 235, 111),
    ('ok', 158, -1),
]
FALLBACK = [
    ('accent', curses.COLOR_CYAN, -1), ('quiet', curses.COLOR_WHITE, -1),
    ('running', curses.COLOR_GREEN, -1), ('attention', curses.COLOR_YELLOW, -1),
    ('error', curses.COLOR_RED, -1), ('selected', curses.COLOR_BLACK, curses.COLOR_CYAN),
    ('ok', curses.COLOR_CYAN, -1),
]


def make_colors() -> dict:
    if not curses.has_colors():
        return {}
    curses.start_color()
    try:
        curses.use_default_colors()
        default = -1
    except curses.error:
        default = curses.COLOR_BLACK
    palette = PALETTE if curses.COLORS >= 256 else FALLBACK
    colors = {}
    for i, (key, fg, bg) in enumerate(palette, 1):
        try:
            curses.init_pair(i, fg, default if bg == -1 else bg)
            colors[key] = curses.color_pair(i)
        except curses.error:
            pass
    return colors


STATE_COLOR = {
    'needs_input': 'attention', 'error': 'error', 'exited': 'error',
    'running': 'running', 'completed': 'ok',
}


def state_color(state: str) -> str:
    return STATE_COLOR.get(state, 'quiet')


# Ctrl+Enter. A terminal normally sends plain CR for it, so tmux is asked to
# report modified keys (panel.conf sets extended-keys always) and it arrives as
# this sequence, which ncurses does not map to a key of its own.
CTRL_ENTER = '<ctrl-enter>'
CTRL_ENTER_SEQUENCE = '[27;5;13~'
# Leaves interaction mode. Everything else is forwarded to the agent, so this
# has to be something an agent CLI will not want: Ctrl-] is the old telnet
# escape and is unused by Claude Code, Codex, OpenCode and Copilot.
INTERACT_EXIT = '\x1d'

# Keys the UI forwards to an agent by name rather than as literal text.
TMUX_KEY_NAMES = {
    curses.KEY_UP: 'Up', curses.KEY_DOWN: 'Down',
    curses.KEY_LEFT: 'Left', curses.KEY_RIGHT: 'Right',
    curses.KEY_HOME: 'Home', curses.KEY_END: 'End',
    curses.KEY_PPAGE: 'PPage', curses.KEY_NPAGE: 'NPage',
    curses.KEY_BACKSPACE: 'BSpace', curses.KEY_DC: 'DC',
    curses.KEY_IC: 'IC', curses.KEY_BTAB: 'BTab',
}


def tmux_key_argument(key):
    """How to hand one keypress to `tmux send-keys`, or None to drop it.

    Returns ('literal', text) for text to type verbatim -- which preserves a
    leading space, among other things -- or ('key', name) for a named key.
    """
    if isinstance(key, int):
        name = TMUX_KEY_NAMES.get(key)
        return ('key', name) if name else None
    if key in ('\n', '\r'):
        return ('key', 'Enter')
    if key == '\t':
        return ('key', 'Tab')
    if key in ('\x7f', '\b'):
        return ('key', 'BSpace')
    if key == '\x1b':
        return ('key', 'Escape')
    if len(key) == 1 and '\x01' <= key <= '\x1a':
        return ('key', 'C-' + chr(ord(key) + 96))
    if key.isprintable():
        return ('literal', key)
    return None


def read_key(screen, pending: list, frame_ms: int):
    """get_wch(), plus recognition of Ctrl+Enter.

    ncurses has no entry for the sequence, so an Escape is followed up briefly
    to see whether the rest of it arrives. Anything else that follows an Escape
    is handed back, so a real Escape is never swallowed.
    """
    if pending:
        return pending.pop(0)
    key = screen.get_wch()
    if key != '\x1b':
        return key
    screen.timeout(40)
    try:
        collected = ''
        while len(collected) < len(CTRL_ENTER_SEQUENCE):
            try:
                nxt = screen.get_wch()
            except curses.error:
                break
            if not isinstance(nxt, str):
                pending.append(nxt)
                break
            collected += nxt
            if not CTRL_ENTER_SEQUENCE.startswith(collected):
                break
        if collected == CTRL_ENTER_SEQUENCE:
            return CTRL_ENTER
        pending.extend(collected)
        return '\x1b'
    finally:
        screen.timeout(frame_ms)


# How long the UI waits for a key between frames.  While the panel is hidden
# there is no client to draw for and no key can arrive, so it waits much longer
# instead of rebuilding a frame nobody sees four times a second.
FRAME_MS = 250
HIDDEN_FRAME_MS = 1000
# Typed characters only appear when the preview is next captured, so poll it
# much harder while interacting.
INTERACT_PREVIEW_SECONDS = 0.12

_FOOTER_COMMON = ('↑↓/jk Select   Enter Interact   Ctrl-Enter/o Open pane   '
                  '/ Filter   PgUp/PgDn History')
# The panning and sizing keys only mean something inside the floating panel.
FOOTER_PANEL = _FOOTER_COMMON + '   m Move/resize   q Hide'
FOOTER_PLAIN = _FOOTER_COMMON + '   q Close'
FOOTER_INTERACT = ('INTERACTING  ·  keys go to the agent  ·  '
                   'Ctrl-] stop  ·  Ctrl-Enter or o open the pane')
FOOTER_MOVE = ('MOVE  ·  ↑↓←→ or hjkl Move panel   -/= Size   0 Centre   '
               'Enter/Esc Done')


def tui(screen, backend, runtime: Path, sort_mode='attention', panel=False):
    try:
        curses.curs_set(0)
    except curses.error:
        pass
    screen.keypad(True)
    screen.timeout(FRAME_MS)
    # ALL_MOUSE_EVENTS leaves the wheel out on some ncurses builds, so add the
    # wheel buttons explicitly where they exist.  Click resolution is left to
    # ncurses: with mouseinterval(0) the second press of a rapid pair can be
    # dropped before it ever reaches us, so timing them here is not reliable.
    mouse_mask = curses.ALL_MOUSE_EVENTS
    for _button in ('BUTTON4_PRESSED', 'BUTTON5_PRESSED'):
        mouse_mask |= getattr(curses, _button, 0)
    try:
        curses.mousemask(mouse_mask)
        curses.mouseinterval(DOUBLE_CLICK_MS)
    except curses.error:
        pass
    colors = make_colors()

    def attr(name):
        return colors.get(name, 0)

    poll = Poller(backend, runtime, sort_mode=sort_mode)
    poll.start()
    selected = None
    selected_idx = 0
    sidebar_top = 0
    query = ''
    searching = False
    scroll = 0
    notice = ''
    last_id = None
    moving = False
    # The sidebar normally scrolls to keep the selection in view; the wheel
    # detaches it so the list can be browsed without changing the preview.
    sidebar_follow = True
    last_click = (0.0, -1)
    # The pane keys are currently being forwarded to, if any.
    interacting = None
    pending_keys = []

    def put(y, x, s, style=0, limit=None):
        h, w = screen.getmaxyx()
        if y < 0 or y >= h or x < 0 or x >= w:
            return
        avail = w - x - (1 if y == h - 1 else 0)
        if limit is not None:
            avail = min(avail, limit)
        if avail <= 0:
            return
        try:
            screen.addstr(y, x, clip(s, avail), style)
        except curses.error:
            pass

    def move_panel(key, pan_keys=ALL_PAN_KEYS) -> bool:
        """Handle a panel move/resize key.  Returns True if it was one."""
        if key in pan_keys:
            backend.request_panel('nudge', *pan_keys[key])
        elif key in ('-', '_'):
            backend.request_panel('resize', -PAN_X, -PAN_Y)
        elif key in ('=', '+'):
            backend.request_panel('resize', PAN_X, PAN_Y)
        elif key == '0':
            backend.request_panel('center')
        else:
            return False
        return True

    def open_pane(target):
        """Switch to an agent's real pane.  Returns '' or an error message."""
        try:
            backend.jump(target)
        except BackendError as exc:
            return str(exc)
        return ''

    try:
        while True:
            if not backend.attached():
                # Nobody is looking.  Don't rebuild the frame, don't ask the
                # poller for a snapshot; just wait for the client to come back.
                screen.timeout(HIDDEN_FRAME_MS)
                try:
                    screen.get_wch()
                except curses.error:
                    pass
                continue
            screen.timeout(FRAME_MS)
            snap, previews = poll.get()
            rows = filtered(snap.panes, query)
            keys = [identity(p) for p in rows]
            if selected in keys:
                selected_idx = keys.index(selected)
            else:
                selected_idx = max(0, min(selected_idx, len(rows) - 1))
            pane = rows[selected_idx] if rows else None
            selected = identity(pane)
            if interacting and not any(r.pane_id == interacting for r in snap.panes):
                interacting = None
                poll.set_interactive(False)
                notice = 'That agent is gone; stopped interacting.'
            if selected != last_id:
                scroll = 0
                notice = ''
                last_id = selected
            poll.select(pane)

            h, w = screen.getmaxyx()
            screen.erase()
            if h < 12 or w < 55:
                # Must not become a dead end: a panel shrunk too small still has
                # to accept the keys that make it bigger again.
                put(0, 0, 'Agent inbox — panel too small (needs 55 × 12)')
                put(2, 0, '=  grow     0  reset size     q  hide' if panel
                    else 'Esc / q to close')
                screen.refresh()
                try:
                    key = screen.get_wch()
                except curses.error:
                    continue
                if key in ('q', '\x1b'):
                    if panel:
                        backend.hide_panel()
                    else:
                        break
                elif panel:
                    move_panel(key)
                continue

            left = max(20, min(42, round(w * 0.28)))
            right = w - left - 3
            attention = sum(1 for p in snap.panes
                            if p.state in ('needs_input', 'error'))

            put(0, 1, 'AI AGENT INBOX', attr('accent') | curses.A_BOLD)
            count = (f'{len(rows)}/{len(snap.panes)} agents' if query
                     else f'{len(snap.panes)} agents')
            head = f'{count}  |  ' + (f'{attention} need attention' if attention
                                      else 'LIVE')
            put(0, max(left + 2, w - len(head) - 2), head,
                attr('attention') if attention else attr('quiet'))
            put(1, 0, '─' * w, attr('quiet'))
            header = ('/ ' + query + ('█' if searching else '')
                      if query or searching else 'AGENTS   / filter')
            put(2, 1, header, attr('accent'), left - 2)
            for y in range(2, h - 2):
                put(y, left, '│', attr('quiet'))

            capacity = max(1, (h - 5) // SIDEBAR_ROW_HEIGHT)
            if sidebar_follow:
                if selected_idx < sidebar_top:
                    sidebar_top = selected_idx
                if selected_idx >= sidebar_top + capacity:
                    sidebar_top = selected_idx - capacity + 1
            sidebar_top = max(0, min(sidebar_top, max(0, len(rows) - capacity)))

            for i, r in enumerate(rows[sidebar_top:sidebar_top + capacity], sidebar_top):
                y = SIDEBAR_FIRST_ROW + (i - sidebar_top) * SIDEBAR_ROW_HEIGHT
                is_sel = i == selected_idx
                if is_sel:
                    for line in range(3):
                        put(y + line, 0, ' ' * left, attr('selected'), left)
                base = attr('selected') if is_sel else 0
                mark = '● ' if r.manual_mark else ''
                put(y, 1, ('› ' if is_sel else '  ') + mark + r.label,
                    base | curses.A_BOLD, left - 2)
                put(y + 1, 3, r.project, base, left - 4)
                status = (f'{STATE_GLYPH.get(r.state, "·")} '
                          f'{STATE_LABEL.get(r.state, r.state)} · {r.location}')
                put(y + 2, 3, status, base if is_sel else attr(state_color(r.state)),
                    left - 4)
            if len(rows) > capacity:
                put(h - 3, 1,
                    f'{sidebar_top + 1}–{min(len(rows), sidebar_top + capacity)}'
                    f' of {len(rows)}', attr('quiet'), left - 2)

            x = left + 2
            viewport = max(1, h - 8)
            if pane:
                put(2, x, pane.label + '  /  ' + pane.project,
                    attr('accent') | curses.A_BOLD, right)
                put(3, x, pane.location + '  •  ' + pane.cwd, attr('quiet'), right)
                put(4, x, '─' * right, attr('quiet'), right)
                raw, err = previews.get(selected, ('Loading live preview…', ''))
                if err:
                    raw = 'Preview unavailable: ' + err
                lines = []
                for line in raw.rstrip('\n').split('\n'):
                    lines.extend(wrap(line, right))
                max_scroll = max(0, len(lines) - viewport)
                scroll = max(0, min(scroll, max_scroll))
                end = len(lines) - scroll
                start = max(0, end - viewport)
                for i, line in enumerate(lines[start:end]):
                    put(5 + i, x, line, 0, right)
                if scroll:
                    put(h - 3, x,
                        f'History · {scroll} lines from live bottom  |  End: live',
                        attr('attention'), right)
                else:
                    put(h - 3, x,
                    'LIVE  •  typing goes to this agent'
                    if interacting == pane.pane_id else
                    'READ ONLY  •  Enter to interact, Ctrl-Enter to open the pane',
                    attr('accent') if interacting == pane.pane_id
                    else attr('quiet'), right)
            else:
                msg = ('Scanning tmux panes…' if not snap.ready else
                       ('No matching agents' if query else 'No agent panes found'))
                put(3, x, msg, attr('accent') | curses.A_BOLD, right)
                if snap.ready and not query:
                    put(5, x, 'Start Claude Code, Codex, OpenCode or Copilot CLI '
                              'in a tmux pane,', 0, right)
                    put(6, x, 'or mark a pane manually with prefix + m M.', 0, right)

            put(h - 2, 0, '─' * w, attr('quiet'))
            footer = notice or ('Refresh error: ' + snap.error if snap.error else
                                'Filter: type to narrow · Enter apply · Esc clear'
                                if searching else FOOTER_MOVE if moving else
                                FOOTER_INTERACT if interacting else
                                (FOOTER_PANEL if panel else FOOTER_PLAIN))
            put(h - 1, 1, footer,
                attr('error') if notice or snap.error else
                attr('accent') | curses.A_BOLD if moving or interacting
                else attr('quiet'))
            screen.refresh()

            try:
                key = read_key(screen, pending_keys, FRAME_MS)
            except curses.error:
                continue
            notice = ''

            # Interaction mode: everything except the exit key belongs to the
            # agent, so it is handled before any of the UI's own bindings.
            if interacting:
                if key == INTERACT_EXIT:
                    interacting = None
                    poll.set_interactive(False)
                elif key == CTRL_ENTER:
                    # Only the unambiguous chord opens the pane from here: a
                    # printable key like "o" is text the agent should receive.
                    notice = open_pane(pane) if pane else 'No agent selected.'
                    if not notice:
                        interacting = None
                        poll.set_interactive(False)
                        if panel:
                            backend.hide_panel()
                            continue
                        break
                else:
                    try:
                        backend.send_key(interacting, key)
                    except BackendError as exc:
                        notice = str(exc)
                        interacting = None
                        poll.set_interactive(False)
                continue

            if key == curses.KEY_MOUSE:
                try:
                    _, mx, my, _, bstate = curses.getmouse()
                except curses.error:
                    continue
                in_sidebar = mx < left
                wheel_up = bstate & getattr(curses, 'BUTTON4_PRESSED', 0)
                wheel_down = bstate & getattr(curses, 'BUTTON5_PRESSED', 0)

                if wheel_up or wheel_down:
                    if in_sidebar:
                        # Browse the list without disturbing the selection.
                        sidebar_follow = False
                        step = -WHEEL_LIST_ROWS if wheel_up else WHEEL_LIST_ROWS
                        sidebar_top = max(0, min(sidebar_top + step,
                                                 max(0, len(rows) - capacity)))
                    else:
                        # The preview is anchored to the live bottom, so
                        # scrolling back means a larger offset.
                        scroll = max(0, scroll + (WHEEL_PREVIEW_LINES if wheel_up
                                                 else -WHEEL_PREVIEW_LINES))
                    continue

                # Terminals differ in whether they deliver a resolved click or
                # a raw press, so accept either.
                clicked_button = bstate & (curses.BUTTON1_PRESSED
                                           | curses.BUTTON1_CLICKED
                                           | getattr(curses,
                                                     'BUTTON1_DOUBLE_CLICKED', 0))
                if clicked_button and in_sidebar:
                    clicked = row_at(my, sidebar_top)
                    if 0 <= clicked < len(rows):
                        now_click = time.monotonic()
                        was, where = last_click
                        double = (clicked == where
                                  and now_click - was <= DOUBLE_CLICK_SECONDS)
                        selected_idx = clicked
                        selected = keys[clicked]
                        sidebar_follow = True
                        searching = False
                        last_click = (now_click, clicked)
                        if double or bstate & getattr(
                                curses, 'BUTTON1_DOUBLE_CLICKED', 0):
                            notice = open_pane(rows[clicked])
                            if not notice:
                                if panel:
                                    backend.hide_panel()
                                    continue
                                break
                continue

            if searching:
                if key in ('\n', '\r', curses.KEY_ENTER):
                    searching = False
                elif key == '\x1b':
                    searching = False
                    query = ''
                    selected_idx = 0
                elif key in (curses.KEY_BACKSPACE, '\b', '\x7f'):
                    query = query[:-1]
                elif isinstance(key, str) and key.isprintable():
                    query += key
                continue

            if moving:
                if not move_panel(key, MOVE_MODE_KEYS) and key in (
                        '\n', '\r', curses.KEY_ENTER, '\x1b', 'm', 'q'):
                    moving = False
                continue

            if panel and key == 'm':
                moving = True
                continue

            if key in ('q', '\x1b'):
                if query and key == '\x1b':
                    query = ''
                    continue
                if panel:
                    # Hide, but keep this process (and its selection, filter and
                    # activity history) warm so reopening is instant.
                    backend.hide_panel()
                    continue
                break
            if key == 'Q':
                if panel:
                    backend.request_panel('kill')
                break
            if key == '/':
                searching = True
                continue
            if key in (curses.KEY_UP, 'k') and rows:
                selected_idx = max(0, selected_idx - 1)
                selected = keys[selected_idx]
                sidebar_follow = True
            elif key in (curses.KEY_DOWN, 'j') and rows:
                selected_idx = min(len(rows) - 1, selected_idx + 1)
                selected = keys[selected_idx]
                sidebar_follow = True
            elif key == curses.KEY_PPAGE:
                scroll += max(1, viewport - 1)
            elif key == curses.KEY_NPAGE:
                scroll = max(0, scroll - max(1, viewport - 1))
            elif key == curses.KEY_END:
                scroll = 0
            elif key == curses.KEY_HOME:
                scroll = max(0, len(lines) - viewport) if pane else 0
            elif panel and move_panel(key, PAN_KEYS):
                continue
            elif key in ('\n', '\r', curses.KEY_ENTER) and pane:
                # Talk to the agent from here rather than switching to it.
                interacting = pane.pane_id
                poll.set_interactive(True)
                scroll = 0
            elif key in (CTRL_ENTER, 'o') and pane:
                notice = open_pane(pane)
                if not notice:
                    if panel:
                        backend.hide_panel()
                        continue
                    break
    finally:
        poll.close()


# How far one nudge moves the panel, in cells.
PAN_X = 6
PAN_Y = 3


def _pan_table(left, right, up, down) -> dict:
    return {left: (-PAN_X, 0), right: (PAN_X, 0),
            up: (0, -PAN_Y), down: (0, PAN_Y)}


# Shift+arrows and H/J/K/L pan the panel directly, for people who want a
# one-key nudge.  Alt+<key> is deliberately avoided: it reaches curses as a bare
# ESC prefix, which collides with "close".
PAN_KEYS = {**_pan_table(curses.KEY_SLEFT, curses.KEY_SRIGHT,
                         curses.KEY_SR, curses.KEY_SF),
            **_pan_table('H', 'L', 'K', 'J')}

# Inside move mode the plain arrows and hjkl pan instead, so moving the panel
# needs no modifier keys at all.
MOVE_MODE_KEYS = {**_pan_table(curses.KEY_LEFT, curses.KEY_RIGHT,
                               curses.KEY_UP, curses.KEY_DOWN),
                  **_pan_table('h', 'l', 'k', 'j')}

# Both tables are accepted wherever the panel can be moved, so a nudge works
# with or without modifiers and the "panel too small" screen is never a dead
# end.
ALL_PAN_KEYS = {**PAN_KEYS, **MOVE_MODE_KEYS}


def read_panel(runtime: Path) -> dict:
    try:
        with open(runtime / PANEL_FILE, encoding='utf-8') as fh:
            data = json.load(fh)
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


# Enough samples to see output move, close enough together to stay responsive.
SCAN_SAMPLES = 3
SCAN_INTERVAL = 0.6


def scan_once(backend, runtime: Path, sort_mode='attention') -> list:
    """Sample the panes a few times so running vs idle is observed, not guessed."""
    poll = Poller(backend, runtime, sort_mode=sort_mode)
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        for i in range(SCAN_SAMPLES):
            if i:
                time.sleep(SCAN_INTERVAL)
            poll.refresh(pool)
    return poll.get()[0].panes


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--client', default='', help='invoking tmux client name')
    parser.add_argument('--socket', default='', help='exact tmux server socket path')
    parser.add_argument('--panel-session', default='',
                        help='hidden session hosting the panel (excluded from scans)')
    parser.add_argument('--runtime-dir', required=True,
                        help='per-server agentmon runtime dir (from agent-common.sh)')
    parser.add_argument('--panel-socket', default='',
                        help='socket of the server hosting the panel session')
    parser.add_argument('--sort', default='attention', choices=['attention', 'location'])
    parser.add_argument('--panel', action='store_true',
                        help='run the UI as the tmux-revive floating panel')
    parser.add_argument('--list', action='store_true',
                        help='print detected agent panes as JSON')
    parser.add_argument('--scan', action='store_true',
                        help='refresh state.json and exit')
    parser.add_argument('--jump', action='store_true',
                        help='switch to the agent most in need of attention')
    args = parser.parse_args()

    if args.panel and not args.panel_socket:
        parser.error('--panel needs --panel-socket: without it the UI would '
                     'detach clients on the agents\' own server')

    runtime = Path(args.runtime_dir)
    try:
        backend = Tmux(runtime, args.socket, args.client, args.panel_session,
                       args.panel_socket)
        if args.panel and not args.client:
            args.client = read_panel(runtime).get('client', '')
            backend.client = args.client
        backend.resolve_client(required=args.jump)

        if args.list:
            print(json.dumps(
                [dataclasses.asdict(p) for p in scan_once(backend, runtime, args.sort)],
                indent=2))
            return 0

        if args.scan:
            scan_once(backend, runtime, args.sort)
            return 0

        if args.jump:
            rows = sort_rows(scan_once(backend, runtime, args.sort), 'attention')
            if not rows:
                print('agent-inbox: no agent panes found', file=sys.stderr)
                return 1
            backend.jump(rows[0])
            return 0

        curses.wrapper(tui, backend, runtime, args.sort, args.panel)
        return 0
    except (BackendError, OSError, curses.error) as exc:
        print('agent-inbox: ' + str(exc), file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        return 130


if __name__ == '__main__':
    raise SystemExit(main())
