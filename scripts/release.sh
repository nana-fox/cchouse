#!/usr/bin/env bash
# The only cchouse App release entry point.
set -euo pipefail
umask 077
started=$SECONDS
started_at="$(date -u +%FT%TZ)"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
die() { echo "release: $*" >&2; exit 1; }
usage() {
  echo 'usage: release.sh VERSION [--dry-run | --publish] [--out NEW_DIR]'
  echo '       release.sh VERSION [--resume [--resubmit-notary] | --abort] --out EXISTING_DIR'
  echo '       [--tier heavy | --tier light --reason REASON] [--run-tests | --test-record FILE] [--clean] [--with-smoke]'
  echo '       [--prev-appcast FILE] [--phased-rollout SECONDS] [--evidence-timeout SECONDS (default 3600)]'
  echo '       [--auto-l2]'
  echo '       --publish requires --notes-file FILE and SPARKLE_ED_KEY_FILE (0600); heavy also requires --wait-for-m1 --m1-evidence PRIVATE_DIR'
  echo '       --auto-l2 requires heavy --publish/--resume and CCH_GATE_NODES (0600)'
}

[ "$#" -gt 0 ] || { usage >&2; exit 2; }
case "$1" in -h|--help) usage; exit 0 ;; esac
version="${1#v}"; shift
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9][A-Za-z0-9.-]*)?$ ]] || die "invalid version: $version"
tag="v$version"
mode="" out="" evidence="" notes="" prev_appcast="" phased_rollout="" wait_for_m1=no evidence_timeout=3600 requested_tier=""
test_record="" force_tests=no tier_reason="" clean=no with_smoke=no auto_l2=no resubmit=no
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run|--publish|--resume|--abort)
      [ -z "$mode" ] || die 'select one release mode'
      mode="$1"; shift ;;
    --out|--test-record|--m1-evidence|--notes-file|--prev-appcast)
      [ "$#" -ge 2 ] && [ -n "$2" ] || die "$1 requires a path"
      case "$1" in
        --out) out="$2" ;;
        --test-record) test_record="$2" ;;
        --m1-evidence) evidence="$2" ;;
        --notes-file) notes="$2" ;;
        --prev-appcast) prev_appcast="$2" ;;
      esac
      shift 2 ;;
    --phased-rollout)
      [ "$#" -ge 2 ] && [[ "$2" =~ ^(0|[1-9][0-9]{0,7})$ ]] || die '--phased-rollout requires non-negative seconds'
      phased_rollout="$2"; shift 2 ;;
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
    --run-tests) force_tests=yes; shift ;;
    --clean) clean=yes; shift ;;
    --with-smoke) with_smoke=yes; shift ;;
    --auto-l2) auto_l2=yes; shift ;;
    --resubmit-notary) resubmit=yes; shift ;;
    *) die "unknown option: $1" ;;
  esac
done
mode="${mode:---dry-run}"
[ "$resubmit" = no ] || [ "$mode" = --resume ] || die '--resubmit-notary requires --resume'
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
sparkle_key_file="${SPARKLE_ED_KEY_FILE:-}"
gate_nodes="${CCH_GATE_NODES:-}"
if [ -n "$test_record" ]; then
  [ "$recovery" = no ] && [ "$force_tests" = no ] || die '--test-record requires a new build without --run-tests'
  case "$test_record" in /*) ;; *) test_record="$PWD/$test_record" ;; esac
fi
case "$out" in ''|/*) ;; *) out="$PWD/$out" ;; esac
case "$evidence" in ''|/*) ;; *) evidence="$PWD/$evidence" ;; esac
case "$notes" in ''|/*) ;; *) notes="$PWD/$notes" ;; esac
case "$prev_appcast" in ''|/*) ;; *) prev_appcast="$PWD/$prev_appcast" ;; esac
case "$sparkle_key_file" in ''|/*) ;; *) sparkle_key_file="$PWD/$sparkle_key_file" ;; esac
case "$gate_nodes" in ''|/*) ;; *) gate_nodes="$PWD/$gate_nodes" ;; esac

cd "$ROOT"
. "$ROOT/scripts/dmg-package.sh"
. "$ROOT/scripts/sparkle-tools.sh"
repo=nana-fox/cchouse
ref="refs/tags/$tag"
# Reads retry explicit network errors. Writes run once and return 75 when their result on GitHub is unknown.
github_read() { RELEASE_RETRY_LOG="$release_log" bash "$ROOT/scripts/release-github.sh" read "$@"; }
github_write() { RELEASE_RETRY_LOG="$release_log" bash "$ROOT/scripts/release-github.sh" once "$@"; }
remote_tag() { github_read git ls-remote --exit-code --tags --refs origin "$ref"; }
sha256() { shasum -a 256 <"$1" | awk '{print $1}'; }
plist() { /usr/libexec/PlistBuddy -c "Print :$2" "$1"; }
commit="$(git rev-parse --verify HEAD)"
[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die 'expected a full Git commit SHA'
verify_ci() {
  local main run run_id sha branch event status conclusion extra
  github_read git fetch --no-tags origin +refs/heads/main:refs/remotes/origin/main || die 'unable to fetch origin/main'
  main="$(git rev-parse --verify refs/remotes/origin/main)" || die 'unable to resolve origin/main'
  [ "$commit" = "$main" ] || die 'candidate must equal origin/main'
  run="$(github_read gh run list --repo "github.com/$repo" --workflow ci.yml --branch main --event push --commit "$commit" --limit 1 \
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
read_bundle_version() {
  python3 -I -c '
import plistlib, re, sys
try:
    data = plistlib.loads(sys.stdin.buffer.read())
except Exception:
    sys.exit(1)
value = data.get("CFBundleVersion")
if not isinstance(value, str) or not re.fullmatch(r"[1-9][0-9]*", value):
    sys.exit(1)
print(value)
'
}
verify_latest_version() {
  [ "$make_latest" = true ] || return 0
  local latest prev_plist prev_build
  latest="$(github_read gh api --hostname github.com "repos/$repo/releases/latest" --jq .tag_name)" ||
    die 'unable to determine current Latest release'
  [[ "$latest" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'invalid current Latest release tag'
  python3 -I -c 'import sys; sys.exit(tuple(map(int, sys.argv[1].split("."))) <= tuple(map(int, sys.argv[2].split("."))))' \
    "$version" "${latest#v}" || die 'candidate version must be strictly newer than current Latest'
  [[ "$source_build" =~ ^[1-9][0-9]*$ ]] || die 'candidate CFBundleVersion must be a positive integer'
  github_read git fetch --no-tags origin "+refs/tags/$latest:refs/tags/$latest" ||
    die "unable to fetch current Latest tag $latest"
  prev_plist="$(git show "refs/tags/$latest:app/Resources/Info.plist")" ||
    die "unable to read app/Resources/Info.plist from $latest"
  prev_build="$(read_bundle_version <<<"$prev_plist")" ||
    die "previous Latest $latest CFBundleVersion must be a positive integer"
  python3 -I -c 'import sys; sys.exit(int(sys.argv[1]) <= int(sys.argv[2]))' \
    "$source_build" "$prev_build" ||
    die "candidate CFBundleVersion ($source_build) must be strictly greater than current Latest $latest ($prev_build)"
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
# Both tiers ship the version merged to main by the thin version-bump PR.
[ "$(plist "$source_plist" CFBundleShortVersionString)" = "$version" ] || die "Info.plist version must be $version"
source_build="$(read_bundle_version <"$source_plist")" || die 'Info.plist CFBundleVersion must be a positive integer'

identity=- profile="" suffix=-dev ci_run="" make_latest=true
prerelease=()
if [[ "$version" = *-* ]]; then prerelease=(--prerelease); make_latest=false; fi
phased_rollout_set=no
if [ -n "$phased_rollout" ]; then phased_rollout_set=yes; fi
if [ -z "$phased_rollout" ]; then
  if [ "$make_latest" = true ]; then phased_rollout=86400; else phased_rollout=0; fi
fi
private_dir() {
  [ -n "$1" ] && [ -d "$1" ] && [ ! -L "$1" ] && [ "$(stat -f '%Lp:%u' "$1")" = "700:$(id -u)" ]
}
sparkle_sign=no
if [ "$mode" = --publish ]; then
  [ -n "$notes" ] || die '--publish requires --notes-file'
  [ -z "$evidence" ] || private_dir "$evidence" ||
    die '--m1-evidence requires a private directory (mktemp -d)'
  [ -z "${CCH_ALLOW_ADHOC+x}" ] || die 'CCH_ALLOW_ADHOC is forbidden for releases'
  identity="${CODESIGN_IDENTITY:-}" profile="${NOTARY_PROFILE:-}"
  check_signing_identity "$identity"
  [ -n "$profile" ] || die 'NOTARY_PROFILE is required'
  [ -n "$sparkle_key_file" ] || die 'SPARKLE_ED_KEY_FILE is required for --publish'
  sparkle_sign=yes
else
  [ -z "$evidence$notes$requested_tier" ] && [ "$wait_for_m1" = no ] ||
    { [ "$mode" = --dry-run ] && [ -z "$evidence" ] && [ "$wait_for_m1" = no ]; } ||
    die 'resume, abort and dry-run do not accept publish-only M1 options'
  [ "$recovery" = no ] || { [ "$clean" = no ] && [ "$with_smoke" = no ]; } ||
    die '--clean and --with-smoke require a new build'
  if [ "$recovery" = yes ] && { [ -n "$prev_appcast" ] || [ "$phased_rollout_set" = yes ]; }; then
    die 'resume and abort do not accept --prev-appcast or --phased-rollout'
  fi
  if [ "$mode" = --dry-run ] && [ -n "$sparkle_key_file" ]; then
    sparkle_sign=yes
  fi
fi
if [ "$auto_l2" = yes ] && [ "$mode" != --publish ] && [ "$mode" != --resume ]; then
  die '--auto-l2 is only supported with --publish or --resume'
fi
if [ -n "$prev_appcast" ] && { [ ! -f "$prev_appcast" ] || [ -L "$prev_appcast" ]; }; then
  die '--prev-appcast must be an existing regular file'
fi
check_sparkle_key() {
  [ -f "$sparkle_key_file" ] && [ ! -L "$sparkle_key_file" ] ||
    die 'SPARKLE_ED_KEY_FILE must be an existing regular file'
  [ -s "$sparkle_key_file" ] || die 'SPARKLE_ED_KEY_FILE must not be empty'
  [ "$(stat -f '%Lp:%u' "$sparkle_key_file")" = "600:$(id -u)" ] ||
    die 'SPARKLE_ED_KEY_FILE must have mode 0600 owned by the current user'
}
if [ "$sparkle_sign" = yes ]; then check_sparkle_key; fi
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
checkpoint_ready=no notary_action="" pending="$out/notary" rust_pids="" tests_pid="" smoke_pid="" l2_pid="" l2_log="" l2_started=""
# Background jobs start under `set -m`, so each owns a process group that stop_jobs ends with its children.
stop_jobs() {
  local p deadline=$((SECONDS + 10))
  for p in "$@"; do kill -TERM -- "-$p" 2>/dev/null || true; done
  for p in "$@"; do
    while kill -0 -- "-$p" 2>/dev/null && [ "$SECONDS" -lt "$deadline" ]; do sleep 0.1; done
    kill -KILL -- "-$p" 2>/dev/null || true
    wait "$p" 2>/dev/null || true
  done
}
# m1-gate.sh can take >22s to drain its VM/App (in a separate pgroup), detach DMG, and remove its
# private /tmp/cch-m1-gate.* directory (with 0600 node secrets), so allow a 60s graceful shutdown window.
# The test stage likewise needs up to 30s to reap its own test process groups.
stop_l2_job() {
  local p="${1:-}" deadline
  [ -n "$p" ] || return 0
  deadline=$((SECONDS + 60))
  kill -TERM -- "-$p" 2>/dev/null || true
  while { kill -0 "$p" 2>/dev/null || kill -0 -- "-$p" 2>/dev/null; } && [ "$SECONDS" -lt "$deadline" ]; do
    sleep 0.2
  done
  kill -KILL -- "-$p" 2>/dev/null || true
  wait "$p" 2>/dev/null || true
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
  RELEASE_RETRY_LOG="$release_log" bash "$ROOT/scripts/release-tier.sh" "${args[@]}"
}
verify_tier_baseline() {
  [ "$(classify_release)" = "$classification" ] || die 'public release baseline changed during acceptance'
}
# Filter the GitHub response by tag with gh's jq. The marker lets rollback identify the draft it owns
# even if the create request succeeded remotely and its response never arrived.
release_rows() {
  github_read gh api --hostname github.com --paginate "repos/$repo/releases?per_page=100" \
    --jq ".[] | select(.tag_name == \"$tag\") | [.id, .draft, ((.body // \"\") | contains(\"$marker\"))] | @tsv"
}
# hdiutil exits 16 (EBUSY) while something still holds the volume. Any other failure is final.
detach_image() {
  local attempt rc
  for attempt in 1 2 3 4 5 6 7 8 9 10; do
    rc=0
    hdiutil detach "$1" -quiet || rc=$?
    if [ "$rc" -ne 16 ] || [ "$attempt" -eq 10 ]; then return "$rc"; fi
    printf 'Volume is busy, retrying the detach in %ss (attempt %s/10)\n' "$attempt" "$((attempt + 1))" | tee -a "$release_log"
    sleep "$attempt"
  done
}
# A killed run leaves its image attached, and hdiutil refuses to attach the same file twice.
report_attached_image() {
  local volume
  hdiutil info -plist 2>/dev/null | python3 -I -c '
import os, plistlib, sys
for image in plistlib.loads(sys.stdin.buffer.read())["images"]:
    if os.path.realpath(image.get("image-path", "")) == os.path.realpath(sys.argv[1]):
        entities = image["system-entities"]
        print(next((e["mount-point"] for e in entities if e.get("mount-point")), entities[0]["dev-entry"]))
' "$dmg" | while IFS= read -r volume; do
    printf 'release: the candidate DMG is still mounted at %s, left by an interrupted run. Detach it, then resume: hdiutil detach %q\n' \
      "$volume" "$volume" >&2
  done
}
# The lease lets the push create the tag only while GitHub has none, so repeating it cannot replace anything.
push_tag() {
  local attempt rc remote
  for attempt in 1 2 3; do
    rc=0
    github_write git push --no-follow-tags --force-with-lease="$ref:" origin "$ref:$ref" || rc=$?
    [ "$rc" -eq 75 ] || return "$rc"
    rc=0
    remote="$(remote_tag)" || rc=$?
    if [ "$rc" -eq 0 ]; then
      [ "$remote" = "$tag_oid"$'\t'"$ref" ]
      return
    fi
    if [ "$rc" -ne 2 ] || [ "$attempt" -eq 3 ]; then return 1; fi
    printf 'The tag push did not reach GitHub, pushing again in %ss (attempt %s/3)\n' "$((attempt * 5))" "$((attempt + 1))" | tee -a "$release_log"
    sleep "$((attempt * 5))"
  done
}
# Re-read the same draft after every backoff. GitHub cannot atomically check these reads and PATCH.
promote_draft() {
  local attempt rc row id remote_notes before after
  for attempt in 1 2 3; do
    begin_phase draft-verify || return 1
    # Only github_read appends to the private log during these checks, before each backoff.
    before="$(wc -c <"$release_log")" || return 1
    row="$(release_rows)" || die 'unable to locate release draft'
    if [ "$attempt" -eq 1 ]; then id="${row%%$'\t'*}"; fi
    [[ "$id" =~ ^[0-9]+$ && "$row" = "$id"$'\ttrue\ttrue' ]] || die 'unable to identify owned release draft'
    # GitHub computes each asset's SHA-256 on upload; the set must be exactly the verified DMG and checksums.
    verify_published_assets "$id" || die 'draft assets must be exactly the verified DMG and SHA256SUMS digests'
    [ "$(remote_tag)" = "$tag_oid"$'\t'"$ref" ] || die 'remote tag changed before promotion'
    remote_notes="$(github_read gh api --hostname github.com "repos/$repo/releases/$id" --jq .body)" ||
      die 'unable to read back draft release notes'
    [ "$remote_notes" = "$(cat "$draft_notes")" ] || die 'draft release notes changed on readback'
    verify_latest_version
    after="$(wc -c <"$release_log")" || return 1
    if [ "$before" != "$after" ]; then
      # A later read retried, so earlier results are stale. Use the same three-attempt budget.
      [ "$attempt" -lt 3 ] || die 'unable to verify the draft without a network retry'
      continue
    fi
    begin_phase promotion || return 1
    rc=0
    github_write gh api --hostname github.com --method PATCH "repos/$repo/releases/$id" -F draft=false -f "make_latest=$make_latest" --silent || rc=$?
    [ "$rc" -ne 0 ] || return 0
    row="$(release_rows)" || return 1
    [ "$row" != "$id"$'\tfalse\ttrue' ] || return 0
    if [ "$rc" -ne 75 ] || [ "$row" != "$id"$'\ttrue\ttrue' ] || [ "$attempt" -eq 3 ]; then return 1; fi
    printf 'The promotion did not reach GitHub, trying again in %ss (attempt %s/3)\n' "$((attempt * 5))" "$((attempt + 1))" | tee -a "$release_log"
    sleep "$((attempt * 5))"
  done
}
release_asset_names() {
  github_read gh api --hostname github.com "repos/$repo/releases/$1/assets" --jq '.[].name'
}
verify_published_assets() {
  local listed expected
  listed="$(github_read gh api --hostname github.com "repos/$repo/releases/$1/assets" --jq '.[] | [.name, .digest, .state] | @tsv')" ||
    return 1
  expected="$(printf '%s\tsha256:%s\tuploaded\n' "$name" "$digest" SHA256SUMS "$(sha256 "$out/SHA256SUMS")" |
    LC_ALL=C sort)" || return 1
  [ "$(LC_ALL=C sort <<<"$listed")" = "$expected" ]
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
  local status=$? mounts
  trap '' HUP INT TERM
  # Word splitting is intended: each PID is one argument.
  # shellcheck disable=SC2086
  stop_jobs $rust_pids $smoke_pid
  rust_pids="" smoke_pid=""
  stop_l2_job "$tests_pid"
  tests_pid=""
  stop_l2_job "$l2_pid"
  l2_pid=""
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
  if [ -n "$mnt" ]; then
    if detach_image "$mnt"; then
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
    if [ "$phase" = notarization ] && [ -f "$pending/submission" ] &&
       grep -Eq '^Notary (submission ID |upload not submitted$)' "$release_log" &&
       [ -f "$dmg" ] && [ ! -L "$dmg" ] && [ "$(sha256 "$dmg")" = "$digest" ]; then
      checkpoint_ready=yes
    fi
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
private_file() {
  [ -f "$1" ] && [ ! -L "$1" ] && [ "$(stat -f '%Lp:%u' "$1")" = "600:$(id -u)" ]
}
tests_dir="$out"
if [ "$recovery" = yes ]; then
  artifacts="$out"
  lock_candidate
  state="$out/release-state"
  if [ ! -e "$state" ] && [ ! -L "$state" ] && private_dir "$pending"; then
    state="$pending/inputs"
    private_file "$state" || die 'invalid notary inputs'
    tests_dir="$pending"
    notary_action=wait
    if [ "$resubmit" = yes ]; then notary_action=resubmit; fi
  elif [ "$resubmit" = yes ]; then
    die '--resubmit-notary requires a pending notary submission'
  fi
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
    IFS= read -r evidence || evidence=""
    IFS= read -r tier_reason || tier_reason=""
    # Older checkpoints may still be aborted.
    IFS= read -r tests_sha256 || tests_sha256=""
    # Inputs of the steps a resume may still have to run.
    IFS= read -r smoke_mode || smoke_mode=""
    IFS= read -r phased_rollout || phased_rollout=""
    IFS= read -r prev_appcast_sha256 || prev_appcast_sha256=""
    if [ -n "$notary_action" ]; then
      IFS= read -r notes_sha256 || die 'incomplete notary inputs'
    fi
  } <"$state"
  [ "$saved_tag" = "$tag" ] && [ "$saved_commit" = "$commit" ] || die 'checkpoint requires its original version and commit'
  [[ "$digest" =~ ^[a-f0-9]{64}$ && "$marker" =~ ^cchouse-release-cch-release\.[a-zA-Z0-9]{6}-$commit$ ]] ||
    die 'invalid release checkpoint'
  [ ! -e "$out/release-aborted" ] && [ ! -L "$out/release-aborted" ] || die 'this release has already been aborted'
  if [ -z "$notary_action" ]; then
    checkpoint_ready=yes
  elif [ "$mode" = --abort ]; then
    # Nothing can have been tagged or uploaded to GitHub before stapling.
    touch "$out/release-aborted"
    if private_file "$pending/submission"; then mv "$pending/submission" "$work/aborted-submission"; fi
    echo "Aborted notarization recovery for $tag. Private candidate kept in $out."
    exit 0
  else
    profile="${NOTARY_PROFILE:-}"
    [ -n "$profile" ] || die 'NOTARY_PROFILE is required to resume notarization'
    private_file "$pending/submission" && private_file "$pending/release-tests.json" ||
      die 'missing or unsafe notary checkpoint'
    private_file "$out/release-notes.md" && [ "$(sha256 "$out/release-notes.md")" = "$notes_sha256" ] ||
      die 'release notes changed since notary submission'
    [ -f "$out/$name" ] && [ ! -L "$out/$name" ] && [ "$(sha256 "$out/$name")" = "$digest" ] ||
      die 'DMG changed since notary submission'
    for file in appcast.xml release-smoke.json release-tests.json tag-oid; do
      [ ! -e "$out/$file" ] && [ ! -L "$out/$file" ] || die "unexpected file before stapling: $file"
    done
  fi
else
  classification="$(classify_release)"
  marker="cchouse-release-$(basename "$work")-$commit"
  artifacts="$work/candidate"
fi
tier="$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["tier"])' <<<"$classification")"
case "$tier" in heavy|light) ;; *) die 'invalid release tier' ;; esac
if [ "$mode" = --resume ]; then
  [[ "$tests_sha256" =~ ^[a-f0-9]{64}$ ]] || die 'checkpoint lacks release-tests.json digest'
  # Reject unusable checkpoints before reconciling a draft or touching a tag.
  python3 -I "$ROOT/scripts/release-acceptance.py" verify-tests "$tests_dir" "$commit" "$digest" "$tier" "$tests_sha256"
  if [ "$tier" = heavy ]; then
    # The directory itself can be reattached while release acceptance polls.
    [ -n "$evidence" ] || die 'checkpoint lacks the L2 directory path'
  fi
  # Whatever has no result yet runs now. An existing result is never replaced, only verified.
  if [ ! -e "$out/appcast.xml" ] && [ ! -L "$out/appcast.xml" ]; then
    [[ "$phased_rollout" =~ ^(0|[1-9][0-9]{0,7})$ && "$prev_appcast_sha256" =~ ^(none|[a-f0-9]{64})$ ]] ||
      die 'resumed candidate is missing signed appcast.xml'
    [ -n "$sparkle_key_file" ] || die 'SPARKLE_ED_KEY_FILE is required to finish the appcast of this candidate'
    check_sparkle_key
    sparkle_sign=yes
    if [ "$prev_appcast_sha256" != none ]; then
      prev_appcast="$out/previous-appcast.xml"
      [ -f "$prev_appcast" ] && [ ! -L "$prev_appcast" ] && [ "$(sha256 "$prev_appcast")" = "$prev_appcast_sha256" ] ||
        die 'saved previous appcast changed since the checkpoint'
    fi
  fi
  case "$smoke_mode" in full|layout-only) ;; *) die 'checkpoint lacks the smoke mode' ;; esac
fi
printf 'Release tier %s\n' "$classification" | tee -a "$release_log"
if [ "$mode" = --publish ] && [ "$tier" = heavy ]; then
  [ "$wait_for_m1" = yes ] || die 'heavy --publish requires --wait-for-m1'
  private_dir "$evidence" || die 'heavy --publish requires a private M1 evidence directory (mktemp -d)'
fi
check_gate_nodes() {
  [ -n "$gate_nodes" ] || die 'CCH_GATE_NODES is required for --auto-l2'
  [ -f "$gate_nodes" ] && [ ! -L "$gate_nodes" ] ||
    die 'CCH_GATE_NODES must be an existing regular file'
  [ -s "$gate_nodes" ] || die 'CCH_GATE_NODES must not be empty'
  [ "$(stat -f '%Lp:%u' "$gate_nodes")" = "600:$(id -u)" ] ||
    die 'CCH_GATE_NODES must have mode 0600 owned by the current user'
}
if [ "$auto_l2" = yes ]; then
  [ "$tier" = heavy ] || die '--auto-l2 requires a heavy release'
  check_gate_nodes
  if [ "$mode" = --resume ]; then
    private_dir "$evidence" || die 'resumed --auto-l2 requires the original private M1 evidence directory'
  fi
fi
start_auto_l2() {
  check_gate_nodes
  private_dir "$evidence" || die 'auto-l2 requires a private 0700 M1 evidence directory'
  local l2_dmg="$work/l2-candidate.dmg"
  rm -f -- "$l2_dmg"
  if ! cp -c "$dmg" "$l2_dmg" 2>/dev/null; then
    rm -f -- "$l2_dmg"
    cp -p "$dmg" "$l2_dmg" || die 'unable to copy candidate DMG for L2'
  fi
  l2_log="$evidence/m1-gate-l2.log"
  if [ -e "$l2_log" ] || [ -L "$l2_log" ]; then
    [ -f "$l2_log" ] && [ ! -L "$l2_log" ] || die 'L2 log path must be a regular file'
    rm -f -- "$l2_log"
  fi
  local l2_env=(
    "CCH_BACKGROUND=1"
    "CCH_GATE_DMG=$l2_dmg"
    "CCH_GATE_NODES=$gate_nodes"
    "CCH_GATE_REPORT_DIR=$evidence"
  )
  local var
  for var in PATH HOME TMPDIR USER LOGNAME LANG; do
    if [ -n "${!var+x}" ]; then
      l2_env+=("$var=${!var}")
    fi
  done
  l2_started=$SECONDS
  printf '%s START l2\n' "$(date -u +%FT%TZ)" >>"$release_log"
  set -m
  env -i "${l2_env[@]}" bash "$ROOT/scripts/m1-gate.sh" L2 >"$l2_log" 2>&1 &
  l2_pid=$!
  set +m
}
wait_auto_l2() {
  [ -n "$l2_pid" ] || return 0
  local deadline=$((l2_started + evidence_timeout)) l2_rc=0
  while kill -0 "$l2_pid" 2>/dev/null; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      stop_l2_job "$l2_pid"
      l2_pid=""
      printf '%s END l2 rc=timeout\n' "$(date -u +%FT%TZ)" >>"$release_log"
      echo "release: auto-l2 timed out after ${evidence_timeout}s; log: $l2_log" >&2
      if [ -s "$l2_log" ]; then
        tail -n 20 "$l2_log" >&2
      fi
      die 'auto-l2 timed out'
    fi
    sleep 0.2
  done
  wait "$l2_pid" || l2_rc=$?
  l2_pid=""
  printf '%s END l2 rc=%s\n' "$(date -u +%FT%TZ)" "$l2_rc" >>"$release_log"
  if [ "$l2_rc" -ne 0 ]; then
    echo "release: auto-l2 failed (exit $l2_rc); log: $l2_log" >&2
    if [ -s "$l2_log" ]; then
      tail -n 20 "$l2_log" >&2
    fi
    die "auto-l2 failed with exit status $l2_rc"
  fi
}
l2_evidence_valid() {
  local err
  if err="$(python3 -I "$ROOT/scripts/release-acceptance.py" \
    --plist "$work/bundle.plist" --runtime-manifest "$work/runtime-manifest.json" \
    --commit "$commit" --dmg "$name" --digest "$digest" \
    --rust "$rust_version" --cargo-lock "$cargo_pin" \
    --tier heavy --team "$release_team_id" --ci-run "$ci_run" \
    --evidence "$evidence" --wait-timeout 0 2>&1 >/dev/null)"; then
    return 0
  fi
  err="$(printf '%s\n' "$err" | awk 'NF { last = $0 } END { print last }')"
  printf 'release: existing L2 evidence rejected: %s\n' "${err:-unknown error}" >&2
  return 1
}
tag_message="$(printf 'cchouse %s\n\n%s' "$tag" "$marker")"
if [ "$recovery" = yes ]; then
  if [ -f "$out/tag-oid" ]; then tag_oid="$(cat "$out/tag-oid")"; fi
  if git show-ref --verify --quiet "$ref"; then
    [ -z "$notary_action" ] || die 'unexpected tag before stapling'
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
  if [ -n "$tag_oid" ]; then rm -f -- "$out/tag-oid"; fi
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
    python3 -I "$ROOT/scripts/release-network.py" notary-preflight "$profile"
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
  cargo_manifest="$ROOT/rust/Cargo.toml"
  set -m
  CCH_GUESTD_BUILD="$commit" CARGO_ENCODED_RUSTFLAGS="$guest_flags" cargo build --manifest-path "$cargo_manifest" --locked --release \
    --target aarch64-unknown-linux-musl --target-dir "$rust_target/linux" --package cch-guestd --bins >"$guest_log" 2>&1 &
  rust_pids="$!"
  CARGO_ENCODED_RUSTFLAGS="$encoded_flags" cargo build --manifest-path "$cargo_manifest" --locked --release \
    --target aarch64-apple-darwin --target-dir "$rust_target/host" --package cch-gateway --package cch-nethelper \
    --lib --bins >"$host_log" 2>&1 &
  rust_pids="$rust_pids $!"
  set +m
  # Fail fast: once either build fails, stop the other instead of waiting for it.
  rust_rc=0
  while [ -n "$rust_pids" ]; do
    running=""
    for p in $rust_pids; do
      if kill -0 "$p" 2>/dev/null; then running="$running $p"; else wait "$p" || rust_rc=$?; fi
    done
    rust_pids="${running# }"
    if [ "$rust_rc" -ne 0 ]; then
      # shellcheck disable=SC2086
      stop_jobs $rust_pids
      rust_pids=""
    fi
    if [ -n "$rust_pids" ]; then sleep 0.2; fi
  done
  if [ -s "$host_log" ]; then cat "$host_log"; fi
  if [ -s "$guest_log" ]; then cat "$guest_log"; fi
  [ "$rust_rc" -eq 0 ] || exit "$rust_rc"
  export CCH_GATEWAY_LIB_DIR="$rust_target/host/aarch64-apple-darwin/release"
  export CCH_GUESTD_DIR="$rust_target/linux/aarch64-unknown-linux-musl/release"
  export CCH_RELEASE_BUILD_MARKER="$marker_file"
  export CCH_NETHELPER="$CCH_GATEWAY_LIB_DIR/cch-nethelper"
  export CCHOUSE_HOME="$build_work/test-home"

  begin_phase tests
  swift_mode=clean
  if [ -n "$test_record" ] && reused="$(python3 -I "$ROOT/scripts/release-acceptance.py" check-record "$commit" "$test_record")" && [ -n "$reused" ]; then
    echo '== Reusing verified full test record' | tee -a "$release_log"
    bash "$ROOT/scripts/privacy-audit.sh"
  else
    reused=""
    if [ "$publish" = no ] && [ "$tier" = light ] && [ "$clean" = no ]; then swift_mode=incremental; fi
    echo "== Local release tests and privacy audit (Swift $swift_mode)"
    set -m
    bash "$ROOT/scripts/release-test-stage.sh" "--$swift_mode" </dev/null &
    tests_pid=$!
    set +m
    tests_rc=0
    wait "$tests_pid" || tests_rc=$?
    tests_pid=""
    [ "$tests_rc" -eq 0 ] || exit "$tests_rc"
  fi
  # No Swift products from tests or a previous release may enter a formal build.
  if [ "$publish" = yes ] || [ -n "$reused" ]; then
    swift package --package-path app clean
    swift package --package-path cli clean
  fi
  begin_phase app-build
  echo "== Fresh App build ($version)"
  # The App version comes from the committed Info.plist on every tier.
  CCH_RELEASE_VERSION="" bash "$ROOT/app/scripts/build-app.sh" --release

  begin_phase package
  echo '== Assemble and verify candidate DMG'
  package_dmg "$ROOT/app/build/cchouse.app" "$dmg" "$work/payload" "$identity" "$profile" verify_release_checkout |
    tee -a "$release_log"
  smoke_mode=layout-only
  if [ "$tier" = heavy ] || [ "$with_smoke" = yes ]; then smoke_mode=full; fi
  if [ "$publish" = yes ]; then
    if [ "$tier" = heavy ]; then
      # A fresh private directory per candidate; the L2 result is bound by the DMG digest.
      evidence="$(mktemp -d "$evidence/cch-proof.XXXXXX")"
      [[ "$evidence" != *$'\n'* ]] || die 'evidence path must be a single line'
    else
      evidence=""
    fi
    prev_appcast_sha256=none
    if [ -n "$prev_appcast" ]; then
      cp "$prev_appcast" "$out/previous-appcast.xml"
      prev_appcast="$out/previous-appcast.xml"
      prev_appcast_sha256="$(sha256 "$prev_appcast")"
    fi
    notary_action=new
  fi
fi

write_checkpoint() {
  printf '%s\n' "$tag" "$commit" "$digest" "$marker" "$classification" "$requested_tier" \
    "$rust_version" "$cargo_pin" "$evidence" "$tier_reason" "$tests_sha256" \
    "$smoke_mode" "$phased_rollout" "$prev_appcast_sha256"
}
record_tests() {
  python3 -I "$ROOT/scripts/release-acceptance.py" tests-receipt "$1/release-tests.json" \
    "$commit" "$digest" "$tier" "$swift_mode" "$reused"
  tests_sha256="$(sha256 "$1/release-tests.json")"
}
if [ -n "$notary_action" ]; then
  begin_phase notarization
  if [ "$notary_action" = new ]; then
    mkdir "$pending"
    digest="$(sha256 "$dmg")"
    record_tests "$pending"
    write_checkpoint >"$work/inputs"
    sha256 "$draft_notes" >>"$work/inputs"
    mv "$work/inputs" "$pending/inputs"
  else
    # Recover only the parameters of the verified test receipt, never the final digest.
    test_args="$(python3 -I -c '
import json, sys
receipt = json.load(sys.stdin)
print(receipt["swift_mode"], json.dumps(receipt.get("reused")))
' <"$pending/release-tests.json")"
    read -r swift_mode reused <<<"$test_args"
  fi
  python3 -I "$ROOT/scripts/release-network.py" notarize "$dmg" "$profile" "$notary_action" "$digest" | tee -a "$release_log"
  [ -f "$dmg" ] && [ ! -L "$dmg" ] && [ "$(sha256 "$dmg")" = "$digest" ] || die 'DMG changed while awaiting notarization'
  python3 -I "$ROOT/scripts/release-network.py" staple "$dmg" | tee -a "$release_log"
  hdiutil verify "$dmg" >/dev/null
fi
if [ "$recovery" = no ] || [ -n "$notary_action" ]; then
  digest="$(sha256 "$dmg")"
  chmod a-w "$dmg"
  record_tests "$artifacts"
  if [ "$publish" = yes ]; then
    write_checkpoint >"$work/release-state"
    mv "$work/release-state" "$out/release-state"
    checkpoint_ready=yes
    mv "$pending/submission" "$work/completed-submission"
  fi
fi
begin_phase image-check
# The review sees the bytes produced after signing and, for publish, stapling.
[ -f "$dmg" ] && [ ! -L "$dmg" ] && [ "$(sha256 "$dmg")" = "$digest" ] ||
  die 'candidate DMG changed during acceptance'
# Disk Arbitration can refuse mountpoints on external volumes even when the DMG is readable there.
mountpoint="$build_work/mount"
mkdir "$mountpoint"
mnt="$mountpoint"
hdiutil attach "$dmg" -readonly -nobrowse -noautoopen -mountpoint "$mnt" -quiet || {
  report_attached_image || true
  die 'could not mount the candidate DMG read-only'
}
bundled_app="$mnt/cchouse.app"
dmg_plist="$bundled_app/Contents/Info.plist"
[ "$(plist "$dmg_plist" CFBundleShortVersionString)" = "$version" ] || die 'DMG contains a stale App version'
[ "$(plist "$dmg_plist" CFBundleVersion)" = "$source_build" ] || die 'DMG contains a stale App build version'
[ "$(plist "$dmg_plist" CCHGitCommit)" = "$commit" ] || die 'DMG App commit does not match HEAD'
[ "$(plist "$dmg_plist" CFBundleIdentifier)" = "$release_bundle_id" ] || die 'DMG App bundle identifier does not match'
codesign --verify --deep --strict "$bundled_app"
if [ "$publish" = yes ]; then
  verify_app_signatures "$bundled_app" release || die 'DMG App Mach-O signature gate failed'
else
  verify_app_signatures "$bundled_app" - || die 'DMG App Mach-O signature gate failed'
fi
bash "$ROOT/scripts/privacy-audit.sh" --bundle "$bundled_app" || die 'DMG App privacy audit failed'
if [ "$publish" = yes ]; then
  codesign --verify -R="$release_requirement" "$bundled_app"
  codesign --verify -R="$release_requirement" "$dmg"
  python3 -I "$ROOT/scripts/release-network.py" validate "$dmg" | tee -a "$release_log"
  spctl --assess --type open --context context:primary-signature "$dmg"
  bash "$ROOT/scripts/privacy-audit.sh" --text "$draft_notes" || die 'release notes privacy audit failed'
fi
cp "$dmg_plist" "$work/bundle.plist"
cp "$bundled_app/Contents/Resources/runtime-manifest.json" "$work/runtime-manifest.json"
python3 -I "$ROOT/scripts/release-acceptance.py" runtime-pin "$bundled_app" >/dev/null
detach_image "$mnt" || die 'could not detach the candidate DMG'
mnt=""
# Only a manifest identical to the previous release's lets the smoke use components verified on this Mac.
components_unchanged=no
previous_commit="$(python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("previous_commit") or "")' <<<"$classification")"
if [[ "$previous_commit" =~ ^[a-f0-9]{40}$ ]] &&
   git show "$previous_commit:app/Resources/runtime-manifest.json" >"$work/previous-manifest.json" 2>/dev/null &&
   cmp -s "$work/previous-manifest.json" "$work/runtime-manifest.json"; then
  components_unchanged=yes
  printf 'Runtime components unchanged since %s\n' "$previous_commit" >>"$release_log"
else
  printf 'Runtime components changed or unknown, the smoke downloads them\n' >>"$release_log"
fi

if [ "$sparkle_sign" = yes ]; then
  begin_phase appcast
  [ "$(sha256 "$dmg")" = "$digest" ] || die 'candidate DMG changed during acceptance'
  sign_update="$(ensure_sparkle_sign_update "$work/sparkle")"
  ed_sig="$("$sign_update" --ed-key-file "$sparkle_key_file" -p "$dmg")" ||
    die 'Sparkle sign_update failed to sign candidate DMG'
  ed_sig="${ed_sig%$'\r'}"
  [[ "$ed_sig" =~ ^[A-Za-z0-9+/]{86}==$ ]] ||
    die 'Sparkle sign_update produced an invalid EdDSA signature'
  "$sign_update" --verify --ed-key-file "$sparkle_key_file" "$dmg" "$ed_sig" >/dev/null ||
    die 'Sparkle sign_update failed to verify candidate DMG signature'
  appcast_args=(
    --version "$version"
    --build "$source_build"
    --dmg "$dmg"
    --url "https://cchouse.app/downloads/releases/$tag/cchouse-$tag-arm64.dmg"
    --ed-signature "$ed_sig"
    --min-system-version "14.0"
    --out "$work/appcast.xml"
  )
  if [ "$phased_rollout" -gt 0 ]; then
    appcast_args+=(--phased-rollout "$phased_rollout")
  fi
  if [ -f "$draft_notes" ]; then
    # The ownership marker belongs to the GitHub draft only.
    grep -Fvx "<!-- $marker -->" "$draft_notes" >"$work/appcast-notes.md"
    appcast_args+=(--notes-file "$work/appcast-notes.md")
  fi
  if [ -n "$prev_appcast" ]; then
    appcast_args+=(--previous-appcast "$prev_appcast")
  fi
  bundle_ed_pub="$(plist "$work/bundle.plist" SUPublicEDKey 2>/dev/null || true)"
  [ -n "$bundle_ed_pub" ] || die 'DMG Info.plist is missing SUPublicEDKey required for Sparkle signing'
  appcast_args+=(--public-key "$bundle_ed_pub")
  python3 -I "$ROOT/scripts/sparkle-appcast.py" "${appcast_args[@]}"
  "$sign_update" --ed-key-file "$sparkle_key_file" --disable-signing-warning "$work/appcast.xml" >/dev/null ||
    die 'Sparkle sign_update failed to sign appcast.xml'
  "$sign_update" --verify --ed-key-file "$sparkle_key_file" "$work/appcast.xml" >/dev/null ||
    die 'Sparkle sign_update failed to verify signed appcast.xml'
  grep -q '<!-- sparkle-signatures:' "$work/appcast.xml" ||
    die 'signed appcast.xml is missing sparkle-signatures block'
  [ "$(sha256 "$dmg")" = "$digest" ] || die 'candidate DMG changed during acceptance'
  mv "$work/appcast.xml" "$artifacts/appcast.xml"
elif [ "$recovery" = yes ]; then
  [ -f "$out/appcast.xml" ] && [ ! -L "$out/appcast.xml" ] || die 'resumed candidate is missing signed appcast.xml'
  bundle_ed_pub="$(plist "$work/bundle.plist" SUPublicEDKey)" || die 'DMG Info.plist is missing SUPublicEDKey'
  python3 -I "$ROOT/scripts/sparkle-appcast.py" verify "$out/appcast.xml" --version "$version" --build "$source_build" \
    --dmg "$dmg" --public-key "$bundle_ed_pub" || die 'appcast.xml does not belong to this candidate'
fi
printf 'Candidate %s\nSHA-256 %s\n' "$dmg" "$digest"
if [ "$publish" = yes ] && [ "$tier" = heavy ]; then
  printf 'Evidence dir %s\n' "$evidence"
fi
if [ "$auto_l2" = yes ]; then
  if [ "$recovery" = no ]; then
    start_auto_l2
  else
    private_dir "$evidence" || die 'resumed --auto-l2 requires the original private M1 evidence directory'
    if ! l2_evidence_valid; then
      for stale in "$evidence/m1-result.json" "$evidence/m1-result.md"; do
        if [ -e "$stale" ] || [ -L "$stale" ]; then
          [ -f "$stale" ] && [ ! -L "$stale" ] || die "unexpected non-file in L2 evidence directory: $(basename "$stale")"
          rm -f -- "$stale"
        fi
      done
      start_auto_l2
    fi
  fi
fi
if [ ! -e "$artifacts/release-smoke.json" ] && [ ! -L "$artifacts/release-smoke.json" ]; then
  begin_phase runtime-smoke
  smoke_log="$artifacts/release-smoke.log"
  : >"$smoke_log"
  smoke_started=$SECONDS
  smoke_args=(--mode "$smoke_mode")
  if [ "$smoke_mode" = full ]; then
    smoke_args+=(--component-cache "$HOME/Library/Caches/cchouse-gate/smoke-components")
    if [ "$components_unchanged" = yes ]; then smoke_args+=(--cached-components); fi
  fi
  # Each attempt is a complete smoke from an empty root. Only an explicit transient download error starts another.
  for attempt in 1 2 3; do
    smoke_rc=0
    set -m
    bash "$ROOT/scripts/release-smoke.sh" "${smoke_args[@]}" --dmg "$dmg" \
      --receipt "$artifacts/release-smoke.json" >>"$smoke_log" 2>&1 &
    smoke_pid=$!
    set +m
    wait "$smoke_pid" || smoke_rc=$?
    smoke_pid=""
    printf '%s runtime-smoke attempt %s/3 rc=%s\n' "$(date -u +%FT%TZ)" "$attempt" "$smoke_rc" >>"$release_log"
    if [ "$smoke_rc" -ne 75 ] || [ "$attempt" -eq 3 ] || [ "$((SECONDS - smoke_started))" -ge 900 ]; then break; fi
    printf 'Runtime smoke hit a transient download error, starting over in %ss\n' "$((attempt * 20))" | tee -a "$release_log"
    sleep "$((attempt * 20))"
  done
  if [ -s "$smoke_log" ]; then cat "$smoke_log"; fi
  grep '^release-smoke: component' "$smoke_log" >>"$release_log" || true
  [ "$smoke_rc" -eq 0 ] || exit "$smoke_rc"
fi
if [ "$auto_l2" = yes ]; then
  wait_auto_l2
fi
acceptance=(--tier "$tier" --smoke-dir "$artifacts" --smoke-mode "$smoke_mode" --local-tests-sha256 "$tests_sha256")
if [ -n "$tier_reason" ]; then acceptance+=("--tier-reason=$tier_reason"); fi
if [ "$components_unchanged" = yes ]; then acceptance+=(--components-unchanged); fi
if [ "$publish" = yes ]; then
  acceptance+=(--team "$release_team_id" --ci-run "$ci_run" --wait-timeout "$evidence_timeout")
fi
if [ "$tier" = heavy ] && [ "$publish" = yes ]; then acceptance+=(--evidence "$evidence"); fi
begin_phase acceptance
if [ "$publish" = yes ] && [ "$tier" = heavy ]; then
  printf 'Waiting for heavy evidence in %s (timeout %ss).\n' "$evidence" "$evidence_timeout" >&2
fi
[ "$(sha256 "$dmg")" = "$digest" ] || die 'candidate DMG changed during acceptance'
python3 -I "$ROOT/scripts/release-acceptance.py" --plist "$work/bundle.plist" --runtime-manifest "$work/runtime-manifest.json" --commit "$commit" \
  --dmg "$name" --digest "$digest" --rust "$rust_version" --cargo-lock "$cargo_pin" \
  "${acceptance[@]}" >"$work/release-acceptance.json"
[ "$(sha256 "$dmg")" = "$digest" ] || die 'candidate DMG changed during acceptance'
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
  paths=("$out/$name" "$out/SHA256SUMS")
  [ "$(sha256 "$out/$name")" = "$digest" ] || die 'candidate DMG changed before upload'
  row="$(release_rows)" || die 'unable to check existing releases'
  [ -z "$row" ] || die "release already exists: $tag"
  verify_latest_version
  verify_release_checkout
  tag_attempted=yes
  git tag -a "$tag" "$commit" --no-sign -m "$tag_message"
  tag_oid="$(git rev-parse --verify "$ref")"
  printf '%s\n' "$tag_oid" >"$work/tag-oid"
  mv "$work/tag-oid" "$out/tag-oid"
  push_tag || die 'unable to push the release tag'
  [ "$(remote_tag)" = "$tag_oid"$'\t'"$ref" ] || die 'remote annotated tag does not match'
  release_attempted=yes
  # GitHub accepts several drafts for one tag, so the upload is never repeated here. After a network error the
  # checks below accept only a complete draft; anything less rolls back and leaves the candidate to --resume.
  github_write gh release create "$tag" --verify-tag --draft "${prerelease[@]+"${prerelease[@]}"}" --title "cchouse $tag" \
    --notes-file "$draft_notes" "${paths[@]}" --repo "github.com/$repo" || [ "$?" -eq 75 ] || die 'unable to upload the release draft'
  promote_draft || die 'unable to publish verified draft'
  promoted=yes
  echo "published verified DMG $out/$name ($commit)"
else
  echo "dry-run verified DMG $out/$name ($commit)"
fi
