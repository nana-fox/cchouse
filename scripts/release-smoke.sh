#!/usr/bin/env bash
# Launch the packaged App against fresh, private roots and attest the actual observations.
set -euo pipefail
umask 077
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
die() { echo "release-smoke: $*" >&2; exit 1; }
dmg="" receipt="" mounted=""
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
  local rc=$? mounts
  trap '' HUP INT TERM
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
  mounted="$work/volume"
  mkdir "$mounted"
  hdiutil attach "$dmg" -readonly -nobrowse -noautoopen -mountpoint "$mounted" -quiet
  app="$mounted/cchouse.app"
fi
pin="$(python3 -I "$ROOT/scripts/release-acceptance.py" runtime-pin "$app")"
python3 -I - "$app" "$work" "$pin" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

app, work = map(Path, sys.argv[1:3])
pin = json.loads(sys.argv[3])
manifest = json.loads((app / "Contents/Resources/runtime-manifest.json").read_bytes())
binary = (app / "Contents/MacOS/cchouse").resolve()

REFUSED_ROOTS = ("Application Support/cchouse", "cchouse-cli")
HEX64 = re.compile(r"^[a-f0-9]{64}$")

def resolve_dl_cache():
    raw = os.environ.get("CCH_RELEASE_DL_CACHE", "").strip()
    if raw in ("off", "none"):
        return None
    if raw:
        if any(bad in raw for bad in REFUSED_ROOTS):
            sys.exit("release-smoke: refusing CCH_RELEASE_DL_CACHE inside cchouse data directory")
        path = Path(raw)
        try:
            parent = path.parent.resolve(strict=True)
        except OSError:
            sys.exit("release-smoke: CCH_RELEASE_DL_CACHE parent directory does not exist")
        resolved = parent / path.name
        if any(bad in str(resolved) for bad in REFUSED_ROOTS):
            sys.exit("release-smoke: refusing CCH_RELEASE_DL_CACHE inside cchouse data directory")
        if path.is_symlink():
            sys.exit("release-smoke: CCH_RELEASE_DL_CACHE cannot be a symlink")
        if resolved.exists():
            st = resolved.lstat()
            if not resolved.is_dir() or resolved.is_symlink() or st.st_uid != os.getuid() or (st.st_mode & 0o077):
                sys.exit("release-smoke: unsafe CCH_RELEASE_DL_CACHE directory")
        else:
            os.makedirs(resolved, mode=0o700, exist_ok=True)
        return resolved

    gate_root = Path.home() / "Library" / "Caches" / "cchouse-gate"
    try:
        st = gate_root.lstat()
    except OSError:
        return None
    if not gate_root.is_dir() or gate_root.is_symlink() or st.st_uid != os.getuid() or (st.st_mode & 0o077):
        return None
    candidate = gate_root / "downloads"
    if candidate.exists():
        cst = candidate.lstat()
        if not candidate.is_dir() or candidate.is_symlink() or cst.st_uid != os.getuid() or (cst.st_mode & 0o077):
            return None
    return candidate

def safe_user_dir(path: Path) -> bool:
    if not path.exists():
        return False
    st = path.lstat()
    return path.is_dir() and not path.is_symlink() and st.st_uid == os.getuid() and not (st.st_mode & 0o077)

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

def await_launch(home, name, check, timeout):
    log = work / (name + ".log")
    with log.open("wb") as stream:
        env = dict(os.environ, CCHOUSE_HOME=str(home))
        env.pop("CCH_LAUNCHED_BY_CLI", None)
        process = subprocess.Popen([binary], env=env, stdout=stream, stderr=stream, start_new_session=True)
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
            if process.poll() is None:
                process.terminate()
            try:
                status = process.wait(25)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()
                sys.exit(f"release-smoke: {name} did not drain before exit")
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
dl_cache = resolve_dl_cache()
pinned_digests = collect_pinned_digests()
if dl_cache is not None:
    cache_sha256 = dl_cache / "sha256"
    if safe_user_dir(cache_sha256):
        dest_dir = home / "downloads" / "sha256"
        seeded = 0
        for entry in cache_sha256.iterdir():
            if entry.name not in pinned_digests or entry.is_symlink() or not entry.is_file():
                continue
            if digest(entry) != entry.name:
                continue
            if seeded == 0:
                os.makedirs(dest_dir, mode=0o700, exist_ok=True)
                os.chmod(home / "downloads", 0o700)
                os.chmod(dest_dir, 0o700)
            clone_or_copy(entry, dest_dir / entry.name)
            seeded += 1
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
    os.makedirs(dl_cache, mode=0o700, exist_ok=True)
    os.chmod(dl_cache, 0o700)
    cache_sha256 = dl_cache / "sha256"
    os.makedirs(cache_sha256, mode=0o700, exist_ok=True)
    os.chmod(cache_sha256, 0o700)
    if safe_user_dir(dl_cache) and safe_user_dir(cache_sha256):
        stored = 0
        for entry in (home / "downloads" / "sha256").iterdir():
            if entry.name not in pinned_digests or entry.is_symlink() or not entry.is_file():
                continue
            target = cache_sha256 / entry.name
            if target.exists() and not target.is_symlink() and target.is_file() and digest(target) == entry.name:
                continue
            if digest(entry) != entry.name:
                continue
            fd, tmp_name = tempfile.mkstemp(prefix=".tmp-", dir=str(cache_sha256))
            os.close(fd)
            tmp_path = Path(tmp_name)
            try:
                clone_or_copy(entry, tmp_path)
                os.replace(tmp_path, target)
                stored += 1
            finally:
                if tmp_path.exists():
                    tmp_path.unlink()
        if stored > 0:
            print(f"Cached {stored} verified download(s) for future releases", flush=True)
print("PASS empty-root setup produced verified layout 3 media and pinned Claude Code")
PY
if [ -n "$dmg" ]; then
  hdiutil detach "$mounted" -quiet || die 'could not detach candidate'
  mounted=""
  [ "$(sha256 "$dmg")" = "$digest" ] || die 'DMG changed during smoke'
  commit="$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["guestd_commit"])' <<<"$pin")"
  python3 -I "$ROOT/scripts/release-acceptance.py" smoke-receipt "$receipt" "$commit" "$digest" "$pin"
fi
