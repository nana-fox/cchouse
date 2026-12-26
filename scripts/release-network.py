#!/usr/bin/env python3
"""Bounded retries for Developer ID timestamps, Apple notarization and its tickets."""

import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
import uuid

TRANSIENT = re.compile(
    r"connection.{0,30}(?:lost|reset|closed|refused|timed out)|timed out|timeout|"
    r"(?:could not|couldn.t) connect|not connected to the internet|temporarily unavailable|"
    r"NSURLErrorDomain.{0,20}-(?:1001|1003|1004|1005|1006|1009)\b|"
    r"(?:HTTP(?: status(?: code)?)?|status(?: code)?)[: =]+(?:408|429|500|502|503|504)\b",
    re.I,
)
TIMESTAMP_UNAVAILABLE = re.compile(r"timestamp service (?:is )?(?:not available|unavailable)|"
                                   r"timestamp.{0,60}(?:network|timed out|connection)", re.I)


def call(argv, timeout):
    try:
        completed = subprocess.run(argv, capture_output=True, timeout=timeout)
    except subprocess.TimeoutExpired as error:
        return False, error.stdout or b"", "local command timeout"
    return completed.returncode == 0, completed.stdout, completed.stderr.decode(errors="replace").strip()


def document(output):
    try:
        data = json.loads(output)
    except (ValueError, UnicodeError):
        return {}
    return data if isinstance(data, dict) else {}


def submission_id(data):
    value = data.get("id")
    if not isinstance(value, str):
        return None
    try:
        return str(uuid.UUID(value))
    except ValueError:
        return None


def sign(args):
    for attempt in range(3):
        ok, output, error = call(["codesign", *args], timeout=120)
        if ok:
            sys.stdout.buffer.write(output)
            if error:
                print(error, file=sys.stderr)
            return
        if "--timestamp" not in args or not TIMESTAMP_UNAVAILABLE.search(error) or attempt == 2:
            raise RuntimeError(f"codesign failed: {error}")
        print(f"Timestamp service failed, retrying this signature (attempt {attempt + 2}/3)", flush=True)
        time.sleep(2 ** (attempt + 1))


def history_id(notary, name):
    """An empty snapshot can mean the submission has not appeared yet."""
    for attempt in range(3):
        time.sleep(2 ** (attempt + 1))
        ok, output, error = notary("history")
        if not ok:
            if TRANSIENT.search(error):
                continue
            raise RuntimeError(f"notary history failed: {error}")
        rows = document(output).get("history")
        if not isinstance(rows, list) or not all(isinstance(row, dict) and isinstance(row.get("name"), str)
                                                  and submission_id(row) for row in rows):
            raise RuntimeError("notary history could not confirm submission status")
        matches = [submission_id(row) for row in rows if row["name"] == name]
        if len(matches) > 1:
            raise RuntimeError(f"ambiguous notary history for {name}")
        if matches:
            return matches[0]
    return None


def dmg_digest(dmg):
    digest = hashlib.sha256()
    with dmg.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


class UploadDenied(RuntimeError):
    """The service explicitly refused the upload before issuing an ID."""


class MissingProfile(UploadDenied):
    """notarytool stopped locally before it could authenticate."""


def notarytool(profile, operation, *args, timeout=30):
    ok, output, error = call(["xcrun", "notarytool", operation, *args, "--keychain-profile", profile,
                              "--output-format", "json"], timeout)
    # Only the standalone local diagnostic is proof. Never infer this from an absent ID.
    missing = f"Error: No Keychain password item found for profile: {profile}"
    hint = "Run 'notarytool store-credentials' to create another credential profile."
    if not ok and not output.strip() and error in (missing, missing + "\n\n" + hint):
        if operation == "submit":
            raise MissingProfile("notary credentials unavailable; unlock or check the keychain profile")
        error = "notary credentials unavailable"
    return ok, output, error


def preflight(profile):
    ok, output, error = notarytool(profile, "history")
    if not ok or not isinstance(document(output).get("history"), list):
        raise RuntimeError("notary preflight failed; check the keychain profile and network before building")


def submit(dmg, notary):
    # The unique upload name identifies this invocation in history. A hard link preserves the exact signed bytes.
    with tempfile.TemporaryDirectory(prefix=".cch-notary.", dir=dmg.parent) as temp:
        upload = Path(temp) / f"{dmg.stem}-{uuid.uuid4().hex}.dmg"
        os.link(dmg, upload)
        print(f"Notary upload {upload.name}", flush=True)
        ok, output, error = notary("submit", str(upload), timeout=600)
        identifier = submission_id(document(output))
        if not identifier:
            if not ok and not TRANSIENT.search(error):
                if re.search(r"HTTP(?: status(?: code)?)?[: =]+40[13]\b", error, re.I):
                    raise UploadDenied(f"notary upload denied: {error}")
                raise RuntimeError(f"notary upload failed: {error}")
            try:
                identifier = history_id(notary, upload.name)
            except RuntimeError as recovery_error:
                print(str(recovery_error), file=sys.stderr)
            if not identifier:
                print(f"Submission unknown for {upload.name}, DMG SHA-256 {dmg_digest(dmg)}", flush=True)
                raise RuntimeError("check notarytool history before any manual upload")

    return identifier


def submission_record(identifier, inputs, wait_only=False):
    header = identifier + "\n" + ("wait-only\n" if wait_only else "")
    return header + hashlib.sha256(header.encode() + inputs).hexdigest() + "\n"


def poll(notary, identifier, record, resubmit=False):
    print(f"Notary submission ID {identifier}", flush=True)
    for attempt in range(60):
        ok, output, error = notary("info", identifier)
        if ok:
            data = document(output)
            status = data.get("status")
            if submission_id(data) != identifier or status not in {"Accepted", "In Progress", "Invalid", "Rejected"}:
                raise RuntimeError(f"invalid notary status response for {identifier}")
            if status == "Accepted":
                return status
            if status in {"Invalid", "Rejected"}:
                if record:
                    record.unlink()
                raise RuntimeError(f"notary status {status} for {identifier}")
            if resubmit:
                return status
        elif not TRANSIENT.search(error):
            raise RuntimeError(f"notary status lookup failed for {identifier}: {error}")
        if attempt < 59:
            time.sleep(min(2 ** (attempt + 1), 30))
    raise RuntimeError(f"notary status timed out for {identifier}")


def notarize(dmg, profile, action=None, digest=None):
    def notary(operation, *args, timeout=30):
        return notarytool(profile, operation, *args, timeout=timeout)

    def save(identifier, wait_only=False):
        with tempfile.NamedTemporaryFile(mode="w", dir=record.parent, delete=False) as temp:
            temp.write(submission_record(identifier, inputs, wait_only))
        os.replace(temp.name, record)

    record = None
    original = None
    if action:
        pending = dmg.parent / "notary"
        record = pending / "submission"
        if pending.is_symlink() or record.is_symlink() or (pending / "inputs").is_symlink():
            raise RuntimeError("unsafe notary submission file")
        inputs = (pending / "inputs").read_bytes()
    if action in ("wait", "resubmit"):
        saved = record.read_bytes().decode("ascii")
        if saved == submission_record("not-submitted", inputs):
            if action == "resubmit":
                raise RuntimeError("no submission ID; use --resume without --resubmit-notary")
        else:
            original = saved.partition("\n")[0]
            wait_only = saved == submission_record(original, inputs, wait_only=True)
            if submission_id({"id": original}) != original or not (wait_only or saved == submission_record(original, inputs)):
                raise RuntimeError("invalid notary submission checkpoint")
            if wait_only and action == "resubmit":
                raise RuntimeError("previous upload unconfirmed; use --resume without --resubmit-notary")
            if poll(notary, original, record, resubmit=action == "resubmit") == "Accepted":
                return
    elif action not in (None, "new") or (record and record.exists()):
        raise RuntimeError("unexpected notary submission")

    if digest and (dmg.is_symlink() or dmg_digest(dmg) != digest):
        raise RuntimeError("DMG changed before notary submission")
    if original:
        # A crash or an ambiguous upload must still allow polling, never a second upload.
        save(original, wait_only=True)
    elif action == "wait":
        # Consume permission before upload. A crash or lost reply must never authorize a retry.
        record.unlink()
    try:
        identifier = submit(dmg, notary)
    except UploadDenied as error:
        if original:
            save(original)
        elif record and isinstance(error, MissingProfile):
            save("not-submitted")
            print("Notary upload not submitted", flush=True)
        raise
    if record:
        save(identifier)
    poll(notary, identifier, record)


def ticket(action, dmg):
    """Staple or validate. Only a failing ticket service is retried, never an invalid or revoked ticket."""
    delays = (5, 15, 30, 60, 120)
    deadline = time.monotonic() + 600
    for attempt in range(len(delays) + 1):
        try:
            completed = subprocess.run(["xcrun", "stapler", action, dmg], stdout=subprocess.PIPE,
                                       stderr=subprocess.STDOUT, timeout=120)
            code, output = completed.returncode, completed.stdout.decode(errors="replace").strip()
        except subprocess.TimeoutExpired:
            code, output = "timeout", ""
        if output:
            print(output, flush=True)
        if code == 0:
            return
        # EX_NOHOST is the ticket service. Right after Accepted the ticket itself can still be missing.
        transient = code in (68, "timeout") or (action == "staple" and code == 65 and "Record not found" in output)
        if not transient or attempt == len(delays) or time.monotonic() + delays[attempt] >= deadline:
            raise RuntimeError(f"stapler {action} failed (exit {code})")
        print(f"stapler {action} hit a transient error (exit {code}), retrying in {delays[attempt]}s "
              f"(attempt {attempt + 2}/{len(delays) + 1})", flush=True)
        time.sleep(delays[attempt])


if __name__ == "__main__":
    try:
        if sys.argv[1] == "sign":
            sign(sys.argv[2:])
        elif sys.argv[1] == "notary-preflight":
            preflight(sys.argv[2])
        elif sys.argv[1] in ("staple", "validate"):
            ticket(sys.argv[1], sys.argv[2])
        else:
            notarize(Path(sys.argv[2]), *sys.argv[3:])
    except (OSError, RuntimeError, UnicodeError) as error:
        sys.exit(f"release: {error}")
