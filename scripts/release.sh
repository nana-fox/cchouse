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
  echo '       [--tier heavy] [--evidence-timeout SECONDS (default 3600)]'
  echo '       --publish requires --wait-for-m1 --m1-evidence PRIVATE_DIR --notes-file FILE'
}

[ "$#" -gt 0 ] || { usage >&2; exit 2; }
case "$1" in -h|--help) usage; exit 0 ;; esac
version="${1#v}"; shift
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9][A-Za-z0-9.-]*)?$ ]] || die "invalid version: $version"
tag="v$version"
mode="" out="" evidence="" notes="" wait_for_m1=no evidence_timeout=3600 requested_tier=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run|--publish)
      [ -z "$mode" ] || die 'select one release mode'
      mode="$1"; shift ;;
    --out|--m1-evidence|--notes-file)
      [ "$#" -ge 2 ] && [ -n "$2" ] || die "$1 requires a path"
      case "$1" in --out) out="$2" ;; --m1-evidence) evidence="$2" ;; --notes-file) notes="$2" ;; esac
      shift 2 ;;
    --wait-for-m1) wait_for_m1=yes; shift ;;
    --evidence-timeout)
      [ "$#" -ge 2 ] && [[ "$2" =~ ^[1-9][0-9]{0,5}$ ]] || die '--evidence-timeout requires positive seconds'
      evidence_timeout="$2"; shift 2 ;;
    --tier)
      [ "$#" -ge 2 ] && [ "$2" = heavy ] || die '--tier only accepts heavy'
      requested_tier=heavy; shift 2 ;;
    *) die "unknown option: $1" ;;
  esac
done
mode="${mode:---dry-run}"
case "$out" in ''|/*) ;; *) out="$PWD/$out" ;; esac
case "$evidence" in ''|/*) ;; *) evidence="$PWD/$evidence" ;; esac
case "$notes" in ''|/*) ;; *) notes="$PWD/$notes" ;; esac

cd "$ROOT"
. "$ROOT/scripts/dmg-package.sh"
repo=nana-fox/cchouse
ref="refs/tags/$tag"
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
  python3 -I -c 'import sys; sys.exit(tuple(map(int, sys.argv[1].split("."))) < tuple(map(int, sys.argv[2].split("."))))' \
    "$version" "${latest#v}" || die 'candidate version is older than current Latest'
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
if [ "$mode" = --publish ]; then
  [ "$wait_for_m1" = yes ] || die '--publish requires --wait-for-m1'
  [ -n "$notes" ] || die '--publish requires --notes-file'
  [ -n "$evidence" ] && [ -d "$evidence" ] && [ ! -L "$evidence" ] &&
    [ "$(stat -f '%Lp:%u' "$evidence")" = "700:$(id -u)" ] ||
    die '--publish requires a private M1 evidence directory (mktemp -d)'
  [ -z "${CCH_ALLOW_ADHOC+x}" ] || die 'CCH_ALLOW_ADHOC is forbidden for releases'
  identity="${CODESIGN_IDENTITY:-}" profile="${NOTARY_PROFILE:-}" suffix=""
  check_signing_identity "$identity"
  [ -n "$profile" ] || die 'NOTARY_PROFILE is required'
  command -v gh >/dev/null || die 'gh is required for publishing'
  host=github.com
  for remote in "$(git remote get-url --all origin)" "$(git remote get-url --push --all origin)"; do
    case "${remote%.git}" in
      "https://github.com/$repo"|"git@$host:$repo"|"ssh://git@$host/$repo") ;;
      *) die "origin must point to github.com/$repo" ;;
    esac
  done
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
else
  [ -z "$evidence" ] && [ "$wait_for_m1" = no ] || die 'M1 evidence options require --publish'
fi

if [ -n "$notes" ] && { [ ! -f "$notes" ] || ! LC_ALL=C grep -q '[^[:space:]]' "$notes"; }; then
  die '--notes-file must be a non-empty text file'
fi
out="${out:-$ROOT/app/build/releases/$tag$suffix}"
out="${out%/}"
mkdir -p "$(dirname "$out")"
out="$(cd "$(dirname "$out")" && pwd -P)/$(basename "$out")"
[ ! -e "$out" ] && [ ! -L "$out" ] || die "output directory already exists: $out"
lock="$out.lock"
mkdir "$lock" || die 'another release is using the output directory'
work="" build_work="" mnt="" tag_oid="" tag_attempted=no release_attempted=no promoted=no placed=no
release_log="" phase=preflight phase_start=$started phase_times=""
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
  if [ -n "$requested_tier" ]; then args+=(--tier heavy); fi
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
rollback() {
  local row id draft owned remote rc
  if [ "$release_attempted" = yes ]; then
    row="$(release_rows)" || return 1
    if [ -n "$row" ]; then
      [[ "$row" != *$'\n'* ]] || return 1
      IFS=$'\t' read -r id draft owned <<<"$row"
      if [ "$owned" = true ]; then
        [[ "$id" =~ ^[0-9]+$ ]] || return 1
        # A lost response from promotion can leave a fully verified public release.
        # Keep its attachments and tag intact.
        if [ "$draft" = false ]; then
          echo "release: verified $tag is already public" >&2
          promoted=yes
          return 0
        fi
        [ "$draft" = true ] || return 1
        gh api --hostname github.com --method DELETE "repos/$repo/releases/$id" || return 1
      fi
    fi
  fi
  if remote="$(remote_tag)"; then
    if [ "$remote" = "$tag_oid"$'\t'"$ref" ]; then
      git push --no-follow-tags --force-with-lease="$ref:$tag_oid" origin ":$ref" || return 1
    fi
  else
    rc=$?
    [ "$rc" -eq 2 ] || return 1
  fi
  if [ "$(git rev-parse --verify "$ref" 2>/dev/null)" = "$tag_oid" ]; then
    git update-ref -d "$ref" "$tag_oid" || return 1
  fi
}
cleanup() {
  local status=$? mounts
  trap '' HUP INT TERM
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
      if mv "$release_log" "$out/release.log"; then release_log="$out/release.log"; else status=1; fi
    fi
    echo "Release log: $release_log"
    if [ "$promoted" = yes ]; then
      printf '| %s | %s | %ss | %s |\n' "$tag" "$tier" "$elapsed" "$phase_times" >>"$ROOT/docs/releases/耗时.md" ||
        { echo 'release: published successfully, but failed to record release timing' >&2; status=1; }
    fi
  fi
  rmdir "$lock" || status=1
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

release_log="$(mktemp "$out.release.XXXXXX")"
printf '%s START %s (%s %s)\n' "$started_at" "$phase" "$tag" "$mode" >"$release_log"
classification="$(classify_release)"
tier="$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["tier"])' <<<"$classification")"
case "$tier" in heavy|light) ;; *) die 'invalid release tier' ;; esac
printf 'Release tier %s\n' "$classification" | tee -a "$release_log"
if [ "$tier" = heavy ]; then
  [ "$(plist "$source_plist" CFBundleShortVersionString)" = "$version" ] || die "Info.plist version must be $version"
fi
if [ "$mode" = --publish ]; then
  ci_run="$(verify_ci)"
  verify_latest_version
fi
bash "$ROOT/scripts/privacy-audit.sh" || die 'worktree privacy audit failed'

work="$(mktemp -d "$(dirname "$out")/cch-release.XXXXXX")"
if [ "$tier" = light ]; then
  previous_commit="$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["previous_commit"])' <<<"$classification")"
  [[ "$previous_commit" =~ ^[a-f0-9]{40}$ ]] || die 'light requires a verified public release baseline'
  git show "$previous_commit:app/Resources/Info.plist" >"$work/previous.plist"
fi
marker="cchouse-release-$(basename "$work")-$commit"
draft_notes="$work/release-notes.md"
if [ -n "$notes" ]; then
  cp "$notes" "$draft_notes"
  LC_ALL=C grep -q '[^[:space:]]' "$draft_notes" || die '--notes-file must be a non-empty text file'
  bash "$ROOT/scripts/privacy-audit.sh" --text "$draft_notes" || die 'release notes privacy audit failed'
  printf '\n\n<!-- %s -->\n' "$marker" >>"$draft_notes"
fi
artifacts="$work/candidate"
mkdir "$artifacts"
name="cchouse-$tag-arm64$suffix.dmg"
dmg="$artifacts/$name"

begin_phase rust-build
echo '== Clean Rust build'
build_work="$(mktemp -d /tmp/cch-release-build.XXXXXX)"
rust_target="$build_work/target"
marker_file="$build_work/rust-build-start"
touch "$marker_file"
encoded_flags="$(printf '%s\037%s\037%s\037%s' '-Dwarnings' "--remap-path-prefix=$HOME=/home" "--remap-path-prefix=$ROOT=/src" "--remap-path-prefix=$build_work=/release")"
export CARGO_PROFILE_RELEASE_STRIP=none
export RUSTC="$(command -v rustc)"
rust_version="$("$RUSTC" --version)"
cargo_pin="$(sha256 "$ROOT/rust/Cargo.lock")"
CARGO_ENCODED_RUSTFLAGS="$encoded_flags" cargo build --manifest-path "$ROOT/rust/Cargo.toml" --locked --release --target aarch64-apple-darwin \
  --target-dir "$rust_target" --package cch-gateway --package cch-nethelper --lib --bins
export CCH_GATEWAY_LIB_DIR="$rust_target/aarch64-apple-darwin/release"
export CCH_RELEASE_BUILD_MARKER="$marker_file"
export CCH_NETHELPER="$CCH_GATEWAY_LIB_DIR/cch-nethelper"
export CCHOUSE_HOME="$build_work/test-home"

if [ "$tier" = heavy ] || [ "$mode" = --dry-run ]; then
  begin_phase tests
  echo '== Tests and privacy audit'
  bash "$ROOT/scripts/release-test-stage.sh"
else
  begin_phase clean
  # The matching main push CI covers tests for light. Still discard all local build products.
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
begin_phase image-check
# The review sees the bytes produced after signing and, for publish, stapling.
digest="$(sha256 "$dmg")"
chmod a-w "$dmg"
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
if [ "$mode" = --publish ]; then
  codesign --verify -R="$release_requirement" "$bundled_app"
  codesign --verify -R="$release_requirement" "$dmg"
  xcrun stapler validate "$dmg"
  spctl --assess --type open --context context:primary-signature "$dmg"
fi
if [ "$tier" = heavy ]; then
  begin_phase base-smoke
  bash "$ROOT/scripts/release-smoke.sh" "$bundled_app" 2>&1 | tee "$artifacts/release-smoke.log"
fi
cp "$dmg_plist" "$work/bundle.plist"
hdiutil detach "$mnt" -quiet
mnt=""

printf 'Candidate %s\nSHA-256 %s\n' "$dmg" "$digest"
acceptance=(--tier "$tier")
if [ "$mode" = --publish ]; then
  acceptance+=(--team "$release_team_id" --ci-run "$ci_run" --wait-timeout "$evidence_timeout")
fi
if [ "$tier" = light ]; then
  begin_phase base-smoke
  if [ "$mode" = --dry-run ]; then
    evidence="$work/evidence"
    mkdir "$evidence"
  fi
  if [ ! -e "$evidence/release-smoke.json" ] && [ ! -L "$evidence/release-smoke.json" ]; then
    bash "$ROOT/scripts/release-smoke.sh" --dmg "$dmg" --previous-plist "$work/previous.plist" \
      --receipt "$evidence/release-smoke.json" 2>&1 | tee "$artifacts/release-smoke.log"
  else
    printf 'Smoke receipt supplied in the evidence directory.\n' >"$artifacts/release-smoke.log"
  fi
  acceptance+=(--evidence "$evidence" --previous-plist "$work/previous.plist" --report-out "$artifacts/release-smoke.json")
elif [ "$mode" = --publish ]; then
  acceptance+=(--evidence "$evidence" --report-out "$artifacts/m1-gate.md")
fi
begin_phase acceptance
if [ "$mode" = --publish ]; then
  printf 'Waiting for %s evidence in %s (timeout %ss).\n' "$tier" "$evidence" "$evidence_timeout" >&2
fi
[ "$(sha256 "$dmg")" = "$digest" ] || die 'candidate DMG changed during acceptance'
python3 -I "$ROOT/scripts/release-acceptance.py" --plist "$work/bundle.plist" --commit "$commit" \
  --dmg "$name" --digest "$digest" --rust "$rust_version" --cargo-lock "$cargo_pin" \
  "${acceptance[@]}" >"$artifacts/release-acceptance.json"
[ "$(sha256 "$dmg")" = "$digest" ] || die 'candidate DMG changed during acceptance'
printf '%s  %s\n' "$digest" "$name" >"$artifacts/SHA256SUMS"
verify_release_checkout
[ ! -e "$out" ] && [ ! -L "$out" ] || die 'output directory already exists'
mv "$artifacts" "$out"
placed=yes

if [ "$mode" = --publish ]; then
  begin_phase draft-upload
  report_asset=m1-gate.md
  if [ "$tier" = light ]; then report_asset=release-smoke.json; fi
  assets=("$name" SHA256SUMS release-smoke.log release-acceptance.json "$report_asset")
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
  tag_message="$(printf 'cchouse %s\n\n%s' "$tag" "$marker")"
  tag_attempted=yes
  git tag -a "$tag" "$commit" --no-sign -m "$tag_message"
  tag_oid="$(git rev-parse --verify "$ref")"
  git push --no-follow-tags --force-with-lease="$ref:" origin "$ref:$ref"
  [ "$(remote_tag)" = "$tag_oid"$'\t'"$ref" ] || die 'remote annotated tag does not match'
  release_attempted=yes
  gh_release create "$tag" --verify-tag --draft "${prerelease[@]+"${prerelease[@]}"}" --title "cchouse $tag" --notes-file "$draft_notes" "${paths[@]}"
  row="$(release_rows)" || die 'unable to locate release draft'
  IFS=$'\t' read -r id draft owned <<<"$row"
  [[ "$row" != *$'\n'* && "$id" =~ ^[0-9]+$ && "$draft" = true && "$owned" = true ]] || die 'unable to identify owned release draft'
  begin_phase draft-readback
  mkdir "$work/downloads"
  gh_release download "$tag" --dir "$work/downloads" "${patterns[@]}"
  for i in "${!assets[@]}"; do
    asset="${assets[$i]}"
    [ "$(sha256 "$work/downloads/$asset")" = "${expected[$i]}" ] || die "downloaded $asset SHA-256 mismatch"
  done
  [ "$(remote_tag)" = "$tag_oid"$'\t'"$ref" ] || die 'remote tag changed before promotion'
  verify_latest_version
  remote_notes="$(gh api --hostname github.com "repos/$repo/releases/$id" --jq .body)" ||
    die 'unable to read back draft release notes'
  [ "$remote_notes" = "$(cat "$draft_notes")" ] || die 'draft release notes changed on readback'
  verify_tier_baseline
  begin_phase promotion
  if ! gh api --hostname github.com --method PATCH "repos/$repo/releases/$id" -F draft=false -f "make_latest=$make_latest" --silent; then
    [ "$(release_rows)" = "$id"$'\tfalse\ttrue' ] || die 'unable to publish verified draft'
  fi
  promoted=yes
  echo "published verified DMG $out/$name ($commit)"
else
  echo "dry-run verified DMG $out/$name ($commit)"
fi
