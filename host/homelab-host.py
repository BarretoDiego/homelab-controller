#!/usr/bin/env python3
"""homelab-host: host side of the Home Lab app.

The Mac app pipes this file to `python3 - <command>` over SSH, with its parameters
prepended as HOMELAB_PARAMS, so nothing has to be installed. Installed from the
.deb it is also a small CLI:

  homelab-host setup     prepare this machine (GNOME Remote Desktop, virtual screen)
  homelab-host status    print what the app sees, as JSON

Every command prints one JSON object. Secrets arrive in HOMELAB_PARAMS or from a
prompt; they are never written to disk, argv or logs.
"""
import base64
import concurrent.futures
import glob
import json
import os
import re
import shutil
import subprocess
import sys
import time

VERSION = "1.4"
RDP_SCHEMA = "org.gnome.desktop.remote-desktop.rdp"
SECRETS = "org.freedesktop.secrets"
KEYRING_INTERNAL = "org.gnome.keyring.InternalUnsupportedGuiltRiddenInterface"

uid = os.getuid()
HOME = os.path.expanduser("~")
os.environ.setdefault("XDG_RUNTIME_DIR", "/run/user/%d" % uid)
os.environ.setdefault("DBUS_SESSION_BUS_ADDRESS", "unix:path=/run/user/%d/bus" % uid)
EXTRA_PATHS = [
    os.path.expanduser("~/.local/bin"),
    os.path.expanduser("~/.opencode/bin"),
    os.path.expanduser("~/.npm-global/bin"),
    os.path.expanduser("~/.local/share/npm-global/bin"),
    os.path.expanduser("~/.kimi-code/bin"),
    os.path.expanduser("~/.grok/bin"),
    os.path.expanduser("~/.local/share/mise/shims"),
    "/opt/homebrew/bin",
    "/usr/local/bin",
    "/usr/local/sbin",
    "/usr/bin",
    "/bin",
    "/usr/sbin",
    "/sbin",
]
os.environ["PATH"] = ":".join(
    dict.fromkeys(EXTRA_PATHS + os.environ.get("PATH", "").split(":"))
)


def sh(*cmd, timeout=6, stdin=None):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, input=stdin).stdout.strip()
    except Exception:
        return ""


# ------------------------------------------------------ live output streaming
# When the agent runs a command as a background job it sets HOMELAB_STREAM=1:
# every captured subprocess line is then also echoed to stderr as it arrives,
# so the job log shows progress live. On timeout the partial output is kept on
# the exception instead of being thrown away.
if os.environ.get("HOMELAB_STREAM") == "1":
    import threading as _threading

    _orig_run = subprocess.run

    def _streaming_run(*popenargs, input=None, capture_output=False, timeout=None, check=False, **kwargs):
        if not (capture_output or kwargs.get("stdout") == subprocess.PIPE):
            return _orig_run(*popenargs, input=input, capture_output=capture_output,
                             timeout=timeout, check=check, **kwargs)
        caller_stdin = kwargs.pop("stdin", None)
        kwargs.pop("stdout", None)
        kwargs.pop("stderr", None)
        text = bool(kwargs.pop("text", False) or kwargs.pop("universal_newlines", False)
                    or kwargs.get("encoding") or kwargs.get("errors"))
        kwargs.pop("encoding", None)
        errors = kwargs.pop("errors", None) or "replace"
        cmd = popenargs[0] if popenargs else kwargs.pop("args")
        label = " ".join(map(str, cmd)) if isinstance(cmd, (list, tuple)) else str(cmd)
        sys.stderr.write("$ %s\n" % label[:300])
        sys.stderr.flush()
        stdin_arg = subprocess.PIPE if input is not None else (caller_stdin if caller_stdin is not None else subprocess.DEVNULL)
        proc = subprocess.Popen(cmd, stdin=stdin_arg,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, **kwargs)
        chunks = {"out": [], "err": []}

        def pump(stream, key):
            for raw in iter(stream.readline, b""):
                chunks[key].append(raw)
                try:
                    sys.stderr.write(raw.decode("utf-8", "replace"))
                    sys.stderr.flush()
                except Exception:
                    pass
            stream.close()

        threads = [_threading.Thread(target=pump, args=(proc.stdout, "out"), daemon=True),
                   _threading.Thread(target=pump, args=(proc.stderr, "err"), daemon=True)]
        for t in threads:
            t.start()
        if input is not None:
            try:
                proc.stdin.write(input.encode() if isinstance(input, str) else input)
                proc.stdin.close()
            except Exception:
                pass

        def collect():
            out, err = b"".join(chunks["out"]), b"".join(chunks["err"])
            if text:
                return out.decode("utf-8", errors), err.decode("utf-8", errors)
            return out, err

        try:
            proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
            for t in threads:
                t.join(1)
            out, err = collect()
            sys.stderr.write("!! tempo esgotado após %ss: %s\n" % (timeout, label[:200]))
            raise subprocess.TimeoutExpired(cmd, timeout, output=out, stderr=err)
        for t in threads:
            t.join()
        out, err = collect()
        cp = subprocess.CompletedProcess(cmd, proc.returncode, out, err)
        if check:
            cp.check_returncode()
        return cp

    subprocess.run = _streaming_run


# --------------------------------------------------------- slow-call TTL cache
# A few probes cost seconds (apt-check, brew services, system_profiler) but
# change rarely. Cache their results on disk; main() wipes the cache before any
# command that may change state, so the UI never shows stale data after acting.
CACHE_DIR = os.path.join(os.path.expanduser("~"), ".cache", "homelab-host")
READ_ONLY_COMMANDS = {
    "probe", "status", "system", "services", "processes", "memory", "hardware", "ports",
    "containers", "container-detail", "detect", "ls", "file-read", "service-logs", "packages",
    "ai-agents", "cleanup-scan", "cloudflare", "tailscale", "docker-images", "docker-inspect",
    "lan-devices", "ps4-status", "tv-status",
}


def cached(key, ttl, compute):
    path = os.path.join(CACHE_DIR, key + ".json")
    try:
        if time.time() - os.path.getmtime(path) < ttl:
            with open(path, "r", encoding="utf-8") as f:
                return json.load(f)
    except (OSError, ValueError):
        pass
    value = compute()
    if not value:  # never pin a transient failure for the whole TTL
        return value
    try:
        os.makedirs(CACHE_DIR, mode=0o700, exist_ok=True)
        tmp = "%s.%d.tmp" % (path, os.getpid())
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(value, f)
        os.replace(tmp, path)
    except OSError:
        pass
    return value


def clear_cache():
    shutil.rmtree(CACHE_DIR, ignore_errors=True)


def session_bus():
    from gi.repository import Gio
    return Gio.bus_get_sync(Gio.BusType.SESSION)


def call(bus, dest, path, iface, method, args=None, timeout=4000):
    return bus.call_sync(dest, path, iface, method, args, None, 0, timeout, None).unpack()


def get_property(bus, dest, path, iface, name):
    from gi.repository import GLib
    return call(bus, dest, path, "org.freedesktop.DBus.Properties", "Get", GLib.Variant("(ss)", (iface, name)))[0]


# --------------------------------------------------------------------- status

def grd_status(system=False, password=None):
    """Parses `grdctl status`; `system` reads the remote login daemon, which needs sudo."""
    if system:
        text = sudo_run(password, ["grdctl", "--system", "status"], timeout=10)[1]
    else:
        text = sh("grdctl", "status")
    info, in_rdp = {}, False
    for line in text.splitlines():
        stripped = line.strip()
        if not line.startswith(("\t", " ")):
            in_rdp = stripped.startswith("RDP")
            continue
        if in_rdp and ":" in stripped:
            key, value = stripped.split(":", 1)
            info[key.strip()] = value.strip()
    result = {"enabled": info.get("Status") == "enabled"}
    if info.get("Port", "").isdigit():
        result["port"] = int(info["Port"])
    if info.get("TLS fingerprint"):
        result["fingerprint"] = info["TLS fingerprint"].replace(":", "").lower()
    result["hasCredentials"] = info.get("Username", "(empty)") not in ("(empty)", "")
    return result


def keyrings(bus):
    result = []
    for path in get_property(bus, SECRETS, "/org/freedesktop/secrets", "org.freedesktop.Secret.Service", "Collections"):
        iface = "org.freedesktop.Secret.Collection"
        label = get_property(bus, SECRETS, path, iface, "Label")
        if path.endswith("/session"):
            continue
        result.append({"path": path, "label": label or os.path.basename(path),
                       "locked": bool(get_property(bus, SECRETS, path, iface, "Locked")),
                       "items": len(get_property(bus, SECRETS, path, iface, "Items"))})
    return result


def graphical_session():
    for line in sh("loginctl", "list-sessions", "--no-legend").splitlines():
        parts = line.split()
        if len(parts) < 2 or parts[1] != str(uid):
            continue
        if sh("loginctl", "show-session", parts[0], "-p", "Type", "--value") in ("wayland", "x11"):
            return parts[0]
    return None


def polkit_open():
    """True when admin actions are authorized for this user without a dialog."""
    try:
        return subprocess.run(["pkcheck", "--action-id", "org.freedesktop.policykit.exec", "--process", str(os.getpid())],
                              capture_output=True, timeout=4).returncode == 0
    except Exception:
        return None


def metrics():
    m = {}

    def attempt(fn):
        try:
            fn()
        except Exception:
            pass

    def cpu_sample():
        with open("/proc/stat") as f:
            v = list(map(int, f.readline().split()[1:]))
        return v[3] + v[4], sum(v)

    def net_sample():
        rx = tx = 0
        for dev in os.listdir("/sys/class/net"):
            if not os.path.exists("/sys/class/net/%s/device" % dev):
                continue
            with open("/sys/class/net/%s/statistics/rx_bytes" % dev) as f:
                rx += int(f.read())
            with open("/sys/class/net/%s/statistics/tx_bytes" % dev) as f:
                tx += int(f.read())
        return rx, tx

    c0, n0, t0 = cpu_sample(), net_sample(), time.time()

    def system():
        with open("/etc/os-release") as f:
            for line in f:
                if line.startswith("PRETTY_NAME="):
                    m["osName"] = line.split("=", 1)[1].strip().strip('"')
        m["kernel"] = os.uname().release
        m["cpuCores"] = os.cpu_count()
        with open("/proc/cpuinfo") as f:
            for line in f:
                if line.startswith("model name"):
                    m["cpuModel"] = line.split(":", 1)[1].strip()
                    break
        m["loads"] = list(os.getloadavg())

    def temperature():
        for hw in glob.glob("/sys/class/hwmon/hwmon*"):
            with open(hw + "/name") as f:
                if f.read().strip() in ("k10temp", "coretemp", "zenpower"):
                    with open(hw + "/temp1_input") as t:
                        m["cpuTemp"] = int(t.read()) / 1000.0
                    return

    def memory():
        info = {}
        with open("/proc/meminfo") as f:
            for line in f:
                k, v = line.split(":")
                info[k] = int(v.split()[0]) / 1024.0
        m["memTotalMB"] = info["MemTotal"]
        m["memUsedMB"] = info["MemTotal"] - info["MemAvailable"]
        m["swapTotalMB"] = info["SwapTotal"]
        m["swapUsedMB"] = info["SwapTotal"] - info["SwapFree"]

    def disks():
        seen, result = set(), []
        with open("/proc/mounts") as f:
            for line in f:
                dev, mount, fs = line.split()[:3]
                if not dev.startswith("/dev/") or dev in seen or mount.startswith("/boot") or "/snap/" in mount:
                    continue
                if fs not in ("ext4", "ext3", "xfs", "btrfs", "zfs", "ntfs3", "fuseblk", "exfat", "f2fs"):
                    continue
                seen.add(dev)
                st = os.statvfs(mount.replace("\\040", " "))
                total = st.f_blocks * st.f_frsize / 1e9
                result.append({"mount": mount, "totalGB": total, "usedGB": total - st.f_bavail * st.f_frsize / 1e9})
        m["disks"] = result

    def gpu():
        line = sh("nvidia-smi", "--query-gpu=name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw,fan.speed",
                  "--format=csv,noheader,nounits").splitlines()[0]
        f = [x.strip() for x in line.split(",")]

        def num(x):
            try:
                return float(x)
            except ValueError:
                return None
        m["gpu"] = {"name": f[0].replace("NVIDIA ", "").replace("GeForce ", ""), "util": num(f[1]) or 0.0,
                    "memUsedMB": num(f[2]) or 0.0, "memTotalMB": num(f[3]) or 0.0,
                    "temp": num(f[4]), "power": num(f[5]), "fan": num(f[6])}

    def addresses():
        m.update(addresses_info())

    def services():
        units = sorted(os.path.basename(p) for p in glob.glob(os.path.expanduser("~/.config/systemd/user/*.service")))
        result = []
        if units:
            text = sh("systemctl", "--user", "show", "-p", "Id,ActiveState,SubState", *units)
            for block in text.split("\n\n"):
                kv = dict(l.split("=", 1) for l in block.splitlines() if "=" in l)
                if "Id" in kv:
                    result.append({"name": kv["Id"].rsplit(".service", 1)[0],
                                   "active": kv.get("ActiveState", ""), "sub": kv.get("SubState", "")})
        m["services"] = result
        m["failedSystem"] = len(sh("systemctl", "--failed", "--no-legend", "--plain").splitlines())
        m["failedUser"] = len(sh("systemctl", "--user", "--failed", "--no-legend", "--plain").splitlines())

    def containers():
        r = subprocess.run(["docker", "ps", "-q"], capture_output=True, text=True, timeout=4)
        if r.returncode == 0:
            m["containers"] = len(r.stdout.split())

    def top():
        rows = []
        for line in sh("ps", "-eo", "pid,pcpu,rss,comm", "--sort=-pcpu", "--no-headers").splitlines()[:7]:
            pid, cpu, rss, name = line.split(None, 3)
            if int(pid) == os.getpid() or name == "ps":   # this probe and its own ps are not news
                continue
            rows.append({"pid": int(pid), "name": name, "cpu": float(cpu), "memMB": int(rss) / 1024.0})
        m["top"] = rows[:5]

    for fn in (system, temperature, memory, disks, gpu, addresses, services, containers, top):
        attempt(fn)

    time.sleep(max(0.0, 0.3 - (time.time() - t0)))

    def rates():
        c1, n1, dt = cpu_sample(), net_sample(), time.time() - t0
        if c1[1] > c0[1]:
            m["cpuPercent"] = 100.0 * (1 - (c1[0] - c0[0]) / (c1[1] - c0[1]))
        m["rxKbps"] = (n1[0] - n0[0]) / 1024.0 / dt
        m["txKbps"] = (n1[1] - n0[1]) / 1024.0 / dt
    attempt(rates)
    return m


def addresses_info():
    info = {}
    for line in sh("ip", "-4", "-o", "addr", "show", "scope", "global").splitlines():
        parts = line.split()
        dev, addr = parts[1], parts[3].split("/")[0]
        if dev == "tailscale0":
            info["tailscaleIP"] = addr
        elif not dev.startswith(("br-", "docker", "veth", "virbr")) and "lanIP" not in info:
            info["lanIP"] = addr
    return info


def cmd_probe(p):
    out = {"hostname": os.uname().nodename, "monitors": [], "physicalConnected": [], "locked": None,
           "agentVersion": VERSION, "packageInstalled": os.path.exists("/usr/bin/homelab-host"),
           "user": os.environ.get("USER", ""), "home": os.path.expanduser("~")}
    with open("/proc/uptime") as f:
        out["uptimeSeconds"] = int(float(f.read().split()[0]))
    with open("/proc/loadavg") as f:
        out["load"] = f.read().split()[0]
    out["remoteDesktopActive"] = sh("systemctl", "--user", "is-active", "gnome-remote-desktop.service") == "active"
    out["shareMode"] = sh("gsettings", "get", RDP_SCHEMA, "screen-share-mode").strip("'")
    for path in sorted(glob.glob("/sys/class/drm/card*-*/status")):
        with open(path) as f:
            if f.read().strip() == "connected":
                out["physicalConnected"].append(os.path.basename(os.path.dirname(path)).split("-", 1)[1])
    port = p.get("sessionPort", 3390)
    lines = sh("ss", "-Htn", "state", "established", "( sport = :%d )" % port).splitlines()
    out["rdpClients"] = len([l for l in lines if l.strip()])
    listening = sh("ss", "-Hltn")
    out["listening"] = sorted({int(l.split()[3].rsplit(":", 1)[1]) for l in listening.splitlines()
                               if len(l.split()) > 3 and l.split()[3].rsplit(":", 1)[1] in
                               [str(x) for x in p.get("ports", [3389, 3390])]})
    out["polkitOpen"] = polkit_open()
    out["sudoNeedsPassword"] = not sudo_passwordless()
    try:
        bus = session_bus()
        _, monitors, logical, _ = call(bus, "org.gnome.Mutter.DisplayConfig", "/org/gnome/Mutter/DisplayConfig",
                                       "org.gnome.Mutter.DisplayConfig", "GetCurrentState")
        primary = set()
        for lm in logical:
            if lm[4]:
                primary.update(spec[0] for spec in lm[5])
        for spec, modes, props in monitors:
            current = next((m for m in modes if m[6].get("is-current")), None)
            if current is None:
                continue
            product = spec[2] if spec[2] and spec[2] != "unknown" else props.get("display-name", spec[0])
            out["monitors"].append({"connector": spec[0], "name": product, "width": current[1], "height": current[2],
                                    "virtual": spec[0].startswith("Meta-"), "primary": spec[0] in primary})
        try:
            out["locked"] = bool(call(bus, "org.gnome.ScreenSaver", "/org/gnome/ScreenSaver",
                                      "org.gnome.ScreenSaver", "GetActive")[0])
        except Exception:
            pass
        try:
            out["keyrings"] = keyrings(bus)
        except Exception:
            pass
    except Exception:
        pass
    try:
        out["metrics"] = metrics()
    except Exception:
        pass
    return out


# ---------------------------------------------------------------------- files

def cmd_ls(p):
    path = os.path.abspath(os.path.expanduser(p.get("path") or "~"))
    limit = int(p.get("limit", 400))
    out = {"path": path, "parent": os.path.dirname(path), "entries": [], "truncated": False}
    try:
        names = sorted(os.listdir(path), key=str.lower)
    except OSError as e:
        out["error"] = e.strerror or str(e)
        return out
    if not p.get("hidden"):
        names = [n for n in names if not n.startswith(".")]
    rows = []
    for name in names:
        full = os.path.join(path, name)
        try:
            st = os.lstat(full)
            link = os.path.islink(full)
            is_dir = os.path.isdir(full)
            rows.append({"name": name, "dir": is_dir, "link": link,
                         "size": 0 if is_dir else (os.stat(full).st_size if link and os.path.exists(full) else st.st_size),
                         "mtime": int(st.st_mtime)})
        except OSError:
            rows.append({"name": name, "dir": False, "link": False, "size": 0, "mtime": 0})
    rows.sort(key=lambda r: (not r["dir"], r["name"].lower()))
    out["truncated"] = len(rows) > limit
    out["entries"] = rows[:limit]
    return out


# ------------------------------------------------------------- authentication

def cmd_unlock_screen(p):
    session = graphical_session()
    if session is None:
        return {"ok": False, "error": "no graphical session"}
    r = subprocess.run(["loginctl", "unlock-session", session], capture_output=True, text=True, timeout=6)
    return {"ok": r.returncode == 0, "error": r.stderr.strip()}


def cmd_unlock_keyring(p):
    from gi.repository import GLib
    bus = session_bus()
    password = p.get("password", "")
    wanted = p.get("paths")
    _, session = call(bus, SECRETS, "/org/freedesktop/secrets", "org.freedesktop.Secret.Service", "OpenSession",
                      GLib.Variant("(sv)", ("plain", GLib.Variant("s", ""))))
    results = []
    locked = [r for r in keyrings(bus) if r["locked"] and (not wanted or r["path"] in wanted)]
    # Keyrings with a blank password, or one the login keyring remembers, open without any prompt.
    opened, _ = call(bus, SECRETS, "/org/freedesktop/secrets", "org.freedesktop.Secret.Service", "Unlock",
                     GLib.Variant("(ao)", ([r["path"] for r in locked],))) if locked else ([], "/")
    for ring in locked:
        if ring["path"] in opened:
            results.append({"label": ring["label"], "ok": True})
            continue
        if not password:
            results.append({"label": ring["label"], "ok": False})
            continue
        try:
            # The plain session only crosses the local session bus; the password is not stored.
            call(bus, SECRETS, "/org/freedesktop/secrets", KEYRING_INTERNAL, "UnlockWithMasterPassword",
                 GLib.Variant("(o(oayays))", (ring["path"], (session, [], list(password.encode()), "text/plain"))),
                 timeout=15000)
            results.append({"label": ring["label"], "ok": True})
        except Exception:
            results.append({"label": ring["label"], "ok": False})
    return {"ok": all(r["ok"] for r in results), "auth": all(r["ok"] for r in results) or not results,
            "results": results, "keyrings": keyrings(bus)}


def sudo_env():
    env = dict(os.environ)
    env["LC_ALL"] = "C"
    return env


def sudo_passwordless():
    return subprocess.run(["sudo", "-n", "true"], capture_output=True, env=sudo_env()).returncode == 0


def sudo_check(password):
    """True when sudo will run: either it asks for nothing, or the password is right."""
    if sudo_passwordless():
        return True
    if not password:
        return False
    r = subprocess.run(["sudo", "-S", "-k", "-p", "", "true"], input=password + "\n", capture_output=True,
                       text=True, timeout=20, env=sudo_env())
    return r.returncode == 0


def sudo_run(password, argv, timeout=120, extra_env=None):
    passwordless = sudo_passwordless()
    cmd = ["sudo", "-n"] if passwordless else ["sudo", "-S", "-p", ""]
    if extra_env:
        cmd += ["env"] + ["%s=%s" % kv for kv in extra_env.items()]
    try:
        r = subprocess.run(cmd + list(argv), input=None if passwordless else (password or "") + "\n",
                           stdin=subprocess.DEVNULL if passwordless else None,
                           capture_output=True, text=True, timeout=timeout, env=sudo_env())
        return r.returncode, (r.stdout + r.stderr).strip()
    except subprocess.TimeoutExpired:
        return 124, "timed out after %ds" % timeout


def tail(text, lines=40):
    return "\n".join(text.splitlines()[-lines:])


def cmd_sudo(p):
    password = p.get("password", "")
    if not sudo_check(password):
        return {"ok": False, "auth": False, "code": 1, "output": ""}
    argv = p.get("argv") or ["sh", "-c", p.get("shell", "true")]
    code, output = sudo_run(password, argv, timeout=int(p.get("timeout", 120)), extra_env=p.get("env"))
    return {"ok": code == 0, "auth": True, "code": code, "output": tail(output)}


def polkit_rule_path():
    return "/etc/polkit-1/rules.d/49-homelab-%s.rules" % os.environ.get("USER", str(uid))


def cmd_polkit(p):
    """Installs or removes a rule that authorizes admin actions for this user without a dialog."""
    password = p.get("password", "")
    if not sudo_check(password):
        return {"ok": False, "auth": False}
    user = os.environ.get("USER") or sh("id", "-un")
    dest = polkit_rule_path()
    if p.get("enable"):
        rule = ("// Installed by homelab-host. Remove this file to get the password dialogs back.\n"
                "polkit.addRule(function(action, subject) {\n"
                "    if (subject.user == %s) { return polkit.Result.YES; }\n"
                "});\n" % json.dumps(user))
        tmp = os.path.join(os.environ["XDG_RUNTIME_DIR"], "homelab-polkit.rules")
        with open(tmp, "w") as f:
            f.write(rule)
        code, output = sudo_run(password, ["install", "-m", "644", "-o", "root", "-g", "root", tmp, dest])
        os.unlink(tmp)
    else:
        code, output = sudo_run(password, ["rm", "-f", dest])
    time.sleep(0.5)  # polkitd reloads its rules on change
    return {"ok": code == 0, "auth": True, "output": tail(output, 5), "polkitOpen": polkit_open()}


# ------------------------------------------------- services, containers, processes

UNIT_RE = re.compile(r"^[A-Za-z0-9@_.:\\-]+\.(service|timer)$")
CONTAINER_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]*$")
UNIT_ACTIONS = ("start", "stop", "restart", "enable", "disable", "reset-failed")
UNIT_PROPS = "Id,Description,ActiveState,SubState,UnitFileState,ActiveEnterTimestampMonotonic,MemoryCurrent,MainPID,NRestarts,Result,TriggeredBy,FragmentPath"


def systemctl(scope):
    return ["systemctl", "--user"] if scope == "user" else ["systemctl"]


def uptime_seconds():
    with open("/proc/uptime") as f:
        return float(f.read().split()[0])


def describe_units(scope, names, custom=()):
    """State, memory, restarts and timer of each unit, read in one systemctl call."""
    if not names:
        return []
    up, units = uptime_seconds(), []
    text = sh(*systemctl(scope), "show", "-p", UNIT_PROPS, *names, timeout=12)
    for block in text.split("\n\n"):
        kv = dict(l.split("=", 1) for l in block.splitlines() if "=" in l)
        if "Id" not in kv:
            continue
        unit = {"scope": scope, "name": kv["Id"], "description": kv.get("Description", ""),
                "active": kv.get("ActiveState", ""), "sub": kv.get("SubState", ""),
                "enabled": kv.get("UnitFileState", ""), "custom": kv["Id"] in custom,
                "result": kv.get("Result", ""), "restarts": int(kv.get("NRestarts") or 0)}
        mono = int(kv.get("ActiveEnterTimestampMonotonic") or 0)
        if mono and unit["active"] in ("active", "activating"):
            unit["activeSeconds"] = max(0, int(up - mono / 1e6))
        if (kv.get("MemoryCurrent") or "").isdigit():
            unit["memoryMB"] = int(kv["MemoryCurrent"]) / 1048576.0
        if (kv.get("MainPID") or "0") != "0":
            unit["pid"] = int(kv["MainPID"])
        if kv.get("FragmentPath"):
            unit["file"] = kv["FragmentPath"]
        timer = next((t for t in kv.get("TriggeredBy", "").split() if t.endswith(".timer")), None)
        if timer:
            unit["timer"] = timer
        units.append(unit)
    timers = sorted({u["timer"] for u in units if "timer" in u})
    if timers:
        text = sh(*systemctl(scope), "show", "-p", "Id,NextElapseUSecRealtime,ActiveState", *timers)
        info = {}
        for block in text.split("\n\n"):
            kv = dict(l.split("=", 1) for l in block.splitlines() if "=" in l)
            if "Id" in kv:
                info[kv["Id"]] = kv
        for u in units:
            kv = info.get(u.get("timer"))
            if kv:
                u["timerActive"] = kv.get("ActiveState") == "active"
                if kv.get("NextElapseUSecRealtime"):
                    u["nextRun"] = kv["NextElapseUSecRealtime"]
    return units


def cmd_services(p):
    """User services (the ones in ~/.config/systemd/user are marked custom) and loaded system services."""
    custom = {os.path.basename(f) for f in glob.glob(os.path.expanduser("~/.config/systemd/user/*.service"))}
    loaded = [l.split()[0] for l in sh("systemctl", "--user", "list-units", "--type=service", "--all",
                                         "--plain", "--no-legend").splitlines() if l.split()]
    user = describe_units("user", sorted(custom | set(loaded)), custom)
    system_names = [l.split()[0] for l in sh("systemctl", "list-units", "--type=service", "--plain",
                                              "--no-legend").splitlines() if l.split()]
    system = describe_units("system", sorted(set(system_names)))
    order = {"failed": 0, "activating": 1, "active": 2}
    for group in (user, system):
        group.sort(key=lambda u: (order.get(u["active"], 3), u["name"]))
    return {"units": user + system}


def cmd_service_action(p):
    scope, unit, action = p.get("scope"), p.get("unit", ""), p.get("action")
    if scope not in ("user", "system") or action not in UNIT_ACTIONS or not UNIT_RE.match(unit):
        return {"ok": False, "auth": True, "output": "invalid request"}
    if scope == "user":
        r = subprocess.run(systemctl("user") + [action, unit], capture_output=True, text=True, timeout=60)
        return {"ok": r.returncode == 0, "auth": True, "output": tail((r.stdout + r.stderr).strip(), 8)}
    password = p.get("password", "")
    if not sudo_check(password):
        return {"ok": False, "auth": False, "output": ""}
    code, output = sudo_run(password, ["systemctl", action, unit], timeout=60)
    return {"ok": code == 0, "auth": True, "output": tail(output, 8)}


def cmd_service_logs(p):
    scope, unit = p.get("scope"), p.get("unit", "")
    if scope not in ("user", "system") or not UNIT_RE.match(unit):
        return {"ok": False, "text": "invalid request"}
    lines = str(max(10, min(int(p.get("lines", 150)), 1000)))
    cmd = ["journalctl"] + (["--user"] if scope == "user" else []) + ["-u", unit, "-n", lines, "--no-pager", "-o", "short-iso"]
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=15)
    return {"ok": r.returncode == 0, "text": (r.stdout or r.stderr).strip()}


def cmd_containers(p):
    r = subprocess.run(["docker", "ps", "-a", "--no-trunc", "--format", "{{json .}}"], capture_output=True, text=True, timeout=10)
    if r.returncode != 0:
        return {"available": False, "containers": [], "error": tail(r.stderr.strip(), 2)}
    rows = []
    for line in r.stdout.splitlines():
        try:
            c = json.loads(line)
        except ValueError:
            continue
        labels = dict(kv.split("=", 1) for kv in c.get("Labels", "").split(",") if "=" in kv)
        rows.append({"id": c.get("ID", "")[:12], "name": c.get("Names", ""), "image": c.get("Image", ""),
                     "state": c.get("State", ""), "status": c.get("Status", ""), "ports": c.get("Ports", ""),
                     "project": labels.get("com.docker.compose.project", "")})
    rows.sort(key=lambda c: (c["project"] == "", c["project"], c["name"]))
    return {"available": True, "containers": rows}


def cmd_container_action(p):
    name, action = p.get("name", ""), p.get("action")
    if action not in ("start", "stop", "restart") or not CONTAINER_RE.match(name):
        return {"ok": False, "auth": True, "output": "invalid request"}
    r = subprocess.run(["docker", action, name], capture_output=True, text=True, timeout=90)
    return {"ok": r.returncode == 0, "auth": True, "output": tail((r.stdout + r.stderr).strip(), 8)}


def cmd_container_detail(p):
    """Recent logs plus one reading of CPU and memory (the reading takes a second or two)."""
    name = p.get("name", "")
    if not CONTAINER_RE.match(name):
        return {"ok": False, "text": "invalid request"}
    lines = str(max(10, min(int(p.get("lines", 150)), 1000)))
    r = subprocess.run(["docker", "logs", "--tail", lines, name], capture_output=True, text=True, timeout=15, errors="replace")
    out = {"ok": r.returncode == 0, "text": (r.stdout + r.stderr).strip()}
    try:
        s = subprocess.run(["docker", "stats", "--no-stream", "--format", "{{json .}}", name],
                           capture_output=True, text=True, timeout=8)
        stats = json.loads(s.stdout.splitlines()[0])
        out["cpu"], out["memory"] = stats.get("CPUPerc", ""), stats.get("MemUsage", "")
    except Exception:
        pass
    return out


def cmd_processes(p):
    """Busiest processes right now: CPU is measured over a short interval, not averaged since start."""
    import pwd
    tick, page, me = os.sysconf("SC_CLK_TCK"), os.sysconf("SC_PAGE_SIZE"), os.getpid()

    def sample():
        data = {}
        for pid in os.listdir("/proc"):
            if not pid.isdigit():
                continue
            try:
                with open("/proc/%s/stat" % pid) as f:
                    raw = f.read()
                name = raw[raw.index("(") + 1:raw.rindex(")")]
                rest = raw[raw.rindex(")") + 2:].split()
                data[int(pid)] = (name, int(rest[11]) + int(rest[12]), int(rest[19]), int(rest[21]))
            except (OSError, ValueError, IndexError):
                pass
        return data

    first, t0 = sample(), time.time()
    time.sleep(0.5)
    second, dt, up = sample(), time.time() - t0, uptime_seconds()
    rows = []
    for pid, (name, ticks, start, rss) in second.items():
        if pid == me or pid not in first:
            continue
        rows.append({"pid": pid, "name": name, "cpu": 100.0 * (ticks - first[pid][1]) / tick / dt,
                     "memMB": rss * page / 1048576.0, "seconds": max(0, int(up - start / tick))})
    key = "memMB" if p.get("sort") == "mem" else "cpu"
    rows.sort(key=lambda r: -r[key])
    rows = rows[:int(p.get("limit", 40))]
    for row in rows:
        try:
            uid_ = os.stat("/proc/%d" % row["pid"]).st_uid
            row["user"] = pwd.getpwuid(uid_).pw_name
            row["own"] = uid_ == uid
            with open("/proc/%d/cmdline" % row["pid"], "rb") as f:
                row["command"] = f.read().replace(b"\0", b" ").decode(errors="replace").strip()[:300]
        except (OSError, KeyError):
            row.setdefault("user", "?")
            row.setdefault("own", False)
        row.setdefault("command", "")
    return {"processes": rows, "cores": os.cpu_count()}


def cmd_process_kill(p):
    import signal
    pid, name = int(p.get("pid", 0)), p.get("signal", "TERM")
    if pid <= 1 or name not in ("TERM", "KILL"):
        return {"ok": False, "auth": True, "output": "invalid request"}
    try:
        owner = os.stat("/proc/%d" % pid).st_uid
    except OSError:
        return {"ok": False, "auth": True, "output": "process is gone"}
    if owner == uid:
        try:
            os.kill(pid, getattr(signal, "SIG" + name))
            return {"ok": True, "auth": True, "output": ""}
        except OSError as e:
            return {"ok": False, "auth": True, "output": e.strerror or str(e)}
    password = p.get("password", "")
    if not sudo_check(password):
        return {"ok": False, "auth": False, "output": ""}
    code, output = sudo_run(password, ["kill", "-s", name, str(pid)])
    return {"ok": code == 0, "auth": True, "output": tail(output, 3)}


# ------------------------------------------------------------------- docker, deeper

SECRET_KEY_RE = re.compile(r"(SECRET|PASSWORD|PASSWD|TOKEN|API_?KEY|PRIVATE|CREDENTIAL)", re.I)


def docker(*args, timeout=30, cwd=None):
    r = subprocess.run(["docker"] + list(args), capture_output=True, text=True, timeout=timeout, cwd=cwd, errors="replace")
    return r.returncode, (r.stdout + r.stderr).strip()


def cmd_docker_inspect(p):
    name = p.get("name", "")
    if not CONTAINER_RE.match(name):
        return {"ok": False, "error": "invalid request"}
    code, text = docker("inspect", name)
    if code != 0:
        return {"ok": False, "error": tail(text, 2)}
    c = json.loads(text)[0]
    cfg, host, labels = c.get("Config", {}), c.get("HostConfig", {}), c.get("Config", {}).get("Labels") or {}
    env = []
    for item in cfg.get("Env") or []:
        key, _, value = item.partition("=")
        # Values that look like secrets are not sent to the Mac at all.
        env.append({"key": key, "value": "••••••" if SECRET_KEY_RE.search(key) and value else value})
    ports = []
    for inside, binds in (c.get("NetworkSettings", {}).get("Ports") or {}).items():
        for b in binds or []:
            ports.append("%s:%s → %s" % (b.get("HostIp") or "0.0.0.0", b.get("HostPort"), inside))
        if not binds:
            ports.append("%s (não publicada)" % inside)
    return {"ok": True, "image": cfg.get("Image", ""), "created": c.get("Created", "")[:19].replace("T", " "),
            "command": " ".join((cfg.get("Entrypoint") or []) + (cfg.get("Cmd") or [])),
            "restart": (host.get("RestartPolicy") or {}).get("Name", ""),
            "health": ((c.get("State") or {}).get("Health") or {}).get("Status", ""),
            "env": sorted(env, key=lambda e: e["key"]),
            "mounts": ["%s → %s%s" % (m.get("Source") or m.get("Name", ""), m.get("Destination", ""), "" if m.get("RW") else " (somente leitura)")
                       for m in c.get("Mounts") or []],
            "networks": ["%s %s" % (n, v.get("IPAddress", "")) for n, v in (c.get("NetworkSettings", {}).get("Networks") or {}).items()],
            "ports": ports,
            "project": labels.get("com.docker.compose.project", ""),
            "composeFiles": [f for f in labels.get("com.docker.compose.project.config_files", "").split(",") if f],
            "workingDir": labels.get("com.docker.compose.project.working_dir", "")}


def compose_context(project):
    code, names = docker("ps", "-a", "--filter", "label=com.docker.compose.project=" + project, "--format", "{{.Names}}")
    first = names.splitlines()[0] if code == 0 and names else None
    if not first:
        return None
    info = cmd_docker_inspect({"name": first})
    return info if info.get("ok") and info.get("composeFiles") else None


def cmd_docker_compose(p):
    """Runs one compose verb on a project, with the same files and folder it was started from."""
    project, action = p.get("project", ""), p.get("action")
    verbs = {"up": ["up", "-d"], "down": ["down"], "restart": ["restart"], "stop": ["stop"], "start": ["start"], "pull": ["pull"]}
    if action not in verbs or not CONTAINER_RE.match(project):
        return {"ok": False, "auth": True, "output": "invalid request"}
    ctx = compose_context(project)
    if ctx is None:
        return {"ok": False, "auth": True, "output": "projeto sem arquivos compose conhecidos"}
    args = ["compose", "-p", project]
    for f in ctx["composeFiles"]:
        args += ["-f", f]
    cwd = ctx["workingDir"] if os.path.isdir(ctx["workingDir"]) else None
    code, output = docker(*(args + verbs[action]), timeout=900, cwd=cwd)
    return {"ok": code == 0, "auth": True, "output": tail(output, 14)}


def cmd_docker_remove(p):
    name = p.get("name", "")
    if not CONTAINER_RE.match(name):
        return {"ok": False, "auth": True, "output": "invalid request"}
    code, output = docker(*(["rm"] + (["-f"] if p.get("force") else []) + [name]), timeout=60)
    return {"ok": code == 0, "auth": True, "output": tail(output, 4)}


def cmd_docker_exec(p):
    name, command = p.get("name", ""), p.get("command", "")
    if not CONTAINER_RE.match(name) or not command.strip():
        return {"ok": False, "auth": True, "output": "invalid request"}
    try:
        code, output = docker("exec", name, "sh", "-c", command, timeout=int(p.get("timeout", 30)))
    except subprocess.TimeoutExpired:
        return {"ok": False, "auth": True, "output": "tempo esgotado"}
    return {"ok": code == 0, "auth": True, "output": tail(output, 80) or "(sem saída)"}


def cmd_docker_images(p):
    code, text = docker("images", "--format", "{{json .}}")
    if code != 0:
        return {"available": False, "images": []}
    used = set(docker("ps", "-a", "--format", "{{.Image}}")[1].split())
    rows = []
    for line in text.splitlines():
        try:
            i = json.loads(line)
        except ValueError:
            continue
        name = "%s:%s" % (i.get("Repository"), i.get("Tag"))
        rows.append({"id": i.get("ID", ""), "name": name, "size": i.get("Size", ""), "created": i.get("CreatedSince", ""),
                     "inUse": name in used or i.get("Repository") in used or i.get("ID", "") in used})
    return {"available": True, "images": rows}


def cmd_docker_image_remove(p):
    image = p.get("id", "")
    if not re.match(r"^[A-Za-z0-9][A-Za-z0-9_.:/@-]*$", image):
        return {"ok": False, "auth": True, "output": "invalid request"}
    code, output = docker("rmi", image, timeout=120)
    return {"ok": code == 0, "auth": True, "output": tail(output, 4)}


# ----------------------------------------------------------------- remote files

MAX_EDIT_BYTES = 300 * 1024


def cmd_file_read(p):
    path = os.path.abspath(os.path.expanduser(p.get("path", "")))
    if not os.path.isfile(path):
        return {"ok": False, "path": path, "error": "não é um arquivo"}
    try:
        size = os.path.getsize(path)
        if size > MAX_EDIT_BYTES:
            return {"ok": False, "path": path, "error": "arquivo grande demais para editar aqui (%d KB)" % (size // 1024)}
        if os.access(path, os.R_OK):
            with open(path, "rb") as f:
                raw = f.read()
        else:
            if not sudo_check(p.get("password", "")):
                return {"ok": False, "auth": False, "path": path, "error": "sem permissão de leitura"}
            r = subprocess.run((["sudo", "-n"] if sudo_passwordless() else ["sudo", "-S", "-p", ""]) + ["cat", path],
                               input=None if sudo_passwordless() else (p.get("password", "") + "\n").encode(),
                               capture_output=True, timeout=20)
            raw = r.stdout
        content = raw.decode("utf-8")
    except UnicodeDecodeError:
        return {"ok": False, "path": path, "error": "arquivo binário"}
    except OSError as e:
        return {"ok": False, "path": path, "error": e.strerror or str(e)}
    return {"ok": True, "auth": True, "path": path, "content": content, "writable": os.access(path, os.W_OK),
            "backup": os.path.exists(path + ".homelab-bak")}


def cmd_file_write(p):
    """Saves a text file. The first save keeps the original beside it as <name>.homelab-bak."""
    path, content, password = os.path.abspath(os.path.expanduser(p.get("path", ""))), p.get("content", ""), p.get("password", "")
    if not os.path.isfile(path) or len(content.encode()) > MAX_EDIT_BYTES:
        return {"ok": False, "auth": True, "output": "invalid request"}
    st, backup = os.stat(path), path + ".homelab-bak"
    direct = os.access(path, os.W_OK) and os.access(os.path.dirname(path), os.W_OK)
    if not direct and not sudo_check(password):
        return {"ok": False, "auth": False, "output": ""}
    tmp = os.path.join(os.path.dirname(path) if direct else os.environ["XDG_RUNTIME_DIR"], ".homelab-edit-%d" % os.getpid())
    with open(tmp, "w") as f:
        f.write(content)
    try:
        if direct:
            if not os.path.exists(backup):
                shutil.copy2(path, backup)
            os.chmod(tmp, st.st_mode & 0o7777)
            os.replace(tmp, path)
            code, output = 0, ""
        else:
            if not os.path.exists(backup):
                sudo_run(password, ["cp", "-p", path, backup])
            code, output = sudo_run(password, ["install", "-m", "%o" % (st.st_mode & 0o7777), "-o", str(st.st_uid),
                                               "-g", str(st.st_gid), tmp, path])
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)
    if code == 0 and p.get("reload") == "user":
        subprocess.run(["systemctl", "--user", "daemon-reload"], capture_output=True, timeout=30)
    elif code == 0 and p.get("reload") == "system":
        sudo_run(password, ["systemctl", "daemon-reload"])
    return {"ok": code == 0, "auth": True, "output": tail(output, 4)}


# ------------------------------------------------------------ ports and firewall

def tailscale_ips():
    return set(sh("tailscale", "ip").split()) if shutil.which("tailscale") else set()


def exposure_of(address, ts_ips):
    bare = address.strip("[]").split("%")[0]
    if bare.startswith("127.") or bare == "::1":
        return "local"
    if bare in ts_ips or "%tailscale" in address:
        return "tailnet"
    return "public"


def unit_of(pid):
    try:
        with open("/proc/%d/cgroup" % pid) as f:
            names = re.findall(r"/([^/]+\.service)", f.read())
        names = [n for n in names if not n.startswith("user@")]
        return names[-1] if names else ""
    except OSError:
        return ""


def ufw_state(password=None):
    """ufw's status and the ports it allows; needs sudo to read."""
    if not shutil.which("ufw") or not sudo_check(password or ""):
        return {"state": "unknown", "allowed": [], "rules": []}
    text = sudo_run(password or "", ["ufw", "status"], timeout=10)[1]
    state = "active" if "Status: active" in text else ("inactive" if "Status: inactive" in text else "unknown")
    rules = [l.strip() for l in text.splitlines()[4:] if l.strip()]
    allowed = sorted({int(m.group(1)) for l in rules if "ALLOW" in l for m in [re.match(r"^(\d+)(/\w+)?\s", l)] if m})
    return {"state": state, "allowed": allowed, "rules": rules[:60]}


def cmd_ports(p):
    """Listening sockets with who owns them (process, systemd unit, container) and how far they reach."""
    ts_ips, owners = tailscale_ips(), {}
    code, text = docker("ps", "--format", "{{.Names}}\t{{.Ports}}") if shutil.which("docker") else (1, "")
    if code == 0:
        for line in text.splitlines():
            name, _, ports = line.partition("\t")
            for m in re.finditer(r":(\d+)->", ports):
                owners[int(m.group(1))] = name
    ss = (["sudo", "-n"] if sudo_passwordless() else []) + ["ss", "-H", "-lnp"]
    merged = {}
    for proto, flag in (("tcp", "-t"), ("udp", "-u")):
        for line in sh(*(ss + [flag]), timeout=8).splitlines():
            f = line.split()
            if len(f) < 5:
                continue
            address, _, port = f[4 if proto == "udp" and f[0] != "UNCONN" else 3].rpartition(":")
            if not port.isdigit():
                address, _, port = f[3].rpartition(":")
            if not port.isdigit():
                continue
            m = re.search(r'\(\("([^"]+)",pid=(\d+)', line)
            process, pid = (m.group(1), int(m.group(2))) if m else ("", 0)
            reach = exposure_of(address, ts_ips)
            key = (proto, int(port), reach)
            row = merged.setdefault(key, {"proto": proto, "port": int(port), "exposure": reach, "addresses": [],
                                          "process": process, "pid": pid, "unit": unit_of(pid) if pid else "",
                                          "container": owners.get(int(port), "")})
            if address not in row["addresses"]:
                row["addresses"].append(address)
    rows = sorted(merged.values(), key=lambda r: (r["proto"] != "tcp", r["port"]))
    fw = ufw_state(p.get("password"))
    for r in rows:
        r["ufwAllowed"] = r["port"] in fw["allowed"]
    return {"ports": rows, "firewall": fw}


def cmd_ufw_action(p):
    port, proto, action, password = int(p.get("port", 0)), p.get("proto", "tcp"), p.get("action"), p.get("password", "")
    if not (1 <= port <= 65535) or proto not in ("tcp", "udp") or action not in ("allow", "remove"):
        return {"ok": False, "auth": True, "output": "invalid request"}
    if not sudo_check(password):
        return {"ok": False, "auth": False, "output": ""}
    spec = "%d/%s" % (port, proto)
    argv = ["ufw", "allow", spec] if action == "allow" else ["ufw", "delete", "allow", spec]
    code, output = sudo_run(password, argv, timeout=30)
    return {"ok": code == 0, "auth": True, "output": tail(output, 3)}


# -------------------------------------------------------------------- tailscale

def read_url(argv, pattern, seconds=12, sudo_password=None):
    """Starts a login command, waits for the URL it prints and leaves it running until the user is done."""
    cmd = list(argv)
    if sudo_password is not None:
        cmd = (["sudo", "-n"] if sudo_passwordless() else ["sudo", "-S", "-p", ""]) + cmd
    log = os.path.join(os.environ["XDG_RUNTIME_DIR"], "homelab-login-%d.log" % os.getpid())
    with open(log, "w") as out:
        proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=out, stderr=subprocess.STDOUT, start_new_session=True)
    if sudo_password is not None and not sudo_passwordless():
        proc.stdin.write((sudo_password + "\n").encode())
        proc.stdin.flush()
    deadline, text = time.time() + seconds, ""
    while time.time() < deadline:
        with open(log) as f:
            text = f.read()
        m = re.search(pattern, text)
        if m:
            return m.group(0), text
        if proc.poll() is not None:
            break
        time.sleep(0.4)
    return None, text


def cmd_tailscale(p):
    out = {"installed": shutil.which("tailscale") is not None, "serve": [], "peers": []}
    if not out["installed"]:
        return out
    out["version"] = sh("tailscale", "version").splitlines()[0] if sh("tailscale", "version") else ""
    try:
        st = json.loads(sh("tailscale", "status", "--json", timeout=8))
    except ValueError:
        out["state"] = "Stopped"
        return out
    me = st.get("Self") or {}
    out.update({"state": st.get("BackendState", ""), "name": (me.get("DNSName") or "").rstrip("."),
                "ips": st.get("TailscaleIPs") or [], "tailnet": (st.get("CurrentTailnet") or {}).get("Name", ""),
                "health": st.get("Health") or [], "authURL": st.get("AuthURL", "")})
    for peer in (st.get("Peer") or {}).values():
        out["peers"].append({"name": peer.get("HostName", ""), "ip": (peer.get("TailscaleIPs") or [""])[0],
                             "os": peer.get("OS", ""), "online": bool(peer.get("Online"))})
    out["peers"].sort(key=lambda x: (not x["online"], x["name"].lower()))
    try:
        serve = json.loads(sh("tailscale", "serve", "status", "--json", timeout=8) or "{}")
    except ValueError:
        serve = {}
    funnel = serve.get("AllowFunnel") or {}
    for hostport, web in (serve.get("Web") or {}).items():
        host, _, port = hostport.rpartition(":")
        for path, handler in (web.get("Handlers") or {}).items():
            out["serve"].append({"port": int(port), "path": path, "funnel": bool(funnel.get(hostport)),
                                 "target": handler.get("Proxy") or handler.get("Path") or "texto",
                                 "url": "https://%s%s%s" % (host, "" if port == "443" else ":" + port, path)})
    for port, cfg in (serve.get("TCP") or {}).items():
        if cfg.get("TCPForward"):
            out["serve"].append({"port": int(port), "path": "", "funnel": False, "target": "tcp://" + cfg["TCPForward"],
                                 "url": "%s:%s" % (out["name"], port)})
    out["serve"].sort(key=lambda e: (e["port"], e["path"]))
    return out


def cmd_tailscale_action(p):
    action, password = p.get("action"), p.get("password", "")

    def run(argv, timeout=30):
        r = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
        text = (r.stdout + r.stderr).strip()
        if r.returncode != 0 and re.search(r"access denied|operator|permission", text, re.I) and sudo_check(password):
            return sudo_run(password, argv, timeout=timeout)   # host without an operator set
        return r.returncode, text

    if action == "install":
        if not sudo_check(password):
            return {"ok": False, "auth": False, "output": ""}
        code, output = sudo_run(password, ["sh", "-c", "curl -fsSL https://tailscale.com/install.sh | sh"], timeout=420)
        return {"ok": code == 0, "auth": True, "output": tail(output, 8)}
    if not shutil.which("tailscale"):
        return {"ok": False, "auth": True, "output": "tailscale não instalado"}
    if action == "up":
        if not sudo_check(password):
            return {"ok": False, "auth": False, "output": ""}
        user = os.environ.get("USER") or sh("id", "-un")
        url, text = read_url(["tailscale", "up", "--operator=" + user], r"https://login\.tailscale\.com/\S+", sudo_password=password)
        return {"ok": True, "auth": True, "output": tail(text, 4), "url": url or ""}
    if action == "down":
        code, output = run(["tailscale", "down"])
        return {"ok": code == 0, "auth": True, "output": tail(output, 3)}
    if action in ("serve-add", "serve-remove"):
        port = int(p.get("port", 0))
        if not (1 <= port <= 65535):
            return {"ok": False, "auth": True, "output": "invalid request"}
        if action == "serve-remove":
            code, output = run(["tailscale", "funnel" if p.get("funnel") else "serve", "--https=%d" % port, "off"])
            return {"ok": code == 0, "auth": True, "output": tail(output, 3)}
        target = str(p.get("target", "")).strip()
        if target.isdigit():
            target = "http://127.0.0.1:" + target
        if not re.match(r"^https?(\+insecure)?://(127\.0\.0\.1|localhost)(:\d{1,5})?(/[\w./-]*)?$", target):
            return {"ok": False, "auth": True, "output": "destino deve ser um endereço local, como http://127.0.0.1:3000"}
        code, output = run(["tailscale", "funnel" if p.get("funnel") else "serve", "--bg", "--https=%d" % port, target])
        return {"ok": code == 0, "auth": True, "output": tail(output, 4)}
    return {"ok": False, "auth": True, "output": "invalid request"}


# ------------------------------------------------------------------- cloudflare

CF_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$")
CF_HOST_RE = re.compile(r"^(?=.{4,253}$)([A-Za-z0-9-]{1,63}\.)+[A-Za-z]{2,}$")
CF_QUICK_URL = r"https://[a-z0-9-]+\.trycloudflare\.com"


def quick_tunnels():
    rows = []
    for line in sh("systemctl", "--user", "list-units", "homelab-cf-*.service", "--plain", "--no-legend", "--all").splitlines():
        unit = line.split()[0]
        m = re.match(r"homelab-cf-(\d+)\.service", unit)
        if not m or "running" not in line:
            continue
        log = sh("journalctl", "--user", "-u", unit, "-n", "120", "--no-pager", "-o", "cat")
        urls = re.findall(CF_QUICK_URL, log)
        rows.append({"port": int(m.group(1)), "url": urls[-1] if urls else ""})
    return rows


def cmd_cloudflare(p):
    binary = shutil.which("cloudflared")
    out = {"installed": binary is not None, "tunnels": [], "quick": []}
    if not binary:
        return out
    out["version"] = (sh("cloudflared", "--version").split("version")[-1].split("(")[0]).strip()
    out["service"] = sh("systemctl", "is-active", "cloudflared.service") or "inactive"
    out["serviceInstalled"] = bool(sh("systemctl", "list-unit-files", "cloudflared.service", "--no-legend"))
    out["loggedIn"] = os.path.exists(os.path.expanduser("~/.cloudflared/cert.pem"))
    for candidate in ("~/.cloudflared/config.yml", "~/.cloudflared/config.yaml", "/etc/cloudflared/config.yml"):
        if os.path.exists(os.path.expanduser(candidate)):
            out["config"] = os.path.expanduser(candidate)
            break
    if out["loggedIn"]:
        try:
            r = subprocess.run(["cloudflared", "tunnel", "list", "--output", "json"], capture_output=True, text=True, timeout=20)
            for t in json.loads(r.stdout or "[]") or []:
                out["tunnels"].append({"id": t.get("id", ""), "name": t.get("name", ""), "created": (t.get("created_at") or "")[:10],
                                       "connections": len(t.get("connections") or [])})
        except Exception as e:
            out["error"] = str(e)[:160]
    out["quick"] = quick_tunnels()
    return out


def cmd_cloudflare_action(p):
    action, password = p.get("action"), p.get("password", "")

    def result(code, output, **extra):
        return dict({"ok": code == 0, "auth": True, "output": tail(output, 6)}, **extra)

    def run(*argv, timeout=60):
        r = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
        return r.returncode, (r.stdout + r.stderr).strip()

    if action == "install":
        if not sudo_check(password):
            return {"ok": False, "auth": False, "output": ""}
        arch = sh("dpkg", "--print-architecture") or "amd64"
        deb = "/tmp/cloudflared-%d.deb" % os.getpid()
        code, output = run("curl", "-fsSL", "-o", deb,
                           "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-%s.deb" % arch, timeout=180)
        if code == 0:
            code, output = sudo_run(password, ["dpkg", "-i", deb], timeout=180)
        if os.path.exists(deb):
            os.unlink(deb)
        return result(code, output)
    if not shutil.which("cloudflared"):
        return {"ok": False, "auth": True, "output": "cloudflared não instalado"}
    if action == "login":
        url, text = read_url(["cloudflared", "tunnel", "login"], r"https://dash\.cloudflare\.com/argotunnel\S+")
        return {"ok": url is not None, "auth": True, "output": tail(text, 3), "url": url or ""}
    if action == "quick-start":
        port = int(p.get("port", 0))
        if not (1 <= port <= 65535):
            return {"ok": False, "auth": True, "output": "invalid request"}
        unit = "homelab-cf-%d" % port
        code, output = run("systemd-run", "--user", "--unit=" + unit, "--collect", shutil.which("cloudflared"),
                           "tunnel", "--no-autoupdate", "--url", "http://localhost:%d" % port)
        url = ""
        for _ in range(40):
            if code != 0:
                break
            found = re.findall(CF_QUICK_URL, sh("journalctl", "--user", "-u", unit + ".service", "-n", "120", "--no-pager", "-o", "cat"))
            if found:
                url = found[-1]
                break
            time.sleep(0.5)
        return result(code if url or code else 1, output if code else (url or "o túnel não informou o endereço"), url=url)
    if action == "quick-stop":
        port = int(p.get("port", 0))
        return result(*run("systemctl", "--user", "stop", "homelab-cf-%d.service" % port))
    if action == "tunnel-create" and CF_NAME_RE.match(p.get("name", "")):
        return result(*run("cloudflared", "tunnel", "create", p["name"]))
    if action == "tunnel-delete" and CF_NAME_RE.match(p.get("name", "")):
        return result(*run("cloudflared", "tunnel", "delete", p["name"]))
    if action == "route-dns" and CF_NAME_RE.match(p.get("name", "")) and CF_HOST_RE.match(p.get("hostname", "")):
        return result(*run("cloudflared", "tunnel", "route", "dns", p["name"], p["hostname"]))
    if action in ("service-install", "service-uninstall"):
        if not sudo_check(password):
            return {"ok": False, "auth": False, "output": ""}
        if action == "service-uninstall":
            return result(*sudo_run(password, ["cloudflared", "service", "uninstall"], timeout=60))
        token = p.get("token", "")
        if not re.match(r"^[A-Za-z0-9_=-]{20,}$", token):
            return {"ok": False, "auth": True, "output": "token inválido"}
        # cloudflared itself takes the token as an argument and writes it into its unit file.
        return result(*sudo_run(password, ["cloudflared", "service", "install", token], timeout=90))
    return {"ok": False, "auth": True, "output": "invalid request"}


# ------------------------------------------------------------- system controls

def cmd_system(p):
    """Slow-changing facts for the overview: pending updates, reboot flag, power profile, cache size."""
    out = {"rebootRequired": os.path.exists("/var/run/reboot-required")}
    try:
        def apt_check():
            r = subprocess.run(["/usr/lib/update-notifier/apt-check"], capture_output=True, text=True, timeout=20)
            return (r.stderr or r.stdout).strip()
        total, security = cached("apt-check", 900, apt_check).split(";")[:2]
        out["updates"], out["securityUpdates"] = int(total), int(security)
    except Exception:
        pass
    if shutil.which("powerprofilesctl"):
        out["powerProfile"] = sh("powerprofilesctl", "get")
        out["powerProfiles"] = [l.strip(" *:") for l in sh("powerprofilesctl", "list").splitlines()
                                if l.rstrip().endswith(":") and not l.startswith("    ")]
    try:
        info = {}
        with open("/proc/meminfo") as f:
            for line in f:
                k, v = line.split(":")
                info[k] = int(v.split()[0]) / 1024.0
        out["cacheMB"] = info.get("Cached", 0) + info.get("Buffers", 0)
    except Exception:
        pass
    out["failedUser"] = len(sh("systemctl", "--user", "--failed", "--no-legend", "--plain").splitlines())
    out["failedSystem"] = len(sh("systemctl", "--failed", "--no-legend", "--plain").splitlines())
    out["sessions"] = len(sh("who").splitlines())
    return out


def cmd_system_action(p):
    """A fixed menu of maintenance actions; nothing here takes free text."""
    action, password = p.get("action"), p.get("password", "")

    def done(code, output):
        return {"ok": code == 0, "auth": True, "output": tail(output, 12)}

    def plain(*argv, timeout=60):
        r = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
        return r.returncode, (r.stdout + r.stderr).strip()

    if action == "restart-sharing":
        return done(*plain("systemctl", "--user", "restart", "gnome-remote-desktop.service"))
    if action == "power-profile":
        profile = p.get("profile", "")
        if profile not in ("performance", "balanced", "power-saver"):
            return {"ok": False, "auth": True, "output": "invalid request"}
        return done(*plain("powerprofilesctl", "set", profile))
    if action == "docker-prune":
        code1, out1 = plain("docker", "image", "prune", "-f", timeout=120)
        code2, out2 = plain("docker", "builder", "prune", "-f", timeout=120)
        lines = [l for l in (out1 + "\n" + out2).splitlines() if "reclaimed" in l.lower()]
        return done(code1 or code2, "\n".join(lines) or out1 or out2)
    if action in ("drop-caches", "reset-failed", "suspend", "reboot", "poweroff"):
        if not sudo_check(password):
            return {"ok": False, "auth": False, "output": ""}
        if action == "drop-caches":
            return done(*sudo_run(password, ["sh", "-c", "sync; echo 3 > /proc/sys/vm/drop_caches"], timeout=60))
        if action in ("suspend", "reboot", "poweroff"):
            passwordless = sudo_passwordless()
            shell_cmd = "sleep 1; sudo -n systemctl %s" % action if passwordless else "sleep 1; sudo -S -p '' systemctl %s" % action
            try:
                proc = subprocess.Popen(
                    ["sh", "-c", shell_cmd],
                    stdin=subprocess.DEVNULL if passwordless else subprocess.PIPE,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    start_new_session=True,
                    close_fds=True,
                    env=sudo_env(),
                )
                if not passwordless and proc.stdin is not None:
                    proc.stdin.write(((password or "") + "\n").encode("utf-8"))
                    proc.stdin.flush()
                    proc.stdin.close()
                labels = {
                    "suspend": "Suspensão agendada (1s).",
                    "reboot": "Reinicialização agendada (1s).",
                    "poweroff": "Desligamento agendado (1s).",
                }
                return {"ok": True, "auth": True, "output": labels[action]}
            except Exception as e:
                return {"ok": False, "auth": True, "output": str(e)}
        plain("systemctl", "--user", "reset-failed")
        return done(*sudo_run(password, ["systemctl", "reset-failed"], timeout=30))
    return {"ok": False, "auth": True, "output": "invalid request"}


# ------------------------------------------------------------ memory and hardware

JUNK = {"", "unknown", "not specified", "none", "not provided", "to be filled by o.e.m.", "default string",
        "system product name", "system version", "system serial number", "base board serial number",
        "chassis serial number", "0", "00000000", "0000000000000000", "n/a", "not available", "no asset tag",
        "o.e.m.", "oem", "[not supported]", "na"}


def clean(value):
    """Firmware tables are full of placeholders; they become empty strings."""
    text = (value or "").strip()
    return "" if text.lower() in JUNK else text


def read_text(path):
    try:
        with open(path) as f:
            return f.read().strip()
    except Exception:
        return ""


def meminfo_kb():
    info = {}
    with open("/proc/meminfo") as f:
        for line in f:
            key, _, value = line.partition(":")
            parts = value.split()
            if parts:
                info[key.strip()] = int(parts[0])
    return info


def as_root(password, argv, timeout=30):
    """(code, output) of argv as root, or None when sudo is not available to us."""
    if os.geteuid() == 0:
        r = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout
    if not sudo_check(password):
        return None
    passwordless = sudo_passwordless()
    cmd = (["sudo", "-n"] if passwordless else ["sudo", "-S", "-p", ""]) + list(argv)
    try:
        r = subprocess.run(cmd, input=None if passwordless else (password or "") + "\n",
                           stdin=subprocess.DEVNULL if passwordless else None,
                           capture_output=True, text=True, timeout=timeout, env=sudo_env())
        return r.returncode, r.stdout
    except subprocess.TimeoutExpired:
        return 124, ""


def parse_dmi(text):
    """`dmidecode` output as a list of {"_type", "_title", key: value, "_lists": {key: [items]}}."""
    blocks, current, last = [], None, None
    for line in text.splitlines():
        if line.startswith("Handle "):
            found = re.search(r"DMI type (\d+)", line)
            current = {"_type": int(found.group(1)) if found else -1, "_title": "", "_lists": {}}
            blocks.append(current)
            last = None
            continue
        if current is None or not line.strip():
            continue
        if not line.startswith("\t"):
            current["_title"] = line.strip()
            continue
        if line.startswith("\t\t"):
            if last:
                current["_lists"].setdefault(last, []).append(line.strip())
            continue
        key, _, value = line.strip().partition(":")
        current[key.strip()] = value.strip()
        last = key.strip()
    return blocks


def size_mb(text):
    """'16 GB', '16384 MB', '512 kB' -> megabytes; None for anything else."""
    found = re.match(r"([\d.]+)\s*(kB|KB|MB|GB|TB)", text or "")
    if not found:
        return None
    return float(found.group(1)) * {"kB": 1 / 1024.0, "KB": 1 / 1024.0, "MB": 1, "GB": 1024, "TB": 1024 * 1024}[found.group(2)]


def rated_speed(part):
    """Speed printed in a module's part number (CMW32GX4M2D3600C18 -> 3600). A hint, not a fact."""
    for found in re.finditer(r"(?<!\d)(1600|1866|2133|2400|2666|2800|2933|3000|3200|3333|3466|3600|3733|3800|"
                             r"4000|4133|4266|4400|4600|4800|5200|5600|6000|6200|6400|6800|7200|7600|8000)(?!\d)",
                             part or ""):
        return int(found.group(1))
    return None


def memory_modules(blocks):
    array, modules = {}, []
    for b in blocks:
        if b["_type"] == 16 and b.get("Use", "System Memory") == "System Memory":
            array = {"maxCapacity": clean(b.get("Maximum Capacity")), "slots": int(b.get("Number Of Devices", "0") or 0),
                     "ecc": clean(b.get("Error Correction Type")), "location": clean(b.get("Location"))}
        elif b["_type"] == 17:
            size = size_mb(b.get("Size", ""))
            part = clean(b.get("Part Number"))
            modules.append({
                "locator": clean(b.get("Locator")), "bank": clean(b.get("Bank Locator")),
                "installed": bool(size), "sizeMB": size or 0,
                "type": clean(b.get("Type")), "typeDetail": clean(b.get("Type Detail")),
                "formFactor": clean(b.get("Form Factor")), "speed": clean(b.get("Speed")),
                "configuredSpeed": clean(b.get("Configured Memory Speed") or b.get("Configured Clock Speed")),
                "manufacturer": clean(b.get("Manufacturer")), "serial": clean(b.get("Serial Number")),
                "partNumber": part, "rank": clean(b.get("Rank")), "dataWidth": clean(b.get("Data Width")),
                "totalWidth": clean(b.get("Total Width")), "voltage": clean(b.get("Configured Voltage")),
                "minVoltage": clean(b.get("Minimum Voltage")), "maxVoltage": clean(b.get("Maximum Voltage")),
                "technology": clean(b.get("Memory Technology")), "assetTag": clean(b.get("Asset Tag")),
                "moduleManufacturerID": clean(b.get("Module Manufacturer ID")),
                "ratedSpeed": rated_speed(part)})
    return array, modules


def cgroup_mb(path):
    value = read_text(path + "/memory.current")
    return int(value) / 1048576.0 if value.isdigit() else None


def cmd_memory(p):
    """Live memory picture: the /proc/meminfo breakdown, swap, pressure and who holds the memory."""
    out = {"meminfo": meminfo_kb(), "time": time.time()}
    swaps = []
    try:
        with open("/proc/swaps") as f:
            for line in f.readlines()[1:]:
                name, kind, size, used, prio = line.split()[:5]
                swaps.append({"name": name, "type": kind, "sizeMB": int(size) / 1024.0,
                              "usedMB": int(used) / 1024.0, "priority": int(prio)})
    except Exception:
        pass
    out["swaps"] = swaps
    pressure = {}
    for line in read_text("/proc/pressure/memory").splitlines():
        kind, *fields = line.split()
        for field in fields:
            key, _, value = field.partition("=")
            if key.startswith("avg"):
                pressure[kind + key[3:]] = float(value)
    out["pressure"] = pressure
    vmstat = {}
    for line in read_text("/proc/vmstat").splitlines():
        key, _, value = line.partition(" ")
        if key in ("pgmajfault", "pswpin", "pswpout", "oom_kill", "pgfault"):
            vmstat[key] = int(value)
    out["vmstat"] = vmstat
    out["tunables"] = {name: read_text("/proc/sys/vm/" + name) for name in
                       ("swappiness", "vfs_cache_pressure", "overcommit_memory", "min_free_kbytes", "dirty_ratio")}
    edac = {"ce": 0, "ue": 0, "controllers": 0}
    for mc in glob.glob("/sys/devices/system/edac/mc/mc*"):
        edac["controllers"] += 1
        for key, name in (("ce", "ce_count"), ("ue", "ue_count")):
            value = read_text(mc + "/" + name)
            edac[key] += int(value) if value.isdigit() else 0
    out["edac"] = edac

    rows = []
    for line in sh("ps", "-eo", "pid,user:20,rss,pmem,comm,args", "--sort=-rss", "--no-headers").splitlines()[:int(p.get("limit", 14))]:
        parts = line.split(None, 5)
        if len(parts) < 5:
            continue
        pid = int(parts[0])
        swap = 0.0
        for status in read_text("/proc/%d/status" % pid).splitlines():
            if status.startswith("VmSwap:"):
                swap = int(status.split()[1]) / 1024.0
        rows.append({"pid": pid, "user": parts[1], "rssMB": int(parts[2]) / 1024.0, "percent": float(parts[3]),
                     "name": parts[4], "command": parts[5] if len(parts) > 5 else parts[4], "swapMB": swap})
    out["processes"] = rows

    # Cgroups: what each systemd slice and each container holds, read straight from the kernel.
    root = "/sys/fs/cgroup"
    groups = []
    for slice_ in ("system.slice", "user.slice", "init.scope", "machine.slice"):
        value = cgroup_mb(root + "/" + slice_)
        if value is not None:
            groups.append({"name": slice_, "kind": "slice", "memMB": value})
    units = []
    for path in glob.glob(root + "/system.slice/*.service"):
        value = cgroup_mb(path)
        if value and value >= 16:
            units.append({"name": os.path.basename(path)[:-8], "kind": "service", "memMB": value})
    for path in glob.glob(root + "/user.slice/user-%d.slice/user@%d.service/*/*.service" % (uid, uid)) + \
            glob.glob(root + "/user.slice/user-%d.slice/user@%d.service/*.service" % (uid, uid)):
        value = cgroup_mb(path)
        if value and value >= 16:
            units.append({"name": os.path.basename(path)[:-8], "kind": "user", "memMB": value})
    groups += sorted(units, key=lambda g: -g["memMB"])[:12]
    out["groups"] = groups
    containers = []
    try:
        listing = subprocess.run(["docker", "ps", "--no-trunc", "--format", "{{.ID}} {{.Names}}"],
                                 capture_output=True, text=True, timeout=4).stdout
        for line in listing.splitlines():
            cid, _, name = line.partition(" ")
            for path in (root + "/system.slice/docker-%s.scope" % cid, root + "/docker/" + cid):
                value = cgroup_mb(path)
                if value is not None:
                    limit = read_text(path + "/memory.max")
                    containers.append({"name": name, "memMB": value,
                                       "limitMB": int(limit) / 1048576.0 if limit.isdigit() else None})
                    break
    except Exception:
        pass
    out["containers"] = sorted(containers, key=lambda c: -c["memMB"])
    return out


HARDWARE_TOOLS = [
    ("dmidecode", "dmidecode", "dmidecode", "Pentes de memória por slot, BIOS, placa-mãe e números de série"),
    ("lshw", "lshw", "lshw", "Inventário completo do hardware"),
    ("lspci", "pciutils", "lspci", "Placas e controladoras PCI"),
    ("lsusb", "usbutils", "lsusb", "Dispositivos USB"),
    ("smartctl", "smartmontools", "smartctl", "Saúde, temperatura e horas de uso dos discos"),
    ("nvme", "nvme-cli", "nvme", "Detalhes dos SSDs NVMe"),
    ("sensors", "lm-sensors", "sensors", "Detecta chips de ventoinhas e tensões da placa-mãe (sensors-detect)"),
]


def tool_states():
    packages = [t[1] for t in HARDWARE_TOOLS]
    policy = {}
    current = None
    for line in sh("apt-cache", "policy", *packages, timeout=20).splitlines():
        if line and not line.startswith(" "):
            current = line.rstrip(":")
            policy[current] = {}
        elif current and line.strip().startswith(("Installed:", "Candidate:")):
            key, _, value = line.strip().partition(":")
            value = value.strip()
            policy[current][key] = "" if value == "(none)" else value
    result = []
    for tool_id, package, binary, purpose in HARDWARE_TOOLS:
        state = policy.get(package, {})
        installed = state.get("Installed", "")
        candidate = state.get("Candidate", "")
        present = bool(shutil.which(binary) or shutil.which("/usr/sbin/" + binary))
        result.append({"id": tool_id, "package": package, "purpose": purpose, "installed": present or bool(installed),
                       "version": installed, "candidate": candidate,
                       "upgradable": bool(installed and candidate and installed != candidate)})
    return result


def cmd_tool_install(p):
    """Installs or upgrades hardware tools from the fixed list above; nothing else can be named."""
    password = p.get("password", "")
    allowed = {t[1] for t in HARDWARE_TOOLS}
    packages = [x for x in p.get("packages", []) if x in allowed]
    if not packages:
        return {"ok": False, "auth": True, "output": "invalid request"}
    if not sudo_check(password):
        return {"ok": False, "auth": False, "output": ""}
    env = {"DEBIAN_FRONTEND": "noninteractive"}
    sudo_run(password, ["apt-get", "update", "-q"], timeout=300, extra_env=env)
    # `install` also upgrades a package that is already there to the candidate version.
    code, output = sudo_run(password, ["apt-get", "install", "-y", "-q"] + packages, timeout=600, extra_env=env)
    return {"ok": code == 0, "auth": True, "output": tail(output, 12)}


def human_bytes(n):
    n = float(n or 0)
    for unit in ("B", "KB", "MB", "GB", "TB", "PB"):
        if n < 1000 or unit == "PB":
            return ("%.0f %s" if unit in ("B", "KB") or n >= 100 else "%.1f %s") % (n, unit)
        n /= 1000.0


def rows_of(pairs):
    return [[k, str(v)] for k, v in pairs if v not in (None, "", [])]


def cmd_hardware(p):
    """Everything about the machine itself, as titled sections of label/value rows the app can show and copy.
    Firmware tables need root: with sudo available they come in, otherwise the rest still does."""
    password = p.get("password", "")
    out = {"sections": [], "tools": [], "dimms": [], "memoryArray": None, "sensors": [], "cpuFrequencies": [],
           "summary": {}, "root": False}
    dmi = None
    if shutil.which("dmidecode") or os.path.exists("/usr/sbin/dmidecode"):
        result = as_root(password, ["dmidecode"], timeout=30)
        if result is None:
            out["auth"] = False
        elif result[0] == 0:
            dmi = parse_dmi(result[1])
            out["root"] = True
    out.setdefault("auth", True)
    summary = out["summary"]

    def first(kind):
        return next((b for b in (dmi or []) if b["_type"] == kind), {})

    def dmi_id(name):
        return clean(read_text("/sys/class/dmi/id/" + name))

    # System, board, firmware, chassis, operating system
    def system():
        sysb, board, bios, chassis = first(1), first(2), first(0), first(3)
        groups = []
        vendor = clean(sysb.get("Manufacturer")) or dmi_id("sys_vendor")
        product = clean(sysb.get("Product Name")) or dmi_id("product_name")
        groups.append({"title": "Sistema", "icon": "desktopcomputer", "rows": rows_of([
            ("Fabricante", vendor), ("Produto", product),
            ("Versão", clean(sysb.get("Version")) or dmi_id("product_version")),
            ("Família", clean(sysb.get("Family")) or dmi_id("product_family")),
            ("SKU", clean(sysb.get("SKU Number")) or dmi_id("product_sku")),
            ("Número de série", clean(sysb.get("Serial Number"))), ("UUID", clean(sysb.get("UUID"))),
            ("Evento de ativação", clean(sysb.get("Wake-up Type")))])})
        board_vendor = clean(board.get("Manufacturer")) or dmi_id("board_vendor")
        board_name = clean(board.get("Product Name")) or dmi_id("board_name")
        out["biosVersion"] = clean(bios.get("Version")) or dmi_id("bios_version")
        out["sataPorts"] = sum(1 for b in (dmi or []) if b["_type"] == 8 and b.get("Port Type") == "SATA")
        slots = [b for b in (dmi or []) if b["_type"] == 9]
        out["pcieSlots"] = [{"name": clean(b.get("Designation")), "type": clean(b.get("Type")),
                             "inUse": b.get("Current Usage") == "In Use", "bus": clean(b.get("Bus Address"))} for b in slots]
        groups.append({"title": "Placa-mãe", "icon": "cpu", "rows": rows_of([
            ("Marca", brand_of(board_vendor)), ("Fabricante", board_vendor), ("Modelo", board_name),
            ("Chipset", (re.search(r"\b([ABHXZQW]\d{3}[A-Z]?)\b", board_name) or [None, ""])[1]),
            ("Slots de expansão", ", ".join("%s (%s, %s)" % (x["name"], x["type"], "em uso" if x["inUse"] else "livre") for x in out["pcieSlots"])),
            ("Portas SATA", out["sataPorts"] or ""),
            ("Revisão", clean(board.get("Version")) or dmi_id("board_version")),
            ("Número de série", clean(board.get("Serial Number"))), ("Etiqueta", clean(board.get("Asset Tag"))),
            ("Recursos", ", ".join(board.get("_lists", {}).get("Features", [])))])})
        groups.append({"title": "BIOS / UEFI", "icon": "memorychip", "rows": rows_of([
            ("Fornecedor", clean(bios.get("Vendor")) or dmi_id("bios_vendor")),
            ("Versão", clean(bios.get("Version")) or dmi_id("bios_version")),
            ("Data", clean(bios.get("Release Date")) or dmi_id("bios_date")),
            ("Revisão", clean(bios.get("BIOS Revision")) or dmi_id("bios_release")),
            ("Firmware", clean(bios.get("Firmware Revision"))), ("Tamanho da ROM", clean(bios.get("ROM Size"))),
            ("Modo de boot", "UEFI" if os.path.isdir("/sys/firmware/efi") else "Legado (BIOS)"),
            ("Secure Boot", secure_boot())])})
        chassis_rows = rows_of([("Fabricante", clean(chassis.get("Manufacturer")) or dmi_id("chassis_vendor")),
                                ("Tipo", clean(chassis.get("Type"))), ("Número de série", clean(chassis.get("Serial Number"))),
                                ("Estado da fonte", clean(chassis.get("Power Supply State"))),
                                ("Estado térmico", clean(chassis.get("Thermal State")))])
        if chassis_rows:
            groups.append({"title": "Gabinete", "icon": "shippingbox", "rows": chassis_rows})
        os_name = ""
        for line in read_text("/etc/os-release").splitlines():
            if line.startswith("PRETTY_NAME="):
                os_name = line.split("=", 1)[1].strip('"')
        virt = sh("systemd-detect-virt") or "none"
        groups.append({"title": "Sistema operacional", "icon": "terminal", "rows": rows_of([
            ("Distribuição", os_name), ("Kernel", os.uname().release), ("Arquitetura", os.uname().machine),
            ("Hostname", os.uname().nodename), ("Ligado há", fmt_uptime(uptime_seconds())),
            ("Virtualização", "nenhuma (máquina física)" if virt == "none" else virt),
            ("Fuso horário", sh("timedatectl", "show", "-p", "Timezone", "--value")),
            ("Init", read_text("/proc/1/comm"))])})
        summary.update({"vendor": vendor, "product": product, "board": " ".join(x for x in (board_vendor, board_name) if x),
                        "os": os_name, "kernel": os.uname().release, "hostname": os.uname().nodename})
        out["sections"].append({"id": "system", "title": "Sistema", "icon": "desktopcomputer",
                                "summary": " ".join(x for x in (board_vendor, board_name) if x) or product, "groups": groups})

    def cpu():
        info = {}
        try:
            for item in json.loads(sh("lscpu", "-J", timeout=10))["lscpu"]:
                info[item["field"].rstrip(":")] = item.get("data") or ""
        except Exception:
            pass
        proc = first(4)
        threads = os.cpu_count() or 0
        cores = int(info.get("Core(s) per socket", "0") or 0) * int(info.get("Socket(s)", "1") or 1)
        flags = set(info.get("Flags", "").split())
        notable = [name for flag, name in (("svm", "AMD-V"), ("vmx", "VT-x"), ("avx", "AVX"), ("avx2", "AVX2"),
                                           ("avx512f", "AVX-512"), ("aes", "AES-NI"), ("sha_ni", "SHA"), ("fma", "FMA3"),
                                           ("sse4_2", "SSE4.2"), ("bmi2", "BMI2")) if flag in flags]
        microcode = ""
        for line in read_text("/proc/cpuinfo").splitlines():
            if line.startswith("microcode"):
                microcode = line.split(":", 1)[1].strip()
                break
        socket = clean(proc.get("Socket Designation"))
        upgrade = clean(proc.get("Upgrade")).replace("Socket ", "")
        out["socket"] = socket if socket in CPU_UPGRADES else (upgrade or socket)
        groups = [{"title": info.get("Model name", "Processador"), "icon": "cpu", "badges": notable, "rows": rows_of([
            ("Marca", brand_of(info.get("Model name", ""))),
            ("Fabricante", clean(proc.get("Manufacturer")) or info.get("Vendor ID")),
            ("Soquete", clean(proc.get("Socket Designation"))), ("Arquitetura", info.get("Architecture")),
            ("Núcleos", cores or None), ("Threads", threads), ("Threads por núcleo", info.get("Thread(s) per core")),
            ("Soquetes", info.get("Socket(s)")),
            ("Frequência máxima", "%.0f MHz" % float(info["CPU max MHz"]) if info.get("CPU max MHz") else ""),
            ("Frequência mínima", "%.0f MHz" % float(info["CPU min MHz"]) if info.get("CPU min MHz") else ""),
            ("Clock externo", clean(proc.get("External Clock"))), ("Boost", info.get("Frequency boost")),
            ("Família / modelo / stepping", "/".join(x for x in (info.get("CPU family"), info.get("Model"), info.get("Stepping")) if x)),
            ("Microcódigo", microcode), ("Virtualização", info.get("Virtualization")),
            ("Endereçamento", info.get("Address sizes")), ("BogoMIPS", info.get("BogoMIPS")),
            ("Driver de frequência", read_text("/sys/devices/system/cpu/cpu0/cpufreq/scaling_driver")),
            ("Governador", read_text("/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor")),
            ("Tensão", clean(proc.get("Voltage"))), ("Instruções", "%d flags" % len(flags) if flags else "")])}]
        caches = []
        try:
            for c in json.loads(sh("lscpu", "-J", "-C", timeout=10))["caches"]:
                caches.append([c["name"], "%s por núcleo · %s no total · %s vias" % (c.get("one-size"), c.get("all-size"), c.get("ways"))])
        except Exception:
            pass
        if caches:
            groups.append({"title": "Cache", "icon": "square.stack.3d.down.right", "rows": caches})
        vulns = []
        for path in sorted(glob.glob("/sys/devices/system/cpu/vulnerabilities/*")):
            vulns.append([os.path.basename(path), read_text(path)])
        if vulns:
            groups.append({"title": "Mitigações de vulnerabilidades", "icon": "shield.lefthalf.filled", "rows": vulns, "collapsed": True})
        freqs = []
        for i in range(threads):
            value = read_text("/sys/devices/system/cpu/cpu%d/cpufreq/scaling_cur_freq" % i)
            if value.isdigit():
                freqs.append(int(value) / 1000.0)
        out["cpuFrequencies"] = freqs
        out["cpuMaxMHz"] = float(info["CPU max MHz"]) if info.get("CPU max MHz") else None
        summary.update({"cpu": info.get("Model name", ""), "cores": cores, "threads": threads})
        out["sections"].append({"id": "cpu", "title": "Processador", "icon": "cpu",
                                "summary": "%d núcleos · %d threads" % (cores, threads), "groups": groups})

    def memory():
        total = meminfo_kb().get("MemTotal", 0) / 1024.0
        array, modules = memory_modules(dmi or [])
        for m in modules:
            if m["installed"]:
                brand, series, kit = memory_brand(m)
                m.update({"brand": brand, "series": series, "kit": kit or None,
                          "configuredMTs": int((re.match(r"\d+", m["configuredSpeed"] or "") or [0])[0])})
        out["dimms"], out["memoryArray"] = modules, array or None
        installed = [m for m in modules if m["installed"]]
        groups = []
        if array:
            groups.append({"title": "Controlador de memória", "icon": "memorychip", "rows": rows_of([
                ("Capacidade máxima", array.get("maxCapacity")), ("Slots", array.get("slots")),
                ("Slots ocupados", len(installed)), ("Correção de erros (ECC)", array.get("ecc") or "nenhuma"),
                ("Local", array.get("location"))])})
        for m in modules:
            title = " · ".join(x for x in (m["bank"], m["locator"]) if x) or "Slot"
            if not m["installed"]:
                groups.append({"title": title, "subtitle": "vazio", "icon": "rectangle.dashed", "rows": []})
                continue
            groups.append({"title": title, "subtitle": "%.0f GB %s" % (m["sizeMB"] / 1024, m["type"]), "icon": "memorychip.fill",
                           "rows": rows_of([("Marca", m.get("brand")), ("Linha", m.get("series")),
                                            ("Kit", "%d×%d GB DDR%s-%d CL%d" % (m["kit"]["modules"], m["kit"]["totalGB"] // max(m["kit"]["modules"], 1),
                                                                               m["kit"].get("ddr", "?"), m["kit"]["speed"], m["kit"]["cl"]) if m.get("kit") else ""),
                                            ("Tamanho", "%.0f GB" % (m["sizeMB"] / 1024)), ("Tipo", m["type"]),
                                            ("Detalhe", m["typeDetail"]), ("Formato", m["formFactor"]),
                                            ("Velocidade máxima informada", m["speed"]),
                                            ("Velocidade configurada", m["configuredSpeed"]),
                                            ("Velocidade do part number", "%d MT/s" % m["ratedSpeed"] if m["ratedSpeed"] else ""),
                                            ("Fabricante", m["manufacturer"]), ("ID do fabricante", m["moduleManufacturerID"]),
                                            ("Part number", m["partNumber"]), ("Número de série", m["serial"]),
                                            ("Rank", m["rank"]), ("Largura de dados", m["dataWidth"]),
                                            ("Largura total", m["totalWidth"]), ("Tensão configurada", m["voltage"]),
                                            ("Tensão mín/máx", " / ".join(x for x in (m["minVoltage"], m["maxVoltage"]) if x)),
                                            ("Tecnologia", m["technology"])])})
        if not modules:
            groups.append({"title": "Memória", "icon": "memorychip", "rows": rows_of([("Total visível ao sistema", "%.1f GB" % (total / 1024))])})
        summary.update({"memoryGB": round(total / 1024, 1),
                        "memoryType": installed[0]["type"] if installed else "",
                        "memorySticks": len(installed), "memorySlots": len(modules)})
        out["sections"].append({"id": "memory", "title": "Memória", "icon": "memorychip",
                                "summary": "%.0f GB" % (total / 1024) + (" · %d de %d slots" % (len(installed), len(modules)) if modules else ""),
                                "groups": groups})

    def gpus():
        groups, names = [], []
        if shutil.which("nvidia-smi"):
            fields = ["name", "driver_version", "vbios_version", "pci.bus_id", "memory.total", "power.limit", "power.max_limit",
                      "pcie.link.gen.current", "pcie.link.gen.max", "pcie.link.width.current", "pcie.link.width.max",
                      "clocks.max.graphics", "clocks.max.memory", "temperature.gpu", "fan.speed", "uuid", "compute_cap"]
            text = sh("nvidia-smi", "--query-gpu=" + ",".join(fields), "--format=csv,noheader", timeout=10)
            if not text:
                fields.remove("compute_cap")
                text = sh("nvidia-smi", "--query-gpu=" + ",".join(fields), "--format=csv,noheader", timeout=10)
            for line in text.splitlines():
                v = dict(zip(fields, [x.strip() for x in line.split(",")]))
                names.append(v.get("name", "").replace("NVIDIA ", ""))
                bus = (v.get("pci.bus_id") or "").lower()[-12:]
                dev = next((d for d in pci_devices() if d["slot"].lower().endswith(bus)), {}) if bus else {}
                partner = brand_of(dev.get("subvendor", ""))
                slot = next((x for x in out.get("pcieSlots", []) if x["inUse"] and "x16" in x["type"]), {})
                free = [x for x in out.get("pcieSlots", []) if not x["inUse"]]
                out.setdefault("gpuInfo", {"name": v.get("name", ""), "chipVendor": "NVIDIA", "boardVendor": partner,
                                           "chip": dev.get("device", ""), "vram": v.get("memory.total", ""),
                                           "link": "PCIe Gen %s x%s (máx. Gen %s x%s)" % (v.get("pcie.link.gen.current"), v.get("pcie.link.width.current"),
                                                                                       v.get("pcie.link.gen.max"), v.get("pcie.link.width.max")),
                                           "genMax": int(v.get("pcie.link.gen.max") or 0) if (v.get("pcie.link.gen.max") or "").isdigit() else 0,
                                           "slotMax": slot.get("type", ""), "power": v.get("power.limit", ""),
                                           "freeSlots": ", ".join("%s (%s)" % (x["name"], x["type"]) for x in free) or "nenhum"})
                groups.append({"title": v.get("name", "GPU"), "icon": "display", "rows": rows_of([
                    ("Marca do chip", "NVIDIA"), ("Fabricante da placa", partner),
                    ("Chip", dev.get("device", "")), ("Subsistema", dev.get("subdevice", "")),
                    ("Driver NVIDIA", v.get("driver_version")), ("VBIOS", v.get("vbios_version")),
                    ("VRAM", v.get("memory.total")), ("Compute capability", v.get("compute_cap")),
                    ("Barramento PCI", v.get("pci.bus_id")),
                    ("PCIe atual", "Gen %s x%s" % (v.get("pcie.link.gen.current"), v.get("pcie.link.width.current"))),
                    ("PCIe máximo", "Gen %s x%s" % (v.get("pcie.link.gen.max"), v.get("pcie.link.width.max"))),
                    ("Clock máximo (GPU)", v.get("clocks.max.graphics")), ("Clock máximo (memória)", v.get("clocks.max.memory")),
                    ("Limite de energia", v.get("power.limit")), ("Limite máximo de energia", v.get("power.max_limit")),
                    ("Temperatura", (v.get("temperature.gpu") or "") + " °C" if v.get("temperature.gpu") else ""),
                    ("Ventoinha", v.get("fan.speed")), ("UUID", v.get("uuid"))])})
        for dev in pci_devices():
            if dev["class"].startswith(("VGA", "3D", "Display")) and not (names and "NVIDIA" in dev["vendor"]):
                names.append(dev["device"])
                out.setdefault("gpuInfo", {"name": dev["device"], "chipVendor": brand_of(dev["vendor"]),
                                           "boardVendor": brand_of(dev["subvendor"]), "vram": "", "link": "", "genMax": 0,
                                           "slotMax": "", "power": "", "freeSlots": ""})
                groups.append({"title": dev["device"], "icon": "display", "rows": rows_of([
                    ("Marca do chip", brand_of(dev["vendor"])), ("Fabricante da placa", brand_of(dev["subvendor"])),
                    ("Fabricante", dev["vendor"]), ("Classe", dev["class"]), ("Barramento PCI", dev["slot"]),
                    ("Driver", dev["driver"]), ("Subsistema", " ".join(x for x in (dev["subvendor"], dev["subdevice"]) if x))])})
        summary["gpu"] = names[0] if names else ""
        if groups:
            out["sections"].append({"id": "gpu", "title": "Gráficos", "icon": "display", "summary": ", ".join(names), "groups": groups})

    def storage():
        groups, total = [], 0
        try:
            data = json.loads(sh("lsblk", "-J", "-b", "-o", "NAME,MODEL,SERIAL,SIZE,ROTA,TRAN,TYPE,VENDOR,REV,WWN,PTTYPE,"
                                 "FSTYPE,MOUNTPOINT,LABEL,PHY-SEC,LOG-SEC", timeout=10))["blockdevices"]
        except Exception:
            data = []
        for disk in data:
            if disk.get("type") != "disk" or disk["name"].startswith(("zram", "ram", "loop")):
                continue
            total += int(disk.get("size") or 0)
            kind = "NVMe" if disk["name"].startswith("nvme") else ("HDD" if disk.get("rota") else "SSD")
            model = (disk.get("model") or "").strip()
            brand = brand_of(model)

            def mounts(node):
                return [node.get("mountpoint")] + [x for c in node.get("children") or [] for x in mounts(c)]
            out.setdefault("diskInfo", []).append({"name": disk["name"], "model": model, "brand": brand, "kind": kind,
                                                  "tran": (disk.get("tran") or "").lower(), "size": human_bytes(disk.get("size")),
                                                  "root": "/" in mounts(disk)})
            parts = []
            for child in disk.get("children") or []:
                parts.append("%s %s%s%s" % (child["name"], human_bytes(child.get("size")),
                                             " · " + child["fstype"] if child.get("fstype") else "",
                                             " → " + child["mountpoint"] if child.get("mountpoint") else ""))
            rows = [("Marca", brand), ("Modelo", model), ("Fabricante", clean((disk.get("vendor") or "").replace("ATA", "")) ),
                    ("Tipo", kind), ("Capacidade", human_bytes(disk.get("size"))), ("Interface", (disk.get("tran") or "").upper()),
                    ("Número de série", disk.get("serial")), ("Firmware", disk.get("rev")), ("WWN", disk.get("wwn")),
                    ("Tabela de partições", (disk.get("pttype") or "").upper()),
                    ("Setor físico / lógico", "%s / %s B" % (disk.get("phy-sec"), disk.get("log-sec")))]
            rows += smart_rows(disk["name"], password)
            groups.append({"title": "/dev/" + disk["name"], "subtitle": "%s · %s" % (kind, human_bytes(disk.get("size"))),
                           "icon": "internaldrive", "rows": rows_of(rows) + [["Partição", x] for x in parts]})
        summary["storage"] = human_bytes(total)
        summary["disks"] = len(groups)
        out["sections"].append({"id": "storage", "title": "Armazenamento", "icon": "internaldrive",
                                "summary": "%d disco(s) · %s" % (len(groups), human_bytes(total)), "groups": groups})

    def network():
        addrs = {}
        try:
            for item in json.loads(sh("ip", "-j", "addr", timeout=6)):
                addrs[item["ifname"]] = ["%s/%s" % (a["local"], a["prefixlen"]) for a in item.get("addr_info", [])
                                         if a.get("scope") == "global"]
        except Exception:
            pass
        pci = {d["slot"]: d for d in pci_devices()}
        groups, virtual = [], []
        for path in sorted(glob.glob("/sys/class/net/*")):
            name = os.path.basename(path)
            physical = os.path.exists(path + "/device")
            if name == "lo" or (not physical and not addrs.get(name)):
                continue
            if not physical:
                virtual.append([name, ", ".join(addrs.get(name, [])) + " · " + read_text(path + "/operstate")])
                continue
            slot = os.path.basename(os.path.realpath(path + "/device")) if physical else ""
            dev = pci.get(slot, {})
            wireless = os.path.isdir(path + "/wireless")
            speed = read_text(path + "/speed")
            text = (dev.get("device") or "")
            out.setdefault("nicInfo", []).append({"name": name, "brand": brand_of(dev.get("vendor", "")), "model": text,
                                                 "fast": not wireless and ((speed.isdigit() and int(speed) > 1000) or bool(re.search(r"2\.5G|5G|10G|2500|I22[56]|RTL8125|AQC", text)))})
            groups.append({"title": name, "subtitle": dev.get("device") or ("Wi-Fi" if wireless else ("física" if physical else "virtual")),
                           "icon": "wifi" if wireless else ("cable.connector" if physical else "point.3.connected.trianglepath.dotted"),
                           "rows": rows_of([("Marca", brand_of(dev.get("vendor", ""))), ("Placa", dev.get("device")), ("Fabricante", dev.get("vendor")),
                                            ("Fabricante da placa", dev.get("subvendor")),
                                            ("MAC", read_text(path + "/address")), ("Estado", read_text(path + "/operstate")),
                                            ("Velocidade", speed + " Mb/s" if speed.lstrip("-").isdigit() and int(speed) > 0 else ""),
                                            ("Duplex", read_text(path + "/duplex")), ("MTU", read_text(path + "/mtu")),
                                            ("Driver", os.path.basename(os.path.realpath(path + "/device/driver")) if physical else ""),
                                            ("Barramento", slot), ("Endereços", ", ".join(addrs.get(name, [])))])})
        physical_count = len(groups)
        if virtual:
            groups.append({"title": "Interfaces virtuais", "subtitle": "%d com endereço" % len(virtual),
                           "icon": "point.3.connected.trianglepath.dotted", "rows": virtual, "collapsed": True})
        out["sections"].append({"id": "network", "title": "Rede", "icon": "network",
                                "summary": "%d física(s) · %d virtual(is)" % (physical_count, len(virtual)), "groups": groups})

    def sensors():
        readings = []
        for hw in sorted(glob.glob("/sys/class/hwmon/hwmon*")):
            chip = read_text(hw + "/name")
            for path in sorted(glob.glob(hw + "/temp*_input")):
                value = read_text(path)
                if not value.lstrip("-").isdigit():
                    continue
                base = path[:-6]
                crit = read_text(base + "_crit")
                readings.append({"chip": chip, "label": read_text(base + "_label") or os.path.basename(base),
                                 "kind": "temp", "value": int(value) / 1000.0,
                                 "critical": int(crit) / 1000.0 if crit.isdigit() and int(crit) < 200000 else None})
            for path in sorted(glob.glob(hw + "/fan*_input")):
                value = read_text(path)
                if value.isdigit():
                    readings.append({"chip": chip, "label": read_text(path[:-6] + "_label") or os.path.basename(path[:-6]),
                                     "kind": "fan", "value": float(value), "critical": None})
        if shutil.which("nvidia-smi"):
            temp = sh("nvidia-smi", "--query-gpu=temperature.gpu,fan.speed,power.draw", "--format=csv,noheader,nounits")
            parts = [x.strip() for x in temp.split(",")] if temp else []
            if parts and parts[0].isdigit():
                readings.append({"chip": "nvidia", "label": "GPU", "kind": "temp", "value": float(parts[0]), "critical": 93.0})
            if len(parts) > 1 and parts[1].isdigit():
                readings.append({"chip": "nvidia", "label": "Ventoinha GPU", "kind": "percent", "value": float(parts[1]), "critical": None})
            if len(parts) > 2:
                try:
                    readings.append({"chip": "nvidia", "label": "Consumo GPU", "kind": "watts", "value": float(parts[2]), "critical": None})
                except ValueError:
                    pass
        out["sensors"] = readings
        unit = {"temp": " °C", "fan": " RPM", "percent": " %", "watts": " W"}
        out["sections"].append({"id": "sensors", "title": "Sensores", "icon": "thermometer.medium",
                                "summary": "%d leituras" % len(readings),
                                "groups": [{"title": chip, "icon": "thermometer.medium",
                                            "rows": [["%s" % r["label"], ("%.1f" % r["value"]).rstrip("0").rstrip(".") + unit[r["kind"]]]
                                                     for r in readings if r["chip"] == chip]}
                                           for chip in dict.fromkeys(r["chip"] for r in readings)]})

    def buses():
        devices = pci_devices()
        groups = {}
        for dev in devices:
            groups.setdefault(dev["class"], []).append([dev["slot"], "%s — %s%s" % (dev["vendor"], dev["device"],
                                                                                   " [%s]" % dev["driver"] if dev["driver"] else "")])
        out["sections"].append({"id": "pci", "title": "PCI", "icon": "rectangle.connected.to.line.below",
                                "summary": "%d dispositivos" % len(devices),
                                "groups": [{"title": k, "icon": "rectangle.connected.to.line.below", "rows": v} for k, v in sorted(groups.items())]})
        usb = []
        for line in sh("lsusb", timeout=8).splitlines():
            found = re.match(r"Bus (\d+) Device (\d+): ID (\S+)\s*(.*)", line)
            if found and "root hub" not in found.group(4):
                usb.append(["Bus %s · %s" % (found.group(1), found.group(3)), found.group(4) or "dispositivo"])
        out["sections"].append({"id": "usb", "title": "USB", "icon": "cable.connector.horizontal",
                                "summary": "%d dispositivos" % len(usb),
                                "groups": [{"title": "Dispositivos conectados", "icon": "cable.connector.horizontal", "rows": usb}]})

    for fn in (system, cpu, memory, gpus, storage, network, sensors, buses):
        try:
            fn()
        except Exception as e:
            out.setdefault("errors", []).append("%s: %s" % (fn.__name__, e))
    try:
        out["upgrades"] = upgrade_advice(out)
    except Exception as e:
        out.setdefault("errors", []).append("upgrades: %s" % e)
    try:
        out["tools"] = tool_states()
    except Exception:
        pass
    return out


_pci_cache = None


def pci_devices():
    global _pci_cache
    if _pci_cache is not None:
        return _pci_cache
    devices = []
    text = sh("lspci", "-vmm", "-D", "-k", timeout=8)
    for block in text.split("\n\n"):
        kv = {}
        for line in block.splitlines():
            key, _, value = line.partition(":")
            kv[key.strip()] = value.strip()
        if "Slot" in kv:
            devices.append({"slot": kv["Slot"], "class": kv.get("Class", ""), "vendor": kv.get("Vendor", ""),
                            "device": kv.get("Device", ""), "subvendor": kv.get("SVendor", ""),
                            "subdevice": kv.get("SDevice", ""), "driver": kv.get("Driver", ""), "rev": kv.get("Rev", "")})
    _pci_cache = devices
    return devices


def secure_boot():
    for path in glob.glob("/sys/firmware/efi/efivars/SecureBoot-*"):
        try:
            with open(path, "rb") as f:
                data = f.read()
            return "ativo" if data and data[-1] == 1 else "desligado"
        except Exception:
            return ""
    return ""


def fmt_uptime(seconds):
    days, rest = divmod(int(seconds), 86400)
    hours, rest = divmod(rest, 3600)
    return ("%dd " % days if days else "") + "%dh %02dmin" % (hours, rest // 60)


def smart_rows(name, password):
    if not shutil.which("smartctl") and not os.path.exists("/usr/sbin/smartctl"):
        return []
    result = as_root(password, ["smartctl", "-j", "-a", "/dev/" + name], timeout=20)
    if not result:
        return []
    try:
        data = json.loads(result[1])
    except Exception:
        return []
    rows = []
    status = data.get("smart_status", {})
    if "passed" in status:
        rows.append(("Saúde SMART", "aprovado" if status["passed"] else "FALHOU"))
    if data.get("temperature", {}).get("current") is not None:
        rows.append(("Temperatura", "%s °C" % data["temperature"]["current"]))
    if data.get("power_on_time", {}).get("hours") is not None:
        hours = data["power_on_time"]["hours"]
        rows.append(("Horas ligado", "%d h (%.1f anos)" % (hours, hours / 8766.0)))
    if data.get("power_cycle_count") is not None:
        rows.append(("Ciclos de energia", data["power_cycle_count"]))
    nvme = data.get("nvme_smart_health_information_log") or {}
    if nvme:
        if "percentage_used" in nvme:
            rows.append(("Desgaste", "%d%%" % nvme["percentage_used"]))
        if "available_spare" in nvme:
            rows.append(("Reserva disponível", "%d%%" % nvme["available_spare"]))
        if "data_units_written" in nvme:
            rows.append(("Dados gravados", human_bytes(nvme["data_units_written"] * 512000)))
        if "data_units_read" in nvme:
            rows.append(("Dados lidos", human_bytes(nvme["data_units_read"] * 512000)))
        if "media_errors" in nvme:
            rows.append(("Erros de mídia", nvme["media_errors"]))
        if "unsafe_shutdowns" in nvme:
            rows.append(("Desligamentos inseguros", nvme["unsafe_shutdowns"]))
    for attr in (data.get("ata_smart_attributes") or {}).get("table", []):
        if attr.get("id") in (5, 187, 197, 198, 231, 241):
            rows.append((attr.get("name", "").replace("_", " "), attr.get("raw", {}).get("string", "")))
    return rows


# ------------------------------------------------------------ memory: actions and explorer

def cmd_memory_action(p):
    """Fixed ways of giving memory back: drop caches, compact, empty swap. Nothing here takes free text."""
    password, action = p.get("password", ""), p.get("action")
    if action not in ("drop-pagecache", "drop-slab", "drop-all", "compact", "swap-reset", "full-clean"):
        return {"ok": False, "auth": True, "output": "invalid request"}
    if not sudo_check(password):
        return {"ok": False, "auth": False, "output": ""}
    before = meminfo_kb().get("MemAvailable", 0)
    steps = []
    if action == "swap-reset" or action == "full-clean":
        info = meminfo_kb()
        swap_used = info.get("SwapTotal", 0) - info.get("SwapFree", 0)
        if swap_used > 0 and info.get("MemAvailable", 0) < swap_used * 1.25 + 262144:
            if action == "swap-reset":
                return {"ok": False, "auth": True,
                        "output": "Sem RAM livre para trazer %.1f GB da swap de volta com folga." % (swap_used / 1048576.0)}
            steps.append("swap mantida (pouca RAM livre)")
        else:
            code, out = sudo_run(password, ["sh", "-c", "swapoff -a && swapon -a"], timeout=600)
            steps.append("swap esvaziada" if code == 0 else "swap: " + tail(out, 2))
    levels = {"drop-pagecache": "1", "drop-slab": "2", "drop-all": "3", "full-clean": "3"}
    if action in levels:
        code, out = sudo_run(password, ["sh", "-c", "sync; echo %s > /proc/sys/vm/drop_caches" % levels[action]], timeout=120)
        steps.append("cache liberado" if code == 0 else "cache: " + tail(out, 2))
    if action in ("compact", "full-clean"):
        code, out = sudo_run(password, ["sh", "-c", "echo 1 > /proc/sys/vm/compact_memory"], timeout=120)
        steps.append("memória compactada" if code == 0 else "compactação: " + tail(out, 2))
    gained = (meminfo_kb().get("MemAvailable", 0) - before) / 1024.0
    ok = not any(":" in s for s in steps)
    return {"ok": ok, "auth": True, "output": ", ".join(steps) + (" · %+.0f MB disponíveis" % gained)}


# Runs as root in its own interpreter: reading another process's memory needs ptrace rights.
MEMTOOL = r'''
import json, os, re, sys, time
p = json.loads(sys.argv[1]); pid = int(p["pid"]); op = p["op"]
def regions():
    out = []
    with open("/proc/%d/maps" % pid) as f:
        for line in f:
            parts = line.split(None, 5)
            a, b = parts[0].split("-")
            out.append({"start": a, "end": b, "perms": parts[1], "offset": parts[2],
                        "path": parts[5].strip() if len(parts) > 5 else ""})
    return out
def mem(mode="rb"):
    return open("/proc/%d/mem" % pid, mode, 0)
def done(**kw):
    kw.setdefault("ok", True); kw["auth"] = True; print(json.dumps(kw)); sys.exit(0)
try:
    if op == "maps":
        regs = regions(); rss = {}; swap = {}; current = None
        with open("/proc/%d/smaps" % pid) as f:
            for line in f:
                if re.match(r"^[0-9a-f]+-[0-9a-f]+ ", line):
                    current = line.split("-")[0]
                elif line.startswith("Rss:"):
                    rss[current] = int(line.split()[1])
                elif line.startswith("Swap:"):
                    swap[current] = int(line.split()[1])
        for r in regs:
            r["rssKB"] = rss.get(r["start"], 0); r["swapKB"] = swap.get(r["start"], 0)
        with open("/proc/%d/cmdline" % pid, "rb") as f:
            cmd = f.read().replace(b"\0", b" ").decode(errors="replace").strip()
        with open("/proc/%d/comm" % pid) as f:
            name = f.read().strip()
        done(regions=regs, name=name, command=cmd)
    if op == "read":
        addr, n = int(p["address"], 16), max(1, min(int(p.get("length", 256)), 65536))
        with mem() as f:
            f.seek(addr); data = f.read(n)
        done(address=p["address"], hex=data.hex())
    if op == "write":
        addr, data = int(p["address"], 16), bytes.fromhex(p["hex"])
        if not 0 < len(data) <= 4096:
            done(ok=False, error="tamanho inválido")
        with mem("r+b") as f:
            f.seek(addr); f.write(data)
        with mem() as f:
            f.seek(addr); back = f.read(len(data))
        done(ok=back == data, address=p["address"], hex=back.hex())
    if op == "search":
        pattern = bytes.fromhex(p["pattern"]); limit = int(p.get("max", 400))
        if not pattern:
            done(ok=False, error="valor vazio")
        matches, scanned, truncated, started = [], 0, False, time.time()
        with mem() as f:
            if p.get("addresses"):
                for a in p["addresses"]:
                    try:
                        f.seek(int(a, 16))
                        if f.read(len(pattern)) == pattern:
                            matches.append(a)
                    except OSError:
                        pass
                done(matches=matches, scanned=len(p["addresses"]) * len(pattern), truncated=False)
            scope = p.get("scope", "writable")
            for r in regions():
                perms, path = r["perms"], r["path"]
                if perms[0] != "r" or path in ("[vvar]", "[vsyscall]", "[vvar_vclock]"):
                    continue
                if scope == "writable" and perms[1] != "w":
                    continue
                if scope == "heap" and not (path in ("[heap]", "[stack]") or (path == "" and perms[1] == "w")):
                    continue
                start, end = int(r["start"], 16), int(r["end"], 16)
                pos, chunk = start, 4 << 20
                while pos < end:
                    size = min(chunk + len(pattern) - 1, end - pos)
                    try:
                        f.seek(pos); data = f.read(size)
                    except OSError:
                        break
                    i = data.find(pattern)
                    while i != -1:
                        if i < chunk or pos + chunk >= end:
                            matches.append("%x" % (pos + i))
                            if len(matches) >= limit:
                                truncated = True; break
                        i = data.find(pattern, i + 1)
                    scanned += min(chunk, end - pos); pos += chunk
                    if truncated or scanned > (2 << 30) or time.time() - started > 40:
                        truncated = True; break
                if truncated:
                    break
        done(matches=sorted(set(matches), key=lambda x: int(x, 16)), scanned=scanned, truncated=truncated)
    done(ok=False, error="operação desconhecida")
except PermissionError as e:
    done(ok=False, error="sem permissão: %s" % e)
except FileNotFoundError:
    done(ok=False, error="o processo terminou")
except OSError as e:
    done(ok=False, error="o kernel recusou: %s" % (e.strerror or e))
'''


def cmd_mem_tool(p):
    """Explores and edits another process's memory through /proc/<pid>/mem, as root."""
    op = p.get("op")
    try:
        pid = int(p.get("pid", 0))
    except (TypeError, ValueError):
        pid = 0
    if op not in ("maps", "read", "write", "search") or pid <= 1 or pid == os.getpid():
        return {"ok": False, "auth": True, "error": "pedido inválido"}
    for key in ("address", "hex", "pattern"):
        if key in p and not re.fullmatch(r"[0-9a-fA-F]*", str(p[key])):
            return {"ok": False, "auth": True, "error": "pedido inválido"}
    payload = {k: p[k] for k in ("op", "pid", "address", "length", "hex", "pattern", "scope", "max", "addresses") if k in p}
    argv = ["python3", "-c", MEMTOOL, json.dumps(payload)]
    timeout = 70 if op == "search" else 25
    if os.geteuid() == 0:
        r = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
        text = r.stdout
    else:
        password = p.get("password", "")
        if not sudo_check(password):
            return {"ok": False, "auth": False, "error": ""}
        result = as_root(password, argv, timeout=timeout)
        text = result[1] if result else ""
    try:
        return json.loads(text.strip().splitlines()[-1])
    except Exception:
        return {"ok": False, "auth": True, "error": "o host não devolveu nada"}


# ------------------------------------------------------------ brands and upgrades

JEDEC = {(1, 0x2C): "Micron", (1, 0xCE): "Samsung", (1, 0xAD): "SK hynix", (1, 0x4F): "Transcend",
         (2, 0x98): "Kingston", (2, 0x4F): "Transcend", (3, 0x9E): "Corsair", (4, 0x0B): "Nanya",
         (5, 0xCD): "G.Skill", (5, 0xEF): "Team Group", (5, 0xCB): "ADATA", (5, 0x43): "Ramaxel",
         (6, 0x9B): "Crucial", (6, 0x02): "Patriot", (3, 0x0B): "Nanya", (2, 0xFE): "Elpida",
         (7, 0x0E): "Netac", (8, 0x8A): "Lexar", (4, 0x29): "Mushkin", (3, 0x1A): "PNY"}

PART_PREFIX = [("CMK", "Corsair", "Vengeance LPX"), ("CMW", "Corsair", "Vengeance RGB Pro"), ("CMH", "Corsair", "Vengeance RGB"),
               ("CMT", "Corsair", "Dominator Platinum RGB"), ("CMD", "Corsair", "Dominator Platinum"), ("CMN", "Corsair", "Vengeance RGB RT"),
               ("CMG", "Corsair", "Vengeance RGB RS"), ("CMSX", "Corsair", "Vengeance SODIMM"), ("CMSO", "Corsair", "Value Select SODIMM"),
               ("CM", "Corsair", ""), ("F4-", "G.Skill", ""), ("F5-", "G.Skill", ""), ("KF", "Kingston", "Fury"),
               ("KHX", "Kingston", "HyperX"), ("KVR", "Kingston", "ValueRAM"), ("KCP", "Kingston", ""), ("BL", "Crucial", "Ballistix"),
               ("CT", "Crucial", ""), ("TF", "Team Group", "T-Force"), ("TLZ", "Team Group", "T-Force"), ("TED", "Team Group", "Elite"),
               ("FF", "Team Group", "T-Force"), ("AX4", "ADATA", "XPG"), ("AX5", "ADATA", "XPG"), ("AD4", "ADATA", ""),
               ("PV", "Patriot", "Viper"), ("PSD", "Patriot", "Signature"), ("M378", "Samsung", ""), ("M471", "Samsung", ""),
               ("M391", "Samsung", ""), ("M393", "Samsung", ""), ("HMA", "SK hynix", ""), ("HMCG", "SK hynix", ""), ("MTA", "Micron", "")]

GSKILL_SERIES = {"GTZN": "Trident Z Neo", "GTZR": "Trident Z RGB", "GTZ": "Trident Z", "GVK": "Ripjaws V", "GVKB": "Ripjaws V",
                 "GVR": "Ripjaws V", "GFX": "Flare X", "GNT": "Aegis", "GIS": "Aegis", "GTZ5": "Trident Z5", "GX1": "Trident Z5 RGB",
                 "GX2": "Trident Z5 RGB"}


def memory_brand(module):
    """Brand, series and kit from the JEDEC id and the part number."""
    part = (module.get("partNumber") or "").upper()
    brand = series = ""
    found = re.match(r"Bank (\d+), Hex 0x([0-9A-Fa-f]{2})", module.get("moduleManufacturerID") or "")
    if found:
        brand = JEDEC.get((int(found.group(1)), int(found.group(2), 16)), "")
    if not brand and module.get("manufacturer") and not module["manufacturer"].lower().startswith("unknown"):
        brand = module["manufacturer"]
    for prefix, maker, name in PART_PREFIX:
        if part.startswith(prefix):
            brand, series = brand or maker, name
            break
    kit = {}
    m = re.match(r"CM\w*?(\d+)GX(\d)M(\d)[A-Z]?(\d{4})C(\d+)", part)                 # Corsair
    if m:
        kit = {"totalGB": int(m.group(1)), "ddr": int(m.group(2)), "modules": int(m.group(3)), "speed": int(m.group(4)), "cl": int(m.group(5))}
    m = re.match(r"F(\d)-(\d{4})[CJ](\d+)([SDQO])-(\d+)G([A-Z0-9]*)", part)          # G.Skill
    if m:
        kit = {"ddr": int(m.group(1)), "speed": int(m.group(2)), "cl": int(m.group(3)),
               "modules": {"S": 1, "D": 2, "Q": 4, "O": 8}[m.group(4)], "totalGB": int(m.group(5))}
        for code in sorted(GSKILL_SERIES, key=len, reverse=True):
            if m.group(6).startswith(code):
                series = GSKILL_SERIES[code]
                break
    m = re.match(r"(?:KF|KHX)(\d)(\d{2})C(\d+)\w*?(?:K(\d))?/(\d+)", part)              # Kingston Fury / HyperX
    if m:
        kit = {"ddr": int(m.group(1)), "speed": int(m.group(2)) * 100, "cl": int(m.group(3)),
               "modules": int(m.group(4) or 1), "totalGB": int(m.group(5))}
    m = re.match(r"BL(\d)?K?(\d+)G(\d{2})C(\d+)", part)                                 # Crucial Ballistix
    if m:
        kit = {"modules": int(m.group(1) or 1), "totalGB": int(m.group(2)) * int(m.group(1) or 1),
               "speed": int(m.group(3)) * 100, "cl": int(m.group(4))}
    return brand, series, kit


def brand_of(text):
    """'Gigabyte Technology Co., Ltd.' -> 'Gigabyte'; 'WDC WD5000…' -> 'Western Digital'."""
    t = (text or "").strip()
    table = [("advanced micro devices", "AMD"), ("amd", "AMD"), ("intel", "Intel"), ("nvidia", "NVIDIA"), ("gigabyte", "Gigabyte"),
             ("asustek", "ASUS"), ("asus", "ASUS"), ("micro-star", "MSI"), ("msi", "MSI"), ("asrock", "ASRock"), ("evga", "EVGA"),
             ("zotac", "Zotac"), ("sapphire", "Sapphire"), ("powercolor", "PowerColor"), ("xfx", "XFX"), ("palit", "Palit"),
             ("gainward", "Gainward"), ("pny", "PNY"), ("galax", "Galax"), ("inno3d", "Inno3D"), ("colorful", "Colorful"),
             ("realtek", "Realtek"), ("broadcom", "Broadcom"), ("qualcomm", "Qualcomm"), ("mediatek", "MediaTek"), ("aquantia", "Aquantia"),
             ("wdc", "Western Digital"), ("western digital", "Western Digital"), ("wd ", "Western Digital"), ("kingston", "Kingston"),
             ("samsung", "Samsung"), ("st", "Seagate"), ("seagate", "Seagate"), ("ct", "Crucial"), ("crucial", "Crucial"),
             ("toshiba", "Toshiba"), ("kioxia", "Kioxia"), ("sandisk", "SanDisk"), ("hgst", "HGST"), ("adata", "ADATA"),
             ("xpg", "ADATA XPG"), ("phison", "Phison"), ("silicon motion", "Silicon Motion"), ("hp ", "HP"), ("lexar", "Lexar"),
             ("teamgroup", "Team Group"), ("team ", "Team Group"), ("patriot", "Patriot"), ("sabrent", "Sabrent"), ("corsair", "Corsair"),
             ("asmedia", "ASMedia"), ("dell", "Dell"), ("lenovo", "Lenovo"), ("hewlett", "HP"), ("apple", "Apple"), ("netac", "Netac")]
    low = t.lower() + " "
    for key, name in table:
        if low.startswith(key) or (len(key) > 3 and key in low):
            return name
    return t.split(" ")[0] if t else ""


CPU_UPGRADES = {
    "AM4": ("Ryzen 1000 a 5000 (AM4, DDR4)", [
        ("Ryzen 7 5800X3D / 5700X3D", "o melhor da plataforma para jogos, 8 núcleos e 96 MB de L3"),
        ("Ryzen 9 5950X / 5900X", "16 / 12 núcleos para VMs, containers e compilação"),
        ("Ryzen 7 5700X", "8 núcleos, 65 W, o custo-benefício mais seguro em placas de entrada")],
        "Ryzen 5000 em placas 400 exige BIOS com AGESA 1.2.0.x ou mais nova."),
    "AM5": ("Ryzen 7000 a 9000 (AM5, DDR5)", [
        ("Ryzen 7 9800X3D", "o mais rápido em jogos"), ("Ryzen 9 9950X", "16 núcleos para trabalho pesado"),
        ("Ryzen 7 9700X", "8 núcleos eficientes")], "Atualize a BIOS antes de trocar de geração."),
    "LGA1700": ("Intel 12ª a 14ª geração", [("Core i7-14700K", "20 núcleos"), ("Core i5-14600K", "14 núcleos, ótimo custo"),
                                             ("Core i9-14900K", "topo da plataforma")],
                "Na 13ª/14ª geração use BIOS com o microcódigo 0x12B ou mais novo."),
    "LGA1200": ("Intel 10ª e 11ª geração", [("Core i9-11900K / i7-11700K", "11ª geração, PCIe 4.0 nas placas 500"),
                                             ("Core i9-10900K", "10 núcleos, também nas placas 400")], ""),
    "LGA1151": ("Intel 6ª a 9ª geração", [("Core i9-9900K / i7-9700K", "só em placas série 300")],
                "Placas 100/200 aceitam até a 7ª geração."),
    "LGA1851": ("Intel Core Ultra 200S", [("Core Ultra 9 285K", "topo"), ("Core Ultra 7 265K", "melhor custo")], ""),
}


def upgrade_advice(out):
    """Turns the report into buying advice: what is there, what fits, and what to search for."""
    s = out.get("summary", {})
    upgrades = []
    board = s.get("board") or ""
    chipset = (re.search(r"\b([ABHXZQW]\d{3}[A-Z]?)\b", board) or [None, ""])[1]
    socket = out.get("socket", "")

    # Memory
    modules = out.get("dimms") or []
    installed = [m for m in modules if m["installed"]]
    array = out.get("memoryArray") or {}
    if modules:
        first = installed[0] if installed else {}
        brand, series, kit = first.get("brand", ""), first.get("series", ""), first.get("kit") or {}
        free = len(modules) - len(installed)
        max_gb = int((size_mb(array.get("maxCapacity") or "") or 0) / 1024)
        per_slot = max_gb // max(len(modules), 1) if max_gb else 0
        total_gb = sum(m["sizeMB"] for m in installed) / 1024
        mtype = first.get("type", "")
        speeds = [m.get("ratedSpeed") or 0 for m in installed]
        current = [["Instalado", "%.0f GB em %d pente(s) %s" % (total_gb, len(installed), mtype)]]
        if brand or series:
            current.append(["Marca / linha", " ".join(x for x in (brand, series) if x)])
        if kit:
            current.append(["Kit", "%d×%d GB %s-%d CL%d" % (kit.get("modules", 1), kit.get("totalGB", 0) // max(kit.get("modules", 1), 1),
                                                            "DDR%d" % kit["ddr"] if kit.get("ddr") else mtype, kit.get("speed", 0), kit.get("cl", 0))])
        if first.get("partNumber"):
            current.append(["Part number", first["partNumber"]])
        facts = [["Slots", "%d de %d ocupados" % (len(installed), len(modules))], ["Máximo da placa", array.get("maxCapacity") or "?"],
                 ["Tipo aceito", "%s %s" % (mtype, first.get("formFactor") or "")],
                 ["Rank", ", ".join(sorted({("dual rank" if m.get("rank") == "2" else "single rank") for m in installed}))],
                 ["ECC", array.get("ecc") or "não"]]
        advice, shop = [], []
        running = min([m.get("configuredMTs") or 0 for m in installed] or [0])
        if speeds and max(speeds) > running + 100 > 100:
            advice.append({"level": "warn", "text": "Antes de comprar: os pentes rodam a %d MT/s, mas são de %d MT/s. Ative o XMP/DOCP na BIOS; é desempenho de graça."
                           % (running, max(speeds))})
        if free > 0 and first.get("partNumber"):
            target = total_gb * 2 if free >= len(installed) else total_gb + free * (total_gb / max(len(installed), 1))
            advice.append({"level": "good", "text": "Caminho mais simples: mais um kit idêntico (%s) nos %d slot(s) livres, chegando a %.0f GB. "
                           "Mesmo modelo e lote evita incompatibilidade de timings." % (first["partNumber"], free, target)})
            shop.append({"title": "Kit idêntico", "query": first["partNumber"]})
        if len(modules) >= 4 and len(installed) <= 2:
            advice.append({"level": "tip", "text": "Com 4 pentes o controlador de memória trabalha mais: em plataformas DDR4 é comum ter de baixar para 3200–3466 MT/s. "
                           "Se quiser manter a velocidade, troque por 2 pentes maiores em vez de ocupar os 4 slots."})
        if per_slot and mtype:
            big = min(per_slot, 32 if mtype == "DDR4" else 48)
            spd = {"DDR4": 3600 if socket == "AM4" else 3200, "DDR5": 6000}.get(mtype, 0)
            advice.append({"level": "tip", "text": "Para o máximo (%s): %d×%d GB %s, substituindo os atuais. Para 64 GB mantendo dual channel: kit 2×32 GB %s-%d."
                           % (array.get("maxCapacity"), len(modules), per_slot, mtype, mtype, spd)})
            shop.append({"title": "Kit 2×%d GB %s" % (big, mtype), "query": "kit memoria 2x%dGB %s %d CL%d" % (big, mtype, spd, 16 if mtype == "DDR4" else 30)})
        if socket == "AM4" and mtype == "DDR4":
            advice.append({"level": "tip", "text": "Em Ryzen o ponto ideal é DDR4-3600 CL16–CL18 (Infinity Fabric 1:1 em 1800 MHz)."})
        upgrades.append({"id": "memory", "title": "Memória", "icon": "memorychip", "current": current, "facts": facts,
                         "advice": advice, "shopping": shop})

    # Processor
    if s.get("cpu"):
        current = [["Modelo", s["cpu"]], ["Marca", brand_of(s["cpu"])], ["Núcleos / threads", "%s / %s" % (s.get("cores"), s.get("threads"))]]
        facts = [["Soquete", socket or "?"], ["Chipset", chipset or "?"], ["Placa-mãe", board],
                 ["BIOS", out.get("biosVersion", "")]]
        advice, shop = [], []
        known = CPU_UPGRADES.get(socket)
        if known:
            family, options, note = known
            facts.append(["Família compatível", family])
            for name, why in options:
                advice.append({"level": "good", "text": "%s — %s." % (name, why)})
                shop.append({"title": name.split(" / ")[0], "query": "processador " + name.split(" / ")[0]})
            if note:
                advice.append({"level": "tip", "text": note})
            if socket == "AM4" and chipset.startswith(("A3", "B3", "X3", "B4", "X4", "A4")):
                advice.append({"level": "tip", "text": "Chipset %s: processadores de 105 W+ funcionam, mas o VRM de placas de entrada esquenta; "
                               "prefira os modelos de 65 W ou garanta fluxo de ar sobre o VRM." % chipset})
        else:
            advice.append({"level": "tip", "text": "Soquete %s: confira na página de suporte da placa a lista de CPUs compatíveis." % (socket or "desconhecido")})
        upgrades.append({"id": "cpu", "title": "Processador", "icon": "cpu", "current": current, "facts": facts, "advice": advice, "shopping": shop})

    # Graphics
    gpu = out.get("gpuInfo")
    if gpu:
        current = [["Modelo", gpu.get("name", "")], ["Marca do chip", gpu.get("chipVendor", "")], ["Chip", gpu.get("chip", "")],
                   ["Fabricante da placa", gpu.get("boardVendor", "")],
                   ["VRAM", gpu.get("vram", "")]]
        facts = [["Link PCIe", gpu.get("link", "")], ["Slot máximo da placa", gpu.get("slotMax", "")],
                 ["Limite de energia", gpu.get("power", "")], ["Slots PCIe livres", gpu.get("freeSlots", "")]]
        gen = gpu.get("genMax") or 0
        advice = []
        if gen and gen <= 3:
            advice.append({"level": "warn", "text": "Slot PCIe %d.0: evite placas com só 8 linhas (RTX 4060/4060 Ti/5060, RX 6600/7600); "
                           "elas perdem desempenho em PCIe 3.0. Prefira placas x16 como RTX 4070/5070 ou RX 7800 XT." % gen})
        advice.append({"level": "tip", "text": "Para IA local, VRAM vale mais que tudo: 16 GB (RTX 4060 Ti 16 GB, RX 7600 XT) ou 24 GB (RTX 3090 usada) "
                       "rodam modelos que não cabem em %s." % (gpu.get("vram") or "placas menores")})
        advice.append({"level": "tip", "text": "A fonte não aparece para o sistema: confira a potência e os conectores PCIe antes de comprar "
                       "(uma RTX 4070 pede uns 650 W)."})
        upgrades.append({"id": "gpu", "title": "Placa de vídeo", "icon": "display", "current": current, "facts": facts, "advice": advice,
                         "shopping": [{"title": "RTX 4070 Super", "query": "placa de video RTX 4070 Super"},
                                      {"title": "RX 7800 XT", "query": "placa de video RX 7800 XT"}]})

    # Storage
    disks = out.get("diskInfo") or []
    if disks:
        def bare(d):
            words = d["model"].split()
            if words and (words[0].lower() == d["brand"].lower() or words[0] in ("WDC", "ST", "CT")):
                words = words[1:]
            return " ".join(words) or d["model"]
        current = [["/dev/" + d["name"], "%s %s · %s · %s" % (d["brand"], bare(d), d["kind"], d["size"])] for d in disks]
        sata_ports = out.get("sataPorts", 0)
        sata_used = sum(1 for d in disks if d["tran"] == "sata")
        facts = [["Portas SATA (firmware)", str(sata_ports) if sata_ports else "?"], ["SATA em uso", str(sata_used)],
                 ["NVMe em uso", str(sum(1 for d in disks if d["tran"] == "nvme"))]]
        advice, shop = [], []
        root = next((d for d in disks if d.get("root")), None)
        if root and root["tran"] != "nvme":
            advice.append({"level": "good", "text": "O sistema está em /dev/%s (%s %s, SATA). Migrar o / para um NVMe deixa boot, Docker e builds bem mais rápidos."
                           % (root["name"], root["brand"], bare(root))})
        if any(d["kind"] == "HDD" for d in disks):
            hdd = next(d for d in disks if d["kind"] == "HDD")
            advice.append({"level": "tip", "text": "/dev/%s é um HDD (%s %s): bom para backup; para dados ativos um SSD SATA de mesma capacidade custa pouco."
                           % (hdd["name"], hdd["brand"], bare(hdd))})
        if socket == "AM4" and chipset.startswith(("B4", "A3", "B3", "A4")):
            advice.append({"level": "tip", "text": "Chipset %s: o M.2 da CPU é PCIe 3.0 x4 (~3,5 GB/s); SSDs PCIe 4.0 funcionam, mas limitados a isso. "
                           "Um bom NVMe 3.0/4.0 de 1–2 TB é o melhor custo." % chipset})
            shop.append({"title": "NVMe 2 TB", "query": "SSD NVMe 2TB"})
        if sata_ports and sata_used < sata_ports:
            advice.append({"level": "good", "text": "Ainda há %d porta(s) SATA livre(s) para mais SSDs ou HDDs." % (sata_ports - sata_used)})
        upgrades.append({"id": "storage", "title": "Armazenamento", "icon": "internaldrive", "current": current, "facts": facts,
                         "advice": advice, "shopping": shop})

    # Network
    nics = out.get("nicInfo") or []
    if nics:
        current = [[n["name"], "%s %s" % (n["brand"], n["model"])] for n in nics]
        advice = []
        if not any(n.get("fast") for n in nics):
            advice.append({"level": "tip", "text": "Só há rede de 1 Gb/s: uma placa PCIe 2.5 GbE (Intel I226-V ou Realtek RTL8125) cabe num slot x1/x4 livre "
                           "e acelera cópias para o NAS/Mac se o switch acompanhar."})
        upgrades.append({"id": "network", "title": "Rede", "icon": "network", "current": current,
                         "facts": [["Slots PCIe livres", (out.get("gpuInfo") or {}).get("freeSlots", "?")]], "advice": advice,
                         "shopping": [{"title": "Placa 2.5 GbE", "query": "placa de rede PCIe 2.5GbE Intel I226"}]})
    return upgrades


# ---------------------------------------------------------------------- setup

def cmd_detect(p):
    out = {"user": os.environ.get("USER") or sh("id", "-un"), "hostname": os.uname().nodename,
           "home": os.path.expanduser("~"), "agentVersion": VERSION,
           "packageInstalled": os.path.exists("/usr/bin/homelab-host")}
    try:
        with open("/etc/os-release") as f:
            for line in f:
                if line.startswith("PRETTY_NAME="):
                    out["osName"] = line.split("=", 1)[1].strip().strip('"')
    except OSError:
        pass
    out["desktop"] = sh("gnome-shell", "--version")
    out["graphicalSession"] = graphical_session() is not None
    out["hasGrd"] = shutil.which("grdctl") is not None
    out["hasOpenssl"] = shutil.which("openssl") is not None
    out["hasApt"] = shutil.which("apt-get") is not None
    try:
        import gi  # noqa: F401
        out["hasGi"] = True
    except Exception:
        out["hasGi"] = False
    out.update(addresses_info())
    if shutil.which("tailscale"):
        try:
            me = json.loads(sh("tailscale", "status", "--json"))["Self"]
            out["tailscaleName"] = me["DNSName"].rstrip(".")
        except Exception:
            pass
    out["sudoNeedsPassword"] = not sudo_passwordless()
    if out["hasGrd"]:
        out["rdp"] = grd_status()
        password = p.get("password")
        if sudo_check(password):
            login = grd_status(system=True, password=password)
            if login.get("enabled") and login.get("fingerprint"):
                out["loginRdp"] = login
    out["smbShares"] = [l.split("|")[1] for l in sh("smbclient", "-gNL", "localhost").splitlines()
                        if l.startswith("Disk|") and not l.split("|")[1].endswith("$")]
    return out


def cmd_install_package(p):
    """Installs the uploaded .deb with apt, so its dependencies come along."""
    password = p.get("password", "")
    if not sudo_check(password):
        return {"ok": False, "auth": False}
    deb = os.path.abspath(os.path.expanduser(p["path"]))
    code, output = sudo_run(password, ["apt-get", "install", "-y", deb], timeout=600,
                            extra_env={"DEBIAN_FRONTEND": "noninteractive"})
    try:
        os.unlink(deb)
    except OSError:
        pass
    return {"ok": code == 0, "auth": True, "output": tail(output, 15)}


def set_credentials(user, password):
    """Answers grdctl's own prompts through a pty, so the credentials stay out of argv."""
    import pty
    master, slave = pty.openpty()
    proc = subprocess.Popen(["grdctl", "rdp", "set-credentials"], stdin=slave, stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL, start_new_session=True)
    os.close(slave)
    try:
        for line in (user, password):
            time.sleep(0.4)
            os.write(master, line.encode() + b"\n")
        return proc.wait(timeout=20) == 0
    except Exception:
        proc.kill()
        return False
    finally:
        os.close(master)


def cmd_setup(p):
    """Turns on desktop sharing with a virtual screen. Safe to run again: an existing certificate is kept."""
    steps = []

    def step(name, ok, detail=""):
        steps.append({"name": name, "ok": bool(ok), "detail": detail})
        return ok

    if shutil.which("grdctl") is None:
        step("gnome-remote-desktop", False, "grdctl not found; install the homelab-host package first")
        return {"ok": False, "steps": steps}
    status = grd_status()
    port = int(p.get("port") or status.get("port") or 3390)

    if not status.get("fingerprint"):
        folder = os.path.expanduser("~/.local/share/gnome-remote-desktop/homelab")
        os.makedirs(folder, mode=0o700, exist_ok=True)
        crt, key = os.path.join(folder, "tls.crt"), os.path.join(folder, "tls.key")
        r = subprocess.run(["openssl", "req", "-new", "-newkey", "rsa:4096", "-days", "3650", "-nodes", "-x509",
                            "-subj", "/CN=" + os.uname().nodename, "-out", crt, "-keyout", key],
                           capture_output=True, text=True, timeout=120)
        ok = r.returncode == 0
        if ok:
            os.chmod(key, 0o600)
            ok = subprocess.run(["grdctl", "rdp", "set-tls-cert", crt]).returncode == 0 \
                and subprocess.run(["grdctl", "rdp", "set-tls-key", key]).returncode == 0
        if not step("certificate", ok, "created" if ok else r.stderr.strip()[-200:]):
            return {"ok": False, "steps": steps}
    else:
        step("certificate", True, "kept")

    if p.get("rdpUser") and p.get("rdpPassword"):
        if not step("credentials", set_credentials(p["rdpUser"], p["rdpPassword"]) and grd_status().get("hasCredentials")):
            return {"ok": False, "steps": steps}
    elif not step("credentials", status.get("hasCredentials"), "kept" if status.get("hasCredentials") else "missing"):
        return {"ok": False, "steps": steps}

    commands = [("port", ["grdctl", "rdp", "set-port", str(port)]),
                ("control", ["grdctl", "rdp", "disable-view-only"]),
                ("enable", ["grdctl", "rdp", "enable"]),
                ("virtual screen", ["gsettings", "set", RDP_SCHEMA, "screen-share-mode", "extend"]),
                ("service", ["systemctl", "--user", "enable", "--now", "gnome-remote-desktop.service"])]
    for name, argv in commands:
        r = subprocess.run(argv, capture_output=True, text=True, timeout=30)
        if not step(name, r.returncode == 0, r.stderr.strip()[-200:]):
            return {"ok": False, "steps": steps}
    final = grd_status()
    return {"ok": bool(final.get("enabled") and final.get("fingerprint")), "steps": steps, "rdp": final}


# --------------------------------------------------------- packages & cleanup

PKG_NAME_RE = re.compile(r"^[A-Za-z0-9@/_.:+-]{1,120}$")


def valid_pkg_name(name):
    return bool(name and not name.startswith("-") and PKG_NAME_RE.match(name))


def run_cmd_raw(argv, timeout=15, extra_env=None):
    env = dict(os.environ)
    if extra_env:
        env.update(extra_env)
    try:
        r = subprocess.run(
            argv,
            capture_output=True,
            text=True,
            timeout=timeout,
            env=env,
            errors="replace",
        )
        return r.returncode, r.stdout or "", r.stderr or ""
    except subprocess.TimeoutExpired:
        return 124, "", "tempo esgotado (%ds)" % timeout
    except Exception as e:
        return 1, "", str(e)


def parse_size_to_mb(text):
    if not text:
        return 0.0
    m = re.search(r"([\d.]+)\s*([KMGTP]?i?B|[KMGTP])(?![A-Za-z])", str(text), re.I)
    if not m:
        return 0.0
    val = float(m.group(1))
    u = m.group(2).upper()
    if u in ("B",):
        return val / (1024.0 * 1024.0)
    if u in ("K", "KB", "KIB"):
        return val / 1024.0
    if u in ("M", "MB", "MIB"):
        return val
    if u in ("G", "GB", "GIB"):
        return val * 1024.0
    if u in ("T", "TB", "TIB"):
        return val * 1024.0 * 1024.0
    if u in ("P", "PB", "PIB"):
        return val * 1024.0 * 1024.0 * 1024.0
    return 0.0


def du_mb(path, timeout=3.0):
    if not path or not os.path.exists(path):
        return 0.0
    _, out, _ = run_cmd_raw(["du", "-sk", path], timeout=timeout)
    if out:
        first = out.splitlines()[0].split()
        if first and first[0].isdigit():
            return round(int(first[0]) / 1024.0, 1)
    return 0.0


def dir_entry_count(path):
    try:
        return len(os.listdir(path))
    except OSError:
        return 0


def clean_dir_contents(path, skip_names=()):
    if not path or not os.path.isdir(path):
        return 0.0, 0
    before = du_mb(path, timeout=4.0)
    removed = 0
    skip = set(skip_names)
    try:
        entries = os.listdir(path)
    except OSError:
        return 0.0, 0
    for name in entries:
        if name in skip:
            continue
        full = os.path.join(path, name)
        try:
            if os.path.islink(full) or os.path.isfile(full):
                os.unlink(full)
                removed += 1
            elif os.path.isdir(full):
                shutil.rmtree(full, ignore_errors=True)
                removed += 1
        except OSError:
            pass
    after = du_mb(path, timeout=4.0)
    return round(max(0.0, before - after), 1), removed


def _pkg_apt():
    apt_bin = shutil.which("apt")
    dpkg_bin = shutil.which("dpkg-query")
    if not apt_bin and not dpkg_bin:
        return None
    ver = ""
    if apt_bin:
        _, v_out, _ = run_cmd_raw([apt_bin, "--version"], timeout=5)
        m = re.search(r"(\d+\.\d+(?:\.\d+)?)", v_out)
        ver = m.group(1) if m else (v_out.splitlines() or [""])[0]

    upgradable = {}
    if apt_bin:
        _, u_out, _ = run_cmd_raw([apt_bin, "list", "--upgradable"], timeout=90, extra_env={"LC_ALL": "C"})
        for line in u_out.splitlines():
            m = re.match(r"^([^/\s]+)/\S+\s+(\S+)\s+\S+\s+\[upgradable from:\s*([^\]]+)\]", line.strip())
            if m:
                upgradable[m.group(1)] = (m.group(3).strip(), m.group(2).strip())

    manual = set()
    if shutil.which("apt-mark"):
        _, m_out, _ = run_cmd_raw(["apt-mark", "showmanual"], timeout=45)
        manual = {l.strip() for l in m_out.splitlines() if l.strip()}

    installed = {}
    if dpkg_bin:
        _, d_out, _ = run_cmd_raw([dpkg_bin, "-W", "-f=${Package}\t${Version}\t${binary:Summary}\n"], timeout=10)
        for line in d_out.splitlines():
            parts = line.split("\t", 2)
            if len(parts) >= 2:
                name = parts[0].strip()
                if not manual or name in manual or name in upgradable:
                    installed[name] = (parts[1].strip(), parts[2].strip() if len(parts) > 2 else "")

    for name, (cur, _) in upgradable.items():
        if name not in installed:
            installed[name] = (cur, "")

    items = []
    for name, (version, desc) in installed.items():
        is_out = name in upgradable
        items.append({
            "name": name,
            "version": version,
            "latest": upgradable[name][1] if is_out else None,
            "outdated": is_out,
            "kind": "deb",
            "manager": "apt",
            "description": desc[:120],
        })
    items.sort(key=lambda x: (not x["outdated"], x["name"].lower()))
    total_count = len(items)
    outdated_count = sum(1 for x in items if x["outdated"])
    return {
        "id": "apt",
        "name": "APT",
        "icon": "archivebox.fill",
        "version": ver,
        "installedCount": total_count,
        "outdatedCount": outdated_count,
        "canInstall": True,
        "canCleanup": True,
        "items": items[:300],
    }


def _pkg_mise():
    mise_bin = shutil.which("mise")
    if not mise_bin:
        return None
    _, ver_out, _ = run_cmd_raw([mise_bin, "--version"], timeout=5)
    ver = (ver_out.split() or [""])[0]
    _, ls_out, _ = run_cmd_raw([mise_bin, "ls", "--json"], timeout=10)
    _, out_out, _ = run_cmd_raw([mise_bin, "outdated", "--json"], timeout=12)
    try:
        ls_data = json.loads(ls_out) if ls_out.strip() else {}
    except ValueError:
        ls_data = {}
    try:
        out_data = json.loads(out_out) if out_out.strip() else {}
    except ValueError:
        out_data = {}
    if not isinstance(ls_data, dict):
        ls_data = {}
    if not isinstance(out_data, dict):
        out_data = {}

    items = []
    for tool, entries in ls_data.items():
        if not isinstance(entries, list):
            continue
        out_info = out_data.get(tool) if isinstance(out_data.get(tool), dict) else None
        out_latest = out_info.get("latest") if out_info else None
        out_current = out_info.get("current") if out_info else None
        seen_vers = set()
        for entry in entries:
            if not isinstance(entry, dict) or not entry.get("installed", True):
                continue
            version = str(entry.get("version") or "")
            if version in seen_vers:
                continue
            seen_vers.add(version)
            src = entry.get("source") if isinstance(entry.get("source"), dict) else {}
            src_path = str(src.get("path") or "")
            if src_path.startswith(HOME):
                src_path = "~" + src_path[len(HOME):]
            desc = src_path or str(entry.get("requested_version") or "")
            is_out = bool(
                out_latest
                and out_latest != version
                and (not out_current or out_current == version or entry.get("active"))
            )
            items.append({
                "name": tool,
                "version": version,
                "latest": str(out_latest) if is_out else None,
                "outdated": is_out,
                "kind": "runtime",
                "manager": "mise",
                "description": desc,
            })
    items.sort(key=lambda x: (not x["outdated"], x["name"].lower()))
    return {
        "id": "mise",
        "name": "Mise",
        "icon": "wrench.and.screwdriver.fill",
        "version": ver,
        "installedCount": len(items),
        "outdatedCount": sum(1 for x in items if x["outdated"]),
        "canInstall": True,
        "canCleanup": True,
        "items": items,
    }


def _pkg_npm():
    npm_bin = shutil.which("npm")
    if not npm_bin:
        return None
    _, ver_out, _ = run_cmd_raw([npm_bin, "--version"], timeout=5)
    ver = ver_out.strip().splitlines()[0] if ver_out.strip() else ""
    _, ls_out, _ = run_cmd_raw([npm_bin, "ls", "-g", "--depth=0", "--json"], timeout=10)
    _, out_out, _ = run_cmd_raw([npm_bin, "outdated", "-g", "--json"], timeout=8)
    try:
        ls_data = json.loads(ls_out) if ls_out.strip() else {}
    except ValueError:
        ls_data = {}
    try:
        out_data = json.loads(out_out) if out_out.strip() else {}
    except ValueError:
        out_data = {}
    deps = ls_data.get("dependencies") if isinstance(ls_data, dict) else {}
    if not isinstance(deps, dict):
        deps = {}
    if not isinstance(out_data, dict):
        out_data = {}

    items = []
    for name, info in deps.items():
        if not isinstance(info, dict):
            continue
        version = str(info.get("version") or "")
        oinfo = out_data.get(name) if isinstance(out_data.get(name), dict) else None
        latest = str(oinfo.get("latest") or "") if oinfo else ""
        is_out = bool(latest and latest != version)
        items.append({
            "name": name,
            "version": version,
            "latest": latest if is_out else None,
            "outdated": is_out,
            "kind": "global",
            "manager": "npm",
            "description": str(oinfo.get("location") or "").replace(HOME, "~") if oinfo and oinfo.get("location") else "",
        })
    items.sort(key=lambda x: (not x["outdated"], x["name"].lower()))
    return {
        "id": "npm",
        "name": "npm Global",
        "icon": "cube.fill",
        "version": ver,
        "installedCount": len(items),
        "outdatedCount": sum(1 for x in items if x["outdated"]),
        "canInstall": True,
        "canCleanup": True,
        "items": items,
    }


def cmd_packages(p):
    from concurrent.futures import ThreadPoolExecutor

    tasks = [("apt", _pkg_apt), ("mise", _pkg_mise), ("npm", _pkg_npm)]
    results = {}
    with ThreadPoolExecutor(max_workers=3) as ex:
        futs = {k: ex.submit(fn) for k, fn in tasks}
        for k, fut in futs.items():
            try:
                res = fut.result(timeout=25)
                if res is not None:
                    results[k] = res
            except Exception:
                pass
    order = ["apt", "mise", "npm"]
    return {"managers": [results[k] for k in order if k in results]}


def cmd_package_action(p):
    manager = (p.get("manager") or "").strip()
    action = (p.get("action") or "").strip()
    name = (p.get("name") or "").strip()
    password = p.get("password", "")
    if action not in ("upgrade", "upgrade-all", "uninstall", "install", "cleanup", "prune"):
        return {"ok": False, "auth": True, "output": "ação inválida"}
    if action in ("upgrade", "uninstall", "install") and not valid_pkg_name(name):
        return {"ok": False, "auth": True, "output": "nome de pacote inválido"}

    if manager == "apt":
        if not sudo_check(password):
            return {"ok": False, "auth": False, "output": ""}
        env = {"DEBIAN_FRONTEND": "noninteractive"}
        if action in ("upgrade", "install"):
            code, out = sudo_run(password, ["apt-get", "install", "-y", name], timeout=300, extra_env=env)
            return {"ok": code == 0, "auth": True, "output": tail(out, 40)}
        if action == "upgrade-all":
            c1, o1 = sudo_run(password, ["apt-get", "update"], timeout=120, extra_env=env)
            if c1 != 0:
                return {"ok": False, "auth": True, "output": tail(o1, 40)}
            c2, o2 = sudo_run(password, ["apt-get", "upgrade", "-y"], timeout=300, extra_env=env)
            return {"ok": c2 == 0, "auth": True, "output": tail(o2, 40)}
        if action == "uninstall":
            code, out = sudo_run(password, ["apt-get", "remove", "-y", name], timeout=180, extra_env=env)
            return {"ok": code == 0, "auth": True, "output": tail(out, 40)}
        if action in ("cleanup", "prune"):
            c1, o1 = sudo_run(password, ["apt-get", "autoremove", "-y"], timeout=180, extra_env=env)
            c2, o2 = sudo_run(password, ["apt-get", "autoclean", "-y"], timeout=60, extra_env=env)
            return {"ok": c1 == 0 and c2 == 0, "auth": True, "output": tail((o1 + "\n" + o2).strip(), 40)}

    if manager == "mise":
        mise = shutil.which("mise")
        if not mise:
            return {"ok": False, "auth": True, "output": "Mise não encontrado"}
        cmd_map = {
            "upgrade": [mise, "upgrade", name],
            "upgrade-all": [mise, "upgrade"],
            "install": [mise, "use", "-g", name],
            "uninstall": [mise, "uninstall", name],
            "cleanup": [mise, "prune", "-y"],
            "prune": [mise, "prune", "-y"],
        }
        code, out, err = run_cmd_raw(cmd_map[action], timeout=240)
        return {"ok": code == 0, "auth": True, "output": tail((out + "\n" + err).strip(), 40)}

    if manager == "npm":
        npm = shutil.which("npm")
        if not npm:
            return {"ok": False, "auth": True, "output": "npm não encontrado"}
        pkg_spec = name if (len(name) > 1 and "@" in name[1:]) else (name + "@latest")
        cmd_map = {
            "upgrade": [npm, "install", "-g", pkg_spec],
            "install": [npm, "install", "-g", pkg_spec],
            "upgrade-all": [npm, "update", "-g"],
            "uninstall": [npm, "uninstall", "-g", name],
            "cleanup": [npm, "cache", "clean", "--force"],
            "prune": [npm, "cache", "clean", "--force"],
        }
        code, out, err = run_cmd_raw(cmd_map[action], timeout=240)
        return {"ok": code == 0, "auth": True, "output": tail((out + "\n" + err).strip(), 40)}

    return {"ok": False, "auth": True, "output": "gerenciador não suportado: " + manager}


def _journal_disk_mb():
    if not shutil.which("journalctl"):
        return 0.0
    _, out, _ = run_cmd_raw(["journalctl", "--disk-usage"], timeout=3.0)
    return round(parse_size_to_mb(out), 1)


def _docker_reclaimable_mb(timeout=4.5):
    if not shutil.which("docker"):
        return 0.0, 0
    code, out, _ = run_cmd_raw(["docker", "system", "df", "--format", "{{json .}}"], timeout=timeout)
    if code != 0 or not out.strip():
        return 0.0, 0
    total_mb = 0.0
    count = 0
    for line in out.splitlines():
        try:
            row = json.loads(line)
        except ValueError:
            continue
        mb = parse_size_to_mb(row.get("Reclaimable", ""))
        if mb > 0:
            total_mb += mb
            try:
                count += max(1, int(row.get("TotalCount") or 0) - int(row.get("Active") or 0))
            except ValueError:
                count += 1
    return round(total_mb, 1), count


def _tmp_user_old_scan(hours=24):
    tmp_dir = "/tmp"
    cutoff = time.time() - hours * 3600
    old_paths = []
    total_mb = 0.0
    try:
        names = os.listdir(tmp_dir)
    except OSError:
        return 0.0, 0, []
    for name in names:
        if name.startswith(("homelab-", ".X", "ssh-", "systemd-private-")):
            continue
        full = os.path.join(tmp_dir, name)
        try:
            st = os.lstat(full)
            if st.st_uid != uid or st.st_mtime >= cutoff:
                continue
            if os.path.islink(full) or os.path.isfile(full):
                old_paths.append(full)
                total_mb += st.st_size / (1024.0 * 1024.0)
            elif os.path.isdir(full):
                old_paths.append(full)
                total_mb += du_mb(full, timeout=1.5)
        except OSError:
            continue
    return round(total_mb, 1), len(old_paths), old_paths


def cmd_cleanup_scan(p):
    from concurrent.futures import ThreadPoolExecutor

    apt_cache = "/var/cache/apt/archives"
    user_cache = os.path.join(HOME, ".cache")
    npm_paths = [os.path.join(HOME, ".npm"), os.path.join(HOME, ".pnpm-store")]
    trash_dir = os.path.join(HOME, ".local/share/Trash")

    top_candidates = []
    if os.path.isdir(HOME):
        try:
            for name in os.listdir(HOME):
                if name.startswith(".") and name not in (".cache", ".local"):
                    continue
                full = os.path.join(HOME, name)
                if os.path.isdir(full) and not os.path.islink(full):
                    top_candidates.append((name, full))
        except OSError:
            pass
    if os.path.isdir("/var/lib/docker") and os.access("/var/lib/docker", os.R_OK):
        top_candidates.append(("docker (/var/lib/docker)", "/var/lib/docker"))
    if os.path.isdir("/mnt"):
        try:
            for name in os.listdir("/mnt"):
                full = os.path.join("/mnt", name)
                if os.path.isdir(full) and not os.path.islink(full):
                    top_candidates.append(("/mnt/" + name, full))
        except OSError:
            pass

    def scan_npm():
        total = sum(du_mb(d, timeout=2.5) for d in npm_paths if os.path.exists(d))
        cnt = sum(dir_entry_count(d) for d in npm_paths if os.path.isdir(d))
        first_path = next((d for d in npm_paths if os.path.exists(d)), npm_paths[0])
        return round(total, 1), cnt, first_path

    with ThreadPoolExecutor(max_workers=10) as ex:
        f_apt = ex.submit(du_mb, apt_cache, 2.5)
        f_journal = ex.submit(_journal_disk_mb)
        f_docker = ex.submit(_docker_reclaimable_mb, 4.5)
        f_ucache = ex.submit(du_mb, user_cache, 3.5)
        f_npm = ex.submit(scan_npm)
        f_tmp = ex.submit(_tmp_user_old_scan, 24)
        f_trash = ex.submit(du_mb, trash_dir, 2.0)
        f_tops = [(label, path, ex.submit(du_mb, path, 2.5)) for label, path in top_candidates]

        apt_mb = f_apt.result()
        journal_mb = f_journal.result()
        docker_mb, docker_cnt = f_docker.result()
        ucache_mb = f_ucache.result()
        npm_mb, npm_cnt, npm_path = f_npm.result()
        tmp_mb, tmp_cnt, _ = f_tmp.result()
        trash_mb = f_trash.result()

        top_folders = []
        for label, path, fut in f_tops:
            try:
                sz = fut.result()
                if sz >= 1.0:
                    top_folders.append({"name": label, "path": path, "sizeMB": sz})
            except Exception:
                pass

    raw_categories = [
        {
            "id": "apt-cache",
            "title": "Cache de Pacotes APT",
            "subtitle": "/var/cache/apt/archives",
            "icon": "archivebox.fill",
            "sizeMB": apt_mb,
            "itemCount": dir_entry_count(apt_cache),
            "safe": True,
            "path": apt_cache,
            "detail": "Pacotes .deb baixados durante atualizações do sistema.",
            "minMB": 0.5,
        },
        {
            "id": "journal-logs",
            "title": "Logs do Systemd (Journal)",
            "subtitle": "journalctl --vacuum-size=100M",
            "icon": "doc.text.fill",
            "sizeMB": journal_mb,
            "itemCount": 1 if journal_mb > 0 else 0,
            "safe": True,
            "path": "/var/log/journal",
            "detail": "Logs arquivados do systemd; limpeza mantém os últimos 100 MB.",
            "minMB": 1.0,
        },
        {
            "id": "docker-reclaim",
            "title": "Docker Reclamável",
            "subtitle": "Imagens, volumes e cache de build órfãos",
            "icon": "shippingbox.circle.fill",
            "sizeMB": docker_mb,
            "itemCount": docker_cnt,
            "safe": True,
            "path": "docker",
            "detail": "Espaço liberável via docker system prune.",
            "minMB": 1.0,
        },
        {
            "id": "user-cache",
            "title": "Caches do Usuário",
            "subtitle": "~/.cache",
            "icon": "internaldrive.fill",
            "sizeMB": ucache_mb,
            "itemCount": dir_entry_count(user_cache),
            "safe": True,
            "path": user_cache,
            "detail": "Caches temporários de ferramentas, Python, browsers e builds.",
            "minMB": 0.5,
        },
        {
            "id": "npm-cache",
            "title": "Caches JS (npm / pnpm)",
            "subtitle": "~/.npm · ~/.pnpm-store",
            "icon": "cube.fill",
            "sizeMB": npm_mb,
            "itemCount": npm_cnt,
            "safe": True,
            "path": npm_path,
            "detail": "Pacotes em cache de npm e pnpm.",
            "minMB": 0.5,
        },
        {
            "id": "tmp-files",
            "title": "Arquivos Temporários (+24h)",
            "subtitle": "/tmp (usuário atual)",
            "icon": "clock.arrow.circlepath",
            "sizeMB": tmp_mb,
            "itemCount": tmp_cnt,
            "safe": True,
            "path": "/tmp",
            "detail": "Arquivos temporários do seu usuário em /tmp com mais de 24 horas.",
            "minMB": 0.5,
        },
        {
            "id": "trash",
            "title": "Lixeira",
            "subtitle": "~/.local/share/Trash",
            "icon": "trash.fill",
            "sizeMB": trash_mb,
            "itemCount": dir_entry_count(os.path.join(trash_dir, "files")),
            "safe": False,
            "path": trash_dir,
            "detail": "Itens na Lixeira do usuário. Requer seleção explícita.",
            "minMB": 1.0,
        },
    ]

    categories = []
    for c in raw_categories:
        min_mb = c.pop("minMB", 0.5)
        if c["sizeMB"] >= min_mb:
            categories.append(c)
    categories.sort(key=lambda c: -c["sizeMB"])
    top_folders.sort(key=lambda f: -f["sizeMB"])

    maintenance = [
        {
            "id": "drop-caches",
            "title": "Liberar PageCache da RAM",
            "subtitle": "Executa sync e limpa page cache do kernel Linux",
            "icon": "memorychip",
            "needsSudo": True,
        },
        {
            "id": "apt-clean",
            "title": "APT Autoremove & Autoclean",
            "subtitle": "Remove pacotes órfãos e cache antigo do APT",
            "icon": "archivebox.fill",
            "needsSudo": True,
        },
        {
            "id": "journal-vacuum",
            "title": "Compactar Logs do Systemd (100 MB)",
            "subtitle": "Mantém apenas os últimos 100 MB do journalctl",
            "icon": "doc.text.fill",
            "needsSudo": True,
        },
        {
            "id": "docker-prune",
            "title": "Docker System Prune",
            "subtitle": "Remove containers parados, imagens órfãs e cache de build",
            "icon": "shippingbox.circle.fill",
            "needsSudo": False,
        },
        {
            "id": "reset-failed",
            "title": "Limpar Unidades Systemd com Falha",
            "subtitle": "Reseta o estado de serviços com erro no systemd",
            "icon": "arrow.clockwise.circle",
            "needsSudo": True,
        },
    ]

    return {
        "totalReclaimableMB": round(sum(c["sizeMB"] for c in categories), 1),
        "scannedAt": int(time.time()),
        "categories": categories,
        "maintenance": maintenance,
        "topFolders": top_folders[:12],
    }


def _parse_docker_reclaimed(output):
    m = re.search(r"Total reclaimed space:\s*([^\n]+)", output or "", re.I)
    return round(parse_size_to_mb(m.group(1)), 1) if m else 0.0


def cmd_cleanup_run(p):
    maintenance_id = (p.get("maintenanceId") or "").strip()
    ids = p.get("ids") or []
    password = p.get("password", "")

    if maintenance_id:
        if maintenance_id == "drop-caches":
            if not sudo_check(password):
                return {"ok": False, "auth": False, "freedMB": 0.0, "output": ""}
            code, out = sudo_run(password, ["sh", "-c", "sync && echo 3 > /proc/sys/vm/drop_caches"], timeout=30)
            return {"ok": code == 0, "auth": True, "freedMB": 0.0, "output": tail(out, 20) or "PageCache liberado."}
        if maintenance_id == "apt-clean":
            if not sudo_check(password):
                return {"ok": False, "auth": False, "freedMB": 0.0, "output": ""}
            before = du_mb("/var/cache/apt/archives", timeout=3.0)
            env = {"DEBIAN_FRONTEND": "noninteractive"}
            c1, o1 = sudo_run(password, ["apt-get", "autoremove", "-y"], timeout=180, extra_env=env)
            c2, o2 = sudo_run(password, ["apt-get", "autoclean", "-y"], timeout=60, extra_env=env)
            after = du_mb("/var/cache/apt/archives", timeout=3.0)
            return {"ok": c1 == 0 and c2 == 0, "auth": True, "freedMB": round(max(0.0, before - after), 1), "output": tail((o1 + "\n" + o2).strip(), 30)}
        if maintenance_id == "journal-vacuum":
            if not sudo_check(password):
                return {"ok": False, "auth": False, "freedMB": 0.0, "output": ""}
            before = _journal_disk_mb()
            code, out = sudo_run(password, ["journalctl", "--vacuum-size=100M"], timeout=60)
            after = _journal_disk_mb()
            return {"ok": code == 0, "auth": True, "freedMB": round(max(0.0, before - after), 1), "output": tail(out, 30)}
        if maintenance_id == "docker-prune":
            code, out = docker("system", "prune", "-f", timeout=180)
            return {"ok": code == 0, "auth": True, "freedMB": _parse_docker_reclaimed(out), "output": tail(out, 30)}
        if maintenance_id == "reset-failed":
            if not sudo_check(password):
                return {"ok": False, "auth": False, "freedMB": 0.0, "output": ""}
            c1, o1 = sudo_run(password, ["systemctl", "reset-failed"], timeout=30)
            run_cmd_raw(["systemctl", "--user", "reset-failed"], timeout=15)
            return {"ok": c1 == 0, "auth": True, "freedMB": 0.0, "output": tail(o1, 20) or "Unidades com falha resetadas."}
        return {"ok": False, "auth": True, "freedMB": 0.0, "output": "ação de manutenção inválida: " + maintenance_id}

    if not isinstance(ids, list) or not ids:
        return {"ok": False, "auth": True, "freedMB": 0.0, "output": "nenhuma categoria selecionada"}

    needs_sudo_ids = {"apt-cache", "journal-logs"}
    if any(cid in needs_sudo_ids for cid in ids):
        if not sudo_check(password):
            return {"ok": False, "auth": False, "freedMB": 0.0, "output": ""}

    total_freed = 0.0
    logs = []
    ok_all = True

    for cid in ids:
        if cid == "apt-cache":
            before = du_mb("/var/cache/apt/archives", timeout=3.0)
            code, out = sudo_run(password, ["apt-get", "clean"], timeout=60, extra_env={"DEBIAN_FRONTEND": "noninteractive"})
            after = du_mb("/var/cache/apt/archives", timeout=3.0)
            freed = round(max(0.0, before - after), 1)
            total_freed += freed
            if code != 0:
                ok_all = False
                logs.append("APT Cache falhou: " + tail(out, 3))
            else:
                logs.append("Cache APT: %.1f MB liberados" % freed)
        elif cid == "journal-logs":
            before = _journal_disk_mb()
            code, out = sudo_run(password, ["journalctl", "--vacuum-size=100M"], timeout=60)
            after = _journal_disk_mb()
            freed = round(max(0.0, before - after), 1)
            total_freed += freed
            if code != 0:
                ok_all = False
                logs.append("Journal falhou: " + tail(out, 3))
            else:
                logs.append("Logs do Systemd: %.1f MB liberados" % freed)
        elif cid == "docker-reclaim":
            code, out = docker("system", "prune", "-f", timeout=180)
            freed = _parse_docker_reclaimed(out)
            total_freed += freed
            if code != 0:
                ok_all = False
                logs.append("Docker Prune falhou: " + tail(out, 3))
            else:
                logs.append("Docker Prune: %.1f MB liberados" % freed)
        elif cid == "user-cache":
            freed, cnt = clean_dir_contents(os.path.join(HOME, ".cache"))
            total_freed += freed
            logs.append("Caches do Usuário: %.1f MB liberados (%d itens)" % (freed, cnt))
        elif cid == "npm-cache":
            freed = 0.0
            cnt = 0
            for d in (os.path.join(HOME, ".npm"), os.path.join(HOME, ".pnpm-store")):
                f, c = clean_dir_contents(d)
                freed += f
                cnt += c
            total_freed += freed
            logs.append("Caches JS: %.1f MB liberados (%d itens)" % (freed, cnt))
        elif cid == "tmp-files":
            before_mb, _, old_paths = _tmp_user_old_scan(24)
            removed = 0
            for full in old_paths:
                try:
                    if os.path.islink(full) or os.path.isfile(full):
                        os.unlink(full)
                        removed += 1
                    elif os.path.isdir(full):
                        shutil.rmtree(full, ignore_errors=True)
                        removed += 1
                except OSError:
                    pass
            after_mb, _, _ = _tmp_user_old_scan(24)
            freed = round(max(0.0, before_mb - after_mb), 1)
            total_freed += freed
            logs.append("Temporários /tmp: %.1f MB liberados (%d itens)" % (freed, removed))
        elif cid == "trash":
            trash_dir = os.path.join(HOME, ".local/share/Trash")
            before = du_mb(trash_dir, timeout=3.0)
            cnt = 0
            for sub in ("files", "info"):
                _, c = clean_dir_contents(os.path.join(trash_dir, sub))
                cnt += c
            after = du_mb(trash_dir, timeout=3.0)
            freed = round(max(0.0, before - after), 1)
            total_freed += freed
            logs.append("Lixeira: %.1f MB liberados (%d itens)" % (freed, cnt))
        else:
            ok_all = False
            logs.append("Categoria desconhecida ignorada: " + str(cid))

    return {"ok": ok_all, "auth": True, "freedMB": round(total_freed, 1), "output": "\n".join(logs)}


# ----------------------------------------------------------------- AI Agents Hub

_ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")

AI_CLI_CATALOG = [
    {
        "id": "claude",
        "name": "Claude Code",
        "kind": "cli",
        "bins": ("claude",),
        "procs": ("claude",),
        "canRunPrompt": True,
        "canInstall": True,
        "canUpdate": True,
        "canLaunch": False,
        "installHint": "curl -fsSL https://claude.ai/install.sh | bash",
        "updateHint": "claude update",
        "icon": "sparkles",
        "accent": "#F59E0B",
    },
    {
        "id": "codex",
        "name": "Codex CLI",
        "kind": "cli",
        "bins": ("codex",),
        "procs": ("codex",),
        "canRunPrompt": True,
        "canInstall": True,
        "canUpdate": True,
        "canLaunch": False,
        "installHint": "npm install -g @openai/codex",
        "updateHint": "npm install -g @openai/codex@latest",
        "icon": "terminal",
        "accent": "#22C55E",
    },
    {
        "id": "opencode",
        "name": "OpenCode",
        "kind": "cli",
        "bins": ("opencode",),
        "procs": ("opencode",),
        "canRunPrompt": True,
        "canInstall": True,
        "canUpdate": True,
        "canLaunch": False,
        "installHint": "curl -fsSL https://opencode.ai/install | bash",
        "updateHint": "opencode upgrade",
        "icon": "chevron.left.forwardslash.chevron.right",
        "accent": "#38BDF8",
    },
    {
        "id": "gemini",
        "name": "Gemini CLI",
        "kind": "cli",
        "bins": ("gemini",),
        "procs": ("gemini",),
        "canRunPrompt": True,
        "canInstall": True,
        "canUpdate": True,
        "canLaunch": False,
        "installHint": "npm install -g @google/gemini-cli",
        "updateHint": "npm install -g @google/gemini-cli@latest",
        "icon": "wand.and.stars",
        "accent": "#60A5FA",
    },
    {
        "id": "antigravity",
        "name": "Antigravity (AGY)",
        "kind": "cli",
        "bins": ("agy", "antigravity"),
        "procs": ("agy", "antigravity", "antigravity-acp"),
        "canRunPrompt": False,
        "canInstall": False,
        "canUpdate": False,
        "canLaunch": False,
        "installHint": "Disponível como provedor ACP no T3 Code",
        "updateHint": "Gerenciado pelo T3 Code",
        "icon": "atom",
        "accent": "#A855F7",
    },
    {
        "id": "t3",
        "name": "T3 Code CLI",
        "kind": "cli",
        "bins": ("t3",),
        "procs": ("t3",),
        "canRunPrompt": False,
        "canInstall": False,
        "canUpdate": False,
        "canLaunch": False,
        "installHint": "Instale o T3 Code CLI pelo instalador oficial",
        "updateHint": "Atualize pelo instalador do T3 Code",
        "icon": "bolt.fill",
        "accent": "#EC4899",
    },
    {
        "id": "cline",
        "name": "Cline CLI",
        "kind": "cli",
        "bins": ("cline",),
        "procs": ("cline",),
        "canRunPrompt": True,
        "canInstall": True,
        "canUpdate": True,
        "canLaunch": False,
        "installHint": "npm install -g cline",
        "updateHint": "npm install -g cline@latest",
        "icon": "cpu",
        "accent": "#14B8A6",
    },
    {
        "id": "copilot",
        "name": "GitHub Copilot CLI",
        "kind": "cli",
        "bins": ("copilot",),
        "procs": ("copilot",),
        "canRunPrompt": True,
        "canInstall": True,
        "canUpdate": True,
        "canLaunch": False,
        "installHint": "npm install -g @github/copilot",
        "updateHint": "npm install -g @github/copilot@latest",
        "icon": "airplane",
        "accent": "#6366F1",
    },
    {
        "id": "pi",
        "name": "Pi Coding Agent",
        "kind": "cli",
        "bins": ("pi",),
        "procs": ("pi",),
        "canRunPrompt": True,
        "canInstall": True,
        "canUpdate": True,
        "canLaunch": False,
        "installHint": "npm install -g @earendil-works/pi-coding-agent",
        "updateHint": "npm install -g @earendil-works/pi-coding-agent@latest",
        "icon": "function",
        "accent": "#F97316",
    },
    {
        "id": "grok",
        "name": "Grok CLI",
        "kind": "cli",
        "bins": ("grok",),
        "procs": ("grok",),
        "canRunPrompt": True,
        "canInstall": True,
        "canUpdate": True,
        "canLaunch": False,
        "installHint": "npm install -g @vibe-kit/grok-cli",
        "updateHint": "npm install -g @vibe-kit/grok-cli@latest",
        "icon": "bolt.circle",
        "accent": "#E5E7EB",
    },
    {
        "id": "ollama",
        "name": "Ollama",
        "kind": "service",
        "bins": ("ollama",),
        "procs": ("ollama",),
        "canRunPrompt": True,
        "canInstall": True,
        "canUpdate": True,
        "canLaunch": False,
        "installHint": "curl -fsSL https://ollama.com/install.sh | sh",
        "updateHint": "curl -fsSL https://ollama.com/install.sh | sh",
        "icon": "server.rack",
        "accent": "#10B981",
    },
]


def _ai_default_cwd():
    for candidate in (
        "~/Developer/personal/homelab",
        os.path.join(HOME, "Developer", "personal", "homelab"),
    ):
        if os.path.isdir(candidate):
            return candidate
    return HOME


def _ai_which(*names):
    for name in names:
        if os.path.isabs(name) and os.access(name, os.X_OK):
            return name
        found = shutil.which(name)
        if found:
            return found
    return None


def _ai_running_basenames():
    raw = sh("ps", "-eo", "comm=", timeout=3)
    return {os.path.basename(l.strip()).lower() for l in raw.splitlines() if l.strip()}


def _ai_detect_manager(path):
    if not path:
        return None
    real = os.path.realpath(path)
    if ".local/share/mise" in path or "/mise/" in real:
        return "mise"
    if "/opt/homebrew/" in path or "/opt/homebrew/" in real or "/Cellar/" in real:
        return "brew"
    if "node_modules" in real or "npm-global" in path or "npm-global" in real:
        return "npm"
    if path.startswith("/usr/bin/"):
        return "system"
    return "native"


def _ai_probe_version(binary_path, agent_id, timeout=3):
    try:
        r = subprocess.run(
            [binary_path, "--version"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=timeout,
            errors="replace",
        )
        stdout = (r.stdout or "").strip()
        stderr = (r.stderr or "").strip()
        combined = (stdout + "\n" + stderr).strip()
        if agent_id == "copilot":
            real = os.path.realpath(binary_path)
            if "was not found" in combined.lower() and (r.returncode != 0 or "copilot-shim" in real):
                return None, False
        raw = stdout or stderr
        if not raw:
            return None, True
        line = ""
        for cand in raw.splitlines():
            cleaned = _ANSI_RE.sub("", cand).strip()
            if cleaned:
                line = cleaned
                break
        if agent_id == "copilot" and ". Run '" in line:
            line = line.split(". Run '", 1)[0].strip().rstrip(".")
        return (line[:80] if line else None), True
    except subprocess.TimeoutExpired:
        return None, True
    except Exception:
        return None, True


def _ai_probe_cli_entry(spec, basenames):
    aid = spec["id"]
    binary = _ai_which(*spec["bins"])
    installed = False
    version = None
    path = None
    manager = None
    can_run_prompt = spec["canRunPrompt"]
    can_install = spec["canInstall"]
    can_update = spec["canUpdate"]
    can_launch = spec["canLaunch"]
    install_hint = spec["installHint"]
    update_hint = spec["updateHint"]

    if binary:
        ver, valid = _ai_probe_version(binary, aid, timeout=3)
        if valid:
            installed = True
            version = ver
            path = binary
            manager = _ai_detect_manager(binary)

    if aid == "antigravity":
        if installed:
            can_run_prompt = True
            can_update = True
            can_install = False
            can_launch = False
        else:
            t3_provider_dir = os.path.join(HOME, ".t3", "userdata", "providers", "antigravity")
            if os.path.isdir(t3_provider_dir):
                installed = True
                path = t3_provider_dir
                manager = "t3-provider"
                version = "ACP Provider"
            can_run_prompt = False
            can_update = False
            can_install = False
            can_launch = False
    elif aid == "gemini" and manager == "mise":
        update_hint = "mise upgrade gemini-cli"
    elif aid == "claude" and manager == "npm":
        update_hint = "npm install -g @anthropic-ai/claude-code@latest"

    running = any(p in basenames for p in spec["procs"])

    return {
        "id": aid,
        "name": spec["name"],
        "kind": spec["kind"],
        "installed": installed,
        "version": version,
        "path": path,
        "manager": manager,
        "running": running,
        "canRunPrompt": can_run_prompt,
        "canUpdate": can_update,
        "canInstall": can_install,
        "canLaunch": can_launch,
        "installHint": install_hint,
        "updateHint": update_hint,
        "icon": spec["icon"],
        "accent": spec["accent"],
    }


def cmd_ai_agents(p):
    basenames = _ai_running_basenames()
    agents = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=12) as pool:
        cli_futs = [pool.submit(_ai_probe_cli_entry, spec, basenames) for spec in AI_CLI_CATALOG]
        for fut in cli_futs:
            agents.append(fut.result())
    return {"defaultCwd": _ai_default_cwd(), "agents": agents}


def _ai_run_argv(argv, timeout=240, cwd=None):
    try:
        r = subprocess.run(
            argv,
            cwd=cwd,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=timeout,
            errors="replace",
        )
        out = (r.stdout or "")
        err = (r.stderr or "")
        combined = (out + ("\n" if out and err else "") + err).strip()
        return r.returncode, combined[-24000:]
    except subprocess.TimeoutExpired:
        return 124, "Tempo esgotado após %ds" % timeout
    except OSError as e:
        return 127, str(e)


def _ai_reread_version(agent_id):
    spec = next((s for s in AI_CLI_CATALOG if s["id"] == agent_id), None)
    if not spec:
        return None
    binary = _ai_which(*spec["bins"])
    if not binary:
        return None
    ver, valid = _ai_probe_version(binary, agent_id, timeout=3)
    return ver if valid else None


def cmd_ai_agent_action(p):
    t0 = time.time()
    agent_id = (p.get("id") or "").strip()
    action = (p.get("action") or "").strip()

    def reply(ok, output="", version=None, error=None):
        res = {
            "ok": bool(ok),
            "output": output or "",
            "durationMs": int((time.time() - t0) * 1000),
        }
        if version:
            res["version"] = version
        if error:
            res["error"] = error
        return res

    if action not in ("install", "update", "launch", "prompt"):
        return reply(False, error="Ação inválida: %s" % action)

    cli_spec = next((s for s in AI_CLI_CATALOG if s["id"] == agent_id), None)
    if not cli_spec:
        return reply(False, error="Agente desconhecido: %s" % agent_id)

    if action == "launch":
        return reply(False, output="Abrir aplicativos desktop só está disponível no macOS.", error="Abrir aplicativos desktop só está disponível no macOS.")

    if action == "install":
        npm = _ai_which("npm")
        cmd = None
        if agent_id == "claude":
            cmd = ["bash", "-lc", "curl -fsSL https://claude.ai/install.sh | bash"]
        elif agent_id == "codex":
            if not npm:
                return reply(False, error="npm não encontrado no PATH.")
            cmd = [npm, "install", "-g", "@openai/codex"]
        elif agent_id == "opencode":
            cmd = ["bash", "-lc", "curl -fsSL https://opencode.ai/install | bash"]
        elif agent_id == "gemini":
            if not npm:
                return reply(False, error="npm não encontrado no PATH.")
            cmd = [npm, "install", "-g", "@google/gemini-cli"]
        elif agent_id == "cline":
            if not npm:
                return reply(False, error="npm não encontrado no PATH.")
            cmd = [npm, "install", "-g", "cline"]
        elif agent_id == "copilot":
            if not npm:
                return reply(False, error="npm não encontrado no PATH.")
            cmd = [npm, "install", "-g", "@github/copilot"]
        elif agent_id == "pi":
            if not npm:
                return reply(False, error="npm não encontrado no PATH.")
            cmd = [npm, "install", "-g", "@earendil-works/pi-coding-agent"]
        elif agent_id == "grok":
            if not npm:
                return reply(False, error="npm não encontrado no PATH.")
            cmd = [npm, "install", "-g", "@vibe-kit/grok-cli"]
        elif agent_id == "ollama":
            cmd = ["sh", "-c", "curl -fsSL https://ollama.com/install.sh | sh"]
        else:
            return reply(False, error="Instalação automática não suportada para %s no Linux." % agent_id)

        code, out = _ai_run_argv(cmd, timeout=240)
        new_ver = _ai_reread_version(agent_id) if code == 0 else None
        if code == 0:
            return reply(True, output=out or "Instalação concluída.", version=new_ver)
        return reply(False, output=out, error=out.splitlines()[-1] if out else ("Falha na instalação (exit %d)" % code))

    if action == "update":
        binary = _ai_which(*cli_spec["bins"])
        manager = _ai_detect_manager(binary) if binary else None
        npm = _ai_which("npm")
        mise = _ai_which("mise")

        code, out = 1, ""
        if agent_id == "claude":
            if binary and manager != "npm":
                code, out = _ai_run_argv([binary, "update"], timeout=240)
                if code != 0 and npm:
                    code, out = _ai_run_argv([npm, "install", "-g", "@anthropic-ai/claude-code@latest"], timeout=240)
            elif npm:
                code, out = _ai_run_argv([npm, "install", "-g", "@anthropic-ai/claude-code@latest"], timeout=240)
            else:
                return reply(False, error="claude e npm não encontrados.")
        elif agent_id == "codex":
            if not npm:
                return reply(False, error="npm não encontrado no PATH.")
            code, out = _ai_run_argv([npm, "install", "-g", "@openai/codex@latest"], timeout=240)
        elif agent_id == "opencode":
            if binary and manager != "npm":
                code, out = _ai_run_argv([binary, "upgrade"], timeout=240)
                if code != 0:
                    code, out = _ai_run_argv(["bash", "-lc", "curl -fsSL https://opencode.ai/install | bash"], timeout=240)
            else:
                code, out = _ai_run_argv(["bash", "-lc", "curl -fsSL https://opencode.ai/install | bash"], timeout=240)
        elif agent_id == "gemini":
            if manager == "mise" and mise:
                code, out = _ai_run_argv([mise, "upgrade", "gemini-cli"], timeout=240)
            elif npm:
                code, out = _ai_run_argv([npm, "install", "-g", "@google/gemini-cli@latest"], timeout=240)
            else:
                return reply(False, error="mise e npm não encontrados.")
        elif agent_id == "cline":
            if not npm:
                return reply(False, error="npm não encontrado no PATH.")
            code, out = _ai_run_argv([npm, "install", "-g", "cline@latest"], timeout=240)
        elif agent_id == "copilot":
            if not npm:
                return reply(False, error="npm não encontrado no PATH.")
            code, out = _ai_run_argv([npm, "install", "-g", "@github/copilot@latest"], timeout=240)
        elif agent_id == "pi":
            if not npm:
                return reply(False, error="npm não encontrado no PATH.")
            code, out = _ai_run_argv([npm, "install", "-g", "@earendil-works/pi-coding-agent@latest"], timeout=240)
        elif agent_id == "grok":
            if not npm:
                return reply(False, error="npm não encontrado no PATH.")
            code, out = _ai_run_argv([npm, "install", "-g", "@vibe-kit/grok-cli@latest"], timeout=240)
        elif agent_id == "ollama":
            code, out = _ai_run_argv(["sh", "-c", "curl -fsSL https://ollama.com/install.sh | sh"], timeout=240)
        else:
            return reply(False, error="Atualização automática não suportada para %s no Linux." % agent_id)

        new_ver = _ai_reread_version(agent_id)
        if code == 0:
            return reply(True, output=out or "Atualização concluída.", version=new_ver)
        return reply(False, output=out, version=new_ver, error=out.splitlines()[-1] if out else ("Falha na atualização (exit %d)" % code))

    if action == "prompt":
        prompt = (p.get("prompt") or "").strip()
        if not prompt:
            return reply(False, error="Prompt vazio.")
        if agent_id == "t3":
            return reply(False, error="Execução de prompt não suportada para %s." % agent_id)

        binary = _ai_which(*cli_spec["bins"])
        if not binary:
            return reply(False, error="Agente '%s' não está instalado." % agent_id)
        if agent_id == "copilot":
            _, valid = _ai_probe_version(binary, "copilot", timeout=3)
            if not valid:
                return reply(False, error="GitHub Copilot CLI não está instalado.")

        req_cwd = (p.get("cwd") or "").strip()
        cwd = os.path.abspath(os.path.expanduser(req_cwd)) if req_cwd else _ai_default_cwd()
        if not os.path.isdir(cwd):
            cwd = _ai_default_cwd()

        try:
            timeout = min(max(int(p.get("timeout") or 120), 10), 180)
        except (TypeError, ValueError):
            timeout = 120

        if agent_id == "claude":
            argv = [binary, "-p", prompt]
        elif agent_id == "codex":
            argv = [binary, "exec", prompt]
        elif agent_id == "opencode":
            argv = [binary, "run", prompt]
        elif agent_id == "gemini":
            argv = [binary, "-p", prompt]
        elif agent_id == "copilot":
            argv = [binary, "-p", prompt]
        elif agent_id == "cline":
            argv = [binary, prompt]
        elif agent_id == "pi":
            argv = [binary, "-p", prompt]
        elif agent_id == "grok":
            argv = [binary, "-p", prompt]
        elif agent_id == "antigravity":
            argv = [binary, "-p", prompt]
        elif agent_id == "ollama":
            lcode, lout = _ai_run_argv([binary, "list"], timeout=8)
            if lcode != 0:
                return reply(False, output=lout, error=lout or "Falha ao listar modelos do Ollama.")
            models = []
            for line in lout.splitlines()[1:]:
                parts = line.split()
                if parts:
                    models.append(parts[0])
            if not models:
                return reply(False, error="Nenhum modelo local encontrado no Ollama.")
            model = next((m for m in models if "embed" not in m.lower()), models[0])
            argv = [binary, "run", model, prompt]
        else:
            return reply(False, error="Execução de prompt não suportada para %s." % agent_id)

        code, out = _ai_run_argv(argv, timeout=timeout, cwd=cwd)
        if code == 0:
            return reply(True, output=out)
        return reply(False, output=out, error=out.splitlines()[-1] if out else ("Comando falhou (exit %d)" % code))

    return reply(False, error="Ação não tratada.")


# ----------------------------------------- LAN / WoL / Power / FileVault bridge

LAN_DEVICES_PATH = os.path.expanduser("~/.config/homelab-agent/lan-devices.json")
HOMELAB_TOKEN_PATH = os.path.expanduser("~/.config/homelab-agent/token")
LAN_MAC_RE = re.compile(r"^[0-9A-Fa-f]{2}([:-][0-9A-Fa-f]{2}){5}$")
LAN_IPV4_RE = re.compile(r"^(?:\d{1,3}\.){3}\d{1,3}$")
LAN_USER_RE = re.compile(r"^[A-Za-z0-9._-]{1,64}$")

DEFAULT_LAN_DEVICES = [
    {
        "id": "gateway",
        "name": "ISP Router",
        "hostname": "vivo-fibra",
        "ip": "192.168.1.1",
        "altIps": [],
        "mac": "02:00:00:00:00:10",
        "altMacs": [],
        "vendor": "MitraStar Technology Corp.",
        "role": "gateway",
        "tailscaleIp": None,
        "tailscaleName": None,
        "wolCapable": False,
        "managedHost": None,
        "sshAlias": None,
        "sshUser": None,
        "capabilities": ["ping"],
        "known": True,
        "lastSeen": None,
    },
    {
        "id": "ap",
        "name": "WiFi AP",
        "hostname": "archer-ax73",
        "ip": "192.168.1.2",
        "altIps": [],
        "mac": "02:00:00:00:00:11",
        "altMacs": [],
        "vendor": "TP-Link",
        "role": "ap",
        "tailscaleIp": None,
        "tailscaleName": None,
        "wolCapable": False,
        "managedHost": None,
        "sshAlias": None,
        "sshUser": None,
        "capabilities": ["ping"],
        "known": True,
        "lastSeen": None,
    },
    {
        "id": "homelab",
        "name": "DemoHomeLab",
        "hostname": "DemoHomeLab",
        "ip": "192.168.1.38",
        "altIps": ["192.168.1.160"],
        "mac": "02:AA:BB:00:00:01",
        "altMacs": ["02:00:00:00:00:02"],
        "vendor": "GIGA-BYTE / Intel",
        "role": "server",
        "tailscaleIp": "100.64.0.10",
        "tailscaleName": "demo-homelab",
        "wolCapable": True,
        "managedHost": "homelab",
        "sshAlias": "homelab",
        "sshUser": "admin",
        "capabilities": ["ping", "wake", "suspend", "reboot", "poweroff"],
        "known": True,
        "lastSeen": None,
    },
    {
        "id": "mac",
        "name": "Mac mini M4",
        "hostname": "Demo-Mac-mini",
        "ip": "192.168.1.49",
        "altIps": ["192.168.1.77"],
        "mac": "02:00:00:00:00:03",
        "altMacs": ["02:00:00:00:00:12"],
        "vendor": "Apple",
        "role": "workstation",
        "tailscaleIp": "100.64.0.30",
        "tailscaleName": "demo-mac",
        "wolCapable": True,
        "managedHost": "mac",
        "sshAlias": "mac",
        "sshUser": "user",
        "capabilities": ["ping", "wake", "suspend", "reboot", "poweroff", "unlock-filevault"],
        "known": True,
        "lastSeen": None,
    },
    {
        "id": "rpi",
        "name": "DemoRPi",
        "hostname": "DemoRPi",
        "ip": "192.168.1.123",
        "altIps": [],
        "mac": "02:00:00:00:00:13",
        "altMacs": [],
        "vendor": "Raspberry Pi Foundation",
        "role": "bridge",
        "tailscaleIp": "100.64.0.20",
        "tailscaleName": "demo-rpi",
        "wolCapable": False,
        "managedHost": "rpi",
        "sshAlias": None,
        "sshUser": "admin",
        "capabilities": ["ping", "reboot", "poweroff"],
        "known": True,
        "lastSeen": None,
    },
    {
        "id": "s24",
        "name": "Galaxy S24",
        "hostname": "demo-s24",
        "ip": "192.168.1.7",
        "altIps": [],
        "mac": "02:00:00:00:00:14",
        "altMacs": [],
        "vendor": "Samsung",
        "role": "mobile",
        "tailscaleIp": "100.64.0.40",
        "tailscaleName": "demo-s24",
        "wolCapable": False,
        "managedHost": None,
        "sshAlias": None,
        "sshUser": None,
        "capabilities": ["ping"],
        "known": True,
        "lastSeen": None,
    },
    {
        "id": "tv",
        "name": "TV Sala",
        "hostname": "DEMO-TV-55",
        "ip": "192.168.1.150",
        "altIps": [],
        "mac": "02:00:00:00:00:04",
        "altMacs": [],
        "vendor": "Samsung",
        "role": "tv",
        "tailscaleIp": None,
        "tailscaleName": None,
        "wolCapable": True,
        "managedHost": None,
        "sshAlias": None,
        "sshUser": None,
        "capabilities": ["ping", "wake", "tv-control"],
        "known": True,
        "lastSeen": None,
    },
    {
        "id": "lg-tv",
        "name": "LG webOS TV",
        "hostname": "LGwebOSTV",
        "ip": "192.168.1.94",
        "altIps": [],
        "mac": "02:00:00:00:00:05",
        "altMacs": [],
        "vendor": "LG Electronics",
        "role": "tv",
        "tailscaleIp": None,
        "tailscaleName": None,
        "wolCapable": True,
        "managedHost": None,
        "sshAlias": None,
        "sshUser": None,
        "capabilities": ["ping", "wake", "tv-control"],
        "known": True,
        "lastSeen": None,
    },
    {
        "id": "ps4",
        "name": "PS4-Demo (FW 11.52 · GoldHEN)",
        "hostname": "PS4-Demo",
        "ip": "192.168.1.92",
        "altIps": [],
        "mac": "02:00:00:00:00:06",
        "altMacs": [],
        "vendor": "Sony / Foxconn",
        "role": "console",
        "tailscaleIp": None,
        "tailscaleName": None,
        "wolCapable": False,
        "managedHost": None,
        "sshAlias": None,
        "sshUser": None,
        "capabilities": ["ping", "ftp", "binloader", "remote-play"],
        "known": True,
        "lastSeen": None,
    },
]


def _lan_now_iso():
    import datetime
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _lan_norm_mac(mac):
    if not mac:
        return ""
    text = str(mac).strip().replace("-", ":").upper()
    return text if LAN_MAC_RE.match(text) else ""


def _lan_valid_ip(ip):
    import ipaddress
    if not ip:
        return ""
    text = str(ip).strip()
    try:
        return str(ipaddress.IPv4Address(text))
    except Exception:
        return ""


def _lan_detect_network():
    import ipaddress
    default_dev = ""
    for line in sh("ip", "-4", "route", "show", "default", timeout=3).splitlines():
        parts = line.split()
        if "dev" in parts:
            idx = parts.index("dev")
            if idx + 1 < len(parts):
                cand = parts[idx + 1]
                if not cand.startswith(("tailscale", "docker", "br-", "veth", "virbr", "lo")):
                    default_dev = cand
                    break

    candidates = []
    for line in sh("ip", "-4", "-o", "addr", "show", "scope", "global", timeout=3).splitlines():
        parts = line.split()
        if len(parts) < 4:
            continue
        dev = parts[1]
        if dev.startswith(("tailscale", "docker", "br-", "veth", "virbr", "lo")):
            continue
        cidr = parts[3]
        try:
            iface = ipaddress.IPv4Interface(cidr)
        except Exception:
            continue
        candidates.append((dev != default_dev, dev, iface))

    candidates.sort(key=lambda item: (item[0], item[1]))
    if candidates:
        _, dev, iface = candidates[0]
        local_mac = ""
        try:
            with open("/sys/class/net/%s/address" % dev, "r", encoding="utf-8") as f:
                local_mac = _lan_norm_mac(f.read().strip())
        except OSError:
            pass
        return {
            "interface": dev,
            "localIp": str(iface.ip),
            "localMac": local_mac,
            "subnet": str(iface.network),
            "broadcast": str(iface.network.broadcast_address),
        }
    return {
        "interface": default_dev or "wlan0",
        "localIp": "",
        "localMac": "",
        "subnet": "192.168.1.0/24",
        "broadcast": "192.168.1.255",
    }


def _lan_infer_capabilities(dev):
    caps = ["ping"]
    if dev.get("wolCapable"):
        caps.append("wake")
    managed = dev.get("managedHost")
    role = dev.get("role")
    if managed in ("homelab", "mac"):
        for act in ("suspend", "reboot", "poweroff"):
            if act not in caps:
                caps.append(act)
    elif managed == "rpi" or role == "bridge":
        for act in ("reboot", "poweroff"):
            if act not in caps:
                caps.append(act)
    if managed == "mac" or role == "workstation":
        if "unlock-filevault" not in caps:
            caps.append("unlock-filevault")
    if role == "console" or dev.get("id") == "ps4":
        for act in ("ftp", "binloader", "remote-play"):
            if act not in caps:
                caps.append(act)
    if role == "tv":
        if "tv-control" not in caps:
            caps.append("tv-control")
    return caps


def _lan_normalize_entry(entry):
    d = dict(entry or {})
    mac = _lan_norm_mac(d.get("mac"))
    alt_macs = []
    for m in (d.get("altMacs") or []):
        nm = _lan_norm_mac(m)
        if nm and nm != mac and nm not in alt_macs:
            alt_macs.append(nm)
    ip = _lan_valid_ip(d.get("ip"))
    alt_ips = []
    for a in (d.get("altIps") or []):
        na = _lan_valid_ip(a)
        if na and na != ip and na not in alt_ips:
            alt_ips.append(na)
    dev_id = str(d.get("id") or "").strip()
    if not dev_id:
        slug_base = re.sub(r"[^a-z0-9]+", "-", str(d.get("name") or "").lower()).strip("-")
        dev_id = slug_base or (("lan-" + mac.replace(":", "").lower()) if mac else ("lan-" + ip.replace(".", "-")))
    managed = d.get("managedHost") or None
    if not managed and dev_id in ("homelab", "mac", "rpi"):
        managed = dev_id
    out = {
        "id": dev_id,
        "name": str(d.get("name") or d.get("hostname") or ip or dev_id),
        "hostname": str(d.get("hostname") or ""),
        "ip": ip or None,
        "altIps": alt_ips,
        "mac": mac or None,
        "altMacs": alt_macs,
        "vendor": str(d.get("vendor") or ""),
        "role": str(d.get("role") or "unknown"),
        "tailscaleIp": _lan_valid_ip(d.get("tailscaleIp")) or None,
        "tailscaleName": str(d.get("tailscaleName") or "").strip() or None,
        "wolCapable": bool(d.get("wolCapable", False)),
        "managedHost": managed,
        "sshAlias": str(d.get("sshAlias") or "").strip() or None,
        "sshUser": str(d.get("sshUser") or "").strip() or None,
        "capabilities": list(d.get("capabilities") or []) or _lan_infer_capabilities({
            "wolCapable": bool(d.get("wolCapable", False)),
            "managedHost": managed,
            "role": str(d.get("role") or "unknown"),
        }),
        "known": bool(d.get("known", True)),
        "lastSeen": d.get("lastSeen") or None,
    }
    return out


def _lan_load_catalog():
    if os.path.isfile(LAN_DEVICES_PATH):
        try:
            with open(LAN_DEVICES_PATH, "r", encoding="utf-8") as f:
                raw = json.load(f)
            items = raw.get("devices") if isinstance(raw, dict) else (raw if isinstance(raw, list) else [])
            if items:
                return [_lan_normalize_entry(x) for x in items if isinstance(x, dict)]
        except Exception:
            pass
    return [_lan_normalize_entry(x) for x in DEFAULT_LAN_DEVICES]


def _lan_save_catalog(devices):
    parent = os.path.dirname(LAN_DEVICES_PATH)
    os.makedirs(parent, mode=0o700, exist_ok=True)
    tmp = "%s.%d.tmp" % (LAN_DEVICES_PATH, os.getpid())
    payload = {"version": 1, "devices": [_lan_normalize_entry(x) for x in devices]}
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(payload, f, indent=2, ensure_ascii=False)
        f.write("\n")
    try:
        os.chmod(tmp, 0o600)
    except OSError:
        pass
    os.replace(tmp, LAN_DEVICES_PATH)


PS4_GOLDHEN_PORTS = [2121, 9090, 3232, 9295]
PS4_DDP_PACKET = b"SRCH * HTTP/1.1\ndevice-discovery-protocol-version:00020020\n"


def _lan_is_console(dev, device_id=None):
    if dev and (dev.get("role") == "console" or str(dev.get("id") or "").lower() == "ps4"):
        return True
    if device_id and str(device_id).strip().lower() == "ps4":
        return True
    return False


def _ps4_format_firmware(system_version):
    raw = str(system_version or "").strip()
    if not raw:
        return None
    if len(raw) >= 4 and raw[:4].isdigit():
        return "%d.%s" % (int(raw[:2]), raw[2:4])
    return raw


def _ps4_ddp_probe(ip, timeout=1.2):
    import socket
    if not ip:
        return None
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.settimeout(float(timeout))
            sock.sendto(PS4_DDP_PACKET, (ip, 987))
            data, _ = sock.recvfrom(4096)
    except OSError:
        return None
    if not data:
        return None
    text = data.decode("utf-8", "replace")
    lines = [ln.strip() for ln in text.splitlines() if ln.strip()]
    if not lines:
        return None
    status_code = None
    m = re.search(r"HTTP/\S+\s+(\d{3})", lines[0])
    if m:
        try:
            status_code = int(m.group(1))
        except ValueError:
            status_code = None
    if status_code == 200:
        state = "awake"
    elif status_code == 620:
        state = "standby"
    elif status_code is not None:
        state = "status-%d" % status_code
    else:
        state = "unknown"

    headers = {}
    for line in lines[1:]:
        if ":" in line:
            k, v = line.split(":", 1)
            headers[k.strip().lower()] = v.strip()

    sys_ver = headers.get("system-version") or None
    return {
        "status": status_code,
        "state": state,
        "hostName": headers.get("host-name") or None,
        "hostId": headers.get("host-id") or None,
        "systemVersion": sys_ver,
        "firmware": _ps4_format_firmware(sys_ver),
        "runningApp": headers.get("running-app-name") or None,
    }


def _lan_tcp_open(ip, port, timeout=0.6):
    import socket
    if not ip:
        return False
    try:
        with socket.create_connection((ip, int(port)), timeout=timeout):
            return True
    except OSError:
        return False


def _lan_icmp_ping(ip, timeout=1):
    if not ip:
        return False, None
    try:
        r = subprocess.run(
            ["ping", "-c", "1", "-W", str(max(1, int(timeout))), ip],
            capture_output=True,
            text=True,
            timeout=max(2, int(timeout) + 2),
        )
        if r.returncode != 0:
            return False, None
        m = re.search(r"time[=<]\s*([\d.]+)\s*ms", r.stdout)
        return True, round(float(m.group(1)), 2) if m else 0.0
    except Exception:
        return False, None


def _lan_arp_scan(iface):
    found = []
    seen = set()
    arp_bin = shutil.which("arp-scan")
    if arp_bin and sudo_passwordless():
        try:
            r = subprocess.run(
                ["sudo", "-n", arp_bin, "--localnet", "--interface=%s" % iface, "--retry=2", "--timeout=300"],
                capture_output=True,
                text=True,
                timeout=14,
                env=sudo_env(),
            )
            if r.returncode == 0:
                for line in r.stdout.splitlines():
                    parts = line.split("\t")
                    if len(parts) >= 2:
                        ip = _lan_valid_ip(parts[0])
                        mac = _lan_norm_mac(parts[1])
                        if not ip or not mac:
                            continue
                        vendor = re.sub(r"\s*\(DUP:\s*\d+\)\s*$", "", parts[2].strip()) if len(parts) > 2 else ""
                        if vendor.lower().startswith("(unknown"):
                            vendor = ""
                        key = (ip, mac)
                        if key not in seen:
                            seen.add(key)
                            found.append({"ip": ip, "mac": mac, "vendor": vendor})
        except Exception:
            pass

    # Fallback / supplement from kernel neighbor table
    try:
        neigh = sh("ip", "-4", "neigh", "show", "dev", iface, timeout=3)
        if not neigh:
            neigh = sh("ip", "-4", "neigh", "show", timeout=3)
        for line in neigh.splitlines():
            parts = line.split()
            if len(parts) < 5 or "lladdr" not in parts:
                continue
            state = parts[-1].upper()
            if state in ("FAILED", "INCOMPLETE"):
                continue
            ip = _lan_valid_ip(parts[0])
            idx = parts.index("lladdr")
            mac = _lan_norm_mac(parts[idx + 1]) if idx + 1 < len(parts) else ""
            if ip and mac and (ip, mac) not in seen:
                seen.add((ip, mac))
                found.append({"ip": ip, "mac": mac, "vendor": ""})
    except Exception:
        pass
    return found


def _lan_tailscale_map():
    by_ip = {}
    by_name = {}
    ts_bin = shutil.which("tailscale")
    if not ts_bin:
        return by_ip, by_name
    raw = sh(ts_bin, "status", "--json", timeout=4)
    if not raw:
        return by_ip, by_name
    try:
        data = json.loads(raw)
    except Exception:
        return by_ip, by_name

    def record(peer, is_self=False):
        if not isinstance(peer, dict):
            return
        ips = [ip for ip in (peer.get("TailscaleIPs") or []) if _lan_valid_ip(ip)]
        ts_ip = ips[0] if ips else None
        dns = (peer.get("DNSName") or "").rstrip(".")
        short_name = dns.split(".")[0] if dns else (peer.get("HostName") or "")
        online = True if is_self else bool(peer.get("Online", False))
        entry = {
            "tailscaleIp": ts_ip,
            "tailscaleName": short_name or None,
            "tailscaleOnline": online,
            "hostName": peer.get("HostName") or "",
        }
        if ts_ip:
            by_ip[ts_ip] = entry
        for cand in (short_name, peer.get("HostName") or ""):
            c = cand.strip().lower()
            if c:
                by_name[c] = entry

    record(data.get("Self"), is_self=True)
    for peer in (data.get("Peer") or {}).values():
        record(peer, is_self=False)
    return by_ip, by_name


def _lan_find_catalog_device(devices, device_id=None, mac=None, ip=None):
    target_id = (device_id or "").strip().lower()
    target_mac = _lan_norm_mac(mac)
    target_ip = _lan_valid_ip(ip)
    for d in devices:
        if target_id and (d.get("id") or "").lower() == target_id:
            return d
    for d in devices:
        if target_mac:
            all_macs = [m for m in ([d.get("mac")] + list(d.get("altMacs") or [])) if m]
            if target_mac in all_macs:
                return d
    for d in devices:
        if target_ip:
            all_ips = [x for x in ([d.get("ip")] + list(d.get("altIps") or []) + [d.get("tailscaleIp")]) if x]
            if target_ip in all_ips:
                return d
    return None


def _lan_read_agent_token():
    env_tok = os.environ.get("HOMELAB_AGENT_TOKEN", "").strip()
    if env_tok:
        return env_tok
    try:
        with open(HOMELAB_TOKEN_PATH, "r", encoding="utf-8") as f:
            return f.read().strip()
    except OSError:
        return ""


def _lan_send_magic_packet(mac, broadcast):
    import socket
    raw_hex = mac.replace(":", "")
    packet = bytes.fromhex("FF" * 6 + raw_hex * 16)
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        s.sendto(packet, (broadcast, 9))


def cmd_lan_devices(p):
    net = _lan_detect_network()
    catalog = _lan_load_catalog()
    scanned_at = _lan_now_iso()
    do_scan = bool(p.get("scan", True))

    arp_entries = _lan_arp_scan(net["interface"]) if do_scan else []
    ts_by_ip, ts_by_name = _lan_tailscale_map()

    # Build working records from catalog
    records = []
    for item in catalog:
        rec = dict(item)
        rec["online"] = False
        rec["pingMs"] = None
        rec["sshOpen"] = False
        rec["agentOpen"] = False
        rec["filevaultLocked"] = False
        rec["tailscaleOnline"] = False
        rec["_activeIp"] = rec.get("ip")
        records.append(rec)

    def match_record(ip, mac):
        for r in records:
            macs = [m for m in ([r.get("mac")] + list(r.get("altMacs") or [])) if m]
            if mac and mac in macs:
                return r
        for r in records:
            ips = [x for x in ([r.get("ip")] + list(r.get("altIps") or [])) if x]
            if ip and ip in ips:
                return r
        return None

    # Mark local host online automatically
    if net.get("localIp") or net.get("localMac"):
        local_rec = match_record(net.get("localIp"), net.get("localMac"))
        if local_rec is not None:
            local_rec["online"] = True
            local_rec["pingMs"] = 0.0
            local_rec["lastSeen"] = scanned_at
            if net.get("localIp"):
                local_rec["_activeIp"] = net["localIp"]

    # Merge ARP scan discoveries
    for entry in arp_entries:
        ip, mac, vendor = entry["ip"], entry["mac"], entry["vendor"]
        rec = match_record(ip, mac)
        if rec is not None:
            rec["online"] = True
            rec["lastSeen"] = scanned_at
            if vendor and not rec.get("vendor"):
                rec["vendor"] = vendor
            if ip == rec.get("ip"):
                rec["_activeIp"] = ip
            elif not rec.get("_activeIp"):
                rec["_activeIp"] = ip
        else:
            dev_id = "lan-" + mac.replace(":", "").lower()
            records.append({
                "id": dev_id,
                "name": vendor or ip,
                "hostname": "",
                "ip": ip,
                "altIps": [],
                "mac": mac,
                "altMacs": [],
                "vendor": vendor,
                "role": "unknown",
                "online": True,
                "pingMs": None,
                "sshOpen": False,
                "agentOpen": False,
                "filevaultLocked": False,
                "tailscaleIp": None,
                "tailscaleName": None,
                "tailscaleOnline": False,
                "wolCapable": False,
                "managedHost": None,
                "sshAlias": None,
                "sshUser": None,
                "capabilities": ["ping"],
                "known": False,
                "lastSeen": scanned_at,
                "_activeIp": ip,
            })

    # Merge Tailscale status
    for rec in records:
        ts_info = None
        if rec.get("tailscaleIp") and rec["tailscaleIp"] in ts_by_ip:
            ts_info = ts_by_ip[rec["tailscaleIp"]]
        elif rec.get("tailscaleName") and rec["tailscaleName"].lower() in ts_by_name:
            ts_info = ts_by_name[rec["tailscaleName"].lower()]
        elif rec.get("hostname") and rec["hostname"].lower() in ts_by_name:
            ts_info = ts_by_name[rec["hostname"].lower()]
        if ts_info:
            rec["tailscaleIp"] = ts_info["tailscaleIp"] or rec.get("tailscaleIp")
            rec["tailscaleName"] = ts_info["tailscaleName"] or rec.get("tailscaleName")
            rec["tailscaleOnline"] = bool(ts_info["tailscaleOnline"])

    # Parallel TCP (22, 7420) and quick ICMP ping probes
    def probe_record(rec):
        is_local = (
            (net.get("localIp") and rec.get("ip") == net.get("localIp"))
            or (net.get("localMac") and rec.get("mac") == net.get("localMac"))
        )
        candidate_ips = []
        for cand in [rec.get("_activeIp"), rec.get("ip")] + list(rec.get("altIps") or []):
            if cand and cand not in candidate_ips:
                candidate_ips.append(cand)
        probe_ip = "127.0.0.1" if is_local else (candidate_ips[0] if candidate_ips else None)

        should_probe_ports = bool(
            rec.get("managedHost")
            or rec.get("id") in ("homelab", "mac", "rpi")
            or rec.get("role") in ("server", "workstation", "bridge")
            or rec.get("online")
        )
        if is_local:
            rec["online"] = True
            rec["pingMs"] = 0.0
            rec["sshOpen"] = _lan_tcp_open("127.0.0.1", 22, timeout=0.6)
            rec["agentOpen"] = _lan_tcp_open("127.0.0.1", 7420, timeout=0.6)
        else:
            if probe_ip and (rec.get("online") or rec.get("known")):
                ok, ms = _lan_icmp_ping(probe_ip, timeout=1)
                if ok:
                    rec["online"] = True
                    rec["pingMs"] = ms
                    rec["lastSeen"] = scanned_at
                elif len(candidate_ips) > 1:
                    for alt in candidate_ips[1:]:
                        ok2, ms2 = _lan_icmp_ping(alt, timeout=1)
                        if ok2:
                            probe_ip = alt
                            rec["online"] = True
                            rec["pingMs"] = ms2
                            rec["lastSeen"] = scanned_at
                            break
            if should_probe_ports and probe_ip:
                ssh_open = _lan_tcp_open(probe_ip, 22, timeout=0.6)
                agent_open = _lan_tcp_open(probe_ip, 7420, timeout=0.6)
                if not ssh_open and not agent_open and len(candidate_ips) > 1:
                    for alt in candidate_ips[1:]:
                        if alt == probe_ip:
                            continue
                        s2 = _lan_tcp_open(alt, 22, timeout=0.6)
                        a2 = _lan_tcp_open(alt, 7420, timeout=0.6)
                        if s2 or a2:
                            ssh_open, agent_open = s2, a2
                            break
                if not agent_open and rec.get("managedHost") and rec.get("tailscaleIp") and rec.get("tailscaleOnline"):
                    agent_open = _lan_tcp_open(rec["tailscaleIp"], 7420, timeout=0.6)
                rec["sshOpen"] = ssh_open
                rec["agentOpen"] = agent_open
                if ssh_open or agent_open:
                    rec["online"] = True
                    rec["lastSeen"] = scanned_at

        rec["filevaultLocked"] = bool(
            (rec.get("role") == "workstation" or rec.get("id") == "mac")
            and rec.get("sshOpen")
            and not rec.get("agentOpen")
        )

        if _lan_is_console(rec) and probe_ip and rec.get("online"):
            ddp = _ps4_ddp_probe(probe_ip, timeout=1.2)
            ftp_open = _lan_tcp_open(probe_ip, 2121, timeout=0.6)
            binloader_open = _lan_tcp_open(probe_ip, 9090, timeout=0.6)
            klog_open = _lan_tcp_open(probe_ip, 3232, timeout=0.6)
            remote_play_open = _lan_tcp_open(probe_ip, 9295, timeout=0.6)
            ps4_state = (ddp.get("state") if ddp else None) or (
                "awake" if (ftp_open or binloader_open or klog_open or remote_play_open or rec.get("online")) else "offline"
            )
            if ddp and ddp.get("hostName"):
                rec["hostname"] = ddp["hostName"]
            caps = list(rec.get("capabilities") or ["ping"])
            for cap in ("ping", "ftp", "binloader", "remote-play"):
                if cap not in caps:
                    caps.append(cap)
            rec["capabilities"] = caps
            rec["ps4Info"] = {
                "state": ps4_state,
                "hostName": (ddp.get("hostName") if ddp else None) or rec.get("hostname") or None,
                "hostId": ddp.get("hostId") if ddp else None,
                "firmware": ddp.get("firmware") if ddp else None,
                "runningApp": ddp.get("runningApp") if ddp else None,
                "ftpOpen": ftp_open,
                "binLoaderOpen": binloader_open,
                "klogOpen": klog_open,
                "remotePlayOpen": remote_play_open,
            }

    with concurrent.futures.ThreadPoolExecutor(max_workers=min(16, max(4, len(records)))) as pool:
        list(pool.map(probe_record, records))

    # Persist updated lastSeen for known catalog devices (best effort)
    catalog_by_id = {d["id"]: d for d in catalog}
    catalog_dirty = False
    for rec in records:
        if rec.get("known") and rec.get("online") and rec["id"] in catalog_by_id:
            if catalog_by_id[rec["id"]].get("lastSeen") != rec.get("lastSeen"):
                catalog_by_id[rec["id"]]["lastSeen"] = rec.get("lastSeen")
                catalog_dirty = True
    if catalog_dirty:
        try:
            _lan_save_catalog(catalog)
        except Exception:
            pass

    devices_out = []
    for rec in records:
        item_out = {
            "id": rec["id"],
            "name": rec["name"],
            "hostname": rec.get("hostname") or "",
            "ip": rec.get("ip"),
            "altIps": list(rec.get("altIps") or []),
            "mac": rec.get("mac"),
            "altMacs": list(rec.get("altMacs") or []),
            "vendor": rec.get("vendor") or "",
            "role": rec.get("role") or "unknown",
            "online": bool(rec.get("online", False)),
            "pingMs": rec.get("pingMs"),
            "sshOpen": bool(rec.get("sshOpen", False)),
            "agentOpen": bool(rec.get("agentOpen", False)),
            "filevaultLocked": bool(rec.get("filevaultLocked", False)),
            "tailscaleIp": rec.get("tailscaleIp"),
            "tailscaleName": rec.get("tailscaleName"),
            "tailscaleOnline": bool(rec.get("tailscaleOnline", False)),
            "wolCapable": bool(rec.get("wolCapable", False)),
            "managedHost": rec.get("managedHost"),
            "capabilities": list(rec.get("capabilities") or ["ping"]),
            "known": bool(rec.get("known", False)),
            "lastSeen": rec.get("lastSeen"),
        }
        if rec.get("ps4Info") is not None:
            item_out["ps4Info"] = rec["ps4Info"]
        devices_out.append(item_out)

    return {
        "ok": True,
        "subnet": net["subnet"],
        "broadcast": net["broadcast"],
        "interface": net["interface"],
        "scannedAt": scanned_at,
        "devices": devices_out,
    }


def cmd_lan_wake(p):
    net = _lan_detect_network()
    catalog = _lan_load_catalog()
    device_id = (p.get("deviceId") or p.get("id") or "").strip() or None
    dev = _lan_find_catalog_device(catalog, device_id=device_id, mac=p.get("mac"), ip=p.get("ip")) if (device_id or p.get("mac") or p.get("ip")) else None

    macs = []
    raw_macs = []
    if p.get("mac"):
        raw_macs.append(p.get("mac"))
    if isinstance(p.get("macs"), list):
        raw_macs.extend(p.get("macs"))
    if dev and not raw_macs:
        if dev.get("mac"):
            raw_macs.append(dev["mac"])
        raw_macs.extend(dev.get("altMacs") or [])

    for m in raw_macs:
        nm = _lan_norm_mac(m)
        if not nm:
            return {"ok": False, "error": "Formato de MAC inválido: %s" % str(m)}
        if nm not in macs:
            macs.append(nm)

    if not macs:
        return {"ok": False, "error": "Nenhum endereço MAC válido informado ou encontrado no catálogo."}

    broadcast = _lan_valid_ip(p.get("broadcast")) or net["broadcast"] or "192.168.1.255"
    wol_bin = shutil.which("wakeonlan")
    outputs = []
    packets_sent = 0

    for mac in macs:
        for burst in range(3):
            if wol_bin:
                try:
                    r = subprocess.run(
                        [wol_bin, "-i", broadcast, mac],
                        capture_output=True,
                        text=True,
                        timeout=5,
                    )
                    line = (r.stdout + r.stderr).strip()
                    if line:
                        outputs.append(line)
                    if r.returncode == 0:
                        packets_sent += 1
                    else:
                        _lan_send_magic_packet(mac, broadcast)
                        packets_sent += 1
                        outputs.append("UDP magic packet fallback -> %s (%s)" % (mac, broadcast))
                except Exception as e:
                    _lan_send_magic_packet(mac, broadcast)
                    packets_sent += 1
                    outputs.append("UDP magic packet fallback (%s) -> %s" % (e, mac))
            else:
                _lan_send_magic_packet(mac, broadcast)
                packets_sent += 1
                outputs.append("Sending magic packet to %s:9 with %s" % (broadcast, mac))
            if burst < 2:
                time.sleep(0.25)

    wait = bool(p.get("wait", False))
    try:
        wait_timeout = max(1, min(int(p.get("waitTimeout", 35)), 120))
    except (TypeError, ValueError):
        wait_timeout = 35

    target_ips = []
    for cand in [p.get("ip"), dev.get("ip") if dev else None] + (list(dev.get("altIps") or []) if dev else []):
        vip = _lan_valid_ip(cand)
        if vip and vip not in target_ips:
            target_ips.append(vip)

    online_after_wait = None
    waited_sec = 0.0
    if wait and target_ips:
        online_after_wait = False
        t0 = time.time()
        while (time.time() - t0) < wait_timeout:
            for tip in target_ips:
                ok_ping, _ = _lan_icmp_ping(tip, timeout=1)
                if ok_ping or _lan_tcp_open(tip, 22, timeout=0.6) or _lan_tcp_open(tip, 7420, timeout=0.6):
                    online_after_wait = True
                    break
            if online_after_wait:
                break
            time.sleep(1.5)
        waited_sec = round(time.time() - t0, 2)

    return {
        "ok": packets_sent > 0,
        "deviceId": dev["id"] if dev else device_id,
        "macs": macs,
        "broadcast": broadcast,
        "packetsSent": packets_sent,
        "onlineAfterWait": online_after_wait,
        "waitedSec": waited_sec,
        "output": "\n".join(outputs[-12:]),
    }


def cmd_lan_device_save(p):
    raw = p.get("device") if isinstance(p.get("device"), dict) else p
    if not isinstance(raw, dict):
        return {"ok": False, "error": "Payload de dispositivo inválido."}
    if raw.get("mac") and not _lan_norm_mac(raw.get("mac")):
        return {"ok": False, "error": "MAC address inválido."}
    if raw.get("ip") and not _lan_valid_ip(raw.get("ip")):
        return {"ok": False, "error": "IPv4 inválido."}

    catalog = _lan_load_catalog()
    existing = _lan_find_catalog_device(catalog, device_id=raw.get("id") or raw.get("deviceId"), mac=raw.get("mac"))

    merged = dict(existing) if existing else {}
    for key in (
        "id", "name", "hostname", "ip", "altIps", "mac", "altMacs", "vendor", "role",
        "tailscaleIp", "tailscaleName", "wolCapable", "managedHost", "sshAlias", "sshUser",
        "capabilities", "known", "lastSeen",
    ):
        if key in raw and raw[key] is not None:
            merged[key] = raw[key]
    if "deviceId" in raw and raw["deviceId"] and not merged.get("id"):
        merged["id"] = raw["deviceId"]
    merged["known"] = True
    normalized = _lan_normalize_entry(merged)

    updated = False
    for idx, item in enumerate(catalog):
        if item["id"] == normalized["id"]:
            catalog[idx] = normalized
            updated = True
            break
    if not updated:
        catalog.append(normalized)

    _lan_save_catalog(catalog)
    return {"ok": True, "device": normalized, "devices": catalog}


def cmd_lan_device_delete(p):
    device_id = (p.get("deviceId") or p.get("id") or "").strip().lower()
    target_mac = _lan_norm_mac(p.get("mac"))
    if not device_id and not target_mac:
        return {"ok": False, "error": "Informe deviceId ou mac para remover."}

    catalog = _lan_load_catalog()
    kept = []
    deleted = False
    for item in catalog:
        item_macs = [m for m in ([item.get("mac")] + list(item.get("altMacs") or [])) if m]
        if (device_id and item["id"].lower() == device_id) or (target_mac and target_mac in item_macs):
            deleted = True
            continue
        kept.append(item)

    if deleted:
        _lan_save_catalog(kept)
    return {"ok": True, "deleted": deleted, "deviceId": device_id or None, "devices": kept}


def _lan_call_remote_agent(ip, command, body, timeout=8):
    import urllib.error
    import urllib.request
    token = _lan_read_agent_token()
    if not token:
        return False, "token do agente ausente em ~/.config/homelab-agent/token", None
    url = "http://%s:7420/api/v1/cmd/%s" % (ip, command)
    data = json.dumps(body or {}).encode("utf-8")
    req = urllib.request.Request(
        url,
        data=data,
        method="POST",
        headers={
            "Content-Type": "application/json",
            "Authorization": "Bearer " + token,
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", "replace")
            parsed = json.loads(raw) if raw.strip() else {}
            return bool(parsed.get("ok", False)), parsed.get("output") or parsed.get("error") or "", parsed
    except urllib.error.HTTPError as e:
        try:
            err_body = e.read().decode("utf-8", "replace")
        except Exception:
            err_body = str(e)
        return False, "HTTP %d: %s" % (e.code, err_body[:240]), None
    except Exception as e:
        return False, str(e), None


def _lan_ssh_power_fallback(dev, ip, action, password=""):
    managed = dev.get("managedHost") if dev else None
    role = dev.get("role") if dev else None
    is_mac = (managed == "mac" or role == "workstation" or (dev and dev.get("id") == "mac"))

    targets = []
    if dev and dev.get("sshAlias"):
        targets.append(dev["sshAlias"])
        if dev["sshAlias"] == "mac":
            targets.append("mac-eth")
    if ip:
        user = (dev.get("sshUser") if dev else None) or ("user" if is_mac else "admin")
        targets.append("%s@%s" % (user, ip))

    if is_mac:
        if action == "suspend":
            remote_cmd = "nohup sh -c 'sleep 1; pmset sleepnow' >/dev/null 2>&1 &"
            needs_sudo = False
        elif action == "reboot":
            remote_cmd = "nohup sh -c 'sleep 1; sudo -n shutdown -r now' >/dev/null 2>&1 &"
            needs_sudo = True
            sudo_stdin_cmd = "sudo -S -p '' sh -c 'nohup sh -c \"sleep 1; shutdown -r now\" >/dev/null 2>&1 &'"
        else:
            remote_cmd = "nohup sh -c 'sleep 1; sudo -n shutdown -h now' >/dev/null 2>&1 &"
            needs_sudo = True
            sudo_stdin_cmd = "sudo -S -p '' sh -c 'nohup sh -c \"sleep 1; shutdown -h now\" >/dev/null 2>&1 &'"
    else:
        remote_cmd = "nohup sh -c 'sleep 1; sudo -n systemctl %s' >/dev/null 2>&1 &" % action
        needs_sudo = True
        sudo_stdin_cmd = "sudo -S -p '' sh -c 'nohup sh -c \"sleep 1; systemctl %s\" >/dev/null 2>&1 &'" % action

    ssh_base = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=6", "-o", "StrictHostKeyChecking=accept-new"]
    last_err = ""
    for target in targets:
        try:
            if needs_sudo:
                chk = subprocess.run(ssh_base + [target, "sudo -n true"], capture_output=True, text=True, timeout=8)
                if chk.returncode == 0:
                    r = subprocess.run(ssh_base + [target, remote_cmd], capture_output=True, text=True, timeout=10)
                    if r.returncode == 0:
                        return True, target, "Comando %s disparado via SSH em %s." % (action, target)
                    last_err = (r.stderr or r.stdout).strip()
                elif password:
                    r = subprocess.run(
                        ssh_base + [target, sudo_stdin_cmd],
                        input=password + "\n",
                        capture_output=True,
                        text=True,
                        timeout=12,
                    )
                    if r.returncode == 0:
                        return True, target, "Comando %s disparado via SSH (sudo) em %s." % (action, target)
                    last_err = (r.stderr or r.stdout).strip()
                else:
                    last_err = (chk.stderr or chk.stdout or "sudo requer senha no host remoto").strip()
            else:
                r = subprocess.run(ssh_base + [target, remote_cmd], capture_output=True, text=True, timeout=10)
                if r.returncode == 0:
                    return True, target, "Comando %s disparado via SSH em %s." % (action, target)
                last_err = (r.stderr or r.stdout).strip()
        except Exception as e:
            last_err = str(e)
    return False, (targets[0] if targets else ""), last_err or "SSH fallback falhou"


def _lan_unlock_filevault(target_ip, username, password, timeout=25):
    import pty
    import select
    import signal

    if not target_ip:
        return {"ok": False, "unlocked": False, "auth": False, "output": "IP do Mac não informado."}
    if not LAN_USER_RE.match(username or ""):
        return {"ok": False, "unlocked": False, "auth": False, "output": "Nome de usuário inválido."}
    if not password:
        return {"ok": False, "unlocked": False, "auth": False, "output": "Senha do FileVault não informada."}
    if not _lan_tcp_open(target_ip, 22, timeout=2.0):
        return {"ok": False, "unlocked": False, "auth": True, "output": "Porta SSH 22 inacessível em %s." % target_ip}

    cmd = [
        "ssh", "-tt",
        "-o", "StrictHostKeyChecking=no",
        "-o", "UserKnownHostsFile=/dev/null",
        "-o", "PubkeyAuthentication=no",
        "-o", "PreferredAuthentications=password,keyboard-interactive",
        "-o", "NumberOfPasswordPrompts=1",
        "-o", "ConnectTimeout=10",
        "%s@%s" % (username, target_ip),
    ]

    master_fd, slave_fd = pty.openpty()
    proc = None
    chunks = []
    sent_password = False
    unlocked = False
    auth_failed = False

    try:
        proc = subprocess.Popen(
            cmd,
            stdin=slave_fd,
            stdout=slave_fd,
            stderr=slave_fd,
            close_fds=True,
            start_new_session=True,
            env=sudo_env(),
        )
        os.close(slave_fd)
        slave_fd = -1

        deadline = time.time() + max(10, min(int(timeout), 45))
        while time.time() < deadline:
            rlist, _, _ = select.select([master_fd], [], [], 0.35)
            if rlist:
                try:
                    data = os.read(master_fd, 4096)
                except OSError:
                    break
                if not data:
                    break
                text = data.decode("utf-8", "replace")
                chunks.append(text)
                joined = "".join(chunks).lower()

                if any(tok in joined for tok in ("permission denied", "authentication failed", "sorry, try again", "incorrect password")):
                    auth_failed = True
                    break
                if any(tok in joined for tok in ("unlocked", "unlocking", "continuing boot", "starting macos")):
                    unlocked = True
                    break
                if not sent_password and any(tok in joined for tok in ("password:", "passphrase:", "filevault")):
                    os.write(master_fd, (password + "\n").encode("utf-8"))
                    sent_password = True
            if proc.poll() is not None:
                # Drain any remaining buffered bytes
                while True:
                    rlist2, _, _ = select.select([master_fd], [], [], 0.1)
                    if not rlist2:
                        break
                    try:
                        more = os.read(master_fd, 4096)
                        if not more:
                            break
                        chunks.append(more.decode("utf-8", "replace"))
                    except OSError:
                        break
                break
    finally:
        if slave_fd >= 0:
            try:
                os.close(slave_fd)
            except OSError:
                pass
        try:
            os.close(master_fd)
        except OSError:
            pass
        if proc is not None and proc.poll() is None:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
                proc.wait(timeout=2)
            except Exception:
                try:
                    proc.kill()
                except Exception:
                    pass

    raw_out = "".join(chunks)
    if password:
        raw_out = raw_out.replace(password, "[REDACTED]")
    clean_out = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", raw_out).strip()
    lower_out = clean_out.lower()

    if any(tok in lower_out for tok in ("permission denied", "authentication failed", "sorry, try again", "incorrect password")):
        auth_failed = True
    if any(tok in lower_out for tok in ("unlocked", "unlocking", "continuing boot", "starting macos")):
        unlocked = True

    rc = proc.returncode if proc is not None else -1
    if not unlocked and not auth_failed and sent_password and rc == 0:
        unlocked = True

    return {
        "ok": bool(unlocked and not auth_failed),
        "unlocked": bool(unlocked and not auth_failed),
        "auth": not auth_failed,
        "output": tail(clean_out, 15) or ("FileVault desbloqueado." if unlocked else "Sem resposta de desbloqueio."),
    }


def cmd_lan_device_action(p):
    action = (p.get("action") or "").strip().lower()
    if action not in ("ping", "wake", "suspend", "reboot", "poweroff", "unlock-filevault"):
        return {"ok": False, "error": "Ação LAN inválida: %s" % action}

    net = _lan_detect_network()
    catalog = _lan_load_catalog()
    device_id = (p.get("deviceId") or p.get("id") or "").strip() or None
    dev = _lan_find_catalog_device(catalog, device_id=device_id, mac=p.get("mac"), ip=p.get("ip"))

    target_ips = []
    for cand in [p.get("ip"), dev.get("ip") if dev else None] + (list(dev.get("altIps") or []) if dev else []):
        vip = _lan_valid_ip(cand)
        if vip and vip not in target_ips:
            target_ips.append(vip)
    primary_ip = target_ips[0] if target_ips else None
    resolved_id = dev["id"] if dev else device_id

    if action == "wake":
        res = cmd_lan_wake(p)
        res["action"] = "wake"
        return res

    if action == "ping":
        if not target_ips:
            return {"ok": False, "action": "ping", "deviceId": resolved_id, "error": "IP não informado ou não encontrado no catálogo."}
        is_console = _lan_is_console(dev, resolved_id)
        probe_ports = [22, 7420, 80, 443, 3389, 5900] + (PS4_GOLDHEN_PORTS if is_console else [])
        active_ip = primary_ip
        is_local = bool(net.get("localIp") and primary_ip == net.get("localIp")) or primary_ip in ("127.0.0.1", "localhost")
        if is_local:
            ping_ok, ping_ms = True, 0.0
            port_host = "127.0.0.1"
        else:
            ping_ok, ping_ms = _lan_icmp_ping(primary_ip, timeout=1)
            port_host = primary_ip
            if not ping_ok and len(target_ips) > 1:
                for alt in target_ips[1:]:
                    ok2, ms2 = _lan_icmp_ping(alt, timeout=1)
                    if ok2:
                        ping_ok, ping_ms = ok2, ms2
                        active_ip = alt
                        port_host = alt
                        break

        def check_port(pt):
            return pt, _lan_tcp_open(port_host, pt, timeout=0.6)

        ddp = None
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(probe_ports) + (1 if is_console else 0)) as pool:
            ddp_future = pool.submit(_ps4_ddp_probe, port_host, 1.2) if is_console else None
            port_results = dict(pool.map(check_port, probe_ports))
            if ddp_future is not None:
                ddp = ddp_future.result()

        open_ports = [pt for pt in probe_ports if port_results.get(pt)]
        online = bool(ping_ok or open_ports or ddp)
        ssh_open = bool(port_results.get(22))
        agent_open = bool(port_results.get(7420))
        if not agent_open and dev and dev.get("managedHost") and dev.get("tailscaleIp"):
            if _lan_tcp_open(dev["tailscaleIp"], 7420, timeout=0.6):
                agent_open = True
                port_results[7420] = True
                open_ports = [pt for pt in probe_ports if port_results.get(pt)]
        fv_locked = bool(
            ((dev and (dev.get("role") == "workstation" or dev.get("id") == "mac")) or resolved_id == "mac")
            and ssh_open
            and not agent_open
        )
        out = {
            "ok": True,
            "action": "ping",
            "deviceId": resolved_id,
            "ip": active_ip,
            "online": online,
            "pingMs": ping_ms,
            "sshOpen": ssh_open,
            "agentOpen": agent_open,
            "filevaultLocked": fv_locked,
            "ports": {str(k): v for k, v in port_results.items()},
            "openPorts": open_ports,
        }
        if is_console:
            ftp_open = bool(port_results.get(2121))
            binloader_open = bool(port_results.get(9090))
            klog_open = bool(port_results.get(3232))
            remote_play_open = bool(port_results.get(9295))
            ps4_state = (ddp.get("state") if ddp else None) or (
                "awake" if (ftp_open or binloader_open or klog_open or remote_play_open or ping_ok) else "offline"
            )
            out["ps4"] = {
                "state": ps4_state,
                "hostName": (ddp.get("hostName") if ddp else None) or (dev.get("hostname") if dev else None) or None,
                "firmware": ddp.get("firmware") if ddp else None,
                "runningApp": ddp.get("runningApp") if ddp else None,
                "ftpOpen": ftp_open,
                "binLoaderOpen": binloader_open,
                "klogOpen": klog_open,
                "remotePlayOpen": remote_play_open,
            }
        return out

    if action in ("suspend", "reboot", "poweroff"):
        is_self = (
            resolved_id == "rpi"
            or (dev and dev.get("managedHost") == "rpi")
            or (net.get("localIp") and primary_ip == net.get("localIp"))
            or primary_ip in ("127.0.0.1", "localhost")
        )
        password = p.get("password", "")
        if is_self:
            res = cmd_system_action({"action": action, "password": password})
            return {
                "ok": bool(res.get("ok")),
                "action": action,
                "deviceId": resolved_id or "rpi",
                "method": "local",
                "auth": bool(res.get("auth", True)),
                "output": res.get("output", ""),
            }

        # Try target's local agent HTTP API first
        agent_ips = list(target_ips)
        if dev and dev.get("tailscaleIp") and dev["tailscaleIp"] not in agent_ips:
            agent_ips.append(dev["tailscaleIp"])
        agent_error = ""
        for aip in agent_ips:
            if not _lan_tcp_open(aip, 7420, timeout=1.0):
                agent_error = "porta 7420 inacessível em %s" % aip
                continue
            ok, out, parsed = _lan_call_remote_agent(aip, "system-action", {"action": action, "password": password}, timeout=10)
            if ok:
                return {
                    "ok": True,
                    "action": action,
                    "deviceId": resolved_id,
                    "method": "agent-http",
                    "target": aip,
                    "auth": True,
                    "output": out or ("Ação %s enviada para %s." % (action, aip)),
                    "response": parsed,
                }
            agent_error = out
            if parsed and parsed.get("auth") is False and not password:
                break

        # Fallback via SSH
        ssh_ok, ssh_target, ssh_out = _lan_ssh_power_fallback(dev, primary_ip, action, password=password)
        return {
            "ok": ssh_ok,
            "action": action,
            "deviceId": resolved_id,
            "method": "ssh-fallback",
            "target": ssh_target,
            "auth": True if ssh_ok else ("senha" not in ssh_out.lower() and "password" not in ssh_out.lower()),
            "output": ssh_out,
            "agentError": agent_error,
        }

    if action == "unlock-filevault":
        username = (p.get("username") or (dev.get("sshUser") if dev else None) or "user").strip()
        password = p.get("password", "")
        unlock_ip = primary_ip
        if unlock_ip and not _lan_tcp_open(unlock_ip, 22, timeout=1.0) and len(target_ips) > 1:
            for alt in target_ips[1:]:
                if _lan_tcp_open(alt, 22, timeout=1.0):
                    unlock_ip = alt
                    break
        res = _lan_unlock_filevault(unlock_ip, username, password, timeout=p.get("timeout", 25))
        res.update({
            "action": "unlock-filevault",
            "deviceId": resolved_id,
            "ip": unlock_ip,
            "username": username,
        })
        return res

    return {"ok": False, "error": "Ação não tratada."}


# ----------------------------------------- PS4 (OrbisOS/GoldHEN) & Smart TV

PS4_DEFAULT_IP = "192.168.1.92"
PS4_DEFAULT_MAC = "02:00:00:00:00:06"
PS4_WEBDAV_URL = "https://homelab.sua-tailnet.ts.net:8465"
TV_TOKENS_PATH = os.path.expanduser("~/.config/homelab-agent/tv-tokens.json")
SAMSUNG_APP_NAME_B64 = "SG9tZSBMYWI="  # "Home Lab"

TV_APPS_CATALOG = [
    {"id": "youtube", "name": "YouTube", "icon": "youtube"},
    {"id": "netflix", "name": "Netflix", "icon": "netflix"},
    {"id": "prime", "name": "Prime Video", "icon": "prime"},
    {"id": "disney", "name": "Disney+", "icon": "disney"},
    {"id": "spotify", "name": "Spotify", "icon": "spotify"},
    {"id": "globoplay", "name": "Globoplay", "icon": "globoplay"},
    {"id": "twitch", "name": "Twitch", "icon": "twitch"},
    {"id": "browser", "name": "Navegador", "icon": "globe"},
]

SAMSUNG_APP_IDS = {
    "youtube": ["111299001912"],
    "netflix": ["3201907018807", "11101200001"],
    "prime": ["3201910019365"],
    "disney": ["3201901017640"],
    "spotify": ["3201606009684"],
    "globoplay": ["3201908019041"],
    "twitch": ["3202203026841"],
    "browser": ["org.tizen.browser"],
}

LG_APP_IDS = {
    "youtube": "youtube.leanback.v4",
    "netflix": "netflix",
    "prime": "amazon",
    "disney": "com.disney.disneyplus-prod",
    "spotify": "spotify-beehive",
    "globoplay": "globoplay",
    "twitch": "tv.twitch.tv.starshot.lg",
    "browser": "com.webos.app.browser",
}

TV_DEFAULT_INPUTS = [
    {"id": "HDMI_1", "name": "HDMI 1"},
    {"id": "HDMI_2", "name": "HDMI 2"},
    {"id": "HDMI_3", "name": "HDMI 3"},
]

SAMSUNG_KEY_ALIASES = {
    "VOLUP": "KEY_VOLUP",
    "VOLUME_UP": "KEY_VOLUP",
    "VOLDOWN": "KEY_VOLDOWN",
    "VOLUME_DOWN": "KEY_VOLDOWN",
    "MUTE": "KEY_MUTE",
    "POWER": "KEY_POWER",
    "POWEROFF": "KEY_POWER",
    "UP": "KEY_UP",
    "DOWN": "KEY_DOWN",
    "LEFT": "KEY_LEFT",
    "RIGHT": "KEY_RIGHT",
    "ENTER": "KEY_ENTER",
    "OK": "KEY_ENTER",
    "SELECT": "KEY_ENTER",
    "RETURN": "KEY_RETURN",
    "BACK": "KEY_RETURN",
    "HOME": "KEY_HOME",
    "SOURCE": "KEY_SOURCE",
    "INPUT": "KEY_SOURCE",
    "HDMI": "KEY_HDMI",
    "HDMI1": "KEY_HDMI1",
    "HDMI2": "KEY_HDMI2",
    "HDMI3": "KEY_HDMI3",
    "HDMI4": "KEY_HDMI4",
    "PLAY": "KEY_PLAY",
    "PAUSE": "KEY_PAUSE",
    "STOP": "KEY_STOP",
    "REWIND": "KEY_REWIND",
    "FF": "KEY_FF",
    "CHUP": "KEY_CHUP",
    "CHDOWN": "KEY_CHDOWN",
    "MENU": "KEY_MENU",
    "INFO": "KEY_INFO",
    "EXIT": "KEY_EXIT",
}

LG_REGISTER_MANIFEST = {
    "manifestVersion": 1,
    "appVersion": "1.1",
    "signed": {
        "created": "20140509",
        "appId": "com.lge.test",
        "vendorId": "com.lge",
        "localizedAppNames": {"": "Home Lab", "pt-BR": "Home Lab"},
        "localizedVendorNames": {"": "Home Lab"},
        "permissions": [
            "TEST_SECURE", "CONTROL_INPUT_TEXT", "CONTROL_MOUSE_AND_KEYBOARD",
            "READ_INSTALLED_APPS", "READ_LGE_SDX", "READ_NOTIFICATIONS",
            "SEARCH", "WRITE_SETTINGS", "WRITE_NOTIFICATION_ALERT",
            "CONTROL_POWER", "READ_CURRENT_CHANNEL", "READ_RUNNING_APPS",
            "READ_UPDATE_INFO", "UPDATE_FROM_REMOTE_APP", "READ_LGE_TV_INPUT_EVENTS",
            "READ_TV_CURRENT_TIME",
        ],
        "serial": "2f930e2d2cfe083771f68e4fe7bb07",
    },
    "permissions": [
        "LAUNCH", "LAUNCH_WEBAPP", "APP_TO_APP", "CLOSE", "TEST_OPEN", "TEST_PROTECTED",
        "CONTROL_AUDIO", "CONTROL_DISPLAY", "CONTROL_INPUT_JOYSTICK",
        "CONTROL_INPUT_MEDIA_RECORDING", "CONTROL_INPUT_MEDIA_PLAYBACK",
        "CONTROL_INPUT_TV", "CONTROL_POWER", "READ_APP_STATUS", "READ_CURRENT_CHANNEL",
        "READ_INPUT_DEVICE_LIST", "READ_NETWORK_STATE", "READ_RUNNING_APPS",
        "READ_TV_CHANNEL_LIST", "WRITE_NOTIFICATION_TOAST", "READ_POWER_STATE",
        "READ_COUNTRY_INFO",
    ],
}


# ---- Pure stdlib RFC 6455 WebSocket client (ws:// and wss:// self-signed) ----

class _SimpleWS:
    def __init__(self, sock, initial_buf=b""):
        self.sock = sock
        self._buf = bytearray(initial_buf)
        self.closed = False

    @classmethod
    def connect(cls, url, timeout=6.0, extra_headers=None):
        import hashlib
        import socket
        import ssl
        import urllib.parse

        parsed = urllib.parse.urlparse(url)
        scheme = (parsed.scheme or "ws").lower()
        if scheme not in ("ws", "wss"):
            raise ValueError("Unsupported WebSocket scheme: %s" % scheme)
        host = parsed.hostname
        if not host:
            raise ValueError("Missing WebSocket host")
        port = parsed.port or (443 if scheme == "wss" else 80)
        path = parsed.path or "/"
        if parsed.query:
            path = "%s?%s" % (path, parsed.query)

        raw_sock = socket.create_connection((host, port), timeout=float(timeout))
        sock = raw_sock
        if scheme == "wss":
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE
            try:
                ctx.set_ciphers("DEFAULT:@SECLEVEL=0")
            except ssl.SSLError:
                pass
            sock = ctx.wrap_socket(raw_sock, server_hostname=host)
        sock.settimeout(float(timeout))

        ws_key = base64.b64encode(os.urandom(16)).decode("ascii")
        expected_accept = base64.b64encode(
            hashlib.sha1((ws_key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode("ascii")).digest()
        ).decode("ascii")

        host_hdr = "%s:%d" % (host, port) if port not in (80, 443) else host
        headers = [
            "GET %s HTTP/1.1" % path,
            "Host: %s" % host_hdr,
            "Upgrade: websocket",
            "Connection: Upgrade",
            "Sec-WebSocket-Key: %s" % ws_key,
            "Sec-WebSocket-Version: 13",
        ]
        if extra_headers:
            for k, v in extra_headers.items():
                headers.append("%s: %s" % (k, v))
        req = ("\r\n".join(headers) + "\r\n\r\n").encode("utf-8")
        sock.sendall(req)

        raw = bytearray()
        while b"\r\n\r\n" not in raw:
            chunk = sock.recv(4096)
            if not chunk:
                sock.close()
                raise ConnectionError("WebSocket handshake closed before response headers")
            raw.extend(chunk)
            if len(raw) > 32768:
                sock.close()
                raise ConnectionError("WebSocket handshake response too large")

        sep = raw.index(b"\r\n\r\n")
        header_bytes = bytes(raw[:sep])
        leftover = bytes(raw[sep + 4:])
        header_lines = header_bytes.decode("iso-8859-1", "replace").split("\r\n")
        status_line = header_lines[0] if header_lines else ""
        if " 101 " not in status_line and not status_line.endswith(" 101"):
            sock.close()
            raise ConnectionError("WebSocket upgrade failed: %s" % status_line)

        resp_headers = {}
        for line in header_lines[1:]:
            if ":" in line:
                k, v = line.split(":", 1)
                resp_headers[k.strip().lower()] = v.strip()
        accept = resp_headers.get("sec-websocket-accept", "")
        if accept and accept != expected_accept:
            sock.close()
            raise ConnectionError("Invalid Sec-WebSocket-Accept header")

        return cls(sock, initial_buf=leftover)

    def _recv_exact(self, n):
        while len(self._buf) < n:
            chunk = self.sock.recv(max(4096, n - len(self._buf)))
            if not chunk:
                raise EOFError("WebSocket connection closed")
            self._buf.extend(chunk)
        out = bytes(self._buf[:n])
        del self._buf[:n]
        return out

    def _send_frame(self, opcode, payload):
        import struct
        if isinstance(payload, str):
            payload = payload.encode("utf-8")
        length = len(payload)
        mask_key = os.urandom(4)
        header = bytearray()
        header.append(0x80 | (opcode & 0x0F))
        if length < 126:
            header.append(0x80 | length)
        elif length < 65536:
            header.append(0x80 | 126)
            header.extend(struct.pack("!H", length))
        else:
            header.append(0x80 | 127)
            header.extend(struct.pack("!Q", length))
        header.extend(mask_key)
        masked = bytes(b ^ mask_key[i & 3] for i, b in enumerate(payload))
        self.sock.sendall(bytes(header) + masked)

    def send_text(self, text):
        self._send_frame(0x1, text)

    def send_json(self, obj):
        self.send_text(json.dumps(obj, separators=(",", ":")))

    def recv_text(self, timeout=None):
        import struct
        if timeout is not None:
            self.sock.settimeout(float(timeout))
        fragments = []
        while True:
            hdr = self._recv_exact(2)
            b1, b2 = hdr[0], hdr[1]
            fin = bool(b1 & 0x80)
            opcode = b1 & 0x0F
            masked = bool(b2 & 0x80)
            length = b2 & 0x7F
            if length == 126:
                length = struct.unpack("!H", self._recv_exact(2))[0]
            elif length == 127:
                length = struct.unpack("!Q", self._recv_exact(8))[0]
            mask_key = self._recv_exact(4) if masked else None
            data = self._recv_exact(length) if length else b""
            if mask_key:
                data = bytes(b ^ mask_key[i & 3] for i, b in enumerate(data))

            if opcode == 0x9:  # PING
                try:
                    self._send_frame(0xA, data)
                except Exception:
                    pass
                continue
            if opcode == 0xA:  # PONG
                continue
            if opcode == 0x8:  # CLOSE
                self.closed = True
                return None
            if opcode in (0x1, 0x2, 0x0):
                fragments.append(data)
                if fin:
                    return b"".join(fragments).decode("utf-8", "replace")

    def recv_json(self, timeout=None):
        txt = self.recv_text(timeout=timeout)
        if txt is None:
            return None
        try:
            return json.loads(txt)
        except ValueError:
            return {"_raw": txt}

    def close(self):
        if not self.closed:
            self.closed = True
            try:
                self._send_frame(0x8, b"")
            except Exception:
                pass
        try:
            self.sock.close()
        except Exception:
            pass

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, tb):
        self.close()
        return False


# ---- PS4 (OrbisOS / GoldHEN) ----

def _ps4_resolve_target(p):
    catalog = _lan_load_catalog()
    dev = _lan_find_catalog_device(
        catalog,
        device_id=p.get("deviceId") or p.get("id") or "ps4",
        mac=p.get("mac"),
        ip=p.get("ip"),
    )
    ip = _lan_valid_ip(p.get("ip")) or (dev.get("ip") if dev else None) or PS4_DEFAULT_IP
    mac = _lan_norm_mac(p.get("mac")) or (dev.get("mac") if dev else None) or PS4_DEFAULT_MAC
    return ip, mac, dev


def _ps4_norm_ftp_path(raw_path):
    import posixpath
    text = str(raw_path or "/").strip()
    if not text:
        return "/"
    if not text.startswith("/"):
        text = "/" + text
    norm = posixpath.normpath(text)
    return norm if norm.startswith("/") else "/"


def _ps4_ftp_connect(ip, timeout=4.0):
    import ftplib
    ftp = ftplib.FTP()
    ftp.connect(ip, 2121, timeout=float(timeout))
    ftp.login("anonymous", "anonymous")
    ftp.set_pasv(True)
    try:
        ftp.encoding = "utf-8"
    except Exception:
        pass
    return ftp


def _ps4_ftp_close(ftp):
    if ftp is None:
        return
    try:
        ftp.quit()
    except Exception:
        try:
            ftp.close()
        except Exception:
            pass


_PS4_UNIX_LIST_RE = re.compile(
    r"^([d\-lcbps][rwxstST\-]{9})\s+\d+\s+\S+\s+\S+\s+(\d+)\s+([A-Z][a-z]{2}\s+\d+\s+[\d:]+)\s+(.+)$"
)


def _ps4_ftp_list_entries(ftp, path):
    import posixpath
    norm_path = _ps4_norm_ftp_path(path)
    lines = []
    try:
        ftp.retrlines("LIST " + norm_path, lines.append)
    except Exception:
        try:
            ftp.cwd(norm_path)
            ftp.retrlines("LIST", lines.append)
        except Exception:
            names = ftp.nlst(norm_path)
            entries = []
            for raw_name in names:
                name = posixpath.basename(raw_name.rstrip("/"))
                if not name or name in (".", ".."):
                    continue
                full = posixpath.join(norm_path, name)
                entries.append({
                    "name": name,
                    "path": full,
                    "isDir": False,
                    "size": 0,
                    "modified": "",
                })
            entries.sort(key=lambda e: (not e["isDir"], e["name"].lower()))
            return entries

    entries = []
    for line in lines:
        s = line.strip()
        if not s or s.startswith("total "):
            continue
        m = _PS4_UNIX_LIST_RE.match(s)
        if m:
            perms, size_s, mod_s, name = m.groups()
            if " -> " in name and perms.startswith("l"):
                name = name.split(" -> ", 1)[0]
            if name in (".", ".."):
                continue
            is_dir = perms.startswith("d")
            try:
                size_val = 0 if is_dir else int(size_s)
            except ValueError:
                size_val = 0
            entries.append({
                "name": name,
                "path": posixpath.join(norm_path, name),
                "isDir": is_dir,
                "size": size_val,
                "modified": mod_s,
            })
        else:
            parts = s.split(None, 8)
            if len(parts) >= 9:
                name = parts[8]
                if name in (".", ".."):
                    continue
                is_dir = parts[0].startswith("d")
                try:
                    size_val = 0 if is_dir else int(parts[4])
                except ValueError:
                    size_val = 0
                entries.append({
                    "name": name,
                    "path": posixpath.join(norm_path, name),
                    "isDir": is_dir,
                    "size": size_val,
                    "modified": " ".join(parts[5:8]),
                })
    entries.sort(key=lambda e: (not e["isDir"], e["name"].lower()))
    return entries


def _ps4_ftp_read_bytes(ftp, path, max_bytes):
    chunks = []
    total = [0]
    truncated = [False]

    def on_chunk(data):
        if truncated[0]:
            return
        remaining = max_bytes - total[0]
        if remaining <= 0:
            truncated[0] = True
            return
        if len(data) > remaining:
            chunks.append(data[:remaining])
            total[0] += remaining
            truncated[0] = True
        else:
            chunks.append(data)
            total[0] += len(data)

    ftp.retrbinary("RETR " + _ps4_norm_ftp_path(path), on_chunk, blocksize=8192)
    return b"".join(chunks), truncated[0]


def cmd_ps4_status(p):
    ip, mac, dev = _ps4_resolve_target(p)

    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
        f_ping = pool.submit(_lan_icmp_ping, ip, 1)
        f_ddp = pool.submit(_ps4_ddp_probe, ip, 1.2)
        f_ftp = pool.submit(_lan_tcp_open, ip, 2121, 0.8)
        f_bin = pool.submit(_lan_tcp_open, ip, 9090, 0.8)
        f_klog = pool.submit(_lan_tcp_open, ip, 3232, 0.8)
        f_rp = pool.submit(_lan_tcp_open, ip, 9295, 0.8)

        ping_ok, ping_ms = f_ping.result()
        ddp = f_ddp.result()
        ftp_open = bool(f_ftp.result())
        bin_open = bool(f_bin.result())
        klog_open = bool(f_klog.result())
        rp_open = bool(f_rp.result())

    any_port = ftp_open or bin_open or klog_open or rp_open
    online = bool(ping_ok or ddp or any_port)

    ddp_state = ddp.get("state") if ddp else None
    if ddp_state in ("awake", "standby"):
        state = ddp_state
    elif any_port or ping_ok:
        state = "awake"
    else:
        state = "offline"

    plugins = []
    apps = []
    config_ini = ""

    if ftp_open:
        ftp = None
        try:
            ftp = _ps4_ftp_connect(ip, timeout=3.0)
            try:
                plugin_entries = _ps4_ftp_list_entries(ftp, "/data/GoldHEN/plugins")
                plugins = sorted([e["name"] for e in plugin_entries if not e["isDir"]], key=str.lower)
            except Exception:
                plugins = []
            try:
                app_entries = _ps4_ftp_list_entries(ftp, "/user/app")
                apps = sorted([e["name"] for e in app_entries], key=str.lower)
            except Exception:
                apps = []
            try:
                raw_cfg, _ = _ps4_ftp_read_bytes(ftp, "/data/GoldHEN/config.ini", 8192)
                config_ini = raw_cfg.decode("utf-8", "replace")
            except Exception:
                config_ini = ""
        except Exception:
            pass
        finally:
            _ps4_ftp_close(ftp)

    return {
        "ok": True,
        "ip": ip,
        "mac": mac,
        "online": online,
        "state": state,
        "pingMs": ping_ms,
        "hostName": (ddp.get("hostName") if ddp else None) or (dev.get("hostname") if dev else None) or "PS4-Demo",
        "hostId": ddp.get("hostId") if ddp else None,
        "firmware": ddp.get("firmware") if ddp else None,
        "runningApp": ddp.get("runningApp") if ddp else None,
        "ports": {
            "ftp": ftp_open,
            "binLoader": bin_open,
            "klog": klog_open,
            "remotePlay": rp_open,
        },
        "webdavUrl": PS4_WEBDAV_URL,
        "plugins": plugins,
        "apps": apps,
        "appsCount": len(apps),
        "configIni": config_ini,
    }


def cmd_ps4_fs(p):
    import ftplib
    import io
    import posixpath

    ip, _, _ = _ps4_resolve_target(p)
    op = str(p.get("op") or "ls").strip().lower()
    if op not in ("ls", "cat", "write", "mkdir", "rm", "mv"):
        return {"ok": False, "ip": ip, "op": op, "error": "Operação ps4-fs inválida: %s" % op}

    path = _ps4_norm_ftp_path(p.get("path") or "/")
    ftp = None
    try:
        ftp = _ps4_ftp_connect(ip, timeout=6.0)

        if op == "ls":
            entries = _ps4_ftp_list_entries(ftp, path)
            parent = posixpath.dirname(path) if path != "/" else "/"
            return {
                "ok": True,
                "ip": ip,
                "op": "ls",
                "path": path,
                "parent": parent,
                "entries": entries,
            }

        if op == "cat":
            raw, truncated = _ps4_ftp_read_bytes(ftp, path, 256 * 1024)
            return {
                "ok": True,
                "ip": ip,
                "op": "cat",
                "path": path,
                "content": raw.decode("utf-8", "replace"),
                "size": len(raw),
                "truncated": truncated,
            }

        if op == "write":
            content = p.get("content")
            if content is None:
                return {"ok": False, "ip": ip, "op": "write", "path": path, "error": "Campo content ausente."}
            raw = str(content).encode("utf-8")
            ftp.storbinary("STOR " + path, io.BytesIO(raw))
            return {
                "ok": True,
                "ip": ip,
                "op": "write",
                "path": path,
                "bytes": len(raw),
            }

        if op == "mkdir":
            ftp.mkd(path)
            return {"ok": True, "ip": ip, "op": "mkdir", "path": path}

        if op == "rm":
            if path == "/":
                return {"ok": False, "ip": ip, "op": "rm", "path": path, "error": "Não é permitido remover a raiz /."}
            try:
                ftp.delete(path)
            except ftplib.error_perm:
                ftp.rmd(path)
            return {"ok": True, "ip": ip, "op": "rm", "path": path}

        if op == "mv":
            raw_dest = p.get("dest")
            if not raw_dest:
                return {"ok": False, "ip": ip, "op": "mv", "path": path, "error": "Campo dest ausente."}
            dest = _ps4_norm_ftp_path(raw_dest)
            ftp.rename(path, dest)
            return {"ok": True, "ip": ip, "op": "mv", "path": path, "dest": dest}

    except Exception as e:
        return {"ok": False, "ip": ip, "op": op, "path": path, "error": str(e)}
    finally:
        _ps4_ftp_close(ftp)


def cmd_ps4_action(p):
    import socket

    ip, _, _ = _ps4_resolve_target(p)
    action = str(p.get("action") or "").strip().lower()
    if action not in ("klog", "payload", "wake-ddp"):
        return {"ok": False, "ip": ip, "action": action, "error": "Ação PS4 inválida: %s" % action}

    if action == "klog":
        try:
            seconds = max(0.5, min(float(p.get("seconds", 2.5)), 5.0))
        except (TypeError, ValueError):
            seconds = 2.5
        max_bytes = 24 * 1024
        buf = bytearray()
        try:
            with socket.create_connection((ip, 3232), timeout=min(2.0, seconds)) as sock:
                deadline = time.time() + seconds
                while time.time() < deadline and len(buf) < max_bytes:
                    rem = max(0.05, min(0.3, deadline - time.time()))
                    sock.settimeout(rem)
                    try:
                        chunk = sock.recv(min(4096, max_bytes - len(buf)))
                        if not chunk:
                            break
                        buf.extend(chunk)
                    except socket.timeout:
                        continue
            return {
                "ok": True,
                "ip": ip,
                "action": "klog",
                "seconds": seconds,
                "bytes": len(buf),
                "output": bytes(buf).decode("utf-8", "replace"),
            }
        except Exception as e:
            return {"ok": False, "ip": ip, "action": "klog", "output": "", "error": "Klog indisponível em %s:3232 (%s)" % (ip, e)}

    if action == "payload":
        data = None
        if p.get("payloadBase64"):
            try:
                data = base64.b64decode(str(p["payloadBase64"]))
            except Exception as e:
                return {"ok": False, "ip": ip, "action": "payload", "error": "payloadBase64 inválido: %s" % e}
        elif p.get("payloadPath"):
            fpath = os.path.abspath(os.path.expanduser(str(p["payloadPath"])))
            if not os.path.isfile(fpath):
                return {"ok": False, "ip": ip, "action": "payload", "error": "Arquivo de payload não encontrado: %s" % fpath}
            if os.path.getsize(fpath) > 16 * 1024 * 1024:
                return {"ok": False, "ip": ip, "action": "payload", "error": "Payload excede limite de 16MB."}
            with open(fpath, "rb") as f:
                data = f.read()
        if not data:
            return {"ok": False, "ip": ip, "action": "payload", "error": "Informe payloadBase64 ou payloadPath."}
        try:
            with socket.create_connection((ip, 9090), timeout=5.0) as sock:
                sock.settimeout(10.0)
                sock.sendall(data)
                try:
                    sock.shutdown(socket.SHUT_WR)
                except OSError:
                    pass
                time.sleep(0.15)
            return {
                "ok": True,
                "ip": ip,
                "action": "payload",
                "bytes": len(data),
                "message": "Payload enviado para %s:9090 (%d bytes)." % (ip, len(data)),
            }
        except Exception as e:
            return {"ok": False, "ip": ip, "action": "payload", "error": "BinLoader inacessível em %s:9090 (%s)" % (ip, e)}

    if action == "wake-ddp":
        ddp = _ps4_ddp_probe(ip, timeout=1.2)
        if ddp and ddp.get("state") == "awake":
            return {
                "ok": True,
                "ip": ip,
                "action": "wake-ddp",
                "state": "awake",
                "sent": False,
                "message": "PS4 já está ligado (awake).",
            }
        cred = str(p.get("credential") or p.get("userCredential") or "").strip()
        if not ddp:
            return {
                "ok": False,
                "ip": ip,
                "action": "wake-ddp",
                "state": "offline",
                "sent": False,
                "needsCredential": not bool(cred),
                "error": "PS4 não respondeu ao DDP (UDP 987) — console desligado (apenas Modo de Repouso aceita WAKEUP DDP).",
            }
        if not cred:
            return {
                "ok": False,
                "ip": ip,
                "action": "wake-ddp",
                "state": ddp.get("state") or "standby",
                "sent": False,
                "needsCredential": True,
                "error": "PS4 em Modo de Repouso, mas falta credencial DDP (user-credential do Second Screen/Remote Play) para acordar via rede.",
            }
        packet = (
            "WAKEUP * HTTP/1.1\n"
            "client-type:a\n"
            "auth-type:C\n"
            "model:w\n"
            "app-type:r\n"
            "user-credential:%s\n"
            "device-discovery-protocol-version:00020020\n" % cred
        ).encode("utf-8")
        try:
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
                sock.settimeout(2.0)
                sock.sendto(packet, (ip, 987))
            return {
                "ok": True,
                "ip": ip,
                "action": "wake-ddp",
                "state": ddp.get("state") or "standby",
                "sent": True,
                "message": "Pacote DDP WAKEUP enviado para %s:987." % ip,
            }
        except Exception as e:
            return {"ok": False, "ip": ip, "action": "wake-ddp", "error": str(e)}

    return {"ok": False, "ip": ip, "action": action, "error": "Ação PS4 não tratada."}


# ---- Smart TV (Samsung Tizen + LG webOS) ----

def _tv_load_tokens():
    if os.path.isfile(TV_TOKENS_PATH):
        try:
            with open(TV_TOKENS_PATH, "r", encoding="utf-8") as f:
                raw = json.load(f)
            if isinstance(raw, dict):
                tokens = raw.get("tokens")
                if isinstance(tokens, dict):
                    return tokens
                return raw
        except Exception:
            pass
    return {}


def _tv_save_tokens(tokens):
    parent = os.path.dirname(TV_TOKENS_PATH)
    os.makedirs(parent, mode=0o700, exist_ok=True)
    tmp = "%s.%d.tmp" % (TV_TOKENS_PATH, os.getpid())
    payload = {"version": 1, "tokens": tokens}
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(payload, f, indent=2, ensure_ascii=False)
        f.write("\n")
    try:
        os.chmod(tmp, 0o600)
    except OSError:
        pass
    os.replace(tmp, TV_TOKENS_PATH)


def _tv_get_token_entry(brand, ip, mac=None):
    tokens = _tv_load_tokens()
    norm_mac = _lan_norm_mac(mac) if mac else ""
    if ip and ip in tokens and isinstance(tokens[ip], dict):
        entry = tokens[ip]
        if not brand or entry.get("brand") == brand:
            return entry
    if norm_mac:
        for entry in tokens.values():
            if isinstance(entry, dict) and _lan_norm_mac(entry.get("mac")) == norm_mac:
                if not brand or entry.get("brand") == brand:
                    return entry
    return None


def _tv_set_token_entry(brand, ip, mac=None, token=None, client_key=None):
    tokens = _tv_load_tokens()
    key = ip or _lan_norm_mac(mac) or brand
    entry = dict(tokens.get(key) or {})
    entry["brand"] = brand
    if ip:
        entry["ip"] = ip
    if mac:
        entry["mac"] = _lan_norm_mac(mac) or mac
    if token is not None:
        entry["token"] = str(token)
    if client_key is not None:
        entry["clientKey"] = str(client_key)
    entry["updatedAt"] = _lan_now_iso()
    tokens[key] = entry
    _tv_save_tokens(tokens)
    return entry


def _tv_clear_token_entry(ip, mac=None):
    tokens = _tv_load_tokens()
    changed = False
    norm_mac = _lan_norm_mac(mac) if mac else ""
    for k in list(tokens.keys()):
        v = tokens[k]
        if k == ip or (norm_mac and isinstance(v, dict) and _lan_norm_mac(v.get("mac")) == norm_mac):
            del tokens[k]
            changed = True
    if changed:
        _tv_save_tokens(tokens)


def _tv_infer_brand_from_dev(dev):
    if not dev:
        return ""
    vendor = str(dev.get("vendor") or "").lower()
    dev_id = str(dev.get("id") or "").lower()
    name = str(dev.get("name") or "").lower()
    host = str(dev.get("hostname") or "").lower()
    if "samsung" in vendor or "samsung" in name or dev_id == "tv" or host.startswith("qn"):
        return "samsung"
    if "lg" in vendor or "webos" in name or "lg" in dev_id or "webos" in host:
        return "lg"
    return ""


def _tv_resolve_target(p):
    catalog = _lan_load_catalog()
    req_brand = str(p.get("brand") or "").strip().lower()
    if req_brand not in ("samsung", "lg"):
        req_brand = ""
    dev_id = (p.get("deviceId") or p.get("id") or "").strip() or None
    req_ip = _lan_valid_ip(p.get("ip"))
    req_mac = _lan_norm_mac(p.get("mac"))

    dev = None
    if dev_id or req_ip or req_mac:
        dev = _lan_find_catalog_device(catalog, device_id=dev_id, mac=req_mac, ip=req_ip)
    if dev is None and not req_ip:
        fallback_id = "lg-tv" if req_brand == "lg" else "tv"
        dev = _lan_find_catalog_device(catalog, device_id=fallback_id)

    ip = req_ip or (dev.get("ip") if dev else None) or ("192.168.1.94" if req_brand == "lg" else "192.168.1.150")
    mac = req_mac or (dev.get("mac") if dev else None) or ("02:00:00:00:00:05" if req_brand == "lg" else "02:00:00:00:00:04")
    brand = req_brand or _tv_infer_brand_from_dev(dev)
    resolved_id = (dev.get("id") if dev else None) or dev_id or ("lg-tv" if brand == "lg" else "tv")
    return resolved_id, ip, mac, brand, dev


def _tv_samsung_info(ip, timeout=2.0):
    import urllib.request
    url = "http://%s:8001/api/v2/" % ip
    req = urllib.request.Request(url, method="GET", headers={"Accept": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=float(timeout)) as resp:
            raw = resp.read().decode("utf-8", "replace")
            return json.loads(raw)
    except Exception:
        return None


def _tv_samsung_ws_url(ip, token=None):
    base = "wss://%s:8002/api/v2/channels/samsung.remote.control?name=%s" % (ip, SAMSUNG_APP_NAME_B64)
    if token:
        return "%s&token=%s" % (base, token)
    return base


def _tv_samsung_pair(ip, mac, timeout=20.0):
    url = _tv_samsung_ws_url(ip, token=None)
    try:
        with _SimpleWS.connect(url, timeout=min(6.0, timeout)) as ws:
            deadline = time.time() + float(timeout)
            while time.time() < deadline:
                rem = max(0.5, deadline - time.time())
                try:
                    msg = ws.recv_json(timeout=rem)
                except Exception as e:
                    if "timed out" in str(e).lower():
                        return {
                            "ok": False,
                            "brand": "samsung",
                            "ip": ip,
                            "paired": False,
                            "needsPairing": True,
                            "error": "Tempo esgotado aguardando confirmação na TV Samsung. Clique em 'Permitir' na tela da TV.",
                        }
                    raise
                if msg is None:
                    break
                event = msg.get("event")
                data = msg.get("data") if isinstance(msg.get("data"), dict) else {}
                if event == "ms.channel.connect":
                    tok = data.get("token")
                    if tok:
                        _tv_set_token_entry("samsung", ip, mac=mac, token=tok)
                    return {
                        "ok": True,
                        "brand": "samsung",
                        "ip": ip,
                        "paired": True,
                        "hasToken": bool(tok),
                        "message": "TV Samsung pareada!",
                    }
                if event in ("ms.channel.unauthorized", "ms.channel.timeOut"):
                    return {
                        "ok": False,
                        "brand": "samsung",
                        "ip": ip,
                        "paired": False,
                        "needsPairing": True,
                        "error": "Autorização recusada ou expirada na TV Samsung (%s). Aceite o aviso na tela da TV." % event,
                    }
            return {
                "ok": False,
                "brand": "samsung",
                "ip": ip,
                "paired": False,
                "needsPairing": True,
                "error": "Tempo esgotado aguardando aceite na tela da TV Samsung.",
            }
    except Exception as e:
        return {
            "ok": False,
            "brand": "samsung",
            "ip": ip,
            "paired": False,
            "error": "Falha ao conectar na TV Samsung (wss://%s:8002): %s" % (ip, e),
        }


def _tv_samsung_send_ws(ip, mac, payload_obj):
    entry = _tv_get_token_entry("samsung", ip, mac=mac)
    token = entry.get("token") if entry else None
    if not token:
        return {
            "ok": False,
            "brand": "samsung",
            "ip": ip,
            "needsPairing": True,
            "error": "Clique em Parear TV e aceite o aviso na tela da TV.",
        }

    url = _tv_samsung_ws_url(ip, token=token)
    try:
        with _SimpleWS.connect(url, timeout=5.0) as ws:
            msg = ws.recv_json(timeout=4.0)
            if isinstance(msg, dict):
                ev = msg.get("event")
                if ev in ("ms.channel.unauthorized", "ms.channel.timeOut"):
                    _tv_clear_token_entry(ip, mac=mac)
                    return {
                        "ok": False,
                        "brand": "samsung",
                        "ip": ip,
                        "needsPairing": True,
                        "error": "Token da TV Samsung expirou ou foi revogado. Clique em Parear TV novamente.",
                    }
                data = msg.get("data") if isinstance(msg.get("data"), dict) else {}
                new_tok = data.get("token")
                if new_tok and new_tok != token:
                    _tv_set_token_entry("samsung", ip, mac=mac, token=new_tok)
            ws.send_json(payload_obj)
            time.sleep(0.15)
        return {"ok": True, "brand": "samsung", "ip": ip}
    except Exception as e:
        return {"ok": False, "brand": "samsung", "ip": ip, "error": "Erro ao enviar comando para TV Samsung: %s" % e}


def _tv_samsung_send_key(ip, mac, key_code):
    payload = {
        "method": "ms.remote.control",
        "params": {
            "Cmd": "Click",
            "DataOfCmd": key_code,
            "Option": "false",
            "TypeOfRemote": "SendRemoteKey",
        },
    }
    res = _tv_samsung_send_ws(ip, mac, payload)
    if res.get("ok"):
        res["key"] = key_code
        res["message"] = "Tecla %s enviada para TV Samsung." % key_code
    return res


def _tv_samsung_launch_app(ip, mac, app_id):
    import urllib.error
    import urllib.request

    key = str(app_id or "").strip()
    candidates = SAMSUNG_APP_IDS.get(key.lower(), [key]) if key else []
    if not candidates:
        return {"ok": False, "brand": "samsung", "ip": ip, "error": "appId não informado."}

    last_err = ""
    for tid in candidates:
        url = "http://%s:8001/api/v2/applications/%s" % (ip, tid)
        req = urllib.request.Request(url, data=b"", method="POST")
        try:
            with urllib.request.urlopen(req, timeout=4.0) as resp:
                if 200 <= resp.status < 300:
                    return {
                        "ok": True,
                        "brand": "samsung",
                        "ip": ip,
                        "appId": tid,
                        "method": "rest",
                        "message": "App %s iniciado na TV Samsung." % key,
                    }
        except urllib.error.HTTPError as e:
            last_err = "HTTP %d" % e.code
        except Exception as e:
            last_err = str(e)

    # Fallback via WebSocket ed.apps.launch
    tid = candidates[0]
    action_type = "NATIVE_LAUNCH" if tid == "org.tizen.browser" else "DEEP_LINK"
    ws_payload = {
        "method": "ms.channel.emit",
        "params": {
            "event": "ed.apps.launch",
            "to": "host",
            "data": {
                "action_type": action_type,
                "appId": tid,
            },
        },
    }
    res = _tv_samsung_send_ws(ip, mac, ws_payload)
    if res.get("ok"):
        res["appId"] = tid
        res["method"] = "ws"
        res["message"] = "App %s iniciado via WebSocket na TV Samsung." % key
        return res
    if last_err and not res.get("needsPairing"):
        res["restError"] = last_err
    return res


def _tv_lg_connect(ip, timeout=4.0):
    last_err = None
    for url in ("wss://%s:3001" % ip, "ws://%s:3000" % ip):
        try:
            return _SimpleWS.connect(url, timeout=timeout)
        except Exception as e:
            last_err = e
    raise ConnectionError("Falha ao conectar SSAP em %s (3001/3000): %s" % (ip, last_err))


def _tv_lg_register(ws, client_key=None, timeout=5.0, allow_prompt=False):
    payload = {
        "forcePairing": False,
        "pairingType": "PROMPT",
        "manifest": LG_REGISTER_MANIFEST,
    }
    if client_key:
        payload["client-key"] = client_key
    ws.send_json({"id": "reg_1", "type": "register", "payload": payload})
    deadline = time.time() + float(timeout)
    while time.time() < deadline:
        rem = max(0.3, deadline - time.time())
        msg = ws.recv_json(timeout=rem)
        if msg is None:
            return False, None, "Conexão encerrada pela TV LG."
        mtype = msg.get("type")
        mpayload = msg.get("payload") if isinstance(msg.get("payload"), dict) else {}
        if mtype == "registered":
            ck = mpayload.get("client-key") or client_key
            return True, ck, ""
        if mtype == "response":
            if mpayload.get("pairingType") == "PROMPT":
                if not allow_prompt:
                    return False, None, "NEEDS_PAIRING"
                continue
        if mtype == "error":
            return False, None, str(msg.get("error") or mpayload or "Erro SSAP")
    return False, None, "Tempo esgotado aguardando confirmação na TV LG."


def _tv_lg_request(ws, uri, payload=None, req_id="req_1", timeout=4.0):
    frame = {"id": req_id, "type": "request", "uri": uri}
    if payload is not None:
        frame["payload"] = payload
    ws.send_json(frame)
    deadline = time.time() + float(timeout)
    while time.time() < deadline:
        rem = max(0.3, deadline - time.time())
        msg = ws.recv_json(timeout=rem)
        if msg is None:
            return False, {"error": "Conexão encerrada pela TV LG."}
        if msg.get("id") == req_id:
            mp = msg.get("payload") if isinstance(msg.get("payload"), dict) else {}
            if msg.get("type") == "error" or mp.get("returnValue") is False:
                return False, mp or msg
            return True, mp
    return False, {"error": "Timeout na resposta SSAP (%s)" % uri}


def _tv_lg_pair(ip, mac, timeout=20.0):
    try:
        with _tv_lg_connect(ip, timeout=5.0) as ws:
            ok, ck, err = _tv_lg_register(ws, client_key=None, timeout=timeout, allow_prompt=True)
            if ok and ck:
                _tv_set_token_entry("lg", ip, mac=mac, client_key=ck)
                return {
                    "ok": True,
                    "brand": "lg",
                    "ip": ip,
                    "paired": True,
                    "message": "TV LG webOS pareada!",
                }
            return {
                "ok": False,
                "brand": "lg",
                "ip": ip,
                "paired": False,
                "needsPairing": True,
                "error": err or "Aceite o pedido de pareamento na tela da TV LG.",
            }
    except Exception as e:
        return {
            "ok": False,
            "brand": "lg",
            "ip": ip,
            "paired": False,
            "error": "Falha ao parear TV LG: %s" % e,
        }


def _tv_lg_probe_authenticated(ip, client_key):
    info = {"volume": None, "muted": None, "currentApp": None, "model": None, "inputs": None}
    if not client_key:
        return info
    try:
        with _tv_lg_connect(ip, timeout=2.5) as ws:
            ok, _, _ = _tv_lg_register(ws, client_key=client_key, timeout=2.5, allow_prompt=False)
            if not ok:
                return info
            ok_v, vdata = _tv_lg_request(ws, "ssap://audio/getVolume", req_id="st_vol", timeout=2.0)
            if ok_v and isinstance(vdata, dict):
                if isinstance(vdata.get("volume"), int):
                    info["volume"] = vdata["volume"]
                elif isinstance(vdata.get("volumeStatus"), dict) and isinstance(vdata["volumeStatus"].get("volume"), int):
                    info["volume"] = vdata["volumeStatus"]["volume"]
                if isinstance(vdata.get("muted"), bool):
                    info["muted"] = vdata["muted"]
                elif isinstance(vdata.get("volumeStatus"), dict) and isinstance(vdata["volumeStatus"].get("muteStatus"), bool):
                    info["muted"] = vdata["volumeStatus"]["muteStatus"]
            ok_a, adata = _tv_lg_request(ws, "ssap://com.webos.applicationManager/getForegroundAppInfo", req_id="st_app", timeout=2.0)
            if ok_a and isinstance(adata, dict):
                info["currentApp"] = adata.get("appId") or None
            ok_s, sdata = _tv_lg_request(ws, "ssap://system/getSystemInfo", req_id="st_sys", timeout=1.5)
            if ok_s and isinstance(sdata, dict):
                info["model"] = sdata.get("modelName") or None
            ok_i, idata = _tv_lg_request(ws, "ssap://tv/getExternalInputList", req_id="st_inp", timeout=1.5)
            if ok_i and isinstance(idata, dict) and isinstance(idata.get("devices"), list):
                parsed_inputs = []
                for item in idata["devices"]:
                    if isinstance(item, dict) and item.get("id"):
                        parsed_inputs.append({"id": item["id"], "name": item.get("label") or item["id"]})
                if parsed_inputs:
                    info["inputs"] = parsed_inputs
    except Exception:
        pass
    return info


def _tv_lg_send_pointer_button(ws, button_name):
    ok, data = _tv_lg_request(ws, "ssap://com.webos.service.networkinput/getPointerInputSocket", req_id="ptr_1", timeout=3.0)
    if not ok or not isinstance(data, dict) or not data.get("socketPath"):
        return False, "Não foi possível obter PointerInputSocket da TV LG."
    with _SimpleWS.connect(data["socketPath"], timeout=3.0) as pws:
        pws.send_text("type:button\nname:%s\n\n" % button_name)
        time.sleep(0.1)
    return True, ""


def cmd_tv_status(p):
    resolved_id, ip, mac, brand, dev = _tv_resolve_target(p)

    # Probe ping + relevant ports in parallel
    probe_ports = [8001, 8002] if brand == "samsung" else ([3000, 3001] if brand == "lg" else [8001, 8002, 3000, 3001])
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(probe_ports) + 1) as pool:
        f_ping = pool.submit(_lan_icmp_ping, ip, 1)
        port_futs = {pt: pool.submit(_lan_tcp_open, ip, pt, 0.8) for pt in probe_ports}
        ping_ok, ping_ms = f_ping.result()
        open_ports = [pt for pt in probe_ports if port_futs[pt].result()]

    # Auto-detect brand from open ports if omitted/unknown
    if not brand:
        if 8001 in open_ports or 8002 in open_ports:
            brand = "samsung"
        elif 3000 in open_ports or 3001 in open_ports:
            brand = "lg"
        else:
            brand = "unknown"

    if brand == "samsung":
        info = _tv_samsung_info(ip, timeout=2.0) if (8001 in open_ports or ping_ok) else None
        d = info.get("device") if isinstance(info, dict) and isinstance(info.get("device"), dict) else {}
        if info and 8001 not in open_ports:
            open_ports = sorted(set(open_ports + [8001]))
        online = bool(info is not None or open_ports or ping_ok)
        raw_ps = str(d.get("PowerState") or "").strip().lower()
        if raw_ps:
            power_state = raw_ps
        elif online:
            power_state = "on" if open_ports else "standby"
        else:
            power_state = "offline"
        resolved_mac = _lan_norm_mac(d.get("wifiMac")) or mac
        tok_entry = _tv_get_token_entry("samsung", ip, mac=resolved_mac)
        paired = bool(tok_entry and tok_entry.get("token"))
        return {
            "ok": True,
            "id": resolved_id,
            "ip": ip,
            "mac": resolved_mac,
            "brand": "samsung",
            "name": d.get("name") or (dev.get("name") if dev else None) or "Samsung TV",
            "model": d.get("modelName") or (dev.get("hostname") if dev else None) or "",
            "os": d.get("OS") or "Tizen",
            "online": online,
            "powerState": power_state,
            "paired": paired,
            "pingMs": ping_ms,
            "volume": None,
            "muted": None,
            "currentApp": None,
            "ports": open_ports,
            "apps": list(TV_APPS_CATALOG),
            "inputs": list(TV_DEFAULT_INPUTS),
            "resolution": d.get("resolution") or None,
            "wifiMac": d.get("wifiMac") or resolved_mac,
            "tokenAuthSupport": str(d.get("TokenAuthSupport") or "").lower() == "true" if d else None,
        }

    if brand == "lg":
        online = bool(open_ports or ping_ok)
        tok_entry = _tv_get_token_entry("lg", ip, mac=mac)
        client_key = tok_entry.get("clientKey") if tok_entry else None
        paired = bool(client_key)
        ssap_info = _tv_lg_probe_authenticated(ip, client_key) if (paired and (3000 in open_ports or 3001 in open_ports)) else {}
        if 3000 in open_ports or 3001 in open_ports:
            power_state = "on"
        elif ping_ok:
            power_state = "standby"
        else:
            power_state = "offline"
        return {
            "ok": True,
            "id": resolved_id,
            "ip": ip,
            "mac": mac,
            "brand": "lg",
            "name": (dev.get("name") if dev else None) or "LG webOS TV",
            "model": ssap_info.get("model") or (dev.get("hostname") if dev else None) or "LGwebOSTV",
            "os": "webOS",
            "online": online,
            "powerState": power_state,
            "paired": paired,
            "pingMs": ping_ms,
            "volume": ssap_info.get("volume"),
            "muted": ssap_info.get("muted"),
            "currentApp": ssap_info.get("currentApp"),
            "ports": open_ports,
            "apps": list(TV_APPS_CATALOG),
            "inputs": ssap_info.get("inputs") or list(TV_DEFAULT_INPUTS),
        }

    return {
        "ok": True,
        "id": resolved_id,
        "ip": ip,
        "mac": mac,
        "brand": "unknown",
        "name": (dev.get("name") if dev else None) or ip,
        "model": (dev.get("hostname") if dev else None) or "",
        "os": "",
        "online": bool(ping_ok or open_ports),
        "powerState": "on" if open_ports else ("standby" if ping_ok else "offline"),
        "paired": False,
        "pingMs": ping_ms,
        "volume": None,
        "muted": None,
        "currentApp": None,
        "ports": open_ports,
        "apps": list(TV_APPS_CATALOG),
        "inputs": list(TV_DEFAULT_INPUTS),
    }


def cmd_tv_action(p):
    resolved_id, ip, mac, brand, _ = _tv_resolve_target(p)
    action = str(p.get("action") or "").strip().lower()
    valid_actions = ("pair", "wake", "power-off", "key", "volume-up", "volume-down", "mute", "launch-app", "set-input", "toast")
    if action not in valid_actions:
        return {"ok": False, "id": resolved_id, "ip": ip, "action": action, "error": "Ação de TV inválida: %s" % action}

    if action == "wake":
        if not mac:
            return {"ok": False, "id": resolved_id, "ip": ip, "action": "wake", "error": "MAC da TV não encontrado para Wake-on-LAN."}
        wake_res = cmd_lan_wake({"deviceId": resolved_id, "ip": ip, "mac": mac, "broadcast": "192.168.1.255"})
        wake_res["action"] = "wake"
        wake_res["brand"] = brand or "unknown"
        wake_res["ip"] = ip
        wake_res["message"] = "Pacotes Wake-on-LAN (3 bursts) enviados para %s (%s)." % (mac, ip)
        return wake_res

    if not brand:
        if _lan_tcp_open(ip, 8001, 0.7) or _lan_tcp_open(ip, 8002, 0.7):
            brand = "samsung"
        elif _lan_tcp_open(ip, 3001, 0.7) or _lan_tcp_open(ip, 3000, 0.7):
            brand = "lg"
        else:
            return {"ok": False, "id": resolved_id, "ip": ip, "action": action, "error": "Não foi possível detectar a marca da TV (informe brand='samsung' ou 'lg')."}

    if action == "pair":
        try:
            pair_timeout = max(5.0, min(float(p.get("timeout", 20.0)), 35.0))
        except (TypeError, ValueError):
            pair_timeout = 20.0
        if brand == "samsung":
            res = _tv_samsung_pair(ip, mac, timeout=pair_timeout)
        else:
            res = _tv_lg_pair(ip, mac, timeout=pair_timeout)
        res["id"] = resolved_id
        res["action"] = "pair"
        return res

    # ---- Samsung actions ----
    if brand == "samsung":
        if action in ("volume-up", "volume-down", "mute", "power-off", "key"):
            if action == "volume-up":
                key_code = "KEY_VOLUP"
            elif action == "volume-down":
                key_code = "KEY_VOLDOWN"
            elif action == "mute":
                key_code = "KEY_MUTE"
            elif action == "power-off":
                key_code = "KEY_POWER"
            else:
                raw_k = str(p.get("key") or "").strip().upper()
                if not raw_k:
                    return {"ok": False, "id": resolved_id, "brand": "samsung", "ip": ip, "action": "key", "error": "Tecla não informada."}
                key_code = raw_k if raw_k.startswith("KEY_") else SAMSUNG_KEY_ALIASES.get(raw_k, "KEY_" + raw_k)
            res = _tv_samsung_send_key(ip, mac, key_code)
            res["id"] = resolved_id
            res["action"] = action
            return res

        if action == "launch-app":
            res = _tv_samsung_launch_app(ip, mac, p.get("appId"))
            res["id"] = resolved_id
            res["action"] = "launch-app"
            return res

        if action == "set-input":
            inp = str(p.get("inputId") or "").strip().upper().replace("_", "")
            key_code = SAMSUNG_KEY_ALIASES.get(inp, "KEY_SOURCE")
            res = _tv_samsung_send_key(ip, mac, key_code)
            res["id"] = resolved_id
            res["action"] = "set-input"
            res["inputId"] = p.get("inputId")
            return res

        if action == "toast":
            return {
                "ok": False,
                "id": resolved_id,
                "brand": "samsung",
                "ip": ip,
                "action": "toast",
                "error": "TVs Samsung Tizen não suportam notificações toast via WebSocket local.",
            }

    # ---- LG webOS actions ----
    if brand == "lg":
        tok_entry = _tv_get_token_entry("lg", ip, mac=mac)
        client_key = tok_entry.get("clientKey") if tok_entry else None
        if not client_key:
            return {
                "ok": False,
                "id": resolved_id,
                "brand": "lg",
                "ip": ip,
                "action": action,
                "needsPairing": True,
                "error": "Clique em Parear TV e aceite o aviso na tela da TV.",
            }

        try:
            with _tv_lg_connect(ip, timeout=5.0) as ws:
                ok_reg, _, reg_err = _tv_lg_register(ws, client_key=client_key, timeout=4.0, allow_prompt=False)
                if not ok_reg:
                    if reg_err == "NEEDS_PAIRING":
                        _tv_clear_token_entry(ip, mac=mac)
                        return {
                            "ok": False,
                            "id": resolved_id,
                            "brand": "lg",
                            "ip": ip,
                            "action": action,
                            "needsPairing": True,
                            "error": "Pareamento LG revogado/expirado. Clique em Parear TV e aceite na tela.",
                        }
                    return {"ok": False, "id": resolved_id, "brand": "lg", "ip": ip, "action": action, "error": reg_err}

                if action == "volume-up":
                    ok_r, data = _tv_lg_request(ws, "ssap://audio/volumeUp", req_id="lg_vu")
                    return {"ok": ok_r, "id": resolved_id, "brand": "lg", "ip": ip, "action": action, "data": data}

                if action == "volume-down":
                    ok_r, data = _tv_lg_request(ws, "ssap://audio/volumeDown", req_id="lg_vd")
                    return {"ok": ok_r, "id": resolved_id, "brand": "lg", "ip": ip, "action": action, "data": data}

                if action == "mute":
                    target_mute = p.get("mute")
                    if not isinstance(target_mute, bool):
                        ok_v, vdata = _tv_lg_request(ws, "ssap://audio/getVolume", req_id="lg_gv")
                        cur_muted = bool(vdata.get("muted")) if (ok_v and isinstance(vdata, dict)) else False
                        target_mute = not cur_muted
                    ok_r, data = _tv_lg_request(ws, "ssap://audio/setMute", {"mute": target_mute}, req_id="lg_mt")
                    return {"ok": ok_r, "id": resolved_id, "brand": "lg", "ip": ip, "action": action, "muted": target_mute, "data": data}

                if action == "power-off":
                    ok_r, data = _tv_lg_request(ws, "ssap://system/turnOff", req_id="lg_po")
                    return {"ok": ok_r, "id": resolved_id, "brand": "lg", "ip": ip, "action": action, "data": data}

                if action == "launch-app":
                    raw_app = str(p.get("appId") or "").strip()
                    if not raw_app:
                        return {"ok": False, "id": resolved_id, "brand": "lg", "ip": ip, "action": action, "error": "appId não informado."}
                    target_app = LG_APP_IDS.get(raw_app.lower(), raw_app)
                    ok_r, data = _tv_lg_request(ws, "ssap://system.launcher/launch", {"id": target_app}, req_id="lg_la")
                    return {"ok": ok_r, "id": resolved_id, "brand": "lg", "ip": ip, "action": action, "appId": target_app, "data": data}

                if action == "set-input":
                    inp = str(p.get("inputId") or "").strip()
                    if not inp:
                        return {"ok": False, "id": resolved_id, "brand": "lg", "ip": ip, "action": action, "error": "inputId não informado."}
                    ok_r, data = _tv_lg_request(ws, "ssap://tv/switchInput", {"inputId": inp}, req_id="lg_in")
                    return {"ok": ok_r, "id": resolved_id, "brand": "lg", "ip": ip, "action": action, "inputId": inp, "data": data}

                if action == "toast":
                    msg_txt = str(p.get("message") or "").strip()
                    if not msg_txt:
                        return {"ok": False, "id": resolved_id, "brand": "lg", "ip": ip, "action": action, "error": "Mensagem toast vazia."}
                    ok_r, data = _tv_lg_request(ws, "ssap://system.notifications/createToast", {"message": msg_txt}, req_id="lg_to")
                    return {"ok": ok_r, "id": resolved_id, "brand": "lg", "ip": ip, "action": action, "data": data}

                if action == "key":
                    raw_k = str(p.get("key") or "").strip().upper()
                    if raw_k.startswith("KEY_"):
                        raw_k = raw_k[4:]
                    ssap_key_map = {
                        "VOLUP": "ssap://audio/volumeUp",
                        "VOLDOWN": "ssap://audio/volumeDown",
                        "POWER": "ssap://system/turnOff",
                        "PLAY": "ssap://media.controls/play",
                        "PAUSE": "ssap://media.controls/pause",
                        "STOP": "ssap://media.controls/stop",
                        "REWIND": "ssap://media.controls/rewind",
                        "FF": "ssap://media.controls/fastForward",
                        "CHUP": "ssap://tv/channelUp",
                        "CHDOWN": "ssap://tv/channelDown",
                    }
                    if raw_k == "MUTE":
                        ok_v, vdata = _tv_lg_request(ws, "ssap://audio/getVolume", req_id="lg_gv2")
                        cur_muted = bool(vdata.get("muted")) if (ok_v and isinstance(vdata, dict)) else False
                        ok_r, data = _tv_lg_request(ws, "ssap://audio/setMute", {"mute": not cur_muted}, req_id="lg_mt2")
                        return {"ok": ok_r, "id": resolved_id, "brand": "lg", "ip": ip, "action": action, "key": raw_k, "data": data}
                    if raw_k in ssap_key_map:
                        ok_r, data = _tv_lg_request(ws, ssap_key_map[raw_k], req_id="lg_k")
                        return {"ok": ok_r, "id": resolved_id, "brand": "lg", "ip": ip, "action": action, "key": raw_k, "data": data}
                    btn_map = {
                        "UP": "UP", "DOWN": "DOWN", "LEFT": "LEFT", "RIGHT": "RIGHT",
                        "ENTER": "ENTER", "OK": "ENTER", "RETURN": "BACK", "BACK": "BACK",
                        "HOME": "HOME", "EXIT": "EXIT", "MENU": "MENU", "INFO": "INFO",
                        "SOURCE": "HOME",
                    }
                    btn = btn_map.get(raw_k, raw_k)
                    ok_b, err_b = _tv_lg_send_pointer_button(ws, btn)
                    return {"ok": ok_b, "id": resolved_id, "brand": "lg", "ip": ip, "action": action, "key": btn, "error": err_b or None}
        except Exception as e:
            return {"ok": False, "id": resolved_id, "brand": "lg", "ip": ip, "action": action, "error": "Erro SSAP LG: %s" % e}

    return {"ok": False, "id": resolved_id, "ip": ip, "action": action, "error": "Ação TV não tratada."}


# ------------------------------------------------------------------------ cli

COMMANDS = {"probe": cmd_probe, "ls": cmd_ls, "unlock-screen": cmd_unlock_screen,
            "unlock-keyring": cmd_unlock_keyring, "sudo": cmd_sudo, "polkit": cmd_polkit,
            "detect": cmd_detect, "install-package": cmd_install_package, "setup": cmd_setup,
            "services": cmd_services, "service-action": cmd_service_action, "service-logs": cmd_service_logs,
            "containers": cmd_containers, "container-action": cmd_container_action,
            "container-detail": cmd_container_detail, "processes": cmd_processes, "process-kill": cmd_process_kill,
            "system": cmd_system, "system-action": cmd_system_action,
            "docker-inspect": cmd_docker_inspect, "docker-compose": cmd_docker_compose, "docker-remove": cmd_docker_remove,
            "docker-exec": cmd_docker_exec, "docker-images": cmd_docker_images, "docker-image-remove": cmd_docker_image_remove,
            "file-read": cmd_file_read, "file-write": cmd_file_write, "ports": cmd_ports, "ufw-action": cmd_ufw_action,
            "tailscale": cmd_tailscale, "tailscale-action": cmd_tailscale_action,
            "cloudflare": cmd_cloudflare, "cloudflare-action": cmd_cloudflare_action,
            "memory": cmd_memory, "hardware": cmd_hardware, "tool-install": cmd_tool_install,
            "memory-action": cmd_memory_action, "mem-tool": cmd_mem_tool,
            "packages": cmd_packages, "package-action": cmd_package_action,
            "cleanup-scan": cmd_cleanup_scan, "cleanup-run": cmd_cleanup_run,
            "ai-agents": cmd_ai_agents, "ai-agent-action": cmd_ai_agent_action,
            "lan-devices": cmd_lan_devices, "lan-wake": cmd_lan_wake,
            "lan-device-save": cmd_lan_device_save, "lan-device-delete": cmd_lan_device_delete,
            "lan-device-action": cmd_lan_device_action,
            "ps4-status": cmd_ps4_status, "ps4-fs": cmd_ps4_fs, "ps4-action": cmd_ps4_action,
            "tv-status": cmd_tv_status, "tv-action": cmd_tv_action}


def interactive_setup():
    import getpass
    print("Home Lab: preparar este computador para acesso remoto\n")
    status = grd_status() if shutil.which("grdctl") else {}
    params = {}
    if status.get("hasCredentials"):
        print("Já existe uma credencial RDP configurada; ela será mantida.")
    else:
        params["rdpUser"] = input("Usuário RDP (novo): ").strip()
        params["rdpPassword"] = getpass.getpass("Senha RDP (nova): ")
    result = cmd_setup(params)
    for s in result["steps"]:
        print("  [%s] %s %s" % ("ok" if s["ok"] else "FALHOU", s["name"], s["detail"]))
    if result["ok"]:
        info = cmd_detect({})
        print("\nPronto. No app Home Lab do Mac, adicione um ambiente com:")
        print("  SSH:          %s@%s" % (info["user"], info.get("tailscaleName") or info.get("lanIP") or info["hostname"]))
        print("  Porta RDP:    %s" % result["rdp"].get("port"))
        print("  Fingerprint:  %s" % result["rdp"].get("fingerprint"))
    return 0 if result["ok"] else 1


def main():
    raw = globals().get("HOMELAB_PARAMS")
    command = sys.argv[1] if len(sys.argv) > 1 else ""
    if raw is None and command == "setup" and sys.stdin.isatty():
        return interactive_setup()
    if raw is None and command == "status":
        command = "probe"
    if command not in COMMANDS:
        print(__doc__.strip() if "__doc__" in globals() and __doc__ else "usage: homelab-host setup|status")
        return 2
    if command not in READ_ONLY_COMMANDS:
        clear_cache()
    params = json.loads(base64.b64decode(raw)) if raw else {}
    try:
        print(json.dumps(COMMANDS[command](params)))
    except Exception as e:
        print(json.dumps({"ok": False, "error": "%s: %s" % (type(e).__name__, e)}))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
