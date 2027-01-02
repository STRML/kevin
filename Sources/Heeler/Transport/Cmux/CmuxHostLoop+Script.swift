extension CmuxHostLoop {
    /// Runs under macOS's own Python 3.9 with the standard library alone.
    static let program = #"""
import contextlib
import ctypes
import errno
import fcntl
import json
import math
import os
import pwd
import re
import select
import signal
import socket
import stat
import struct
import subprocess
import sys
import time
import unicodedata
import uuid

_REAL_SUBPROCESS_RUN = subprocess.run

TIMING = {
    "poll": 1.0 / 15,
    # Never slower, however quiet the Host: a title's spinner, the Helper's statuses and output all
    # show an agent working only to a listing that falls inside its turn, and cmux need not announce one.
    "list": 1.0,
    "renew": 1.0,
    "heartbeat": 5.0,
    "silence": 30.0,
    "backoff": [0.5, 1.0, 2.0, 4.0, 8.0, 10.0],
    "call": 5.0,
    # A size renewed this recently is one cmux still knows, and a bare clear gives it back.
    "fresh": 4.0,
    "guard": [0.5, 1.0, 3.0, 10.0, 30.0],
    "environments": 5.0,
    # How long a launch file, which holds a terminal's environment, waits for that terminal's shell.
    "launch": 120.0,
    # How often the Helper's summaries are looked at, and how often a change to them or to titles
    # alone is sent.
    "summaries": 1.0,
    "summary_gap": 2.0,
    # How long to wait before asking cmux for its boot again, and how long it has to answer.
    "boot_retry": 30.0,
    "boot_call": 1.0,
    # How often to re-walk git repository metadata for unchanged working directories.
    "git_cache": 20.0,
    "tree": 10.0,
    "processes": 3.0,
    "sweep": 60.0,
    # How old the summaries file may be: the Helper keeps writing it while it runs.
    "summary_age": 90.0,
    # Raw wheel events, one SGR event a command, stay off until cmux is known not to queue them.
    "raw_wheel": False,
    # The least time between two wheel reservations on one surface, on any loop of this Mac.
    "wheel_gap": 0.016,
    # After a scroll or wheel the pane is replayed this often, for this long, and a boosted
    # attachment sends a changed screen at most this often.
    "boost_gap": 1.0 / 60,
    "boost_for": 0.6,
    "boost_emit": 0.04,
}
# What cmux answers when there is no longer a size to give back.
GONE = ("not_found", "detached")
# Commands that only give a size back. Doing one late harms nothing, and dropping one leaves
# the Mac's pane small.
RELEASES = ("detach", "clear_viewport")
DEFAULT_SOCKET = "~/.local/state/cmux/cmux.sock"
DEFAULT_STATE = "~/.cache/kevin-cmux"
COMMAND_LIMIT = 4 * 1024 * 1024
# Past this much unread output no further command is taken, so replies are never dropped.
OUTPUT_LIMIT = 512 * 1024
# How often the loop may press one size on cmux, by nudging it or by setting the pane's policy
# again, before the pane has held that size for CONVERGED_FOR seconds.
RECOVERY_BUDGET = 16
CONVERGED_FOR = 30.0
# The most one command scrolls. A unit moves a pane's own view three rows, the Mac's view with
# it, or sends a program that reads the mouse three wheel events.
SCROLL_LIMIT = 10
# How many commands one turn of the loop takes before it polls.
DISPATCH_TURN = 4
# The modes in which a program reads the mouse. Without one, cmux turns a wheel into arrow keys on
# an alternate screen, and moves the Mac's view on a normal one.
MOUSE_MODES = (1000, 1002, 1003)
# Every replay reads the rows a program is writing to, wherever the Mac has scrolled to, with as
# much history above them as a plain replay gives.
LIVE_SCREEN = {"anchor": "screen", "max_scrollback_rows": 240}
INITIAL_SCROLLBACK_ROWS = 2000
# What the Helper writes about each pane for the app to show beside its name.
SUMMARY_LIMIT = 256 * 1024
SUMMARY_KINDS = ("ask", "said", "prompt", "error")
HELPER_STATUSES = ("blocked", "error", "working", "idle")
PROMPT_EVENTS = [
    "agent.hook.PermissionRequest",
    "agent.hook.AskUserQuestion",
    "agent.hook.ExitPlanMode",
    "agent.hook.Notification",
    "agent.hook.PostToolUse",
    "agent.hook.Stop",
    "agent.hook.UserPromptSubmit",
    "agent.hook.PreInvocation",
    "notification.created",
    "program_status.changed",
    "sidebar.metadata.updated",
]
CMUX_WORKING_WORDS = (
    "running", "waiting", "reading", "editing", "writing", "searching", "search", "grep",
    "fetching", "web", "working", "thinking",
)
SUMMARY_BYTES = 700
SUMMARY_FORBIDDEN = frozenset("\u202a\u202b\u202c\u202d\u202e\u2066\u2067\u2068\u2069\u200e\u200f\u061c")
NAME = re.compile(r"[A-Za-z0-9-]{1,64}\Z")
IDENTIFIER = re.compile(r"[0-9a-f]{32}\Z")
SURFACE_VARIABLE = re.compile(
    r"(?<!\S)CMUX_SURFACE_ID=([0-9A-Fa-f]{8}-(?:[0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12})(?!\S)")
CMUX_TUI_TERMINAL_VARIABLE = re.compile(r"(?<!\S)CMUX_TUI_TERMINAL_ID=([^\s]+)(?!\S)")
EXIT_FLUSH_SECONDS = 1.0
PS_COLUMNS = "pid=,pgid=,tpgid=,tty=,lstart=,comm="
PS_ENVIRONMENTS = ("/bin/ps", "-axEww", "-o", "pid=,ppid=,tty=,command=")
VARIABLE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*\Z")
# One line that POSIX shells and fish read alike, so the login shell's PATH reaches the program.
# The variable holds a file's path; the environment's values stay in the file.
LAUNCH = "exec /bin/sh \"$KEVIN_LAUNCH\""
# Others, csh among them, take no command beside their login flag.
LOGIN_SHELLS = ("sh", "bash", "zsh", "dash", "ksh", "fish")

UUID = re.compile(r"[0-9A-Fa-f]{8}-(?:[0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}\Z")

# What the app calls a key, and what `surface.send_key` calls it.
KEYS = {
    "enter": "enter",
    "escape": "escape",
    "tab": "tab",
    "space": "space",
    "shift-tab": "shift+tab",
    "shift-enter": "shift+enter",
    "alt-enter": "alt+enter",
    "backspace": "backspace",
    "delete": "delete",
    "up": "up",
    "down": "down",
    "left": "left",
    "right": "right",
    "home": "home",
    "end": "end",
    "page-up": "pageup",
    "page-down": "pagedown",
}
# cmux presses a modified key only for these and the letters: no Home, End, Page or function keys.
MODIFIABLE = (
    "enter", "escape", "tab", "space", "backspace", "delete", "up", "down", "left", "right", "\\",
) + tuple("abcdefghijklmnopqrstuvwxyz")
MODIFIERS = {"ctrl", "shift", "alt"}
# Typed as their bytes: cmux names no Ctrl-], and sends Ctrl-I and Ctrl-M as kitty sequences even
# to a program that reads a legacy keyboard.
TYPED_KEYS = {"ctrl-]": "\x1d", "ctrl-i": "\t", "ctrl-m": "\r"}

# What this script does that an older one did not, named in the reply to `attach`. A reply to typed
# input or a key names the screens out when it was sent (`after_seq`) only where `typed_fence` is here.
FEATURES = ("typed_fence",)

# cmux advances these for every capture, whether or not the screen changed.
CAPTURE_COUNTERS = (
    "render_revision",
    "terminal_theme_revision",
    "state_seq",
    "applied_input_sequence",
    "delta_base_render_revision",
    "delta_base_history_rows",
)

GROUP_KEYS = ("id", "name", "is_collapsed", "is_pinned")
WORKSPACE_KEYS = (
    "id", "window_id", "title", "current_directory", "is_selected", "is_pinned", "group_id",
    "has_unread", "unread_count", "preview", "preview_at", "last_activity_at",
)
TERMINAL_KEYS = (
    "id", "title", "current_directory", "is_focused", "is_ready", "agent_source", "agent_state",
)
OPTIONAL_TERMINAL_KEYS = (
    "surface_kind", "acpmux_session_id", "acpmux_harness", "pending_dialog",
)

CMUX_NEXT_APP_SOCKET_ORDER = (
    "cmux.sock",
    "cmux-nightly.sock",
    "cmux-nightly-cmux-next.sock",
    "cmux-rc.sock",
    "cmux-staging.sock",
)
CMUX_TUI_SESSION_ORDER = (
    "cmux-app.sock",
    "cmux-app-nightly.sock",
    "cmux-app-cmux-next.sock",
    "cmux-app-rc.sock",
    "cmux-app-staging.sock",
)


def cmux_next_uuid(kind, raw_id):
    """Deterministic RFC 4122 UUIDv5 matching Swift and Node byte-for-byte."""
    value = str(raw_id or "")
    if UUID.match(value):
        return value.upper()
    return str(uuid.uuid5(uuid.NAMESPACE_DNS, "cmux-next:%s:%s" % (kind, value))).upper()


class Unavailable(Exception):
    def __init__(self, reason, detail):
        super().__init__(detail)
        self.reason = reason
        self.detail = detail


class Lost(Exception):
    pass


class Failure(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code
        self.message = message


# Run after the profile, which can put other directories ahead of the wrappers cmux seeds into PATH
# to follow its agents. Only a directory this user alone can write is trusted.
SHIMS = r"""for _kevin_root in "$CMUX_CLAUDE_WRAPPER_SHIM_ROOT" "$CMUX_AGENT_COMMAND_SHIM_ROOT"; do
  case $_kevin_root in /*) ;; *) continue ;; esac
  [ -d "$_kevin_root" ] && [ ! -L "$_kevin_root" ] && [ -O "$_kevin_root" ] || continue
  [ -z "$(/usr/bin/find "$_kevin_root" -prune \( -perm -020 -o -perm -002 \))" ] || continue
  PATH="$_kevin_root:$PATH"
done
export PATH"""
# cmux learns a pane's tty from its shell's prompt hooks, which a program started this way never runs.
REPORT_TTY = r"""if [ -n "$CMUX_PANEL_ID" ] && [ -n "$CMUX_SOCKET_PATH" ] && _kevin_tty=$(/usr/bin/tty); then
  printf 'report_tty %s --tab=%s --panel=%s\n' "${_kevin_tty##*/}" "$CMUX_TAB_ID" "$CMUX_PANEL_ID" |
    /usr/bin/nc -U -w 1 "$CMUX_SOCKET_PATH" >/dev/null 2>&1 &
fi"""


def host_now():
    """Seconds on a clock every process of this Mac shares and sleep does not stop."""
    return time.clock_gettime(time.CLOCK_MONOTONIC)


class State:
    """What the loops of one Mac tell each other, in a directory only its user reads."""

    # Outlasts the one request to cmux that a holder of `policy_lock` makes.
    policy_wait = TIMING["call"] + 1.0

    def __init__(self, directory):
        self.directory = directory

    def prepare(self):
        os.makedirs(self.directory, mode=0o700, exist_ok=True)
        os.chmod(self.directory, 0o700)

    def sweep(self, lifetime):
        """Removes the launch files whose terminals never read them."""
        try:
            for name in os.listdir(self.directory):
                path = os.path.join(self.directory, name)
                if name.startswith("launch-") and os.stat(path).st_mtime < time.time() - lifetime:
                    self.remove(path)
        except OSError:
            pass

    def reserve_wheel(self, surface, gap):
        """Takes the next wheel on `surface` for this loop, or refuses it. Under a lock that is never
        waited for, the time of the last reservation is read and, if `gap` seconds have passed, this
        one is written: so two loops of this Mac cannot both reserve inside the gap. The time is
        written before the call that uses it, so an attempt whose answer is lost still counts. It
        bounds when wheels are dispatched, not the order they reach cmux in. The file is one of a
        few bytes a terminal and is never removed: removing it while another loop holds it open
        would let a third loop lock a new file and bypass the stamp."""
        descriptor = self.open_lock("wheel-" + surface)
        try:
            try:
                fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError:
                raise Failure("paced", "Another wheel is being reserved for this terminal")
            now = host_now()
            try:
                last = float(os.read(descriptor, 64).decode("ascii", "replace") or "-1e9")
            except (OSError, ValueError):
                last = -1e9
            # A time ahead of now is from before a restart of this Mac.
            if 0 <= now - last < gap:
                raise Failure("paced", "A wheel was sent to this terminal a moment ago")
            try:
                os.lseek(descriptor, 0, os.SEEK_SET)
                os.ftruncate(descriptor, 0)
                os.write(descriptor, repr(now).encode("ascii"))
            except OSError as error:
                raise Failure("host_state", str(error))
        finally:
            os.close(descriptor)

    def open_lock(self, name):
        try:
            return os.open(
                os.path.join(self.directory, name), os.O_RDWR | os.O_CREAT | getattr(os, "O_NOFOLLOW", 0), 0o600)
        except OSError as error:
            raise Failure("host_state", str(error))

    @contextlib.contextmanager
    def policy_lock(self, surface):
        """Held from reading whose claim a pane is under until the size policy that follows from it
        is set. A successor claims before it asks for the lock, so its policy always lands last.
        Never fork inside it: the child would keep it. The file stays, as the wheel's does."""
        descriptor = self.open_lock("policy-" + surface)
        try:
            deadline = time.monotonic() + self.policy_wait
            while True:
                try:
                    fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except OSError:
                    if time.monotonic() >= deadline:
                        raise Failure("host_state", "Another connection is changing this terminal's size policy")
                    time.sleep(0.01)
            yield
        finally:
            os.close(descriptor)

    def create(self, text, prefix, suffix=""):
        """A new 0600 file holding `text`."""
        try:
            for _ in range(16):
                path = os.path.join(self.directory, "%s%s%s" % (prefix, os.urandom(8).hex(), suffix))
                try:
                    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
                    break
                except FileExistsError:
                    continue
            else:
                raise OSError(errno.EEXIST, "could not allocate unique file")
            with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
                handle.write(text)
        except OSError as error:
            raise Failure("host_state", str(error))
        return path

    def write(self, name, text):
        path = self.create(text, "new-")
        try:
            os.replace(path, os.path.join(self.directory, name))
        except OSError as error:
            raise Failure("host_state", str(error))

    def read(self, name):
        try:
            with open(os.path.join(self.directory, name), encoding="utf-8") as handle:
                return handle.read()
        except OSError:
            return None

    def remove(self, path):
        try:
            os.remove(path)
        except OSError:
            pass

    def discard(self, name):
        self.remove(os.path.join(self.directory, name))

    def names(self):
        try:
            return os.listdir(self.directory)
        except OSError as error:
            raise Failure("host_state", str(error))

    def revoked(self, client, surface):
        return self.read(revocation(client, surface)) is not None

    def note_size(self, surface, participant):
        """Kept until the size is known to be gone: only a viewer with one can be disconnected,
        and any later exec can still ask cmux whether it was."""
        self.write(size_record(surface, participant), "")

    def forget_size(self, surface, participant):
        self.discard(size_record(surface, participant))

    def sizes(self, client, surface):
        """The names this client may still size `surface` under."""
        prefix = size_record(surface, participant_of(client, ""))
        start = len(size_record(surface, ""))
        # One client's name can begin another's, so what follows must be an attachment and no more.
        return [
            name[start:] for name in self.names()
            if name.startswith(prefix) and IDENTIFIER.match(name[len(prefix):])]

    def disconnected(self, client, surface, participant):
        """The Mac disconnected a size this client made, which counts unless the user has
        reopened the terminal since."""
        if self.read(size_record(surface, participant)) is None:
            return False
        self.write(revocation(client, surface), "revoked")
        self.forget_size(surface, participant)
        return True

    def reopen(self, client, surface):
        for participant in self.sizes(client, surface):
            self.forget_size(surface, participant)
        self.discard(revocation(client, surface))


def revocation(client, surface):
    return "revoked-%s-%s" % (client, surface)


def size_record(surface, participant):
    return "sized-%s-%s" % (surface, participant)


def _is_owned_unix_socket(path):
    try:
        st = os.stat(path)
    except OSError:
        return False
    return stat.S_ISSOCK(st.st_mode) and st.st_uid == os.getuid()


def _ordered_sockets_in_dir(directory, preferred_names, prefix_filter=None):
    try:
        names = os.listdir(directory)
    except OSError:
        return []
    found = []
    for name in names:
        if not name.endswith(".sock"):
            continue
        if prefix_filter is not None and not name.startswith(prefix_filter):
            continue
        full = os.path.join(directory, name)
        try:
            st = os.stat(full)
        except OSError:
            continue
        if not stat.S_ISSOCK(st.st_mode) or st.st_uid != os.getuid():
            continue
        try:
            rank = preferred_names.index(name)
        except ValueError:
            rank = len(preferred_names) if name.startswith("cmux-app") else len(preferred_names) + 1
        found.append((rank, -st.st_mtime, full))
    found.sort()
    return [full for _, _, full in found]


def _discover_cmux_next_app_sockets():
    candidates = []
    explicit = os.environ.get("CMUX_NEXT_SOCKET_PATH")
    if explicit and _is_owned_unix_socket(explicit):
        candidates.append(explicit)
    state_dir = os.path.expanduser("~/.local/state/cmux-next")
    for path in _ordered_sockets_in_dir(state_dir, CMUX_NEXT_APP_SOCKET_ORDER, prefix_filter="cmux"):
        if path not in candidates:
            candidates.append(path)
    return candidates


def _discover_cmux_tui_sockets():
    candidates = []
    for env_key in ("CMUX_TUI_SOCKET", "CMUX_MUX_SOCKET"):
        explicit = os.environ.get(env_key)
        if explicit and explicit not in candidates and _is_owned_unix_socket(explicit):
            candidates.append(explicit)
    uid = os.getuid()
    dirs = []
    for base in (os.environ.get("DARWIN_USER_TEMP_DIR"), os.environ.get("TMPDIR"), "/tmp"):
        if base:
            d = os.path.join(base, "cmux-tui-%d" % uid)
            if d not in dirs:
                dirs.append(d)
    for d in dirs:
        for path in _ordered_sockets_in_dir(d, CMUX_TUI_SESSION_ORDER):
            if path not in candidates:
                candidates.append(path)
    return candidates


def _open_unix_socket(path, timeout):
    if os.stat(path).st_uid != os.getuid():
        raise Unavailable("foreign_socket", "Another user owns " + path)
    connection = socket.socket(socket.AF_UNIX)
    connection.settimeout(timeout)
    try:
        connection.connect(path)
    except OSError as error:
        connection.close()
        if error.errno is None:
            raise OSError("%s: %s" % (error, path))
        raise OSError(error.errno, error.strerror, path)
    return connection


def _probe_cmux_next_app(app_path):
    try:
        conn = _open_unix_socket(app_path, min(1.5, TIMING["call"]))
    except (OSError, Unavailable):
        return None
    try:
        req = {"id": "k-probe", "method": "agent.acpmux", "params": {"include_daemon": True}}
        conn.sendall((json.dumps(req, separators=(",", ":")) + "\n").encode("utf-8"))
        buf = b""
        deadline = time.monotonic() + min(1.5, TIMING["call"])
        while b"\n" not in buf and len(buf) < 65536:
            rem = deadline - time.monotonic()
            if rem <= 0:
                return None
            conn.settimeout(rem)
            chunk = conn.recv(65536)
            if not chunk:
                return None
            buf += chunk
        frame = json.loads(buf.split(b"\n", 1)[0])
        if isinstance(frame, dict) and frame.get("ok") is True and isinstance(frame.get("result"), dict):
            return frame["result"]
    except (OSError, ValueError):
        return None
    finally:
        try:
            conn.close()
        except OSError:
            pass
    return None


def _probe_cmux_tui_connection(daemon_path):
    conn = _open_unix_socket(daemon_path, TIMING["call"])
    try:
        conn.sendall(b'{"id":1,"cmd":"identify"}\n')
        buf = b""
        deadline = time.monotonic() + min(2.0, TIMING["call"])
        while b"\n" not in buf and len(buf) < 65536:
            rem = deadline - time.monotonic()
            if rem <= 0:
                conn.close()
                return None, None, b""
            conn.settimeout(rem)
            chunk = conn.recv(65536)
            if not chunk:
                conn.close()
                return None, None, b""
            buf += chunk
        line, rest = buf.split(b"\n", 1)
        frame = json.loads(line)
        if isinstance(frame, dict) and frame.get("ok") is True:
            data = frame.get("data") or {}
            if isinstance(data, dict) and data.get("app") == "cmux-tui":
                return conn, data, rest
    except (OSError, ValueError):
        pass
    try:
        conn.close()
    except OSError:
        pass
    return None, None, b""


def _connect_cmux_next(app_candidates, daemon_candidates):
    app_socket = None
    acpmux_socket = None
    resolved_daemons = []
    for candidate_app in app_candidates:
        info = _probe_cmux_next_app(candidate_app)
        if info is not None:
            app_socket = candidate_app
            if isinstance(info.get("socket_path"), str) and info["socket_path"]:
                acpmux_socket = info["socket_path"]
            if isinstance(info.get("daemon_socket_path"), str) and info["daemon_socket_path"]:
                resolved_daemons.append(info["daemon_socket_path"])
            break
    for candidate_daemon in daemon_candidates:
        if candidate_daemon not in resolved_daemons:
            resolved_daemons.append(candidate_daemon)
    if acpmux_socket is None:
        default_acp = os.path.expanduser("~/.acpmux/acpmux.sock")
        if _is_owned_unix_socket(default_acp):
            acpmux_socket = default_acp
    for daemon_path in resolved_daemons:
        try:
            conn, identify, leftover = _probe_cmux_tui_connection(daemon_path)
        except Unavailable:
            raise
        except OSError:
            continue
        if conn is not None:
            meta = {
                "backend": "cmux-next",
                "app_socket": app_socket,
                "acpmux_socket": acpmux_socket,
                "identify": identify,
                "leftover": leftover,
            }
            return conn, daemon_path, meta
    return None


def connect_socket():
    # 1. Explicit classic override.
    explicit_classic = os.environ.get("CMUX_SOCKET_PATH")
    if explicit_classic:
        connection = _open_unix_socket(explicit_classic, TIMING["call"])
        return connection, explicit_classic

    # 2. Explicit cmux-next override.
    explicit_next_app = os.environ.get("CMUX_NEXT_SOCKET_PATH")
    explicit_tui = [
        p for p in (os.environ.get("CMUX_TUI_SOCKET"), os.environ.get("CMUX_MUX_SOCKET"))
        if p and _is_owned_unix_socket(p)
    ]
    if explicit_next_app or explicit_tui:
        app_list = [explicit_next_app] if (explicit_next_app and _is_owned_unix_socket(explicit_next_app)) else []
        found = _connect_cmux_next(app_list, explicit_tui)
        if found is not None:
            return found

    # 3. Production cmux-next (~/.local/state/cmux-next/cmux.sock) when upgraded in place.
    prod_next_app = os.path.expanduser("~/.local/state/cmux-next/cmux.sock")
    if _is_owned_unix_socket(prod_next_app):
        found = _connect_cmux_next([prod_next_app], [])
        if found is not None:
            return found

    # 4. Live classic cmux (~/.local/state/cmux/cmux.sock or legacy Application Support path).
    #    Prefer an active classic cmux over side-by-side nightly/dev/debug cmux-next builds.
    classic_path = os.path.expanduser(DEFAULT_SOCKET)
    legacy = os.path.expanduser("~/Library/Application Support/cmux/cmux.sock")
    if not os.path.exists(classic_path) and os.path.exists(legacy):
        classic_path = legacy
    classic_error = None
    try:
        connection = _open_unix_socket(classic_path, TIMING["call"])
        return connection, classic_path
    except Unavailable:
        raise
    except OSError as error:
        classic_error = error

    # 5. Fallback to any live cmux-next nightly/dev/debug app or standalone cmux-tui daemon.
    found = _connect_cmux_next(_discover_cmux_next_app_sockets(), _discover_cmux_tui_sockets())
    if found is not None:
        return found

    raise classic_error


def tty_name(value):
    if not isinstance(value, str):
        return None
    name = value[5:] if value.startswith("/dev/") else value
    return name if re.fullmatch(r"(?:tty[A-Za-z0-9]+|s[0-9]+|console)", name) else None


_DARWIN_LIBC = None
_DARWIN_ARGMAX = None
_DARWIN_KINFO_STRIDE = 648
_DARWIN_WDAYS = ("Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun")
_DARWIN_MONTHS = ("Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec")


def _darwin_sysctl_handles():
    global _DARWIN_LIBC, _DARWIN_ARGMAX
    if _DARWIN_LIBC is False:
        return None, 0
    if _DARWIN_LIBC is None:
        if sys.platform != "darwin" or ctypes.sizeof(ctypes.c_void_p) != 8:
            _DARWIN_LIBC = False
            return None, 0
        try:
            libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
            libc.proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
            libc.proc_pidpath.restype = ctypes.c_int
            argmax = ctypes.c_int(0)
            argmax_sz = ctypes.c_size_t(ctypes.sizeof(argmax))
            mib = (ctypes.c_int * 2)(1, 8)  # CTL_KERN, KERN_ARGMAX
            if libc.sysctl(mib, 2, ctypes.byref(argmax), ctypes.byref(argmax_sz), None, 0) == 0 and argmax.value > 0:
                _DARWIN_ARGMAX = min(max(argmax.value, 65536), 1048576)
            else:
                _DARWIN_ARGMAX = 262144
            _DARWIN_LIBC = libc
        except OSError:
            _DARWIN_LIBC = False
            return None, 0
    return _DARWIN_LIBC, _DARWIN_ARGMAX


def _darwin_argv0(libc, pid, arg_buf):
    mib = (ctypes.c_int * 3)(1, 49, pid)  # CTL_KERN, KERN_PROCARGS2
    sz = ctypes.c_size_t(len(arg_buf))
    if libc.sysctl(mib, 3, arg_buf, ctypes.byref(sz), None, 0) != 0 or sz.value <= 4:
        return None
    data = bytes(memoryview(arg_buf)[:min(sz.value, 8192)])
    pos = data.find(b"\x00", 4)
    if pos < 0:
        return None
    while pos < len(data) and data[pos] == 0:
        pos += 1
    if pos >= len(data):
        return None
    end = data.find(b"\x00", pos)
    raw = data[pos:end] if end >= 0 else data[pos:]
    return raw.decode("utf-8", "replace") if raw else None


def _darwin_list_processes(ttys):
    libc, argmax = _darwin_sysctl_handles()
    if libc is None:
        return None
    dev_to_tty = {}
    for raw in ttys:
        name = tty_name(raw)
        if not name:
            continue
        try:
            dev_to_tty[os.stat("/dev/" + name).st_rdev] = name
        except OSError:
            pass
    if not dev_to_tty:
        return ""
    mib = (ctypes.c_int * 3)(1, 14, 0)  # CTL_KERN, KERN_PROC, KERN_PROC_ALL
    size = ctypes.c_size_t(0)
    if libc.sysctl(mib, 3, None, ctypes.byref(size), None, 0) != 0 or size.value <= 0:
        return None
    buf = (ctypes.c_byte * (size.value + 65536))()
    sz = ctypes.c_size_t(len(buf))
    if libc.sysctl(mib, 3, buf, ctypes.byref(sz), None, 0) != 0:
        return None
    if sz.value % _DARWIN_KINFO_STRIDE != 0:
        return None
    raw = bytes(memoryview(buf)[:sz.value])
    arg_buf = (ctypes.c_byte * argmax)()
    path_buf = ctypes.create_string_buffer(4096)
    lines = []
    for off in range(0, len(raw), _DARWIN_KINFO_STRIDE):
        tdev, tpgid = struct.unpack_from("<ii", raw, off + 572)
        tty = dev_to_tty.get(tdev)
        if tty is None or tpgid <= 0:
            continue
        pgid = struct.unpack_from("<i", raw, off + 564)[0]
        if pgid != tpgid:
            continue
        pid = struct.unpack_from("<i", raw, off + 40)[0]
        tv_sec = struct.unpack_from("<q", raw, off)[0]
        comm = _darwin_argv0(libc, pid, arg_buf)
        if not comm:
            n = libc.proc_pidpath(pid, path_buf, 4096)
            if n > 0:
                comm = path_buf.raw[:n].decode("utf-8", "replace")
            else:
                comm = raw[off + 243:off + 260].split(b"\x00", 1)[0].decode("utf-8", "replace")
        tm = time.gmtime(tv_sec)
        lstart = "%s %s %2d %02d:%02d:%02d %04d" % (
            _DARWIN_WDAYS[tm.tm_wday], _DARWIN_MONTHS[tm.tm_mon - 1],
            tm.tm_mday, tm.tm_hour, tm.tm_min, tm.tm_sec, tm.tm_year,
        )
        lines.append("%d %d %d %s %s %s" % (pid, pgid, tpgid, tty, lstart, comm))
    return "\n".join(lines) + ("\n" if lines else "")


def list_processes(ttys=None):
    if ttys is not None:
        names = sorted(set(filter(None, map(tty_name, ttys))))
        if not names:
            return ""
        if subprocess.run is _REAL_SUBPROCESS_RUN:
            fast = _darwin_list_processes(names)
            if fast is not None:
                return fast
        selection = ("-t", ",".join(names), "-o")
    else:
        selection = ("-axo",)
    completed = subprocess.run(
        ("/bin/ps", *selection, PS_COLUMNS),
        env=dict(os.environ, TZ="UTC", LC_ALL="C"), stdin=subprocess.DEVNULL,
        capture_output=True, timeout=TIMING["call"], check=True)
    return completed.stdout.decode("utf-8", "replace")


def list_environments():
    completed = subprocess.run(
        PS_ENVIRONMENTS, stdin=subprocess.DEVNULL, capture_output=True, timeout=TIMING["call"], check=True)
    return completed.stdout.decode("utf-8", "replace")


def ttys_by_environment(table):
    """The tty each surface's own processes are on: those with no ancestor inside the surface.

    A multiplexer, `script` or a worker with a pty of its own hands the surface's id on to
    processes on other ttys. Where two ttys still qualify, the surface gets neither.
    """
    processes = {}
    for line in table.splitlines():
        fields = line.split(None, 3)
        if len(fields) == 4 and fields[0].isdigit() and fields[1].isdigit():
            surfaces = set(SURFACE_VARIABLE.findall(fields[3]))
            for raw_term in CMUX_TUI_TERMINAL_VARIABLE.findall(fields[3]):
                surfaces.add(cmux_next_uuid("term", raw_term))
            processes[int(fields[0])] = (int(fields[1]), fields[2], frozenset(surfaces))
    found = {}
    for parent, tty, surfaces in processes.values():
        tty = tty_name(tty)
        if not tty:
            continue
        # The whole line of parents: macOS withholds some programs' environments.
        above, seen = parent, set()
        while above in processes and above not in seen:
            seen.add(above)
            above, _, inherited = processes[above]
            surfaces -= inherited
        for surface in surfaces:
            found.setdefault(surface, set()).add(tty)
    return {surface: ttys.pop() for surface, ttys in found.items() if len(ttys) == 1}


def helper_directory(environ, platform):
    """Where the Host Helper keeps its files: Application Support on a Mac, whatever
    `XDG_DATA_HOME` a login has."""
    home = environ.get("HOME") or os.path.expanduser("~")
    if platform == "darwin":
        data = home + "/Library/Application Support"
    else:
        data = environ.get("XDG_DATA_HOME", "")
        if not data.startswith("/"):
            data = home + "/.local/share"
    return data + "/kevin/host-helper"


def sound_summary(entry):
    """One pane's summary as the app takes it, or None. The text is another program's, so a
    line of it is kept only when it is plain: one line, no control or direction characters."""
    if not isinstance(entry, dict):
        return None
    kind, text, at = entry.get("k"), entry.get("text"), entry.get("at")
    if kind not in SUMMARY_KINDS or not isinstance(text, str) or not text:
        return None
    try:
        if len(text.encode("utf-8")) > SUMMARY_BYTES:
            return None
    except UnicodeEncodeError:
        return None
    if any(
            unicodedata.category(each) in ("Cc", "Cs", "Zl", "Zp") or each in SUMMARY_FORBIDDEN
            for each in text):
        return None
    # Whole milliseconds. Compared as they are: a huge one must not be turned into a float.
    if type(at) is not int or not 0 <= at < 10 ** 14:
        return None
    return {"k": kind, "text": text, "at": at}


def read_helper_panes(path, boot, parse_entry):
    """What the Helper wrote about each pane of this cmux boot, and when it last kept the file. It
    must be a file of this user that is no link, under its cap and of version 1, or nothing is
    taken from it."""
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return {}, None
    try:
        info = os.fstat(descriptor)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_size > SUMMARY_LIMIT:
            return {}, None
        data = b""
        while len(data) <= SUMMARY_LIMIT:
            chunk = os.read(descriptor, SUMMARY_LIMIT + 1 - len(data))
            if not chunk:
                break
            data += chunk
    except OSError:
        return {}, None
    finally:
        os.close(descriptor)
    if len(data) > SUMMARY_LIMIT:
        return {}, None
    try:
        document = json.loads(data)
    except (ValueError, RecursionError):
        return {}, None
    if not isinstance(document, dict) or type(document.get("v")) is not int or document["v"] != 1:
        return {}, None
    panes, wrote = document.get("panes"), document.get("wrote")
    # Whole milliseconds, like each record's time, compared as integers.
    if boot is None or document.get("boot") != boot or not isinstance(panes, dict):
        return {}, None
    if type(wrote) is not int or not 0 <= wrote < 10 ** 14:
        return {}, None
    found = {}
    for surface, entry in panes.items():
        if not isinstance(surface, str) or not UUID.match(surface) or not isinstance(entry, dict):
            continue
        parsed = parse_entry(entry)
        if parsed is None:
            continue
        session = entry.get("session")
        found[surface.upper()] = (parsed, session if isinstance(session, str) else None)
    return found, wrote


def read_summaries(path, boot):
    return read_helper_panes(path, boot, sound_summary)


def sound_status(entry):
    status = entry.get("status")
    return status if isinstance(status, str) and status in HELPER_STATUSES else None


def read_statuses(path, boot):
    return read_helper_panes(path, boot, sound_status)


CMUX_ATTENTION_WORDS = (
    "blocked", "awaiting approval", "waiting for input", "needs input",
    "error", "failed", "rate limit", "auth error", "network error",
)


def is_cmux_working_state(state):
    if not isinstance(state, str):
        return False
    words = [w for w in re.split(r"[^a-z]+", state.lower()) if w]
    return bool(words) and words[0] in CMUX_WORKING_WORDS


def is_cmux_attention_state(state):
    if not isinstance(state, str):
        return False
    words = " ".join(w for w in re.split(r"[^a-z]+", state.lower()) if w)
    if not words or is_cmux_working_state(state):
        return False
    return any(words == phrase or words.endswith(" " + phrase) for phrase in CMUX_ATTENTION_WORDS)


ALWAYS_TITLE_GLYPHS = frozenset(
    list(range(0x2800, 0x2900))
    + list(range(0x25D0, 0x25D4))
    + list(range(0x25F4, 0x25F8))
    + list(range(0x25CB, 0x25D0))
    + [0x2722, 0x2731, 0x2733, 0x2736, 0x273B, 0x273D]
)
SEPARATED_TITLE_GLYPHS = frozenset([0x00B7, 0x25C7, 0x2726, 0x2727])
ALL_TITLE_GLYPHS = ALWAYS_TITLE_GLYPHS | SEPARATED_TITLE_GLYPHS
ANIMATED_SPINNER_GLYPHS = frozenset(
    list(range(0x2800, 0x2900))
    + list(range(0x25D0, 0x25D4))
    + list(range(0x25F4, 0x25F8))
    + [0x2722, 0x2726, 0x2727, 0x2731, 0x2733, 0x2736, 0x273B, 0x273D]
)
HARNESS_TITLE_PREFIX = re.compile(r"^(OC \||π(?:-\S+)?)\s+(.*)$")
OMP_TITLE_PREFIX = re.compile(r"^π(?:-\S+)?(?:\s|$)")
OMP_PROGRAMS = frozenset({"omp", "oh-my-pi", "oh_my_pi", "pi"})
OUTPUT_ACTIVITY_PROGRAMS = OMP_PROGRAMS | frozenset({"codex"})


def is_omp_title(title):
    stripped = strip_title_spinners(title)
    return isinstance(stripped, str) and bool(OMP_TITLE_PREFIX.match(stripped))


def _is_title_glyph_boundary(text, index):
    if index >= len(text):
        return True
    ch = text[index]
    return ch.isspace() or ord(ch) in ALL_TITLE_GLYPHS


def title_has_spinner(title):
    if not isinstance(title, str) or not title:
        return False
    text = title.lstrip()
    i = 0
    while i < len(text):
        code = ord(text[i])
        if code in ANIMATED_SPINNER_GLYPHS:
            return _is_title_glyph_boundary(text, i + 1)
        if code in ALL_TITLE_GLYPHS or text[i].isspace():
            i += 1
            continue
        break
    match = HARNESS_TITLE_PREFIX.match(text[i:])
    if not match:
        return False
    tail = match.group(2)
    return bool(tail) and ord(tail[0]) in ANIMATED_SPINNER_GLYPHS and _is_title_glyph_boundary(tail, 1)


def strip_title_spinners(title):
    if not isinstance(title, str) or not title:
        return title
    i = 0
    n = len(title)
    while i < n:
        ch = title[i]
        code = ord(ch)
        if ch.isspace() or code in ALWAYS_TITLE_GLYPHS:
            i += 1
            continue
        if code in SEPARATED_TITLE_GLYPHS and _is_title_glyph_boundary(title, i + 1):
            i += 1
            continue
        break
    text = title[i:]
    match = HARNESS_TITLE_PREFIX.match(text)
    if not match:
        return text
    prefix, tail = match.group(1), match.group(2)
    j = 0
    dropped = False
    while j < len(tail):
        code = ord(tail[j])
        if code in ALL_TITLE_GLYPHS and _is_title_glyph_boundary(tail, j + 1):
            j += 1
            dropped = True
            while j < len(tail) and tail[j].isspace():
                j += 1
            continue
        break
    if not dropped:
        return text
    rest = tail[j:]
    return (prefix + " " + rest) if rest else prefix


def normalize_program_status(state):
    if not isinstance(state, str):
        return None
    low = state.strip().lower()
    if low == "working":
        return "working"
    if low == "blocked":
        return "blocked"
    if low in ("error", "failed"):
        return "error"
    if low in ("done", "idle"):
        return "idle"
    if low == "clear":
        return "clear"
    return None


def peek_boot(connect, timeout):
    """The boot cmux reports to an event stream, or None. A stream with no `after_seq` replays
    nothing, so its first line is the acknowledgement."""
    try:
        connection, _ = connect()
    except (OSError, Unavailable):
        return None
    try:
        request = {"id": "k-boot", "method": "events.stream",
                   "params": {"names": ["kevin.boot"], "include_heartbeats": False}}
        connection.settimeout(timeout)
        connection.sendall(json.dumps(request).encode() + b"\n")
        deadline = time.monotonic() + timeout
        buffer = b""
        while b"\n" not in buffer and len(buffer) < 65536:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return None
            connection.settimeout(remaining)
            data = connection.recv(65536)
            if not data:
                return None
            buffer += data
        frame = json.loads(buffer.split(b"\n", 1)[0])
    except (OSError, ValueError, RecursionError):
        return None
    finally:
        connection.close()
    boot = frame.get("boot_id") if isinstance(frame, dict) and frame.get("type") == "ack" else None
    return boot if isinstance(boot, str) and 0 < len(boot) <= 128 else None


AGENT_OUTPUT_PROGRAMS = frozenset({
    "pi", "omp", "oh-my-pi", "oh_my_pi",
    "agy", "antigravity",
    "codex", "claude",
    "grok", "droid", "cursor", "cursor-agent",
    "opencode", "amp", "devin", "gemini", "kiro", "kiro-cli",
    "hermes", "hermes-agent",
})


def agent_program(terminal):
    source = terminal.get("agent_source")
    return source.lower() if isinstance(source, str) and source else os.path.basename(
        terminal.get("foreground_executable") or "").lower()


def pane_output_at(terminal, born):
    """A macOS PTY slave's mtime is its last output. Reading its input changes atime."""
    program = agent_program(terminal)
    tty = terminal.get("tty")
    if (program not in AGENT_OUTPUT_PROGRAMS or not terminal["is_ready"]
            or not born or not tty or not re.fullmatch(r"ttys[0-9]+", tty)):
        return None
    try:
        import calendar
        info = os.lstat("/dev/" + tty)
        # ps reports process birth to the second. Writes inside that second
        # cannot be distinguished from the previous tenant's last write.
        after_birth = calendar.timegm(time.strptime(born, "%a %b %d %H:%M:%S %Y")) + 1
    except (OSError, ValueError, OverflowError):
        return None
    if info.st_uid == os.getuid() and stat.S_ISCHR(info.st_mode) and info.st_mtime_ns >= after_birth * 10**9:
        return info.st_mtime_ns // 1_000_000
    return None


def summarized(inventory):
    return {
        terminal["id"] for workspace in inventory["workspaces"] for terminal in workspace["terminals"]
        if "summary" in terminal}


WORKSPACE_SUMMARY_KEYS = ("title", "last_activity_at", "preview", "preview_at", "has_unread", "unread_count")
TERMINAL_SUMMARY_KEYS = ("title", "summary", "output_at_ms")


def without_summaries(inventory):
    return dict(inventory, workspaces=[
        dict(
            {k: v for k, v in workspace.items() if k not in WORKSPACE_SUMMARY_KEYS},
            terminals=[{k: v for k, v in terminal.items() if k not in TERMINAL_SUMMARY_KEYS}
                       for terminal in workspace["terminals"]],
        )
        for workspace in inventory["workspaces"]])


def replay_of(surface, **sizing):
    return dict(LIVE_SCREEN, surface_id=surface, **sizing)


def restore(call, state, surface, participant, fresh=False, policy_held=False, heartbeat=None):
    """Gives a pane back the size cmux holds for `participant`, or held and let lapse.

    The size policy belongs to the pane, not to one viewer, so it stays when another viewer has
    taken the pane since: a replaced loop that leaves late must not undo its successor.

    Clearing a name cmux has forgotten changes nothing, so one not renewed lately is named
    again first, at the size the pane has now: nothing moves if cmux already gave it back.
    """
    if heartbeat is not None:
        heartbeat()
    if policy_held:
        try:
            call("terminal.size_counts.set", {
                "surface_id": surface,
                "participant_id": "mobile:" + participant,
                "counts": None,
            })
        except Failure:
            pass
        with state.policy_lock(surface):
            if state.read("claim-" + surface) in (None, participant):
                try:
                    call("terminal.size_policy.set", {"surface_id": surface, "policy": {"mode": "smallest"}})
                except Failure:
                    pass
    if not fresh:
        if heartbeat is not None:
            heartbeat()
        # Refused for a viewer the Mac disconnected, which must not be sized again.
        call("mobile.terminal.viewport", {"surface_id": surface, "client_id": participant})
        # Restore only needs the pane's current dimensions; reading 240 scrollback rows
        # twice on a long session stalls the single-threaded loop past outbound liveness.
        reply = call("mobile.terminal.replay", replay_of(surface, max_scrollback_rows=0))
        grid = reply.get("render_grid") or reply
        if heartbeat is not None:
            heartbeat()
        try:
            call("mobile.terminal.replay", replay_of(
                surface, client_id=participant, max_scrollback_rows=0,
                viewport_columns=grid.get("columns") or 80, viewport_rows=grid.get("rows") or 24))
        except Failure as error:
            # Refused while the pane resizes, with the size taken all the same.
            if error.code != "viewport_transition":
                raise
    if heartbeat is not None:
        heartbeat()
    call("mobile.terminal.viewport", {"surface_id": surface, "client_id": participant, "clear": True})


def watch(lines, connect, timing, state, client):
    """Finishes for a loop whose end of the pipe closed: gives back the sizes it still held and
    removes the launch files nobody read.

    Something has to outlive a loop that is killed or cannot reach cmux as it leaves.
    """
    held, policy_held, launched = set(), set(), {}
    for line in lines:
        entry = json.loads(line)
        if "hold" in entry:
            held.add(tuple(entry["hold"]))
        elif "drop" in entry:
            held.discard(tuple(entry["drop"]))
        elif "hold_policy" in entry:
            policy_held.add(tuple(entry["hold_policy"]))
        elif "drop_policy" in entry:
            policy_held.discard(tuple(entry["drop_policy"]))
        else:
            launched[entry["launch"]] = time.monotonic()
    give_back_held(held, connect, timing, state, client, policy_held=policy_held)
    for path, since in launched.items():
        time.sleep(max(0.0, since + timing["launch"] - time.monotonic()))
        state.remove(path)


def give_back_held(held, connect, timing, state, client, policy_held=None):
    policy_held = set(policy_held) if policy_held else set()
    for delay in timing["guard"]:
        if not held and not policy_held:
            return
        # Long enough for cmux to finish whatever the loop last asked of it.
        time.sleep(delay)
        try:
            connected = connect()
            if len(connected) == 3 and isinstance(connected[2], dict) and connected[2].get("backend") == "cmux-next":
                connection, path, meta = connected
                cmux = CmuxNext(connection, path, timing["call"], meta=meta)
            else:
                connection, _ = connected[:2]
                cmux = Cmux(connection, timing["call"])
        except (OSError, Unavailable):
            continue
        for key in list(held | policy_held):
            try:
                restore(cmux.call, state, *key, policy_held=(key in policy_held))
            except Failure as error:
                if error.code not in GONE:
                    continue
                if error.code == "detached":
                    try:
                        state.disconnected(client, *key)
                    except Failure:
                        continue
            except (Lost, Unavailable):
                break
            state.forget_size(*key)
            held.discard(key)
            policy_held.discard(key)
        cmux.close()


def started_at(fields):
    """A process's start as a sortable date, after every real one when it does not read as one."""
    try:
        return tuple(time.strptime(" ".join(fields), "%a %b %d %H:%M:%S %Y")[:6])
    except ValueError:
        return (float("inf"),)


def foreground_by_tty(table):
    """Each terminal's foreground group, named by its leader or its longest-running member.
    Pids wrap, so a child started later can have a lower pid than the program that started it.
    When cmux starts a terminal with initial_command via /usr/bin/login, login stays as the
    group leader while the launched program runs as its child in the same foreground group."""
    found = {}
    for line in table.splitlines():
        fields = line.split(None, 9)
        if len(fields) != 10 or fields[1] != fields[2] or not fields[0].isdigit():
            continue
        pid, group, _, tty = fields[:4]
        command = fields[9]
        is_login = os.path.basename(command.strip()) == "login"
        candidate = (is_login, pid != group, started_at(fields[4:9]), int(pid), command, " ".join(fields[4:9]))
        if tty not in found or candidate < found[tty]:
            found[tty] = candidate
    return {tty: (pid, command, born) for tty, (_, _, _, pid, command, born) in found.items()}


def ttys_of(tree):
    """The terminals whose shell has told cmux its tty."""
    found = {}
    for window in tree.get("windows") or []:
        for workspace in window.get("workspaces") or []:
            for pane in workspace.get("panes") or []:
                for surface in pane.get("surfaces") or []:
                    tty = tty_name(surface.get("tty"))
                    if tty:
                        found[surface.get("id")] = tty
    return found


def lost_with(tree, target):
    """The surfaces that closing a workspace ends. The global Dock is the window's, which closes
    with its last workspace."""
    for window in tree.get("windows") or []:
        workspaces = window.get("workspaces") or []
        for workspace in workspaces:
            if workspace.get("id") == target:
                return {surface.get("id") for pane in workspace.get("panes") or []
                        for surface in pane.get("surfaces") or []
                        if len(workspaces) == 1 or surface.get("dock_scope") != "global"}
    return set()


class Cmux:
    def __init__(self, connection, timeout):
        self.connection = connection
        self.timeout = timeout
        self.buffer = b""
        self.count = 0

    def call(self, method, params):
        self.count += 1
        identifier = "k%d" % self.count
        request = {"id": identifier, "method": method, "params": params}
        data = json.dumps(request, ensure_ascii=False).encode("utf-8", "replace") + b"\n"
        deadline = time.monotonic() + self.timeout
        try:
            self.connection.settimeout(self.timeout)
            self.connection.sendall(data)
        except OSError as error:
            # A refusing cmux may have written why before it closed.
            self._reply(identifier, deadline)
            raise Lost(str(error))
        return self._reply(identifier, deadline)

    def _reply(self, identifier, deadline):
        while True:
            line = self._line(deadline)
            if line.startswith(b"ERROR:"):
                text = line.decode("utf-8", "replace")
                reason = "auth_required" if "Authentication" in text else "refused"
                raise Unavailable(reason, text)
            try:
                reply = json.loads(line)
                if reply.get("id") != identifier:
                    continue
                if reply.get("ok") is True:
                    return reply.get("result") or {}
                error = reply.get("error") or {}
                code = str(error.get("code") or "error")
                message = str(error.get("message") or "")
            except (ValueError, AttributeError) as error:
                raise Lost("cmux sent an unreadable reply: %s" % error)
            if code == "auth_required":
                raise Unavailable(code, message)
            raise Failure(code, message)

    def _line(self, deadline):
        while b"\n" not in self.buffer:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise Lost("cmux did not answer in time")
            try:
                self.connection.settimeout(remaining)
                data = self.connection.recv(65536)
            except OSError as error:
                raise Lost(str(error) or "cmux did not answer in time")
            if not data:
                raise Lost("cmux closed the connection")
            self.buffer += data
        line, self.buffer = self.buffer.split(b"\n", 1)
        return line

    def close(self):
        try:
            self.connection.close()
        except OSError:
            pass


def _display_width(text):
    total = 0
    for ch in text:
        cat = unicodedata.category(ch)
        if cat in ("Mn", "Me", "Cf"):
            continue
        total += 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
    return total


def _map_next_agent_state(raw):
    if not isinstance(raw, str):
        return None
    low = raw.strip().lower()
    if low in ("running", "working", "thinking", "active"):
        return "working"
    if low in ("blocked", "waiting", "needs_input", "needs-input", "question", "permission", "approval"):
        return "blocked"
    if low in ("error", "failed"):
        return "error"
    if low in ("idle", "done", "completed", "stopped"):
        return "idle"
    return None


class _LazyJsonClient:
    def __init__(self, path, timeout):
        self.path = path
        self.timeout = timeout
        self.conn = None
        self.buffer = b""
        self.count = 0

    def close(self):
        if self.conn is not None:
            try:
                self.conn.close()
            except OSError:
                pass
            self.conn = None
        self.buffer = b""

    def _ensure_open(self):
        if not self.path:
            raise Failure("unavailable", "Companion socket is not available")
        if self.conn is None:
            try:
                self.conn = _open_unix_socket(self.path, self.timeout)
            except (OSError, Unavailable) as error:
                raise Failure("unavailable", str(error))

    def _read_line(self, deadline):
        while b"\n" not in self.buffer:
            rem = deadline - time.monotonic()
            if rem <= 0:
                self.close()
                raise Failure("disconnected", "Companion socket timed out")
            try:
                self.conn.settimeout(rem)
                chunk = self.conn.recv(65536)
            except OSError as error:
                self.close()
                raise Failure("disconnected", str(error))
            if not chunk:
                self.close()
                raise Failure("disconnected", "Companion socket closed")
            self.buffer += chunk
        line, self.buffer = self.buffer.split(b"\n", 1)
        return line


class CmuxNextAppClient(_LazyJsonClient):
    """NDJSON client for the cmux-next macOS app control socket (`feed.*`)."""

    def call(self, method, params):
        self._ensure_open()
        self.count += 1
        req_id = "k-app-%d" % self.count
        payload = json.dumps({"id": req_id, "method": method, "params": params}, ensure_ascii=False).encode("utf-8", "replace") + b"\n"
        deadline = time.monotonic() + self.timeout
        try:
            self.conn.settimeout(self.timeout)
            self.conn.sendall(payload)
        except OSError as error:
            self.close()
            raise Failure("disconnected", str(error))
        while True:
            line = self._read_line(deadline)
            if line.startswith(b"ERROR:"):
                self.close()
                raise Failure("refused", line.decode("utf-8", "replace"))
            try:
                reply = json.loads(line)
            except ValueError:
                continue
            if not isinstance(reply, dict) or reply.get("id") != req_id:
                continue
            if reply.get("ok") is True:
                return reply.get("result") or {}
            err = reply.get("error") or {}
            code = str(err.get("code") or "error") if isinstance(err, dict) else "error"
            msg = str(err.get("message") or err) if isinstance(err, dict) else str(err)
            raise Failure(code, msg)


class AcpmuxClient(_LazyJsonClient):
    """JSON-RPC 2.0 NDJSON client for the cmux-next acpmux daemon socket."""

    def __init__(self, path, timeout):
        super().__init__(path, timeout)
        self.initialized = False

    def close(self):
        self.initialized = False
        super().close()

    def _raw_call(self, method, params):
        self._ensure_open()
        self.count += 1
        req_id = self.count
        payload = json.dumps(
            {"jsonrpc": "2.0", "id": req_id, "method": method, "params": params},
            ensure_ascii=False,
        ).encode("utf-8", "replace") + b"\n"
        deadline = time.monotonic() + self.timeout
        try:
            self.conn.settimeout(self.timeout)
            self.conn.sendall(payload)
        except OSError as error:
            self.close()
            raise Failure("disconnected", str(error))
        while True:
            line = self._read_line(deadline)
            try:
                reply = json.loads(line)
            except ValueError:
                continue
            if not isinstance(reply, dict) or reply.get("id") != req_id:
                continue
            if "error" in reply and reply["error"] is not None:
                err = reply["error"]
                code = str(err.get("code") or "error") if isinstance(err, dict) else "error"
                msg = str(err.get("message") or err) if isinstance(err, dict) else str(err)
                raise Failure(code, msg)
            return reply.get("result") if reply.get("result") is not None else {}

    def call(self, method, params):
        if not self.initialized:
            self._raw_call("initialize", {
                "protocolVersion": 1,
                "clientInfo": {"name": "kevin", "version": "1.0"},
                "clientCapabilities": {},
            })
            self.initialized = True
        return self._raw_call(method, params)


class CmuxNext:
    """Drop-in backend adapter translating Kevin's Cmux RPC surface onto cmux-next
    (`cmux-tui` Rust daemon v12 + v2 `terminal.input.mouse` + `acpmux` + app `feed.*`)."""

    def __init__(self, connection, path, timeout, meta=None):
        meta = meta or {}
        self.connection = connection
        self.path = path
        self.timeout = timeout
        self.buffer = meta.get("leftover") or b""
        self.count = 1
        self.v2_count = 0
        self.app_client = CmuxNextAppClient(meta.get("app_socket"), min(2.0, timeout)) if meta.get("app_socket") else None
        self.acpmux_client = AcpmuxClient(meta.get("acpmux_socket"), timeout) if meta.get("acpmux_socket") else None
        self.identify = meta.get("identify") or {}
        if not self.identify:
            self.identify = self._tui_call("identify", {})
        if self.identify.get("app") != "cmux-tui":
            raise Unavailable("socket_error", "Socket is not a cmux-tui daemon")
        self.boot_id = "cmux-next:%s:%s" % (
            self.identify.get("session_id") or self.identify.get("session") or "default",
            self.identify.get("generation") if self.identify.get("generation") is not None else (self.identify.get("pid") or 0),
        )
        # Advertise shared sizing and conversation/agent-session tabs, then subscribe to live events.
        try:
            self._tui_call("set-client-info", {
                "name": "kevin",
                "kind": "mobile",
                "capabilities": ["shared-sizing-v1", "conversation-tabs-v1", "agent-session-tabs-v1"],
            })
        except Failure:
            pass
        try:
            self._tui_call("subscribe", {"tree_events": "coarse"})
        except Failure:
            pass

        self.surface_uuid_to_num = {}
        self.surface_num_to_uuid = {}
        self.surface_uuid_to_term_id = {}
        self.surface_uuid_to_term_res_id = {}
        self.surface_uuid_to_size = {}
        self.surface_uuid_to_acpmux = {}
        self.workspace_uuid_to_raw = {}
        self.render_attached = {}  # surface_num -> (cols, rows)
        self.render_grids = {}  # surface_num -> dict
        self.scrollback_cache = {}  # surface_num -> (history_epoch, scrollback_rows, want, rows_list)
        self.process_cache = {}  # surface_uuid -> (expires_at, info_dict)
        self.live_agent_state = {}  # surface_uuid -> (state, source, updated_at_ms)
        self.live_program_status = {}  # surface_uuid -> (status, ts)
        self.event_dirty = False
        self.render_dirty_surfaces = set()
        self.detached_surfaces = set()
        self.process_info_by_surface = {}

    def close(self):
        if self.app_client is not None:
            self.app_client.close()
        if self.acpmux_client is not None:
            self.acpmux_client.close()
        try:
            self.connection.close()
        except OSError:
            pass

    def _tui_call(self, cmd, params):
        self.count += 1
        req_id = self.count
        payload = dict(params)
        payload["id"] = req_id
        payload["cmd"] = cmd
        data = json.dumps(payload, ensure_ascii=False).encode("utf-8", "replace") + b"\n"
        deadline = time.monotonic() + self.timeout
        try:
            self.connection.settimeout(self.timeout)
            self.connection.sendall(data)
        except OSError as error:
            raise Lost(str(error))
        return self._await_tui_reply(req_id, deadline)

    def _v2_call(self, operation, params):
        self.v2_count += 1
        req_id = "k-v2-%d" % self.v2_count
        request = {
            "protocol": "cmux.protocol/2",
            "type": "request",
            "id": req_id,
            "operation": operation,
            "params": params,
        }
        data = json.dumps(request, ensure_ascii=False).encode("utf-8", "replace") + b"\n"
        deadline = time.monotonic() + self.timeout
        try:
            self.connection.settimeout(self.timeout)
            self.connection.sendall(data)
        except OSError as error:
            raise Lost(str(error))
        while True:
            line = self._read_line(deadline)
            try:
                frame = json.loads(line)
            except ValueError:
                continue
            if not isinstance(frame, dict):
                continue
            if isinstance(frame.get("event"), str):
                self._handle_event(frame)
                continue
            if frame.get("id") != req_id:
                continue
            if frame.get("ok") is True or frame.get("type") == "response":
                if frame.get("ok") is False or "error" in frame and frame["error"]:
                    err = frame.get("error") or {}
                    code = str(err.get("code") or "error") if isinstance(err, dict) else "error"
                    msg = str(err.get("message") or err) if isinstance(err, dict) else str(err)
                    raise Failure(code, msg)
                return frame.get("data") or frame.get("result") or {}
            err = frame.get("error") or {}
            code = str(err.get("code") or "error") if isinstance(err, dict) else "error"
            msg = str(err.get("message") or err) if isinstance(err, dict) else str(err)
            raise Failure(code, msg)

    def _await_tui_reply(self, req_id, deadline):
        while True:
            line = self._read_line(deadline)
            if line.startswith(b"ERROR:"):
                text = line.decode("utf-8", "replace")
                reason = "auth_required" if "Authentication" in text else "refused"
                raise Unavailable(reason, text)
            try:
                frame = json.loads(line)
            except ValueError as error:
                raise Lost("cmux-tui sent an unreadable reply: %s" % error)
            if not isinstance(frame, dict):
                continue
            if isinstance(frame.get("event"), str):
                self._handle_event(frame)
                continue
            if frame.get("id") != req_id:
                continue
            if frame.get("ok") is True:
                data = frame.get("data")
                return data if isinstance(data, dict) else (frame.get("result") or {})
            err = frame.get("error")
            if isinstance(err, dict):
                code = str(err.get("code") or "error")
                message = str(err.get("message") or "")
            else:
                code = str(err or "error")
                message = code
            if "not_found" in code or "unknown surface" in message.lower() or "no such surface" in message.lower():
                raise Failure("not_found", message or "Terminal surface not found")
            if code == "home.not_closable":
                raise Failure("invalid_state", "The Home workspace cannot be closed.")
            raise Failure(code, message)

    def _read_line(self, deadline):
        while b"\n" not in self.buffer:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise Lost("cmux-tui did not answer in time")
            try:
                self.connection.settimeout(remaining)
                data = self.connection.recv(65536)
            except OSError as error:
                raise Lost(str(error) or "cmux-tui did not answer in time")
            if not data:
                raise Lost("cmux-tui closed the connection")
            self.buffer += data
        line, self.buffer = self.buffer.split(b"\n", 1)
        return line

    def drain_events(self, wait=0.0):
        """Non-blockingly reads and applies any pushed cmux-tui frames currently buffered."""
        try:
            self.connection.settimeout(wait)
            while True:
                r, _, _ = select.select([self.connection], [], [], wait)
                wait = 0.0
                if not r:
                    break
                try:
                    chunk = self.connection.recv(65536)
                except BlockingIOError:
                    break
                if not chunk:
                    raise Lost("cmux-tui closed the connection")
                self.buffer += chunk
                if len(self.buffer) > COMMAND_LIMIT:
                    break
        except Lost:
            raise
        except OSError:
            pass
        finally:
            try:
                self.connection.settimeout(self.timeout)
            except OSError:
                pass
        while b"\n" in self.buffer:
            line, self.buffer = self.buffer.split(b"\n", 1)
            try:
                frame = json.loads(line)
            except ValueError:
                continue
            if isinstance(frame, dict) and isinstance(frame.get("event"), str):
                self._handle_event(frame)

    def _event_surface_uuid(self, frame):
        raw_tid = frame.get("terminal_id")
        if isinstance(raw_tid, str) and raw_tid:
            return cmux_next_uuid("term", raw_tid)
        num = frame.get("surface")
        if isinstance(num, int):
            return self.surface_num_to_uuid.get(num)
        return None

    def _handle_event(self, frame):
        ev = frame.get("event")
        if ev == "render-state":
            snum = frame.get("surface")
            if not isinstance(snum, int):
                return
            size = frame.get("size") or {}
            cols = int(size.get("cols") or 80)
            rows_cnt = int(size.get("rows") or 24)
            rows_map = {}
            for row_obj in frame.get("rows") or []:
                if isinstance(row_obj, dict) and isinstance(row_obj.get("row"), int):
                    rows_map[row_obj["row"]] = row_obj.get("runs") or []
            prev = self.render_grids.get(snum)
            rev = (prev["render_revision"] + 1) if prev else 1
            self.render_grids[snum] = {
                "cols": cols,
                "rows_count": rows_cnt,
                "rows": rows_map,
                "cursor": frame.get("cursor"),
                "default_fg": frame.get("default_fg"),
                "default_bg": frame.get("default_bg"),
                "scrollback_rows": int(frame.get("scrollback_rows") or 0),
                "history_epoch": int(frame.get("history_epoch") or 0),
                "render_revision": rev,
            }
            suuid = self.surface_num_to_uuid.get(snum)
            if suuid:
                self.render_dirty_surfaces.add(suuid)
        elif ev == "render-delta":
            snum = frame.get("surface")
            if not isinstance(snum, int):
                return
            state = self.render_grids.get(snum)
            if state is None:
                state = {
                    "cols": 80, "rows_count": 24, "rows": {},
                    "cursor": None, "default_fg": None, "default_bg": None,
                    "scrollback_rows": 0, "history_epoch": 0, "render_revision": 0,
                }
                self.render_grids[snum] = state
            if frame.get("full") is True:
                state["rows"] = {}
            if isinstance(frame.get("size"), dict):
                state["cols"] = int(frame["size"].get("cols") or state["cols"])
                state["rows_count"] = int(frame["size"].get("rows") or state["rows_count"])
            if frame.get("cursor") is not None:
                state["cursor"] = frame["cursor"]
            if frame.get("default_fg") is not None:
                state["default_fg"] = frame["default_fg"]
            if frame.get("default_bg") is not None:
                state["default_bg"] = frame["default_bg"]
            if frame.get("scrollback_rows") is not None:
                state["scrollback_rows"] = int(frame["scrollback_rows"])
            if frame.get("history_epoch") is not None:
                state["history_epoch"] = int(frame["history_epoch"])
            for row_obj in frame.get("rows") or []:
                if isinstance(row_obj, dict) and isinstance(row_obj.get("row"), int):
                    state["rows"][row_obj["row"]] = row_obj.get("runs") or []
            state["render_revision"] += 1
            suuid = self.surface_num_to_uuid.get(snum)
            if suuid:
                self.render_dirty_surfaces.add(suuid)
        elif ev == "scroll-changed":
            snum = frame.get("surface")
            if isinstance(snum, int):
                self.scrollback_cache.pop(snum, None)
        elif ev == "detached":
            snum = frame.get("surface")
            if isinstance(snum, int):
                self.render_attached.pop(snum, None)
                suuid = self.surface_num_to_uuid.get(snum)
                if suuid:
                    self.detached_surfaces.add(suuid)
        elif ev == "agent-changed":
            suuid = self._event_surface_uuid(frame)
            if suuid:
                mapped = _map_next_agent_state(frame.get("state"))
                src = frame.get("agent") or frame.get("source")
                self.live_agent_state[suuid] = (mapped, src if isinstance(src, str) else None, frame.get("updated_at_ms"))
                self.event_dirty = True
        elif ev == "program-status-changed":
            suuid = self._event_surface_uuid(frame)
            if suuid:
                ps = frame.get("program_status")
                if ps is None:
                    self.live_program_status.pop(suuid, None)
                else:
                    raw = ps.get("state") if isinstance(ps, dict) else ps
                    norm = normalize_program_status(raw)
                    if norm == "clear":
                        self.live_program_status.pop(suuid, None)
                    elif norm is not None:
                        self.live_program_status[suuid] = (norm, time.time())
                self.event_dirty = True
        elif ev in ("notification", "surface-exited", "workspace-changed"):
            self.event_dirty = True

    def _style_id_for(self, run, style_table, styles_out):
        attrs = int(run.get("attrs") or 0)
        fg = run.get("fg") if isinstance(run.get("fg"), str) else None
        bg = run.get("bg") if isinstance(run.get("bg"), str) else None
        underline = bool(run.get("underline"))
        key = (fg, bg, attrs, underline)
        sid = style_table.get(key)
        if sid is not None:
            return sid
        sid = len(styles_out) + 1
        style_table[key] = sid
        entry = {"id": sid}
        if fg:
            entry["foreground"] = fg
            entry["foreground_source"] = "rgb"
        else:
            entry["foreground_source"] = "default"
        if bg:
            entry["background"] = bg
            entry["background_source"] = "rgb"
        else:
            entry["background_source"] = "default"
        if attrs & 0x01:
            entry["bold"] = True
        if attrs & 0x02:
            entry["italic"] = True
        if attrs & 0x04:
            entry["strikethrough"] = True
        if attrs & 0x08:
            entry["inverse"] = True
        if attrs & 0x10:
            entry["faint"] = True
        if attrs & 0x20:
            entry["invisible"] = True
        if attrs & 0x40:
            entry["blink"] = True
        if underline:
            entry["underline"] = True
        styles_out.append(entry)
        return sid

    def _runs_to_spans(self, row_index, runs, style_table, styles_out):
        spans = []
        col = 0
        for run in runs:
            if not isinstance(run, dict):
                continue
            text = run.get("text")
            if not isinstance(text, str) or not text:
                continue
            width_hint = run.get("width_hint")
            cell_w = int(width_hint) if isinstance(width_hint, int) and width_hint > 0 else max(1, _display_width(text))
            sid = self._style_id_for(run, style_table, styles_out)
            spans.append({
                "row": row_index,
                "column": col,
                "text": text,
                "style_id": sid,
                "cell_width": cell_w,
            })
            col += cell_w
        return spans

    def _build_render_grid_v1(self, surface_uuid, surface_num, max_scrollback_rows):
        state = self.render_grids.get(surface_num)
        if state is None:
            return None
        style_table = {}
        styles_out = []
        row_spans = []
        rows_count = state["rows_count"]
        for r in range(rows_count):
            runs = state["rows"].get(r)
            if runs:
                row_spans.extend(self._runs_to_spans(r, runs, style_table, styles_out))

        scrollback_spans = []
        total_sb = state["scrollback_rows"]
        epoch = state["history_epoch"]
        want_sb = min(max(0, int(max_scrollback_rows or 0)), total_sb, INITIAL_SCROLLBACK_ROWS)
        sb_rows_included = 0
        if want_sb > 0:
            cached = self.scrollback_cache.get(surface_num)
            sb_row_objs = None
            if cached is not None and cached[0] == epoch and cached[1] == total_sb and cached[2] >= want_sb:
                sb_row_objs = cached[3][-want_sb:]
            else:
                try:
                    start_idx = max(0, total_sb - want_sb)
                    sb_reply = self._tui_call("read-scrollback", {
                        "surface": surface_num,
                        "start": start_idx,
                        "count": want_sb,
                    })
                    sb_row_objs = sb_reply.get("rows") or []
                    self.scrollback_cache[surface_num] = (epoch, total_sb, want_sb, sb_row_objs)
                except Failure:
                    sb_row_objs = []
            sb_rows_included = len(sb_row_objs)
            for idx, row_obj in enumerate(sb_row_objs):
                runs = row_obj.get("runs") if isinstance(row_obj, dict) else None
                if runs:
                    scrollback_spans.extend(self._runs_to_spans(idx, runs, style_table, styles_out))

        cursor_out = None
        cursor_color = None
        raw_cur = state.get("cursor")
        if isinstance(raw_cur, dict):
            c_style = raw_cur.get("style") or "block"
            if c_style not in ("block", "bar", "underline", "block_hollow"):
                c_style = "block"
            cursor_out = {
                "row": int(raw_cur.get("y") or 0),
                "column": int(raw_cur.get("x") or 0),
                "visible": bool(raw_cur.get("visible", True)),
                "style": c_style,
                "blinking": bool(raw_cur.get("blink", False)),
            }
            if isinstance(raw_cur.get("color"), str):
                cursor_color = raw_cur["color"]

        grid = {
            "format": "cmux.render-grid.v1",
            "surface_id": surface_uuid,
            "anchor": "screen",
            "render_epoch": str(epoch),
            "render_revision": state["render_revision"],
            "columns": state["cols"],
            "rows": rows_count,
            "full": True,
            "active_screen": "primary",
            "modes": [],
            "styles": styles_out,
            "row_spans": row_spans,
            "scrollback_spans": scrollback_spans,
            "scrollback_rows": sb_rows_included,
            "history_rows": total_sb,
            "row_space_revision": epoch,
        }
        if cursor_out is not None:
            grid["cursor"] = cursor_out
        if isinstance(state.get("default_fg"), str):
            grid["terminal_foreground"] = state["default_fg"]
        if isinstance(state.get("default_bg"), str):
            grid["terminal_background"] = state["default_bg"]
        if cursor_color is not None:
            grid["terminal_cursor_color"] = cursor_color
        return grid

    def _cached_process_info(self, surface_uuid, surface_num):
        now = time.monotonic()
        cached = self.process_cache.get(surface_uuid)
        if cached is not None and now < cached[0]:
            return cached[1]
        try:
            info = self._tui_call("process-info", {"surface": surface_num})
        except Failure:
            info = {}
        self.process_cache[surface_uuid] = (now + TIMING["processes"], info)
        return info

    def _fetch_acpmux_sessions(self):
        if self.acpmux_client is None:
            return {}
        try:
            result = self.acpmux_client.call("_acpmux/sessions", {})
        except Failure:
            return {}
        sessions = result.get("sessions") if isinstance(result, dict) else []
        by_id = {}
        for item in sessions or []:
            if isinstance(item, dict) and isinstance(item.get("sessionId"), str):
                by_id[item["sessionId"]] = item
        return by_id

    def _fetch_feed_dialogs(self):
        if self.app_client is None:
            return []
        try:
            result = self.app_client.call("feed.list", {"pending_only": True})
        except Failure:
            return []
        items = result.get("items") if isinstance(result, dict) else []
        return [item for item in (items or []) if isinstance(item, dict)]

    def _dialog_for_tab(self, dialogs, tab_id=None, terminal_id=None, session_id=None):
        for item in dialogs:
            if session_id and (item.get("session_id") == session_id or item.get("agent_session") == session_id):
                return item
            if tab_id and item.get("tab_id") == tab_id:
                return item
            if terminal_id and (item.get("terminal_id") == terminal_id or item.get("surface_id") == terminal_id):
                return item
        return None

    def _list_workspaces(self):
        data = self._tui_call("list-workspaces", {})
        try:
            notif_data = self._tui_call("list-notifications", {"limit": 256})
        except Failure:
            notif_data = {}
        acpmux_sessions = self._fetch_acpmux_sessions()
        feed_dialogs = self._fetch_feed_dialogs()

        unread_by_term = {}
        unread_by_ws = {}
        for notif in notif_data.get("notifications") or []:
            if not isinstance(notif, dict) or notif.get("acknowledged") is True:
                continue
            tid = notif.get("terminal_id")
            if isinstance(tid, str) and tid:
                suuid = cmux_next_uuid("term", tid)
                unread_by_term.setdefault(suuid, []).append(notif)
            ws_id = notif.get("workspace_id")
            if isinstance(ws_id, str) and ws_id:
                unread_by_ws.setdefault(ws_id, []).append(notif)

        groups = []
        for g in data.get("groups") or []:
            if not isinstance(g, dict):
                continue
            raw_gid = str(g.get("id") or g.get("name") or "")
            if not raw_gid:
                continue
            groups.append({
                "id": cmux_next_uuid("grp", raw_gid),
                "name": g.get("name") or "",
                "is_collapsed": bool(g.get("collapsed") or g.get("is_collapsed")),
                "is_pinned": bool(g.get("pinned") or g.get("is_pinned")),
            })

        new_uuid_to_num = {}
        new_num_to_uuid = {}
        new_uuid_to_term_id = {}
        new_uuid_to_term_res_id = {}
        new_uuid_to_size = {}
        new_uuid_to_acpmux = {}
        new_ws_to_raw = {}
        new_proc_info = {}
        workspaces = []

        for ws in data.get("workspaces") or []:
            if not isinstance(ws, dict):
                continue
            raw_ws_id = str(ws.get("id") or ws.get("key") or ws.get("name") or "")
            if not raw_ws_id:
                continue
            ws_uuid = cmux_next_uuid("ws", raw_ws_id)
            new_ws_to_raw[ws_uuid] = raw_ws_id
            ws_title = ws.get("title") or ws.get("name") or ""
            ws_cwd = ws.get("cwd") or ws.get("current_directory")
            ws_terminals = []
            ws_unread_count = len(unread_by_ws.get(raw_ws_id) or [])
            ws_preview = None
            ws_preview_at = None

            for screen in ws.get("screens") or []:
                if not isinstance(screen, dict):
                    continue
                for pane in screen.get("panes") or []:
                    if not isinstance(pane, dict):
                        continue
                    for tab in pane.get("tabs") or []:
                        if not isinstance(tab, dict) or tab.get("dead") is True:
                            continue
                        kind = tab.get("kind") or "pty"
                        tab_res_id = tab.get("tab_resource_id")
                        if kind == "conversation":
                            conv = tab.get("conversation") or {}
                            acp = conv.get("agent_session") if isinstance(conv, dict) else None
                            if not isinstance(acp, dict) or not acp.get("session"):
                                continue
                            sid = str(acp["session"])
                            harness = acp.get("harness") if isinstance(acp.get("harness"), str) else None
                            suuid = cmux_next_uuid("acpmux", sid)
                            new_uuid_to_acpmux[suuid] = {
                                "session_id": sid,
                                "harness": harness,
                                "tab_resource_id": tab_res_id,
                            }
                            summary = acpmux_sessions.get(sid) or {}
                            title = (
                                tab.get("title") or tab.get("name")
                                or summary.get("displayName") or summary.get("name")
                                or harness or "Agent"
                            )
                            cwd = tab.get("cwd") or summary.get("cwd") or ws_cwd
                            if ws_cwd is None and cwd:
                                ws_cwd = cwd
                            dialog = self._dialog_for_tab(feed_dialogs, tab_id=tab_res_id, session_id=sid)
                            state = _map_next_agent_state(summary.get("state") or summary.get("status"))
                            if dialog is not None:
                                state = "blocked"
                                ws_unread_count += 1
                            term_entry = {
                                "id": suuid,
                                "title": title,
                                "current_directory": cwd,
                                "is_focused": bool(tab.get("focused") or tab.get("selected")),
                                "is_ready": True,
                                "agent_source": harness or summary.get("harness") or "claude",
                                "agent_state": state,
                                "surface_kind": "acpmux",
                                "acpmux_session_id": sid,
                                "acpmux_harness": harness or summary.get("harness"),
                            }
                            if dialog is not None:
                                term_entry["pending_dialog"] = dialog
                            ws_terminals.append(term_entry)
                            continue

                        if kind not in ("pty", "remote-terminal"):
                            continue
                        snum = tab.get("surface")
                        raw_tid = tab.get("terminal_id")
                        if not isinstance(raw_tid, str) or not raw_tid:
                            if not isinstance(snum, int):
                                continue
                            raw_tid = "surface:%d" % snum
                        suuid = cmux_next_uuid("term", raw_tid)
                        if isinstance(snum, int):
                            new_uuid_to_num[suuid] = snum
                            new_num_to_uuid[snum] = suuid
                        new_uuid_to_term_id[suuid] = raw_tid
                        if isinstance(tab.get("terminal_resource_id"), str) and tab["terminal_resource_id"]:
                            new_uuid_to_term_res_id[suuid] = tab["terminal_resource_id"]
                        size = tab.get("size")
                        if isinstance(size, dict) and isinstance(size.get("cols"), int) and isinstance(size.get("rows"), int):
                            new_uuid_to_size[suuid] = (size["cols"], size["rows"])

                        is_ready = tab.get("terminal_state") != "unstarted"
                        pinfo = self._cached_process_info(suuid, snum) if (is_ready and isinstance(snum, int)) else {}
                        if pinfo:
                            new_proc_info[suuid] = pinfo
                        cwd = pinfo.get("foreground_cwd") or tab.get("cwd") or pinfo.get("cwd") or ws_cwd
                        if ws_cwd is None and cwd:
                            ws_cwd = cwd

                        live_agent = self.live_agent_state.get(suuid)
                        live_prog = self.live_program_status.get(suuid)
                        tab_ps = tab.get("program_status")
                        tab_ps_state = normalize_program_status(
                            tab_ps.get("state") if isinstance(tab_ps, dict) else tab_ps
                        )
                        dialog = self._dialog_for_tab(feed_dialogs, tab_id=tab_res_id, terminal_id=raw_tid)
                        unread = unread_by_term.get(suuid) or []
                        ws_unread_count += len(unread)
                        if unread and ws_preview is None:
                            top = unread[-1]
                            ws_preview = top.get("body") or top.get("subtitle") or top.get("title")
                            if isinstance(top.get("created_at_ms"), (int, float)):
                                ws_preview_at = float(top["created_at_ms"]) / 1000.0

                        agent_source = tab.get("agent") or (live_agent[1] if live_agent else None)
                        agent_state = None
                        if dialog is not None:
                            agent_state = "blocked"
                        elif live_prog is not None:
                            agent_state = live_prog[0]
                        elif tab_ps_state and tab_ps_state != "clear":
                            agent_state = tab_ps_state
                        elif live_agent is not None and live_agent[0]:
                            agent_state = live_agent[0]

                        term_entry = {
                            "id": suuid,
                            "title": tab.get("title") or tab.get("name") or "",
                            "current_directory": cwd,
                            "is_focused": bool(tab.get("focused") or tab.get("selected")),
                            "is_ready": is_ready,
                            "agent_source": agent_source,
                            "agent_state": agent_state,
                            "surface_kind": "pty",
                        }
                        if dialog is not None:
                            term_entry["pending_dialog"] = dialog
                        ws_terminals.append(term_entry)

            gid = ws.get("group_id")
            workspaces.append({
                "id": ws_uuid,
                "window_id": ws.get("window_id"),
                "title": ws_title,
                "current_directory": ws_cwd,
                "is_selected": bool(ws.get("selected") or ws.get("is_selected") or ws.get("active")),
                "is_pinned": bool(ws.get("pinned") or ws.get("is_pinned")),
                "group_id": cmux_next_uuid("grp", str(gid)) if gid else None,
                "has_unread": ws_unread_count > 0,
                "unread_count": ws_unread_count,
                "preview": ws_preview,
                "preview_at": ws_preview_at,
                "last_activity_at": None,
                "terminals": ws_terminals,
            })

        self.surface_uuid_to_num = new_uuid_to_num
        self.surface_num_to_uuid = new_num_to_uuid
        self.surface_uuid_to_term_id = new_uuid_to_term_id
        self.surface_uuid_to_term_res_id = new_uuid_to_term_res_id
        self.surface_uuid_to_size = new_uuid_to_size
        self.surface_uuid_to_acpmux = new_uuid_to_acpmux
        self.workspace_uuid_to_raw = new_ws_to_raw
        self.process_info_by_surface = new_proc_info
        return {"groups": groups, "workspaces": workspaces}

    def _require_surface_num(self, surface_uuid):
        snum = self.surface_uuid_to_num.get(surface_uuid)
        if snum is None:
            raise Failure("not_found", "Terminal surface not found")
        return snum

    def call(self, method, params):
        if method == "mobile.workspace.list":
            return self._list_workspaces()
        if method == "system.tree":
            return {"windows": []}
        if method == "mobile.terminal.viewport":
            suuid = params.get("surface_id")
            snum = self.surface_uuid_to_num.get(suuid)
            if snum is None:
                if suuid in self.surface_uuid_to_acpmux:
                    return {}
                raise Failure("not_found", "Terminal surface not found")
            if params.get("clear") is True:
                if snum in self.render_attached:
                    try:
                        self._tui_call("release-attached-view-size", {"surface": snum})
                    except Failure:
                        pass
                    try:
                        self._tui_call("detach-attached-view", {"surface": snum})
                    except Failure:
                        pass
                    self.render_attached.pop(snum, None)
            return {}
        if method == "terminal.size_counts.set":
            snum = self.surface_uuid_to_num.get(params.get("surface_id"))
            if snum is not None:
                try:
                    self._tui_call("set-size-counts", {"surface": snum, "counts": params.get("counts")})
                except Failure:
                    pass
            return {}
        if method == "terminal.size_policy.set":
            snum = self.surface_uuid_to_num.get(params.get("surface_id"))
            if snum is not None:
                try:
                    self._tui_call("set-size-policy", {"surface": snum, "policy": params.get("policy")})
                except Failure:
                    pass
            return {}
        if method == "mobile.terminal.replay":
            suuid = params.get("surface_id")
            snum = self._require_surface_num(suuid)
            want_cols = params.get("viewport_columns")
            want_rows = params.get("viewport_rows")
            if snum not in self.render_attached:
                default_cols, default_rows = self.surface_uuid_to_size.get(snum, self.surface_uuid_to_size.get(suuid, (80, 24)))
                cols = int(want_cols) if isinstance(want_cols, int) else default_cols
                rows = int(want_rows) if isinstance(want_rows, int) else default_rows
                self._tui_call("attach-surface", {
                    "surface": snum,
                    "mode": "render",
                    "cols": cols,
                    "rows": rows,
                })
                self.render_attached[snum] = (cols, rows)
                # Wait briefly for the immediate render-state event if not yet drained.
                if snum not in self.render_grids:
                    self.drain_events(wait=0.25)
            elif isinstance(want_cols, int) and isinstance(want_rows, int):
                if self.render_attached.get(snum) != (want_cols, want_rows):
                    try:
                        self._tui_call("resize-attached-view", {
                            "surface": snum,
                            "cols": want_cols,
                            "rows": want_rows,
                        })
                        self.render_attached[snum] = (want_cols, want_rows)
                    except Failure:
                        pass
            self.drain_events(wait=0.0)
            grid = self._build_render_grid_v1(suuid, snum, params.get("max_scrollback_rows", 0))
            return {"render_grid": grid} if grid is not None else {}
        if method in ("mobile.terminal.input", "mobile.terminal.paste"):
            snum = self._require_surface_num(params.get("surface_id"))
            self._tui_call("send", {
                "surface": snum,
                "text": params.get("text") or "",
                "paste": (method == "mobile.terminal.paste"),
                "submit": False,
            })
            return {}
        if method == "surface.send_key":
            snum = self._require_surface_num(params.get("surface_id"))
            key = params.get("key") or ""
            self._tui_call("send-key", {"surface": snum, "keys": [key]})
            return {}
        if method == "mobile.terminal.scroll":
            suuid = params.get("surface_id")
            snum = self._require_surface_num(suuid)
            delta_lines = int(params.get("delta_lines") or 0)
            term_res = self.surface_uuid_to_term_res_id.get(suuid)
            if term_res:
                try:
                    self._v2_call("terminal.input.mouse", {
                        "terminal": term_res,
                        "kind": "wheel",
                        "row": int(params.get("row") or 0),
                        "column": int(params.get("col") or 0),
                        "delta_rows": -delta_lines,
                    })
                    return {}
                except Failure:
                    pass
            self._tui_call("scroll-surface", {"surface": snum, "delta": -delta_lines})
            return {}
        if method == "mobile.terminal.mouse":
            suuid = params.get("surface_id")
            self._require_surface_num(suuid)
            term_res = self.surface_uuid_to_term_res_id.get(suuid)
            if not term_res:
                raise Failure("no_mouse", "Terminal does not expose a v2 mouse target")
            row = int(params.get("row") or 0)
            col = int(params.get("col") or 0)
            self._v2_call("terminal.input.mouse", {
                "terminal": term_res, "kind": "down", "button": "left", "row": row, "column": col,
            })
            self._v2_call("terminal.input.mouse", {
                "terminal": term_res, "kind": "up", "button": "left", "row": row, "column": col,
            })
            return {}
        if method == "surface.create":
            req = {}
            ws_uuid = params.get("workspace_id")
            if ws_uuid and ws_uuid in self.workspace_uuid_to_raw:
                req["workspace"] = self.workspace_uuid_to_raw[ws_uuid]
            if params.get("working_directory"):
                req["cwd"] = params["working_directory"]
            if params.get("initial_command"):
                req["command"] = params["initial_command"]
            if isinstance(params.get("startup_environment"), dict):
                req["env"] = params["startup_environment"]
            created = self._tui_call("create-terminal", req)
            raw_tid = created.get("terminal_id") or ("surface:%s" % created.get("surface"))
            raw_ws = str(created.get("workspace") or created.get("workspace_id") or (ws_uuid or "default"))
            suuid = cmux_next_uuid("term", raw_tid)
            wuuid = ws_uuid if (ws_uuid and not created.get("workspace")) else cmux_next_uuid("ws", raw_ws)
            if isinstance(created.get("surface"), int):
                self.surface_uuid_to_num[suuid] = created["surface"]
                self.surface_num_to_uuid[created["surface"]] = suuid
            self.surface_uuid_to_term_id[suuid] = raw_tid
            if isinstance(created.get("terminal_resource_id"), str):
                self.surface_uuid_to_term_res_id[suuid] = created["terminal_resource_id"]
            self.workspace_uuid_to_raw[wuuid] = raw_ws
            return {"surface_id": suuid, "workspace_id": wuuid}
        if method == "workspace.create":
            req = {"create_workspace": True}
            if params.get("title"):
                req["workspace_name"] = params["title"]
            if params.get("cwd"):
                req["cwd"] = params["cwd"]
            if params.get("initial_command"):
                req["command"] = params["initial_command"]
            created = self._tui_call("create-terminal", req)
            raw_tid = created.get("terminal_id") or ("surface:%s" % created.get("surface"))
            raw_ws = str(created.get("workspace") or created.get("workspace_id") or "default")
            suuid = cmux_next_uuid("term", raw_tid)
            wuuid = cmux_next_uuid("ws", raw_ws)
            if isinstance(created.get("surface"), int):
                self.surface_uuid_to_num[suuid] = created["surface"]
                self.surface_num_to_uuid[created["surface"]] = suuid
            self.surface_uuid_to_term_id[suuid] = raw_tid
            if isinstance(created.get("terminal_resource_id"), str):
                self.surface_uuid_to_term_res_id[suuid] = created["terminal_resource_id"]
            self.workspace_uuid_to_raw[wuuid] = raw_ws
            return {"surface_id": suuid, "workspace_id": wuuid}
        if method == "surface.close":
            suuid = params.get("surface_id")
            snum = self._require_surface_num(suuid)
            self._tui_call("close-surface", {"surface": snum})
            self.render_attached.pop(snum, None)
            self.render_grids.pop(snum, None)
            return {}
        if method == "workspace.close":
            wuuid = params.get("workspace_id")
            raw_ws = self.workspace_uuid_to_raw.get(wuuid)
            if not raw_ws:
                raise Failure("not_found", "Workspace not found")
            self._tui_call("close-workspace", {"workspace": raw_ws})
            return {}
        raise Failure("unsupported", "Unsupported cmux-next method: " + str(method))

    def acpmux_read(self, session_id, after_seq=None):
        if self.acpmux_client is None:
            raise Failure("unavailable", "acpmux is not available on this Host")
        params = {"sessionId": session_id}
        if isinstance(after_seq, int) and after_seq > 0:
            params["afterSeq"] = after_seq
        result = self.acpmux_client.call("_acpmux/attach", params)
        return result if isinstance(result, dict) else {}

    def acpmux_prompt(self, session_id, text, steer=False):
        if self.acpmux_client is None:
            raise Failure("unavailable", "acpmux is not available on this Host")
        params = {
            "sessionId": session_id,
            "prompt": [{"type": "text", "text": text}],
        }
        if steer:
            params["steerOnly"] = True
        result = self.acpmux_client.call("session/prompt", params)
        return result if isinstance(result, dict) else {}

    def acpmux_cancel(self, session_id):
        if self.acpmux_client is None:
            raise Failure("unavailable", "acpmux is not available on this Host")
        result = self.acpmux_client.call("session/cancel", {"sessionId": session_id})
        return result if isinstance(result, dict) else {}

    def feed_list(self):
        return {"items": self._fetch_feed_dialogs()}

    def feed_reply(self, request_id, kind, selections=None, mode=None):
        if self.app_client is None:
            raise Failure("unavailable", "cmux-next app control socket is not available")
        if kind == "question":
            if not isinstance(selections, list) or not all(isinstance(s, str) for s in selections):
                raise Failure("invalid", "selections must be a list of strings")
            return self.app_client.call("feed.question.reply", {
                "request_id": request_id,
                "selections": selections,
            })
        if kind == "permission":
            if mode != "deny":
                raise Failure("person_required", "Approving this permission requires confirming in the cmux window on the Mac.")
            return self.app_client.call("feed.permission.reply", {
                "request_id": request_id,
                "mode": "deny",
            })
        raise Failure("invalid", "kind must be question or permission")


class Output:
    """Standard output that never blocks, so a stalled SSH channel stops the polling instead."""

    def __init__(self, descriptor):
        self.descriptor = descriptor
        self.buffer = bytearray()
        self.broken = False
        os.set_blocking(descriptor, False)

    def emit(self, event):
        line = json.dumps(event, ensure_ascii=False, separators=(",", ":"))
        self.buffer += line.encode("utf-8", "replace") + b"\n"
        self.flush()

    def flush(self):
        """Writes what the reader will take now, and says whether it took any."""
        taken = False
        while self.buffer and not self.broken:
            try:
                count = os.write(self.descriptor, self.buffer)
            except BlockingIOError:
                break
            except OSError:
                self.broken = True
                break
            del self.buffer[:count]
            taken = True
        return taken

    def drain(self, seconds):
        deadline = time.monotonic() + seconds
        while self.buffer and not self.broken and time.monotonic() < deadline:
            select.select([], [self.descriptor], [], max(0.0, deadline - time.monotonic()))
            self.flush()


class Attachment:
    """One viewer's hold on one terminal. Its identity is also the name it sizes the pane under."""

    def __init__(self, surface, client):
        self.surface = surface
        self.identifier = os.urandom(16).hex()
        self.participant = participant_of(client, self.identifier)
        self.poll_at = 0.0
        self.check_at = 0.0
        self.painted = None
        self.paint_revision = None
        self.backfill = True
        # How many screens this attachment has been sent.
        self.screens = 0
        # The size this viewer wants, and whether it is renewing it.
        self.size = None
        self.asserting = False
        self.policy_set = False
        self.priority_key = None
        self.last_grid_size = None
        self.size_changed_at = 0.0
        self.renew_at = 0.0
        self.last_alt_size = None
        self.seen_primary = False
        self.alt_since = 0.0
        self.alt_borrow_until = 0.0
        self.nudge_target = None
        self.nudge_restore_at = None
        self.nudge_deadline = 0.0
        self.refill_recoveries()
        # Polled faster until then, and a changed screen held back until `emit_at` is sent then.
        self.boost_until = 0.0
        self.emitted_at = -math.inf
        # A settle's screen is sent whatever else says.
        self.forced = False
        # Paused while hidden so retained attachments send zero background polls.
        self.paused = False
        # Wire delta caches (reset per attachment).
        self.wire_theme = None
        self.wire_modes = None
        self.wire_scrollback = None
        self.wire_meta = None
        self.wire_rows = None

    def resume(self, now):
        """Ends a pause. cmux may have dropped the size meanwhile, so it is asked for again at
        once, and gets the usual time to apply it before the first nudge."""
        if self.paused:
            self.paused = False
            self.size_changed_at = now
            self.refill_recoveries()
            self.renew_at = 0.0

    def refill_recoveries(self):
        """For a size newly asked for. cmux moving to that size and off it again is no such
        thing: a pane that keeps flapping runs out, and stays as cmux has it."""
        self.mismatch_nudges = 0
        self.recoveries = 0
        self.converged_at = None

    def lose_convergence(self, now):
        """cmux shows another size. Only a size that held for long enough until now gives back
        what was spent on it."""
        if self.converged_at is not None and now - self.converged_at >= CONVERGED_FOR:
            self.recoveries = 0
        self.converged_at = None

    def spend_recovery(self):
        """Whether this size may be pressed on cmux once more."""
        if self.recoveries >= RECOVERY_BUDGET:
            return False
        self.recoveries += 1
        return True


def participant_of(client, identifier):
    return "kevin-%s-%s" % (client, identifier)


def cmux_key(name):
    """cmux's name for a key, such as `ctrl-shift-up`, or None when it cannot press it."""
    if name in KEYS:
        return KEYS[name]
    *held, key = name.split("-")
    if held and key in MODIFIABLE and len(set(held)) == len(held) and set(held) <= MODIFIERS:
        return "+".join(held + [key])
    return None


def uuid_of(command, key):
    value = command.get(key)
    if not isinstance(value, str) or not UUID.match(value):
        raise Failure("invalid", key + " must be a UUID")
    return value


def identifier_of(command):
    value = command.get("attachment")
    if not isinstance(value, str) or not IDENTIFIER.match(value):
        raise Failure("invalid", "attachment must name an attachment")
    return value


def text_of(value):
    return isinstance(value, str) and "\0" not in value


def launch_of(command, state, for_workspace=False):
    """The `surface.create` or `workspace.create` fields that start a terminal with its program,
    in one request, and the file that carries them, if any."""
    cwd = command.get("cwd")
    arguments = command.get("argv", [])
    environment = command.get("env", {})
    if cwd is not None and not (text_of(cwd) and cwd):
        raise Failure("invalid", "cwd must be a path")
    if not isinstance(arguments, list) or not all(map(text_of, arguments)):
        raise Failure("invalid", "argv must be a list of strings")
    if not isinstance(environment, dict) or not all(
            VARIABLE.match(name) and text_of(value) for name, value in environment.items()):
        raise Failure("invalid", "env must map variable names to strings")
    if for_workspace:
        fields = {"focus": False, "eager_load_terminal": True}
        if cwd is not None:
            fields["cwd"] = cwd
    else:
        fields = {} if cwd is None else {"working_directory": cwd}
    if not arguments and not environment:
        return fields, None
    import shlex
    shell = pwd.getpwuid(os.getuid()).pw_shell or "/bin/zsh"
    starter = shell if os.path.basename(shell) in LOGIN_SHELLS else "/bin/zsh"
    script = ["unset KEVIN_LAUNCH", 'rm -f -- "$0"']
    script += ["export %s=%s" % (name, shlex.quote(value)) for name, value in sorted(environment.items())]
    script += [SHIMS, REPORT_TTY]
    script.append("exec " + " ".join(map(shlex.quote, arguments or [shell, "-l"])))
    path = state.create("\n".join(script) + "\n", "launch-", ".sh")
    if for_workspace:
        # cmux's `workspace.create` ignores `startup_environment`; pass the launch file directly.
        fields["initial_command"] = "%s -lic %s" % (
            shlex.quote(starter), shlex.quote("exec /bin/sh " + shlex.quote(path)))
    else:
        fields["initial_command"] = "%s -lic %s" % (shlex.quote(starter), shlex.quote(LAUNCH))
        fields["startup_environment"] = {"KEVIN_LAUNCH": path}
    return fields, path


def resolve_git_repo(cwd):
    """Walk up from cwd to find the enclosing git checkout or linked worktree."""
    if not cwd:
        return None
    expanded = os.path.expanduser(cwd)
    if not os.path.isabs(expanded):
        return None
    cur = os.path.abspath(expanded)
    for _ in range(64):
        dotgit = os.path.join(cur, ".git")
        try:
            st = os.lstat(dotgit)
        except OSError:
            st = None
        if st is not None:
            if stat.S_ISDIR(st.st_mode):
                return {
                    "repo_name": os.path.basename(cur) or cur,
                    "repo_root": cur,
                    "checkout_path": cur,
                    "is_linked_worktree": False,
                }
            if stat.S_ISREG(st.st_mode):
                return parse_gitdir_file(dotgit, cur)
            return None
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent
    return None


def parse_gitdir_file(dotgit_path, checkout_path):
    try:
        with open(dotgit_path, "rb") as handle:
            raw = handle.read(4096)
    except OSError:
        return None
    lines = raw.splitlines()
    first = lines[0].decode("utf-8", errors="replace").strip() if lines else ""
    if not first.lower().startswith("gitdir:"):
        return None
    target = first[len("gitdir:"):].strip()
    if not target:
        return None
    if not os.path.isabs(target):
        target = os.path.normpath(os.path.join(checkout_path, target))
    else:
        target = os.path.normpath(target)
    repo_root = None
    is_worktree = False
    try:
        with open(os.path.join(target, "commondir"), "rb") as handle:
            rel = handle.read(4096).decode("utf-8", errors="replace").strip()
        if rel:
            common_git = rel if os.path.isabs(rel) else os.path.normpath(os.path.join(target, rel))
            if os.path.basename(common_git) == ".git":
                repo_root = os.path.dirname(common_git)
                is_worktree = repo_root != checkout_path
    except OSError:
        pass
    if repo_root is None:
        marker = os.sep + ".git" + os.sep + "worktrees" + os.sep
        if marker in target:
            repo_root = target.split(marker, 1)[0] or "/"
            is_worktree = True
        else:
            repo_root = checkout_path
    return {
        "repo_name": os.path.basename(repo_root) or repo_root,
        "repo_root": repo_root,
        "checkout_path": checkout_path,
        "is_linked_worktree": is_worktree,
    }


def pick(value, keys):
    return {key: value.get(key) for key in keys}


def _pick_terminal(terminal):
    out = pick(terminal, TERMINAL_KEYS)
    for key in OPTIONAL_TERMINAL_KEYS:
        val = terminal.get(key)
        if val is not None:
            out[key] = val
    return out


def inventory_of(listing):
    return {
        "groups": [pick(group, GROUP_KEYS) for group in listing.get("groups") or []],
        "workspaces": [
            dict(
                pick(workspace, WORKSPACE_KEYS),
                terminals=[_pick_terminal(terminal) for terminal in workspace.get("terminals") or []])
            for workspace in listing.get("workspaces") or []
        ],
    }


def surfaces_of(inventory):
    return {
        terminal["id"]: workspace["id"]
        for workspace in inventory["workspaces"]
        for terminal in workspace["terminals"]
    }


class Loop:
    def __init__(
            self, connect, processes, environments, client, timing, output, state, first_generation,
            helper_dir=None, event_connect=None):
        self.connector = connect
        self.event_connector = event_connect
        self.event_sock = None
        self.event_buffer = b""
        self.key_sent_at = {}
        self.fast_list_deadlines = []
        self.helper_dir = helper_dir
        self.boot = None
        self.boot_retry_at = -math.inf
        self.summaries = {}
        self.summaries_stamp = None
        self.summaries_checked_at = -math.inf
        self.summaries_wrote = None
        # Per terminal: its foreground process and the line it had then, and whether it has since
        # changed under that line.
        self.occupants = {}
        self.statuses = {}
        self.statuses_stamp = None
        self.statuses_checked_at = -math.inf
        self.statuses_wrote = None
        self.status_occupants = {}
        self.program_statuses = {}
        self.program_status_occupants = {}
        self.omp_output_activity = {}
        self.omp_surfaces = set()
        self.git_repos = {}
        self.summary_sent_at = -math.inf
        self.missing_ttys = {}
        self.process_ttys = set()
        self.processes = processes or self.read_active_processes
        self.environments = environments
        self.environment_ttys = {}
        self.environments_at = 0.0
        # The sizes cmux may still apply, as (surface, participant): when last renewed, and the
        # pipe to the process that gives them back should this one not.
        self.held = {}
        self.policy_held = set()
        self.guard = None
        self.client = client
        self.timing = timing
        self.output = output
        self.state = state
        self.execution = os.urandom(16).hex()
        self.marker_at = 0.0
        self.sweep_at = time.monotonic() + timing["sweep"]
        self.cmux = None
        # Unlike any other exec's, so a command meant for one never matches another.
        self.generation = int.from_bytes(os.urandom(5), "big") if first_generation is None else first_generation
        self.attached = {}
        self.listed = {}
        self.inventory = None
        self.list_at = 0.0
        self.retry_at = 0.0
        self.failures = 0
        self.reported = None
        self.heard_at = time.monotonic()
        self.alive_at = self.heard_at + timing["heartbeat"]
        self.pending = b""
        self.stopping = False
        self.deadline = 0.0
        self.commands = {
            "refresh": self.refresh_requested,
            "attach": self.attach,
            "detach": self.detach,
            "input": self.input,
            "key": self.key,
            "settle": self.settle,
            "scroll": self.scroll,
            "click": self.click,
            "wheel": self.wheel,
            "viewport": self.viewport,
            "clear_viewport": self.clear_viewport,
            "set_paused": self.set_paused,
            "create_terminal": self.create_terminal,
            "create_workspace": self.create_workspace,
            "close": self.close_target,
            "acpmux_read": self.acpmux_read,
            "acpmux_prompt": self.acpmux_prompt,
            "acpmux_cancel": self.acpmux_cancel,
            "feed_list": self.feed_list,
            "feed_reply": self.feed_reply,
        }

    def claim_execution(self):
        """Makes this the one exec of its client that may act."""
        self.state.prepare()
        self.state.sweep(self.timing["launch"])
        self.state.write("exec-" + self.client, self.execution)

    def superseded(self):
        return self.state.read("exec-" + self.client) not in (None, self.execution)

    def emit(self, kind, **fields):
        self.output.emit(dict(t=kind, **fields))

    def event(self, kind, **fields):
        self.emit(kind, gen=self.generation, **fields)

    def connect(self):
        cmux = None
        try:
            connected = self.connector()
            if len(connected) == 3 and isinstance(connected[2], dict) and connected[2].get("backend") == "cmux-next":
                connection, path, meta = connected
                cmux = CmuxNext(connection, path, self.timing["call"], meta=meta)
            else:
                connection, path = connected[:2]
                cmux = Cmux(connection, self.timing["call"])
            listing = cmux.call("mobile.workspace.list", {})
        except Unavailable as error:
            self.unavailable(error.reason, error.detail, cmux)
        except OSError as error:
            stopped = error.errno in (errno.ENOENT, errno.ECONNREFUSED)
            self.unavailable("not_running" if stopped else "socket_error", str(error), cmux)
        except (Lost, Failure) as error:
            self.unavailable("socket_error", str(error), cmux)
        else:
            self.cmux = cmux
            self.generation += 1
            self.failures = 0
            self.reported = None
            self.inventory = None
            self.tree_ttys, self.tree_at = {}, 0.0
            self.front, self.processes_at = {}, 0.0
            self.environment_ttys.clear()
            self.missing_ttys.clear()
            self.environments_at = 0.0
            self.boot = cmux.boot_id if isinstance(cmux, CmuxNext) else None
            self.boot_retry_at = -math.inf
            self.summaries, self.summaries_stamp, self.summaries_checked_at = {}, None, -math.inf
            self.summaries_wrote, self.occupants = None, {}
            self.statuses, self.statuses_stamp, self.statuses_checked_at = {}, None, -math.inf
            self.statuses_wrote, self.status_occupants = None, {}
            self.key_sent_at.clear()
            self.fast_list_deadlines.clear()
            if not isinstance(cmux, CmuxNext):
                self.open_event_stream()
            self.event("connected", socket=path, now=host_now())
            self.publish(listing)
            # What an earlier link left sized.
            self.give_back_all(except_attached=True)

    def unavailable(self, reason, detail, cmux):
        if cmux:
            cmux.close()
        if (reason, detail) != self.reported:
            self.reported = (reason, detail)
            self.emit("unavailable", reason=reason, detail=detail)
        self.back_off()

    def back_off(self):
        delays = self.timing["backoff"]
        self.retry_at = time.monotonic() + delays[min(self.failures, len(delays) - 1)]
        self.failures += 1

    def open_event_stream(self):
        self.close_event_stream()
        if self.event_connector is None:
            return
        sock = None
        try:
            sock, _ = self.event_connector()
            request = {
                "id": "k-events",
                "method": "events.stream",
                "params": {"names": PROMPT_EVENTS, "include_heartbeats": False},
            }
            sock.settimeout(self.timing["call"])
            sock.sendall((json.dumps(request, separators=(",", ":")) + "\n").encode("utf-8"))
            sock.setblocking(False)
            # Opportunistically read the immediate events.stream ack so we capture boot_id
            # without opening a third cmux socket in peek_boot().
            buf = b""
            ack_deadline = time.monotonic() + min(0.2, self.timing["boot_call"])
            while b"\n" not in buf and len(buf) < 65536:
                rem = ack_deadline - time.monotonic()
                if rem <= 0:
                    break
                r, _, _ = select.select([sock], [], [], rem)
                if not r:
                    break
                try:
                    chunk = sock.recv(65536)
                except BlockingIOError:
                    break
                if not chunk:
                    raise OSError("event stream closed before ack")
                buf += chunk
        except (OSError, Unavailable):
            if sock is not None:
                try:
                    sock.close()
                except OSError:
                    pass
            return
        self.event_sock = sock
        self.event_buffer = buf
        if b"\n" in self.event_buffer:
            self._consume_event_buffer()

    def close_event_stream(self):
        if self.event_sock is not None:
            try:
                self.event_sock.close()
            except OSError:
                pass
            self.event_sock = None
        self.event_buffer = b""

    def read_events(self):
        if self.event_sock is None:
            return
        try:
            chunk = self.event_sock.recv(65536)
        except BlockingIOError:
            return
        except OSError:
            self.close_event_stream()
            return
        if not chunk:
            self.close_event_stream()
            return
        self.event_buffer += chunk
        if len(self.event_buffer) > COMMAND_LIMIT:
            self.close_event_stream()
            return
        self._consume_event_buffer()

    def _consume_event_buffer(self):
        woke = False
        while b"\n" in self.event_buffer:
            line, self.event_buffer = self.event_buffer.split(b"\n", 1)
            if line.startswith(b"ERROR:"):
                self.close_event_stream()
                return
            try:
                frame = json.loads(line)
            except ValueError:
                continue
            if frame.get("ok") is False:
                self.close_event_stream()
                return
            if frame.get("type") == "ack":
                boot = frame.get("boot_id")
                if isinstance(boot, str) and 0 < len(boot) <= 128:
                    self.boot = boot
            elif frame.get("type") == "event":
                woke = True
                if frame.get("name") == "program_status.changed":
                    self.note_program_status_event(frame)
        if woke:
            # Micro-coalesce bursts (~20ms) while replacing the 1.0s list poll on prompt/status transitions.
            self.list_at = min(self.list_at, time.monotonic() + 0.02)
            self.summaries_checked_at = -math.inf
            self.statuses_checked_at = -math.inf

    def note_program_status_event(self, frame):
        surface = frame.get("surface_id")
        payload = frame.get("payload")
        if not isinstance(surface, str) or not surface or not isinstance(payload, dict):
            return
        key = surface.upper()
        if payload.get("event") == "clear" and payload.get("id") == "":
            self.program_statuses.pop(key, None)
            self.program_status_occupants.pop(key, None)
            return
        records = payload.get("records")
        if not isinstance(records, list):
            return
        root = next((r for r in records if isinstance(r, dict) and r.get("id") == ""), None)
        if root is None:
            return
        status = normalize_program_status(root.get("state"))
        if status == "clear":
            self.program_statuses.pop(key, None)
            self.program_status_occupants.pop(key, None)
        elif status is not None:
            self.program_statuses[key] = ((status, time.time()), None)

    def disconnect(self):
        for surface in list(self.attached):
            self.drop(surface, "disconnected")
        self.close_event_stream()
        self.program_statuses.clear()
        self.program_status_occupants.clear()
        self.omp_output_activity.clear()
        self.cmux.close()
        self.cmux = None
        self.listed = {}
        self.back_off()

    def require_cmux(self):
        if self.cmux is None:
            raise Failure("disconnected", "cmux is not connected")

    def call(self, method, params):
        self.require_cmux()
        try:
            return self.cmux.call(method, params)
        except Unavailable as error:
            self.disconnect()
            self.unavailable(error.reason, error.detail, None)
            raise Failure("disconnected", error.detail)
        except Lost as error:
            self.disconnect()
            raise Failure("unknown_delivery", str(error))

    def drop(self, surface, reason):
        attachment = self.attached.pop(surface, None)
        if attachment:
            # cmux dropped the size with the pane.
            if reason == "closed":
                self.unhold((surface, attachment.participant))
            self.event("detached", surface_id=surface, attachment=attachment.identifier, reason=reason)
        return attachment

    def revoke(self, surface, participant):
        """Ends this client's hold on a terminal the Mac disconnected it from."""
        if self.superseded():
            # The user may have reopened since. The record stays for the loop that replaced
            # this one, which asks cmux about it.
            self.stopping = True
            self.drop(surface, "revoked")
            return
        try:
            self.state.write(revocation(self.client, surface), "revoked")
        except Failure:
            pass  # The size's record stays, so the next attach asks cmux again.
        else:
            self.unhold((surface, participant))
        attachment = self.drop(surface, "revoked")
        if attachment and attachment.participant != participant:
            self.release(attachment)

    def disconnected_size(self, surface, participant):
        """cmux said `detached` of a size, which a reopen since then makes old news."""
        if self.state.read(size_record(surface, participant)) is None:
            self.unhold((surface, participant))
        else:
            self.revoke(surface, participant)

    def environment_ttys_for(self, missing, claimed):
        """cmux learns a tty from a shell's prompt; the pane's processes show it sooner.

        This is an inference from their environments, and `claimed` ttys are another surface's.
        """
        unresolved = [surface for surface in missing if surface not in self.environment_ttys]
        if unresolved and time.monotonic() >= self.environments_at:
            self.environments_at = time.monotonic() + self.timing["environments"]
            try:
                found = ttys_by_environment(self.environments())
            except Exception as error:
                if not isinstance(error, OSError) and type(error).__module__ != "subprocess":
                    raise
                found = {}
            self.environment_ttys.update(
                (surface, found[surface]) for surface in unresolved
                if surface in found and found[surface] not in self.missing_ttys)
        guesses = {s: self.environment_ttys[s] for s in missing if s in self.environment_ttys}
        return {
            surface: tty for surface, tty in guesses.items()
            if tty not in claimed and list(guesses.values()).count(tty) == 1}

    def read_active_processes(self):
        try:
            return list_processes(self.process_ttys)
        except Exception as error:
            if type(error).__name__ != "CalledProcessError":
                raise
            # Darwin refuses the entire -t list if one PTY closed since discovery.
            # The unscoped snapshot still contains the processes on surviving PTYs.
            table = list_processes()
            missing = self.process_ttys.copy()
            for line in table.splitlines():
                fields = line.split(None, 4)
                if len(fields) >= 4:
                    missing.discard(fields[3])
            if missing:
                retry_at = time.monotonic() + self.timing["tree"]
                self.missing_ttys.update((tty, retry_at) for tty in missing)
                self.tree_ttys = {s: tty for s, tty in self.tree_ttys.items() if tty not in missing}
                self.environment_ttys = {s: tty for s, tty in self.environment_ttys.items() if tty not in missing}
                self.tree_at = self.environments_at = 0.0
            return table

    def foregrounds(self, surfaces, started):
        now = time.monotonic()
        if (surfaces.keys() != self.listed.keys() or now >= self.tree_at
                or any(s not in self.tree_ttys and s not in self.environment_ttys for s in started)):
            try:
                self.tree_ttys = ttys_of(self.call("system.tree", {"all_windows": True}))
            except Failure:
                if self.cmux is None:
                    return {}
                self.tree_ttys = {}
            self.tree_at = now + self.timing["tree"]
        self.missing_ttys = {tty: until for tty, until in self.missing_ttys.items() if now < until}
        ttys = {s: tty for s, tty in self.tree_ttys.items() if s in surfaces and tty not in self.missing_ttys}
        self.environment_ttys = {s: tty for s, tty in self.environment_ttys.items() if s in surfaces}
        missing = [s for s in started if s not in ttys]
        ttys.update(self.environment_ttys_for(missing, set(ttys.values())))
        active = set(ttys.values())
        if active != self.process_ttys or now >= self.processes_at:
            self.process_ttys = active
            self.processes_at = now + self.timing["processes"]
            try:
                self.front = foreground_by_tty(self.processes()) if active else {}
            except Exception as error:
                if not isinstance(error, OSError) and type(error).__module__ != "subprocess":
                    raise
                self.front = {}
        return {surface: (tty,) + self.front.get(tty, (None, None, None)) for surface, tty in ttys.items()
                if self.tree_ttys.get(surface) == tty or self.environment_ttys.get(surface) == tty}

    def current_boot(self):
        """cmux's boot, asked once a connection, and again only now and then after a refusal."""
        if self.boot is None and time.monotonic() >= self.boot_retry_at:
            self.boot = peek_boot(self.connector, self.timing["boot_call"])
            if self.boot is None:
                self.boot_retry_at = time.monotonic() + self.timing["boot_retry"]
        return self.boot

    def refresh_helper_file(self, filename, reader, items_attr, stamp_attr, checked_attr, wrote_attr):
        """Reads a Helper file when changed, at most once per `summaries` interval."""
        if self.helper_dir is None or time.monotonic() < getattr(self, checked_attr) + self.timing["summaries"]:
            return
        setattr(self, checked_attr, time.monotonic())
        path = os.path.join(self.helper_dir, "cmux", filename)
        try:
            info = os.lstat(path)
        except OSError:
            setattr(self, items_attr, {})
            setattr(self, stamp_attr, None)
            return
        boot = self.current_boot()
        stamp = (info.st_ino, info.st_mtime_ns, info.st_size, boot)
        if boot is None:
            setattr(self, items_attr, {})
            setattr(self, stamp_attr, None)
        elif stamp != getattr(self, stamp_attr):
            (items, wrote) = reader(path, boot)
            setattr(self, items_attr, items)
            setattr(self, wrote_attr, wrote)
            setattr(self, stamp_attr, stamp)
        wrote = getattr(self, wrote_attr)
        if wrote is None or not -5000 <= int(time.time() * 1000) - wrote <= int(
                self.timing["summary_age"] * 1000):
            setattr(self, items_attr, {})

    def refresh_summaries(self):
        """Reads the Helper's summaries and statuses when changed, at most once a second."""
        self.refresh_helper_file(
            "summaries.json", read_summaries, "summaries", "summaries_stamp",
            "summaries_checked_at", "summaries_wrote")
        self.refresh_helper_file(
            "statuses.json", read_statuses, "statuses", "statuses_stamp",
            "statuses_checked_at", "statuses_wrote")

    def occupied_from(self, table, occupants, terminal, stamp_of):
        key = terminal["id"].upper()
        found = table.get(key)
        if found is None:
            occupants.pop(key, None)
            return None
        value, session = found
        content = stamp_of(value, session)
        pid = terminal.get("foreground_pid")
        held = occupants.get(key)
        if held is None or held[1] != content:
            held = (pid, content, False)
        elif pid is not None and held[0] is None:
            held = (pid, content, held[2])
        elif pid is not None and pid != held[0]:
            held = (pid, content, True)
        occupants[key] = held
        return None if held[2] else value

    def occupied(self, terminal):
        """The line for a terminal, unless another program has taken over its pane since the Helper
        wrote it: the Helper learns of that a moment later, and until its words change the old
        line is not about the new program."""
        return self.occupied_from(self.summaries, self.occupants, terminal, lambda value, session: (session, value["at"]))

    def occupied_status(self, terminal):
        return self.occupied_from(self.statuses, self.status_occupants, terminal, lambda value, session: (session, value))

    def occupied_program_status(self, terminal):
        return self.occupied_from(
            self.program_statuses,
            self.program_status_occupants,
            terminal,
            lambda value, session: value,
        )

    def track_omp_output_working(self, terminal, output_at, recent_key, program_idle_at):
        key = terminal["id"].upper()
        if agent_program(terminal) not in OUTPUT_ACTIVITY_PROGRAMS or output_at is None:
            self.omp_output_activity.pop(key, None)
            return False
        pid = terminal.get("foreground_pid")
        now_ms = int(time.time() * 1000)
        prev = self.omp_output_activity.get(key)
        if prev is None or (pid is not None and prev[0] is not None and prev[0] != pid):
            self.omp_output_activity[key] = (pid, output_at, 0, now_ms)
            return False
        prev_pid, prev_at, streak, last_advance_ms = prev
        use_pid = pid if pid is not None else prev_pid
        if output_at > prev_at:
            if not recent_key:
                streak = min(streak + 1, 2) if (now_ms - last_advance_ms) <= 4500 else 1
                last_advance_ms = now_ms
            prev_at = output_at
        elif (now_ms - prev_at) > 4000:
            streak = 0
        self.omp_output_activity[key] = (use_pid, prev_at, streak, last_advance_ms)
        if program_idle_at is not None and prev_at <= int(program_idle_at * 1000):
            return False
        return streak >= 2 and (now_ms - prev_at) <= 4000

    def git_repo_for(self, cwd):
        if not cwd:
            return None
        now = time.monotonic()
        cached = self.git_repos.get(cwd)
        if cached and now < cached[0]:
            return cached[1]
        path = os.path.expanduser(cwd)
        info = resolve_git_repo(path) if os.path.isabs(path) and os.path.isdir(path) else None
        if len(self.git_repos) >= 256:
            self.git_repos.clear()
        self.git_repos[cwd] = (now + self.timing["git_cache"], info)
        return info

    def is_omp_surface(self, surface):
        return isinstance(surface, str) and surface.upper() in self.omp_surfaces

    def publish(self, listing):
        inventory = inventory_of(listing)
        started = [t["id"] for w in inventory["workspaces"] for t in w["terminals"] if t["is_ready"]]
        found = self.foregrounds(surfaces_of(inventory), started)
        if self.cmux is None:
            return
        self.refresh_summaries()
        omp_surfaces = set()
        next_procs = self.cmux.process_info_by_surface if isinstance(self.cmux, CmuxNext) else {}
        for workspace in inventory["workspaces"]:
            workspace_dir = workspace.get("current_directory")
            for terminal in workspace["terminals"]:
                tty, pid, command, born = found.get(terminal["id"], (None, None, None, None))
                pinfo = next_procs.get(terminal["id"])
                if pinfo:
                    if pid is None and isinstance(pinfo.get("foreground_pid"), int):
                        pid = pinfo["foreground_pid"]
                    elif pid is None and isinstance(pinfo.get("pid"), int):
                        pid = pinfo["pid"]
                    if not command and isinstance(pinfo.get("foreground_executable"), str) and pinfo["foreground_executable"]:
                        command = pinfo["foreground_executable"]
                    elif not command and isinstance(pinfo.get("command"), str) and pinfo["command"]:
                        command = pinfo["command"]
                terminal.update(tty=tty, foreground_pid=pid, foreground_executable=command, foreground_start=born)
                raw_title = terminal.get("title") or ""
                src_low = (terminal.get("agent_source") or "").lower()
                exe_low = os.path.basename(command or "").lower()
                if src_low in OMP_PROGRAMS or exe_low in OMP_PROGRAMS or is_omp_title(raw_title):
                    omp_surfaces.add(terminal["id"].upper())
                has_title_spinner = title_has_spinner(raw_title)
                if raw_title:
                    stripped_title = strip_title_spinners(raw_title)
                    if stripped_title:
                        terminal["title"] = stripped_title
                repo_info = self.git_repo_for(terminal.get("current_directory") or workspace_dir)
                if repo_info is not None:
                    terminal.update(repo_info)
                output_at = pane_output_at(terminal, born)
                summary = self.occupied(terminal)
                if summary is not None:
                    terminal["summary"] = summary
                elif output_at is not None:
                    terminal["output_at_ms"] = output_at
                helper_status = self.occupied_status(terminal)
                prog_entry = self.occupied_program_status(terminal)
                prog_status = prog_entry[0] if prog_entry is not None else None
                prog_at = prog_entry[1] if prog_entry is not None else None
                key_at = self.key_sent_at.get(terminal["id"].upper())
                recent_key = key_at is not None and (time.time() - key_at) < 3.5
                omp_active_output = self.track_omp_output_working(
                    terminal, output_at, recent_key, prog_at if prog_status == "idle" else None)
                cmux_live = terminal.get("agent_state")
                cmux_cleared = cmux_live is not None and not is_cmux_attention_state(cmux_live)
                stale_helper_status = (
                    recent_key and cmux_cleared
                    and (self.statuses_wrote is None or (self.statuses_wrote / 1000.0) <= key_at)
                )
                stale_prog_status = (
                    recent_key and cmux_cleared
                    and prog_at is not None and prog_at <= key_at
                )
                stale_summary_ask = (
                    recent_key and cmux_cleared
                    and summary is not None and (summary.get("at", 0) / 1000.0) <= key_at
                )
                ask_overridden_by_prog = (
                    prog_status == "working"
                    and prog_at is not None
                    and summary is not None
                    and prog_at > (summary.get("at", 0) / 1000.0)
                )
                stale_agy_untracked_running = (
                    src_low in ("antigravity", "agy")
                    and is_cmux_working_state(terminal.get("agent_state"))
                    and prog_status is None
                    and helper_status is None
                    and self.statuses_wrote is not None
                    and not has_title_spinner
                    and not recent_key
                    and (output_at is None or (int(time.time() * 1000) - output_at) > 120_000)
                )
                if prog_status in ("blocked", "error") and not stale_prog_status:
                    terminal["agent_state"] = prog_status
                elif helper_status in ("blocked", "error") and not stale_helper_status:
                    terminal["agent_state"] = helper_status
                elif (summary is not None and summary.get("k") == "ask"
                      and not stale_summary_ask and not ask_overridden_by_prog
                      and terminal.get("agent_state") not in ("blocked", "error", "failed")):
                    terminal["agent_state"] = "blocked"
                elif (prog_status == "working"
                      and not is_cmux_working_state(terminal.get("agent_state"))
                      and not is_cmux_attention_state(terminal.get("agent_state"))):
                    terminal["agent_state"] = "working"
                elif (helper_status == "working"
                      and not is_cmux_working_state(terminal.get("agent_state"))
                      and not is_cmux_attention_state(terminal.get("agent_state"))):
                    terminal["agent_state"] = "working"
                elif ((has_title_spinner or omp_active_output)
                      and not is_cmux_working_state(terminal.get("agent_state"))
                      and not is_cmux_attention_state(terminal.get("agent_state"))):
                    terminal["agent_state"] = "working"
                elif ((prog_status == "idle" or helper_status == "idle" or stale_agy_untracked_running)
                      and not has_title_spinner and not omp_active_output
                      and is_cmux_working_state(terminal.get("agent_state"))):
                    terminal["agent_state"] = "idle"
        now = time.monotonic()
        self.list_at = now + self.timing["list"]
        self.fast_list_deadlines = [t for t in self.fast_list_deadlines if t > now]
        if self.fast_list_deadlines:
            self.list_at = min(self.list_at, self.fast_list_deadlines[0])
        self.omp_surfaces = omp_surfaces
        self.listed = surfaces_of(inventory)
        if inventory != self.inventory:
            # A summary or title changing alone is not worth a screenful of rows more than once in a while.
            only_summaries = self.inventory is not None and without_summaries(inventory) == without_summaries(
                self.inventory)
            # What was gained or is no longer to be shown goes at once.
            summary_changed = self.inventory is not None and summarized(self.inventory) != summarized(inventory)
            if not only_summaries or summary_changed or time.monotonic() >= self.summary_sent_at + self.timing["summary_gap"]:
                if only_summaries:
                    self.summary_sent_at = time.monotonic()
                previous = self.inventory
                self.inventory = inventory
                wheel = bool(self.timing["raw_wheel"])
                if (previous is not None
                        and len(inventory["workspaces"]) > 1
                        and inventory["groups"] == previous["groups"]):
                    prev_by_id = {w["id"]: w for w in previous["workspaces"]}
                    changed_ws = [w for w in inventory["workspaces"] if prev_by_id.get(w["id"]) != w]
                    if 0 < len(changed_ws) * 2 <= len(inventory["workspaces"]):
                        self.event(
                            "inventory",
                            wheel=wheel, attach_viewport=True,
                            delta=True,
                            workspace_ids=[w["id"] for w in inventory["workspaces"]],
                            workspaces=changed_ws,
                        )
                    else:
                        self.event("inventory", wheel=wheel, attach_viewport=True, **inventory)
                else:
                    self.event("inventory", wheel=wheel, attach_viewport=True, **inventory)
        for surface in [s for s in self.attached if s not in self.listed]:
            self.drop(surface, "closed")

    def refresh_requested(self, command):
        listing = self.inquire("mobile.workspace.list", {})
        self.inventory = None
        self.tree_at = self.processes_at = 0.0
        self.publish(listing)
        self.require_cmux()
        return {}

    def refresh(self):
        self.list_at = time.monotonic() + self.timing["list"]
        try:
            listing = self.call("mobile.workspace.list", {})
        except Failure:
            return
        self.publish(listing)

    def inquire(self, method, params):
        """A request that changes nothing, so that losing it means nothing was done."""
        try:
            return self.call(method, params)
        except Failure as error:
            if error.code == "unknown_delivery":
                raise Failure("disconnected", error.message)
            raise

    def ask(self, surface, participant):
        """Asks cmux whether the Mac disconnected this viewer, by a request that changes nothing.

        The control socket refuses a disconnected viewer here and on a clear only: its input,
        keys and replays go through, so this runs before each of them.
        """
        self.inquire("mobile.terminal.viewport", {"surface_id": surface, "client_id": participant})

    def authorize(self, attachment):
        surface = attachment.surface
        try:
            self.ask(surface, attachment.participant)
        except Failure as error:
            if error.code == "detached":
                self.revoke(surface, attachment.participant)
                raise Failure("revoked", error.message)
            if error.code == "not_found":
                self.drop(surface, "closed")
            raise

    def yield_if_claimed(self, attachment):
        if attachment.asserting and self.state.read("claim-" + attachment.surface) != attachment.participant:
            attachment.asserting = False
            attachment.last_alt_size = None
            attachment.seen_primary = False
            attachment.alt_since = 0.0
            attachment.alt_borrow_until = 0.0
            attachment.nudge_target = None
            attachment.nudge_restore_at = None
            attachment.nudge_deadline = 0.0
            attachment.refill_recoveries()
            self.event(
                "viewport", surface_id=attachment.surface, attachment=attachment.identifier, active=False,
                reason="taken_over")
            self.release(attachment)

    def poll(self, surface):
        attachment = self.attached[surface]
        if attachment.paused and not attachment.forced:
            attachment.poll_at = math.inf
            return
        now = time.monotonic()
        if attachment.paused:
            attachment.poll_at = math.inf
        else:
            boosted = now < attachment.boost_until
            attachment.poll_at = now + (self.timing["boost_gap"] if boosted else self.timing["poll"])
        checked = now >= attachment.check_at
        if checked:
            if self.superseded():
                self.stopping = True
                return
            attachment.check_at = now + self.timing["renew"]
            try:
                self.authorize(attachment)
            except Failure:
                return
            # While cmux answered, this loop may have been replaced or told to stop, and the
            # size taken by another.
            if self.superseded() or self.leaving():
                self.stopping = True
                return
            self.yield_if_claimed(attachment)
            if self.attached.get(surface) is not attachment:
                return
        if attachment.asserting and attachment.nudge_target is not None:
            if (attachment.nudge_restore_at is not None and now >= attachment.nudge_restore_at) or now >= attachment.nudge_deadline:
                attachment.size = attachment.nudge_target
                attachment.nudge_target = None
                attachment.nudge_restore_at = None
                attachment.nudge_deadline = 0.0
                attachment.size_changed_at = now
                attachment.renew_at = 0.0
                attachment.forced = True
                attachment.boost_until = max(attachment.boost_until, now + max(self.timing["boost_for"], 1.2))
            else:
                attachment.poll_at = min(attachment.poll_at, now + 0.05)
        params = replay_of(surface)
        first = attachment.screens == 0
        if first:
            params["max_scrollback_rows"] = 0
        elif attachment.backfill:
            params["max_scrollback_rows"] = INITIAL_SCROLLBACK_ROWS
        if attachment.asserting and now >= attachment.renew_at and not checked:
            if self.superseded():
                self.stopping = True
                return
            self.yield_if_claimed(attachment)
            if self.attached.get(surface) is not attachment:
                return
        if attachment.asserting and now >= attachment.renew_at:
            # Also after a refusal: cmux can refuse while it resizes, and plain replays must keep painting.
            attachment.renew_at = now + self.timing["renew"]
            try:
                self.hold(attachment)
            except Failure:
                pass  # A size that cannot be recorded is not set.
            else:
                columns, rows = attachment.size
                params.update(client_id=attachment.participant, viewport_columns=columns, viewport_rows=rows)
                if attachment.policy_set:
                    params["counts_override"] = True
        try:
            result = self.call("mobile.terminal.replay", params)
        except Failure as error:
            if error.code == "not_found":
                self.drop(surface, "closed")
            elif error.code == "viewport_transition" and attachment.asserting:
                # Keep plain replays painting between retries (cmux can keep refusing
                # sized replays during a transition), while retrying sizing briskly.
                attachment.poll_at = now + 0.04
                attachment.renew_at = now + 0.18
                attachment.boost_until = max(attachment.boost_until, now + self.timing["boost_for"])
            return
        grid = result.get("render_grid")
        if isinstance(grid, dict) and isinstance(grid.get("columns"), int) and isinstance(grid.get("rows"), int):
            attachment.last_grid_size = (grid["columns"], grid["rows"])
        promoted = False
        if attachment.asserting and attachment.size is not None and isinstance(grid, dict):
            if (attachment.nudge_target is not None
                    and attachment.nudge_restore_at is None
                    and grid.get("columns") == attachment.size[0]
                    and grid.get("rows") == attachment.size[1]):
                attachment.nudge_restore_at = now + 0.42
                attachment.nudge_deadline = max(attachment.nudge_deadline, attachment.nudge_restore_at + 0.5)
                attachment.poll_at = min(attachment.poll_at, now + 0.05)
            promoted = bool(self.promote_mobile_size_policy(surface, attachment, result, grid, now))
        if self.attached.get(surface) is not attachment or self.leaving():
            return
        if promoted and attachment.screens > 0:
            # Skip emitting the stale pre-promotion clamped grid; the promoted poll runs immediately.
            return
        if self.paint(surface, attachment, grid, params["max_scrollback_rows"]):
            if first:
                # Yield to command input and drain the viewport before asking for history.
                if not attachment.paused:
                    attachment.poll_at = 0.0
            else:
                attachment.backfill = False

    def promote_mobile_size_policy(self, surface, attachment, result, grid, now):
        """When cmux's default `smallest` policy clamps the pane to a smaller Mac split
        (for example, 103x33 on MacBook vs 103x54 on an unfolded foldable), temporarily
        prioritize this mobile participant so the pane fills the phone's full grid.
        Restored to `smallest` on clear_viewport/detach/guard exit, and automatically falls
        back to the Mac participant if the mobile participant expires."""
        want_cols, want_rows = attachment.size
        got_cols, got_rows = grid.get("columns"), grid.get("rows")
        if got_cols == want_cols and got_rows == want_rows:
            if attachment.nudge_target is None:
                attachment.mismatch_nudges = 0
                if attachment.converged_at is None:
                    attachment.converged_at = now
            return
        attachment.lose_convergence(now)
        # cmux's MobileViewportApplyGovernor stages back-to-back resizes (such as
        # rotation + split-view sidebar toggle) for 400 ms before applying them.
        # Keep polling briskly and re-asserting briefly so the resized grid lands
        # as soon as the governor flushes rather than waiting for the 1 s renew tick.
        # Do not eagerly nudge columns by -1 on the first mismatch: differential TUIs
        # such as agy wrap/corrupt status lines and leave blank gaps across a double
        # resize. Let the target resize settle first; the 1.2 s stall-recovery nudges
        # below still kick in if cmux genuinely fails to apply the new row count.
        if now - attachment.size_changed_at < 6.0:
            attachment.boost_until = max(attachment.boost_until, now + 0.3)
            attachment.poll_at = min(attachment.poll_at, now + 0.05)
            attachment.renew_at = min(attachment.renew_at, now + 0.25)
        size_state = result.get("size_state")
        if not isinstance(size_state, dict):
            self.nudge_stalled_size(surface, attachment, now)
            return
        participants = size_state.get("participants")
        if not isinstance(participants, list):
            return
        target_id = "mobile:" + attachment.participant
        priority_key = None
        mobile_counts = True
        for participant in participants:
            if isinstance(participant, dict) and participant.get("id") == target_id:
                priority_key = participant.get("priority_key") or participant.get("id")
                attachment.priority_key = priority_key
                mobile_counts = (
                    participant.get("counts") is not False
                    and participant.get("effective_counts") is not False
                )
                break
        if not priority_key:
            # Mobile participant not yet registered in size_state (e.g. a plain replay
            # ran before renew_at or right after a viewport_transition); re-assert promptly.
            attachment.renew_at = min(attachment.renew_at, now + 0.15)
            return
        policy = size_state.get("policy") or {}
        has_priority = policy.get("mode") == "priority" and (policy.get("priority") or [None])[0] == priority_key
        key = (attachment.surface, attachment.participant)
        if has_priority and mobile_counts:
            was_policy_set = attachment.policy_set
            attachment.policy_set = True
            if key not in self.policy_held:
                self.policy_held.add(key)
                self.tell_guard({"hold_policy": list(key)})
            if not was_policy_set:
                attachment.boost_until = max(attachment.boost_until, now + self.timing["boost_for"])
                attachment.forced = True
                attachment.poll_at = 0.0
                attachment.renew_at = 0.0
            else:
                # Priority is already held, yet cmux kept returning an older grid size
                # (e.g. after a viewport_transition or governor drop).
                self.nudge_stalled_size(surface, attachment, now)
            return
        if self.superseded() or self.leaving():
            self.stopping = True
            return
        self.yield_if_claimed(attachment)
        if not attachment.asserting or not attachment.spend_recovery():
            return
        if not self.reapply_mobile_size_policy(attachment):
            return
        if not has_priority:
            # cmux resizes the pane only from here, so a stall is counted from here.
            attachment.size_changed_at = now
            attachment.mismatch_nudges = 0
        attachment.boost_until = max(attachment.boost_until, now + self.timing["boost_for"])
        attachment.forced = True
        attachment.poll_at = 0.0
        attachment.renew_at = 0.0
        return True

    def max_mismatch_nudges(self, surface):
        return 1 if self.is_omp_surface(surface) else 4

    def nudge_stalled_size(self, surface, attachment, now):
        """Asks for one cell less, then the exact size again, when cmux sits on an older grid.

        OMP gets a single row-only nudge: a column less would re-wrap its whole transcript.
        """
        is_omp = self.is_omp_surface(surface)
        stall_threshold = 2.0 if is_omp else 1.2
        max_nudges = self.max_mismatch_nudges(surface)
        columns, rows = attachment.size
        if (attachment.nudge_target is not None
                or attachment.mismatch_nudges >= max_nudges
                or now - attachment.size_changed_at < stall_threshold
                or (rows <= 10 if is_omp else columns <= 20)
                or not attachment.spend_recovery()):
            return
        attachment.mismatch_nudges += 1
        attachment.nudge_target = (columns, rows)
        attachment.size = (columns, rows - 1) if is_omp else (columns - 1, rows)
        attachment.nudge_restore_at = None
        attachment.nudge_deadline = now + 2.0
        attachment.size_changed_at = now
        attachment.renew_at = attachment.poll_at = 0.0
        attachment.forced = True
        attachment.boost_until = max(attachment.boost_until, now + max(self.timing["boost_for"], 1.2))

    def paint(self, surface, attachment, grid, scrollback_limit):
        if not isinstance(grid, dict):
            return
        now = time.monotonic()
        is_alt = grid.get("active_screen") == "alternate"
        is_omp = self.is_omp_surface(surface)
        if is_alt:
            if attachment.alt_since == 0.0:
                attachment.alt_since = now
        else:
            attachment.alt_since = 0.0
        is_inline_tui = is_omp or attachment.seen_primary
        if is_alt and is_inline_tui:
            # Inline TUIs such as omp borrow the alternate screen for ~100 ms while reflowing
            # a resize, then leave it and repaint the primary screen. Hold back that transient
            # alternate frame briefly during a resize so iOS does not perform two full resets.
            if attachment.size_changed_at > 0.0 and (now - attachment.size_changed_at) < 1.5:
                if attachment.alt_borrow_until == 0.0:
                    attachment.alt_borrow_until = now + 0.25
                if now < attachment.alt_borrow_until:
                    attachment.poll_at = min(attachment.poll_at, now + 0.04)
                    attachment.boost_until = max(attachment.boost_until, attachment.alt_borrow_until + 0.1)
                    return False
            if not is_omp:
                # Non-OMP surface remained on alternate screen past the resize borrow window
                # (e.g. Claude Code fullscreen or agy launched from a shell): promote it out
                # of inline-TUI mode so vertical-only resize nudges work normally.
                attachment.seen_primary = False
                is_inline_tui = False
        # A cmux that did not take the anchor says nothing of it: its rows may be scrolled back.
        grid = dict(grid, anchor=grid.get("anchor") or "viewport")
        revision = tuple(grid.get(k) for k in ("render_revision", "terminal_theme_revision", "state_seq"))
        if None not in revision:
            # The same capture can return a different slice for the backfill request.
            revision += (grid.get("render_epoch"), grid.get("scrollback_rows"), grid.get("columns"), grid.get("rows"))
            if not attachment.forced and revision == attachment.paint_revision:
                return True
        else:
            revision = None
        if (is_alt
                and not is_inline_tui
                and isinstance(grid.get("columns"), int)
                and isinstance(grid.get("rows"), int)):
            attachment.last_alt_size = (grid["columns"], grid["rows"])
        elif not is_alt:
            attachment.seen_primary = True
            attachment.last_alt_size = None
            attachment.alt_borrow_until = 0.0
        content = {key: value for key, value in grid.items() if key not in CAPTURE_COUNTERS}
        if attachment.forced or content != attachment.painted:
            if (not attachment.forced and not attachment.backfill and now < attachment.boost_until
                    and now < attachment.emitted_at + self.timing["boost_emit"]):
                # Not marked as painted: the next poll sends it, and the last change is never lost.
                attachment.poll_at = min(attachment.poll_at, attachment.emitted_at + self.timing["boost_emit"])
                return
            was_forced = attachment.forced
            attachment.forced = False
            attachment.emitted_at = now
            attachment.painted = content
            attachment.screens += 1
            wire_grid = self.compact_wire_grid(attachment, grid, forced=was_forced)
            wire_grid["max_scrollback_rows"] = scrollback_limit
            self.event(
                "grid", surface_id=surface, attachment=attachment.identifier, seq=attachment.screens, grid=wire_grid)
        attachment.paint_revision = revision
        return True

    def compact_wire_grid(self, attachment, grid, forced=False):
        """Strip unused fields and delta-encode unchanged theme, modes, scrollback, and screen rows."""
        out = {k: v for k, v in grid.items() if k not in CAPTURE_COUNTERS and k != "terminal_config_theme"}
        raw_styles = out.get("styles") or []
        style_by_id = {
            s.get("id", 0): {k: v for k, v in s.items() if k != "id"}
            for s in raw_styles if isinstance(s, dict)
        }

        theme_sig = (out.get("terminal_theme"), out.get("terminal_foreground"),
                     out.get("terminal_background"), out.get("terminal_cursor_color"))
        if attachment.wire_theme is not None and theme_sig == attachment.wire_theme:
            out.pop("terminal_theme", None)
            out.pop("terminal_foreground", None)
            out.pop("terminal_background", None)
            out.pop("terminal_cursor_color", None)
            out["theme_unchanged"] = True
        else:
            attachment.wire_theme = theme_sig

        modes_sig = out.get("modes") or []
        if attachment.wire_modes is not None and modes_sig == attachment.wire_modes:
            out.pop("modes", None)
            out["modes_unchanged"] = True
        else:
            attachment.wire_modes = modes_sig

        sb_raw = out.get("scrollback_spans") or []
        sb_rows = out.get("scrollback_rows") or 0
        cur_hist = out.get("history_rows")
        sb_base_meta = (out.get("row_space_revision"), out.get("columns"),
                        out.get("render_epoch"), out.get("active_screen"))
        cur_sb_by_row = {}
        cur_sb_norm = {}
        for sp in sb_raw:
            if not isinstance(sp, dict):
                continue
            r = sp.get("row")
            if isinstance(r, int):
                cur_sb_by_row.setdefault(r, []).append(sp)
                cur_sb_norm.setdefault(r, []).append(
                    (sp.get("column"), sp.get("text"), sp.get("cell_width"),
                     style_by_id.get(sp.get("style_id", 0)))
                )
        previous = attachment.wire_scrollback
        sb_delta_spans = None
        if (previous is not None
                and sb_base_meta == previous[0]
                and sb_rows == previous[1]
                and cur_hist == previous[2]
                and cur_sb_norm == previous[3]):
            out.pop("scrollback_spans", None)
            out["scrollback_unchanged"] = True
        elif (previous is not None
                and sb_base_meta == previous[0]
                and isinstance(sb_rows, int) and sb_rows > 0
                and isinstance(previous[1], int) and previous[1] > 0
                and cur_hist is not None and previous[2] is not None
                and cur_hist >= previous[2]):
            pushed = cur_hist - previous[2]
            kept = sb_rows - pushed
            if 0 < kept <= previous[1] and (pushed == 0 or pushed * 2 < sb_rows):
                offset = previous[1] - kept
                prev_norm = previous[3]
                if all(cur_sb_norm.get(r) == prev_norm.get(r + offset) for r in range(kept)):
                    sb_delta_spans = [
                        sp for r in range(kept, sb_rows) for sp in cur_sb_by_row.get(r, ())
                    ]
                    out["scrollback_spans"] = sb_delta_spans
                    out["scrollback_spans_delta"] = True
                    out["scrollback_pushed"] = pushed
        attachment.wire_scrollback = (sb_base_meta, sb_rows, cur_hist, cur_sb_norm)

        row_spans_raw = out.get("row_spans") or []
        cur_rows_raw = {}
        cur_rows_norm = {}
        for sp in row_spans_raw:
            if not isinstance(sp, dict):
                continue
            r = sp.get("row")
            if isinstance(r, int):
                cur_rows_raw.setdefault(r, []).append(sp)
                cur_rows_norm.setdefault(r, []).append(
                    (sp.get("column"), sp.get("text"), sp.get("cell_width"),
                     style_by_id.get(sp.get("style_id", 0)))
                )
        meta = (
            out.get("columns"), out.get("rows"), out.get("active_screen"),
            out.get("anchor"), out.get("render_epoch"), out.get("full", True),
        )
        rows_count = meta[1]
        used_style_ids = None
        if (not forced
                and attachment.wire_meta == meta
                and attachment.wire_rows is not None
                and isinstance(rows_count, int)
                and rows_count > 0):
            dirty = [r for r in range(rows_count) if cur_rows_norm.get(r) != attachment.wire_rows.get(r)]
            if len(dirty) * 5 < rows_count * 3:
                dirty_spans = [sp for r in dirty for sp in cur_rows_raw.get(r, ())]
                out["row_spans"] = dirty_spans
                out["row_spans_delta"] = True
                out["dirty_rows"] = dirty
                used_style_ids = {sp.get("style_id", 0) for sp in dirty_spans}
                if sb_delta_spans is not None:
                    used_style_ids.update(sp.get("style_id", 0) for sp in sb_delta_spans)
                elif not out.get("scrollback_unchanged"):
                    used_style_ids.update(sp.get("style_id", 0) for sp in sb_raw if isinstance(sp, dict))
        elif out.get("scrollback_unchanged") or sb_delta_spans is not None:
            used_style_ids = {sp.get("style_id", 0) for sp in row_spans_raw if isinstance(sp, dict)}
            if sb_delta_spans is not None:
                used_style_ids.update(sp.get("style_id", 0) for sp in sb_delta_spans)

        if used_style_ids is not None:
            out["styles"] = [
                s for s in raw_styles
                if isinstance(s, dict) and s.get("id", 0) in used_style_ids
            ]

        attachment.wire_meta = meta
        attachment.wire_rows = cur_rows_norm
        return out

    def hold(self, attachment):
        """Notes a size before cmux is told of it, here and with the watcher."""
        key = (attachment.surface, attachment.participant)
        if self.state.read(size_record(*key)) is None:
            self.state.note_size(*key)
        self.held[key] = time.monotonic()
        self.tell_guard({"hold": list(key)})

    def unhold(self, key):
        """Forgets a size that is known to be gone."""
        self.state.forget_size(*key)
        if key in self.policy_held:
            self.policy_held.discard(key)
            if self.guard is not None:
                self.tell_guard({"drop_policy": list(key)})
        if self.held.pop(key, None) is not None and self.guard is not None:
            self.tell_guard({"drop": list(key)})

    def tell_guard(self, entry):
        entries = [entry]
        if self.guard is None:
            self.guard = self.start_guard()
            # A new watcher is told everything held so far.
            entries = (
                [{"hold": list(key)} for key in self.held]
                + [{"hold_policy": list(key)} for key in self.policy_held]
                + ([entry] if "launch" in entry else [])
            )
        if self.guard is None:
            return
        try:
            for each in entries:
                os.write(self.guard, json.dumps(each).encode() + b"\n")
        except OSError:
            os.close(self.guard)
            self.guard = None

    def start_guard(self):
        """A process in a session of its own, with none of this exec's pipes, that waits for
        this one to go. Without it only the next connection could restore a pane."""
        try:
            readable, writable = os.pipe()
            child = os.fork()
        except OSError:
            return None
        if child:
            os.close(readable)
            return writable
        try:
            os.close(writable)
            os.setsid()
            for number in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
                signal.signal(number, signal.SIG_DFL)
            nothing = os.open(os.devnull, os.O_RDWR)
            for descriptor in (0, 1, 2):
                os.dup2(nothing, descriptor)
            if self.cmux:
                self.cmux.close()
            with os.fdopen(readable, encoding="utf-8") as lines:
                watch(lines, self.connector, self.timing, self.state, self.client)
        finally:
            os._exit(0)

    def fresh(self, key):
        """Whether cmux still knows the name, so that a bare clear restores the pane."""
        return key in self.held and time.monotonic() - self.held[key] < self.timing["fresh"]

    def give_back(self, key):
        try:
            restore(
                self.call, self.state, *key,
                fresh=self.fresh(key),
                policy_held=(key in self.policy_held),
                heartbeat=lambda: self.emit("alive", now=host_now()),
            )
        except Failure as error:
            if error.code == "detached":
                self.disconnected_size(*key)
                return
            if error.code != "not_found":
                return
        self.unhold(key)

    def give_back_all(self, except_attached=False):
        current = {(a.surface, a.participant) for a in self.attached.values()} if except_attached else set()
        for key in list(self.held):
            if key in self.held and key not in current and self.cmux is not None:
                self.give_back(key)

    def release(self, attachment):
        """Gives back the size this viewer may hold."""
        key = (attachment.surface, attachment.participant)
        if key in self.held and self.cmux is not None:
            self.give_back(key)

    def leave(self):
        self.give_back_all()
        if self.guard is not None:
            # The watcher takes what is left from here.
            os.close(self.guard)
            self.guard = None
        self.state.sweep(self.timing["launch"])

    def close_link(self):
        self.close_event_stream()
        if self.cmux is not None:
            self.cmux.close()

    def attachment(self, command):
        surface = uuid_of(command, "surface_id")
        identifier = identifier_of(command)
        attachment = self.attached.get(surface)
        if attachment is None or attachment.identifier != identifier:
            raise Failure("not_attached", "The terminal is not attached")
        return attachment

    def refuse_a_disconnected_client(self, surface):
        """A disconnect nothing has heard of yet shows when cmux is asked about each size
        this client may still have there."""
        for participant in self.state.sizes(self.client, surface):
            try:
                self.ask(surface, participant)
            except Failure as error:
                if error.code != "detached":
                    raise
                self.disconnected_size(surface, participant)
            else:
                if (surface, participant) not in self.held:
                    # An earlier exec left it, and this is the moment someone looks.
                    self.give_back((surface, participant))
        if self.state.revoked(self.client, surface):
            raise Failure("revoked", "This device was disconnected from the terminal on the Mac")

    def attach(self, command):
        surface = uuid_of(command, "surface_id")
        if surface not in self.listed:
            raise Failure("not_found", "Terminal surface not found")
        take = command.get("take") is True
        if take or "columns" in command or "rows" in command:
            self.viewport_dimensions(command)
        if surface in self.attached:
            self.release(self.attached[surface])
        self.require_cmux()
        # Before anything is forgiven: a loop replaced meanwhile speaks for nobody.
        self.still_wanted()
        # A new attachment is a new name to cmux, so only the user may undo a disconnect.
        if command.get("reopen") is True:
            self.state.reopen(self.client, surface)
        else:
            self.refuse_a_disconnected_client(surface)
        # Either may have lost cmux while it gave a size back.
        self.require_cmux()
        self.still_wanted()
        attachment = self.attached[surface] = Attachment(surface, self.client)
        reply = {"surface_id": surface, "attachment": attachment.identifier, "features": list(FEATURES)}
        if take:
            try:
                self.viewport(dict(command, attachment=attachment.identifier))
            except Failure:
                self.attached.pop(surface, None)
                raise
            reply["viewport_applied"] = True
        return reply

    def detach(self, command):
        attachment = self.attachment(command)
        self.release(attachment)
        self.attached.pop(attachment.surface, None)
        # False leaves the app to clear the size again later.
        released = (attachment.surface, attachment.participant) not in self.held
        return {"surface_id": attachment.surface, "released": released}

    def send(self, attachment, method, params, check=None, reserve=None, fence=False, boost=False):
        self.authorize(attachment)
        if check:
            check()
        self.still_wanted()
        if reserve:
            reserve()
            self.still_wanted()
        screens = attachment.screens
        try:
            result = self.call(method, params)
        except Failure as error:
            if error.code == "not_found":
                self.drop(attachment.surface, "closed")
            raise
        reply = {"surface_id": attachment.surface}
        # Input answers `queued`; a paste says so in `delivery`.
        queued = bool(result.get("queued") or result.get("delivery") == "queued")
        if queued:
            reply["queued"] = True
        if fence:
            # Only a screen sent after this many can show the command.
            reply.update(delivery="queued" if queued else "sent", after_seq=screens)
            # Re-check inventory & helper status rapidly after answering a prompt instead of waiting 1.0s.
            self.key_sent_at[attachment.surface.upper()] = time.time()
            now_mono = time.monotonic()
            self.fast_list_deadlines = [now_mono + 0.08, now_mono + 0.25]
            self.list_at = min(self.list_at, now_mono + 0.08)
            self.summaries_checked_at = -math.inf
            self.statuses_checked_at = -math.inf
        if attachment.paused:
            attachment.resume(time.monotonic())
            attachment.forced = True
            if boost:
                self.boost(attachment)
            attachment.poll_at = 0.0
        elif boost:
            self.boost(attachment)
        else:
            attachment.poll_at = 0.0
        return reply

    def boost(self, attachment):
        """Asks for the screen at once, once, and then often for a while, on this attachment only."""
        now = time.monotonic()
        boosted = now < attachment.boost_until
        for other in self.attached.values():
            if other is not attachment:
                other.boost_until = 0.0
        attachment.boost_until = max(attachment.boost_until, now + self.timing["boost_for"])
        if not boosted:
            attachment.poll_at = 0.0

    def input(self, command):
        attachment = self.attachment(command)
        text = command.get("text")
        if not isinstance(text, str) or not text:
            raise Failure("invalid", "text must be a non-empty string")
        params = {"surface_id": attachment.surface, "client_id": attachment.participant, "text": text}
        if command.get("paste") is True:
            return self.send(attachment, "mobile.terminal.paste", dict(params, submit_key="none"), fence=True, boost=True)
        return self.send(attachment, "mobile.terminal.input", params, fence=True, boost=True)

    def key(self, command):
        attachment = self.attachment(command)
        name = command.get("key")
        if not isinstance(name, str):
            raise Failure("invalid", "Unknown key")
        if name in TYPED_KEYS:
            params = {"surface_id": attachment.surface, "client_id": attachment.participant, "text": TYPED_KEYS[name]}
            return self.send(attachment, "mobile.terminal.input", params, fence=True, boost=True)
        pressed = cmux_key(name)
        if pressed is None:
            raise Failure("invalid", "Unknown key")
        return self.send(attachment, "surface.send_key", {"surface_id": attachment.surface, "key": pressed}, fence=True, boost=True)

    def scroll(self, command):
        attachment = self.attachment(command)
        lines, column, row = (command.get(key) for key in ("lines", "column", "row"))
        if type(lines) is not int or lines == 0 or any(type(cell) is not int or cell < 0 for cell in (column, row)):
            raise Failure("invalid", "lines must be a whole number other than 0, at a cell of the pane")
        # Positive is toward older.
        lines = max(-SCROLL_LIMIT, min(SCROLL_LIMIT, lines))
        params = {"surface_id": attachment.surface, "delta_lines": lines, "col": column, "row": row}
        check = None if isinstance(self.cmux, CmuxNext) else (lambda: self.require_mouse(attachment.surface))
        return self.send(
            attachment, "mobile.terminal.scroll", params, check,
            fence=True, boost=True)

    def click(self, command):
        attachment = self.attachment(command)
        column, row = command.get("column"), command.get("row")
        if any(type(cell) is not int or cell < 0 for cell in (column, row)):
            raise Failure("invalid", "column and row must be a cell of the pane, counted from 0")
        params = {"surface_id": attachment.surface, "col": column, "row": row}
        check = None if isinstance(self.cmux, CmuxNext) else (lambda: self.require_mouse(attachment.surface, False))
        return self.send(
            attachment, "mobile.terminal.mouse", params, check,
            fence=True)

    def require_mouse(self, surface, alternate_only=True):
        """Asks the pane as it is now: the app's last screen may be older than the program's modes."""
        grid = self.inquire("mobile.terminal.replay", replay_of(surface, max_scrollback_rows=0)).get("render_grid") or {}
        if (alternate_only and grid.get("active_screen") != "alternate") or not any(
                mode.get("code") in MOUSE_MODES and mode.get("on") and not mode.get("ansi")
                for mode in grid.get("modes") or []):
            raise Failure("no_mouse", "No program is reading the mouse")

    def wheel(self, command):
        """One SGR wheel event at one cell. The pane is asked in this command's own turn, after the
        viewer is checked, and the event goes only to a program that reads the mouse in SGR."""
        attachment = self.attachment(command)
        direction, column, row = (command.get(key) for key in ("direction", "column", "row"))
        if direction not in ("up", "down") or any(type(cell) is not int or cell < 0 for cell in (column, row)):
            raise Failure("invalid", "direction is up or down, and column and row are a cell of the pane")
        if not self.timing["raw_wheel"]:
            raise Failure("unavailable", "Wheel events are not enabled on this Mac")
        surface = attachment.surface
        text = "\x1b[<%d;%d;%dM" % (64 if direction == "up" else 65, column + 1, row + 1)
        params = {"surface_id": surface, "client_id": attachment.participant, "text": text}
        return self.send(
            attachment, "mobile.terminal.input", params, lambda: self.require_sgr_mouse(surface, column, row),
            lambda: self.state.reserve_wheel(surface, self.timing["wheel_gap"]), fence=True, boost=True)

    def require_sgr_mouse(self, surface, column, row):
        """What the pane is now: an alternate screen, named by the anchor cmux echoed, whose program
        reads the mouse and in SGR, with the cell inside it. `no_sgr` is the refusal a legacy scroll
        may stand in for; anything else the gesture stops on."""
        grid = self.inquire("mobile.terminal.replay", replay_of(surface, max_scrollback_rows=0)).get("render_grid") or {}
        modes = {
            mode.get("code") for mode in grid.get("modes") or [] if mode.get("on") and not mode.get("ansi")}
        if grid.get("anchor") != "screen" or grid.get("active_screen") != "alternate" or not (
                modes & set(MOUSE_MODES)):
            raise Failure("no_mouse", "No program is reading the mouse")
        columns, rows = grid.get("columns"), grid.get("rows")
        if type(columns) is not int or type(rows) is not int or not (0 <= column < columns and 0 <= row < rows):
            raise Failure("invalid", "The cell is outside the pane as it is now")
        if 1006 not in modes:
            raise Failure("no_sgr", "The program does not read the mouse in SGR")

    def settle(self, command):
        """A receipt: every command before it has been answered, and the attachment stands.
        The screen follows, changed or not, and the reply names its number."""
        attachment = self.attachment(command)
        self.authorize(attachment)
        self.still_wanted()
        attachment.painted = None
        attachment.wire_theme = None
        attachment.wire_modes = None
        attachment.wire_scrollback = None
        attachment.wire_meta = None
        attachment.wire_rows = None
        attachment.resume(time.monotonic())
        attachment.forced = True
        attachment.poll_at = 0.0
        return {"surface_id": attachment.surface, "seq": attachment.screens + 1}

    def require_owner(self, attachment):
        self.yield_if_claimed(attachment)
        if not attachment.asserting:
            raise Failure("not_owner", "This viewer does not hold the terminal's size")

    def viewport_dimensions(self, command):
        columns, rows = command.get("columns"), command.get("rows")
        if type(columns) is not int or type(rows) is not int or columns <= 0 or rows <= 0:
            raise Failure("invalid", "columns and rows must be positive integers")
        return (min(max(columns, 20), 300), min(max(rows, 5), 120))

    def reapply_mobile_size_policy(self, attachment, propagate_disconnect=False):
        """Re-applies size_counts and priority policy under policy_lock without clearing
        the viewport or resetting to `smallest`."""
        surface = attachment.surface
        target_id = "mobile:" + attachment.participant
        priority_key = attachment.priority_key or target_id

        def is_disconnect(error):
            return (
                self.cmux is None
                or self.attached.get(surface) is not attachment
                or error.code == "unknown_delivery"
            )

        if propagate_disconnect:
            # Flush liveness after authorize() before starting counts/policy RPCs.
            self.emit("alive", now=host_now())
            self.still_wanted()
        try:
            self.call("terminal.size_counts.set", {
                "surface_id": surface,
                "participant_id": target_id,
                "counts": True,
            })
        except Failure as error:
            if propagate_disconnect and is_disconnect(error):
                attachment.policy_set = False
                raise
        # Emit liveness between the two potentially slow RPCs so outbound liveness does
        # not expire across back-to-back calls, and abort if the deadline already passed.
        self.emit("alive", now=host_now())
        if propagate_disconnect:
            self.still_wanted()
        try:
            self.hold(attachment)
        except Failure:
            attachment.policy_set = False
            if propagate_disconnect:
                raise
            return False
        try:
            with self.state.policy_lock(surface):
                if propagate_disconnect:
                    self.still_wanted()
                if self.state.read("claim-" + surface) != attachment.participant:
                    attachment.policy_set = False
                    return False
                self.call("terminal.size_policy.set", {
                    "surface_id": surface,
                    "policy": {"mode": "priority", "priority": [priority_key]},
                })
        except Failure as error:
            attachment.policy_set = False
            if propagate_disconnect and (
                is_disconnect(error)
                or error.code in ("expired", "superseded", "disconnected", "host_state")
            ):
                raise
            return False
        key = (surface, attachment.participant)
        attachment.policy_set = True
        if key not in self.policy_held:
            self.policy_held.add(key)
            self.tell_guard({"hold_policy": list(key)})
        return True

    def viewport_diagnostics(self, attachment):
        nudges_exhausted = (
            attachment.mismatch_nudges >= self.max_mismatch_nudges(attachment.surface)
            or attachment.recoveries >= RECOVERY_BUDGET
        )
        clamped = (
            attachment.size is not None
            and attachment.last_grid_size is not None
            and attachment.last_grid_size != attachment.size
            and attachment.policy_set
            and nudges_exhausted
        )
        info = {
            "policy_set": attachment.policy_set,
            "clamped": clamped,
            "nudges_exhausted": nudges_exhausted,
        }
        if attachment.last_grid_size is not None:
            info["server_size"] = list(attachment.last_grid_size)
        return info

    def viewport(self, command):
        attachment = self.attachment(command)
        target = self.viewport_dimensions(command)
        take = command.get("take") is True
        if not take:
            self.require_owner(attachment)
        self.authorize(attachment)
        self.still_wanted()
        was_asserting = attachment.asserting
        if take:
            # The viewer who took last holds the pane's size, on this loop and every other.
            self.state.write("claim-" + attachment.surface, attachment.participant)
            attachment.asserting = True
        else:
            # Another may have taken it while cmux answered.
            self.require_owner(attachment)
        now = time.monotonic()
        attachment.resume(now)
        if attachment.nudge_target == target and now < attachment.nudge_deadline:
            attachment.forced = True
            attachment.poll_at = 0.0
            if take:
                attachment.boost_until = max(attachment.boost_until, now + max(self.timing["boost_for"], 1.2))
            return {"surface_id": attachment.surface, **self.viewport_diagnostics(attachment)}
        if was_asserting and attachment.size == target:
            # No retry for the same target may reset size_changed_at, and only a take may reset
            # mismatch_nudges: otherwise the stall nudge starves while cmux settles.
            diag = self.viewport_diagnostics(attachment)
            if take:
                # cmux may have dropped or overridden the priority policy; re-apply
                # counts/priority non-destructively so the holder keeps the pane.
                attachment.forced = True
                attachment.poll_at = 0.0
                attachment.refill_recoveries()
                attachment.renew_at = 0.0
                self.reapply_mobile_size_policy(attachment, propagate_disconnect=True)
                attachment.boost_until = max(attachment.boost_until, now + max(self.timing["boost_for"], 1.2))
                diag = self.viewport_diagnostics(attachment)
            else:
                # Only force a full-grid replay when the server hasn't already converged
                # or exhausted clamping; otherwise keep wire deltas active so retries
                # don't flood the link with full 240-row JSON frames.
                if not diag["clamped"] and attachment.last_grid_size != target:
                    attachment.forced = True
                    attachment.poll_at = 0.0
                if now - attachment.size_changed_at >= 0.5:
                    attachment.renew_at = min(attachment.renew_at, now)
            return {"surface_id": attachment.surface, **diag}
        attachment.nudge_target = None
        attachment.nudge_restore_at = None
        attachment.nudge_deadline = 0.0
        attachment.refill_recoveries()
        attachment.alt_borrow_until = 0.0
        # Apply the exact target size directly instead of eagerly nudging columns by -1.
        # Differential alternate-screen TUIs (such as agy) wrap and leave stale status
        # lines/blank gaps across a (cols - 1, rows) -> (cols, rows) double resize; if
        # cmux stalls on the old row count, promote_mobile_size_policy's 1.2 s recovery
        # nudge handles it without corrupting normal keyboard dismissals.
        attachment.size = target
        attachment.size_changed_at = now
        attachment.renew_at = attachment.poll_at = 0.0
        attachment.forced = True
        attachment.boost_until = max(attachment.boost_until, now + max(self.timing["boost_for"], 1.2))
        return {"surface_id": attachment.surface, **self.viewport_diagnostics(attachment)}

    def clear_viewport(self, command):
        """Releases one attachment's size, which may be one an earlier exec made."""
        surface = uuid_of(command, "surface_id")
        identifier = identifier_of(command)
        attachment = self.attached.get(surface)
        if attachment and attachment.identifier == identifier:
            attachment.size = None
            attachment.asserting = False
            attachment.policy_set = False
            attachment.priority_key = None
            attachment.last_grid_size = None
            attachment.last_alt_size = None
            attachment.seen_primary = False
            attachment.alt_since = 0.0
            attachment.alt_borrow_until = 0.0
            attachment.nudge_target = None
            attachment.nudge_restore_at = None
            attachment.nudge_deadline = 0.0
            attachment.refill_recoveries()
            if command.get("pause", True) is not False:
                attachment.paused = True
                attachment.boost_until = 0.0
                attachment.poll_at = math.inf
        key = (surface, participant_of(self.client, identifier))
        if key not in self.held and key not in self.policy_held and self.state.read(size_record(*key)) is None:
            return {"surface_id": surface}  # Known to be gone, and naming it would size it anew.
        try:
            restore(
                self.call, self.state, *key,
                fresh=self.fresh(key),
                policy_held=(key in self.policy_held),
                heartbeat=lambda: self.emit("alive", now=host_now()),
            )
        except Failure as error:
            if error.code == "detached":
                # The disconnect dropped the size, so it is as clear as was asked.
                self.disconnected_size(*key)
                return {"surface_id": surface}
            if error.code == "not_found":
                self.unhold(key)
            raise
        self.unhold(key)
        return {"surface_id": surface}

    def set_paused(self, command):
        """Pauses or resumes grid polling on a retained attachment without detaching."""
        attachment = self.attachment(command)
        paused = command.get("paused")
        if type(paused) is not bool:
            raise Failure("invalid", "paused must be a boolean")
        if paused:
            attachment.paused = True
            attachment.boost_until = 0.0
            attachment.poll_at = math.inf
        else:
            attachment.resume(time.monotonic())
            attachment.forced = True
            attachment.poll_at = 0.0
        return {"surface_id": attachment.surface, "paused": paused}

    def create_terminal(self, command):
        workspace = None if command.get("workspace_id") is None else uuid_of(command, "workspace_id")
        params, launch = launch_of(command, self.state)
        if workspace:
            params["workspace_id"] = workspace
        if launch:
            self.tell_guard({"launch": launch})
        try:
            result = self.call("surface.create", params)
        except Failure as error:
            if launch and error.code != "unknown_delivery":
                self.state.remove(launch)
            raise
        surface, workspace = result.get("surface_id"), result.get("workspace_id")
        if not surface or not workspace:
            if launch:
                self.state.remove(launch)
            raise Failure("error", "cmux did not name the terminal it created")
        # Attachable before the next list; also reset process/tree timers so
        # the new surface's foreground agent is discovered on the next tick.
        self.listed[surface] = workspace
        self.list_at = 0.0
        self.tree_at = 0.0
        self.environments_at = 0.0
        self.processes_at = 0.0
        if launch:
            try:
                # Reading a terminal starts one the Mac has not shown, while its launch file waits.
                self.call("mobile.terminal.replay", replay_of(surface))
            except Failure:
                pass
        return {"surface_id": surface, "workspace_id": workspace}

    def create_workspace(self, command):
        title = command.get("title")
        if title is not None and not (text_of(title) and title):
            raise Failure("invalid", "title must be a non-empty string")
        params, launch = launch_of(command, self.state, for_workspace=True)
        if title is not None:
            params["title"] = title
        if launch:
            self.tell_guard({"launch": launch})
        try:
            result = self.call("workspace.create", params)
        except Failure as error:
            if launch and error.code != "unknown_delivery":
                self.state.remove(launch)
            raise
        workspace, surface = result.get("workspace_id"), result.get("surface_id")
        if not workspace or not surface:
            if launch:
                self.state.remove(launch)
            raise Failure("error", "cmux did not name the workspace and terminal it created")
        self.listed[surface] = workspace
        self.list_at = 0.0
        self.tree_at = 0.0
        self.environments_at = 0.0
        self.processes_at = 0.0
        if launch:
            try:
                self.call("mobile.terminal.replay", replay_of(surface))
            except Failure:
                pass
        return {"surface_id": surface, "workspace_id": workspace}

    def close_target(self, command):
        force = command.get("force") is True
        if command.get("surface_id") is None:
            workspace = uuid_of(command, "workspace_id")
            self.call("workspace.close", {"workspace_id": workspace, "force": force})
            self.list_at = 0.0
            return {"workspace_id": workspace}
        attachment = self.attachment(command)
        surface = attachment.surface
        self.authorize(attachment)
        self.still_wanted()
        workspace = self.listed.get(surface)
        if workspace is None:
            raise Failure("not_found", "Terminal surface not found")
        try:
            self.call("surface.close", {"surface_id": surface, "workspace_id": workspace, "force": force})
        except Failure as error:
            # cmux 0.65.2 keeps a workspace's last surface, so closing that one means closing the workspace.
            if (error.code, error.message) != ("invalid_state", "Cannot close the last surface"):
                raise
            # Its count leaves out the Docks, whose surfaces would end too.
            if lost_with(self.inquire("system.tree", {"all_windows": True}), workspace) != {surface}:
                raise
            self.still_wanted()
            self.call("workspace.close", {"workspace_id": workspace, "force": force})
        self.drop(surface, "closed")
        self.list_at = 0.0
        return {"surface_id": surface}

    def acpmux_read(self, command):
        if not isinstance(self.cmux, CmuxNext):
            raise Failure("unavailable", "acpmux is only available on cmux-next")
        session_id = command.get("session_id")
        if not isinstance(session_id, str) or not session_id:
            raise Failure("invalid", "session_id must be a non-empty string")
        after_seq = command.get("after_seq")
        if after_seq is not None and type(after_seq) is not int:
            raise Failure("invalid", "after_seq must be an integer")
        data = self.cmux.acpmux_read(session_id, after_seq=after_seq)
        return {"session_id": session_id, "acpmux_data": data}

    def acpmux_prompt(self, command):
        if not isinstance(self.cmux, CmuxNext):
            raise Failure("unavailable", "acpmux is only available on cmux-next")
        session_id = command.get("session_id")
        text = command.get("text")
        if not isinstance(session_id, str) or not session_id:
            raise Failure("invalid", "session_id must be a non-empty string")
        if not isinstance(text, str) or not text:
            raise Failure("invalid", "text must be a non-empty string")
        steer = command.get("steer") is True
        data = self.cmux.acpmux_prompt(session_id, text, steer=steer)
        self.list_at = min(self.list_at, time.monotonic() + 0.08)
        return {"session_id": session_id, "acpmux_data": data}

    def acpmux_cancel(self, command):
        if not isinstance(self.cmux, CmuxNext):
            raise Failure("unavailable", "acpmux is only available on cmux-next")
        session_id = command.get("session_id")
        if not isinstance(session_id, str) or not session_id:
            raise Failure("invalid", "session_id must be a non-empty string")
        data = self.cmux.acpmux_cancel(session_id)
        self.list_at = min(self.list_at, time.monotonic() + 0.08)
        return {"session_id": session_id, "acpmux_data": data}

    def feed_list(self, command):
        if not isinstance(self.cmux, CmuxNext):
            return {"feed_items": []}
        data = self.cmux.feed_list()
        return {"feed_items": data.get("items") or []}

    def feed_reply(self, command):
        if not isinstance(self.cmux, CmuxNext):
            raise Failure("unavailable", "feed_reply is only available on cmux-next")
        request_id = command.get("request_id")
        kind = command.get("kind")
        if not isinstance(request_id, str) or not request_id:
            raise Failure("invalid", "request_id must be a non-empty string")
        if kind not in ("question", "permission"):
            raise Failure("invalid", "kind must be question or permission")
        result = self.cmux.feed_reply(
            request_id,
            kind,
            selections=command.get("selections"),
            mode=command.get("mode"),
        )
        self.list_at = min(self.list_at, time.monotonic() + 0.08)
        return {"request_id": request_id, "feed_result": result}

    def admit(self, command):
        self.require_cmux()
        if command.get("gen") != self.generation:
            raise Failure("stale", "The command was for an earlier cmux connection")
        self.require_current()
        deadline = command.get("deadline")
        if type(deadline) not in (int, float):
            raise Failure("invalid", "deadline must be a time on the Host's clock")
        self.deadline = deadline
        if command.get("cmd") not in RELEASES:
            self.still_wanted()

    def require_current(self):
        if self.superseded():
            self.stopping = True
            raise Failure("superseded", "A newer connection replaced this one")

    def leaving(self):
        """Whether this loop is on its way out: told to stop, or with nobody left to answer."""
        return self.stopping or self.output.broken

    def still_wanted(self):
        """Asked before anything is done, and again after any wait. A newer loop may have started,
        this one may be leaving, and past the deadline the app may have told the user it failed."""
        self.require_current()
        if self.state.read("exec-" + self.client) != self.execution:
            # A marker that cannot be read is no leave to act.
            raise Failure("host_state", "Could not tell whether a newer connection replaced this one")
        if self.leaving():
            raise Failure("disconnected", "This connection is closing")
        if host_now() > self.deadline:
            raise Failure("expired", "The command came too late and was not carried out")

    def handle(self, line):
        try:
            command = json.loads(line)
            name = command.get("cmd")
            identifier = command.get("id")
        except (ValueError, AttributeError):
            return
        if identifier is None:
            if name == "ping":
                self.alive_at = time.monotonic() + self.timing["heartbeat"]
                self.emit("alive", now=host_now())
            return
        try:
            self.admit(command)
            run = self.commands.get(name) if isinstance(name, str) else None
            if run is None:
                raise Failure("invalid", "Unknown command")
            reply = run(command)
        except Failure as error:
            failure = {"code": error.code, "message": error.message}
            self.emit("result", id=identifier, ok=False, now=host_now(), error=failure)
        else:
            self.emit("result", id=identifier, ok=True, now=host_now(), **reply)
            # Immediately paint the first grid on attach in the same write burst
            # instead of waiting for a full select() flush + next work() turn.
            if name == "attach" and not self.backlogged():
                surface = reply.get("surface_id")
                item = self.attached.get(surface) if surface else None
                if item is not None and item.screens == 0 and (not item.paused or item.forced):
                    self.poll(surface)

    def take_input(self, descriptor):
        """Reads what has arrived meanwhile, if anything, without waiting: a command that came in
        during another's call is served before the next poll."""
        if self.backlogged() or b"\n" in self.pending:
            return
        try:
            readable, _, _ = select.select([descriptor], [], [], 0)
        except (OSError, ValueError):
            return
        if readable:
            self.read(descriptor, again=False)

    def read(self, descriptor, again=True):
        try:
            data = os.read(descriptor, 65536)
        except BlockingIOError:
            return
        except OSError:
            data = b""
        if not data:
            self.stopping = True
            return
        self.heard_at = time.monotonic()
        self.pending += data
        self.dispatch()
        if b"\n" not in self.pending and len(self.pending) > COMMAND_LIMIT:
            self.stopping = True
        if again:
            self.take_input(descriptor)

    def backlogged(self):
        return len(self.output.buffer) >= OUTPUT_LIMIT

    def dispatch(self):
        """Up to a few commands, in the order they came, so that polls get their turn."""
        for _ in range(DISPATCH_TURN):
            if b"\n" not in self.pending or self.leaving() or self.backlogged():
                return
            line, self.pending = self.pending.split(b"\n", 1)
            self.handle(line)

    def work(self):
        """Does what is due and returns when the next thing is."""
        if time.monotonic() >= self.marker_at:
            self.marker_at = time.monotonic() + self.timing["renew"]
            if self.superseded():
                self.stopping = True
                return None
        if time.monotonic() >= self.sweep_at:
            self.sweep_at = time.monotonic() + self.timing["sweep"]
            self.state.sweep(self.timing["launch"])
        if self.cmux is None and time.monotonic() >= self.retry_at:
            self.connect()
        if self.output.buffer:
            if time.monotonic() >= self.alive_at:
                self.alive_at = time.monotonic() + self.timing["heartbeat"]
                self.emit("alive", now=host_now())
            return None
        now = time.monotonic()
        first_paint = [
            item for item in self.attached.values()
            if (not item.paused or item.forced) and item.screens == 0 and now >= item.poll_at]
        if first_paint:
            self.poll(min(first_paint, key=lambda item: item.poll_at).surface)
        else:
            if self.cmux is not None and now >= self.list_at:
                self.refresh()
            # One poll a turn, the most overdue first: what was said to this loop waits for no more
            # than one.
            now = time.monotonic()
            overdue = [
                item for item in self.attached.values()
                if (not item.paused or item.forced) and now >= item.poll_at]
            if overdue:
                self.poll(min(overdue, key=lambda item: item.poll_at).surface)
        if time.monotonic() >= self.alive_at:
            # Whatever else was written: screens carry no time, and the app times commands by ours.
            self.alive_at = time.monotonic() + self.timing["heartbeat"]
            self.emit("alive", now=host_now())
        due = [self.alive_at]
        due.append(self.retry_at if self.cmux is None else self.list_at)
        due.extend(
            attachment.poll_at for attachment in self.attached.values()
            if not attachment.paused or attachment.forced)
        return min(due)

    def run(self, descriptor):
        os.set_blocking(descriptor, False)
        try:
            while not self.stopping and not self.output.broken:
                due = self.work()
                self.dispatch()
                self.take_input(descriptor)
                now = time.monotonic()
                if now >= self.heard_at + self.timing["silence"]:
                    return
                wait = 1.0 if due is None else min(max(due - now, 0.0), 1.0)
                wait = min(wait, max(self.heard_at + self.timing["silence"] - now, 0.0))
                writers = [self.output.descriptor] if self.output.buffer else []
                # With replies unread, or commands still waiting, nothing more is taken in.
                waiting = b"\n" in self.pending
                if waiting and not self.backlogged():
                    wait = 0.0
                readers = [] if waiting or self.backlogged() else [descriptor]
                if self.event_sock is not None and not self.backlogged():
                    readers.append(self.event_sock)
                next_sock = self.cmux.connection if isinstance(self.cmux, CmuxNext) and not self.backlogged() else None
                if next_sock is not None:
                    readers.append(next_sock)
                readable, writable, _ = select.select(readers, writers, [], wait)
                if writable:
                    held_back = self.backlogged()
                    if self.output.flush() and held_back:
                        # Nothing is read meanwhile, so output being taken is the sign of life.
                        self.heard_at = time.monotonic()
                if next_sock is not None and next_sock in readable and not self.stopping:
                    try:
                        self.cmux.drain_events(wait=0.0)
                    except Lost:
                        self.disconnect()
                    else:
                        if self.cmux.event_dirty:
                            self.cmux.event_dirty = False
                            self.list_at = min(self.list_at, time.monotonic() + 0.02)
                            self.summaries_checked_at = -math.inf
                            self.statuses_checked_at = -math.inf
                        for suuid in list(self.cmux.render_dirty_surfaces):
                            self.cmux.render_dirty_surfaces.discard(suuid)
                            att = self.attached.get(suuid)
                            if att is not None and not att.paused:
                                att.poll_at = 0.0
                        for suuid in list(self.cmux.detached_surfaces):
                            self.cmux.detached_surfaces.discard(suuid)
                            if suuid in self.attached:
                                self.drop(suuid, "closed")
                if self.event_sock is not None and self.event_sock in readable and not self.stopping:
                    self.read_events()
                if descriptor in readable and not self.stopping:
                    self.read(descriptor)
        finally:
            self.leave()
            self.close_link()
            self.output.drain(EXIT_FLUSH_SECONDS)


def probe(loop):
    loop.connect()
    loop.close_link()
    loop.output.drain(EXIT_FLUSH_SECONDS)


def main(
        argv, connect=None, timing=None, processes=None, environments=None, state_dir=None, first_generation=None,
        helper_dir=None, event_connect=None):
    mode, client = argv[0], argv[1]
    if not NAME.match(client):
        return 2
    output = Output(sys.stdout.fileno())
    resolved_event_connect = event_connect if event_connect is not None else (
        connect_socket if connect is None and mode != "probe" else None)
    loop = Loop(
        connect or connect_socket, processes, environments or list_environments, client,
        dict(TIMING, **(timing or {})), output, State(state_dir or os.path.expanduser(DEFAULT_STATE)),
        first_generation, helper_dir or helper_directory(os.environ, sys.platform),
        event_connect=resolved_event_connect)
    if mode == "probe":
        probe(loop)
        return 0
    try:
        loop.claim_execution()
    except (OSError, Failure) as error:
        loop.emit("unavailable", reason="socket_error", detail="Host state: %s" % error)
        output.drain(EXIT_FLUSH_SECONDS)
        return 0

    def stop(number, frame):
        loop.stopping = True

    for number in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        signal.signal(number, stop)
    loop.run(sys.stdin.fileno())
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
"""#
}
