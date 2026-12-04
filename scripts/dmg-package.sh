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

package_dmg() {
  local app="$1" dmg="$2" payload="$3" identity="$4" profile="$5" before_sign="$6"
  local notice helper binary stage_app="$payload/cchouse.app"
  local timestamp=(--timestamp=none)
  [ -z "$profile" ] || timestamp=(--timestamp)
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
    sign_release_artifact --force --sign "$identity" --options runtime "${timestamp[@]}" "$binary"
  done
  sign_release_artifact --force --sign "$identity" --options runtime "${timestamp[@]}" \
    --entitlements "$ROOT/app/Resources/cchouse.entitlements" "$stage_app"
  codesign --verify --deep --strict "$stage_app"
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
    xcrun stapler staple "$dmg"
  fi
  hdiutil verify "$dmg" >/dev/null
}
