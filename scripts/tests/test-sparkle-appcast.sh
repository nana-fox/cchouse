#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 -u -I - "$ROOT" <<'PY'
from __future__ import annotations

import base64
from email.utils import parsedate_to_datetime
import hashlib
from html.parser import HTMLParser
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from xml.etree import ElementTree as ET

root = Path(sys.argv[1])
appcast_script = root / "scripts/sparkle-appcast.py"
tools_script = root / "scripts/sparkle-tools.sh"

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
SPARKLE_PREFIX = f"{{{SPARKLE_NS}}}"
EXPECTED_SIGN_UPDATE_SHA256 = "43c249771bafc3aa581228abae00731a012d324691b8292860896635050be76b"

# RFC 8032 Ed25519 public-key derivation for ephemeral test keys (no third-party libs).
_P = (1 << 255) - 19
_D = (-121665 * pow(121666, _P - 2, _P)) % _P


def _xrecover(y: int) -> int:
    xx = (y * y - 1) * pow(_D * y * y + 1, _P - 2, _P) % _P
    x = pow(xx, (_P + 3) // 8, _P)
    if (x * x - xx) % _P != 0:
        x = (x * pow(2, (_P - 1) // 4, _P)) % _P
    return _P - x if x % 2 else x


_BY = (4 * pow(5, _P - 2, _P)) % _P
_BX = _xrecover(_BY)
_B = (_BX % _P, _BY % _P, 1, (_BX * _BY) % _P)


def _pt_add(p1, p2):
    x1, y1, z1, t1 = p1
    x2, y2, z2, t2 = p2
    a = (y1 - x1) * (y2 - x2) % _P
    b = (y1 + x1) * (y2 + x2) % _P
    c = 2 * _D * t1 * t2 % _P
    d = 2 * z1 * z2 % _P
    e, f, g, h = (b - a) % _P, (d - c) % _P, (d + c) % _P, (b + a) % _P
    return (e * f % _P, g * h % _P, f * g % _P, e * h % _P)


def _scalarmult(pt, e: int):
    res = (0, 1, 1, 0)
    cur = pt
    while e > 0:
        if e & 1:
            res = _pt_add(res, cur)
        cur = _pt_add(cur, cur)
        e >>= 1
    return res


def ed25519_keypair() -> tuple[str, str]:
    seed = os.urandom(32)
    h = bytearray(hashlib.sha512(seed).digest())
    h[0] &= 248
    h[31] &= 63
    h[31] |= 64
    scalar = int.from_bytes(h[:32], "little")
    x, y, z, _ = _scalarmult(_B, scalar)
    zi = pow(z, _P - 2, _P)
    x = (x * zi) % _P
    y = (y * zi) % _P
    pub = (y | ((x & 1) << 255)).to_bytes(32, "little")
    return base64.b64encode(seed).decode("ascii"), base64.b64encode(pub).decode("ascii")


def run_appcast(*args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["python3", "-I", str(appcast_script), *args],
        text=True,
        capture_output=True,
        timeout=30,
    )


def mirror_url(version: str) -> str:
    return f"https://cchouse.app/downloads/releases/v{version}/cchouse-v{version}-arm64.dmg"


def github_url(version: str) -> str:
    return f"https://github.com/nana-fox/cchouse/releases/download/v{version}/cchouse-v{version}-arm64.dmg"


class TagInspector(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self.tags: list[tuple[str, list[tuple[str, str | None]]]] = []

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        self.tags.append((tag, attrs))

    def handle_startendtag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        self.tags.append((tag, attrs))


with tempfile.TemporaryDirectory() as tmpdir:
    tmp = Path(tmpdir)

    # 1. Obtain real pinned sign_update and verify its SHA-256 plus negative tamper checks.
    sign_proc = subprocess.run(
        ["bash", str(tools_script), str(tmp / "sparkle-bin")],
        env=dict(os.environ, ROOT=str(root)),
        text=True,
        capture_output=True,
        timeout=120,
    )
    assert sign_proc.returncode == 0, sign_proc
    sign_update = Path(sign_proc.stdout.strip())
    assert sign_update.is_file() and os.access(sign_update, os.X_OK), sign_update
    assert hashlib.sha256(sign_update.read_bytes()).hexdigest() == EXPECTED_SIGN_UPDATE_SHA256
    real_archive = root / "app/.cache/sparkle/2.10.1/Sparkle-2.10.1.tar.xz"
    assert real_archive.is_file(), real_archive

    bad_archive = tmp / "bad-sparkle.tar.xz"
    bad_archive.write_bytes(b"corrupted sparkle archive")
    bad_arc_proc = subprocess.run(
        ["bash", str(tools_script)],
        env=dict(os.environ, ROOT=str(tmp / "fake-root"), CCH_SPARKLE_ARCHIVE=str(bad_archive)),
        text=True,
        capture_output=True,
        timeout=30,
    )
    assert bad_arc_proc.returncode != 0 and "Sparkle archive SHA-256 mismatch" in bad_arc_proc.stderr, bad_arc_proc

    tamper_root = tmp / "tamper-root"
    tamper_bin = tamper_root / "app/.cache/sparkle/2.10.1/bin/sign_update"
    tamper_bin.parent.mkdir(parents=True)
    tamper_bin.write_bytes(b"tampered binary")
    tamper_bin.chmod(0o755)
    tamper_proc = subprocess.run(
        ["bash", str(tools_script)],
        env=dict(os.environ, ROOT=str(tamper_root), CCH_SPARKLE_ARCHIVE=str(real_archive)),
        text=True,
        capture_output=True,
        timeout=30,
    )
    assert tamper_proc.returncode != 0 and "Sparkle sign_update SHA-256 mismatch" in tamper_proc.stderr, tamper_proc

    # Verify sparkle-tools.sh download passes --proto '=https', --proto-redir '=https', --tlsv1.2
    # and never pollutes cache on bad SHA-256.
    mock_bin = tmp / "mock-curl-bin"
    mock_bin.mkdir()
    mock_curl = mock_bin / "curl"
    mock_curl.write_text(
        "#!/usr/bin/env python3\n"
        "import os, shutil, sys\n"
        "from pathlib import Path\n"
        "args = sys.argv[1:]\n"
        "assert '--proto' in args and args[args.index('--proto') + 1] == '=https', args\n"
        "assert '--proto-redir' in args and args[args.index('--proto-redir') + 1] == '=https', args\n"
        "assert '--tlsv1.2' in args, args\n"
        "out = Path(args[args.index('-o') + 1])\n"
        "if os.environ.get('MOCK_BAD_SPARKLE') == '1':\n"
        "    out.write_bytes(b'corrupted download')\n"
        "else:\n"
        "    shutil.copyfile(os.environ['MOCK_REAL_SPARKLE'], out)\n"
    )
    mock_curl.chmod(0o755)
    dl_root = tmp / "sparkle-dl-root"
    dl_env = dict(
        os.environ,
        PATH=f"{mock_bin}:{os.environ['PATH']}",
        ROOT=str(dl_root),
        MOCK_REAL_SPARKLE=str(real_archive),
        MOCK_BAD_SPARKLE="1",
    )
    dl_env.pop("CCH_SPARKLE_ARCHIVE", None)
    bad_dl_proc = subprocess.run(["bash", str(tools_script)], env=dl_env, text=True, capture_output=True, timeout=30)
    assert bad_dl_proc.returncode != 0 and "Sparkle archive SHA-256 mismatch" in bad_dl_proc.stderr, bad_dl_proc
    dl_cache = dl_root / "app/.cache/sparkle/2.10.1"
    assert not (dl_cache / "Sparkle-2.10.1.tar.xz").exists(), list(dl_cache.glob("*")) if dl_cache.exists() else []

    good_dl_proc = subprocess.run(
        ["bash", str(tools_script)],
        env=dict(dl_env, MOCK_BAD_SPARKLE="0"),
        text=True,
        capture_output=True,
        timeout=30,
    )
    assert good_dl_proc.returncode == 0, good_dl_proc
    assert (dl_cache / "Sparkle-2.10.1.tar.xz").is_file()
    print("PASS pinned Sparkle 2.10.1 archive and sign_update SHA-256 verification")

    # 2. Single-item generation + real sign_update E2E signing and verification.
    seed_b64, pub_b64 = ed25519_keypair()
    _, other_pub_b64 = ed25519_keypair()
    key_file = tmp / "ed.key"
    key_file.write_text(seed_b64 + "\n", encoding="utf-8")
    key_file.chmod(0o600)

    dmg1 = tmp / "cchouse-v0.1.31-arm64.dmg"
    dmg1.write_bytes(b"stapled-dmg-v0.1.31-payload" * 100)
    sig1 = subprocess.check_output(
        [str(sign_update), "--ed-key-file", str(key_file), "-p", str(dmg1)],
        text=True,
        timeout=30,
    ).strip()
    assert len(sig1) == 88, sig1

    notes1 = tmp / "notes1.md"
    notes1.write_text(
        "## v0.1.31\n\n"
        "- 支持 **Sparkle 2** 自动更新（`appcast.xml`）\n"
        "- 修复边界序列 `]]>` 与 `<` 转义\n\n"
        "A & B，1 < 2，3 > 2，\"双引号\"、'单引号'\n"
        "末行\n\n"
        "<script>alert(1)</script>\n"
        "<scr<script>ipt>alert(2)</script>\n"
        '<iframe src="https://evil.example/embed"></iframe>\n'
        '<img src="https://evil.example/tracker.png" onerror="alert(1)">\n'
        '<svg onload="alert(1)"><circle/></svg>\n'
        '<link rel="stylesheet" href="https://evil.example/x.css">\n'
        "<style>body{background:url(https://evil.example/bg.png)}</style>\n"
        "![remote-pic](https://evil.example/pic.png)\n"
        "[bad-link](javascript:alert(1))\n\n"
        "<!-- cchouse-release-cch-release.abc123-1111111111111111111111111111111111111111 -->\n",
        encoding="utf-8",
    )

    appcast1 = tmp / "appcast-v1.xml"
    # Omit --url to verify the default enclosure URL points to cchouse.app/downloads/releases/v<ver>/...
    res = run_appcast(
        "--version", "0.1.31",
        "--build", "32",
        "--dmg", str(dmg1),
        "--ed-signature", sig1,
        "--public-key", pub_b64,
        "--phased-rollout", "86400",
        "--notes-file", str(notes1),
        "--out", str(appcast1),
    )
    assert res.returncode == 0, res
    xml1_unsigned = appcast1.read_text(encoding="utf-8")
    assert xml1_unsigned.startswith('<?xml version="1.0" encoding="utf-8"?>\n'), xml1_unsigned
    assert "<!-- sparkle-signatures:" not in xml1_unsigned
    assert "<![CDATA[" in xml1_unsigned

    root1 = ET.fromstring(xml1_unsigned)
    assert root1.tag == "rss" and root1.attrib.get("version") == "2.0"
    ch1 = root1.find("channel")
    assert ch1 is not None
    assert ch1.findtext("title") == "cchouse"
    assert ch1.findtext("link") == "https://cchouse.app"
    assert ch1.findtext("language") == "zh-CN"
    items1 = ch1.findall("item")
    assert len(items1) == 1
    it1 = items1[0]
    assert it1.findtext("title") == "cchouse v0.1.31"
    pub_dt = parsedate_to_datetime(it1.findtext("pubDate"))
    assert pub_dt.utcoffset().total_seconds() == 0
    assert it1.findtext(f"{SPARKLE_PREFIX}version") == "32"
    assert it1.findtext(f"{SPARKLE_PREFIX}shortVersionString") == "0.1.31"
    assert it1.findtext(f"{SPARKLE_PREFIX}minimumSystemVersion") == "14.0"
    assert it1.findtext(f"{SPARKLE_PREFIX}phasedRolloutInterval") == "86400"
    enc1 = it1.find("enclosure")
    assert enc1 is not None
    assert enc1.attrib["url"] == mirror_url("0.1.31")
    assert enc1.attrib["length"] == str(dmg1.stat().st_size)
    assert enc1.attrib["type"] == "application/octet-stream"
    assert enc1.attrib[f"{SPARKLE_PREFIX}edSignature"] == sig1

    # Verify malicious HTML and external resources were completely neutralized.
    desc1 = it1.findtext("description") or ""
    lowered = desc1.lower()
    for forbidden in ("<script", "<iframe", "<img", "<svg", "<style", "<link", "javascript:", "onerror", "onload", "evil.example", "cchouse-release-"):
        assert forbidden not in lowered, (forbidden, desc1)
    assert it1.find("description").attrib == {SPARKLE_PREFIX + "format": "plain-text"}
    assert desc1.startswith(
        "v0.1.31\n\n• 支持 Sparkle 2 自动更新（appcast.xml）\n"
        "• 修复边界序列 ]]> 与 < 转义\n\n"
        "A & B，1 < 2，3 > 2，\"双引号\"、'单引号'\n末行\n\n"
    ), desc1
    assert "]]]]><![CDATA[>" in xml1_unsigned
    inspector = TagInspector()
    inspector.feed(desc1)
    inspector.close()
    assert not inspector.tags, desc1

    # Real Sparkle 2.10.1 feed signing & verification.
    sign_feed1 = subprocess.run(
        [str(sign_update), "--ed-key-file", str(key_file), "--disable-signing-warning", str(appcast1)],
        text=True,
        capture_output=True,
        timeout=30,
    )
    assert sign_feed1.returncode == 0, sign_feed1
    xml1_signed = appcast1.read_text(encoding="utf-8")
    sig_blocks = re.findall(
        r"<!-- sparkle-signatures:\nedSignature: ([A-Za-z0-9+/]{86}==)\nlength: ([1-9][0-9]*)\n-->",
        xml1_signed,
    )
    assert len(sig_blocks) == 1, xml1_signed
    verify_feed1 = subprocess.run(
        [str(sign_update), "--verify", "--ed-key-file", str(key_file), str(appcast1)],
        text=True,
        capture_output=True,
        timeout=30,
    )
    assert verify_feed1.returncode == 0, verify_feed1

    # Tampering signed feed must fail verification.
    tampered_feed = tmp / "tampered-appcast.xml"
    tampered_feed.write_text(xml1_signed.replace("cchouse v0.1.31", "cchouse v0.1.99"), encoding="utf-8")
    verify_tampered = subprocess.run(
        [str(sign_update), "--verify", "--ed-key-file", str(key_file), str(tampered_feed)],
        text=True,
        capture_output=True,
        timeout=30,
    )
    assert verify_tampered.returncode != 0, verify_tampered
    print("PASS plain-text notes, safe filtering, CDATA boundaries and real sign_update feed signing")

    # The distribution feed checks markup-like text even inside plain-text CDATA.
    sample = tmp / "sample.md"
    sample_xml = tmp / "sample.xml"

    def generate_sample(text):
        sample.write_text(text, encoding="utf-8")
        sample_xml.unlink(missing_ok=True)
        return run_appcast("--version", "0.1.31", "--build", "32", "--dmg", str(dmg1),
                           "--ed-signature", sig1, "--notes-file", str(sample), "--out", str(sample_xml))

    literal = 'cch sh <env> <path>\n1 < 2，3 > 2，A & B，]]>\n<a href="https://example.org/"> <a href="#notes">'
    clean = generate_sample(literal)
    assert clean.returncode == 0, clean
    assert ET.parse(sample_xml).findtext("./channel/item/description") == "cchouse v0.1.31\n\n" + literal
    for text, reason in [
        ("<a href=notes.html>", "href"),
        ("<div onclick=x>", "event"),
        ("<p background=y>", "resource"),
        ("<math>", "tag"),
        ("</PORTAL>", "tag"),
        ("< math", "tag"),
        ('<a title="a > b" HREF="http://example.org/">', "href"),
        ("<p\nonClick=x>", "event"),
        ("<p/style='background:url(test)'>", "style"),
        (r"<p style='background:\75 rl(test)'>", "style"),
        ("<p title='data&colon;test'>", "scheme"),
        ("<p title='data&#58;test'>", "scheme"),
    ]:
        refused = generate_sample(text)
        assert refused.returncode != 0 and not sample_xml.exists(), (text, refused)
        assert "release notes" in refused.stderr and reason in refused.stderr, refused
    sample_xml.write_text(xml1_unsigned.replace("末行", "<portal>"), encoding="utf-8")
    rejected_history = run_appcast("--version", "0.1.32", "--build", "33", "--dmg", str(dmg1),
                                   "--ed-signature", sig1, "--previous-appcast", str(sample_xml),
                                   "--out", str(tmp / "rejected-history.xml"))
    assert rejected_history.returncode and "release notes" in rejected_history.stderr, rejected_history
    assert not (tmp / "rejected-history.xml").exists()
    print("PASS incompatible plain-text markup is rejected without altering ordinary text")

    # 3. Prepend new cchouse.app item onto a legacy GitHub-URL signed appcast (mixed history) + re-sign.
    legacy_appcast = tmp / "appcast-legacy.xml"
    res_legacy = run_appcast(
        "--version", "0.1.31",
        "--build", "32",
        "--dmg", str(dmg1),
        "--url", github_url("0.1.31"),
        "--ed-signature", sig1,
        "--public-key", pub_b64,
        "--phased-rollout", "86400",
        "--notes-file", str(notes1),
        "--out", str(legacy_appcast),
    )
    assert res_legacy.returncode == 0, res_legacy
    # Simulate a previously published HTML item without a format attribute.
    legacy_html = "<p>保留 <strong>原说明</strong> &amp; 换行<br/>末行</p>"
    legacy_xml = re.sub(r"<description.*?</description>", f"<description><![CDATA[{legacy_html}]]></description>",
                        legacy_appcast.read_text(encoding="utf-8"), flags=re.DOTALL)
    legacy_appcast.write_text(legacy_xml, encoding="utf-8")
    subprocess.check_call(
        [str(sign_update), "--ed-key-file", str(key_file), "--disable-signing-warning", str(legacy_appcast)],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        timeout=30,
    )

    dmg2 = tmp / "cchouse-v0.1.32-arm64.dmg"
    dmg2.write_bytes(b"stapled-dmg-v0.1.32-payload" * 120)
    sig2 = subprocess.check_output(
        [str(sign_update), "--ed-key-file", str(key_file), "-p", str(dmg2)],
        text=True,
        timeout=30,
    ).strip()
    notes2 = tmp / "notes2.md"
    notes2.write_text("- 首次通过 Sparkle 自动送达更新\n", encoding="utf-8")
    appcast2 = tmp / "appcast-v2.xml"
    res2 = run_appcast(
        "--version", "0.1.32",
        "--build", "33",
        "--dmg", str(dmg2),
        "--url", mirror_url("0.1.32"),
        "--ed-signature", sig2,
        "--public-key", pub_b64,
        "--notes-file", str(notes2),
        "--previous-appcast", str(legacy_appcast),
        "--out", str(appcast2),
    )
    assert res2.returncode == 0, res2
    xml2_unsigned = appcast2.read_text(encoding="utf-8")
    assert "<!-- sparkle-signatures:" not in xml2_unsigned
    assert "<!-- sparkle-sign-warning:" not in xml2_unsigned
    root2 = ET.fromstring(xml2_unsigned)
    items2 = root2.find("channel").findall("item")
    assert [it.findtext(f"{SPARKLE_PREFIX}version") for it in items2] == ["33", "32"]
    assert [it.findtext(f"{SPARKLE_PREFIX}shortVersionString") for it in items2] == ["0.1.32", "0.1.31"]
    assert items2[0].find("enclosure").attrib["url"] == mirror_url("0.1.32")
    assert items2[1].find("enclosure").attrib["url"] == github_url("0.1.31")
    assert items2[0].find(f"{SPARKLE_PREFIX}phasedRolloutInterval") is None
    assert items2[1].findtext(f"{SPARKLE_PREFIX}phasedRolloutInterval") == "86400"
    assert items2[1].find("enclosure").attrib[f"{SPARKLE_PREFIX}edSignature"] == sig1
    assert items2[0].findtext("description") == "cchouse v0.1.32\n\n• 首次通过 Sparkle 自动送达更新"
    assert items2[1].find("description").attrib == {}
    assert items2[1].findtext("description") == legacy_html

    subprocess.check_call(
        [str(sign_update), "--ed-key-file", str(key_file), "--disable-signing-warning", str(appcast2)],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        timeout=30,
    )
    xml2_signed = appcast2.read_text(encoding="utf-8")
    assert xml2_signed.count("<!-- sparkle-signatures:") == 1, xml2_signed
    subprocess.check_call(
        [str(sign_update), "--verify", "--ed-key-file", str(key_file), str(appcast2)],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        timeout=30,
    )
    verified = run_appcast("verify", str(appcast2), "--version", "0.1.32", "--build", "33",
                           "--dmg", str(dmg2), "--public-key", pub_b64)
    assert verified.returncode == 0, verified

    # Prepend a third item onto the mixed (cchouse.app + GitHub) appcast and verify both historical URLs stay intact.
    dmg3 = tmp / "cchouse-v0.1.33-arm64.dmg"
    dmg3.write_bytes(b"stapled-dmg-v0.1.33-payload" * 130)
    sig3 = subprocess.check_output(
        [str(sign_update), "--ed-key-file", str(key_file), "-p", str(dmg3)],
        text=True,
        timeout=30,
    ).strip()
    appcast3 = tmp / "appcast-v3.xml"
    res3 = run_appcast(
        "--version", "0.1.33",
        "--build", "34",
        "--dmg", str(dmg3),
        "--ed-signature", sig3,
        "--public-key", pub_b64,
        "--previous-appcast", str(appcast2),
        "--out", str(appcast3),
    )
    assert res3.returncode == 0, res3
    items3 = ET.fromstring(appcast3.read_text(encoding="utf-8")).find("channel").findall("item")
    assert items3[0].findtext("description") == "cchouse v0.1.33"
    assert [it.find("description").get(SPARKLE_PREFIX + "format") for it in items3] == [
        "plain-text", "plain-text", None,
    ]
    assert items3[1].findtext("description") == items2[0].findtext("description")
    assert items3[2].findtext("description") == legacy_html
    for prefix in ("", "## "):
        notes2.write_text(prefix + "https://example.org/notes\n", encoding="utf-8")
        url_feed = tmp / "url-first.xml"
        res_url = run_appcast("--version", "0.1.32", "--build", "33", "--dmg", str(dmg2),
                              "--ed-signature", sig2, "--notes-file", str(notes2), "--out", str(url_feed))
        assert res_url.returncode == 0, res_url
        assert ET.parse(url_feed).findtext("./channel/item/description") == "cchouse v0.1.32\n\nhttps://example.org/notes"
    assert [it.find("enclosure").attrib["url"] for it in items3] == [
        mirror_url("0.1.33"),
        mirror_url("0.1.32"),
        github_url("0.1.31"),
    ]

    # Also test prepending onto an empty signed placeholder appcast (with warning comment).
    empty_placeholder = tmp / "empty-placeholder.xml"
    empty_placeholder.write_text(
        '<?xml version="1.0" encoding="utf-8"?>\n'
        f'<rss version="2.0" xmlns:sparkle="{SPARKLE_NS}">\n'
        "  <channel>\n"
        "    <title>cchouse</title>\n"
        "    <link>https://cchouse.app</link>\n"
        "    <language>zh-CN</language>\n"
        "  </channel>\n"
        "</rss>\n",
        encoding="utf-8",
    )
    subprocess.check_call(
        [str(sign_update), "--ed-key-file", str(key_file), str(empty_placeholder)],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        timeout=30,
    )
    assert "<!-- sparkle-sign-warning:" in empty_placeholder.read_text(encoding="utf-8")
    from_empty = tmp / "from-empty.xml"
    res_empty = run_appcast(
        "--version", "0.1.31",
        "--build", "32",
        "--dmg", str(dmg1),
        "--url", mirror_url("0.1.31"),
        "--ed-signature", sig1,
        "--previous-appcast", str(empty_placeholder),
        "--out", str(from_empty),
    )
    assert res_empty.returncode == 0, res_empty
    from_empty_text = from_empty.read_text(encoding="utf-8")
    assert "<!-- sparkle-sign-warning:" not in from_empty_text
    assert "<!-- sparkle-signatures:" not in from_empty_text
    assert len(ET.fromstring(from_empty_text).find("channel").findall("item")) == 1
    print("PASS prepending to previous signed appcast (mixed mirror + GitHub history) and empty placeholder")

    # 4. Reject non-strictly-increasing build, non-official URLs, bad signatures, wrong public key, DTD, empty notes.
    bad_out = tmp / "rejected.xml"
    non_canonical_sig = "A" * 85 + "B=="  # lowest 4 bits of 'B' (1) are non-zero for 64-byte payload
    script_only_notes = tmp / "script-only.md"
    script_only_notes.write_text("<script>alert(1)</script>\n", encoding="utf-8")
    dtd_appcast = tmp / "dtd.xml"
    dtd_appcast.write_text('<?xml version="1.0"?><!DOCTYPE rss [<!ENTITY x "y">]><rss version="2.0"><channel/></rss>', encoding="utf-8")
    bad_prev_host_appcast = tmp / "bad-prev-host.xml"
    bad_prev_host_appcast.write_text(
        xml1_unsigned.replace(mirror_url("0.1.31"), "https://evil.example/downloads/releases/v0.1.31/cchouse-v0.1.31-arm64.dmg"),
        encoding="utf-8",
    )
    bad_prev_ver_appcast = tmp / "bad-prev-ver.xml"
    bad_prev_ver_appcast.write_text(
        xml1_unsigned.replace(mirror_url("0.1.31"), mirror_url("0.1.30")),
        encoding="utf-8",
    )
    double_enclosure_appcast = tmp / "double-enclosure.xml"
    double_enclosure_appcast.write_text(
        xml1_unsigned.replace(
            "    </item>",
            f'      <enclosure url="https://evil.example/cchouse-v0.1.31-arm64.dmg" length="123" type="application/octet-stream" sparkle:edSignature="{sig1}"/>\n    </item>',
        ),
        encoding="utf-8",
    )
    zero_enclosure_appcast = tmp / "zero-enclosure.xml"
    zero_enclosure_appcast.write_text(
        re.sub(r"\s*<enclosure\b[^>]*/>", "", xml1_unsigned),
        encoding="utf-8",
    )

    negative_cases = [
        ("equal-build", ["--version", "0.1.32", "--build", "33", "--dmg", str(dmg2), "--url", mirror_url("0.1.32"), "--ed-signature", sig2, "--previous-appcast", str(appcast2), "--out", str(bad_out)], "strictly greater than existing maximum"),
        ("lower-build", ["--version", "0.1.32", "--build", "31", "--dmg", str(dmg2), "--url", mirror_url("0.1.32"), "--ed-signature", sig2, "--previous-appcast", str(appcast2), "--out", str(bad_out)], "strictly greater than existing maximum"),
        ("zero-build", ["--version", "0.1.31", "--build", "0", "--dmg", str(dmg1), "--url", mirror_url("0.1.31"), "--ed-signature", sig1, "--out", str(bad_out)], "positive integer"),
        ("leading-v-version", ["--version", "v0.1.31", "--build", "32", "--dmg", str(dmg1), "--url", mirror_url("0.1.31"), "--ed-signature", sig1, "--out", str(bad_out)], "invalid --version"),
        ("wrong-host-url", ["--version", "0.1.31", "--build", "32", "--dmg", str(dmg1), "--url", "https://example.com/cchouse-v0.1.31-arm64.dmg", "--ed-signature", sig1, "--out", str(bad_out)], "--url must equal"),
        ("subdomain-spoof-url", ["--version", "0.1.31", "--build", "32", "--dmg", str(dmg1), "--url", "https://evil.cchouse.app/downloads/releases/v0.1.31/cchouse-v0.1.31-arm64.dmg", "--ed-signature", sig1, "--out", str(bad_out)], "--url must equal"),
        ("empty-url", ["--version", "0.1.31", "--build", "32", "--dmg", str(dmg1), "--url", "", "--ed-signature", sig1, "--out", str(bad_out)], "--url must equal"),
        ("http-mirror-url", ["--version", "0.1.31", "--build", "32", "--dmg", str(dmg1), "--url", mirror_url("0.1.31").replace("https://", "http://"), "--ed-signature", sig1, "--out", str(bad_out)], "--url must equal"),
        ("http-github-url", ["--version", "0.1.31", "--build", "32", "--dmg", str(dmg1), "--url", github_url("0.1.31").replace("https://", "http://"), "--ed-signature", sig1, "--out", str(bad_out)], "--url must equal"),
        ("wrong-ver-mirror-url", ["--version", "0.1.31", "--build", "32", "--dmg", str(dmg1), "--url", mirror_url("0.1.30"), "--ed-signature", sig1, "--out", str(bad_out)], "--url must equal"),
        ("wrong-ver-github-url", ["--version", "0.1.31", "--build", "32", "--dmg", str(dmg1), "--url", github_url("0.1.30"), "--ed-signature", sig1, "--out", str(bad_out)], "--url must equal"),
        ("dev-suffix-url", ["--version", "0.1.31", "--build", "32", "--dmg", str(dmg1), "--url", mirror_url("0.1.31").replace(".dmg", "-dev.dmg"), "--ed-signature", sig1, "--out", str(bad_out)], "--url must equal"),
        ("short-sig", ["--version", "0.1.31", "--build", "32", "--dmg", str(dmg1), "--url", mirror_url("0.1.31"), "--ed-signature", "AAAA==", "--out", str(bad_out)], "invalid --ed-signature"),
        ("non-canonical-sig", ["--version", "0.1.31", "--build", "32", "--dmg", str(dmg1), "--url", mirror_url("0.1.31"), "--ed-signature", non_canonical_sig, "--out", str(bad_out)], "canonical Base64"),
        ("wrong-public-key", ["--version", "0.1.31", "--build", "32", "--dmg", str(dmg1), "--url", mirror_url("0.1.31"), "--ed-signature", sig1, "--public-key", other_pub_b64, "--out", str(bad_out)], "does not match --dmg and --public-key"),
        ("zero-rollout", ["--version", "0.1.31", "--build", "32", "--dmg", str(dmg1), "--url", mirror_url("0.1.31"), "--ed-signature", sig1, "--phased-rollout", "0", "--out", str(bad_out)], "--phased-rollout must be a positive integer"),
        ("script-only-notes", ["--version", "0.1.31", "--build", "32", "--dmg", str(dmg1), "--url", mirror_url("0.1.31"), "--ed-signature", sig1, "--notes-file", str(script_only_notes), "--out", str(bad_out)], "no safe renderable text"),
        ("dtd-prev-appcast", ["--version", "0.1.31", "--build", "32", "--dmg", str(dmg1), "--url", mirror_url("0.1.31"), "--ed-signature", sig1, "--previous-appcast", str(dtd_appcast), "--out", str(bad_out)], "DTD"),
        ("bad-prev-host", ["--version", "0.1.32", "--build", "33", "--dmg", str(dmg2), "--url", mirror_url("0.1.32"), "--ed-signature", sig2, "--previous-appcast", str(bad_prev_host_appcast), "--out", str(bad_out)], "not an official release URL"),
        ("bad-prev-ver", ["--version", "0.1.32", "--build", "33", "--dmg", str(dmg2), "--url", mirror_url("0.1.32"), "--ed-signature", sig2, "--previous-appcast", str(bad_prev_ver_appcast), "--out", str(bad_out)], "does not match"),
        ("double-enclosure-prev", ["--version", "0.1.32", "--build", "33", "--dmg", str(dmg2), "--url", mirror_url("0.1.32"), "--ed-signature", sig2, "--previous-appcast", str(double_enclosure_appcast), "--out", str(bad_out)], "exactly one direct <enclosure>, found 2"),
        ("zero-enclosure-prev", ["--version", "0.1.32", "--build", "33", "--dmg", str(dmg2), "--url", mirror_url("0.1.32"), "--ed-signature", sig2, "--previous-appcast", str(zero_enclosure_appcast), "--out", str(bad_out)], "exactly one direct <enclosure>, found 0"),
    ]
    for label, cli_args, expected_err in negative_cases:
        if bad_out.exists():
            bad_out.unlink()
        res_neg = run_appcast(*cli_args)
        assert res_neg.returncode != 0 and expected_err in res_neg.stderr, (label, res_neg)
        assert not bad_out.exists(), label
    print("PASS strict validation refuses non-monotonic builds, non-official URLs, bad signatures, wrong keys, DTD and empty notes")
PY
