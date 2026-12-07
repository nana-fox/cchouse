#!/usr/bin/env bash
# Launch the packaged App against fresh, private roots and attest the actual observations.
set -euo pipefail
umask 077
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
die() { echo "release-smoke: $*" >&2; exit 1; }
dmg="" receipt="" mounted="" py_pid=""
case "$#" in
  1) app="$1" ;;
  4) [ "$1" = --dmg ] && [ "$3" = --receipt ] ||
       die 'expected --dmg IMAGE --receipt FILE'
     dmg="$2"; receipt="$4" ;;
  *) die 'usage: release-smoke.sh MOUNTED_APP | --dmg IMAGE --receipt FILE' ;;
esac
work="$(mktemp -d /tmp/cch-release-smoke.XXXXXX)"
work="$(cd "$work" && pwd -P)"
cleanup() {
  local rc=$? mounts deadline
  trap '' HUP INT TERM
  if [ -n "$py_pid" ] && kill -0 "$py_pid" 2>/dev/null; then
    kill -TERM "$py_pid" 2>/dev/null || true
    deadline=$((SECONDS + 8))
    while kill -0 "$py_pid" 2>/dev/null && [ "$SECONDS" -lt "$deadline" ]; do
      sleep 0.2
    done
    if kill -0 "$py_pid" 2>/dev/null; then
      kill -KILL "$py_pid" 2>/dev/null || true
    fi
    wait "$py_pid" 2>/dev/null || true
    py_pid=""
  fi
  if [ -n "$mounted" ] && ! hdiutil detach "$mounted" -quiet; then
    mounts="$(mount)" || die 'could not inspect mounts; retained scratch'
    [[ "$mounts" != *" on $mounted ("* ]] || die 'could not detach DMG; retained scratch'
  fi
  rm -rf -- "$work" || rc=1
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

sha256() { shasum -a 256 <"$1" | awk '{print $1}'; }
if [ -n "$dmg" ]; then
  digest="$(sha256 "$dmg")"
  smoke_dmg="$work/$(basename "$dmg")"
  cp -c "$dmg" "$smoke_dmg" 2>/dev/null || cp "$dmg" "$smoke_dmg"
  chmod a-w "$smoke_dmg"
  [ "$(sha256 "$smoke_dmg")" = "$digest" ] || die 'DMG changed during smoke'
  mounted="$work/volume"
  mkdir "$mounted"
  hdiutil attach "$smoke_dmg" -readonly -nobrowse -noautoopen -mountpoint "$mounted" -quiet
  app="$mounted/cchouse.app"
fi
pin="$(python3 -I "$ROOT/scripts/release-acceptance.py" runtime-pin "$app")"
python3 -I - "$app" "$work" "$pin" <<'PY' &
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time

app, work = map(Path, sys.argv[1:3])
pin = json.loads(sys.argv[3])
manifest = json.loads((app / "Contents/Resources/runtime-manifest.json").read_bytes())
binary = (app / "Contents/MacOS/cchouse").resolve()

REFUSED_ROOTS = ("application support/cchouse", "cchouse-cli")
HEX64 = re.compile(r"^[a-f0-9]{64}$")
cancelled = False
cancel_code = 0
cancel_at = None
in_drain = False
active_process = None


def handle_signal(signum, _frame):
    global cancelled, cancel_code, cancel_at
    if not cancelled:
        cancelled = True
        cancel_code = 128 + signum
        cancel_at = time.monotonic()
    if in_drain:
        proc = active_process
        if proc is not None and proc.poll() is None:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
        return
    sys.exit(cancel_code)


signal.signal(signal.SIGTERM, handle_signal)
signal.signal(signal.SIGINT, handle_signal)


def strict_user_dir(path: Path) -> bool:
    try:
        st = os.lstat(path)
    except OSError:
        return False
    return (
        stat.S_ISDIR(st.st_mode)
        and not stat.S_ISLNK(st.st_mode)
        and st.st_uid == os.getuid()
        and stat.S_IMODE(st.st_mode) == 0o700
    )


def ensure_strict_dir(path: Path) -> bool:
    if os.path.lexists(path):
        return strict_user_dir(path)
    try:
        os.mkdir(path, 0o700)
    except FileExistsError:
        return strict_user_dir(path)
    except OSError:
        return False
    return strict_user_dir(path)


def dir_identity(path: Path):
    try:
        st = os.stat(path)
        return (st.st_dev, st.st_ino)
    except OSError:
        return None


def has_data_root_markers(anc: Path) -> bool:
    if (
        os.path.lexists(anc / "layout-version")
        or os.path.lexists(anc / "front.env")
        or os.path.lexists(anc / "instance.env")
        or (anc / "accounts").is_dir()
        or (anc / "secrets").is_dir()
        or (anc / "base" / "manifest.json").is_file()
    ):
        return True
    try:
        st = os.lstat(anc)
        if not stat.S_ISDIR(st.st_mode) or stat.S_ISLNK(st.st_mode) or st.st_uid != os.getuid():
            return False
        with os.scandir(anc) as it:
            for entry in it:
                try:
                    if not entry.is_symlink() and entry.is_dir(follow_symlinks=False):
                        if os.path.lexists(Path(entry.path) / "instance.env"):
                            return True
                except OSError:
                    continue
    except OSError:
        return False
    return False


def is_protected_data_root(resolved: Path) -> bool:
    work_res = work.resolve(strict=False)
    skip_paths = {Path("/"), Path.home().resolve(strict=False), work_res, *work_res.parents}
    skip_lowers = {str(p).lower().rstrip("/") or "/" for p in skip_paths}
    skip_inodes = set()
    for p in skip_paths:
        ident = dir_identity(p)
        if ident is not None:
            skip_inodes.add(ident)
    protected_roots = [
        (Path.home() / "Library" / "Application Support" / "cchouse").resolve(strict=False),
        (Path.home() / "Library" / "Application Support" / "cchouse-dev").resolve(strict=False),
    ]
    for env_key in ("CCH_RELEASE_CALLER_HOME", "CCHOUSE_HOME"):
        val = os.environ.get(env_key, "").strip()
        if not val:
            continue
        p = Path(val).resolve(strict=False)
        p_ident = dir_identity(p)
        if env_key == "CCHOUSE_HOME" and (p == work_res or work_res in p.parents):
            continue
        if env_key == "CCHOUSE_HOME" and p_ident is not None and p_ident == dir_identity(work_res):
            continue
        protected_roots.append(p)
    protected_lowers = {str(p).lower().rstrip("/") for p in protected_roots}
    protected_inodes = set()
    for p in protected_roots:
        ident = dir_identity(p)
        if ident is not None:
            protected_inodes.add(ident)
    target = resolved.resolve(strict=False)
    for anc in (target, *target.parents):
        anc_low = str(anc).lower().rstrip("/") or "/"
        if any(bad in anc_low for bad in REFUSED_ROOTS):
            return True
        if any(anc_low == r or anc_low.startswith(r + "/") for r in protected_lowers):
            return True
        anc_ident = dir_identity(anc)
        if anc_ident is not None and anc_ident in protected_inodes:
            return True
        if anc_low in skip_lowers or (anc_ident is not None and anc_ident in skip_inodes):
            continue
        if has_data_root_markers(anc):
            return True
    return False


def resolve_dl_cache():
    raw = os.environ.get("CCH_RELEASE_DL_CACHE", "").strip()
    if raw in ("off", "none"):
        return None, False, None
    if raw:
        if any(bad in raw.lower() for bad in REFUSED_ROOTS):
            sys.exit("release-smoke: refusing CCH_RELEASE_DL_CACHE inside cchouse data directory")
        path = Path(raw)
        if os.path.lexists(path) and path.is_symlink():
            sys.exit("release-smoke: CCH_RELEASE_DL_CACHE cannot be a symlink")
        try:
            parent = path.parent.resolve(strict=True)
        except OSError:
            sys.exit("release-smoke: CCH_RELEASE_DL_CACHE parent directory does not exist")
        resolved = parent / path.name
        if is_protected_data_root(resolved) or is_protected_data_root(resolved / "sha256"):
            sys.exit("release-smoke: refusing CCH_RELEASE_DL_CACHE inside cchouse data directory")
        if os.path.lexists(resolved) and not strict_user_dir(resolved):
            sys.exit("release-smoke: unsafe CCH_RELEASE_DL_CACHE directory")
        sha_dir = resolved / "sha256"
        if os.path.lexists(sha_dir) and not strict_user_dir(sha_dir):
            sys.exit("release-smoke: unsafe CCH_RELEASE_DL_CACHE directory")
        return resolved, True, None

    caches_dir = Path.home() / "Library" / "Caches"
    if not caches_dir.exists() or caches_dir.is_symlink() or not caches_dir.is_dir():
        return None, False, None
    try:
        if caches_dir.lstat().st_uid != os.getuid():
            return None, False, None
    except OSError:
        return None, False, None
    gate_root = caches_dir / "cchouse-gate"
    candidate = gate_root / "downloads"
    sha_dir = candidate / "sha256"
    for p in (gate_root, candidate, sha_dir):
        if os.path.lexists(p) and not strict_user_dir(p):
            return None, False, None
    if is_protected_data_root(candidate) or is_protected_data_root(sha_dir):
        return None, False, None
    return candidate, False, gate_root

def clone_or_copy(src: Path, dst: Path):
    if subprocess.run(["cp", "-c", str(src), str(dst)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode != 0:
        shutil.copyfile(src, dst)
    os.chmod(dst, 0o600)

def collect_pinned_digests() -> set[str]:
    candidates = [manifest.get("debian_image", {}).get("sha256")]
    for pkg in manifest.get("deb_packages", []):
        if isinstance(pkg, dict):
            candidates.append(pkg.get("sha256"))
    claude_cfg = manifest.get("claude_code", {})
    candidates.extend([claude_cfg.get("zst_sha256"), claude_cfg.get("raw_sha256")])
    return {item for item in candidates if isinstance(item, str) and HEX64.fullmatch(item)}

def pgroup_alive(pgid: int) -> bool:
    try:
        os.killpg(pgid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False
    try:
        res = subprocess.run(["ps", "-o", "state=", "-g", str(pgid)], capture_output=True, text=True, timeout=2)
    except (OSError, subprocess.SubprocessError):
        return True
    if res.returncode != 0:
        return True
    states = [line.strip() for line in res.stdout.splitlines() if line.strip()]
    if not states:
        return True
    return any(not s.startswith("Z") for s in states)

def await_launch(home, name, check, timeout):
    global active_process, in_drain
    log = work / (name + ".log")
    with log.open("wb") as stream:
        env = dict(os.environ, CCHOUSE_HOME=str(home))
        env.pop("CCH_LAUNCHED_BY_CLI", None)
        process = subprocess.Popen([binary], env=env, stdout=stream, stderr=stream, start_new_session=True)
        active_process = process
        try:
            deadline = time.monotonic() + timeout
            while not check(log):
                if name == "fresh":
                    for line in log.read_text(errors="replace").splitlines():
                        if "cchouse: runtime preparation failed:" in line:
                            sys.exit(line.partition("cchouse: ")[2])
                if process.poll() is not None or time.monotonic() >= deadline:
                    sys.exit(f"release-smoke: {name} did not reach its expected state")
                time.sleep(0.25)
        finally:
            in_drain = True
            try:
                try:
                    os.killpg(process.pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
                drain_deadline = time.monotonic() + 25.0
                while process.poll() is None or pgroup_alive(process.pid):
                    effective = drain_deadline
                    if cancelled:
                        effective = min(drain_deadline, (cancel_at or time.monotonic()) + 5.0)
                    if time.monotonic() >= effective:
                        try:
                            os.killpg(process.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                        if process.poll() is None:
                            process.wait()
                        kill_deadline = time.monotonic() + 2.0
                        while pgroup_alive(process.pid) and time.monotonic() < kill_deadline:
                            time.sleep(0.05)
                        if not cancelled:
                            sys.exit(f"release-smoke: {name} did not drain before exit")
                        break
                    time.sleep(0.1)
                status = process.returncode if process.poll() is not None else process.wait()
                if not cancelled and pgroup_alive(process.pid):
                    sys.exit(f"release-smoke: {name} child processes survived drain")
            finally:
                active_process = None
                in_drain = False
            if cancelled:
                sys.exit(cancel_code)
            if name == "fresh" and status != 0:
                sys.exit(f"release-smoke: fresh App exited with status {status}")

def digest(path):
    checksum = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            checksum.update(block)
    return checksum.hexdigest()

old = work / "old"
old.mkdir()
marker, sentinel = old / "layout-version", old / "sentinel"
marker.write_bytes(b"2\n")
sentinel.write_bytes(b"preserve me\n")
before = {p.name: (p.stat().st_ino, p.stat().st_mtime_ns, p.read_bytes()) for p in old.iterdir()}
await_launch(old, "old", lambda log: "refusing data root" in log.read_text(errors="replace"), 30)
after = {p.name: (p.stat().st_ino, p.stat().st_mtime_ns, p.read_bytes()) for p in old.iterdir()}
if after != before:
    sys.exit("release-smoke: layout 2 data changed")
print("PASS layout-version=2 refused with original files intact", flush=True)

home = work / "fresh"
home.mkdir()
dl_cache, cache_explicit, gate_root = resolve_dl_cache()
pinned_digests = collect_pinned_digests()
seeded = 0
if dl_cache is not None and not is_protected_data_root(dl_cache) and not is_protected_data_root(dl_cache / "sha256"):
    cache_sha256 = dl_cache / "sha256"
    if strict_user_dir(dl_cache) and strict_user_dir(cache_sha256):
        dest_dir = home / "downloads" / "sha256"
        for entry in cache_sha256.iterdir():
            if entry.name not in pinned_digests or entry.is_symlink():
                continue
            try:
                est = os.lstat(entry)
            except OSError:
                continue
            if not stat.S_ISREG(est.st_mode):
                continue
            fd, staged_name = tempfile.mkstemp(prefix=".seed-", dir=str(work))
            os.close(fd)
            staged = Path(staged_name)
            try:
                clone_or_copy(entry, staged)
                if digest(staged) != entry.name:
                    continue
                if seeded == 0:
                    os.makedirs(dest_dir, mode=0o700, exist_ok=True)
                os.chmod(staged, 0o600)
                os.replace(staged, dest_dir / entry.name)
                seeded += 1
            finally:
                if os.path.lexists(staged):
                    staged.unlink()
        if seeded > 0:
            layout_file = home / "layout-version"
            layout_file.write_bytes(b"3\n")
            os.chmod(layout_file, 0o600)
            print(f"Seeded {seeded} verified download(s) from cache", flush=True)
await_launch(home, "fresh", lambda _: (home / "claude-bin/current").is_file() and (home / "base/manifest.json").is_file(), 1800)
base = home / "base"
local = json.loads((base / "manifest.json").read_bytes())
claude = manifest["claude_code"]
version = (home / "claude-bin/current").read_text().strip()
if (home / "layout-version").read_text().strip() != "3" or local["disk_id"] != pin["disk_id"] or local["version"] != pin["version"]:
    sys.exit("release-smoke: fresh layout or system disk identity disagrees with the signed manifest")
if (digest(base / "debian13-arm64.raw") != local["disk"]["sha256"]
        or digest(base / "debian13-arm64.efi") != local["efi"]["sha256"]
        or version != claude["version"]
        or digest(home / "claude-bin/versions" / version / "claude") != claude["raw_sha256"]):
    sys.exit("release-smoke: fresh system disk or Claude Code hash disagrees with its pin")
if list((home / "run").glob("base-staging-*")):
    sys.exit("release-smoke: provisioner staging survived shutdown")
if dl_cache is not None and (home / "downloads" / "sha256").is_dir():
    cache_sha256 = dl_cache / "sha256"
    if is_protected_data_root(dl_cache) or is_protected_data_root(cache_sha256):
        if cache_explicit:
            sys.exit("release-smoke: refusing CCH_RELEASE_DL_CACHE inside cchouse data directory")
    else:
        dirs_ok = True
        if gate_root is not None:
            dirs_ok = ensure_strict_dir(gate_root)
        if dirs_ok:
            dirs_ok = ensure_strict_dir(dl_cache) and ensure_strict_dir(cache_sha256)
        if not dirs_ok:
            if cache_explicit:
                sys.exit("release-smoke: unsafe CCH_RELEASE_DL_CACHE directory")
        else:
            stored = 0
            for entry in (home / "downloads" / "sha256").iterdir():
                if entry.name not in pinned_digests or entry.is_symlink():
                    continue
                try:
                    est = os.lstat(entry)
                except OSError:
                    continue
                if not stat.S_ISREG(est.st_mode):
                    continue
                target = cache_sha256 / entry.name
                if os.path.lexists(target):
                    if target.is_symlink():
                        continue
                    try:
                        tst = os.lstat(target)
                    except OSError:
                        continue
                    if stat.S_ISREG(tst.st_mode) and digest(target) == entry.name:
                        continue
                    if not stat.S_ISREG(tst.st_mode):
                        continue
                fd, tmp_name = tempfile.mkstemp(prefix=".tmp-", dir=str(cache_sha256))
                os.close(fd)
                tmp_path = Path(tmp_name)
                try:
                    clone_or_copy(entry, tmp_path)
                    if digest(tmp_path) != entry.name:
                        continue
                    os.chmod(tmp_path, 0o600)
                    os.replace(tmp_path, target)
                    stored += 1
                finally:
                    if os.path.lexists(tmp_path):
                        tmp_path.unlink()
            if stored > 0:
                print(f"Cached {stored} verified download(s) for future releases", flush=True)
if seeded > 0:
    print("PASS cache-seeded setup produced verified layout 3 media and pinned Claude Code")
else:
    print("PASS empty-root setup produced verified layout 3 media and pinned Claude Code")
PY
py_pid=$!
py_rc=0
wait "$py_pid" || py_rc=$?
py_pid=""
[ "$py_rc" -eq 0 ] || exit "$py_rc"
if [ -n "$dmg" ]; then
  hdiutil detach "$mounted" -quiet || die 'could not detach candidate'
  mounted=""
  [ "$(sha256 "$dmg")" = "$digest" ] || die 'DMG changed during smoke'
  commit="$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["guestd_commit"])' <<<"$pin")"
  python3 -I "$ROOT/scripts/release-acceptance.py" smoke-receipt "$receipt" "$commit" "$digest" "$pin"
fi
