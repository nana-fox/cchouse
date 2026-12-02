#!/usr/bin/env python3
"""Writes base/manifest.json for guest-image/build.sh.

Every value arrives via argv and is validated here; nothing is interpolated into source code.
CLAUDE_VER comes from the builder VM's serial log, i.e. from the guest: treat it as hostile.

  write-manifest.py OUT NAME IMAGE_NAME IMAGE_SHA512 RAW_SHA256 RAW_SIZE EFI_SHA256 GUESTD_SHA256
                    CLAUDE_VER CLAUDE_PIN INCLUDE_HOST_KEYS
"""
import datetime
import json
import os
import re
import sys

HEX = {"sha512": re.compile(r"\A[0-9a-f]{128}\Z"), "sha256": re.compile(r"\A[0-9a-f]{64}\Z")}
NAME = re.compile(r"\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\Z")
# `claude --version` prints e.g. "2.1.333 (Claude Code)".
# Features of this image the app gates on (app/Sources/CCHCore/BaseManifest.swift). Fixed here, never from argv:
#   share_bind   — /mnt/share bound to /home/claude/share (fstab + cch-guestd), folders at ~/share/<alias>
#   netmode_dhcp — cch-netmode.service: DHCP on the VZNAT NIC of a host_direct account
CAPABILITIES = ["netmode_dhcp", "share_bind"]
CLAUDE_VER = re.compile(r"\A[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,6}(?:-[0-9A-Za-z.]{1,32})?(?: \(Claude Code\))?\Z")
CLAUDE_PIN = re.compile(r"\A[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,6}\Z")


def fail(msg):
    sys.stderr.write("write-manifest: %s\n" % msg)
    sys.exit(2)


def need(value, pattern, what):
    if not pattern.match(value):
        fail("invalid %s" % what)  # never echo the value: it may be attacker-controlled
    return value


def main(argv):
    if len(argv) != 12:
        fail("usage: OUT NAME IMAGE_NAME IMAGE_SHA512 RAW_SHA256 RAW_SIZE EFI_SHA256 "
             "GUESTD_SHA256 CLAUDE_VER CLAUDE_PIN INCLUDE_HOST_KEYS")
    out, name, image, image_sha, raw_sha, raw_size, efi_sha, guestd_sha, claude_ver, pin, include_keys = argv[1:]
    need(name, NAME, "name")
    need(image, NAME, "image name")
    need(image_sha, HEX["sha512"], "image sha512")
    for v, what in ((raw_sha, "disk sha256"), (efi_sha, "efi sha256"), (guestd_sha, "cch-guestd sha256")):
        need(v, HEX["sha256"], what)
    if not re.match(r"\A[0-9]{1,15}\Z", raw_size):
        fail("invalid disk size")
    need(pin, CLAUDE_PIN, "claude install version")
    baked = claude_ver != "on_first_use"
    if baked:
        need(claude_ver, CLAUDE_VER, "claude version")
        if claude_ver not in (pin, pin + " (Claude Code)"):
            fail("installed claude version differs from the pin")
    if include_keys not in ("0", "1"):
        fail("invalid host SSH key policy")
    now = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)
    manifest = {
        "name": name,
        "version": now.strftime("13.%Y%m%d.%H%M"),
        "built_at": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "debian_image": {"name": image, "sha512": image_sha},
        "disk": {"file": name + ".raw", "sha256": raw_sha, "size_bytes": int(raw_size)},
        "efi": {"file": name + ".efi", "sha256": efi_sha},
        "cch_guestd_sha256": guestd_sha,
        "claude_code_version": claude_ver if baked else None,
        "claude_code_install_version": pin,
        "release_policy": {"host_ssh_keys_included": include_keys == "1", "claude_code_baked": baked},
        "network": {"address": "10.98.0.2/24", "gateway": "10.98.0.1", "dns": "10.98.0.1", "ipv6": False},
        "capabilities": CAPABILITIES,
    }
    tmp = out + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(manifest, f, indent=2)
        f.write("\n")
    os.replace(tmp, out)


if __name__ == "__main__":
    main(sys.argv)
