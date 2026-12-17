#!/usr/bin/env python3
"""Private workspace and secret handling for scripts/m1-gate.sh (run with `python3 -I`).

Node links never appear in argv, in a file this kit writes in plain text (except the product's own
0600 secrets/<id>.json in the throw-away CCHOUSE_HOME), or in any raw Xray log:

- links are read here, straight from $CCH_GATE_NODES (the path is not secret), or from stdin;
- nethelper and xray get them over stdin pipes only (`xray run -c stdin:`);
- Xray's raw output stays in this process's memory; only fixed category labels and nethelper's
  `xray-diagnostic` code leave it;
- extra sensitive values from the shell (exit IPs) arrive on fd 3 (`--fd3`), never as arguments.

Subcommands (all arguments are non-secret):
  nodes-summary                       → "exit+front" | "exit" | "none"
  xray-session BIN --node nodes|stdin --probe SPEC...   → one JSON line (see XraySession.run)
  tls-server PORT CERT KEY            → loopback TLS server that is not a REALITY server (N4 target)
  seed HOME ACCT SHARE [MODE]         → config.json (+ 0600 secrets/<acct>.json for fixed_node) in a temporary root
  control SOCK                        → one control.sock request (JSON on stdin) → response line
  public-ipv4 IP                      → exit 0 iff a public, non-reserved IPv4 literal
  scrub [--fd3]                       → stdin → stdout with every known secret redacted
  leak-scan PATH... [--exclude NAME] [--fd3] → exit 1 if any known secret appears under PATH,
                                        exit 2 if a PATH is missing / unreadable (scan failed)
"""
import ctypes
import fcntl
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import shutil
import socket
import ssl
import stat
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse as up

NODES_ENV = "CCH_GATE_NODES"
REFUSED_ROOTS = ("Application Support/cchouse", "cchouse-cli")


# ------------------------------------------------------------------ node links and secret parts
def read_nodes():
    """{"exit": link, "front": link|None, "expect_ip": str|None} or {} when not configured."""
    path = os.environ.get(NODES_ENV, "")
    if not path:
        return {}
    if any(r in path for r in REFUSED_ROOTS):
        sys.exit("m1-gate-kit: refusing to read nodes from a cchouse data directory or its backup")
    try:
        with open(path, encoding="utf-8") as f:
            lines = f.read().splitlines()
    except OSError:
        return {}
    out = {}
    for line in lines:
        for key in ("exit", "front", "expect_ip"):
            if line.startswith(key + "="):
                out[key] = line[len(key) + 1:].strip()
    if not out.get("exit"):
        return {}
    out.setdefault("front", None)
    return out


def secret_parts(link):
    """Whole link plus the parts worth scanning for (userinfo, password, uuid, pbk/sid, …)."""
    parts = {link}
    try:
        p = up.urlsplit(link)
        for v in (p.username, p.password):
            if v:
                parts.add(up.unquote(v))
        for k, v in up.parse_qsl(p.query):
            if k in ("pbk", "sid", "password", "uuid", "id", "pass", "user") and len(v) >= 4:
                parts.add(v)
        # vmess:// base64 JSON and friends: the opaque body is the secret.
        if p.netloc and "@" not in p.netloc and len(p.netloc) >= 16:
            parts.add(p.netloc)
    except ValueError:
        pass
    return {s for s in parts if len(s) >= 4}


def extra_from_fd3(args):
    """Only when the caller says so (`--fd3`): an inherited, unrelated fd 3 must never be read."""
    if "--fd3" not in args:
        return set()
    try:
        with os.fdopen(3, "rb") as f:
            return {l.strip().decode("utf-8", "replace") for l in f if len(l.strip()) >= 4}
    except OSError:
        scan_error("--fd3 given but fd 3 is not readable")


def known_secrets(extra=()):
    n = read_nodes()
    s = set(extra)
    for k in ("exit", "front"):
        if n.get(k):
            s |= secret_parts(n[k])
    return sorted(s, key=len, reverse=True)


# ------------------------------------------------------------------ xray categories (labels only)
CATEGORIES = [
    (("failed to parse", "failed to load config", "invalid config", "unknown field", "failed to build"), "配置被拒绝"),
    (("received real certificate", "processed invalid connection"), "REALITY 校验失败"),
    (("reality", "tls", "handshake", "certificate", "x509"), "TLS 握手失败"),
    (("authenticat", "invalid user", "unauthorized", "invalid username or password"), "认证失败"),
    (("connection refused", "i/o timeout", "timeout", "no route", "unreachable", "connection reset",
      "failed to dial", "eof"), "连接节点失败"),
    (("dns", "lookup"), "DNS 失败"),
]
ERROR_MARKERS = ("[error]", "error", "failed", "panic", "fatal")


def category(line):
    l = line.lower()
    cause = next((label for needles, label in CATEGORIES if any(n in l for n in needles)), None)
    if any(m in l for m in ERROR_MARKERS):
        return cause or "其他错误"
    if " started" in l:
        return "已启动"
    if "[warning]" in l:
        return cause or "警告"
    return None


def nethelper(bin_dir, cmd, payload, timeout=25):
    """(ok, stdout_json_or_None, error_code_or_None). payload goes over stdin only."""
    try:
        r = subprocess.run([os.path.join(bin_dir, "cch-nethelper"), cmd], input=payload,
                           capture_output=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return False, None, "gate_timeout"
    out = None
    try:
        out = json.loads(r.stdout.decode() or "null")
    except ValueError:
        pass
    code = None
    if r.returncode != 0:
        try:
            code = json.loads(r.stderr.decode().splitlines()[0]).get("error_code")
        except (ValueError, IndexError, AttributeError):
            code = "unclassified"
    return r.returncode == 0, out, code


def diagnostic(bin_dir, lines):
    ok, out, code = nethelper(bin_dir, "xray-diagnostic", "\n".join(lines).encode(), timeout=10)
    if isinstance(out, dict):
        return out.get("error_code")
    return code


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def wait_port(port, seconds):
    end = time.time() + seconds
    while time.time() < end:
        try:
            socket.create_connection(("127.0.0.1", port), 0.3).close()
            return True
        except OSError:
            time.sleep(0.1)
    return False


class XraySession:
    """nethelper xray-config (stdin) → xray run -c stdin: → probes → categories + diagnostic code.

    Output (one JSON line): {"start_ok", "start_code", "results": [{"probe", "ok", "code", "xray_code",
    "refined", "ip"}], "diag", "categories": {label: count}}. "refined" mirrors the app's
    NodeCheckReport.refine: an upstream_connect_failed with TLS/REALITY or auth evidence in Xray's
    fresh output becomes that code.
    """

    def __init__(self, bin_dir, exit_link, front_link):
        self.bin = bin_dir
        self.exit, self.front = exit_link, front_link
        self.port = free_port()
        self.user = "u" + secrets.token_hex(6)
        self.password = secrets.token_hex(16)
        self.lines = []
        self.lock = threading.Lock()
        self.proc = None

    def _reader(self):
        for raw in iter(self.proc.stdout.readline, b""):
            with self.lock:
                self.lines.append(raw.decode("utf-8", "replace").rstrip("\n"))

    def start(self):
        req = {"exit": self.exit, "front": self.front or None, "listen_port": self.port,
               "user": self.user, "pass": self.password}
        ok, cfg, code = nethelper(self.bin, "xray-config", json.dumps(req).encode(), timeout=15)
        if not ok or not isinstance(cfg, dict):
            return False, code or "invalid_config"
        # Same patch as XrayConfig.withDiagnosticsLogging: info to the pipe, no access/DNS log.
        cfg["log"] = {"loglevel": "info", "access": "none", "dnsLog": False}
        self.proc = subprocess.Popen([os.path.join(self.bin, "xray"), "run", "-c", "stdin:"],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.proc.stdin.write(json.dumps(cfg).encode())
        self.proc.stdin.close()
        cfg = None
        threading.Thread(target=self._reader, daemon=True).start()
        if not wait_port(self.port, 10):
            return False, "xray_start_failed"
        return True, None

    def probe(self, spec):
        cmd, _, variant = spec.partition(":")
        pw = self.password if variant != "badauth" else "wrong-" + self.password
        req = {"proxy": "127.0.0.1:%d" % self.port, "timeout_ms": 12000,
               "auth": {"username": self.user, "password": pw}}
        with self.lock:
            mark = len(self.lines)
        ok, out, code = nethelper(self.bin, cmd, json.dumps(req).encode())
        time.sleep(0.6)  # let Xray flush the failure for this connection
        with self.lock:
            fresh = self.lines[mark:]
        xcode = diagnostic(self.bin, fresh) if not ok else None
        refined = code
        if code == "upstream_connect_failed" and xcode in ("tls_handshake_failed", "proxy_auth_failed"):
            refined = xcode
        ip = out.get("ip") if ok and isinstance(out, dict) else None
        return {"probe": spec, "ok": ok, "code": code, "xray_code": xcode, "refined": refined, "ip": ip}

    def stop(self):
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(3)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()
        time.sleep(0.1)
        with self.lock:
            lines = list(self.lines)
            self.lines.clear()  # raw text is dropped here; nothing of it is returned
        counts = {}
        for l in lines:
            c = category(l)
            if c:
                counts[c] = counts.get(c, 0) + 1
        diag = diagnostic(self.bin, lines)
        return diag, counts


def cmd_xray_session(args):
    bin_dir = args[0]
    node_src, probes = None, []
    i = 1
    while i < len(args):
        if args[i] == "--node":
            node_src = args[i + 1]; i += 2
        elif args[i] == "--probe":
            probes.append(args[i + 1]); i += 2
        else:
            sys.exit("xray-session: unknown arg")
    if node_src == "nodes":
        n = read_nodes()
    elif node_src == "stdin":
        n = json.loads(sys.stdin.read() or "{}")
    else:
        sys.exit("xray-session: --node nodes|stdin")
    if not n.get("exit"):
        print(json.dumps({"start_ok": False, "start_code": "no_node", "results": [], "diag": None, "categories": {}}))
        return
    s = XraySession(bin_dir, n["exit"], n.get("front"))
    n = None
    try:
        started, code = s.start()
        results = [s.probe(p) for p in probes] if started else []
    finally:
        diag, counts = s.stop()
    print(json.dumps({"start_ok": started, "start_code": code, "results": results, "diag": diag,
                      "categories": counts}, ensure_ascii=False))


# ------------------------------------------------------------------ N4 target
def cmd_tls_server(args):
    port, cert, key = int(args[0]), args[1], args[2]
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(cert, key)
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", port))
    srv.listen(16)

    def handle(c):
        try:
            t = ctx.wrap_socket(c, server_side=True)
            t.settimeout(5)
            t.recv(1)
            t.close()
        except (OSError, ssl.SSLError):
            c.close()

    while True:
        c, _ = srv.accept()
        threading.Thread(target=handle, args=(c,), daemon=True).start()


# ------------------------------------------------------------------ L2 helpers
def cmd_seed(args):
    home, acct, share = args[:3]
    mode = args[3] if len(args) > 3 else "fixed_node"
    if mode not in ("fixed_node", "offline", "host_direct"):
        sys.exit("seed: unknown network mode")
    # stdin contains metadata emitted by the production Swift parser, never a proxy link.
    metadata = json.load(sys.stdin)
    root = "/home/claude/share"
    st = os.stat(share)
    mac = "02:" + ":".join("%02x" % b for b in secrets.token_bytes(5))
    import datetime
    cfg = {
        "id": acct, "display_name": "M1 gate " + mode, "mac_address": mac, "cpus": 2, "memory_mib": 2048,
        "network": {"mode": mode},
        "shared_folders": [{"id": "gate-share", "host_path": share,
                            "guest_mount": root + "/" + os.path.basename(share),
                            "read_only": False, "host_dev": st.st_dev, "host_ino": st.st_ino}],
        "clipboard_sync": True,
        "created_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    }
    cfg.update({key: metadata[key] for key in ("base_version", "base_disk_sha256")})
    disk_id = metadata.get("disk_id")
    if not isinstance(disk_id, str) or not disk_id.strip():
        sys.exit("seed: missing disk_id")
    cfg["base_disk_id"] = disk_id
    n = read_nodes() if mode == "fixed_node" else {}
    exit_link = n.get("exit") or "socks5://gate:gate@192.0.2.1:1080"  # unreachable placeholder
    front = n.get("front")
    if mode == "fixed_node":
        cfg["proxy"] = {"mode": "two_hop" if front else "single", "protocol": exit_link.split(":", 1)[0],
                        "endpoint_label": "gate", "keychain_ref": "cchouse.proxy." + acct}
    with open(os.path.join(home, "accounts", acct, "config.json"), "w") as f:
        json.dump(cfg, f)
    if mode != "fixed_node":
        return  # offline / host_direct accounts have no node and no secrets file
    path = os.path.join(home, "secrets", acct + ".json")
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump({"exit": exit_link, "front": front or None}, f)


def cmd_control(args):
    req = sys.stdin.read().strip().encode() + b"\n"
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(90)
    s.connect(args[0])
    expected_pid = os.environ.get("CCH_EXPECT_APP_PID")
    # Darwin sys/un.h: SOL_LOCAL = 0, LOCAL_PEERPID = 2.
    if expected_pid is not None and s.getsockopt(0, 2) != int(expected_pid):
        sys.exit("control.sock does not belong to the candidate App")
    s.sendall(req)
    buf = b""
    while not buf.endswith(b"\n"):
        chunk = s.recv(4096)
        if not chunk:
            break
        buf += chunk
    s.close()
    sys.stdout.write(buf.decode("utf-8", "replace").splitlines()[0] if buf else "{}")
    sys.stdout.write("\n")


def cmd_check_app(args):
    pid, path = args
    executable = ctypes.create_string_buffer(4096)
    if ctypes.CDLL("/usr/lib/libproc.dylib").proc_pidpath(int(pid), executable, len(executable)) <= 0:
        sys.exit(1)
    if os.path.realpath(os.fsdecode(executable.value)) != os.path.realpath(path):
        sys.exit(1)


def cmd_public_ipv4(args):
    try:
        a = ipaddress.IPv4Address(args[0])
    except (ValueError, IndexError):
        sys.exit(1)
    bad = (a.is_private or a.is_loopback or a.is_reserved or a.is_link_local or a.is_multicast
           or a.is_unspecified or a in ipaddress.ip_network("198.18.0.0/15")
           or a in ipaddress.ip_network("100.64.0.0/10"))
    sys.exit(1 if bad else 0)


# ------------------------------------------------------------------ scrub / leak scan
def cmd_scrub(args):
    sec = known_secrets(extra_from_fd3(args))
    for line in sys.stdin:
        for s in sec:
            line = line.replace(s, "«redacted»")
        sys.stdout.write(line)


def scan_error(why):
    """Exit 2: the scan itself failed (distinct from 1 = secret found); never reported as clean."""
    sys.stderr.write("leak-scan: " + why + "\n")
    sys.exit(2)


def cmd_leak_scan(args):
    excludes, paths = set(), []
    i = 0
    while i < len(args):
        if args[i] == "--exclude":
            excludes.add(args[i + 1]); i += 2
        elif args[i] == "--fd3":
            i += 1
        else:
            paths.append(args[i]); i += 1
    if not paths:
        scan_error("no path given")
    # A target that is missing or unreadable is a failed scan, never a clean one.
    for root in paths:
        if not os.path.exists(root) or not os.access(root, os.R_OK):
            scan_error("cannot read " + os.path.basename(root))
    sec = [s.encode() for s in known_secrets(extra_from_fd3(args))]
    hits = 0
    for root in paths:
        files = [root] if os.path.isfile(root) else []
        for d, dirs, names in os.walk(root):
            dirs[:] = [x for x in dirs if x not in excludes]
            files += [os.path.join(d, n) for n in names if n not in excludes]
        for f in files:
            if not os.path.isfile(f):
                continue  # sockets (run/control.sock), fifos, dangling links: no content to leak
            try:
                with open(f, "rb") as fh:
                    data = fh.read()
            except OSError:
                scan_error("cannot read " + os.path.basename(f))
            if any(s in data for s in sec):
                hits += 1
                print("leak: " + os.path.relpath(f, root if os.path.isdir(root) else os.path.dirname(root)))
    sys.exit(1 if hits else 0)


def cmd_write_result(args):
    report, digest, commit, levels, verdict, passes, fails, blocked, disk_id, base_version, base_disk, guestd_commit = args
    directory = os.path.dirname(report)
    with open(report, "rb") as stream:
        report_hash = hashlib.sha256(stream.read()).hexdigest()
    result = {
        "dmg_sha256": digest, "app_commit": commit, "levels": levels, "verdict": verdict,
        "passes": int(passes), "fails": int(fails), "blocked": int(blocked), "report_sha256": report_hash,
        "disk_id": disk_id, "base_version": base_version, "base_disk_sha256": base_disk, "guestd_commit": guestd_commit,
    }
    round_path = Path(directory) / "round.json"
    if round_path.exists() or round_path.is_symlink():
        if round_path.is_symlink():
            sys.exit("m1-gate: invalid evidence round")
        round_info = json.loads(round_path.read_bytes())
        identifier = round_info["round"]
        if (not re.fullmatch(r"[a-f0-9]{32}", identifier) or round_info["dmg_sha256"] != digest
                or round_info["app_commit"] != commit
                or (verdict == "PASS" and round_info["runtime"] != {
                    "disk_id": disk_id, "version": base_version, "guestd_commit": guestd_commit})):
            sys.exit("m1-gate: round does not match the candidate DMG and App commit")
        result["round"] = identifier
    # Publish a complete 0600 receipt without replacing another run's evidence.
    fd, temporary = tempfile.mkstemp(prefix=".m1-result.", dir=directory)
    try:
        with os.fdopen(fd, "w") as stream:
            json.dump(result, stream, indent=2)
            stream.write("\n")
        os.link(temporary, os.path.join(directory, "m1-result.json"))
    finally:
        os.unlink(temporary)


WORK_NAME = re.compile(r"cch-m1-gate\.[A-Za-z0-9]{6}")


def open_work(path):
    if not WORK_NAME.fullmatch(path.name):
        raise ValueError("invalid gate directory name")
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    info = os.fstat(fd)
    if info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700:
        os.close(fd)
        raise ValueError("gate directory is not private")
    return fd


def paths_under(root, names):
    return {name for name in names if name == str(root) or name.startswith(f"{root}/")}


def mounts_under(path):
    mounts = subprocess.check_output(["mount"], text=True, timeout=15)
    matches = re.findall(r"^.*? on (.*) \([^\n]*\)$", mounts, re.M)
    return paths_under(path, map(os.path.realpath, matches))


def detach_work_mounts(path):
    mounts = mounts_under(path)
    if not mounts:
        return
    info = plistlib.loads(subprocess.check_output(["hdiutil", "info", "-plist"], timeout=15))
    for image in info["images"]:
        locations = {os.path.realpath(entity["mount-point"]) for entity in image["system-entities"]
                     if "mount-point" in entity}
        # Detaching an image must never unmount its other volumes outside this work directory.
        if locations and locations <= mounts:
            subprocess.run(["hdiutil", "detach", max(locations, key=len), "-quiet"], check=True, timeout=30)
    if mounts_under(path):
        raise RuntimeError(f"could not detach all mounts under {path.name}")


def reap_workspaces(root, active):
    candidates = [path for path in root.glob("cch-m1-gate.*") if path != active]
    if not candidates:
        return
    # Covers children of older gates that predate the inherited lease, and orphaned apps
    # holding a control lock or an open VM disk. Do not write the process listing to logs.
    listing = subprocess.check_output(["lsof", "-wnP", "-Fn", "-u", str(os.getuid())],
                                      text=True, errors="replace", timeout=15)
    prefixes = (f"n{root}/cch-m1-gate.", "n/tmp/cch-m1-gate.")
    open_paths = {os.path.realpath(line[1:]) for line in listing.splitlines() if line.startswith(prefixes)}
    for path in candidates:
        if paths_under(path, open_paths):
            continue
        try:
            fd = open_work(path)
        except (OSError, ValueError):
            continue
        try:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                continue
            detach_work_mounts(path)
            if not os.path.samestat(path.lstat(), os.fstat(fd)):
                raise RuntimeError("gate directory changed during cleanup")
            shutil.rmtree(path)
        finally:
            os.close(fd)


def cmd_start_work(args):
    script, *levels = args
    root = Path("/tmp").resolve()
    work = None
    try:
        # Serialize just directory creation + lease acquisition so a peer never sweeps a
        # directory in the interval between mktemp and flock. Each live run retains its own lease.
        parent_fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
        try:
            fcntl.flock(parent_fd, fcntl.LOCK_EX)
            output = subprocess.check_output(["mktemp", "-d", "/tmp/cch-m1-gate.XXXXXX"],
                                             text=True, stderr=subprocess.DEVNULL, timeout=15).strip()
            path = Path(output)
            if path.parent not in (Path("/tmp"), root):
                raise ValueError("mktemp did not use /tmp")
            path = root / path.name
            fd = open_work(path)
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            work = path
        finally:
            os.close(parent_fd)
        reap_workspaces(root, work)
        os.set_inheritable(fd, True)
        env = dict(os.environ, CCH_M1_INTERNAL_WORK=str(work), CCH_M1_INTERNAL_LEASE=str(fd))
        os.execve("/bin/bash", ["bash", script, *levels], env)
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        if work is None:
            sys.exit("m1-gate: could not create a private /tmp/cch-m1-gate.* directory; aborting (nothing was deleted)")
        work.rmdir()
        sys.exit(f"m1-gate: could not clean orphaned work directories: {error}")



def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    cmd, args = sys.argv[1], sys.argv[2:]
    if cmd == "start-work":
        cmd_start_work(args)
    elif cmd == "check-work-lease":
        try:
            if not os.path.samestat(os.lstat(args[0]), os.fstat(int(args[1]))):
                sys.exit(1)
        except (OSError, ValueError):
            sys.exit(1)
    elif cmd == "nodes-summary":
        n = read_nodes()
        print("none" if not n else ("exit+front" if n.get("front") else "exit"))
    elif cmd == "nodes-expect-ip":
        print(read_nodes().get("expect_ip") or "")
    elif cmd == "xray-session":
        cmd_xray_session(args)
    elif cmd == "tls-server":
        cmd_tls_server(args)
    elif cmd == "seed":
        cmd_seed(args)
    elif cmd == "control":
        cmd_control(args)
    elif cmd == "check-app":
        cmd_check_app(args)
    elif cmd == "public-ipv4":
        cmd_public_ipv4(args)
    elif cmd == "scrub":
        cmd_scrub(args)
    elif cmd == "leak-scan":
        cmd_leak_scan(args)
    elif cmd == "write-result":
        cmd_write_result(args)
    else:
        sys.exit("unknown subcommand")


if __name__ == "__main__":
    main()
