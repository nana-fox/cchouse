#!/usr/bin/env bash
# Shared image assembly. Callers own the workspace, output name and publication.
release_bundle_id=com.cchouse.app
release_team_id=LTLULSL8A2
release_requirement="anchor apple generic and identifier \"$release_bundle_id\" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$release_team_id\""

check_signing_identity() {
  local identity="$1"
  if [[ "$identity" != "Developer ID Application" && "$identity" != "Developer ID Application: "?* &&
        ! "$identity" =~ ^[[:xdigit:]]{40}$ ]]; then
    die 'CODESIGN_IDENTITY must select a Developer ID Application certificate'
  fi
}

sign_release_artifact() {
  local arg
  for arg in "$@"; do
    if [ "$arg" = --timestamp ]; then
      python3 -I "$ROOT/scripts/release-network.py" sign "$@"
      return
    fi
  done
  codesign "$@"
}

verify_app_signatures() {
  local app="$1" identity="$2"
  python3 -I - "$app" "$identity" "$release_team_id" <<'PY'
from __future__ import annotations

import os
from pathlib import Path
import re
import struct
import subprocess
import sys

app = Path(sys.argv[1])
identity = sys.argv[2]
expected_team_id = sys.argv[3]
require_release = identity != "-"

THIN_MACHO_MAGICS = {
    bytes.fromhex("feedface"),
    bytes.fromhex("cefaedfe"),
    bytes.fromhex("feedfacf"),
    bytes.fromhex("cffaedfe"),
}
FAT_MACHO_BE_MAGICS = {bytes.fromhex("cafebabe"), bytes.fromhex("cafebabf")}
FAT_MACHO_LE_MAGICS = {bytes.fromhex("bebafeca"), bytes.fromhex("bfbafeca")}
CODE_DIR_RE = re.compile(r"^CodeDirectory\b.*\bflags=0x[0-9a-fA-F]+\(([^)]*)\)")


def is_macho(path):
    try:
        with path.open("rb") as stream:
            header = stream.read(8)
    except OSError as error:
        raise RuntimeError(f"unable to read {path}: {error}") from error
    if len(header) < 4:
        return False
    magic = header[:4]
    if magic in THIN_MACHO_MAGICS:
        return True
    if len(header) < 8:
        return False
    if magic in FAT_MACHO_BE_MAGICS:
        nfat = struct.unpack(">I", header[4:8])[0]
        return 1 <= nfat <= 32
    if magic in FAT_MACHO_LE_MAGICS:
        nfat = struct.unpack("<I", header[4:8])[0]
        return 1 <= nfat <= 32
    return False


if not app.is_dir():
    sys.exit(f"app signature gate: missing app bundle {app}")

mach_os = []
for dirpath, dirs, files in os.walk(app, followlinks=False):
    current = Path(dirpath)
    rel_dir = current.relative_to(app)
    for name in list(dirs) + list(files):
        if name == "XPCServices":
            rel = (rel_dir / name).as_posix()
            sys.exit(f"app signature gate: unexpected XPCServices entry in app bundle: {rel}")
    if rel_dir == Path("Contents/Resources") and "guest" in dirs:
        dirs.remove("guest")
    dirs.sort()
    for name in sorted(files):
        candidate = current / name
        if candidate.is_symlink() or not candidate.is_file():
            continue
        if is_macho(candidate):
            mach_os.append(candidate)

if not mach_os:
    sys.exit(f"app signature gate: no Mach-O binaries found in {app}")

batch_verify = subprocess.run(
    ["codesign", "--verify", "--strict", *(str(m) for m in mach_os)],
    capture_output=True,
    text=True,
)
if batch_verify.returncode != 0:
    for macho in mach_os:
        rel = macho.relative_to(app).as_posix()
        single = subprocess.run(["codesign", "--verify", "--strict", str(macho)], capture_output=True, text=True)
        if single.returncode != 0:
            sys.exit(f"app signature gate: invalid code signature: {rel}")
    sys.exit("app signature gate: invalid code signature")

for macho in mach_os:
    rel = macho.relative_to(app).as_posix()
    proc = subprocess.run(["codesign", "-dv", str(macho)], capture_output=True, text=True)
    output = "\n".join(part for part in (proc.stdout, proc.stderr) if part)
    if proc.returncode != 0:
        sys.exit(f"app signature gate: unsigned or invalid code signature: {rel}")
    lines = output.splitlines()
    flags = None
    team_id = None
    has_timestamp = False
    is_adhoc = False
    for line in lines:
        match = CODE_DIR_RE.match(line)
        if match:
            flags = [item.strip() for item in match.group(1).split(",") if item.strip()]
            if "adhoc" in flags:
                is_adhoc = True
        elif line.strip() == "Signature=adhoc":
            is_adhoc = True
        elif line.startswith("TeamIdentifier="):
            team_id = line.split("=", 1)[1].strip()
        elif line.startswith("Timestamp=") and line.split("=", 1)[1].strip():
            has_timestamp = True
    if require_release:
        if is_adhoc:
            sys.exit(f"app signature gate: ad-hoc signature is forbidden for release: {rel}")
        if flags is None or "runtime" not in flags:
            sys.exit(f"app signature gate: missing hardened runtime flag: {rel}")
        if team_id != expected_team_id:
            sys.exit(
                f"app signature gate: unexpected TeamIdentifier (got {team_id!r}, expected {expected_team_id!r}): {rel}"
            )
        if not has_timestamp:
            sys.exit(f"app signature gate: missing secure timestamp: {rel}")
    elif flags is None:
        sys.exit(f"app signature gate: unsigned or invalid code signature: {rel}")
PY
}

package_dmg() {
  local app="$1" dmg="$2" payload="$3" identity="$4" profile="$5" before_sign="$6"
  local notice helper binary stage_app="$payload/cchouse.app"
  local timestamp=(--timestamp=none)
  [ -z "$profile" ] || timestamp=(--timestamp)
  local sign_args=(--force --sign "$identity")
  # Hardened Runtime (Library Validation) rejects embedded Sparkle.framework on ad-hoc builds
  # (TeamIdentifier=not set); keep it mandatory for every signed release identity.
  [ "$identity" = - ] || sign_args+=(--options runtime)
  sign_args+=("${timestamp[@]}")
  (cd "$ROOT" && "$ROOT/scripts/privacy-audit.sh") || die 'privacy audit failed; packaging stopped'
  [ "$(uname -s)" = Darwin ] || die 'macOS required'
  binary="$app/Contents/MacOS/cchouse"
  [ -f "$binary" ] && [ "$(lipo -archs "$binary")" = arm64 ] || die 'missing arm64 app; first build app/build/cchouse.app'
  for notice in LICENSE THIRD_PARTY_NOTICES.md; do
    [ -f "$ROOT/$notice" ] && [ ! -L "$ROOT/$notice" ] || die "missing repository $notice"
  done
  codesign --verify --deep --strict "$app"
  mkdir "$payload"
  ditto "$app" "$stage_app"
  # The App signature seals the guest media and the runtime download pins.
  local resource
  for resource in runtime-manifest.json Packages.gz guest-files/cch-provision.sh guest-files/cch-packages \
                  guest-files/cch-guestd-launch guest-files/cch-guestd.service; do
    [ -f "$stage_app/Contents/Resources/$resource" ] && [ ! -L "$stage_app/Contents/Resources/$resource" ] ||
      die "staged App missing runtime resource: $resource"
  done
  "$ROOT/scripts/privacy-audit.sh" --bundle "$stage_app" || die 'staged App privacy audit failed; packaging stopped'
  ln -s /Applications "$payload/Applications"
  cp "$ROOT/LICENSE" "$ROOT/THIRD_PARTY_NOTICES.md" "$payload/"

  "$before_sign"
  for helper in cch cch-nethelper xray; do
    binary="$stage_app/Contents/Resources/bin/$helper"
    [ -f "$binary" ] && [ ! -L "$binary" ] && [ "$(lipo -archs "$binary")" = arm64 ] || die "missing arm64 $helper"
    sign_release_artifact "${sign_args[@]}" "$binary"
  done
  local sparkle="$stage_app/Contents/Frameworks/Sparkle.framework"
  [ -d "$sparkle" ] && [ ! -L "$sparkle" ] || die 'missing Sparkle.framework'
  [ -f "$sparkle/Versions/B/Autoupdate" ] && [ ! -L "$sparkle/Versions/B/Autoupdate" ] || die 'missing Sparkle Autoupdate'
  [ -d "$sparkle/Versions/B/Updater.app" ] && [ ! -L "$sparkle/Versions/B/Updater.app" ] || die 'missing Sparkle Updater.app'
  [ -f "$sparkle/Versions/B/Sparkle" ] && [ ! -L "$sparkle/Versions/B/Sparkle" ] || die 'missing Sparkle library'
  sign_release_artifact "${sign_args[@]}" "$sparkle/Versions/B/Autoupdate"
  sign_release_artifact "${sign_args[@]}" "$sparkle/Versions/B/Updater.app"
  sign_release_artifact "${sign_args[@]}" "$sparkle"
  sign_release_artifact "${sign_args[@]}" \
    --entitlements "$ROOT/app/Resources/cchouse.entitlements" "$stage_app"
  codesign --verify --deep --strict "$stage_app"
  verify_app_signatures "$stage_app" "$identity" || die 'staged App Mach-O signature gate failed; packaging stopped'
  if [ "$identity" != - ]; then codesign --verify -R="$release_requirement" "$stage_app"; fi

  hdiutil create -quiet -volname cchouse -srcfolder "$payload" -format UDZO "$dmg"
  "$before_sign"
  sign_release_artifact --force --sign "$identity" --identifier "$release_bundle_id" "${timestamp[@]}" "$dmg"
  if [ "$identity" = - ]; then
    codesign --verify "$dmg"
  else
    codesign --verify -R="$release_requirement" "$dmg"
  fi
  if [ -n "$profile" ]; then
    python3 -I "$ROOT/scripts/release-network.py" notarize "$dmg" "$profile"
    python3 -I "$ROOT/scripts/release-network.py" staple "$dmg"
  fi
  hdiutil verify "$dmg" >/dev/null
}
