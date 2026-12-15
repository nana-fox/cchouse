#!/usr/bin/env python3
"""Determine CI test scope for pull_request and main push events."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import PurePosixPath
import plistlib
import re
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from xml.etree import ElementTree
from xml.parsers.expat import ExpatError


INFO_PLIST = "app/Resources/Info.plist"
RELEASE_BUNDLE_ID = "com.cchouse.app"
HEX40 = re.compile(r"^[a-f0-9]{40}$")
VERSION_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9][A-Za-z0-9.-]*)?$")
BUILD_RE = re.compile(r"^[1-9][0-9]*$")
REPO_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
MAX_ANCESTOR_HOPS = 10

NATIVE_SCRIPTS = frozenset({
    "scripts/ci-native.sh",
    "scripts/ci-scope.py",
    "scripts/with-case-sensitive-apfs.sh",
})
SCRIPT_EXACT_PATHS = frozenset({
    "scripts/githooks/pre-commit",
    "scripts/release-tier-allowlist.txt",
})
FAST_PUSH_SCOPES = frozenset({"docs", "version-bump", "scripts"})

MAC_SHELL_PREFIXES = (
    "scripts/",
    "app/scripts/",
    "app/Resources/",
    ".github/",
    "guest-image/scripts/",
)
MAC_SHELL_EXACT_PATHS = frozenset({
    "install.sh",
    "app/Sources/CCHCore/BaseManifest.swift",
    "guest-image/files/claude",
})
# Guest shell tests verified in the Linux lane (kept in sync with run-shell-tests.py).
LINUX_GUEST_SHELL_TESTS = frozenset({
    "guest-image/tests/test-color-scheme.sh",
    "guest-image/tests/test-desktop-package.sh",
    "guest-image/tests/test-display-scale.sh",
    "guest-image/tests/test-guest-scripts.sh",
    "guest-image/tests/test-ime-bridge.sh",
    "guest-image/tests/test-initramfs-fsck.sh",
})

REQUIRED_FULL_STEPS = (
    ("Preflight & privacy", "Audit the worktree"),
    ("Preflight & privacy", "Audit commit history"),
    ("Shell checks (Linux)", "Run Linux shell tests"),
    ("Linux guest daemon", "Test Linux guestd with systemd cgroup delegation"),
    ("Linux guest daemon", "Lint Linux guestd and its tests"),
)


class UniquePlistDict(dict):
    def __setitem__(self, key, value):
        if key in self:
            raise ValueError("duplicate plist key")
        super().__setitem__(key, value)


def release_plist_fields(raw: bytes) -> dict:
    fields = plistlib.loads(raw, dict_type=UniquePlistDict)
    if not isinstance(fields, dict) or fields.get("CFBundleIdentifier") != RELEASE_BUNDLE_ID:
        raise ValueError("unexpected bundle identifier")
    for key, pattern in (
        ("CFBundleShortVersionString", VERSION_RE),
        ("CFBundleVersion", BUILD_RE),
    ):
        value = fields.get(key)
        if not isinstance(value, str) or not pattern.fullmatch(value):
            raise ValueError(f"invalid {key}")
    return fields


def validate_worktree_plist() -> None:
    with open(INFO_PLIST, "rb") as source:
        raw = source.read()
    release_plist_fields(raw)
    if raw.startswith(b"bplist00"):
        return

    # plistlib skips unknown XML elements and accepts multiple top-level values.
    document = ElementTree.fromstring(raw)
    if document.tag != "plist" or len(document) != 1 or document[0].tag != "dict":
        raise ValueError("expected one top-level plist dictionary")
    scalar_tags = {"key", "string", "data", "date", "integer", "real", "true", "false"}
    for node in document.iter():
        if node is document or node.tag in {"dict", "array"}:
            if (node.text or "").strip():
                raise ValueError("unexpected text in plist container")
        elif node.tag not in scalar_tags or len(node):
            raise ValueError("invalid plist element")
        if (node.tail or "").strip():
            raise ValueError("unexpected text after plist element")


def version_only(base: str, head: str) -> bool:
    try:
        def nonversion_fields(revision: str) -> bytes:
            raw = subprocess.check_output(
                ["git", "show", f"{revision}:{INFO_PLIST}"],
                stderr=subprocess.DEVNULL,
                timeout=30,
            )
            fields = release_plist_fields(raw)
            del fields["CFBundleShortVersionString"], fields["CFBundleVersion"]
            return plistlib.dumps(fields, fmt=plistlib.FMT_BINARY)

        return nonversion_fields(base) == nonversion_fields(head)
    except (
        ValueError,
        KeyError,
        AttributeError,
        TypeError,
        ExpatError,
        plistlib.InvalidFileException,
        subprocess.SubprocessError,
    ):
        return False


def is_doc(path: str) -> bool:
    return (
        not PurePosixPath(path).name.startswith("README")
        and not path.startswith(("docs/ux/", "docs/contracts/"))
        and (
            path.startswith("docs/")
            and path.endswith((".md", ".html", ".png"))
            or "/" not in path
            and path.endswith(".md")
        )
    )


def is_readme_doc(path: str) -> bool:
    name = PurePosixPath(path).name
    return (
        name.startswith("README")
        and path.endswith(".md")
        and not path.startswith(("docs/ux/", "docs/contracts/"))
        and ("/" not in path or path.startswith("docs/"))
    )


def is_script(path: str) -> bool:
    if path in NATIVE_SCRIPTS:
        return False
    if path in SCRIPT_EXACT_PATHS:
        return True
    return path.startswith(("scripts/", "guest-image/tests/")) and path.endswith((".sh", ".py"))


def needs_mac_shell(path: str) -> bool:
    if path in MAC_SHELL_EXACT_PATHS or path.startswith(MAC_SHELL_PREFIXES):
        return True
    if (
        path.startswith("guest-image/tests/")
        and path.endswith(".sh")
        and PurePosixPath(path).name.startswith("test-")
    ):
        return path not in LINUX_GUEST_SHELL_TESTS
    return False


def classify_range_details(base: str, head: str, *, allow_swift: bool) -> tuple[str, bool]:
    raw = subprocess.check_output(
        [
            "git",
            "diff",
            "--no-ext-diff",
            "--no-renames",
            "--ignore-submodules=none",
            "--raw",
            "-z",
            base,
            head,
            "--",
        ],
        timeout=30,
    )
    fields = raw.split(b"\0")[:-1]
    if not fields or len(fields) % 2 != 0:
        return "full", True
    entries: list[tuple[set[bytes], str]] = []
    for metadata, raw_path in zip(fields[::2], fields[1::2]):
        parts = metadata.split()
        if len(parts) != 5 or not parts[0].startswith(b":") or parts[4] not in {b"A", b"M", b"D"}:
            return "full", True
        modes = {parts[0][1:], parts[1]} - {b"000000"}
        if not modes:
            return "full", True
        path = raw_path.decode()
        if not path or path.startswith("/") or ".." in PurePosixPath(path).parts:
            return "full", True
        entries.append((modes, path))

    all_plain_files = all(modes == {b"100644"} for modes, _ in entries)
    all_regular_files = all(modes in ({b"100644"}, {b"100755"}) for modes, _ in entries)
    paths = [path for _, path in entries]
    mac_shell = (not all_regular_files) or any(needs_mac_shell(path) for path in paths)

    if all_plain_files and all(is_doc(path) for path in paths):
        return "docs", mac_shell
    if (
        all_plain_files
        and INFO_PLIST in paths
        and all(path == INFO_PLIST or is_doc(path) for path in paths)
        and version_only(base, head)
    ):
        return "version-bump", mac_shell
    if all(
        (is_script(path) and modes in ({b"100644"}, {b"100755"}))
        or ((is_doc(path) or is_readme_doc(path)) and modes == {b"100644"})
        for modes, path in entries
    ):
        return "scripts", mac_shell
    if allow_swift and all_plain_files and all(
        path.endswith(".swift")
        and path.startswith(("app/Sources/", "app/Tests/", "cli/Sources/", "cli/Tests/"))
        for path in paths
    ):
        return "swift", mac_shell
    return "full", mac_shell


def classify_range(base: str, head: str, *, allow_swift: bool) -> str:
    return classify_range_details(base, head, allow_swift=allow_swift)[0]


def first_parent(commit: str) -> str | None:
    try:
        out = subprocess.check_output(
            ["git", "rev-parse", "--verify", f"{commit}^1"],
            stderr=subprocess.DEVNULL,
            timeout=30,
        )
        sha = out.decode().strip()
        return sha if HEX40.fullmatch(sha) else None
    except subprocess.SubprocessError:
        return None


def find_code_anchor(push_before: str) -> str | None:
    cur = push_before
    for _ in range(MAX_ANCESTOR_HOPS):
        parent = first_parent(cur)
        if not parent:
            return None
        kind = classify_range(parent, cur, allow_swift=False)
        if kind not in FAST_PUSH_SCOPES:
            return cur
        cur = parent
    return None


def api_base_url() -> str | None:
    raw = (os.environ.get("GITHUB_API_URL") or "https://api.github.com").strip().rstrip("/")
    parsed = urllib.parse.urlsplit(raw)
    if parsed.scheme == "https" and parsed.netloc:
        return raw
    if parsed.scheme == "http" and parsed.hostname in ("127.0.0.1", "localhost", "::1"):
        return raw
    return None


def api_get_json(url: str, token: str) -> dict:
    req = urllib.request.Request(
        url,
        headers={
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {token}",
            "X-GitHub-Api-Version": "2022-11-28",
        },
    )
    with urllib.request.urlopen(req, timeout=10) as resp:
        if resp.status != 200:
            raise ValueError(f"unexpected HTTP status {resp.status}")
        return json.loads(resp.read().decode("utf-8"))


def has_verified_full_main_ci(anchor_sha: str) -> bool:
    token = os.environ.get("GH_TOKEN", "").strip()
    repo = os.environ.get("GITHUB_REPOSITORY", "").strip()
    base_url = api_base_url()
    if not token or not REPO_RE.fullmatch(repo) or not base_url:
        return False

    try:
        runs_url = (
            f"{base_url}/repos/{repo}/actions/workflows/ci.yml/runs"
            f"?branch=main&event=push&head_sha={anchor_sha}&status=completed&per_page=10"
        )
        runs_data = api_get_json(runs_url, token)
        runs = runs_data.get("workflow_runs")
        if not isinstance(runs, list):
            return False

        for run in runs:
            if not isinstance(run, dict):
                continue
            if (
                run.get("head_sha") != anchor_sha
                or run.get("head_branch") != "main"
                or run.get("event") != "push"
                or run.get("status") != "completed"
                or run.get("conclusion") != "success"
            ):
                continue
            run_id = run.get("id")
            if not isinstance(run_id, int) or isinstance(run_id, bool) or run_id <= 0:
                continue

            jobs_url = f"{base_url}/repos/{repo}/actions/runs/{run_id}/jobs?per_page=100"
            jobs_data = api_get_json(jobs_url, token)
            jobs = jobs_data.get("jobs")
            if not isinstance(jobs, list):
                continue
            by_name = {
                job.get("name"): job
                for job in jobs
                if isinstance(job, dict) and isinstance(job.get("name"), str)
            }
            if all(
                (job := by_name.get(job_name)) is not None
                and job.get("status") == "completed"
                and job.get("conclusion") == "success"
                and any(
                    isinstance(step, dict)
                    and step.get("name") == step_name
                    and step.get("status") == "completed"
                    and step.get("conclusion") == "success"
                    for step in (job.get("steps") or [])
                )
                for job_name, step_name in REQUIRED_FULL_STEPS
            ):
                return True
        return False
    except (OSError, ValueError, KeyError, TypeError, json.JSONDecodeError, urllib.error.URLError):
        return False


def scope() -> tuple[str, bool]:
    event_name = os.environ.get("EVENT_NAME", "")
    try:
        if event_name == "pull_request":
            pr_base = os.environ.get("PR_BASE", "")
            pr_head = os.environ.get("PR_HEAD", "")
            if not (HEX40.fullmatch(pr_base) and HEX40.fullmatch(pr_head)):
                return "full", True
            bases = subprocess.check_output(
                ["git", "merge-base", "--all", pr_base, pr_head],
                timeout=30,
            ).splitlines()
            if len(bases) != 1:
                return "full", True
            return classify_range_details(bases[0].decode(), pr_head, allow_swift=True)

        if event_name == "push":
            base = os.environ.get("PUSH_BEFORE", "")
            head = os.environ.get("PUSH_AFTER", "")
            if not (HEX40.fullmatch(base) and HEX40.fullmatch(head)) or base == "0" * 40:
                return "full", True
            subprocess.check_call(
                ["git", "merge-base", "--is-ancestor", base, head],
                stderr=subprocess.DEVNULL,
                timeout=30,
            )
            push_kind = classify_range(base, head, allow_swift=False)
            if push_kind not in FAST_PUSH_SCOPES:
                return "full", True
            anchor = find_code_anchor(base)
            if not anchor:
                return "full", True
            anchor_kind = classify_range(anchor, head, allow_swift=False)
            if anchor_kind not in FAST_PUSH_SCOPES:
                return "full", True
            if not has_verified_full_main_ci(anchor):
                return "full", True
            return anchor_kind, True

        return "full", True
    except (OSError, ValueError, subprocess.SubprocessError):
        return "full", True


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--validate-plist", action="store_true", help=f"validate the checked-out {INFO_PLIST}")
    if parser.parse_args().validate_plist:
        try:
            validate_worktree_plist()
        except (OSError, ValueError, ExpatError, ElementTree.ParseError, plistlib.InvalidFileException) as error:
            sys.exit(f"{INFO_PLIST}: {error}")
        print(f"{INFO_PLIST}: OK")
    else:
        kind, mac_shell = scope()
        print(f"kind={kind}")
        print(f"mac_shell={'true' if mac_shell else 'false'}")
