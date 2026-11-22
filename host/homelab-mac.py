#!/usr/bin/env python3
"""homelab-mac: macOS host side of the Home Lab app.

Implements the exact same JSON command contract as homelab-host.py, natively
for macOS (Apple Silicon & Intel Macs), using only Python 3 stdlib and built-in
macOS tools (sysctl, vm_stat, ioreg, system_profiler, launchctl, lsof, pmset,
brew, docker, tailscale, cloudflared, vmmap).

Every command prints one JSON object. Secrets arrive in HOMELAB_PARAMS and are
never written to disk, argv, or logs.
"""
import base64
import concurrent.futures
import glob
import json
import os
import plistlib
import pwd
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

VERSION = "1.5-mac"

EXTRA_PATHS = [
    os.path.expanduser("~/.local/bin"),
    os.path.expanduser("~/.opencode/bin"),
    os.path.expanduser("~/.npm-global/bin"),
    os.path.expanduser("~/.local/share/npm-global/bin"),
    os.path.expanduser("~/.kimi-code/bin"),
    os.path.expanduser("~/.grok/bin"),
    os.path.expanduser("~/.local/share/mise/shims"),
    "/opt/homebrew/bin",
    "/opt/homebrew/sbin",
    "/usr/local/bin",
    "/usr/local/sbin",
    os.path.expanduser("~/.orbstack/bin"),
    "/Applications/Tailscale.app/Contents/MacOS",
    "/usr/bin",
    "/bin",
    "/usr/sbin",
    "/sbin",
]
os.environ["PATH"] = ":".join(
    dict.fromkeys(EXTRA_PATHS + os.environ.get("PATH", "").split(":"))
)

uid = os.getuid()
HOME = os.path.expanduser("~")
CACHE_DIR = os.path.join(tempfile.gettempdir(), "homelab-mac-%d" % uid)
os.makedirs(CACHE_DIR, mode=0o700, exist_ok=True)


def which_any(*names):
    for name in names:
        if os.path.isabs(name) and os.access(name, os.X_OK):
            return name
        found = shutil.which(name)
        if found:
            return found
    return None


def sh(*cmd, timeout=8, stdin=None):
    try:
        r = subprocess.run(
            cmd, capture_output=True, text=True, timeout=timeout, input=stdin, errors="replace"
        )
        return r.stdout.strip()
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


def tail(text, lines=40):
    return "\n".join((text or "").splitlines()[-lines:])


def human_bytes(n):
    n = float(n or 0)
    for unit in ("B", "KB", "MB", "GB", "TB", "PB"):
        if n < 1000 or unit == "PB":
            return ("%.0f %s" if unit in ("B", "KB") or n >= 100 else "%.1f %s") % (n, unit)
        n /= 1000.0


def rows_of(pairs):
    return [[k, str(v)] for k, v in pairs if v not in (None, "", [])]


def fmt_uptime(seconds):
    days, rest = divmod(int(seconds), 86400)
    hours, rest = divmod(rest, 3600)
    return ("%dd " % days if days else "") + "%dh %02dmin" % (hours, rest // 60)


def sudo_env():
    env = dict(os.environ)
    env["LC_ALL"] = "C"
    return env


def sudo_passwordless():
    try:
        return subprocess.run(
            ["sudo", "-n", "true"], capture_output=True, env=sudo_env(), timeout=4
        ).returncode == 0
    except Exception:
        return False


def sudo_check(password):
    if sudo_passwordless():
        return True
    if not password:
        return False
    try:
        r = subprocess.run(
            ["sudo", "-S", "-k", "-p", "", "true"],
            input=password + "\n",
            capture_output=True,
            text=True,
            timeout=15,
            env=sudo_env(),
        )
        return r.returncode == 0
    except Exception:
        return False


def sudo_run(password, argv, timeout=120, extra_env=None):
    passwordless = sudo_passwordless()
    cmd = ["sudo", "-n"] if passwordless else ["sudo", "-S", "-p", ""]
    if extra_env:
        cmd += ["env"] + ["%s=%s" % kv for kv in extra_env.items()]
    try:
        r = subprocess.run(
            cmd + list(argv),
            input=None if passwordless else (password or "") + "\n",
            stdin=subprocess.DEVNULL if passwordless else None,
            capture_output=True,
            text=True,
            timeout=timeout,
            env=sudo_env(),
            errors="replace",
        )
        return r.returncode, (r.stdout + r.stderr).strip()
    except subprocess.TimeoutExpired:
        return 124, "timed out after %ds" % timeout


def tailscale_bin():
    return which_any(
        "tailscale",
        "/opt/homebrew/bin/tailscale",
        "/usr/local/bin/tailscale",
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
    )


def docker_bin():
    return which_any("docker", "/usr/local/bin/docker", "/opt/homebrew/bin/docker", os.path.expanduser("~/.orbstack/bin/docker"))


def docker_run(*args, timeout=30, cwd=None):
    binary = docker_bin()
    if not binary:
        return 127, "docker não encontrado"
    try:
        r = subprocess.run(
            [binary] + list(args),
            capture_output=True,
            text=True,
            timeout=timeout,
            cwd=cwd,
            errors="replace",
        )
        return r.returncode, (r.stdout + r.stderr).strip()
    except subprocess.TimeoutExpired:
        return 124, "tempo esgotado"
    except Exception as e:
        return 1, str(e)


# ----------------------------------------------------------------- macOS telemetry helpers

def uptime_seconds():
    raw = sh("sysctl", "-n", "kern.boottime")
    m = re.search(r"sec\s*=\s*(\d+)", raw)
    if m:
        return max(0, int(time.time() - int(m.group(1))))
    return 0


def parse_vm_stat():
    raw = sh("vm_stat")
    page_size = 16384
    m = re.search(r"page size of (\d+) bytes", raw)
    if m:
        page_size = int(m.group(1))
    stats = {}
    for line in raw.splitlines():
        if ":" not in line:
            continue
        k, v = line.split(":", 1)
        num = re.search(r"(\d+)", v)
        if num:
            stats[k.strip().strip('"')] = int(num.group(1))
    return page_size, stats


def parse_swapusage():
    raw = sh("sysctl", "-n", "vm.swapusage")
    out = {"total": 0.0, "used": 0.0, "free": 0.0}
    for key in ("total", "used", "free"):
        m = re.search(r"%s\s*=\s*([\d.]+)([KMGTP]?)" % key, raw)
        if m:
            val, unit = float(m.group(1)), m.group(2).upper()
            mult = {"K": 1 / 1024.0, "M": 1.0, "G": 1024.0, "T": 1048576.0}.get(unit, 1.0)
            out[key] = val * mult
    return out


def meminfo_kb():
    """Maps macOS vm_stat + sysctl into Linux /proc/meminfo kB keys so Swift's memoryBreakdown() works identically."""
    total_bytes = int(sh("sysctl", "-n", "hw.memsize") or 0)
    total_kb = total_bytes // 1024
    page_size, vs = parse_vm_stat()
    pkb = page_size // 1024

    free_kb = (vs.get("Pages free", 0) + vs.get("Pages speculative", 0)) * pkb
    wired_kb = vs.get("Pages wired down", 0) * pkb
    compressed_kb = vs.get("Pages occupied by compressor", 0) * pkb
    file_backed_kb = vs.get("File-backed pages", 0) * pkb
    purgeable_kb = vs.get("Pages purgeable", 0) * pkb
    inactive_kb = vs.get("Pages inactive", 0) * pkb
    anon_kb = vs.get("Anonymous pages", 0) * pkb

    # Cached (file-backed) and purgeable are reclaimable; wired is kernel; compressed is mapped to Buffers
    # so the breakdown donut shows Apps, Kernel (Wired), Cache (File-backed), Buffers (Compressed), Free!
    cached_kb = max(0, file_backed_kb - purgeable_kb)
    reclaimable_kb = purgeable_kb
    buffers_kb = compressed_kb
    avail_kb = min(total_kb, free_kb + file_backed_kb + purgeable_kb)
    if total_kb and avail_kb == 0:
        avail_kb = min(total_kb, free_kb + inactive_kb)

    swap = parse_swapusage()
    swap_total_kb = int(swap["total"] * 1024)
    swap_free_kb = int(swap["free"] * 1024)

    return {
        "MemTotal": total_kb,
        "MemFree": min(total_kb, free_kb),
        "MemAvailable": avail_kb,
        "Buffers": buffers_kb,
        "Cached": cached_kb,
        "SReclaimable": reclaimable_kb,
        "SUnreclaim": wired_kb,
        "KernelStack": 0,
        "PageTables": 0,
        "Shmem": 0,
        "SwapTotal": swap_total_kb,
        "SwapFree": swap_free_kb,
        "Committed_AS": anon_kb + wired_kb + compressed_kb,
        "CommitLimit": total_kb + swap_total_kb,
        "Dirty": 0,
        "Writeback": 0,
    }, vs


def apple_gpu_info():
    raw = sh("ioreg", "-r", "-d", "1", "-c", "AGXAccelerator", timeout=5)
    if not raw:
        return None
    model_m = re.search(r'"model"\s*=\s*"([^"]+)"', raw)
    name = model_m.group(1) if model_m else "Apple GPU"
    perf_m = re.search(r'"PerformanceStatistics"\s*=\s*\{([^}]+)\}', raw)
    util = 0.0
    in_use_mb = 0.0
    alloc_mb = 0.0
    if perf_m:
        body = perf_m.group(1)
        def grab(key):
            m = re.search(r'"%s"\s*=\s*(\d+)' % re.escape(key), body)
            return int(m.group(1)) if m else None
        util = float(grab("Device Utilization %") or grab("Renderer Utilization %") or 0)
        in_use_mb = (grab("In use system memory") or 0) / 1048576.0
        alloc_mb = (grab("Alloc system memory") or 0) / 1048576.0
    total_bytes = int(sh("sysctl", "-n", "hw.memsize") or 0)
    # Unified memory: show recommended max GPU working set (~75% of unified RAM) or allocated
    vram_total_mb = max(alloc_mb, (total_bytes / 1048576.0) * 0.75) if total_bytes else max(alloc_mb, 1024.0)
    return {
        "name": name,
        "util": util,
        "memUsedMB": round(in_use_mb, 1),
        "memTotalMB": round(vram_total_mb, 1),
        "temp": None,
        "power": None,
        "fan": None,
    }


def net_sample():
    rx = tx = 0
    seen = set()
    for line in sh("netstat", "-ibn", timeout=4).splitlines()[1:]:
        parts = line.split()
        if len(parts) < 10:
            continue
        iface = parts[0]
        if not iface.startswith("en") or iface in seen:
            continue
        if "<Link#" not in parts[2]:
            continue
        try:
            ibytes = int(parts[6])
            obytes = int(parts[9])
            seen.add(iface)
            rx += ibytes
            tx += obytes
        except ValueError:
            continue
    return rx, tx


def addresses_info():
    info = {}
    for iface in ("en0", "en1", "en2", "en3"):
        ip = sh("ipconfig", "getifaddr", iface, timeout=2)
        if ip and re.match(r"^\d+\.\d+\.\d+\.\d+$", ip):
            info["lanIP"] = ip
            break
    ts = tailscale_bin()
    if ts:
        ts_ip = sh(ts, "ip", "-4", timeout=3)
        if ts_ip:
            info["tailscaleIP"] = ts_ip.splitlines()[0].strip()
    return info


def local_port_open(port):
    try:
        with socket.create_connection(("127.0.0.1", int(port)), timeout=0.4):
            return True
    except OSError:
        return False


def disks_list():
    result = []
    seen_devs = set()
    mounts = ["/"]
    if os.path.isdir("/Volumes"):
        for name in sorted(os.listdir("/Volumes")):
            full = os.path.join("/Volumes", name)
            if os.path.ismount(full) and not os.path.islink(full):
                if name.startswith(".") or name in ("Recovery", "Preboot", "VM", "Update"):
                    continue
                mounts.append(full)
    for mount in mounts:
        try:
            st = os.statvfs(mount)
            dev = os.stat(mount).st_dev
            if dev in seen_devs:
                continue
            seen_devs.add(dev)
            total = st.f_blocks * st.f_frsize / 1e9
            if total < 1.0:
                continue
            avail = st.f_bavail * st.f_frsize / 1e9
            result.append({"mount": mount, "totalGB": round(total, 2), "usedGB": round(max(0.0, total - avail), 2)})
        except OSError:
            continue
    return result


def parse_ps_cpu_and_top():
    raw = sh("ps", "-axo", "pid=,pcpu=,rss=,comm=", timeout=5)
    me = os.getpid()
    cores = os.cpu_count() or 1
    total_cpu = 0.0
    rows = []
    for line in raw.splitlines():
        parts = line.split(None, 3)
        if len(parts) < 4:
            continue
        try:
            pid = int(parts[0])
            cpu = float(parts[1])
            rss_kb = int(parts[2])
            name = os.path.basename(parts[3].strip())
        except ValueError:
            continue
        if pid == me or name == "ps":
            continue
        total_cpu += cpu
        rows.append({"pid": pid, "name": name, "cpu": cpu, "memMB": rss_kb / 1024.0})
    rows.sort(key=lambda r: -r["cpu"])
    cpu_pct = min(100.0, total_cpu / float(cores))
    return cpu_pct, rows[:5]


def mac_displays_list():
    monitors = []
    try:
        data = json.loads(cached("sp-displays", 60, lambda: sh("system_profiler", "SPDisplaysDataType", "-json", timeout=8)) or "{}")
        for gpu in data.get("SPDisplaysDataType", []):
            for idx, disp in enumerate(gpu.get("spdisplays_ndrvs") or []):
                name = disp.get("_name") or "Display"
                res = disp.get("_spdisplays_pixels") or disp.get("spdisplays_resolution") or ""
                m = re.search(r"(\d+)\s*x\s*(\d+)", res)
                w, h = (int(m.group(1)), int(m.group(2))) if m else (1920, 1080)
                primary = disp.get("spdisplays_main") == "spdisplays_yes" or idx == 0
                conn = disp.get("spdisplays_connection_type") or ("Display-%d" % (idx + 1))
                monitors.append({
                    "connector": conn,
                    "name": name,
                    "width": w,
                    "height": h,
                    "virtual": False,
                    "primary": primary,
                })
    except Exception:
        pass
    return monitors


# ----------------------------------------------------------------- LaunchAgents / Brew Services

def launchctl_map():
    """Returns {label: (pid_or_None, exit_status)} from `launchctl list`."""
    mapping = {}
    for line in sh("launchctl", "list", timeout=5).splitlines()[1:]:
        parts = line.split("\t")
        if len(parts) >= 3:
            pid_s, status_s, label = parts[0].strip(), parts[1].strip(), parts[2].strip()
            pid = int(pid_s) if pid_s.isdigit() else None
            try:
                exit_code = int(status_s)
            except ValueError:
                exit_code = 0
            mapping[label] = (pid, exit_code)
    return mapping


def ps_memory_by_pid():
    mem = {}
    for line in sh("ps", "-axo", "pid=,rss=", timeout=4).splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[0].isdigit() and parts[1].isdigit():
            mem[int(parts[0])] = int(parts[1]) / 1024.0
    return mem


def brew_services_rows():
    brew = which_any("brew")
    if not brew:
        return []
    raw = cached("brew-services", 30, lambda: sh(brew, "services", "list", timeout=8))
    rows = []
    for line in raw.splitlines()[1:]:
        parts = line.split()
        if len(parts) < 2:
            continue
        name, status = parts[0], parts[1].lower()
        plist_path = ""
        for p in parts[2:]:
            if p.startswith("/") or p.startswith("~"):
                plist_path = os.path.expanduser(p)
                break
        active = "active" if status in ("started", "running") else ("failed" if status == "error" else "inactive")
        sub = "running" if active == "active" else ("failed" if active == "failed" else "dead")
        rows.append({
            "scope": "user",
            "name": "brew." + name,
            "description": "Homebrew service · " + name,
            "active": active,
            "sub": sub,
            "enabled": "enabled" if active == "active" else "disabled",
            "custom": True,
            "result": "error" if active == "failed" else "success",
            "restarts": 0,
            "file": plist_path or None,
        })
    return rows


def scan_plist_units(folder, scope, custom, lmap, mem_map):
    units = []
    if not os.path.isdir(folder):
        return units
    for path in sorted(glob.glob(os.path.join(folder, "*.plist"))):
        label = os.path.basename(path)[:-6]
        desc = ""
        disabled = False
        try:
            with open(path, "rb") as f:
                pl = plistlib.load(f)
            label = pl.get("Label") or label
            prog = pl.get("Program") or (pl.get("ProgramArguments") or [""])[0]
            if prog:
                desc = os.path.basename(str(prog))
            disabled = bool(pl.get("Disabled", False))
        except Exception:
            pass
        entry = lmap.get(label)
        if entry is not None:
            pid, exit_code = entry
            if pid:
                active, sub, result = "active", "running", "success"
            elif exit_code != 0:
                active, sub, result = "failed", "failed", "exit %d" % exit_code
            else:
                active, sub, result = "inactive", "exited", "success"
        else:
            pid, active, sub, result = None, "inactive", "dead", "success"
        unit = {
            "scope": scope,
            "name": label,
            "description": desc or os.path.basename(path),
            "active": active,
            "sub": sub,
            "enabled": "disabled" if disabled else "enabled",
            "custom": custom,
            "result": result,
            "restarts": 0,
            "file": path,
        }
        if pid:
            unit["pid"] = pid
            if pid in mem_map:
                unit["memoryMB"] = round(mem_map[pid], 1)
        units.append(unit)
    return units


# ----------------------------------------------------------------- COMMANDS

def cmd_probe(p):
    n0, t0 = net_sample(), time.time()

    out = {
        "hostname": os.uname().nodename,
        "uptimeSeconds": uptime_seconds(),
        "load": "%.2f" % os.getloadavg()[0],
        "remoteDesktopActive": local_port_open(5900),
        "shareMode": "native",
        "monitors": mac_displays_list(),
        "physicalConnected": [],
        "rdpClients": 0,
        "locked": None,
        "listening": [],
        "keyrings": [{"path": "login", "label": "Login Keychain", "locked": False, "items": 0}],
        "polkitOpen": None,
        "sudoNeedsPassword": not sudo_passwordless(),
        "user": os.environ.get("USER") or pwd.getpwuid(uid).pw_name,
        "home": HOME,
        "packageInstalled": True,
        "agentVersion": VERSION,
    }
    out["physicalConnected"] = [m["connector"] for m in out["monitors"]]

    # Check locked state via ioreg
    cg = sh("ioreg", "-n", "Root", "-d1", timeout=3)
    if "CGSSessionScreenIsLocked" in cg:
        out["locked"] = "Yes" in cg.split("CGSSessionScreenIsLocked", 1)[1][:40]
    else:
        out["locked"] = False

    # Active VNC connections
    vnc_lines = sh("lsof", "-nP", "-iTCP:5900", "-sTCP:ESTABLISHED", timeout=3).splitlines()
    out["rdpClients"] = max(0, len(vnc_lines) - 1) if vnc_lines else 0

    want_ports = p.get("ports") or [22, 445, 5900, 7420]
    out["listening"] = sorted(int(pt) for pt in want_ports if local_port_open(int(pt)))

    # Metrics
    m = {}
    ver = sh("sw_vers", "-productVersion")
    build = sh("sw_vers", "-buildVersion")
    m["osName"] = ("macOS %s (%s)" % (ver, build)) if build else ("macOS " + ver)
    m["kernel"] = os.uname().release
    m["cpuModel"] = sh("sysctl", "-n", "machdep.cpu.brand_string") or "Apple Silicon"
    m["cpuCores"] = os.cpu_count() or 1
    m["loads"] = [round(x, 2) for x in os.getloadavg()]

    meminfo, _ = meminfo_kb()
    m["memTotalMB"] = round(meminfo["MemTotal"] / 1024.0, 1)
    m["memUsedMB"] = round(max(0, meminfo["MemTotal"] - meminfo["MemAvailable"]) / 1024.0, 1)
    m["swapTotalMB"] = round(meminfo["SwapTotal"] / 1024.0, 1)
    m["swapUsedMB"] = round(max(0, meminfo["SwapTotal"] - meminfo["SwapFree"]) / 1024.0, 1)

    m["disks"] = disks_list()
    gpu = apple_gpu_info()
    if gpu:
        m["gpu"] = gpu
    m.update(addresses_info())

    lmap = launchctl_map()
    user_units = scan_plist_units(os.path.join(HOME, "Library/LaunchAgents"), "user", True, lmap, {})
    brew_units = brew_services_rows()
    combined = user_units + brew_units
    m["services"] = [{"name": u["name"], "active": u["active"], "sub": u["sub"]} for u in combined]
    m["failedUser"] = sum(1 for u in combined if u["active"] == "failed")
    m["failedSystem"] = 0

    code, d_out = docker_run("ps", "-q", timeout=3)
    if code == 0:
        m["containers"] = len(d_out.split())

    cpu_pct, top_rows = parse_ps_cpu_and_top()
    m["cpuPercent"] = round(cpu_pct, 1)
    m["top"] = top_rows

    time.sleep(max(0.0, 0.25 - (time.time() - t0)))
    n1, dt = net_sample(), max(0.05, time.time() - t0)
    m["rxKbps"] = round(max(0.0, (n1[0] - n0[0]) / 1024.0 / dt), 1)
    m["txKbps"] = round(max(0.0, (n1[1] - n0[1]) / 1024.0 / dt), 1)

    out["metrics"] = m
    return out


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
            rows.append({
                "name": name,
                "dir": is_dir,
                "link": link,
                "size": 0 if is_dir else (os.stat(full).st_size if link and os.path.exists(full) else st.st_size),
                "mtime": int(st.st_mtime),
            })
        except OSError:
            rows.append({"name": name, "dir": False, "link": False, "size": 0, "mtime": 0})
    rows.sort(key=lambda r: (not r["dir"], r["name"].lower()))
    out["truncated"] = len(rows) > limit
    out["entries"] = rows[:limit]
    return out


def cmd_unlock_screen(p):
    r = subprocess.run(["caffeinate", "-u", "-t", "2"], capture_output=True, text=True, timeout=6)
    return {"ok": r.returncode == 0, "error": r.stderr.strip()}


def cmd_unlock_keyring(p):
    return {"ok": True, "auth": True, "results": [], "keyrings": [{"path": "login", "label": "Login Keychain", "locked": False, "items": 0}]}


def cmd_sudo(p):
    password = p.get("password", "")
    if not sudo_check(password):
        return {"ok": False, "auth": False, "code": 1, "output": ""}
    argv = p.get("argv") or ["sh", "-c", p.get("shell", "true")]
    code, output = sudo_run(password, argv, timeout=int(p.get("timeout", 120)), extra_env=p.get("env"))
    return {"ok": code == 0, "auth": True, "code": code, "output": tail(output)}


def cmd_polkit(p):
    return {"ok": True, "auth": True, "output": "macOS utiliza Touch ID / autorização nativa do sistema.", "polkitOpen": False}


# ----------------------------------------------------------------- services

MAC_UNIT_RE = re.compile(r"^[A-Za-z0-9@_.:+-]{1,200}$")


def cmd_services(p):
    lmap = launchctl_map()
    mem_map = ps_memory_by_pid()
    user_mine = scan_plist_units(os.path.join(HOME, "Library/LaunchAgents"), "user", True, lmap, mem_map)
    brew_units = brew_services_rows()
    user_global = scan_plist_units("/Library/LaunchAgents", "user", False, lmap, mem_map)
    sys_daemons = scan_plist_units("/Library/LaunchDaemons", "system", False, lmap, mem_map)

    seen_user = set()
    user_all = []
    for u in user_mine + brew_units + user_global:
        if u["name"] not in seen_user:
            seen_user.add(u["name"])
            user_all.append(u)

    order = {"failed": 0, "activating": 1, "active": 2}
    user_all.sort(key=lambda u: (order.get(u["active"], 3), u["name"].lower()))
    sys_daemons.sort(key=lambda u: (order.get(u["active"], 3), u["name"].lower()))
    return {"units": user_all + sys_daemons}


def find_plist_for_label(label, scope):
    folders = [os.path.join(HOME, "Library/LaunchAgents"), "/Library/LaunchAgents"] if scope == "user" else ["/Library/LaunchDaemons"]
    for folder in folders:
        direct = os.path.join(folder, label + ".plist")
        if os.path.exists(direct):
            return direct
        for path in glob.glob(os.path.join(folder, "*.plist")):
            try:
                with open(path, "rb") as f:
                    if plistlib.load(f).get("Label") == label:
                        return path
            except Exception:
                pass
    return None


def cmd_service_action(p):
    scope, unit, action = p.get("scope"), p.get("unit", ""), p.get("action")
    if scope not in ("user", "system") or action not in ("start", "stop", "restart", "enable", "disable", "reset-failed") or not MAC_UNIT_RE.match(unit):
        return {"ok": False, "auth": True, "output": "invalid request"}

    if unit.startswith("brew."):
        formula = unit[5:]
        brew = which_any("brew")
        if not brew:
            return {"ok": False, "auth": True, "output": "Homebrew não encontrado"}
        verb = {"start": "start", "stop": "stop", "restart": "restart", "enable": "start", "disable": "stop", "reset-failed": "restart"}[action]
        r = subprocess.run([brew, "services", verb, formula], capture_output=True, text=True, timeout=60, errors="replace")
        return {"ok": r.returncode == 0, "auth": True, "output": tail((r.stdout + r.stderr).strip(), 8)}

    plist_path = find_plist_for_label(unit, scope)
    domain = "gui/%d" % uid if scope == "user" else "system"
    target = "%s/%s" % (domain, unit)

    def run_cmd(argv):
        if scope == "user":
            r = subprocess.run(argv, capture_output=True, text=True, timeout=40, errors="replace")
            return True, r.returncode, (r.stdout + r.stderr).strip()
        password = p.get("password", "")
        if not sudo_check(password):
            return False, 1, ""
        code, output = sudo_run(password, argv, timeout=40)
        return True, code, output

    if action == "restart" or action == "reset-failed":
        auth, code, out = run_cmd(["launchctl", "kickstart", "-k", target])
        if not auth:
            return {"ok": False, "auth": False, "output": ""}
        if code != 0 and plist_path:
            auth, code, out = run_cmd(["launchctl", "bootstrap", domain, plist_path])
        return {"ok": code == 0, "auth": auth, "output": tail(out, 8)}
    if action == "start":
        if plist_path:
            auth, code, out = run_cmd(["launchctl", "bootstrap", domain, plist_path])
            if not auth:
                return {"ok": False, "auth": False, "output": ""}
            if code != 0:
                auth, code, out = run_cmd(["launchctl", "kickstart", target])
            return {"ok": code == 0, "auth": auth, "output": tail(out, 8)}
        auth, code, out = run_cmd(["launchctl", "kickstart", target])
        return {"ok": code == 0, "auth": auth, "output": tail(out, 8)}
    if action == "stop":
        auth, code, out = run_cmd(["launchctl", "bootout", target])
        if not auth:
            return {"ok": False, "auth": False, "output": ""}
        if code != 0 and plist_path:
            auth, code, out = run_cmd(["launchctl", "bootout", domain, plist_path])
        return {"ok": code == 0, "auth": auth, "output": tail(out, 8)}
    if action in ("enable", "disable"):
        auth, code, out = run_cmd(["launchctl", action, target])
        return {"ok": code == 0, "auth": auth, "output": tail(out, 8)}
    return {"ok": False, "auth": True, "output": "invalid action"}


def cmd_service_logs(p):
    scope, unit = p.get("scope"), p.get("unit", "")
    lines = max(10, min(int(p.get("lines", 150)), 1000))
    if scope not in ("user", "system") or not MAC_UNIT_RE.match(unit):
        return {"ok": False, "text": "invalid request"}

    if unit.startswith("brew."):
        formula = unit[5:]
        candidates = [
            "/opt/homebrew/var/log/%s.log" % formula,
            "/opt/homebrew/var/log/%s/output.log" % formula,
            os.path.join(HOME, "Library/Logs/Homebrew/%s" % formula),
        ]
        for c in candidates:
            if os.path.isfile(c):
                try:
                    with open(c, errors="replace") as f:
                        return {"ok": True, "text": tail(f.read(), lines)}
                except OSError:
                    pass

    plist_path = find_plist_for_label(unit, scope)
    if plist_path:
        try:
            with open(plist_path, "rb") as f:
                pl = plistlib.load(f)
            chunks = []
            for key in ("StandardOutPath", "StandardErrorPath"):
                log_p = pl.get(key)
                if log_p and os.path.isfile(os.path.expanduser(log_p)):
                    with open(os.path.expanduser(log_p), errors="replace") as lf:
                        txt = tail(lf.read(), lines // 2)
                        if txt:
                            chunks.append("--- %s ---\n%s" % (log_p, txt))
            if chunks:
                return {"ok": True, "text": "\n".join(chunks)}
        except Exception:
            pass

    short = unit.split(".")[-1]
    pred = 'process CONTAINS[c] "%s" OR subsystem CONTAINS[c] "%s"' % (short.replace('"', ""), unit.replace('"', ""))
    text = sh("log", "show", "--last", "30m", "--style", "compact", "--predicate", pred, timeout=12)
    return {"ok": True, "text": tail(text, lines) or "(sem logs recentes para %s)" % unit}


# ----------------------------------------------------------------- docker / orbstack

CONTAINER_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]*$")
SECRET_KEY_RE = re.compile(r"(SECRET|PASSWORD|PASSWD|TOKEN|API_?KEY|PRIVATE|CREDENTIAL)", re.I)


def cmd_containers(p):
    code, text = docker_run("ps", "-a", "--no-trunc", "--format", "{{json .}}", timeout=10)
    if code != 0:
        return {"available": False, "containers": [], "error": tail(text, 2)}
    rows = []
    for line in text.splitlines():
        try:
            c = json.loads(line)
        except ValueError:
            continue
        labels = dict(kv.split("=", 1) for kv in c.get("Labels", "").split(",") if "=" in kv)
        rows.append({
            "id": c.get("ID", "")[:12],
            "name": c.get("Names", ""),
            "image": c.get("Image", ""),
            "state": c.get("State", ""),
            "status": c.get("Status", ""),
            "ports": c.get("Ports", ""),
            "project": labels.get("com.docker.compose.project", ""),
        })
    rows.sort(key=lambda c: (c["project"] == "", c["project"], c["name"]))
    return {"available": True, "containers": rows}


def cmd_container_action(p):
    name, action = p.get("name", ""), p.get("action")
    if action not in ("start", "stop", "restart") or not CONTAINER_RE.match(name):
        return {"ok": False, "auth": True, "output": "invalid request"}
    code, out = docker_run(action, name, timeout=90)
    return {"ok": code == 0, "auth": True, "output": tail(out, 8)}


def cmd_container_detail(p):
    name = p.get("name", "")
    if not CONTAINER_RE.match(name):
        return {"ok": False, "text": "invalid request"}
    lines = str(max(10, min(int(p.get("lines", 150)), 1000)))
    code, text = docker_run("logs", "--tail", lines, name, timeout=15)
    out = {"ok": code == 0, "text": text}
    sc, stext = docker_run("stats", "--no-stream", "--format", "{{json .}}", name, timeout=8)
    if sc == 0 and stext:
        try:
            stats = json.loads(stext.splitlines()[0])
            out["cpu"], out["memory"] = stats.get("CPUPerc", ""), stats.get("MemUsage", "")
        except Exception:
            pass
    return out


def cmd_docker_inspect(p):
    name = p.get("name", "")
    if not CONTAINER_RE.match(name):
        return {"ok": False, "error": "invalid request"}
    code, text = docker_run("inspect", name)
    if code != 0:
        return {"ok": False, "error": tail(text, 2)}
    c = json.loads(text)[0]
    cfg, host, labels = c.get("Config", {}), c.get("HostConfig", {}), c.get("Config", {}).get("Labels") or {}
    env = []
    for item in cfg.get("Env") or []:
        key, _, value = item.partition("=")
        env.append({"key": key, "value": "••••••" if SECRET_KEY_RE.search(key) and value else value})
    ports = []
    for inside, binds in (c.get("NetworkSettings", {}).get("Ports") or {}).items():
        for b in binds or []:
            ports.append("%s:%s → %s" % (b.get("HostIp") or "0.0.0.0", b.get("HostPort"), inside))
        if not binds:
            ports.append("%s (não publicada)" % inside)
    return {
        "ok": True,
        "image": cfg.get("Image", ""),
        "created": c.get("Created", "")[:19].replace("T", " "),
        "command": " ".join((cfg.get("Entrypoint") or []) + (cfg.get("Cmd") or [])),
        "restart": (host.get("RestartPolicy") or {}).get("Name", ""),
        "health": ((c.get("State") or {}).get("Health") or {}).get("Status", ""),
        "env": sorted(env, key=lambda e: e["key"]),
        "mounts": ["%s → %s%s" % (m.get("Source") or m.get("Name", ""), m.get("Destination", ""), "" if m.get("RW") else " (somente leitura)") for m in c.get("Mounts") or []],
        "networks": ["%s %s" % (n, v.get("IPAddress", "")) for n, v in (c.get("NetworkSettings", {}).get("Networks") or {}).items()],
        "ports": ports,
        "project": labels.get("com.docker.compose.project", ""),
        "composeFiles": [f for f in labels.get("com.docker.compose.project.config_files", "").split(",") if f],
        "workingDir": labels.get("com.docker.compose.project.working_dir", ""),
    }


def cmd_docker_compose(p):
    project, action = p.get("project", ""), p.get("action")
    verbs = {"up": ["up", "-d"], "down": ["down"], "restart": ["restart"], "stop": ["stop"], "start": ["start"], "pull": ["pull"]}
    if action not in verbs or not CONTAINER_RE.match(project):
        return {"ok": False, "auth": True, "output": "invalid request"}
    code, names = docker_run("ps", "-a", "--filter", "label=com.docker.compose.project=" + project, "--format", "{{.Names}}")
    first = names.splitlines()[0] if code == 0 and names else None
    if not first:
        return {"ok": False, "auth": True, "output": "projeto sem containers encontrados"}
    ctx = cmd_docker_inspect({"name": first})
    if not ctx.get("ok") or not ctx.get("composeFiles"):
        return {"ok": False, "auth": True, "output": "projeto sem arquivos compose conhecidos"}
    args = ["compose", "-p", project]
    for f in ctx["composeFiles"]:
        args += ["-f", f]
    cwd = ctx["workingDir"] if os.path.isdir(ctx["workingDir"]) else None
    code, output = docker_run(*(args + verbs[action]), timeout=900, cwd=cwd)
    return {"ok": code == 0, "auth": True, "output": tail(output, 14)}


def cmd_docker_remove(p):
    name = p.get("name", "")
    if not CONTAINER_RE.match(name):
        return {"ok": False, "auth": True, "output": "invalid request"}
    code, output = docker_run(*(["rm"] + (["-f"] if p.get("force") else []) + [name]), timeout=60)
    return {"ok": code == 0, "auth": True, "output": tail(output, 4)}


def cmd_docker_exec(p):
    name, command = p.get("name", ""), p.get("command", "")
    if not CONTAINER_RE.match(name) or not command.strip():
        return {"ok": False, "auth": True, "output": "invalid request"}
    code, output = docker_run("exec", name, "sh", "-c", command, timeout=int(p.get("timeout", 30)))
    return {"ok": code == 0, "auth": True, "output": tail(output, 80) or "(sem saída)"}


def cmd_docker_images(p):
    code, text = docker_run("images", "--format", "{{json .}}")
    if code != 0:
        return {"available": False, "images": []}
    used = set(docker_run("ps", "-a", "--format", "{{.Image}}")[1].split())
    rows = []
    for line in text.splitlines():
        try:
            i = json.loads(line)
        except ValueError:
            continue
        name = "%s:%s" % (i.get("Repository"), i.get("Tag"))
        rows.append({
            "id": i.get("ID", ""),
            "name": name,
            "size": i.get("Size", ""),
            "created": i.get("CreatedSince", ""),
            "inUse": name in used or i.get("Repository") in used or i.get("ID", "") in used,
        })
    return {"available": True, "images": rows}


def cmd_docker_image_remove(p):
    image = p.get("id", "")
    if not re.match(r"^[A-Za-z0-9][A-Za-z0-9_.:/@-]*$", image):
        return {"ok": False, "auth": True, "output": "invalid request"}
    code, output = docker_run("rmi", image, timeout=120)
    return {"ok": code == 0, "auth": True, "output": tail(output, 4)}


# ----------------------------------------------------------------- processes

def parse_etime(s):
    # [[dd-]hh:]mm:ss
    s = s.strip()
    days = 0
    if "-" in s:
        d, s = s.split("-", 1)
        days = int(d) if d.isdigit() else 0
    parts = [int(x) for x in s.split(":") if x.isdigit()]
    if len(parts) == 3:
        return days * 86400 + parts[0] * 3600 + parts[1] * 60 + parts[2]
    if len(parts) == 2:
        return days * 86400 + parts[0] * 60 + parts[1]
    return parts[0] if parts else 0


def cmd_processes(p):
    me = os.getpid()
    my_user = pwd.getpwuid(uid).pw_name
    raw = sh("ps", "-axo", "pid=,pcpu=,rss=,etime=,user=,args=", timeout=6)
    rows = []
    for line in raw.splitlines():
        parts = line.split(None, 5)
        if len(parts) < 6:
            continue
        try:
            pid = int(parts[0])
            cpu = float(parts[1])
            rss_kb = int(parts[2])
            secs = parse_etime(parts[3])
            user = parts[4]
            cmd = parts[5].strip()
        except ValueError:
            continue
        if pid == me:
            continue
        exe = os.path.basename(cmd.split()[0]) if cmd else "process"
        rows.append({
            "pid": pid,
            "name": exe[:60],
            "cpu": cpu,
            "memMB": round(rss_kb / 1024.0, 1),
            "seconds": secs,
            "user": user,
            "own": user == my_user,
            "command": cmd[:300],
        })
    key = "memMB" if p.get("sort") == "mem" else "cpu"
    rows.sort(key=lambda r: -r[key])
    return {"processes": rows[: int(p.get("limit", 50))], "cores": os.cpu_count()}


def cmd_process_kill(p):
    pid, sig_name = int(p.get("pid", 0)), p.get("signal", "TERM")
    if pid <= 1 or sig_name not in ("TERM", "KILL"):
        return {"ok": False, "auth": True, "output": "invalid request"}
    sig = getattr(signal, "SIG" + sig_name)
    try:
        os.kill(pid, sig)
        return {"ok": True, "auth": True, "output": ""}
    except PermissionError:
        password = p.get("password", "")
        if not sudo_check(password):
            return {"ok": False, "auth": False, "output": ""}
        code, output = sudo_run(password, ["kill", "-s", sig_name, str(pid)])
        return {"ok": code == 0, "auth": True, "output": tail(output, 3)}
    except ProcessLookupError:
        return {"ok": False, "auth": True, "output": "processo já encerrado"}
    except OSError as e:
        return {"ok": False, "auth": True, "output": e.strerror or str(e)}


# ----------------------------------------------------------------- files read/write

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
            code, txt = sudo_run(p.get("password", ""), ["cat", path], timeout=20)
            if code != 0:
                return {"ok": False, "auth": True, "path": path, "error": tail(txt, 2)}
            raw = txt.encode("utf-8")
        content = raw.decode("utf-8")
    except UnicodeDecodeError:
        return {"ok": False, "path": path, "error": "arquivo binário"}
    except OSError as e:
        return {"ok": False, "path": path, "error": e.strerror or str(e)}
    return {
        "ok": True,
        "auth": True,
        "path": path,
        "content": content,
        "writable": os.access(path, os.W_OK),
        "backup": os.path.exists(path + ".homelab-bak"),
    }


def cmd_file_write(p):
    path = os.path.abspath(os.path.expanduser(p.get("path", "")))
    content = p.get("content", "")
    password = p.get("password", "")
    if not os.path.isfile(path) or len(content.encode()) > MAX_EDIT_BYTES:
        return {"ok": False, "auth": True, "output": "invalid request"}
    st, backup = os.stat(path), path + ".homelab-bak"
    direct = os.access(path, os.W_OK) and os.access(os.path.dirname(path), os.W_OK)
    if not direct and not sudo_check(password):
        return {"ok": False, "auth": False, "output": ""}
    tmp = os.path.join(os.path.dirname(path) if direct else CACHE_DIR, ".homelab-edit-%d" % os.getpid())
    with open(tmp, "w", encoding="utf-8") as f:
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
            code, output = sudo_run(
                password,
                ["install", "-m", "%o" % (st.st_mode & 0o7777), "-o", str(st.st_uid), "-g", str(st.st_gid), tmp, path],
            )
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)
    return {"ok": code == 0, "auth": True, "output": tail(output, 4)}


# ----------------------------------------------------------------- ports & firewall

def tailscale_ips():
    ts = tailscale_bin()
    return set(sh(ts, "ip", timeout=3).split()) if ts else set()


def exposure_of(address, ts_ips):
    bare = address.strip("[]")
    if bare in ("127.0.0.1", "::1", "localhost") or bare.startswith("127."):
        return "local"
    if bare in ts_ips or bare.startswith("100."):
        return "tailnet"
    return "public"


def mac_firewall_state():
    fw_bin = "/usr/libexec/ApplicationFirewall/socketfilterfw"
    if not os.path.exists(fw_bin):
        return {"state": "unknown", "allowed": [], "rules": []}
    raw = sh(fw_bin, "--getglobalstate", timeout=4)
    state = "active" if "enabled" in raw.lower() else ("inactive" if "disabled" in raw.lower() else "unknown")
    apps = sh(fw_bin, "--listapps", timeout=5)
    rules = [l.strip() for l in apps.splitlines() if l.strip() and ("Allow" in l or "Block" in l or "/" in l)][:50]
    return {"state": state, "allowed": [], "rules": rules}


def cmd_ports(p):
    ts_ips = tailscale_ips()
    owners = {}
    code, text = docker_run("ps", "--format", "{{.Names}}\t{{.Ports}}", timeout=4)
    if code == 0:
        for line in text.splitlines():
            name, _, ports = line.partition("\t")
            for m in re.finditer(r":(\d+)->", ports):
                owners[int(m.group(1))] = name

    merged = {}
    for proto, args in (("tcp", ["lsof", "-nP", "-iTCP", "-sTCP:LISTEN"]), ("udp", ["lsof", "-nP", "-iUDP"])):
        raw = sh(*args, timeout=8)
        for line in raw.splitlines()[1:]:
            parts = line.split()
            if len(parts) < 9:
                continue
            proc = parts[0].replace("\\x20", " ")
            pid = int(parts[1]) if parts[1].isdigit() else 0
            name_field = parts[8]
            if proto == "tcp" and name_field == "(LISTEN)" and len(parts) >= 9:
                name_field = parts[7]
            if "->" in name_field:
                continue
            addr, sep, port_s = name_field.rpartition(":")
            if not sep or not port_s.isdigit():
                continue
            port = int(port_s)
            addr_disp = "0.0.0.0" if addr == "*" else addr
            reach = exposure_of(addr_disp, ts_ips)
            key = (proto, port, reach)
            row = merged.setdefault(
                key,
                {
                    "proto": proto,
                    "port": port,
                    "exposure": reach,
                    "addresses": [],
                    "process": proc,
                    "pid": pid,
                    "unit": "",
                    "container": owners.get(port, ""),
                    "ufwAllowed": None,
                },
            )
            if addr_disp not in row["addresses"]:
                row["addresses"].append(addr_disp)

    rows = sorted(merged.values(), key=lambda r: (r["proto"] != "tcp", r["port"]))
    return {"ports": rows, "firewall": mac_firewall_state()}


def cmd_ufw_action(p):
    return {"ok": False, "auth": True, "output": "No macOS gerencie regras pelo Firewall de Aplicativos em Ajustes do Sistema > Rede > Firewall."}


# ----------------------------------------------------------------- tailscale

def cmd_tailscale(p):
    ts = tailscale_bin()
    out = {"installed": ts is not None, "serve": [], "peers": []}
    if not ts:
        return out
    ver = sh(ts, "version", timeout=4)
    out["version"] = ver.splitlines()[0] if ver else ""
    try:
        st = json.loads(sh(ts, "status", "--json", timeout=8))
    except Exception:
        out["state"] = "Stopped"
        return out
    me = st.get("Self") or {}
    out.update({
        "state": st.get("BackendState", ""),
        "name": (me.get("DNSName") or "").rstrip("."),
        "ips": st.get("TailscaleIPs") or [],
        "tailnet": (st.get("CurrentTailnet") or {}).get("Name", ""),
        "health": st.get("Health") or [],
        "authURL": st.get("AuthURL", ""),
    })
    for peer in (st.get("Peer") or {}).values():
        out["peers"].append({
            "name": peer.get("HostName", ""),
            "ip": (peer.get("TailscaleIPs") or [""])[0],
            "os": peer.get("OS", ""),
            "online": bool(peer.get("Online")),
        })
    out["peers"].sort(key=lambda x: (not x["online"], x["name"].lower()))
    try:
        serve = json.loads(sh(ts, "serve", "status", "--json", timeout=6) or "{}")
    except Exception:
        serve = {}
    funnel = serve.get("AllowFunnel") or {}
    for hostport, web in (serve.get("Web") or {}).items():
        host, _, port = hostport.rpartition(":")
        for path, handler in (web.get("Handlers") or {}).items():
            out["serve"].append({
                "port": int(port),
                "path": path,
                "funnel": bool(funnel.get(hostport)),
                "target": handler.get("Proxy") or handler.get("Path") or "texto",
                "url": "https://%s%s%s" % (host, "" if port == "443" else ":" + port, path),
            })
    out["serve"].sort(key=lambda e: (e["port"], e["path"]))
    return out


def cmd_tailscale_action(p):
    ts = tailscale_bin()
    action = p.get("action")
    if not ts:
        return {"ok": False, "auth": True, "output": "tailscale não instalado"}
    if action == "up":
        r = subprocess.run([ts, "up"], capture_output=True, text=True, timeout=25)
        txt = (r.stdout + r.stderr).strip()
        m = re.search(r"https://login\.tailscale\.com/\S+", txt)
        return {"ok": r.returncode == 0 or bool(m), "auth": True, "output": tail(txt, 4), "url": m.group(0) if m else ""}
    if action == "down":
        r = subprocess.run([ts, "down"], capture_output=True, text=True, timeout=15)
        return {"ok": r.returncode == 0, "auth": True, "output": tail((r.stdout + r.stderr).strip(), 3)}
    if action in ("serve-add", "serve-remove"):
        port = int(p.get("port", 0))
        if not (1 <= port <= 65535):
            return {"ok": False, "auth": True, "output": "invalid request"}
        verb = "funnel" if p.get("funnel") else "serve"
        if action == "serve-remove":
            r = subprocess.run([ts, verb, "--https=%d" % port, "off"], capture_output=True, text=True, timeout=20)
            return {"ok": r.returncode == 0, "auth": True, "output": tail((r.stdout + r.stderr).strip(), 3)}
        target = str(p.get("target", "")).strip()
        if target.isdigit():
            target = "http://127.0.0.1:" + target
        if not re.match(r"^https?(\+insecure)?://(127\.0\.0\.1|localhost)(:\d{1,5})?(/[\w./-]*)?$", target):
            return {"ok": False, "auth": True, "output": "destino deve ser local, como http://127.0.0.1:3000"}
        r = subprocess.run([ts, verb, "--bg", "--https=%d" % port, target], capture_output=True, text=True, timeout=20)
        return {"ok": r.returncode == 0, "auth": True, "output": tail((r.stdout + r.stderr).strip(), 4)}
    return {"ok": False, "auth": True, "output": "invalid request"}


# ----------------------------------------------------------------- cloudflare

def cmd_cloudflare(p):
    binary = which_any("cloudflared")
    out = {"installed": binary is not None, "tunnels": [], "quick": []}
    if not binary:
        return out
    ver = sh(binary, "--version", timeout=4)
    out["version"] = (ver.split("version")[-1].split("(")[0]).strip() if ver else ""
    out["loggedIn"] = os.path.exists(os.path.join(HOME, ".cloudflared/cert.pem"))
    out["serviceInstalled"] = os.path.exists("/Library/LaunchDaemons/com.cloudflare.cloudflared.plist")
    out["service"] = "active" if "cloudflared" in sh("pgrep", "-fl", "cloudflared") else "inactive"
    for cand in ("~/.cloudflared/config.yml", "~/.cloudflared/config.yaml", "/etc/cloudflared/config.yml"):
        full = os.path.expanduser(cand)
        if os.path.exists(full):
            out["config"] = full
            break
    if out["loggedIn"]:
        try:
            r = subprocess.run([binary, "tunnel", "list", "--output", "json"], capture_output=True, text=True, timeout=15)
            for t in json.loads(r.stdout or "[]") or []:
                out["tunnels"].append({
                    "id": t.get("id", ""),
                    "name": t.get("name", ""),
                    "created": (t.get("created_at") or "")[:10],
                    "connections": len(t.get("connections") or []),
                })
        except Exception as e:
            out["error"] = str(e)[:160]
    return out


def cmd_cloudflare_action(p):
    action = p.get("action")
    binary = which_any("cloudflared")
    if action == "install":
        brew = which_any("brew")
        if not brew:
            return {"ok": False, "auth": True, "output": "Homebrew não encontrado"}
        r = subprocess.run([brew, "install", "cloudflared"], capture_output=True, text=True, timeout=300)
        return {"ok": r.returncode == 0, "auth": True, "output": tail((r.stdout + r.stderr).strip(), 8)}
    if not binary:
        return {"ok": False, "auth": True, "output": "cloudflared não instalado"}
    if action == "tunnel-create" and p.get("name"):
        r = subprocess.run([binary, "tunnel", "create", p["name"]], capture_output=True, text=True, timeout=40)
        return {"ok": r.returncode == 0, "auth": True, "output": tail((r.stdout + r.stderr).strip(), 6)}
    if action == "tunnel-delete" and p.get("name"):
        r = subprocess.run([binary, "tunnel", "delete", p["name"]], capture_output=True, text=True, timeout=40)
        return {"ok": r.returncode == 0, "auth": True, "output": tail((r.stdout + r.stderr).strip(), 6)}
    if action == "route-dns" and p.get("name") and p.get("hostname"):
        r = subprocess.run([binary, "tunnel", "route", "dns", p["name"], p["hostname"]], capture_output=True, text=True, timeout=40)
        return {"ok": r.returncode == 0, "auth": True, "output": tail((r.stdout + r.stderr).strip(), 6)}
    return {"ok": False, "auth": True, "output": "ação indisponível no macOS"}


# ----------------------------------------------------------------- system

def cached_brew_outdated():
    cache_file = os.path.join(CACHE_DIR, "brew-outdated.json")
    try:
        if os.path.exists(cache_file) and time.time() - os.path.getmtime(cache_file) < 600:
            return json.load(open(cache_file)).get("count")
    except Exception:
        pass
    brew = which_any("brew")
    if not brew:
        return None
    out = sh(brew, "outdated", "--quiet", timeout=15)
    count = len([l for l in out.splitlines() if l.strip()])
    try:
        with open(cache_file, "w") as f:
            json.dump({"count": count}, f)
    except Exception:
        pass
    return count


def cmd_system(p):
    out = {"rebootRequired": False, "securityUpdates": 0}
    updates = cached_brew_outdated()
    if updates is not None:
        out["updates"] = updates
    pm = sh("pmset", "-g", timeout=4)
    low_m = re.search(r"lowpowermode\s+(\d+)", pm)
    low_power = low_m and low_m.group(1) == "1"
    out["powerProfile"] = "power-saver" if low_power else "balanced"
    out["powerProfiles"] = ["performance", "balanced", "power-saver"]

    meminfo, _ = meminfo_kb()
    out["cacheMB"] = round((meminfo.get("Cached", 0) + meminfo.get("SReclaimable", 0)) / 1024.0, 1)

    lmap = launchctl_map()
    user_units = scan_plist_units(os.path.join(HOME, "Library/LaunchAgents"), "user", True, lmap, {})
    out["failedUser"] = sum(1 for u in user_units if u["active"] == "failed")
    out["failedSystem"] = 0
    out["sessions"] = len([l for l in sh("who", timeout=3).splitlines() if l.strip()])
    return out


def cmd_system_action(p):
    action, password = p.get("action"), p.get("password", "")

    def done(code, output):
        return {"ok": code == 0, "auth": True, "output": tail(output, 12)}

    if action == "docker-prune":
        c1, o1 = docker_run("image", "prune", "-f", timeout=120)
        c2, o2 = docker_run("builder", "prune", "-f", timeout=120)
        lines = [l for l in (o1 + "\n" + o2).splitlines() if "reclaimed" in l.lower()]
        return done(c1 or c2, "\n".join(lines) or o1 or o2)

    if action == "brew-upgrade":
        brew = which_any("brew")
        if not brew:
            return {"ok": False, "auth": True, "output": "Homebrew não encontrado"}
        r = subprocess.run([brew, "upgrade"], capture_output=True, text=True, timeout=600, errors="replace")
        try:
            os.unlink(os.path.join(CACHE_DIR, "brew-outdated.json"))
        except OSError:
            pass
        return done(r.returncode, (r.stdout + r.stderr).strip() or "Homebrew atualizado")

    if action == "suspend":
        try:
            subprocess.Popen(
                ["sh", "-c", "sleep 1; pmset sleepnow"],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
                close_fds=True,
            )
            return {"ok": True, "auth": True, "output": "Suspensão agendada (1s)."}
        except Exception as e:
            return {"ok": False, "auth": True, "output": str(e)}

    if action in ("reboot", "poweroff"):
        if not sudo_check(password):
            return {"ok": False, "auth": False, "output": ""}
        flag = "-r" if action == "reboot" else "-h"
        passwordless = sudo_passwordless()
        shell_cmd = (
            "sleep 1; sudo -n shutdown %s now" % flag
            if passwordless
            else "sleep 1; sudo -S -p '' shutdown %s now" % flag
        )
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
            label = "Reinicialização agendada (1s)." if action == "reboot" else "Desligamento agendado (1s)."
            return {"ok": True, "auth": True, "output": label}
        except Exception as e:
            return {"ok": False, "auth": True, "output": str(e)}

    if action == "reset-failed":
        return {"ok": True, "auth": True, "output": "Estado dos LaunchAgents verificado."}

    if action == "flush-dns":
        subprocess.run(["dscacheutil", "-flushcache"], capture_output=True, timeout=10)
        if sudo_check(password):
            code, out = sudo_run(password, ["killall", "-HUP", "mDNSResponder"], timeout=15)
            return done(code, out or "Cache DNS limpo")
        return {"ok": True, "auth": True, "output": "dscacheutil -flushcache executado"}

    if action in ("drop-caches", "restart-sharing", "power-profile"):
        if not sudo_check(password):
            return {"ok": False, "auth": False, "output": ""}
        if action == "drop-caches":
            code, out = sudo_run(password, ["purge"], timeout=60)
            return done(code, out or "Cache de disco e memória inativa purgados")
        if action == "restart-sharing":
            code, out = sudo_run(password, ["launchctl", "kickstart", "-k", "system/com.apple.screensharing"], timeout=20)
            return done(code, out or "Compartilhamento de tela reiniciado")
        if action == "power-profile":
            profile = p.get("profile", "")
            val = "1" if profile == "power-saver" else "0"
            code, out = sudo_run(password, ["pmset", "-a", "lowpowermode", val], timeout=15)
            return done(code, out or ("Modo economia: " + ("ativado" if val == "1" else "desativado")))

    return {"ok": False, "auth": True, "output": "invalid request"}


# ----------------------------------------------------------------- memory

def cmd_memory(p):
    meminfo, vs = meminfo_kb()
    total_mb = max(1.0, meminfo["MemTotal"] / 1024.0)
    swap = parse_swapusage()
    swaps = []
    if swap["total"] > 0:
        swaps.append({
            "name": "/System/Volumes/VM/swapfile",
            "type": "file",
            "sizeMB": round(swap["total"], 1),
            "usedMB": round(swap["used"], 1),
            "priority": 1,
        })

    # Memory pressure from `memory_pressure -Q`
    mp_raw = sh("memory_pressure", "-Q", timeout=4)
    free_pct = 50.0
    m = re.search(r"free percentage:\s*(\d+)%", mp_raw)
    if m:
        free_pct = float(m.group(1))
    # Map free_pct to synthetic PSI-like pressure (higher = tighter)
    p_some = max(0.0, round((40.0 - free_pct) * 0.5, 1)) if free_pct < 40.0 else 0.0
    p_full = max(0.0, round((20.0 - free_pct) * 0.5, 1)) if free_pct < 20.0 else 0.0
    pressure = {
        "some10": p_some,
        "some60": p_some,
        "some300": p_some,
        "full10": p_full,
        "full60": p_full,
        "full300": p_full,
    }

    vmstat = {
        "pgmajfault": vs.get("Pageins", 0),
        "pswpin": vs.get("Swapins", 0),
        "pswpout": vs.get("Swapouts", 0),
        "oom_kill": 0,
    }

    # Processes by RSS
    limit = int(p.get("limit", 30))
    raw_ps = sh("ps", "-axo", "pid=,user=,rss=,args=", timeout=6)
    procs = []
    app_groups = {}
    for line in raw_ps.splitlines():
        parts = line.split(None, 3)
        if len(parts) < 4:
            continue
        try:
            pid = int(parts[0])
            user = parts[1]
            rss_mb = int(parts[2]) / 1024.0
            cmd = parts[3].strip()
        except ValueError:
            continue
        name = os.path.basename(cmd.split()[0]) if cmd else "process"
        procs.append({
            "pid": pid,
            "user": user,
            "rssMB": round(rss_mb, 1),
            "percent": round(rss_mb / total_mb * 100.0, 2),
            "name": name[:60],
            "command": cmd[:240],
            "swapMB": 0.0,
        })
        # Group by .app bundle or process name
        app_m = re.search(r"/([^/]+)\.app/", cmd)
        grp = app_m.group(1) if app_m else name
        app_groups[grp] = app_groups.get(grp, 0.0) + rss_mb

    procs.sort(key=lambda r: -r["rssMB"])
    groups = [
        {"name": k, "kind": "slice", "memMB": round(v, 1)}
        for k, v in sorted(app_groups.items(), key=lambda kv: -kv[1])[:12]
        if v >= 32.0
    ]

    # Docker containers memory
    containers = []
    code, dstats = docker_run("stats", "--no-stream", "--format", "{{.Name}}\t{{.MemUsage}}", timeout=5)
    if code == 0 and dstats:
        def parse_sz(s):
            m = re.match(r"([\d.]+)\s*([KMGTP]?i?B)", s.strip(), re.I)
            if not m:
                return 0.0
            v, u = float(m.group(1)), m.group(2).upper()
            if u.startswith("G"):
                return v * 1024.0
            if u.startswith("K"):
                return v / 1024.0
            if u.startswith("B"):
                return v / 1048576.0
            return v

        for line in dstats.splitlines():
            if "\t" not in line:
                continue
            cname, usage = line.split("\t", 1)
            parts = usage.split("/")
            mem_mb = parse_sz(parts[0]) if parts else 0.0
            lim_mb = parse_sz(parts[1]) if len(parts) > 1 else None
            containers.append({"name": cname, "memMB": round(mem_mb, 1), "limitMB": round(lim_mb, 1) if lim_mb else None})
        containers.sort(key=lambda c: -c["memMB"])

    return {
        "meminfo": meminfo,
        "time": time.time(),
        "swaps": swaps,
        "pressure": pressure,
        "vmstat": vmstat,
        "tunables": {"swappiness": "auto (macOS)", "vfs_cache_pressure": "%.0f%% livre" % free_pct},
        "processes": procs[:limit],
        "groups": groups,
        "containers": containers,
    }


def cmd_memory_action(p):
    password, action = p.get("password", ""), p.get("action")
    if action not in ("drop-pagecache", "drop-slab", "drop-all", "compact", "swap-reset", "full-clean"):
        return {"ok": False, "auth": True, "output": "invalid request"}
    if not sudo_check(password):
        return {"ok": False, "auth": False, "output": ""}
    before = meminfo_kb()[0].get("MemAvailable", 0)
    code, out = sudo_run(password, ["purge"], timeout=60)
    after = meminfo_kb()[0].get("MemAvailable", 0)
    gained = (after - before) / 1024.0
    if code != 0:
        return {"ok": False, "auth": True, "output": tail(out, 3)}
    return {"ok": True, "auth": True, "output": "purge executado · %+.0f MB disponíveis" % gained}


def cmd_mem_tool(p):
    pid = int(p.get("pid", 0))
    op = p.get("op", "maps")
    if pid <= 0:
        return {"ok": False, "auth": True, "error": "PID inválido"}
    if op == "maps":
        raw = sh("vmmap", "-wide", str(pid), timeout=15)
        if not raw:
            return {"ok": False, "auth": True, "error": "vmmap não conseguiu ler este processo (protegido por SIP ou permissão)."}
        regions = []
        for line in raw.splitlines():
            m = re.match(
                r"^\s*([A-Za-z0-9_ .-]+?)\s+([0-9a-f]{8,16})-([0-9a-f]{8,16})\s+\[\s*([^\]]+)\]\s+([rwx-]{3})/([rwx-]{3})\s+\S+\s*(.*)$",
                line,
            )
            if not m:
                continue
            rkind, start, end, _sz, cur_p, _max_p, detail = m.groups()
            path = (detail.strip() or rkind.strip())
            regions.append({
                "start": start,
                "end": end,
                "perms": cur_p + "p",
                "offset": "0",
                "path": path,
                "rssKB": 0,
                "swapKB": 0,
            })
        cmd = sh("ps", "-p", str(pid), "-o", "args=", timeout=3)
        name = os.path.basename(cmd.split()[0]) if cmd else str(pid)
        return {"ok": True, "auth": True, "regions": regions[:600], "name": name, "command": cmd[:250]}
    return {
        "ok": False,
        "auth": True,
        "error": "Leitura/gravação direta de bytes na memória é restrita pelo SIP do macOS (regiões vmmap disponíveis).",
    }


# ----------------------------------------------------------------- hardware

MAC_TOOLS = [
    ("smartctl", "smartmontools", "smartctl", "Saúde SMART, temperatura e desgaste dos SSDs/NVMe"),
    ("tailscale", "tailscale", "tailscale", "Rede privada Tailscale e acesso remoto de fora de casa"),
    ("freerdp", "freerdp", "sdl-freerdp", "Cliente RDP para acessar hosts Linux com tela virtual"),
    ("cloudflared", "cloudflared", "cloudflared", "Túneis Cloudflare para expor serviços com HTTPS"),
    ("btop", "btop", "btop", "Monitor interativo de recursos no terminal"),
    ("iperf3", "iperf3", "iperf3", "Teste de velocidade de rede entre o Mac e o Home Lab"),
]


def mac_tool_states():
    brew = which_any("brew")
    outdated = set()
    if brew:
        outdated = set(sh(brew, "outdated", "--quiet", timeout=8).splitlines())
    result = []
    for tid, pkg, binary, purpose in MAC_TOOLS:
        found = which_any(binary)
        ver = ""
        if found and brew:
            v = sh(brew, "list", "--versions", pkg, timeout=4)
            if v:
                parts = v.split()
                ver = parts[1] if len(parts) > 1 else ""
        result.append({
            "id": tid,
            "package": pkg,
            "purpose": purpose,
            "installed": bool(found),
            "version": ver,
            "candidate": "",
            "upgradable": pkg in outdated,
        })
    return result


def cmd_tool_install(p):
    brew = which_any("brew")
    if not brew:
        return {"ok": False, "auth": True, "output": "Homebrew não encontrado neste Mac"}
    allowed = {t[1] for t in MAC_TOOLS}
    packages = [x for x in p.get("packages", []) if x in allowed]
    if not packages:
        return {"ok": False, "auth": True, "output": "invalid request"}
    r = subprocess.run([brew, "install"] + packages, capture_output=True, text=True, timeout=600, errors="replace")
    return {"ok": r.returncode == 0, "auth": True, "output": tail((r.stdout + r.stderr).strip(), 12)}


def cmd_hardware(p):
    out = {
        "sections": [],
        "tools": [],
        "dimms": [],
        "memoryArray": None,
        "sensors": [],
        "cpuFrequencies": [],
        "summary": {},
        "root": True,
        "auth": True,
    }
    summary = out["summary"]

    sp = {}
    try:
        raw_sp = sh(
            "system_profiler",
            "SPHardwareDataType",
            "SPDisplaysDataType",
            "SPMemoryDataType",
            "SPStorageDataType",
            "SPNVMeDataType",
            "SPNetworkDataType",
            "SPUSBDataType",
            "SPThunderboltDataType",
            "-json",
            timeout=25,
        )
        sp = json.loads(raw_sp or "{}")
    except Exception as e:
        out.setdefault("errors", []).append("system_profiler: %s" % e)

    hw = (sp.get("SPHardwareDataType") or [{}])[0]
    ver = sh("sw_vers", "-productVersion")
    build = sh("sw_vers", "-buildVersion")
    os_name = "macOS %s (%s)" % (ver, build) if build else ("macOS " + ver)
    model_name = hw.get("machine_name") or "Mac"
    model_id = hw.get("machine_model") or ""
    chip = hw.get("chip_type") or sh("sysctl", "-n", "machdep.cpu.brand_string") or "Apple Silicon"

    # 1. System
    sys_groups = [
        {
            "title": "Sistema",
            "icon": "desktopcomputer",
            "rows": rows_of([
                ("Fabricante", "Apple Inc."),
                ("Modelo", model_name),
                ("Identificador", model_id),
                ("Part Number", hw.get("model_number")),
                ("Chip", chip),
                ("Número de série", hw.get("serial_number")),
                ("Hardware UUID", hw.get("platform_UUID")),
                ("Firmware do sistema", hw.get("boot_rom_version")),
                ("OS Loader", hw.get("os_loader_version")),
                ("Bloqueio de ativação", hw.get("activation_lock_status")),
            ]),
        },
        {
            "title": "Sistema operacional",
            "icon": "terminal",
            "rows": rows_of([
                ("Sistema", os_name),
                ("Kernel Darwin", os.uname().release),
                ("Arquitetura", os.uname().machine),
                ("Hostname", os.uname().nodename),
                ("Ligado há", fmt_uptime(uptime_seconds())),
                ("Fuso horário", time.tzname[0]),
                ("SIP", sh("csrutil", "status", timeout=3).replace("System Integrity Protection status: ", "").rstrip(".")),
            ]),
        },
    ]
    summary.update({
        "vendor": "Apple",
        "product": "%s (%s)" % (model_name, chip.replace("Apple ", "")),
        "board": model_id,
        "os": "macOS " + ver,
        "kernel": os.uname().release,
        "hostname": os.uname().nodename,
    })
    out["sections"].append({
        "id": "system",
        "title": "Sistema",
        "icon": "desktopcomputer",
        "summary": "%s · %s" % (model_name, model_id),
        "groups": sys_groups,
    })

    # 2. CPU
    ncpu = os.cpu_count() or 1
    p_cores = sh("sysctl", "-n", "hw.perflevel0.physicalcpu")
    e_cores = sh("sysctl", "-n", "hw.perflevel1.physicalcpu")
    l1i = sh("sysctl", "-n", "hw.perflevel0.l1icachesize")
    l1d = sh("sysctl", "-n", "hw.perflevel0.l1dcachesize")
    l2p = sh("sysctl", "-n", "hw.perflevel0.l2cachesize")
    l2e = sh("sysctl", "-n", "hw.perflevel1.l2cachesize")
    badges = ["ARM64", "NEON", "AES", "AMX", "Neural Engine 16-core", "Unified Memory"]
    cpu_groups = [
        {
            "title": chip,
            "icon": "cpu",
            "badges": badges,
            "rows": rows_of([
                ("Fabricante", "Apple Silicon"),
                ("Modelo", chip),
                ("Arquitetura", os.uname().machine),
                ("Total de núcleos", ncpu),
                ("Núcleos de desempenho (P-cores)", p_cores),
                ("Núcleos de eficiência (E-cores)", e_cores),
                ("Configuração reportada", hw.get("number_processors")),
                ("Virtualização", "Apple Hypervisor.framework (nativo)"),
            ]),
        }
    ]
    cache_rows = rows_of([
        ("L1 Instruções (P-core)", human_bytes(int(l1i)) if l1i.isdigit() else ""),
        ("L1 Dados (P-core)", human_bytes(int(l1d)) if l1d.isdigit() else ""),
        ("L2 Cluster Desempenho", human_bytes(int(l2p)) if l2p.isdigit() else ""),
        ("L2 Cluster Eficiência", human_bytes(int(l2e)) if l2e.isdigit() else ""),
    ])
    if cache_rows:
        cpu_groups.append({"title": "Cache", "icon": "square.stack.3d.down.right", "rows": cache_rows})
    summary.update({"cpu": chip, "cores": ncpu, "threads": ncpu})
    out["sections"].append({
        "id": "cpu",
        "title": "Processador",
        "icon": "cpu",
        "summary": "%d núcleos (%sP + %sE)" % (ncpu, p_cores or "?", e_cores or "?"),
        "groups": cpu_groups,
    })

    # 3. Memory (Unified Apple Silicon)
    mem_bytes = int(sh("sysctl", "-n", "hw.memsize") or 0)
    mem_gb = round(mem_bytes / (1024.0 ** 3), 1)
    sp_mem = (sp.get("SPMemoryDataType") or [{}])[0]
    mem_type = sp_mem.get("dimm_type") or "LPDDR5X"
    mem_mfg = sp_mem.get("dimm_manufacturer") or "Apple"
    mem_gb_int = int(round(mem_gb))
    dimm_entry = {
        "locator": "Unified SoC",
        "bank": "CANAL UNIFICADO",
        "installed": True,
        "sizeMB": float(mem_gb_int * 1024),
        "type": mem_type,
        "formFactor": "Integrada no SoC (UMA)",
        "configuredSpeed": "120 GB/s (LPDDR5X)",
        "speed": "120 GB/s",
        "manufacturer": mem_mfg,
        "brand": "Apple Silicon",
        "series": "Memória Unificada",
    }
    out["dimms"] = [dimm_entry]
    out["memoryArray"] = {"maxCapacity": "%d GB (integrada)" % mem_gb_int, "slots": 1, "ecc": "on-die", "location": "Apple M4 SoC"}
    summary.update({"memoryGB": mem_gb, "memoryType": mem_type, "memorySticks": 1, "memorySlots": 1})
    out["sections"].append({
        "id": "memory",
        "title": "Memória",
        "icon": "memorychip",
        "summary": "%.0f GB %s Unificada" % (mem_gb, mem_type),
        "groups": [
            {
                "title": "Memória Unificada",
                "subtitle": "%.0f GB %s" % (mem_gb, mem_type),
                "icon": "memorychip.fill",
                "rows": rows_of([
                    ("Capacidade total", "%.0f GB" % mem_gb),
                    ("Tipo", mem_type),
                    ("Fabricante", mem_mfg),
                    ("Arquitetura", "Memória Unificada compartilhada entre CPU, GPU e Neural Engine"),
                    ("Largura de banda", "120 GB/s (Apple M4)"),
                    ("Expansível", "Não (soldada no pacote do SoC)"),
                ]),
            }
        ],
    })

    # 4. GPU & Displays
    gpu_groups = []
    gpu_names = []
    for g in sp.get("SPDisplaysDataType") or []:
        gname = g.get("sppci_model") or chip
        gcores = g.get("sppci_cores")
        metal = g.get("spdisplays_mtlgpuc family") or g.get("spdisplays_metalfeaturesetfamily") or g.get("spdisplays_metal")
        gpu_names.append(gname)
        gpu_groups.append({
            "title": gname,
            "subtitle": ("%s núcleos GPU" % gcores) if gcores else "Integrada",
            "icon": "display",
            "rows": rows_of([
                ("Chip", gname),
                ("Núcleos GPU", gcores),
                ("Fabricante", g.get("spdisplays_vendor") or "Apple"),
                ("Suporte Metal", metal),
                ("Barramento", g.get("sppci_bus") or "Integrado"),
            ]),
        })
        for disp in g.get("spdisplays_ndrvs") or []:
            gpu_groups.append({
                "title": "Monitor · " + (disp.get("_name") or "Display"),
                "subtitle": disp.get("_spdisplays_pixels") or disp.get("spdisplays_resolution"),
                "icon": "display",
                "rows": rows_of([
                    ("Resolução nativa", disp.get("_spdisplays_pixels")),
                    ("Resolução lógica", disp.get("spdisplays_resolution")),
                    ("Conexão", disp.get("spdisplays_connection_type")),
                    ("Principal", "Sim" if disp.get("spdisplays_main") == "spdisplays_yes" else "Não"),
                    ("Retina", "Sim" if disp.get("spdisplays_retina") == "spdisplays_yes" else "Não"),
                ]),
            })
    summary["gpu"] = gpu_names[0] if gpu_names else chip
    out["sections"].append({
        "id": "gpu",
        "title": "Gráficos",
        "icon": "display",
        "summary": ", ".join(gpu_names) or chip,
        "groups": gpu_groups,
    })

    # 5. Storage (NVMe + Volumes)
    storage_groups = []
    total_storage = 0
    for ctrl in sp.get("SPNVMeDataType") or []:
        for item in ctrl.get("_items") or []:
            size_b = item.get("size_in_bytes") or 0
            total_storage += size_b
            storage_groups.append({
                "title": item.get("_name") or "APPLE SSD",
                "subtitle": "NVMe · " + (item.get("size") or human_bytes(size_b)),
                "icon": "internaldrive",
                "rows": rows_of([
                    ("Modelo", item.get("device_model") or item.get("_name")),
                    ("Capacidade", item.get("size") or human_bytes(size_b)),
                    ("Dispositivo BSD", item.get("bsd_name")),
                    ("Revisão / Firmware", item.get("device_revision")),
                    ("Número de série", item.get("device_serial")),
                    ("S.M.A.R.T.", item.get("smart_status")),
                    ("Largura de link", item.get("spnvme_linkwidth")),
                    ("Velocidade de link", item.get("spnvme_linkspeed")),
                    ("Tabela de partições", item.get("partition_map_type")),
                ]),
            })
    for vol in sp.get("SPStorageDataType") or []:
        if vol.get("mount_point") in ("/", None) or str(vol.get("mount_point", "")).startswith("/Volumes/"):
            size_b = vol.get("size_in_bytes") or 0
            free_b = vol.get("free_space_in_bytes") or 0
            if not total_storage:
                total_storage += size_b
            storage_groups.append({
                "title": "Volume · " + (vol.get("_name") or vol.get("mount_point") or "APFS"),
                "subtitle": "%s · %s livres" % (human_bytes(size_b), human_bytes(free_b)),
                "icon": "internaldrive.fill",
                "rows": rows_of([
                    ("Ponto de montagem", vol.get("mount_point")),
                    ("Sistema de arquivos", vol.get("file_system")),
                    ("Capacidade", human_bytes(size_b)),
                    ("Espaço livre", human_bytes(free_b)),
                    ("Dispositivo BSD", vol.get("bsd_name")),
                    ("Protocolo", (vol.get("physical_drive") or {}).get("protocol")),
                    ("Mídia", (vol.get("physical_drive") or {}).get("medium_type")),
                    ("SMART", (vol.get("physical_drive") or {}).get("smart_status")),
                ]),
            })
    summary["storage"] = human_bytes(total_storage)
    summary["disks"] = max(1, len(storage_groups))
    out["sections"].append({
        "id": "storage",
        "title": "Armazenamento",
        "icon": "internaldrive",
        "summary": "%d unidade(s) · %s" % (len(storage_groups), human_bytes(total_storage)),
        "groups": storage_groups,
    })

    # 6. Network
    net_groups = []
    for n in sp.get("SPNetworkDataType") or []:
        iface = n.get("interface") or ""
        ips = (n.get("IPv4") or {}).get("Addresses") or []
        mac = (n.get("Ethernet") or {}).get("MAC Address") or ""
        if not iface and not ips:
            continue
        net_groups.append({
            "title": n.get("_name") or iface,
            "subtitle": iface + ((" · " + ips[0]) if ips else ""),
            "icon": "wifi" if "wi-fi" in (n.get("_name") or "").lower() else "cable.connector",
            "rows": rows_of([
                ("Interface", iface),
                ("Tipo", n.get("type")),
                ("IPv4", ", ".join(ips)),
                ("MAC", mac),
                ("Hardware", n.get("hardware")),
                ("Roteador", (n.get("IPv4") or {}).get("Router")),
            ]),
        })
    ts_info = cmd_tailscale({})
    if ts_info.get("installed"):
        net_groups.append({
            "title": "Tailscale",
            "subtitle": ts_info.get("state") or "",
            "icon": "point.3.connected.trianglepath.dotted",
            "rows": rows_of([
                ("Estado", ts_info.get("state")),
                ("DNS MagicDNS", ts_info.get("name")),
                ("IPs Tailscale", ", ".join(ts_info.get("ips") or [])),
                ("Tailnet", ts_info.get("tailnet")),
                ("Peers online", sum(1 for pr in ts_info.get("peers", []) if pr.get("online"))),
            ]),
        })
    out["sections"].append({
        "id": "network",
        "title": "Rede",
        "icon": "network",
        "summary": "%d interface(s)" % len(net_groups),
        "groups": net_groups,
    })

    # 7. Sensors
    sensors = []
    gpu = apple_gpu_info()
    if gpu:
        sensors.append({"chip": gpu["name"], "label": "Uso GPU", "kind": "percent", "value": gpu["util"], "critical": 95.0})
        if gpu["memTotalMB"] > 0:
            sensors.append({
                "chip": gpu["name"],
                "label": "VRAM GPU",
                "kind": "percent",
                "value": round(gpu["memUsedMB"] / gpu["memTotalMB"] * 100.0, 1),
                "critical": 95.0,
            })
    mp_raw = sh("memory_pressure", "-Q", timeout=3)
    m_mp = re.search(r"free percentage:\s*(\d+)%", mp_raw)
    if m_mp:
        sensors.append({"chip": "macOS VM", "label": "RAM Livre", "kind": "percent", "value": float(m_mp.group(1)), "critical": None})
    out["sensors"] = sensors
    out["sections"].append({
        "id": "sensors",
        "title": "Sensores",
        "icon": "thermometer.medium",
        "summary": "%d leituras" % len(sensors),
        "groups": [
            {
                "title": "Telemetria Apple Silicon",
                "icon": "thermometer.medium",
                "rows": [[s["label"], "%.0f %s" % (s["value"], "%" if s["kind"] == "percent" else s["kind"])] for s in sensors],
            }
        ],
    })

    # 8. Thunderbolt & USB
    tb_rows = []
    for bus in sp.get("SPThunderboltDataType") or []:
        tb_rows.append([bus.get("_name") or "Thunderbolt", bus.get("switch_uid_key") or bus.get("receptacle_1_tag", {}).get("current_speed_key") or "Pronta"])
        for dev in bus.get("_items") or []:
            tb_rows.append([dev.get("_name") or "Dispositivo TB", dev.get("vendor_name_key") or ""])
    if tb_rows:
        out["sections"].append({
            "id": "thunderbolt",
            "title": "Thunderbolt",
            "icon": "bolt.horizontal.circle",
            "summary": "%d porta(s)/dispositivo(s)" % len(tb_rows),
            "groups": [{"title": "Barramento Thunderbolt / USB4", "icon": "bolt.horizontal.circle", "rows": tb_rows}],
        })

    usb_rows = []
    def walk_usb(items):
        for item in items or []:
            name = item.get("_name") or ""
            if name and "Bus" not in name:
                vendor = item.get("manufacturer") or item.get("vendor_id") or ""
                speed = item.get("device_speed") or ""
                usb_rows.append([name, " · ".join(x for x in (vendor, speed) if x) or "conectado"])
            walk_usb(item.get("_items"))
    walk_usb(sp.get("SPUSBDataType"))
    out["sections"].append({
        "id": "usb",
        "title": "USB",
        "icon": "cable.connector.horizontal",
        "summary": "%d dispositivo(s)" % len(usb_rows),
        "groups": [{"title": "Dispositivos USB conectados", "icon": "cable.connector.horizontal", "rows": usb_rows}],
    })

    # 9. Tailored Mac mini M4 upgrades
    out["upgrades"] = [
        {
            "id": "storage",
            "title": "Armazenamento externo Thunderbolt 4 / USB4",
            "icon": "internaldrive",
            "current": [["SSD interno", summary.get("storage", "Apple NVMe")]],
            "facts": [["Portas traseiras", "3× Thunderbolt 4 (40 Gb/s)"], ["Portas frontais", "2× USB-C (10 Gb/s)"]],
            "advice": [
                {"level": "good", "text": "Um case NVMe USB4/Thunderbolt 4 (40 Gb/s, ex. ASM2464PD) entrega >3.000 MB/s reais — quase a velocidade do SSD interno por uma fração do preço."},
                {"level": "tip", "text": "Ideal para guardar modelos de IA, containers Docker/OrbStack e projetos pesados sem lotar o SSD interno."},
            ],
            "shopping": [
                {"title": "Case NVMe USB4 40Gbps", "query": "case SSD NVMe USB4 40Gbps Thunderbolt"},
                {"title": "SSD NVMe 2 TB", "query": "SSD NVMe 2TB PCIe 4.0"},
            ],
        },
        {
            "id": "network",
            "title": "Rede cabeada 2.5 / 10 GbE",
            "icon": "network",
            "current": [["Ethernet integrada", "Gigabit Ethernet (1 Gb/s)"]],
            "facts": [["Expansão", "Thunderbolt 4 / USB4 aceita adaptadores 2.5 GbE e 10 GbE"]],
            "advice": [
                {"level": "tip", "text": "Para transferências rápidas com o Home Lab na rede local, um adaptador USB-C 2.5 GbE (Realtek RTL8156B) funciona plug-and-play no macOS."},
            ],
            "shopping": [{"title": "Adaptador USB-C 2.5 GbE", "query": "adaptador USB-C Ethernet 2.5GbE macOS"}],
        },
        {
            "id": "dock",
            "title": "Dock / Hub dedicado para Mac mini M4",
            "icon": "square.stack.3d.up",
            "current": [["Chassis", "Mac mini M4 (2024+)"]],
            "facts": [["Formato", "Base empilhável com slot M.2 NVMe + USB-A + leitor SD"]],
            "advice": [
                {"level": "good", "text": "Docks desenhados para o Mac mini M4 adicionam slot NVMe interno, leitor de cartão SD e portas USB-A sem bagunçar a mesa."},
            ],
            "shopping": [{"title": "Dock Mac mini M4 NVMe", "query": "dock hub Mac mini M4 NVMe Satechi RayCue"}],
        },
    ]

    try:
        out["tools"] = mac_tool_states()
    except Exception:
        pass
    return out


def cmd_detect(p):
    addrs = addresses_info()
    ts = cmd_tailscale({})
    return {
        "user": os.environ.get("USER") or pwd.getpwuid(uid).pw_name,
        "hostname": os.uname().nodename,
        "home": HOME,
        "osName": "macOS " + sh("sw_vers", "-productVersion"),
        "desktop": "Aqua (macOS)",
        "graphicalSession": True,
        "lanIP": addrs.get("lanIP"),
        "tailscaleIP": addrs.get("tailscaleIP"),
        "tailscaleName": ts.get("name"),
        "sudoNeedsPassword": not sudo_passwordless(),
        "packageInstalled": True,
    }


def cmd_setup(p):
    return {"ok": True, "steps": [{"name": "macos", "ok": True, "detail": "Mac mini pronto para gestão local e via Tailscale"}]}


def cmd_install_package(p):
    return {"ok": True, "auth": True, "output": "Nenhuma instalação .deb necessária no macOS."}


# ----------------------------------------------------------------- packages & cleanup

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
    except subprocess.TimeoutExpired as e:
        def _txt(v):
            return v.decode("utf-8", "replace") if isinstance(v, bytes) else (v or "")
        partial = (_txt(e.stdout) + "\n" + _txt(e.stderr)).strip()
        last = "\n".join(partial.splitlines()[-15:])
        msg = "tempo esgotado (%ds) executando: %s" % (timeout, " ".join(map(str, argv))[:160])
        return 124, "", msg + ("\núltima saída:\n" + last if last else "\n(nenhuma saída antes do timeout)")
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
    code, out, _ = run_cmd_raw(["du", "-sk", path], timeout=timeout)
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


def _brew_env():
    return {"HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_ENV_HINTS": "1"}


def _brew_version(brew_bin):
    _, out, _ = run_cmd_raw([brew_bin, "--version"], timeout=5, extra_env=_brew_env())
    line = (out.splitlines() or [""])[0]
    m = re.search(r"(\d+\.\d+(?:\.\d+)?)", line)
    return m.group(1) if m else line.replace("Homebrew", "").strip()


def _parse_brew_outdated(text):
    outdated = {}
    for line in (text or "").splitlines():
        m = re.match(r"^(\S+)\s+\(([^)]+)\)\s*(?:<|!=)\s*(\S+)", line.strip())
        if m:
            outdated[m.group(1)] = (m.group(2).split(",")[-1].strip(), m.group(3).strip())
    return outdated


def _pkg_brew_formula(brew_bin, brew_ver):
    _, ls_out, _ = run_cmd_raw([brew_bin, "list", "--versions", "--formula"], timeout=15, extra_env=_brew_env())
    _, out_out, _ = run_cmd_raw([brew_bin, "outdated", "--formula", "--verbose"], timeout=20, extra_env=_brew_env())
    outdated = _parse_brew_outdated(out_out)
    installed = {}
    for line in ls_out.splitlines():
        parts = line.split()
        if len(parts) >= 2:
            installed[parts[0]] = parts[-1]
    for name, (cur, _) in outdated.items():
        if name not in installed:
            installed[name] = cur
    items = []
    for name, ver in installed.items():
        is_out = name in outdated
        items.append({
            "name": name,
            "version": ver,
            "latest": outdated[name][1] if is_out else None,
            "outdated": is_out,
            "kind": "formula",
            "manager": "brew",
            "description": "",
        })
    items.sort(key=lambda x: (not x["outdated"], x["name"].lower()))
    return {
        "id": "brew",
        "name": "Homebrew Formulae",
        "icon": "shippingbox.fill",
        "version": brew_ver,
        "installedCount": len(items),
        "outdatedCount": sum(1 for x in items if x["outdated"]),
        "canInstall": True,
        "canCleanup": True,
        "items": items,
    }


def _pkg_brew_cask(brew_bin, brew_ver):
    code, ls_out, _ = run_cmd_raw([brew_bin, "list", "--versions", "--cask"], timeout=15, extra_env=_brew_env())
    installed = {}
    if code == 0 and ls_out.strip():
        for line in ls_out.splitlines():
            parts = line.split()
            if len(parts) >= 2:
                installed[parts[0]] = parts[-1]
    if not installed:
        for caskroom in ("/opt/homebrew/Caskroom", "/usr/local/Caskroom"):
            if os.path.isdir(caskroom):
                try:
                    for name in sorted(os.listdir(caskroom)):
                        if name.startswith("."):
                            continue
                        cdir = os.path.join(caskroom, name)
                        if not os.path.isdir(cdir):
                            continue
                        vers = sorted(v for v in os.listdir(cdir) if not v.startswith("."))
                        installed[name] = vers[-1] if vers else "installed"
                except OSError:
                    pass
                break
    _, out_out, _ = run_cmd_raw([brew_bin, "outdated", "--cask", "--verbose"], timeout=20, extra_env=_brew_env())
    outdated = _parse_brew_outdated(out_out)
    for name, (cur, _) in outdated.items():
        if name not in installed:
            installed[name] = cur
    items = []
    for name, ver in installed.items():
        is_out = name in outdated
        items.append({
            "name": name,
            "version": ver,
            "latest": outdated[name][1] if is_out else None,
            "outdated": is_out,
            "kind": "cask",
            "manager": "brew-cask",
            "description": "",
        })
    items.sort(key=lambda x: (not x["outdated"], x["name"].lower()))
    return {
        "id": "brew-cask",
        "name": "Homebrew Casks",
        "icon": "macwindow",
        "version": brew_ver,
        "installedCount": len(items),
        "outdatedCount": sum(1 for x in items if x["outdated"]),
        "canInstall": True,
        "canCleanup": True,
        "items": items,
    }


def _pkg_mise():
    mise_bin = which_any("mise")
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
    npm_bin = which_any("npm")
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

    brew_bin = which_any("brew")
    brew_ver = _brew_version(brew_bin) if brew_bin else ""
    tasks = []
    if brew_bin:
        tasks.append(("brew", lambda: _pkg_brew_formula(brew_bin, brew_ver)))
        tasks.append(("brew-cask", lambda: _pkg_brew_cask(brew_bin, brew_ver)))
    tasks.append(("mise", _pkg_mise))
    tasks.append(("npm", _pkg_npm))

    results = {}
    with ThreadPoolExecutor(max_workers=4) as ex:
        futs = {key: ex.submit(fn) for key, fn in tasks}
        for key, fut in futs.items():
            try:
                res = fut.result(timeout=30)
                if res is not None:
                    results[key] = res
            except Exception:
                pass
    order = ["brew", "brew-cask", "mise", "npm"]
    return {"managers": [results[k] for k in order if k in results]}


def cmd_package_action(p):
    manager = (p.get("manager") or "").strip()
    action = (p.get("action") or "").strip()
    name = (p.get("name") or "").strip()
    if action not in ("upgrade", "upgrade-all", "uninstall", "install", "cleanup", "prune"):
        return {"ok": False, "auth": True, "output": "ação inválida"}
    if action in ("upgrade", "uninstall", "install") and not valid_pkg_name(name):
        return {"ok": False, "auth": True, "output": "nome de pacote inválido"}

    if manager in ("brew", "brew-cask"):
        brew = which_any("brew")
        if not brew:
            return {"ok": False, "auth": True, "output": "Homebrew não encontrado"}
        is_cask = manager == "brew-cask"
        env = _brew_env()
        if action == "upgrade":
            argv = [brew, "upgrade"] + (["--cask"] if is_cask else []) + [name]
            code, out, err = run_cmd_raw(argv, timeout=240, extra_env=env)
            return {"ok": code == 0, "auth": True, "output": tail((out + "\n" + err).strip(), 40)}
        if action == "upgrade-all":
            argv = [brew, "upgrade", "--cask" if is_cask else "--formula"]
            code, out, err = run_cmd_raw(argv, timeout=300, extra_env=env)
            return {"ok": code == 0, "auth": True, "output": tail((out + "\n" + err).strip(), 40)}
        if action == "install":
            argv = [brew, "install"] + (["--cask"] if is_cask else []) + [name]
            code, out, err = run_cmd_raw(argv, timeout=240, extra_env=env)
            return {"ok": code == 0, "auth": True, "output": tail((out + "\n" + err).strip(), 40)}
        if action == "uninstall":
            argv = [brew, "uninstall"] + (["--cask"] if is_cask else []) + [name]
            code, out, err = run_cmd_raw(argv, timeout=180, extra_env=env)
            return {"ok": code == 0, "auth": True, "output": tail((out + "\n" + err).strip(), 40)}
        if action in ("cleanup", "prune"):
            c1, o1, e1 = run_cmd_raw([brew, "cleanup", "--prune=all"], timeout=180, extra_env=env)
            parts = [(o1 + "\n" + e1).strip()]
            ok = c1 == 0
            if not is_cask:
                c2, o2, e2 = run_cmd_raw([brew, "autoremove"], timeout=120, extra_env=env)
                parts.append((o2 + "\n" + e2).strip())
                ok = ok and c2 == 0
            return {"ok": ok, "auth": True, "output": tail("\n".join(x for x in parts if x), 40)}

    if manager == "mise":
        mise = which_any("mise")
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
        npm = which_any("npm")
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


def _docker_reclaimable_mb(timeout=3.5):
    binary = docker_bin()
    if not binary:
        return 0.0, 0
    code, out, _ = run_cmd_raw([binary, "system", "df", "--format", "{{json .}}"], timeout=timeout)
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


def _downloads_old_scan(days=30):
    dl_dir = os.path.join(HOME, "Downloads")
    if not os.path.isdir(dl_dir):
        return 0.0, 0, []
    cutoff = time.time() - days * 86400
    old_paths = []
    total_mb = 0.0
    try:
        names = os.listdir(dl_dir)
    except OSError:
        return 0.0, 0, []
    for name in names:
        if name.startswith("."):
            continue
        full = os.path.join(dl_dir, name)
        try:
            st = os.lstat(full)
            if st.st_mtime < cutoff:
                old_paths.append(full)
                if os.path.isdir(full) and not os.path.islink(full):
                    total_mb += du_mb(full, timeout=1.5)
                else:
                    total_mb += st.st_size / (1024.0 * 1024.0)
        except OSError:
            continue
    return round(total_mb, 1), len(old_paths), old_paths


def cmd_cleanup_scan(p):
    from concurrent.futures import ThreadPoolExecutor

    brew_cache = os.path.join(HOME, "Library/Caches/Homebrew")
    user_caches = os.path.join(HOME, "Library/Caches")
    dev_cache = os.path.join(HOME, ".cache")
    gradle_cache = os.path.join(HOME, ".gradle/caches")
    npm_paths = [
        os.path.join(HOME, ".npm"),
        os.path.join(HOME, ".pnpm-store"),
        os.path.join(HOME, ".bun/install/cache"),
    ]
    xcode_derived = os.path.join(HOME, "Library/Developer/Xcode/DerivedData")
    sim_caches = os.path.join(HOME, "Library/Developer/CoreSimulator/Caches")
    user_logs = os.path.join(HOME, "Library/Logs")
    trash_dir = os.path.join(HOME, ".Trash")

    # Collect top-folder candidates in ~ and ~/Developer
    top_candidates = []
    for base in (HOME, os.path.join(HOME, "Developer")):
        if not os.path.isdir(base):
            continue
        try:
            for name in os.listdir(base):
                if name.startswith("."):
                    continue
                full = os.path.join(base, name)
                if os.path.isdir(full) and not os.path.islink(full):
                    label = name if base == HOME else ("Developer/" + name)
                    top_candidates.append((label, full))
        except OSError:
            pass

    def scan_npm():
        total = sum(du_mb(d, timeout=4.0) for d in npm_paths if os.path.exists(d))
        cnt = sum(dir_entry_count(d) for d in npm_paths if os.path.isdir(d))
        first_path = next((d for d in npm_paths if os.path.exists(d)), npm_paths[0])
        return round(total, 1), cnt, first_path

    # Stage 1: scan junk categories without disk I/O contention from huge topFolders
    with ThreadPoolExecutor(max_workers=6) as ex:
        f_user_caches = ex.submit(du_mb, user_caches, 4.5)
        f_brew_cache = ex.submit(du_mb, brew_cache, 3.0)
        f_dev_cache = ex.submit(du_mb, dev_cache, 4.5)
        f_gradle = ex.submit(du_mb, gradle_cache, 3.5)
        f_npm = ex.submit(scan_npm)
        f_xcode = ex.submit(du_mb, xcode_derived, 3.0)
        f_sim = ex.submit(du_mb, sim_caches, 3.0)
        f_logs = ex.submit(du_mb, user_logs, 3.0)
        f_docker = ex.submit(_docker_reclaimable_mb, 3.0)
        f_trash = ex.submit(du_mb, trash_dir, 2.0)
        f_downloads = ex.submit(_downloads_old_scan, 30)

        brew_mb = f_brew_cache.result()
        user_caches_total = f_user_caches.result()
        user_caches_mb = round(max(0.0, user_caches_total - brew_mb), 1)
        dev_mb = f_dev_cache.result()
        gradle_mb = f_gradle.result()
        npm_mb, npm_cnt, npm_path = f_npm.result()
        xcode_mb = f_xcode.result()
        sim_mb = f_sim.result()
        logs_mb = f_logs.result()
        docker_mb, docker_cnt = f_docker.result()
        trash_mb = f_trash.result()
        dl_mb, dl_cnt, _ = f_downloads.result()

    # Stage 2: measure top folders with tight per-folder budget so total stays <6s
    top_folders = []
    with ThreadPoolExecutor(max_workers=6) as ex:
        f_tops = [(label, path, ex.submit(du_mb, path, 2.0)) for label, path in top_candidates]
        for label, path, fut in f_tops:
            try:
                sz = fut.result()
                if sz >= 1.0:
                    top_folders.append({"name": label, "path": path, "sizeMB": sz})
            except Exception:
                pass

    raw_categories = [
        {
            "id": "user-caches",
            "title": "Caches de Aplicativos",
            "subtitle": "~/Library/Caches",
            "icon": "internaldrive.fill",
            "sizeMB": user_caches_mb,
            "itemCount": max(0, dir_entry_count(user_caches) - (1 if os.path.exists(brew_cache) else 0)),
            "safe": True,
            "path": user_caches,
            "detail": "Caches temporários recriados automaticamente pelos apps.",
            "minMB": 0.5,
        },
        {
            "id": "homebrew-cache",
            "title": "Cache do Homebrew",
            "subtitle": "~/Library/Caches/Homebrew",
            "icon": "shippingbox.fill",
            "sizeMB": brew_mb,
            "itemCount": dir_entry_count(brew_cache),
            "safe": True,
            "path": brew_cache,
            "detail": "Downloads e garrafas antigas mantidas pelo Homebrew.",
            "minMB": 1.0,
        },
        {
            "id": "dev-cache",
            "title": "Caches de Desenvolvimento",
            "subtitle": "~/.cache (uv, pip, go, HF)",
            "icon": "wrench.and.screwdriver.fill",
            "sizeMB": dev_mb,
            "itemCount": dir_entry_count(dev_cache),
            "safe": True,
            "path": dev_cache,
            "detail": "Caches de toolchains Python, Go, Rust e modelos locais.",
            "minMB": 0.5,
        },
        {
            "id": "gradle-cache",
            "title": "Cache do Gradle",
            "subtitle": "~/.gradle/caches",
            "icon": "hammer.fill",
            "sizeMB": gradle_mb,
            "itemCount": dir_entry_count(gradle_cache),
            "safe": True,
            "path": gradle_cache,
            "detail": "Dependências e artefatos intermediários de builds Gradle/Android.",
            "minMB": 0.5,
        },
        {
            "id": "npm-cache",
            "title": "Caches JS (npm / pnpm / bun)",
            "subtitle": "~/.npm · ~/.pnpm-store · ~/.bun",
            "icon": "cube.fill",
            "sizeMB": npm_mb,
            "itemCount": npm_cnt,
            "safe": True,
            "path": npm_path,
            "detail": "Pacotes em cache de npm, pnpm e bun; baixados de novo se precisos.",
            "minMB": 0.5,
        },
        {
            "id": "xcode-derived",
            "title": "Xcode DerivedData",
            "subtitle": "~/Library/Developer/Xcode/DerivedData",
            "icon": "chevron.left.forwardslash.chevron.right",
            "sizeMB": xcode_mb,
            "itemCount": dir_entry_count(xcode_derived),
            "safe": True,
            "path": xcode_derived,
            "detail": "Builds intermediários e índices do Xcode recriados na compilação.",
            "minMB": 0.5,
        },
        {
            "id": "ios-sim-caches",
            "title": "Caches de Simuladores iOS",
            "subtitle": "~/Library/Developer/CoreSimulator/Caches",
            "icon": "iphone",
            "sizeMB": sim_mb,
            "itemCount": dir_entry_count(sim_caches),
            "safe": True,
            "path": sim_caches,
            "detail": "Caches de runtime dos simuladores iOS no macOS.",
            "minMB": 0.5,
        },
        {
            "id": "user-logs",
            "title": "Logs de Aplicativos",
            "subtitle": "~/Library/Logs",
            "icon": "doc.text.fill",
            "sizeMB": logs_mb,
            "itemCount": dir_entry_count(user_logs),
            "safe": True,
            "path": user_logs,
            "detail": "Logs antigos gravados por aplicativos do usuário.",
            "minMB": 0.5,
        },
        {
            "id": "docker-reclaim",
            "title": "Docker / OrbStack Reclamável",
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
            "id": "trash",
            "title": "Lixeira",
            "subtitle": "~/.Trash",
            "icon": "trash.fill",
            "sizeMB": trash_mb,
            "itemCount": dir_entry_count(trash_dir),
            "safe": False,
            "path": trash_dir,
            "detail": "Itens na Lixeira. Requer seleção explícita para esvaziar.",
            "minMB": 1.0,
        },
        {
            "id": "downloads-old",
            "title": "Downloads Antigos (+30 dias)",
            "subtitle": "~/Downloads",
            "icon": "arrow.down.circle.fill",
            "sizeMB": dl_mb,
            "itemCount": dl_cnt,
            "safe": False,
            "path": os.path.join(HOME, "Downloads"),
            "detail": "Arquivos em Downloads com mais de 30 dias. Revise antes de remover.",
            "minMB": 0.5,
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
            "id": "purge-ram",
            "title": "Purgar Memória Inativa (RAM)",
            "subtitle": "Libera cache de disco e memória inativa (sudo purge)",
            "icon": "memorychip",
            "needsSudo": True,
        },
        {
            "id": "flush-dns",
            "title": "Limpar Cache DNS",
            "subtitle": "Resolve falhas de rede e renova tabelas DNS",
            "icon": "network",
            "needsSudo": False,
        },
        {
            "id": "brew-maintenance",
            "title": "Homebrew Cleanup & Autoremove",
            "subtitle": "Remove fórmulas antigas, downloads e dependências órfãs",
            "icon": "shippingbox.fill",
            "needsSudo": False,
        },
        {
            "id": "mise-prune",
            "title": "Mise Prune (versões antigas)",
            "subtitle": "Remove versões não utilizadas de runtimes no Mise",
            "icon": "wrench.and.screwdriver.fill",
            "needsSudo": False,
        },
        {
            "id": "docker-prune",
            "title": "Docker / OrbStack Prune",
            "subtitle": "Remove containers parados, imagens órfãs e cache de build",
            "icon": "shippingbox.circle.fill",
            "needsSudo": False,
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
        if maintenance_id == "purge-ram":
            if not sudo_check(password):
                return {"ok": False, "auth": False, "freedMB": 0.0, "output": ""}
            code, out = sudo_run(password, ["purge"], timeout=30)
            return {"ok": code == 0, "auth": True, "freedMB": 0.0, "output": tail(out, 20) or "Memória inativa purgada."}
        if maintenance_id == "flush-dns":
            c1, o1, e1 = run_cmd_raw(["dscacheutil", "-flushcache"], timeout=15)
            msgs = [(o1 + " " + e1).strip()]
            if sudo_check(password):
                c2, out2 = sudo_run(password, ["killall", "-HUP", "mDNSResponder"], timeout=15)
                msgs.append(out2.strip() if out2.strip() else ("mDNSResponder reiniciado" if c2 == 0 else "falha ao sinalizar mDNSResponder"))
                ok = c1 == 0 and c2 == 0
            else:
                msgs.append("Cache DNS do usuário limpo (dscacheutil -flushcache).")
                ok = c1 == 0
            return {"ok": ok, "auth": True, "freedMB": 0.0, "output": "\n".join(x for x in msgs if x)}
        if maintenance_id == "brew-maintenance":
            brew = which_any("brew")
            if not brew:
                return {"ok": False, "auth": True, "freedMB": 0.0, "output": "Homebrew não encontrado"}
            brew_cache = os.path.join(HOME, "Library/Caches/Homebrew")
            before = du_mb(brew_cache, timeout=3.0)
            env = _brew_env()
            c1, o1, e1 = run_cmd_raw([brew, "cleanup", "--prune=all"], timeout=180, extra_env=env)
            c2, o2, e2 = run_cmd_raw([brew, "autoremove"], timeout=120, extra_env=env)
            after = du_mb(brew_cache, timeout=3.0)
            freed = round(max(0.0, before - after), 1)
            combined = "\n".join(x for x in ((o1 + "\n" + e1).strip(), (o2 + "\n" + e2).strip()) if x)
            return {"ok": c1 == 0 and c2 == 0, "auth": True, "freedMB": freed, "output": tail(combined, 30) or "Homebrew limpo."}
        if maintenance_id == "mise-prune":
            mise = which_any("mise")
            if not mise:
                return {"ok": False, "auth": True, "freedMB": 0.0, "output": "Mise não encontrado"}
            code, out, err = run_cmd_raw([mise, "prune", "-y"], timeout=120)
            return {"ok": code == 0, "auth": True, "freedMB": 0.0, "output": tail((out + "\n" + err).strip(), 30) or "Mise prune concluído."}
        if maintenance_id == "docker-prune":
            code, out = docker_run("system", "prune", "-f", timeout=180)
            return {"ok": code == 0, "auth": True, "freedMB": _parse_docker_reclaimed(out), "output": tail(out, 30)}
        return {"ok": False, "auth": True, "freedMB": 0.0, "output": "ação de manutenção inválida: " + maintenance_id}

    if not isinstance(ids, list) or not ids:
        return {"ok": False, "auth": True, "freedMB": 0.0, "output": "nenhuma categoria selecionada"}

    total_freed = 0.0
    logs = []
    ok_all = True

    for cid in ids:
        if cid == "user-caches":
            freed, cnt = clean_dir_contents(os.path.join(HOME, "Library/Caches"), skip_names=("Homebrew",))
            total_freed += freed
            logs.append("Caches de Aplicativos: %.1f MB liberados (%d itens)" % (freed, cnt))
        elif cid == "homebrew-cache":
            brew_cache = os.path.join(HOME, "Library/Caches/Homebrew")
            before = du_mb(brew_cache, timeout=3.0)
            brew = which_any("brew")
            if brew:
                run_cmd_raw([brew, "cleanup", "--prune=all"], timeout=180, extra_env=_brew_env())
            clean_dir_contents(brew_cache)
            after = du_mb(brew_cache, timeout=3.0)
            freed = round(max(0.0, before - after), 1)
            total_freed += freed
            logs.append("Cache do Homebrew: %.1f MB liberados" % freed)
        elif cid == "dev-cache":
            freed, cnt = clean_dir_contents(os.path.join(HOME, ".cache"))
            total_freed += freed
            logs.append("Caches de Desenvolvimento: %.1f MB liberados (%d itens)" % (freed, cnt))
        elif cid == "gradle-cache":
            freed, cnt = clean_dir_contents(os.path.join(HOME, ".gradle/caches"))
            total_freed += freed
            logs.append("Cache do Gradle: %.1f MB liberados (%d itens)" % (freed, cnt))
        elif cid == "npm-cache":
            freed = 0.0
            cnt = 0
            for d in (os.path.join(HOME, ".npm"), os.path.join(HOME, ".pnpm-store"), os.path.join(HOME, ".bun/install/cache")):
                f, c = clean_dir_contents(d)
                freed += f
                cnt += c
            total_freed += freed
            logs.append("Caches JS: %.1f MB liberados (%d itens)" % (freed, cnt))
        elif cid == "xcode-derived":
            freed, cnt = clean_dir_contents(os.path.join(HOME, "Library/Developer/Xcode/DerivedData"))
            total_freed += freed
            logs.append("Xcode DerivedData: %.1f MB liberados (%d itens)" % (freed, cnt))
        elif cid == "ios-sim-caches":
            freed, cnt = clean_dir_contents(os.path.join(HOME, "Library/Developer/CoreSimulator/Caches"))
            total_freed += freed
            logs.append("Caches de Simuladores iOS: %.1f MB liberados (%d itens)" % (freed, cnt))
        elif cid == "user-logs":
            freed, cnt = clean_dir_contents(os.path.join(HOME, "Library/Logs"))
            total_freed += freed
            logs.append("Logs de Aplicativos: %.1f MB liberados (%d itens)" % (freed, cnt))
        elif cid == "docker-reclaim":
            code, out = docker_run("system", "prune", "-f", timeout=180)
            freed = _parse_docker_reclaimed(out)
            total_freed += freed
            if code != 0:
                ok_all = False
                logs.append("Docker Prune falhou: " + tail(out, 3))
            else:
                logs.append("Docker Prune: %.1f MB liberados" % freed)
        elif cid == "trash":
            freed, cnt = clean_dir_contents(os.path.join(HOME, ".Trash"))
            total_freed += freed
            logs.append("Lixeira: %.1f MB liberados (%d itens)" % (freed, cnt))
        elif cid == "downloads-old":
            before_mb, _, old_paths = _downloads_old_scan(30)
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
            after_mb, _, _ = _downloads_old_scan(30)
            freed = round(max(0.0, before_mb - after_mb), 1)
            total_freed += freed
            logs.append("Downloads Antigos: %.1f MB liberados (%d itens)" % (freed, removed))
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
        "canLaunch": True,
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
        "canInstall": True,
        "canUpdate": True,
        "canLaunch": True,
        "installHint": "brew install t3",
        "updateHint": "brew upgrade t3",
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
        "installHint": "brew install ollama",
        "updateHint": "brew upgrade ollama",
        "icon": "server.rack",
        "accent": "#10B981",
    },
]

AI_MAC_APP_CATALOG = [
    {
        "id": "app-t3",
        "name": "T3 Code App",
        "paths": ("/Applications/T3 Code (Nightly).app", "/Applications/T3 Code Fork.app"),
        "icon": "app.badge",
        "accent": "#EC4899",
    },
    {
        "id": "app-claude",
        "name": "Claude Desktop",
        "paths": ("/Applications/Claude.app",),
        "icon": "sparkles",
        "accent": "#F59E0B",
    },
    {
        "id": "app-opencode",
        "name": "OpenCode Desktop",
        "paths": ("/Applications/OpenCode.app",),
        "icon": "chevron.left.forwardslash.chevron.right",
        "accent": "#38BDF8",
    },
    {
        "id": "app-chatgpt",
        "name": "ChatGPT Desktop",
        "paths": ("/Applications/ChatGPT.app",),
        "icon": "bubble.left.and.bubble.right.fill",
        "accent": "#22C55E",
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


def _ai_running_snapshot():
    raw = sh("ps", "-eo", "comm=", timeout=3)
    lines = [l.strip() for l in raw.splitlines() if l.strip()]
    cli_basenames = {
        os.path.basename(l).lower()
        for l in lines
        if ".app/Contents/" not in l
    }
    all_basenames = {os.path.basename(l).lower() for l in lines}
    return lines, cli_basenames, all_basenames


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
            can_launch = True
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
                can_launch = True
            else:
                can_run_prompt = False
                can_update = False
                can_install = False
                can_launch = False
    elif aid == "gemini" and manager == "mise":
        update_hint = "mise upgrade gemini-cli"
    elif aid == "codex" and manager == "brew":
        update_hint = "brew upgrade codex"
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


def _ai_probe_app_entry(spec, raw_lines, all_basenames):
    existing = [cand for cand in spec["paths"] if os.path.isdir(cand)]
    found_path = None
    running = False
    for cand in existing:
        prefix = cand + "/Contents/MacOS/"
        if any(l.startswith(prefix) for l in raw_lines):
            found_path = cand
            running = True
            break
    if not found_path and existing:
        found_path = existing[0]
    version = None
    exec_name = None
    if found_path:
        plist_path = os.path.join(found_path, "Contents", "Info.plist")
        try:
            with open(plist_path, "rb") as f:
                pl = plistlib.load(f)
            version = str(pl.get("CFBundleShortVersionString") or pl.get("CFBundleVersion") or "") or None
            exec_name = str(pl.get("CFBundleExecutable") or "") or None
        except Exception:
            pass
    if found_path and not running and exec_name:
        running = exec_name.lower() in all_basenames
    return {
        "id": spec["id"],
        "name": spec["name"],
        "kind": "app",
        "installed": found_path is not None,
        "version": version,
        "path": found_path,
        "manager": "app" if found_path else None,
        "running": running,
        "canRunPrompt": False,
        "canUpdate": False,
        "canInstall": False,
        "canLaunch": True,
        "installHint": "",
        "updateHint": "",
        "icon": spec["icon"],
        "accent": spec["accent"],
    }


def cmd_ai_agents(p):
    raw_lines, cli_basenames, all_basenames = _ai_running_snapshot()
    agents = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=12) as pool:
        cli_futs = [pool.submit(_ai_probe_cli_entry, spec, cli_basenames) for spec in AI_CLI_CATALOG]
        for fut in cli_futs:
            agents.append(fut.result())
    for app_spec in AI_MAC_APP_CATALOG:
        agents.append(_ai_probe_app_entry(app_spec, raw_lines, all_basenames))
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


def _ai_find_mac_app(paths):
    for cand in paths:
        if os.path.isdir(cand):
            return cand
    return None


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
    app_spec = next((s for s in AI_MAC_APP_CATALOG if s["id"] == agent_id), None)
    if not cli_spec and not app_spec:
        return reply(False, error="Agente desconhecido: %s" % agent_id)

    if action == "launch":
        launch_map = {
            "app-t3": ("/Applications/T3 Code (Nightly).app", "/Applications/T3 Code Fork.app"),
            "t3": ("/Applications/T3 Code (Nightly).app", "/Applications/T3 Code Fork.app"),
            "antigravity": ("/Applications/T3 Code (Nightly).app", "/Applications/T3 Code Fork.app"),
            "app-claude": ("/Applications/Claude.app",),
            "claude": ("/Applications/Claude.app",),
            "app-opencode": ("/Applications/OpenCode.app",),
            "opencode": ("/Applications/OpenCode.app",),
            "app-chatgpt": ("/Applications/ChatGPT.app",),
        }
        candidates = launch_map.get(agent_id)
        if not candidates:
            return reply(False, error="Este agente não possui app desktop para abrir.")
        app_path = _ai_find_mac_app(candidates)
        if not app_path:
            return reply(False, error="Aplicativo não encontrado em /Applications.")
        code, out = _ai_run_argv(["open", "-a", app_path], timeout=15)
        app_label = os.path.basename(app_path).replace(".app", "")
        if code == 0:
            return reply(True, output=out or ("Abrindo %s..." % app_label))
        return reply(False, output=out, error=out or ("Falha ao abrir %s" % app_label))

    if action == "install":
        npm = _ai_which("npm")
        brew = _ai_which("brew")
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
        elif agent_id == "t3":
            if not brew:
                return reply(False, error="Homebrew não encontrado.")
            cmd = [brew, "install", "t3"]
        elif agent_id == "ollama":
            if not brew:
                return reply(False, error="Homebrew não encontrado.")
            cmd = [brew, "install", "ollama"]
        else:
            return reply(False, error="Instalação automática não suportada para %s." % agent_id)

        code, out = _ai_run_argv(cmd, timeout=240)
        new_ver = _ai_reread_version(agent_id) if code == 0 else None
        if code == 0:
            return reply(True, output=out or "Instalação concluída.", version=new_ver)
        return reply(False, output=out, error=out.splitlines()[-1] if out else ("Falha na instalação (exit %d)" % code))

    if action == "update":
        if not cli_spec:
            return reply(False, error="Atualização não suportada para aplicativos desktop.")
        binary = _ai_which(*cli_spec["bins"])
        manager = _ai_detect_manager(binary) if binary else None
        npm = _ai_which("npm")
        brew = _ai_which("brew")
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
            real = os.path.realpath(binary) if binary else ""
            if binary and ("/opt/homebrew" in binary or "/opt/homebrew" in real) and brew:
                code, out = _ai_run_argv([brew, "upgrade", "codex"], timeout=240)
            elif npm:
                code, out = _ai_run_argv([npm, "install", "-g", "@openai/codex@latest"], timeout=240)
            else:
                return reply(False, error="npm não encontrado no PATH.")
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
        elif agent_id == "t3":
            if not brew:
                return reply(False, error="Homebrew não encontrado.")
            code, out = _ai_run_argv([brew, "upgrade", "t3"], timeout=240)
        elif agent_id == "grok":
            if not npm:
                return reply(False, error="npm não encontrado no PATH.")
            code, out = _ai_run_argv([npm, "install", "-g", "@vibe-kit/grok-cli@latest"], timeout=240)
        elif agent_id == "ollama":
            if not brew:
                return reply(False, error="Homebrew não encontrado.")
            code, out = _ai_run_argv([brew, "upgrade", "ollama"], timeout=240)
        else:
            return reply(False, error="Atualização automática não suportada para %s." % agent_id)

        new_ver = _ai_reread_version(agent_id)
        if code == 0:
            return reply(True, output=out or "Atualização concluída.", version=new_ver)
        return reply(False, output=out, version=new_ver, error=out.splitlines()[-1] if out else ("Falha na atualização (exit %d)" % code))

    if action == "prompt":
        prompt = (p.get("prompt") or "").strip()
        if not prompt:
            return reply(False, error="Prompt vazio.")
        if not cli_spec or agent_id == "t3":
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


COMMANDS = {
    "probe": cmd_probe,
    "ls": cmd_ls,
    "unlock-screen": cmd_unlock_screen,
    "unlock-keyring": cmd_unlock_keyring,
    "sudo": cmd_sudo,
    "polkit": cmd_polkit,
    "detect": cmd_detect,
    "install-package": cmd_install_package,
    "setup": cmd_setup,
    "services": cmd_services,
    "service-action": cmd_service_action,
    "service-logs": cmd_service_logs,
    "containers": cmd_containers,
    "container-action": cmd_container_action,
    "container-detail": cmd_container_detail,
    "processes": cmd_processes,
    "process-kill": cmd_process_kill,
    "system": cmd_system,
    "system-action": cmd_system_action,
    "docker-inspect": cmd_docker_inspect,
    "docker-compose": cmd_docker_compose,
    "docker-remove": cmd_docker_remove,
    "docker-exec": cmd_docker_exec,
    "docker-images": cmd_docker_images,
    "docker-image-remove": cmd_docker_image_remove,
    "file-read": cmd_file_read,
    "file-write": cmd_file_write,
    "ports": cmd_ports,
    "ufw-action": cmd_ufw_action,
    "tailscale": cmd_tailscale,
    "tailscale-action": cmd_tailscale_action,
    "cloudflare": cmd_cloudflare,
    "cloudflare-action": cmd_cloudflare_action,
    "memory": cmd_memory,
    "hardware": cmd_hardware,
    "tool-install": cmd_tool_install,
    "memory-action": cmd_memory_action,
    "mem-tool": cmd_mem_tool,
    "packages": cmd_packages,
    "package-action": cmd_package_action,
    "cleanup-scan": cmd_cleanup_scan,
    "cleanup-run": cmd_cleanup_run,
    "ai-agents": cmd_ai_agents,
    "ai-agent-action": cmd_ai_agent_action,
}


def main():
    raw = globals().get("HOMELAB_PARAMS") or os.environ.get("HOMELAB_PARAMS")
    command = sys.argv[1] if len(sys.argv) > 1 else ""
    if command == "status":
        command = "probe"
    if command not in COMMANDS:
        print(json.dumps({"ok": False, "error": "unknown command: %s" % command}))
        return 2
    if command not in READ_ONLY_COMMANDS:
        clear_cache()
    params = {}
    if raw:
        try:
            params = json.loads(base64.b64decode(raw))
        except Exception:
            try:
                params = json.loads(raw)
            except Exception:
                params = {}
    try:
        print(json.dumps(COMMANDS[command](params)))
    except Exception as e:
        print(json.dumps({"ok": False, "error": "%s: %s" % (type(e).__name__, e)}))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
