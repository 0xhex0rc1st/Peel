#!/usr/bin/python3 -I
"""peel-ctl: controlled changes to Tor's bridge and exit-country settings.

Runs as root, called through sudo by the GNOME panel button. It accepts only
whitelisted names (bridge ids, two-letter country codes), never free-form
bridge lines or config text, and it validates every change with
`tor --verify-config` before applying it (and rolls back if Tor rejects it).

  init                  write default config + state (used at install time)
  set-bridge <id>       direct | snowflake | snowflake-amp
  set-exit <cc|auto>    exit country (two letters) or auto (global)
  new-route             ask Tor for new circuits (NEWNYM)
  refresh-exits         count live exit relays per country (needs Tor running)
  set-mode <tor|direct> start (default) or stop Tor. The choice lives in /run, so
                        every reboot goes back to Tor on.
"""
import fcntl
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import time

CONF_DIR = "/etc/tor/torrc.d"
BRIDGE_CONF = CONF_DIR + "/10-bridge.conf"
EXIT_CONF = CONF_DIR + "/20-exit.conf"
SHARE = "/usr/local/share/peel"
PT_CONFIG = SHARE + "/pt_config.json"
AMP_FILE = SHARE + "/snowflake-amp.txt"
COUNTRIES_FILE = SHARE + "/exit-countries.txt"
STATE_FILE = "/var/lib/peel/state.json"
LYREBIRD = "/usr/bin/lyrebird"   # Debian package "lyrebird" from the Tor Project apt repository
CTL_SOCKET = "/run/tor/peel-control.sock"
COOKIE = "/run/tor/control.authcookie"
LOCK_FILE = "/run/peel/ctl.lock"   # root-only directory (not the sticky /run/lock)
MODE_FILE = "/run/peel/mode"          # tmpfs: absent after boot = Tor routing ON

DEFAULT_BRIDGE = "snowflake-amp"
BRIDGE_ORDER = ["direct", "snowflake", "snowflake-amp"]
BRIDGE_LABELS = {
    "direct": "Direct (no bridge)",
    "snowflake": "Snowflake",
    "snowflake-amp": "Snowflake (AMP cache)",
}
ALLOWED_TRANSPORTS = ("snowflake",)
EXIT_CACHE_MAX_AGE = 3600


class Fail(Exception):
    pass


# ---------------------------------------------------------------- files
def atomic_write(path, text, mode=0o644):
    d = os.path.dirname(path)
    os.makedirs(d, mode=0o755, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=d, prefix=".tmp-")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def read_text(path):
    try:
        with open(path, encoding="utf-8") as f:
            return f.read()
    except FileNotFoundError:
        return None


def load_countries():
    names = {}
    for line in (read_text(COUNTRIES_FILE) or "").splitlines():
        if "|" in line:
            cc, name = line.split("|", 1)
            if re.fullmatch(r"[a-z]{2}", cc):
                names[cc] = name
    return names


# -------------------------------------------------------------- bridges
def valid_bridge_line(line):
    return (
        isinstance(line, str)
        and 0 < len(line) < 2000
        and "\n" not in line
        and "\r" not in line
        and line.split(" ", 1)[0] in ALLOWED_TRANSPORTS
    )


def bridge_lines(bid):
    lines = []
    if bid == "snowflake-amp":
        lines = [l.strip() for l in (read_text(AMP_FILE) or "").splitlines()
                 if l.strip() and not l.lstrip().startswith("#")]
    elif bid == "snowflake":
        try:
            cfg = json.loads(read_text(PT_CONFIG) or "{}")
            lines = [str(l).strip() for l in cfg.get("bridges", {}).get(bid, [])]
        except (ValueError, AttributeError):
            lines = []
    return [l for l in lines if valid_bridge_line(l)]


def have_lyrebird():
    return os.path.isfile(LYREBIRD) and os.access(LYREBIRD, os.X_OK)


def available_bridges():
    # Every bridge except "direct" needs the lyrebird program. Without it Tor would be started
    # with a transport it cannot launch, never connect, and the firewall would leave the machine
    # with no network at all. So without lyrebird only "direct" is offered.
    return [b for b in BRIDGE_ORDER
            if b == "direct" or (have_lyrebird() and bridge_lines(b))]


def render_bridge_conf(bid):
    head = "# Managed by peel-ctl (GNOME panel button). Do not edit.\n"
    if bid == "direct":
        return head + "UseBridges 0\n"
    lines = bridge_lines(bid)
    if not have_lyrebird():
        raise Fail("lyrebird is not installed (%s): only Direct is possible" % LYREBIRD)
    if not lines:
        raise Fail("no bridge lines available for '%s'" % bid)
    return (
        head
        + "UseBridges 1\n"
        + "ClientTransportPlugin snowflake exec %s\n" % LYREBIRD
        + "".join("Bridge %s\n" % l for l in lines)
    )


def render_exit_conf(cc):
    head = "# Managed by peel-ctl (GNOME panel button). Do not edit.\n"
    if cc == "auto":
        return head + "# Exit country: automatic (global). No ExitNodes restriction.\n"
    return head + "ExitNodes {%s}\nStrictNodes 1\n" % cc


# ---------------------------------------------------------------- state
def load_state():
    try:
        s = json.loads(read_text(STATE_FILE) or "{}")
        return s if isinstance(s, dict) else {}
    except ValueError:
        return {}


def save_state(state):
    names = load_countries()
    counts = state.get("counts") or {}
    public = {
        "bridge": state.get("bridge", DEFAULT_BRIDGE),
        "exit": state.get("exit", "auto"),
        "bridges": [{"id": b, "label": BRIDGE_LABELS[b]} for b in available_bridges()],
        "countries": [
            {"cc": cc, "name": names[cc], "exits": counts.get(cc) if counts else None}
            for cc in sorted(names, key=lambda c: names[c].lower())
        ],
        "exits_updated": state.get("exits_updated"),
        "counts": counts,
    }
    atomic_write(STATE_FILE, json.dumps(public, ensure_ascii=False, indent=1) + "\n", 0o644)


# ------------------------------------------------------ tor interaction
def verify_config():
    cmd = ["runuser", "-u", "debian-tor", "--", "tor", "--verify-config", "-f", "/etc/tor/torrc"]
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired) as e:
        return False, str(e)
    return r.returncode == 0, (r.stdout + r.stderr).strip()[-400:]


def restore_file(path, old):
    if old is None:
        try:
            os.unlink(path)
        except FileNotFoundError:
            pass
    else:
        atomic_write(path, old)


def apply_setting(path, content, key, value, confirm_name, confirm_expect):
    old_conf, old_state = read_text(path), read_text(STATE_FILE)
    was_active = tor_is_active()
    restart_attempted = False
    try:
        atomic_write(path, content)
        ok, msg = verify_config()
        if not ok:
            raise Fail("Tor rejected the configuration: " + msg)
        state = load_state()
        state[key] = value
        save_state(state)
        if not was_active:
            return "saved; it will apply when Tor starts"
        restart_attempted = True
        restart_tor()
    except (OSError, Fail) as e:
        try:
            restore_file(path, old_conf)
            restore_file(STATE_FILE, old_state)
            if restart_attempted:
                restart_tor()
        except (OSError, Fail) as rollback:
            raise Fail("Change failed (%s); rollback failed (%s)" % (e, rollback)) from rollback
        raise Fail("Change failed; previous settings restored: %s" % e) from e
    return confirm_tor_setting(confirm_name, confirm_expect)


class Control:
    FINAL = re.compile(r"^\d{3} ", re.M)

    def __init__(self):
        self.s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            self.s.settimeout(5)
            self.s.connect(CTL_SOCKET)
            self.s.settimeout(30)
            with open(COOKIE, "rb") as f:
                cookie = f.read(33)
            if len(cookie) != 32 or not self.cmd("AUTHENTICATE " + cookie.hex()).startswith("250 "):
                raise Fail("Tor control authentication failed")
        except BaseException:
            self.s.close()
            raise

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.s.close()

    def _read(self, n):
        buf = ""
        while len(self.FINAL.findall(buf)) < n or not buf.endswith("\r\n"):
            chunk = self.s.recv(65536)
            if not chunk:
                raise Fail("Tor control connection closed")
            buf += chunk.decode("utf-8", "replace")
        return buf

    def cmd(self, line):
        self.s.sendall((line + "\r\n").encode())
        return self._read(1)

    def batch(self, lines):
        self.s.sendall("".join(l + "\r\n" for l in lines).encode())
        return self._read(len(lines))


def live_exit_counts(ctl):
    r = ctl.cmd("GETINFO ns/all")
    if not r.startswith("250+"):
        return None
    ips, cur = set(), None
    for line in r.split("\r\n"):
        if line.startswith("r "):
            cur = next((t for t in line.split()[1:]
                        if re.fullmatch(r"\d{1,3}(\.\d{1,3}){3}", t)), None)
        elif line.startswith("s ") and cur:
            flags = line[2:].split()
            if "Exit" in flags and "BadExit" not in flags:
                ips.add(cur)
            cur = None
    if not ips:
        return None
    ips = sorted(ips)
    counts = {}
    for i in range(0, len(ips), 200):
        part = ips[i:i + 200]
        text = ctl.batch(["GETINFO ip-to-country/" + ip for ip in part])
        for _ip, cc in re.findall(r"ip-to-country/([0-9.]+)=([a-z?]{2})", text):
            if cc != "??":
                counts[cc] = counts.get(cc, 0) + 1
    return counts or None


def refresh_exits():
    try:
        with Control() as ctl:
            counts = live_exit_counts(ctl)
    except (OSError, Fail) as e:
        raise Fail("Tor is not reachable on the control port (%s)" % e)
    if counts is None:
        raise Fail("exit list not available yet (Tor is still bootstrapping, or tor-geoipdb is missing)")
    state = load_state()
    state["counts"] = counts
    state["exits_updated"] = int(time.time())
    save_state(state)
    return counts


def fresh_counts():
    state = load_state()
    ts = state.get("exits_updated")
    if state.get("counts") and ts and time.time() - ts < EXIT_CACHE_MAX_AGE:
        return state["counts"]
    try:
        return refresh_exits()
    except Fail:
        return None



def tor_is_active():
    try:
        r = subprocess.run(["systemctl", "is-active", "--quiet", "tor@default.service"], timeout=15)
    except (OSError, subprocess.TimeoutExpired):
        return False
    return r.returncode == 0


def restart_tor():
    r = run_cmd(["systemctl", "restart", "tor@default.service"], timeout=90)
    if r.returncode != 0:
        raise Fail("Could not restart Tor: %s" % (r.stderr.strip()[-200:] or "systemctl failed"))


def wait_control(timeout=25):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        try:
            return Control()
        except (OSError, Fail):
            time.sleep(0.5)
    return None


def confirm_tor_setting(confirm_name, confirm_expect):
    """Check the running configuration without requiring circuit bootstrap."""
    ctl = wait_control()
    if ctl is None:
        return "Tor restarted and is still starting up"
    try:
        with ctl:
            got = ctl.cmd("GETCONF " + confirm_name)
    except (OSError, Fail):
        return "Tor restarted and is still starting up"
    values = [line[4:] for line in got.splitlines()
              if line.startswith(("250-", "250 ")) and
              line[4:].split("=", 1)[0] == confirm_name]
    if values != [confirm_expect]:
        return "saved, but Tor did not confirm it (see: journalctl -u tor@default)"
    return "applied (Tor restarted, new circuits)"


# ------------------------------------------------------------ routing mode
def current_mode():
    return "direct" if (read_text(MODE_FILE) or "").strip() == "direct" else "tor"


def require_tor_mode():
    if current_mode() == "direct":
        raise Fail("Tor routing is off. Turn it on first.")


def run_cmd(cmd, timeout=60):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired) as e:
        raise Fail("%s failed: %s" % (cmd[0], e))


def cmd_set_mode(mode):
    if mode not in ("tor", "direct"):
        raise Fail("unknown mode")
    if mode == current_mode() and tor_is_active() == (mode == "tor"):
        return "Tor is already %s." % ("on" if mode == "tor" else "off until reboot")

    if mode == "direct":
        r = run_cmd(["systemctl", "stop", "tor@default.service"], timeout=90)
        if r.returncode != 0:
            raise Fail("Could not turn off Tor: " + (r.stderr.strip()[-200:] or "Tor did not stop"))
        atomic_write(MODE_FILE, "direct\n")
        return "Tor is off until reboot or until you turn it back on."

    r = run_cmd(["systemctl", "start", "tor@default.service"], timeout=90)
    if r.returncode != 0:
        raise Fail("Could not start Tor: " + (r.stderr.strip()[-200:] or "systemctl failed"))
    try:
        os.unlink(MODE_FILE)
    except FileNotFoundError:
        pass
    return "Tor is on. Connecting..."


# ------------------------------------------------------------- commands
def cmd_new_route():
    try:
        with Control() as ctl:
            if "circuit-established=1" not in ctl.cmd("GETINFO status/circuit-established"):
                raise Fail("Tor has no circuit - check your internet connection")
            resp = ctl.cmd("SIGNAL NEWNYM")
    except OSError as e:
        raise Fail(str(e))
    if not resp.startswith("250"):
        raise Fail("signal failed: " + resp.strip())


def cmd_init():
    os.makedirs(CONF_DIR, mode=0o755, exist_ok=True)
    state = load_state()
    bridge = state.get("bridge", DEFAULT_BRIDGE)
    if bridge not in available_bridges():
        bridge = DEFAULT_BRIDGE if DEFAULT_BRIDGE in available_bridges() else "direct"
    cc = state.get("exit", "auto")
    if cc != "auto" and cc not in load_countries():
        cc = "auto"
    state["bridge"], state["exit"] = bridge, cc
    previous = [(path, read_text(path)) for path in (BRIDGE_CONF, EXIT_CONF, STATE_FILE)]
    try:
        atomic_write(BRIDGE_CONF, render_bridge_conf(bridge))
        atomic_write(EXIT_CONF, render_exit_conf(cc))
        ok, msg = verify_config()
        if not ok:
            raise Fail("Tor rejected the configuration: " + msg)
        save_state(state)
    except (OSError, Fail) as error:
        failures = []
        for path, old in previous:
            try:
                restore_file(path, old)
            except OSError as rollback:
                failures.append(str(rollback))
        if failures:
            raise Fail("Initialisation failed (%s); rollback incomplete: %s" %
                       (error, "; ".join(failures))) from error
        raise Fail("Initialisation failed; previous files restored: %s" % error) from error
    return "initialised: bridge=%s exit=%s" % (bridge, cc)


def cmd_set_bridge(bid):
    require_tor_mode()
    if bid not in BRIDGE_ORDER:
        raise Fail("unknown bridge type")
    if bid not in available_bridges():
        raise Fail("'%s' is not available on this system (no bridge lines, or lyrebird is missing)" % BRIDGE_LABELS[bid])
    note = apply_setting(BRIDGE_CONF, render_bridge_conf(bid), "bridge", bid,
                         "UseBridges", "UseBridges=0" if bid == "direct" else "UseBridges=1")
    return "%s: %s" % (BRIDGE_LABELS[bid], note)


def cmd_set_exit(cc):
    require_tor_mode()
    names = load_countries()
    if cc != "auto" and cc not in names:
        raise Fail("unknown country code")
    if cc != "auto":
        counts = fresh_counts()
        if counts is not None and counts.get(cc, 0) == 0:
            raise Fail("no exit relays in %s right now" % names[cc])
    note = apply_setting(EXIT_CONF, render_exit_conf(cc), "exit", cc,
                         "ExitNodes", "ExitNodes={%s}" % cc if cc != "auto" else "ExitNodes")
    label = "Auto (global)" if cc == "auto" else names[cc]
    return "Exit: %s: %s" % (label, note)


def main(argv):
    if os.geteuid() != 0:
        print("must run as root", file=sys.stderr)
        return 1
    cmd = argv[1] if len(argv) > 1 else ""
    nargs = len(argv) - 2
    # sudo runs this with umask 0077 (Defaults umask in the system sudo defaults, if set). Directories
    # and files made here must stay readable for the panel extension (a normal user): it reads
    # /run/peel/mode and /var/lib/peel/state.json, and tor reads /etc/tor/torrc.d.
    os.umask(0o022)
    try:
        # changes no files, so it does not wait for the lock
        if cmd == "new-route" and nargs == 0:
            cmd_new_route()
            return 0
        os.makedirs(os.path.dirname(LOCK_FILE), mode=0o755, exist_ok=True)
        os.chmod(os.path.dirname(LOCK_FILE), 0o755)
        with os.fdopen(os.open(LOCK_FILE, os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW, 0o600), "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            if cmd == "init" and nargs == 0:
                print(cmd_init())
            elif cmd == "set-bridge" and nargs == 1:
                print(cmd_set_bridge(argv[2]))
            elif cmd == "set-exit" and nargs == 1:
                print(cmd_set_exit(argv[2]))
            elif cmd == "set-mode" and nargs == 1:
                print(cmd_set_mode(argv[2]))
            elif cmd == "refresh-exits" and nargs == 0:
                print("%d countries have exit relays" % len(refresh_exits()))
            else:
                print(__doc__, file=sys.stderr)
                return 2
    except Fail as e:
        print(str(e), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
