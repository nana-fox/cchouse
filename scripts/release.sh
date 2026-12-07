#!/usr/bin/env bash
# The only cchouse App release entry point.
set -euo pipefail
umask 077
started=$SECONDS
started_at="$(date -u +%FT%TZ)"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
caller_cchouse_home="${CCHOUSE_HOME:-}"
die() { echo "release: $*" >&2; exit 1; }
usage() {
  echo 'usage: release.sh VERSION [--dry-run | --publish] [--out NEW_DIR]'
  echo '       release.sh VERSION [--resume | --abort] --out EXISTING_DIR'
  echo '       [--tier heavy | --tier light --reason REASON] [--run-tests]'
  echo '       [--m1-nodes FILE] [--evidence-timeout SECONDS (default 3600)]'
  echo '       --publish requires --wait-for-m1 --m1-evidence PRIVATE_DIR --notes-file FILE'
}

[ "$#" -gt 0 ] || { usage >&2; exit 2; }
case "$1" in -h|--help) usage; exit 0 ;; esac
version="${1#v}"; shift
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9][A-Za-z0-9.-]*)?$ ]] || die "invalid version: $version"
tag="v$version"
mode="" out="" evidence="" notes="" m1_nodes="" wait_for_m1=no evidence_timeout=3600 requested_tier=""
tier_reason="" run_tests=no
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run|--publish|--resume|--abort)
      [ -z "$mode" ] || die 'select one release mode'
      mode="$1"; shift ;;
    --out|--m1-evidence|--notes-file|--m1-nodes)
      [ "$#" -ge 2 ] && [ -n "$2" ] || die "$1 requires a path"
      case "$1" in
        --out) out="$2" ;;
        --m1-evidence) evidence="$2" ;;
        --notes-file) notes="$2" ;;
        --m1-nodes) m1_nodes="$2" ;;
      esac
      shift 2 ;;
    --wait-for-m1) wait_for_m1=yes; shift ;;
    --evidence-timeout)
      [ "$#" -ge 2 ] && [[ "$2" =~ ^[1-9][0-9]{0,5}$ ]] || die '--evidence-timeout requires positive seconds'
      evidence_timeout="$2"; shift 2 ;;
    --tier)
      [ "$#" -ge 2 ] && { [ "$2" = heavy ] || [ "$2" = light ]; } || die '--tier accepts heavy or light'
      requested_tier="$2"; shift 2 ;;
    --reason)
      [ "$#" -ge 2 ] && LC_ALL=C grep -q '[^[:space:]]' <<<"$2" &&
        [[ "$2" != *$'\n'* && "$2" != *$'\r'* ]] || die '--reason requires a non-empty single line'
      tier_reason="$2"; shift 2 ;;
    --run-tests) run_tests=yes; shift ;;
    *) die "unknown option: $1" ;;
  esac
done
mode="${mode:---dry-run}"
if [ "$requested_tier" = light ]; then
  [ -n "$tier_reason" ] || die '--tier light requires --reason'
else
  [ -z "$tier_reason" ] || die '--reason requires --tier light'
fi
recovery=no publish=yes
case "$mode" in
  --dry-run) publish=no ;;
  --resume|--abort) recovery=yes ;;
esac
case "$out" in ''|/*) ;; *) out="$PWD/$out" ;; esac
case "$evidence" in ''|/*) ;; *) evidence="$PWD/$evidence" ;; esac
case "$notes" in ''|/*) ;; *) notes="$PWD/$notes" ;; esac
case "$m1_nodes" in ''|/*) ;; *) m1_nodes="$PWD/$m1_nodes" ;; esac

cd "$ROOT"
. "$ROOT/scripts/dmg-package.sh"
repo=nana-fox/cchouse
ref="refs/tags/$tag"
promotion_ref=refs/notes/cchouse-latest-lock
gh_release() { gh release "$@" --repo "github.com/$repo"; }
remote_tag() { git ls-remote --exit-code --tags --refs origin "$ref"; }
sha256() { shasum -a 256 <"$1" | awk '{print $1}'; }
plist() { /usr/libexec/PlistBuddy -c "Print :$2" "$1"; }
commit="$(git rev-parse --verify HEAD)"
[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die 'expected a full Git commit SHA'
verify_ci() {
  local main run run_id sha branch event status conclusion extra
  git fetch --no-tags origin +refs/heads/main:refs/remotes/origin/main || die 'unable to fetch origin/main'
  main="$(git rev-parse --verify refs/remotes/origin/main)" || die 'unable to resolve origin/main'
  [ "$commit" = "$main" ] || die 'candidate must equal origin/main'
  run="$(gh run list --repo "github.com/$repo" --workflow ci.yml --branch main --event push --commit "$commit" --limit 1 \
    --json databaseId,headSha,headBranch,event,status,conclusion \
    --jq '.[] | [.databaseId, .headSha, .headBranch, .event, .status, (.conclusion // "")] | join(" ")')" ||
    die 'unable to query CI push run'
  [[ "$run" != *$'\n'* ]] || die 'ambiguous CI push run'
  read -r run_id sha branch event status conclusion extra <<<"$run"
  [[ "$run_id" =~ ^[1-9][0-9]*$ ]] && [ "$sha" = "$commit" ] && [ "$branch" = main ] &&
    [ "$event" = push ] && [ -z "$extra" ] || die 'no matching ci.yml push run on main'
  [ "$status" = completed ] || die 'CI run has not completed'
  [ "$conclusion" = success ] || die 'CI conclusion is not success'
  printf '%s\n' "$run_id"
}
verify_latest_version() {
  [ "$make_latest" = true ] || return 0
  local latest
  latest="$(gh api --hostname github.com "repos/$repo/releases/latest" --jq .tag_name)" ||
    die 'unable to determine current Latest release'
  [[ "$latest" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'invalid current Latest release tag'
  python3 -I -c 'import sys; sys.exit(tuple(map(int, sys.argv[1].split("."))) <= tuple(map(int, sys.argv[2].split("."))))' \
    "$version" "${latest#v}" || die 'candidate version must be strictly newer than current Latest'
}
verify_release_checkout() {
  local status head
  status="$(git status --porcelain)" || die 'unable to check worktree status'
  head="$(git rev-parse --verify HEAD)" || die 'unable to check HEAD'
  [ -z "$status" ] || die 'git worktree is dirty; commit all changes before releasing'
  [ "$head" = "$commit" ] || die 'HEAD changed during the release'
}
verify_release_checkout
source_plist="$ROOT/app/Resources/Info.plist"
[ "$(plist "$source_plist" CFBundleIdentifier)" = "$release_bundle_id" ] || die "Info.plist bundle identifier must be $release_bundle_id"

identity=- profile="" suffix=-dev ci_run="" make_latest=true
prerelease=()
if [[ "$version" = *-* ]]; then prerelease=(--prerelease); make_latest=false; fi
private_dir() {
  [ -n "$1" ] && [ -d "$1" ] && [ ! -L "$1" ] && [ "$(stat -f '%Lp:%u' "$1")" = "700:$(id -u)" ]
}
validate_m1_nodes() {
  python3 -I - "$1" "$2" <<'PY'
import hashlib
import ipaddress
import os
from pathlib import Path
import stat
import sys
import urllib.parse

raw, caller_home = sys.argv[1:3]
REFUSED_ROOTS = ("Application Support/cchouse", "cchouse-cli")
ALLOWED_SCHEMES = {"vless", "vmess", "trojan", "ss", "socks5", "socks5h", "socks", "http", "https", "hysteria2", "hy2", "tuic"}
if any(bad in raw for bad in REFUSED_ROOTS):
    sys.exit("release: --m1-nodes cannot point inside a cchouse data directory")
path = Path(raw)
if os.path.islink(path):
    sys.exit("release: --m1-nodes cannot be a symlink")
try:
    parent = path.parent.resolve(strict=True)
except OSError:
    sys.exit("release: --m1-nodes must be a private (0600) regular file")
resolved = parent / path.name
protected = [
    (Path.home() / "Library" / "Application Support" / "cchouse").resolve(strict=False),
    (Path.home() / "Library" / "Application Support" / "cchouse-dev").resolve(strict=False),
]
if caller_home.strip():
    protected.append(Path(caller_home.strip()).resolve(strict=False))
skip = {Path("/"), Path.home().resolve(strict=False)}
for anc in (resolved, *resolved.parents):
    if any(bad in str(anc) for bad in REFUSED_ROOTS):
        sys.exit("release: --m1-nodes cannot point inside a cchouse data directory")
    if any(anc == root or root in anc.parents for root in protected):
        sys.exit("release: --m1-nodes cannot point inside a cchouse data directory")
    if anc in skip:
        continue
    if (
        os.path.lexists(anc / "layout-version")
        or (anc / "accounts").is_dir()
        or (anc / "secrets").is_dir()
        or (anc / "base" / "manifest.json").is_file()
    ):
        sys.exit("release: --m1-nodes cannot point inside a cchouse data directory")

try:
    fd = os.open(resolved, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
except OSError:
    sys.exit("release: --m1-nodes must be a private (0600) regular file")

try:
    st = os.fstat(fd)
    if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() or stat.S_IMODE(st.st_mode) != 0o600:
        sys.exit("release: --m1-nodes must be a private (0600) regular file")
    with os.fdopen(fd, "rb") as stream:
        fd = -1
        raw_bytes = stream.read(65537)
finally:
    if fd >= 0:
        os.close(fd)

if len(raw_bytes) > 65536:
    sys.exit("release: --m1-nodes has invalid format")
try:
    text = raw_bytes.decode("utf-8")
except UnicodeDecodeError:
    sys.exit("release: --m1-nodes has invalid format")

def valid_proxy_uri(uri: str) -> bool:
    if any(ch.isspace() or ord(ch) < 32 or ord(ch) == 127 for ch in uri):
        return False
    try:
        parsed_uri = urllib.parse.urlsplit(uri)
    except ValueError:
        return False
    scheme = parsed_uri.scheme.lower()
    if scheme not in ALLOWED_SCHEMES or not parsed_uri.netloc:
        return False
    if scheme == "vmess" and "@" not in parsed_uri.netloc and len(parsed_uri.netloc) >= 8:
        return True
    try:
        host = parsed_uri.hostname
        port = parsed_uri.port
    except ValueError:
        return False
    return bool(host) and port is not None and 1 <= port <= 65535

def valid_public_ipv4(val: str) -> bool:
    try:
        addr = ipaddress.IPv4Address(val)
    except ValueError:
        return False
    return not (
        addr.is_private
        or addr.is_loopback
        or addr.is_reserved
        or addr.is_link_local
        or addr.is_multicast
        or addr.is_unspecified
        or addr in ipaddress.ip_network("198.18.0.0/15")
        or addr in ipaddress.ip_network("100.64.0.0/10")
    )

seen = set()
parsed = {}
for line in text.splitlines():
    stripped = line.strip()
    if not stripped or stripped.startswith("#"):
        continue
    key, sep, val = line.partition("=")
    key = key.strip()
    val = val.strip()
    if not sep or key not in ("exit", "front", "expect_ip") or key in seen:
        sys.exit("release: --m1-nodes has invalid format")
    seen.add(key)
    if key in ("exit", "front") and val and not valid_proxy_uri(val):
        sys.exit("release: --m1-nodes has invalid format")
    if key == "expect_ip" and val and not valid_public_ipv4(val):
        sys.exit("release: --m1-nodes has invalid format")
    parsed[key] = val

if not parsed.get("exit"):
    sys.exit("release: --m1-nodes has invalid format")

digest = hashlib.sha256(raw_bytes).hexdigest()
print(f"{st.st_dev}:{st.st_ino}:{digest}")
PY
}
if [ "$mode" = --publish ]; then
  [ "$wait_for_m1" = yes ] || die '--publish requires --wait-for-m1'
  [ -n "$notes" ] || die '--publish requires --notes-file'
  private_dir "$evidence" ||
    die '--publish requires a private M1 evidence directory (mktemp -d)'
  [ -z "${CCH_ALLOW_ADHOC+x}" ] || die 'CCH_ALLOW_ADHOC is forbidden for releases'
  identity="${CODESIGN_IDENTITY:-}" profile="${NOTARY_PROFILE:-}"
  check_signing_identity "$identity"
  [ -n "$profile" ] || die 'NOTARY_PROFILE is required'
  m1_nodes_fp=""
  if [ -n "$m1_nodes" ]; then
    m1_nodes_fp="$(validate_m1_nodes "$m1_nodes" "$caller_cchouse_home")"
  fi
else
  [ -z "$evidence$notes$requested_tier$m1_nodes" ] && [ "$wait_for_m1" = no ] ||
    { [ "$mode" = --dry-run ] && [ -z "$evidence$m1_nodes" ] && [ "$wait_for_m1" = no ]; } ||
    die 'resume, abort and dry-run do not accept publish-only M1 options'
  [ "$recovery" = no ] || [ "$run_tests" = no ] || die '--run-tests requires a new build'
fi
if [ "$publish" = yes ]; then
  suffix=""
  command -v gh >/dev/null || die 'gh is required for publishing'
  host=github.com
  for remote in "$(git remote get-url --all origin)" "$(git remote get-url --push --all origin)"; do
    case "${remote%.git}" in
      "https://github.com/$repo"|"git@$host:$repo"|"ssh://git@$host/$repo") ;;
      *) die "origin must point to github.com/$repo" ;;
    esac
  done
fi
if [ "$mode" = --publish ]; then
  if git show-ref --verify --quiet "$ref"; then
    die "local tag already exists: $tag"
  else
    [ "$?" -eq 1 ] || die "unable to check local tags for $tag"
  fi
  if remote_tag >/dev/null; then
    die "remote tag already exists: $tag"
  else
    [ "$?" -eq 2 ] || die "unable to check remote tags for $tag"
  fi
fi

if [ -n "$notes" ] && { [ ! -f "$notes" ] || ! LC_ALL=C grep -q '[^[:space:]]' "$notes"; }; then
  die '--notes-file must be a non-empty text file'
fi
out="${out:-$ROOT/app/build/releases/$tag$suffix}"
out="${out%/}"
mkdir -p "$(dirname "$out")"
out="$(cd "$(dirname "$out")" && pwd -P)/$(basename "$out")"
lock=""
if [ "$recovery" = yes ]; then
  private_dir "$out" || die 'resume and abort require the original private output directory'
else
  [ ! -e "$out" ] && [ ! -L "$out" ] || die "output directory already exists: $out"
fi
if [ "$publish" = no ]; then
  lock="$out.lock"
  mkdir "$lock" || die 'another release is using the output directory'
fi
work="" build_work="" mnt="" tag_oid="" tag_attempted=no release_attempted=no promoted=no placed=no
locked_promotion=no checkpoint_ready=no host_pid="" guest_pid="" smoke_pid="" l2_pid=""
start_pgroup() {
  exec python3 -I -c 'import os, sys
try:
    os.setsid()
except OSError:
    pass
os.execvp(sys.argv[1], sys.argv[1:])' "$@"
}
terminate_pgroups() {
  local grace="$1" pids=() p
  shift
  for p in "$@"; do
    [ -n "$p" ] && pids+=("$p")
  done
  [ "${#pids[@]}" -gt 0 ] || return 0
  python3 -I - "$grace" "${pids[@]}" <<'PY' || true
import os
import signal
import subprocess
import sys
import time

grace = float(sys.argv[1])
pids = []
for raw in sys.argv[2:]:
    try:
        pids.append(int(raw))
    except ValueError:
        pass

def send_one(pid, sig):
    try:
        os.killpg(pid, sig)
        return
    except OSError:
        pass
    try:
        os.kill(pid, sig)
    except OSError:
        pass

def alive(pid):
    pg_ok = False
    try:
        os.killpg(pid, 0)
        pg_ok = True
    except ProcessLookupError:
        pass
    except PermissionError:
        return True
    except OSError:
        pass
    if pg_ok:
        st = subprocess.run(["ps", "-o", "state=", "-g", str(pid)], capture_output=True, text=True).stdout.splitlines()
        if any(line.strip() and not line.strip().startswith("Z") for line in st):
            return True
    try:
        os.kill(pid, 0)
        st = subprocess.run(["ps", "-o", "state=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
        return bool(st) and not st.startswith("Z")
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False

for pid in pids:
    send_one(pid, signal.SIGTERM)
deadline = time.monotonic() + grace
while time.monotonic() < deadline and any(alive(pid) for pid in pids):
    time.sleep(0.2)
for pid in pids:
    if alive(pid):
        send_one(pid, signal.SIGKILL)
PY
  for p in "${pids[@]}"; do
    wait "$p" 2>/dev/null || true
  done
}
pid_finished() {
  local st
  st="$(ps -o state= -p "$1" 2>/dev/null)" || return 0
  [ -z "$st" ] || [[ "$st" == Z* ]]
}
wait_pair() {
  local grace_a="$1" grace_b="$2" pid_a="$3" pid_b="$4"
  local alive_a=1 alive_b=1
  pair_rc_a=0 pair_rc_b=0
  pair_terminated_a=0 pair_terminated_b=0
  while [ "$alive_a" -eq 1 ] || [ "$alive_b" -eq 1 ]; do
    if [ "$alive_a" -eq 1 ] && pid_finished "$pid_a"; then
      wait "$pid_a" || pair_rc_a=$?
      alive_a=0
      if [ "$pair_rc_a" -ne 0 ] && [ "$alive_b" -eq 1 ]; then
        terminate_pgroups "$grace_b" "$pid_b"
        pair_terminated_b=1
        alive_b=0
        break
      fi
    fi
    if [ "$alive_b" -eq 1 ] && pid_finished "$pid_b"; then
      wait "$pid_b" || pair_rc_b=$?
      alive_b=0
      if [ "$pair_rc_b" -ne 0 ] && [ "$alive_a" -eq 1 ]; then
        terminate_pgroups "$grace_a" "$pid_a"
        pair_terminated_a=1
        alive_a=0
        break
      fi
    fi
    if [ "$alive_a" -eq 1 ] || [ "$alive_b" -eq 1 ]; then
      sleep 0.1
    fi
  done
}
release_log="" phase=preflight phase_start=$started phase_times=""
lock_candidate() {
  # Bash keeps the directory descriptor open after the Python child takes the lease.
  exec 9<"$out"
  python3 -I -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)' ||
    die 'another release is using the output directory'
  placed=yes
}
finish_phase() {
  local elapsed=$((SECONDS - phase_start))
  printf '%s END %s %ss\n' "$(date -u +%FT%TZ)" "$phase" "$elapsed" >>"$release_log" || return 1
  phase_times="${phase_times:+$phase_times, }$phase ${elapsed}s"
}
begin_phase() {
  finish_phase
  phase="$1" phase_start=$SECONDS
  printf '%s START %s\n' "$(date -u +%FT%TZ)" "$phase" >>"$release_log"
}
classify_release() {
  local args=(--head "$commit")
  if [ -n "$requested_tier" ]; then args+=(--tier "$requested_tier"); fi
  if [ -n "$tier_reason" ]; then args+=("--reason=$tier_reason"); fi
  bash "$ROOT/scripts/release-tier.sh" "${args[@]}"
}
verify_tier_baseline() {
  [ "$(classify_release)" = "$classification" ] || die 'public release baseline changed during acceptance'
}
# Filter the GitHub response by tag with gh's jq. The marker lets rollback identify the draft it owns
# even if the create request succeeded remotely and its response never arrived.
release_rows() {
  gh api --hostname github.com --paginate "repos/$repo/releases?per_page=100" \
    --jq ".[] | select(.tag_name == \"$tag\") | [.id, .draft, ((.body // \"\") | contains(\"$marker\"))] | @tsv"
}
release_asset_names() {
  gh api --hostname github.com "repos/$repo/releases/$1/assets" --jq '.[].name'
}
verify_asset_set() {
  local listed
  listed="$(release_asset_names "$1")" || return 1
  [ "$(LC_ALL=C sort <<<"$listed")" = "$(printf '%s\n' "$name" SHA256SUMS | LC_ALL=C sort)" ]
}
verify_published_assets() {
  local listed expected
  listed="$(gh api --hostname github.com "repos/$repo/releases/$1/assets" --jq '.[] | [.name, .digest, .state] | @tsv')" ||
    return 1
  expected="$(printf '%s\tsha256:%s\tuploaded\n' "$name" "$digest" SHA256SUMS "$(sha256 "$out/SHA256SUMS")" |
    LC_ALL=C sort)" || return 1
  [ "$(LC_ALL=C sort <<<"$listed")" = "$expected" ]
}
remote_promotion_lock() { git ls-remote --exit-code --refs origin "$promotion_ref"; }
unlock_promotion() {
  local remote rc
  if remote="$(remote_promotion_lock)"; then
    if [ "$remote" = "$tag_oid"$'\t'"$promotion_ref" ]; then
      git push --no-follow-tags --force-with-lease="$promotion_ref:$tag_oid" origin ":$promotion_ref" || return 1
    fi
  else
    rc=$?
    [ "$rc" -eq 2 ] || return 1
  fi
}
rollback() {
  local row id draft owned remote rc local_oid asset item
  if remote="$(remote_tag)"; then
    [ -n "$tag_oid" ] && [ "$remote" = "$tag_oid"$'\t'"$ref" ] || return 1
  else
    rc=$?
    [ "$rc" -eq 2 ] || return 1
    remote=""
  fi
  if [ "$release_attempted" = yes ]; then
    row="$(release_rows)" || return 1
    if [ -n "$row" ]; then
      [[ "$row" != *$'\n'* ]] || return 1
      IFS=$'\t' read -r id draft owned <<<"$row"
      [[ "$id" =~ ^[0-9]+$ && "$owned" = true && -n "$remote" ]] || return 1
      asset="$(release_asset_names "$id")" || return 1
      while IFS= read -r item; do
        case "$item" in ''|"$name"|SHA256SUMS) ;; *) return 1 ;; esac
      done <<<"$asset"
      if [ "$draft" = false ]; then
        verify_published_assets "$id" || return 1
        echo "release: verified $tag is already public" >&2
        promoted=yes
        return 0
      fi
      [ "$draft" = true ] || return 1
      gh api --hostname github.com --method DELETE "repos/$repo/releases/$id" || return 1
    fi
  fi
  if [ -n "$remote" ]; then
    git push --no-follow-tags --force-with-lease="$ref:$tag_oid" origin ":$ref" || return 1
  fi
  local_oid="$(git rev-parse --verify "$ref" 2>/dev/null)" || local_oid=""
  if [ -n "$local_oid" ]; then
    [ "$local_oid" = "$tag_oid" ] || return 1
    git update-ref -d "$ref" "$tag_oid" || return 1
  fi
}

cleanup() {
  local status=$? mounts term_grace=6
  trap '' HUP INT TERM
  if [ -n "$l2_pid" ]; then term_grace=30
  elif [ -n "$smoke_pid" ]; then term_grace=10
  fi
  terminate_pgroups "$term_grace" "$host_pid" "$guest_pid" "$smoke_pid" "$l2_pid"
  host_pid="" guest_pid="" smoke_pid="" l2_pid=""
  if [ "$tag_attempted" = yes ] && [ -z "$tag_oid" ]; then
    # The tag command may have succeeded before an interrupt or a lost response.
    if [ "$(git for-each-ref --format='%(contents)' "$ref")" = "$tag_message" ]; then
      tag_oid="$(git rev-parse --verify "$ref")" || status=1
    fi
  fi
  if [ -n "$tag_oid" ] && [ "$promoted" = no ]; then
    if ! rollback; then
      echo "release: rollback could not finish; check draft marker $marker and tag object $tag_oid for $tag before retrying" >&2
      status=1
    fi
  fi
  if [ "$locked_promotion" = yes ] && ! unlock_promotion; then
    echo "release: Latest lock retained for $tag; run --resume or --abort" >&2
    status=1
  fi
  if [ -n "$mnt" ]; then
    if hdiutil detach "$mnt" -quiet; then
      mnt=""
    elif mounts="$(mount)" && [[ "$mounts" != *" on $mnt ("* && "$mounts" != *" on /private$mnt ("* ]]; then
      mnt=""
    else
      echo "release: could not detach $mnt" >&2
      status=1
    fi
  fi
  if [ -z "$mnt" ] && [ -n "$work" ]; then rm -rf -- "$work" || status=1; fi
  if [ -z "$mnt" ] && [ -n "$build_work" ]; then rm -rf -- "$build_work" || status=1; fi
  if [ -n "$release_log" ]; then
    finish_phase || status=1
    local elapsed=$((SECONDS - started))
    printf '%s TOTAL %ss (%s) status=%s\n' "$(date -u +%FT%TZ)" "$elapsed" "$phase_times" "$status" >>"$release_log" || status=1
    if [ "$placed" = yes ]; then
      if [ -e "$out/release.log" ]; then
        if cat "$release_log" >>"$out/release.log"; then rm -f -- "$release_log"; release_log="$out/release.log"; else status=1; fi
      elif mv "$release_log" "$out/release.log"; then release_log="$out/release.log"
      else status=1; fi
    fi
    echo "Release log: $release_log"
  fi
  if [ "$status" -ne 0 ] && [ "$checkpoint_ready" = yes ] && [ "$promoted" = no ]; then
    printf 'Candidate retained. Resume with: %q %q --resume --out %q\n' "$ROOT/scripts/release.sh" "$tag" "$out" >&2
  fi
  if [ -n "$lock" ]; then rmdir "$lock" || status=1; fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

release_log="$(mktemp "$out.release.XXXXXX")"
printf '%s START %s (%s %s)\n' "$started_at" "$phase" "$tag" "$mode" >"$release_log"
name="cchouse-$tag-arm64$suffix.dmg"
work="$(mktemp -d "$(dirname "$out")/cch-release.XXXXXX")"
if [ "$recovery" = yes ]; then
  artifacts="$out"
  lock_candidate
  state="$out/release-state"
  [ -f "$state" ] && [ ! -L "$state" ] || die 'output has no verified candidate to resume'
  {
    IFS= read -r saved_tag
    IFS= read -r saved_commit
    IFS= read -r digest
    IFS= read -r marker
    IFS= read -r classification
    IFS= read -r requested_tier
    IFS= read -r rust_version
    IFS= read -r cargo_pin
    IFS= read -r evidence
    IFS= read -r tier_reason || tier_reason=""
  } <"$state"
  [ "$saved_tag" = "$tag" ] && [ "$saved_commit" = "$commit" ] || die 'checkpoint requires its original version and commit'
  [[ "$digest" =~ ^[a-f0-9]{64}$ && "$marker" =~ ^cchouse-release-cch-release\.[a-zA-Z0-9]{6}-$commit$ ]] ||
    die 'invalid release checkpoint'
  [ ! -e "$out/release-aborted" ] || die 'this release has already been aborted'
  checkpoint_ready=yes
else
  classification="$(classify_release)"
  marker="cchouse-release-$(basename "$work")-$commit"
  artifacts="$work/candidate"
fi
tier="$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["tier"])' <<<"$classification")"
case "$tier" in heavy|light) ;; *) die 'invalid release tier' ;; esac
if [ "$tier" = light ] && [ -n "$m1_nodes" ]; then
  die '--m1-nodes is only valid for heavy releases'
fi
printf 'Release tier %s\n' "$classification" | tee -a "$release_log"
tag_message="$(printf 'cchouse %s\n\n%s' "$tag" "$marker")"
if [ "$recovery" = yes ]; then
  if [ -f "$out/tag-oid" ]; then tag_oid="$(cat "$out/tag-oid")"; fi
  if git show-ref --verify --quiet "$ref"; then
    local_oid="$(git rev-parse --verify "$ref")"
    [ "$(git for-each-ref --format='%(contents)' "$ref")" = "$tag_message" ] &&
      { [ -z "$tag_oid" ] || [ "$tag_oid" = "$local_oid" ]; } || die 'local tag does not belong to this candidate'
    tag_oid="$local_oid"
  else
    [ "$?" -eq 1 ] || die 'unable to check local tag'
  fi
  if [ -n "$tag_oid" ]; then [[ "$tag_oid" =~ ^[a-f0-9]{40}$ ]] || die 'invalid saved tag object ID'; fi
  release_attempted=yes
  if ! rollback; then
    # Leave all remaining state for a later explicit retry.
    tag_oid=""
    die 'unable to reconcile the saved tag, draft and uploaded assets'
  fi
  if [ -n "$tag_oid" ]; then
    unlock_promotion || die 'unable to release this candidate’s Latest lock'
    rm -f -- "$out/tag-oid"
  fi
  tag_oid="" release_attempted=no
  if [ "$promoted" = yes ]; then exit 0; fi
  if [ "$mode" = --abort ]; then
    touch "$out/release-aborted"
    echo "Cleaned remote state for $tag. Private candidate kept in $out."
    exit 0
  fi
  draft_notes="$work/release-notes.md"
  cp "$out/release-notes.md" "$draft_notes"
fi
if [ "$tier" = heavy ]; then
  [ "$(plist "$source_plist" CFBundleShortVersionString)" = "$version" ] || die "Info.plist version must be $version"
fi
if [ "$publish" = yes ]; then
  ci_run="$(verify_ci)"
  verify_latest_version
  if [ "$recovery" = yes ]; then verify_tier_baseline; fi
fi
bash "$ROOT/scripts/privacy-audit.sh" || die 'worktree privacy audit failed'


if [ "$recovery" = no ]; then
  draft_notes="$work/release-notes.md"
  if [ -n "$notes" ]; then
    cp "$notes" "$draft_notes"
    LC_ALL=C grep -q '[^[:space:]]' "$draft_notes" || die '--notes-file must be a non-empty text file'
    bash "$ROOT/scripts/privacy-audit.sh" --text "$draft_notes" || die 'release notes privacy audit failed'
    printf '\n\n<!-- %s -->\n' "$marker" >>"$draft_notes"
  fi
  if [ "$publish" = yes ]; then
    mkdir "$out" || die 'another release is using the output directory'
    lock_candidate
    artifacts="$out"
    cp "$draft_notes" "$out/release-notes.md"
  else
    mkdir "$artifacts"
  fi
fi
if [ "$publish" = yes ]; then
  grep -Fxq "<!-- $marker -->" "$draft_notes" || die 'release notes do not match the saved release'
fi
dmg="$artifacts/$name"
build_work="$(mktemp -d /tmp/cch-release-build.XXXXXX)"

if [ "$recovery" = no ]; then
  begin_phase rust-preflight
  command -v rustup >/dev/null || die 'rustup is required'
  rustup target list --installed | grep -Fxq aarch64-unknown-linux-musl ||
    die 'install the aarch64-unknown-linux-musl target in the active Rust toolchain'
  rust_sysroot="$(rustc --print sysroot)"
  rust_host="$(rustc -vV | awk '/^host: / {print $2}')"
  [ -x "$rust_sysroot/lib/rustlib/$rust_host/bin/rust-lld" ] ||
    die 'rust-lld is missing from the active Rust toolchain'
  begin_phase rust-build
  echo '== Clean Rust build'
  rust_target="$build_work/target"
  marker_file="$build_work/rust-build-start"
  touch "$marker_file"
  encoded_flags="$(printf '%s\037%s\037%s\037%s' '-Dwarnings' "--remap-path-prefix=$HOME=/home" "--remap-path-prefix=$ROOT=/src" "--remap-path-prefix=$build_work=/release")"
  export CARGO_PROFILE_RELEASE_STRIP=none
  export RUSTC="$(command -v rustc)"
  rust_version="$("$RUSTC" --version)"
  cargo_pin="$(sha256 "$ROOT/rust/Cargo.lock")"
  guest_flags="$(printf '%s\037%s\037%s\037%s\037%s\037%s' '-Dwarnings' '-Clinker=rust-lld' \
    "--remap-path-prefix=$HOME=/build" "--remap-path-prefix=$ROOT=/src" \
    "--remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}/registry=/deps" "--remap-path-prefix=$build_work=/release")"
  guest_log="$build_work/guest-rust.log"
  host_log="$build_work/host-rust.log"
  start_pgroup env CCH_GUESTD_BUILD="$commit" CARGO_ENCODED_RUSTFLAGS="$guest_flags" \
    cargo build --manifest-path "$ROOT/rust/Cargo.toml" --locked --release --target aarch64-unknown-linux-musl \
      --target-dir "$rust_target/linux" --package cch-guestd --bins >"$guest_log" 2>&1 &
  guest_pid=$!
  start_pgroup env CARGO_ENCODED_RUSTFLAGS="$encoded_flags" \
    cargo build --manifest-path "$ROOT/rust/Cargo.toml" --locked --release --target aarch64-apple-darwin \
      --target-dir "$rust_target/host" --package cch-gateway --package cch-nethelper --lib --bins >"$host_log" 2>&1 &
  host_pid=$!
  wait_pair 6 6 "$host_pid" "$guest_pid"
  host_pid="" guest_pid=""
  host_rc="$pair_rc_a"
  guest_rc="$pair_rc_b"
  if [ -s "$host_log" ]; then cat "$host_log"; fi
  if [ -s "$guest_log" ]; then cat "$guest_log"; fi
  if [ "$pair_terminated_a" -eq 1 ] && [ "$guest_rc" -ne 0 ]; then exit "$guest_rc"; fi
  [ "$host_rc" -eq 0 ] || exit "$host_rc"
  [ "$guest_rc" -eq 0 ] || exit "$guest_rc"
  export CCH_GATEWAY_LIB_DIR="$rust_target/host/aarch64-apple-darwin/release"
  export CCH_GUESTD_DIR="$rust_target/linux/aarch64-unknown-linux-musl/release"
  export CCH_RELEASE_BUILD_MARKER="$marker_file"
  export CCH_NETHELPER="$CCH_GATEWAY_LIB_DIR/cch-nethelper"
  export CCHOUSE_HOME="$build_work/test-home"

  if [ "$run_tests" = yes ] || [ "$mode" = --dry-run ] || [ -z "$ci_run" ]; then
    begin_phase tests
    echo '== Tests and privacy audit'
    bash "$ROOT/scripts/release-test-stage.sh"
  else
    begin_phase clean
    printf 'Skipping duplicate tests after successful main push CI %s for %s\n' "$ci_run" "$commit" | tee -a "$release_log"
    swift package --package-path app clean
    swift package --package-path cli clean
  fi
  begin_phase app-build
  echo "== Fresh App build ($version)"
  build_version=""
  if [ "$tier" = light ]; then build_version="$version"; fi
  CCH_RELEASE_VERSION="$build_version" bash "$ROOT/app/scripts/build-app.sh" --release

  begin_phase package
  echo '== Assemble and verify candidate DMG'
  package_dmg "$ROOT/app/build/cchouse.app" "$dmg" "$work/payload" "$identity" "$profile" verify_release_checkout |
    tee -a "$release_log"
  digest="$(sha256 "$dmg")"
  chmod a-w "$dmg"
fi
begin_phase image-check
# The review sees the bytes produced after signing and, for publish, stapling.
[ -f "$dmg" ] && [ ! -L "$dmg" ] && [ "$(sha256 "$dmg")" = "$digest" ] ||
  die 'candidate DMG changed during acceptance'
# Disk Arbitration can refuse mountpoints on external volumes even when the DMG is readable there.
mountpoint="$build_work/mount"
mkdir "$mountpoint"
mnt="$mountpoint"
hdiutil attach "$dmg" -readonly -nobrowse -noautoopen -mountpoint "$mnt" -quiet ||
  die 'could not mount the candidate DMG read-only'
bundled_app="$mnt/cchouse.app"
dmg_plist="$bundled_app/Contents/Info.plist"
[ "$(plist "$dmg_plist" CFBundleShortVersionString)" = "$version" ] || die 'DMG contains a stale App version'
[ "$(plist "$dmg_plist" CCHGitCommit)" = "$commit" ] || die 'DMG App commit does not match HEAD'
[ "$(plist "$dmg_plist" CFBundleIdentifier)" = "$release_bundle_id" ] || die 'DMG App bundle identifier does not match'
codesign --verify --deep --strict "$bundled_app"
bash "$ROOT/scripts/privacy-audit.sh" --bundle "$bundled_app" || die 'DMG App privacy audit failed'
if [ "$publish" = yes ]; then
  codesign --verify -R="$release_requirement" "$bundled_app"
  codesign --verify -R="$release_requirement" "$dmg"
  xcrun stapler validate "$dmg"
  spctl --assess --type open --context context:primary-signature "$dmg"
  bash "$ROOT/scripts/privacy-audit.sh" --text "$draft_notes" || die 'release notes privacy audit failed'
fi
cp "$dmg_plist" "$work/bundle.plist"
cp "$bundled_app/Contents/Resources/runtime-manifest.json" "$work/runtime-manifest.json"
python3 -I "$ROOT/scripts/release-acceptance.py" runtime-pin "$bundled_app" >/dev/null
hdiutil detach "$mnt" -quiet
mnt=""

if [ "$recovery" = no ]; then
  if [ "$publish" = yes ]; then
    if [ "$tier" = heavy ]; then
      evidence="$(mktemp -d "$evidence/cch-proof.XXXXXX")"
      [[ "$evidence" != *$'\n'* ]] || die 'evidence path must be a single line'
      python3 -I "$ROOT/scripts/release-acceptance.py" new-round "$out/round.json" "$commit" "$digest" \
        "$work/runtime-manifest.json" "$work/bundle.plist"
      cp "$out/round.json" "$evidence/round.json"
    else
      evidence=""
    fi
  fi
  printf 'Candidate %s\nSHA-256 %s\n' "$dmg" "$digest"
  if [ "$publish" = yes ] && [ "$tier" = heavy ]; then
    printf 'Evidence dir %s\n' "$evidence"
  fi
  begin_phase runtime-smoke
  start_pgroup env CCH_RELEASE_CALLER_HOME="$caller_cchouse_home" bash "$ROOT/scripts/release-smoke.sh" --dmg "$dmg" \
    --receipt "$artifacts/release-smoke.json" >"$artifacts/release-smoke.log" 2>&1 &
  smoke_pid=$!
  if [ "$publish" = yes ] && [ "$tier" = heavy ] && [ -n "$m1_nodes" ]; then
    [ "$(validate_m1_nodes "$m1_nodes" "$caller_cchouse_home")" = "$m1_nodes_fp" ] ||
      die '--m1-nodes changed before L2'
    start_pgroup env CCH_GATE_DMG="$dmg" CCH_GATE_NODES="$m1_nodes" CCH_GATE_REPORT_DIR="$evidence" \
      bash "$ROOT/scripts/m1-gate.sh" L2 >"$work/m1-gate-run.log" 2>&1 &
    l2_pid=$!
    wait_pair 10 30 "$smoke_pid" "$l2_pid"
    smoke_pid="" l2_pid=""
    smoke_rc="$pair_rc_a"
    l2_rc="$pair_rc_b"
  else
    smoke_rc=0
    wait "$smoke_pid" || smoke_rc=$?
    smoke_pid=""
    l2_rc=0
  fi
  if [ -s "$artifacts/release-smoke.log" ]; then cat "$artifacts/release-smoke.log"; fi
  if [ -s "$work/m1-gate-run.log" ]; then cat "$work/m1-gate-run.log"; fi
  if [ "${pair_terminated_a:-0}" -eq 1 ] && [ "$l2_rc" -ne 0 ]; then
    die 'automatic M1 L2 gate failed'
  fi
  [ "$smoke_rc" -eq 0 ] || exit "$smoke_rc"
  [ "$l2_rc" -eq 0 ] || die 'automatic M1 L2 gate failed'
  if [ "$publish" = yes ] && [ "$tier" = heavy ] && [ -n "$m1_nodes" ]; then
    [ "$(validate_m1_nodes "$m1_nodes" "$caller_cchouse_home")" = "$m1_nodes_fp" ] ||
      die '--m1-nodes changed during L2'
  fi
  if [ "$publish" = yes ]; then
    printf '%s\n' "$tag" "$commit" "$digest" "$marker" "$classification" "$requested_tier" \
      "$rust_version" "$cargo_pin" "$evidence" "$tier_reason" >"$work/release-state"
    mv "$work/release-state" "$out/release-state"
    checkpoint_ready=yes
  fi
else
  printf 'Candidate %s\nSHA-256 %s\n' "$dmg" "$digest"
fi
acceptance=(--tier "$tier" --smoke-dir "$artifacts")
if [ -n "$tier_reason" ]; then acceptance+=("--tier-reason=$tier_reason"); fi
if [ "$publish" = yes ]; then
  acceptance+=(--team "$release_team_id" --ci-run "$ci_run" --wait-timeout "$evidence_timeout")
fi
if [ "$tier" = heavy ] && [ "$publish" = yes ]; then
  acceptance+=(--evidence "$evidence" \
    --round-file "$out/round.json" --report-out "$work/m1-gate.md")
fi
begin_phase acceptance
if [ "$publish" = yes ] && [ "$tier" = heavy ]; then
  printf 'Waiting for heavy evidence in %s (timeout %ss).\n' "$evidence" "$evidence_timeout" >&2
fi
[ "$(sha256 "$dmg")" = "$digest" ] || die 'candidate DMG changed during acceptance'
python3 -I "$ROOT/scripts/release-acceptance.py" --plist "$work/bundle.plist" --runtime-manifest "$work/runtime-manifest.json" --commit "$commit" \
  --dmg "$name" --digest "$digest" --rust "$rust_version" --cargo-lock "$cargo_pin" \
  "${acceptance[@]}" >"$work/release-acceptance.json"
[ "$(sha256 "$dmg")" = "$digest" ] || die 'candidate DMG changed during acceptance'
if [ -f "$work/m1-gate.md" ]; then mv "$work/m1-gate.md" "$artifacts/m1-gate.md"; fi
mv "$work/release-acceptance.json" "$artifacts/release-acceptance.json"
printf '%s  %s\n' "$digest" "$name" >"$artifacts/SHA256SUMS"
verify_release_checkout
if [ "$publish" = no ]; then
  [ ! -e "$out" ] && [ ! -L "$out" ] || die 'output directory already exists'
  mv "$artifacts" "$out"
  placed=yes
fi

if [ "$publish" = yes ]; then
  begin_phase draft-upload
  assets=("$name" SHA256SUMS)
  # Capture the digest of each verified attachment before passing paths to gh.
  expected=() paths=() patterns=()
  for asset in "${assets[@]}"; do
    expected+=("$(sha256 "$out/$asset")")
    paths+=("$out/$asset")
    patterns+=(--pattern "$asset")
  done
  [ "${expected[0]}" = "$digest" ] || die 'candidate DMG changed before upload'
  row="$(release_rows)" || die 'unable to check existing releases'
  [ -z "$row" ] || die "release already exists: $tag"
  checked_ci="$(verify_ci)"
  [ "$checked_ci" = "$ci_run" ] || die 'CI run changed during acceptance'
  verify_latest_version
  verify_release_checkout
  verify_tier_baseline
  tag_attempted=yes
  git tag -a "$tag" "$commit" --no-sign -m "$tag_message"
  tag_oid="$(git rev-parse --verify "$ref")"
  printf '%s\n' "$tag_oid" >"$work/tag-oid"
  mv "$work/tag-oid" "$out/tag-oid"
  git push --no-follow-tags --force-with-lease="$ref:" origin "$ref:$ref"
  [ "$(remote_tag)" = "$tag_oid"$'\t'"$ref" ] || die 'remote annotated tag does not match'
  release_attempted=yes
  gh_release create "$tag" --verify-tag --draft "${prerelease[@]+"${prerelease[@]}"}" --title "cchouse $tag" --notes-file "$draft_notes" "${paths[@]}"
  row="$(release_rows)" || die 'unable to locate release draft'
  IFS=$'\t' read -r id draft owned <<<"$row"
  [[ "$row" != *$'\n'* && "$id" =~ ^[0-9]+$ && "$draft" = true && "$owned" = true ]] || die 'unable to identify owned release draft'
  begin_phase draft-readback
  verify_asset_set "$id" || die 'draft asset set must contain only the DMG and SHA256SUMS'
  mkdir "$work/downloads"
  gh_release download "$tag" --dir "$work/downloads" "${patterns[@]}"
  for i in "${!assets[@]}"; do
    asset="${assets[$i]}"
    [ "$(sha256 "$work/downloads/$asset")" = "${expected[$i]}" ] || die "downloaded $asset SHA-256 mismatch"
  done
  [ "$(remote_tag)" = "$tag_oid"$'\t'"$ref" ] || die 'remote tag changed before promotion'
  remote_notes="$(gh api --hostname github.com "repos/$repo/releases/$id" --jq .body)" ||
    die 'unable to read back draft release notes'
  [ "$remote_notes" = "$(cat "$draft_notes")" ] || die 'draft release notes changed on readback'
  verify_asset_set "$id" || die 'draft asset set changed on readback'
  verify_tier_baseline
  begin_phase promotion
  if [ "$make_latest" = true ]; then
    # Serialize only the final Latest read and update, across hosts, using a compare-and-create ref.
    locked_promotion=yes
    git push --no-follow-tags --force-with-lease="$promotion_ref:" origin "$tag_oid:$promotion_ref" ||
      die 'another release holds the Latest promotion lock or the lock request failed'
    verify_latest_version
  fi
  if ! gh api --hostname github.com --method PATCH "repos/$repo/releases/$id" -F draft=false -f "make_latest=$make_latest" --silent; then
    [ "$(release_rows)" = "$id"$'\tfalse\ttrue' ] || die 'unable to publish verified draft'
  fi
  promoted=yes
  echo "published verified DMG $out/$name ($commit)"
else
  echo "dry-run verified DMG $out/$name ($commit)"
fi
