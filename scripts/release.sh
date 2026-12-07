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
  echo '       [--evidence-timeout SECONDS (default 3600)]'
  echo '       --publish requires --wait-for-m1 --m1-evidence PRIVATE_DIR --notes-file FILE'
}

[ "$#" -gt 0 ] || { usage >&2; exit 2; }
case "$1" in -h|--help) usage; exit 0 ;; esac
version="${1#v}"; shift
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9][A-Za-z0-9.-]*)?$ ]] || die "invalid version: $version"
tag="v$version"
mode="" out="" evidence="" notes="" wait_for_m1=no evidence_timeout=3600 requested_tier=""
tier_reason="" run_tests=no
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run|--publish|--resume|--abort)
      [ -z "$mode" ] || die 'select one release mode'
      mode="$1"; shift ;;
    --out|--m1-evidence|--notes-file)
      [ "$#" -ge 2 ] && [ -n "$2" ] || die "$1 requires a path"
      case "$1" in
        --out) out="$2" ;;
        --m1-evidence) evidence="$2" ;;
        --notes-file) notes="$2" ;;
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
if [ "$mode" = --publish ]; then
  [ "$wait_for_m1" = yes ] || die '--publish requires --wait-for-m1'
  [ -n "$notes" ] || die '--publish requires --notes-file'
  private_dir "$evidence" ||
    die '--publish requires a private M1 evidence directory (mktemp -d)'
  [ -z "${CCH_ALLOW_ADHOC+x}" ] || die 'CCH_ALLOW_ADHOC is forbidden for releases'
  identity="${CODESIGN_IDENTITY:-}" profile="${NOTARY_PROFILE:-}"
  check_signing_identity "$identity"
  [ -n "$profile" ] || die 'NOTARY_PROFILE is required'
else
  [ -z "$evidence$notes$requested_tier" ] && [ "$wait_for_m1" = no ] ||
    { [ "$mode" = --dry-run ] && [ -z "$evidence" ] && [ "$wait_for_m1" = no ]; } ||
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
locked_promotion=no checkpoint_ready=no rust_pid="" smoke_pid=""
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

def non_zombie_query(flag, pid):
    try:
        res = subprocess.run(["ps", "-o", "state=", flag, str(pid)], capture_output=True, text=True, timeout=2)
    except (OSError, subprocess.SubprocessError):
        return True
    if res.returncode != 0:
        return True
    states = [line.strip() for line in res.stdout.splitlines() if line.strip()]
    if not states:
        return True
    return any(not s.startswith("Z") for s in states)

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
    if pg_ok and non_zombie_query("-g", pid):
        return True
    try:
        os.kill(pid, 0)
        return non_zombie_query("-p", pid)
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
  local status=$? mounts term_grace=10
  trap '' HUP INT TERM
  terminate_pgroups "$term_grace" "$rust_pid" "$smoke_pid"
  rust_pid="" smoke_pid=""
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
  start_pgroup python3 -I - "$ROOT" "$commit" "$rust_target" "$encoded_flags" "$guest_flags" "$host_log" "$guest_log" <<'PY' &
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

root, commit, rust_target = Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3])
encoded_flags, guest_flags = sys.argv[4], sys.argv[5]
host_log, guest_log = Path(sys.argv[6]), Path(sys.argv[7])

cancelled = False
cancel_code = 143


def on_signal(signum, _frame):
    global cancelled, cancel_code
    cancelled = True
    cancel_code = 128 + signum


signal.signal(signal.SIGTERM, on_signal)
signal.signal(signal.SIGINT, on_signal)


def pgroup_exists(pgid: int) -> bool:
    try:
        os.killpg(pgid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False


def stop_many(procs, grace=5.0):
    for proc in procs:
        try:
            os.killpg(proc.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
    deadline = time.monotonic() + grace
    while time.monotonic() < deadline:
        if all(proc.poll() is not None and not pgroup_exists(proc.pid) for proc in procs):
            return
        time.sleep(0.05)
    for proc in procs:
        if proc.poll() is None or pgroup_exists(proc.pid):
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        if proc.poll() is None:
            proc.wait()
    kill_deadline = time.monotonic() + 1.0
    while time.monotonic() < kill_deadline and any(pgroup_exists(proc.pid) for proc in procs):
        time.sleep(0.05)


manifest = str(root / "rust/Cargo.toml")
guest_env = dict(os.environ, CCH_GUESTD_BUILD=commit, CARGO_ENCODED_RUSTFLAGS=guest_flags)
host_env = dict(os.environ, CARGO_ENCODED_RUSTFLAGS=encoded_flags)
with guest_log.open("wb") as g_stream, host_log.open("wb") as h_stream:
    launched = []
    try:
        guest = subprocess.Popen(
            [
                "cargo", "build", "--manifest-path", manifest, "--locked", "--release",
                "--target", "aarch64-unknown-linux-musl", "--target-dir", str(rust_target / "linux"),
                "--package", "cch-guestd", "--bins",
            ],
            env=guest_env, stdout=g_stream, stderr=subprocess.STDOUT, start_new_session=True,
        )
        launched.append(guest)
        host = subprocess.Popen(
            [
                "cargo", "build", "--manifest-path", manifest, "--locked", "--release",
                "--target", "aarch64-apple-darwin", "--target-dir", str(rust_target / "host"),
                "--package", "cch-gateway", "--package", "cch-nethelper", "--lib", "--bins",
            ],
            env=host_env, stdout=h_stream, stderr=subprocess.STDOUT, start_new_session=True,
        )
        launched.append(host)
        failed_rc = None
        while not cancelled:
            h_rc = host.poll()
            g_rc = guest.poll()
            if h_rc is not None and g_rc is not None:
                if h_rc != 0:
                    failed_rc = h_rc
                elif g_rc != 0:
                    failed_rc = g_rc
                break
            if h_rc is not None and h_rc != 0:
                failed_rc = h_rc
                stop_many([guest])
                break
            if g_rc is not None and g_rc != 0:
                failed_rc = g_rc
                stop_many([host])
                break
            time.sleep(0.05)
        if cancelled:
            stop_many(launched)
            sys.exit(cancel_code)
        sys.exit(failed_rc or 0)
    finally:
        strays = [proc for proc in launched if proc.poll() is None or pgroup_exists(proc.pid)]
        if strays:
            stop_many(strays)
PY
  rust_pid=$!
  rust_rc=0
  wait "$rust_pid" || rust_rc=$?
  rust_pid=""
  if [ -s "$host_log" ]; then cat "$host_log"; fi
  if [ -s "$guest_log" ]; then cat "$guest_log"; fi
  [ "$rust_rc" -eq 0 ] || exit "$rust_rc"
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
  smoke_rc=0
  wait "$smoke_pid" || smoke_rc=$?
  smoke_pid=""
  if [ -s "$artifacts/release-smoke.log" ]; then cat "$artifacts/release-smoke.log"; fi
  [ "$smoke_rc" -eq 0 ] || exit "$smoke_rc"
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
