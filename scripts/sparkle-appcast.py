#!/usr/bin/env python3
"""Generate or prepend a Sparkle 2 appcast.xml for cchouse releases."""

from __future__ import annotations

import argparse
import base64
import binascii
from datetime import datetime, timezone
from email.utils import format_datetime, parsedate_to_datetime
import hashlib
import html
from html.parser import HTMLParser
import io
import os
from pathlib import Path
import re
import sys
import tempfile
from typing import BinaryIO
from xml.etree import ElementTree as ET
from xml.sax.saxutils import escape as xml_escape, quoteattr as xml_quoteattr


SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
SPARKLE_PREFIX = f"{{{SPARKLE_NS}}}"
CHANNEL_TITLE = "cchouse"
CHANNEL_LINK = "https://cchouse.app"
CHANNEL_LANGUAGE = "zh-CN"
OFFICIAL_REPO = "nana-fox/cchouse"
OFFICIAL_MIRROR_PREFIX = f"{CHANNEL_LINK}/downloads/releases/"
OFFICIAL_GITHUB_PREFIX = f"https://github.com/{OFFICIAL_REPO}/releases/download/"

VERSION_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9][A-Za-z0-9.-]*)?$")
OFFICIAL_ENCLOSURE_URL_RE = re.compile(
    r"^(?:"
    + re.escape(OFFICIAL_MIRROR_PREFIX)
    + r"|"
    + re.escape(OFFICIAL_GITHUB_PREFIX)
    + r")v([0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9][A-Za-z0-9.-]*)?)/"
    r"cchouse-v([0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9][A-Za-z0-9.-]*)?)-arm64\.dmg$"
)
POSITIVE_INT_RE = re.compile(r"^[1-9][0-9]*$")
MIN_SYS_RE = re.compile(r"^[0-9]+(?:\.[0-9]+){1,2}$")
ED_SIG_RE = re.compile(r"^[A-Za-z0-9+/]{86}==$")
ED_PUB_RE = re.compile(r"^[A-Za-z0-9+/]{43}=$")

SPARKLE_COMMENT_RE = re.compile(r"<!--\s*sparkle-(?:signatures|sign-warning):.*?-->", re.DOTALL)
# sign_update appends this block; length covers every byte before it.
SIGNATURE_BLOCK_RE = re.compile(
    rb"<!-- sparkle-signatures:\nedSignature: ([A-Za-z0-9+/]{86}==)\nlength: ([1-9][0-9]*)\n-->\n?\Z"
)
DTD_RE = re.compile(r"<!\s*(?:DOCTYPE|ENTITY)\b", re.IGNORECASE)

HTML_COMMENT_RE = re.compile(r"<!--.*?-->", re.DOTALL)
DANGEROUS_BLOCK_RE = re.compile(
    r"<(script|iframe|style|object|embed|svg|noscript|template)\b[^>]*>.*?</\1\s*>",
    re.IGNORECASE | re.DOTALL,
)
DANGEROUS_TAG_RE = re.compile(
    r"</?(?:script|iframe|img|svg|object|embed|style|link|meta|base|form|input|button|"
    r"textarea|select|audio|video|source|picture|track|frame|frameset|applet|marquee|"
    r"noscript|template|html|head|body)\b[^>]*>",
    re.IGNORECASE,
)
MD_IMAGE_RE = re.compile(r"!\[([^\]]*)\]\([^)]*\)")
MD_LINK_RE = re.compile(r"\[([^\]]+)\]\([^)]*\)")
CODE_SPAN_RE = re.compile(r"`([^`\n]+)`")
STRONG_RE = re.compile(r"\*\*([^*\n]+)\*\*")

ALLOWED_HTML_TAGS = frozenset({"h2", "h3", "h4", "p", "ul", "li", "strong", "code", "br"})
ENCLOSURE_ATTR_ORDER = ("url", "length", "type", f"{SPARKLE_PREFIX}edSignature")

# RFC 8032 Ed25519 constants for optional SUPublicEDKey verification without third-party libraries.
_ED_P = (1 << 255) - 19
_ED_L = (1 << 252) + 27742317777372353535851937790883648493
_ED_D = (-121665 * pow(121666, _ED_P - 2, _ED_P)) % _ED_P


def _ed_xrecover(y: int) -> int:
    xx = (y * y - 1) * pow(_ED_D * y * y + 1, _ED_P - 2, _ED_P) % _ED_P
    x = pow(xx, (_ED_P + 3) // 8, _ED_P)
    if (x * x - xx) % _ED_P != 0:
        x = (x * pow(2, (_ED_P - 1) // 4, _ED_P)) % _ED_P
    if x % 2 != 0:
        x = _ED_P - x
    return x


_ED_BY = (4 * pow(5, _ED_P - 2, _ED_P)) % _ED_P
_ED_BX = _ed_xrecover(_ED_BY)
_ED_B = (_ED_BX % _ED_P, _ED_BY % _ED_P, 1, (_ED_BX * _ED_BY) % _ED_P)


def _ed_point_add(p1: tuple[int, int, int, int], p2: tuple[int, int, int, int]) -> tuple[int, int, int, int]:
    x1, y1, z1, t1 = p1
    x2, y2, z2, t2 = p2
    a = (y1 - x1) * (y2 - x2) % _ED_P
    b = (y1 + x1) * (y2 + x2) % _ED_P
    c = 2 * _ED_D * t1 * t2 % _ED_P
    d = 2 * z1 * z2 % _ED_P
    e = (b - a) % _ED_P
    f = (d - c) % _ED_P
    g = (d + c) % _ED_P
    h = (b + a) % _ED_P
    return (e * f % _ED_P, g * h % _ED_P, f * g % _ED_P, e * h % _ED_P)


def _ed_scalarmult(pt: tuple[int, int, int, int], scalar: int) -> tuple[int, int, int, int]:
    result = (0, 1, 1, 0)
    current = pt
    while scalar > 0:
        if scalar & 1:
            result = _ed_point_add(result, current)
        current = _ed_point_add(current, current)
        scalar >>= 1
    return result


def _ed_encodepoint(pt: tuple[int, int, int, int]) -> bytes:
    x, y, z, _ = pt
    zi = pow(z, _ED_P - 2, _ED_P)
    x = (x * zi) % _ED_P
    y = (y * zi) % _ED_P
    return (y | ((x & 1) << 255)).to_bytes(32, "little")


def _ed_decodepoint(data: bytes) -> tuple[int, int, int, int] | None:
    if len(data) != 32:
        return None
    y = int.from_bytes(data, "little")
    sign = y >> 255
    y &= (1 << 255) - 1
    if y >= _ED_P:
        return None
    xx = (y * y - 1) * pow(_ED_D * y * y + 1, _ED_P - 2, _ED_P) % _ED_P
    x = pow(xx, (_ED_P + 3) // 8, _ED_P)
    if (x * x - xx) % _ED_P != 0:
        x = (x * pow(2, (_ED_P - 1) // 4, _ED_P)) % _ED_P
    if (x * x - xx) % _ED_P != 0:
        return None
    if x == 0 and sign:
        return None
    if (x & 1) != sign:
        x = _ED_P - x
    return (x, y, 1, (x * y) % _ED_P)


def ed25519_verify(pub_bytes: bytes, stream: BinaryIO, sig_bytes: bytes) -> bool:
    if len(pub_bytes) != 32 or len(sig_bytes) != 64:
        return False
    a_pt = _ed_decodepoint(pub_bytes)
    r_pt = _ed_decodepoint(sig_bytes[:32])
    s_int = int.from_bytes(sig_bytes[32:], "little")
    if a_pt is None or r_pt is None or s_int >= _ED_L:
        return False
    hasher = hashlib.sha512()
    hasher.update(sig_bytes[:32])
    hasher.update(pub_bytes)
    while chunk := stream.read(1024 * 1024):
        hasher.update(chunk)
    k = int.from_bytes(hasher.digest(), "little") % _ED_L
    lhs = _ed_encodepoint(_ed_scalarmult(_ED_B, s_int))
    rhs = _ed_encodepoint(_ed_point_add(r_pt, _ed_scalarmult(a_pt, k)))
    return lhs == rhs


def decode_canonical_base64(value: str, expected_bytes: int, pattern: re.Pattern[str], label: str) -> bytes:
    if not pattern.fullmatch(value):
        raise ValueError(f"invalid {label} format")
    try:
        raw = base64.b64decode(value.encode("ascii"), validate=True)
    except (UnicodeEncodeError, binascii.Error, ValueError) as exc:
        raise ValueError(f"invalid {label} Base64") from exc
    if len(raw) != expected_bytes or base64.b64encode(raw).decode("ascii") != value:
        raise ValueError(f"{label} must be canonical Base64 encoding of {expected_bytes} bytes")
    return raw


class _SafeHTMLValidator(HTMLParser):
    def __init__(self) -> None:
        super().__init__(convert_charrefs=False)

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        if tag not in ALLOWED_HTML_TAGS:
            raise ValueError(f"disallowed HTML tag in release notes: <{tag}>")
        if attrs:
            raise ValueError(f"disallowed HTML attributes on <{tag}> in release notes")

    def handle_startendtag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        self.handle_starttag(tag, attrs)

    def handle_endtag(self, tag: str) -> None:
        if tag not in ALLOWED_HTML_TAGS:
            raise ValueError(f"disallowed HTML closing tag in release notes: </{tag}>")


def _strip_until_fixed(pattern: re.Pattern[str], text: str) -> str:
    while True:
        updated = pattern.sub("", text)
        if updated == text:
            return updated
        text = updated


def _render_inline(text: str) -> str:
    out: list[str] = []
    last = 0
    for match in CODE_SPAN_RE.finditer(text):
        segment = html.escape(text[last:match.start()], quote=True)
        segment = STRONG_RE.sub(r"<strong>\1</strong>", segment)
        out.append(segment)
        out.append(f"<code>{html.escape(match.group(1), quote=True)}</code>")
        last = match.end()
    tail = html.escape(text[last:], quote=True)
    tail = STRONG_RE.sub(r"<strong>\1</strong>", tail)
    out.append(tail)
    return "".join(out)


def render_notes_html(raw_text: str) -> str:
    text = raw_text.replace("\r\n", "\n").replace("\r", "\n")
    text = _strip_until_fixed(HTML_COMMENT_RE, text)
    text = _strip_until_fixed(DANGEROUS_BLOCK_RE, text)
    text = _strip_until_fixed(DANGEROUS_TAG_RE, text)
    text = MD_IMAGE_RE.sub(lambda m: m.group(1), text)
    text = MD_LINK_RE.sub(lambda m: m.group(1), text)

    blocks: list[str] = []
    paragraph: list[str] = []
    list_items: list[str] = []

    def flush_paragraph() -> None:
        if paragraph:
            rendered_lines = [_render_inline(line) for line in paragraph]
            blocks.append(f"<p>{'<br/>'.join(rendered_lines)}</p>")
            paragraph.clear()

    def flush_list() -> None:
        if list_items:
            items_html = "\n".join(f"<li>{_render_inline(item)}</li>" for item in list_items)
            blocks.append(f"<ul>\n{items_html}\n</ul>")
            list_items.clear()

    for raw_line in text.split("\n"):
        line = raw_line.strip()
        if not line:
            flush_paragraph()
            flush_list()
            continue
        heading = re.match(r"^(#{1,6})\s+(.*)$", line)
        if heading:
            flush_paragraph()
            flush_list()
            level = min(len(heading.group(1)) + 1, 4)
            content = heading.group(2).strip()
            if content:
                blocks.append(f"<h{level}>{_render_inline(content)}</h{level}>")
            continue
        bullet = re.match(r"^(?:[-*+]|\d+\.)\s+(.*)$", line)
        if bullet:
            flush_paragraph()
            item_text = bullet.group(1).strip()
            if item_text:
                list_items.append(item_text)
            continue
        flush_list()
        paragraph.append(line)

    flush_paragraph()
    flush_list()

    rendered = "\n".join(blocks).strip()
    if not rendered:
        raise ValueError("release notes produced no safe renderable text")

    validator = _SafeHTMLValidator()
    validator.feed(rendered)
    validator.close()
    return rendered


# The update feed screens descriptions for active content even when Sparkle
# displays them as text. Check the final characters, without rewriting them.
UNSAFE_TAG = re.compile(
    r"<[\s\ufeff]*(?:/[\s\ufeff]*)?(script|iframe|frame|frameset|object|embed|applet|link|style|meta|"
    r"base|form|svg|math|video|audio|source|track|picture|portal|img)(?=[\s\ufeff/>]|$)", re.I
)
RESOURCE_ATTRIBUTES = frozenset(
    "src srcset poster background action formaction xlink:href ping codebase data lowsrc dynsrc longdesc".split()
)
TAG_START = re.compile(r"<[ \t\r\n\f]*[a-zA-Z0-9:-]+")
# Consume quoted values whole (including '>') and stop at the first unquoted
# '>' or end of input. A placeholder such as <env> has no attributes.
TAG_TOKEN = re.compile(
    r"""([^\t\r\n\f =>/]+)?[ \t\r\n\f]*=[ \t\r\n\f]*(?:"([^"]*)"?|'([^']*)'?|([^\t\r\n\f >]*))"""
    r"""|([^\t\r\n\f =>/]+)|[ \t\r\n\f/]+|>"""
)


def _decode_reference(match: re.Match[str]) -> str:
    # Numeric HTML references may omit ';'. CSS hex escapes use the same
    # code points. Match just the named references used by the feed check.
    if match.lastindex == 3:
        return {"amp": "&", "lt": "<", "gt": ">", "quot": '"', "apos": "'",
                "colon": ":", "tab": "\t", "newline": "\n"}[match[3].lower()]
    digits = match[match.lastindex].lstrip("0")
    if not digits or len(digits) > 7:
        return ""
    point = int(digits, 16 if match[1] else 10)
    return chr(point) if point <= 0x10FFFF else ""


def check_notes_text(text: str) -> None:
    def reject(reason: str) -> None:
        raise ValueError(f"release notes contain {reason}; rephrase the markup as plain text")

    forbidden = UNSAFE_TAG.search(text)
    if forbidden:
        reject(f"a disallowed <{forbidden[1]}> tag")
    pos = 0
    while start := TAG_START.search(text, pos):
        pos = start.end()
        for token in TAG_TOKEN.finditer(text, pos):
            pos = token.end()
            if token[0] == ">":
                break
            assigned, double, single, unquoted, bare = token.groups("")
            name = (assigned or bare).lower()
            if not name:
                continue
            if re.fullmatch(r"on[a-z]+", name):
                reject("an event handler attribute")
            if name in RESOURCE_ATTRIBUTES:
                reject(f"a resource attribute ({name})")
            value = double or single or unquoted
            decoded = re.sub(r"&#x([0-9a-f]+);?|&#([0-9]+);?|&(amp|lt|gt|quot|apos|colon|tab|newline);",
                             _decode_reference, value, flags=re.I | re.ASCII)
            compact = re.sub(r"[\x00-\x20]+", "", re.sub(r"^[\s\ufeff]+", "", decoded)).lower()
            if name == "href" and compact and not compact.startswith(("https://", "#")):
                reject("an href that requires https:// or a #fragment")
            if name == "style":
                css = re.sub(r"/\*.*?\*/", "", decoded, flags=re.S)
                css = re.sub(r"\\([0-9a-fA-F]{1,6})[\s\ufeff]?", _decode_reference, css)
                css = re.sub(r"\\(.)", r"\1", css)
                css = re.sub(r"[\s\ufeff]", " ", css)
                if re.search(r"\b(?:url|expression) *\(|@import\b|(?:\bbehavior|-moz-binding) *:", css, re.I | re.ASCII):
                    reject("an active style attribute")
                continue
            if compact.startswith(("javascript:", "vbscript:", "data:")):
                reject("an unsafe URI scheme")


def render_notes_text(raw_text: str, version: str) -> str:
    """Use Sparkle's native text view while retaining the existing Markdown sanitizer."""
    rendered = render_notes_html(raw_text).replace("<br/>", "\n")
    root = ET.fromstring(f"<body>{rendered}</body>")
    blocks = []
    for block in root:
        if block.tag == "ul":
            blocks.append("\n".join("• " + "".join(item.itertext()) for item in block))
        else:
            blocks.append("".join(block.itertext()))

    # Sparkle interprets a leading HTTP(S) URL as a separate release notes link.
    if not root[0].tag.startswith("h") or blocks[0].lower().startswith(("https://", "http://")):
        blocks.insert(0, f"cchouse v{version}")
    return "\n\n".join(blocks)


def _format_qname(name: str) -> str:
    if name.startswith(SPARKLE_PREFIX):
        return f"sparkle:{name[len(SPARKLE_PREFIX):]}"
    if "{" in name or "}" in name:
        raise ValueError(f"unsupported XML namespace in appcast: {name}")
    return name


def _cdata(text: str) -> str:
    return "<![CDATA[" + text.replace("]]>", "]]]]><![CDATA[>") + "]]>"


def _serialize_attrs(tag: str, attrib: dict[str, str]) -> str:
    if not attrib:
        return ""
    if tag == "enclosure":
        order = {key: idx for idx, key in enumerate(ENCLOSURE_ATTR_ORDER)}
        keys = sorted(attrib.keys(), key=lambda k: (order.get(k, len(order)), _format_qname(k)))
    else:
        keys = sorted(attrib.keys(), key=_format_qname)
    parts = [f" {_format_qname(k)}={xml_quoteattr(attrib[k])}" for k in keys]
    return "".join(parts)


def _serialize_element(elem: ET.Element, level: int) -> str:
    indent = "  " * level
    qname = _format_qname(elem.tag)
    attrs = _serialize_attrs(qname, elem.attrib)
    children = list(elem)
    text = elem.text or ""

    if not children:
        if qname == "description":
            return f"{indent}<description{attrs}>{_cdata(text)}</description>"
        if not text:
            return f"{indent}<{qname}{attrs}/>"
        return f"{indent}<{qname}{attrs}>{xml_escape(text)}</{qname}>"

    lines = [f"{indent}<{qname}{attrs}>"]
    for child in children:
        lines.append(_serialize_element(child, level + 1))
    lines.append(f"{indent}</{qname}>")
    return "\n".join(lines)


def official_mirror_url(version: str) -> str:
    return f"{OFFICIAL_MIRROR_PREFIX}v{version}/cchouse-v{version}-arm64.dmg"


def official_github_url(version: str) -> str:
    return f"{OFFICIAL_GITHUB_PREFIX}v{version}/cchouse-v{version}-arm64.dmg"


def official_urls(version: str) -> tuple[str, str]:
    return (official_mirror_url(version), official_github_url(version))


def validate_official_enclosure_url(url: str, expected_version: str | None = None) -> str:
    match = OFFICIAL_ENCLOSURE_URL_RE.fullmatch(url)
    if not match or match.group(1) != match.group(2):
        raise ValueError(f"previous appcast item enclosure url is not an official release URL: {url!r}")
    url_version = match.group(1)
    if expected_version is not None and url_version != expected_version:
        raise ValueError(
            f"previous appcast item enclosure url version ({url_version!r}) does not match "
            f"sparkle:shortVersionString ({expected_version!r})"
        )
    return url_version


def load_previous_items(path: Path) -> tuple[list[ET.Element], int | None]:
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"previous appcast is not a regular file: {path}")
    raw = path.read_text(encoding="utf-8")
    if DTD_RE.search(raw):
        raise ValueError("previous appcast must not contain DTD or entity declarations")
    cleaned = SPARKLE_COMMENT_RE.sub("", raw).strip()
    try:
        root = ET.fromstring(cleaned)
    except ET.ParseError as exc:
        raise ValueError(f"invalid previous appcast XML: {exc}") from exc

    if root.tag != "rss" or root.attrib.get("version") != "2.0":
        raise ValueError("previous appcast root must be <rss version=\"2.0\">")
    channels = [child for child in root if child.tag == "channel"]
    if len(channels) != 1:
        raise ValueError("previous appcast must contain exactly one <channel>")
    channel = channels[0]

    items: list[ET.Element] = []
    max_build: int | None = None
    for child in channel:
        if child.tag != "item":
            continue
        version_el = child.find(f"{SPARKLE_PREFIX}version")
        if version_el is None or not version_el.text or not POSITIVE_INT_RE.fullmatch(version_el.text.strip()):
            raise ValueError("previous appcast item is missing a positive integer sparkle:version")
        item_build = int(version_el.text.strip())
        if max_build is None or item_build > max_build:
            max_build = item_build
        short_el = child.find(f"{SPARKLE_PREFIX}shortVersionString")
        short_version: str | None = None
        if short_el is not None and short_el.text and short_el.text.strip():
            short_version = short_el.text.strip()
            if not VERSION_RE.fullmatch(short_version):
                raise ValueError(f"previous appcast item has invalid sparkle:shortVersionString: {short_version!r}")
        enclosures = [sub for sub in child if sub.tag == "enclosure"]
        if len(enclosures) != 1:
            raise ValueError(
                f"previous appcast item must contain exactly one direct <enclosure>, found {len(enclosures)}"
            )
        if len(child.findall(".//enclosure")) != 1:
            raise ValueError("previous appcast item must not contain nested <enclosure> elements")
        enclosure = enclosures[0]
        for attr in ("url", "length", f"{SPARKLE_PREFIX}edSignature"):
            if not enclosure.attrib.get(attr):
                raise ValueError(f"previous appcast item enclosure is missing {attr}")
        validate_official_enclosure_url(enclosure.attrib["url"], short_version)
        # Also covers signed feeds reused on resume, after signature verification.
        for desc in child.findall("description"):
            if desc.get(f"{SPARKLE_PREFIX}format") == "plain-text":
                if len(desc):
                    raise ValueError("plain-text release notes must not contain nested XML elements")
                check_notes_text(desc.text or "")
        items.append(child)
    return items, max_build


def build_new_item(
    *,
    version: str,
    build: int,
    dmg_length: int,
    url: str,
    ed_signature: str,
    min_system_version: str,
    phased_rollout: int | None,
    description_text: str,
    pub_date: str,
) -> ET.Element:
    item = ET.Element("item")

    title_el = ET.SubElement(item, "title")
    title_el.text = f"cchouse v{version}"

    pub_el = ET.SubElement(item, "pubDate")
    pub_el.text = pub_date

    ver_el = ET.SubElement(item, f"{SPARKLE_PREFIX}version")
    ver_el.text = str(build)

    short_el = ET.SubElement(item, f"{SPARKLE_PREFIX}shortVersionString")
    short_el.text = version

    min_el = ET.SubElement(item, f"{SPARKLE_PREFIX}minimumSystemVersion")
    min_el.text = min_system_version

    if phased_rollout is not None:
        rollout_el = ET.SubElement(item, f"{SPARKLE_PREFIX}phasedRolloutInterval")
        rollout_el.text = str(phased_rollout)

    check_notes_text(description_text)
    desc_el = ET.SubElement(item, "description", {f"{SPARKLE_PREFIX}format": "plain-text"})
    desc_el.text = description_text

    ET.SubElement(
        item,
        "enclosure",
        {
            "url": url,
            "length": str(dmg_length),
            "type": "application/octet-stream",
            f"{SPARKLE_PREFIX}edSignature": ed_signature,
        },
    )
    return item


def serialize_appcast(items: list[ET.Element]) -> str:
    lines = [
        '<?xml version="1.0" encoding="utf-8"?>',
        f'<rss version="2.0" xmlns:sparkle="{SPARKLE_NS}">',
        "  <channel>",
        f"    <title>{xml_escape(CHANNEL_TITLE)}</title>",
        f"    <link>{xml_escape(CHANNEL_LINK)}</link>",
        f"    <language>{xml_escape(CHANNEL_LANGUAGE)}</language>",
    ]
    for item in items:
        lines.append(_serialize_element(item, 2))
    lines.append("  </channel>")
    lines.append("</rss>")
    return "\n".join(lines) + "\n"


def atomic_write(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=".appcast.", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as stream:
            stream.write(content)
        os.replace(tmp_name, path)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def verify_signed_appcast(argv: list[str]) -> int:
    """Check an existing signed appcast with the App's public key: feed signature, newest item and its image."""
    parser = argparse.ArgumentParser(prog="sparkle-appcast.py verify", description=verify_signed_appcast.__doc__)
    parser.add_argument("appcast", type=Path)
    parser.add_argument("--version", required=True)
    parser.add_argument("--build", required=True)
    parser.add_argument("--dmg", type=Path, required=True)
    parser.add_argument("--public-key", required=True)
    args = parser.parse_args(argv)

    pub_bytes = decode_canonical_base64(args.public_key, 32, ED_PUB_RE, "--public-key")
    raw = args.appcast.read_bytes()
    block = SIGNATURE_BLOCK_RE.search(raw)
    if not block or raw.count(b"sparkle-signatures:") != 1:
        raise ValueError("appcast must carry exactly one signature block at its end")
    signature = decode_canonical_base64(block[1].decode(), 64, ED_SIG_RE, "appcast signature")
    if int(block[2]) != block.start() or not ed25519_verify(pub_bytes, io.BytesIO(raw[:block.start()]), signature):
        raise ValueError("appcast signature does not match the App public key")

    items, _ = load_previous_items(args.appcast)
    item = items[0] if items else ET.Element("item")
    enclosure = item.find("enclosure")
    found = (item.findtext(f"{SPARKLE_PREFIX}shortVersionString"), item.findtext(f"{SPARKLE_PREFIX}version"),
             enclosure.attrib["length"] if enclosure is not None else None)
    expected = (args.version, args.build, str(args.dmg.stat().st_size))
    if found != expected:
        raise ValueError(f"newest appcast item is not this release: version, build and length {found}, expected {expected}")
    dmg_signature = decode_canonical_base64(
        enclosure.attrib[f"{SPARKLE_PREFIX}edSignature"], 64, ED_SIG_RE, "appcast item signature"
    )
    with args.dmg.open("rb") as stream:
        if not ed25519_verify(pub_bytes, stream, dmg_signature):
            raise ValueError("appcast item signature does not match the DMG")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--version", required=True, help="Release version without leading v (e.g. 0.1.31)")
    parser.add_argument("--build", required=True, help="Positive integer CFBundleVersion (e.g. 32)")
    parser.add_argument("--dmg", type=Path, required=True, help="Final stapled DMG file path")
    parser.add_argument(
        "--url",
        help="Official release DMG download URL (defaults to https://cchouse.app/downloads/releases/v<version>/cchouse-v<version>-arm64.dmg)",
    )
    parser.add_argument("--ed-signature", required=True, help="Canonical 88-char Base64 Ed25519 signature")
    parser.add_argument("--min-system-version", default="14.0", help="Minimum macOS version (default: 14.0)")
    parser.add_argument("--phased-rollout", help="Optional positive integer phased rollout interval in seconds")
    parser.add_argument("--notes-file", type=Path, help="Optional Markdown/plain-text release notes file")
    parser.add_argument("--previous-appcast", type=Path, help="Optional existing appcast.xml to prepend to")
    parser.add_argument("--public-key", help="Optional canonical Base64 SUPublicEDKey to verify --ed-signature")
    parser.add_argument("--pub-date", help="Optional RFC 2822 UTC pubDate override (defaults to current UTC)")
    parser.add_argument("--out", type=Path, required=True, help="Output unsigned appcast.xml path")
    args = parser.parse_args(argv)

    if not VERSION_RE.fullmatch(args.version):
        raise ValueError(f"invalid --version: {args.version!r}")
    if not POSITIVE_INT_RE.fullmatch(args.build):
        raise ValueError(f"--build must be a positive integer, got {args.build!r}")
    build_int = int(args.build)

    if args.dmg.is_symlink() or not args.dmg.is_file():
        raise ValueError(f"--dmg must be an existing regular file: {args.dmg}")
    dmg_length = args.dmg.stat().st_size
    if dmg_length <= 0:
        raise ValueError(f"--dmg must not be empty: {args.dmg}")

    allowed_urls = official_urls(args.version)
    enclosure_url = args.url if args.url is not None else allowed_urls[0]
    if enclosure_url not in allowed_urls:
        raise ValueError(
            f"--url must equal {allowed_urls[0]!r} or {allowed_urls[1]!r}, got {enclosure_url!r}"
        )

    sig_bytes = decode_canonical_base64(args.ed_signature, 64, ED_SIG_RE, "--ed-signature")

    if args.public_key is not None:
        pub_bytes = decode_canonical_base64(args.public_key, 32, ED_PUB_RE, "--public-key")
        with args.dmg.open("rb") as stream:
            if not ed25519_verify(pub_bytes, stream, sig_bytes):
                raise ValueError("EdDSA signature does not match --dmg and --public-key")

    if not MIN_SYS_RE.fullmatch(args.min_system_version):
        raise ValueError(f"invalid --min-system-version: {args.min_system_version!r}")

    phased_rollout: int | None = None
    if args.phased_rollout is not None:
        if not POSITIVE_INT_RE.fullmatch(args.phased_rollout):
            raise ValueError(f"--phased-rollout must be a positive integer, got {args.phased_rollout!r}")
        phased_rollout = int(args.phased_rollout)

    if args.pub_date is not None:
        try:
            parsed_dt = parsedate_to_datetime(args.pub_date)
            if parsed_dt.tzinfo is None:
                raise ValueError("missing timezone")
            pub_date = format_datetime(parsed_dt.astimezone(timezone.utc))
        except Exception as exc:
            raise ValueError(f"invalid --pub-date: {args.pub_date!r}") from exc
    else:
        pub_date = format_datetime(datetime.now(timezone.utc))

    if args.notes_file is not None:
        if args.notes_file.is_symlink() or not args.notes_file.is_file():
            raise ValueError(f"--notes-file must be an existing regular file: {args.notes_file}")
        description_text = render_notes_text(args.notes_file.read_text(encoding="utf-8"), args.version)
    else:
        description_text = f"cchouse v{args.version}"

    previous_items: list[ET.Element] = []
    if args.previous_appcast is not None:
        previous_items, max_existing = load_previous_items(args.previous_appcast)
        if max_existing is not None and build_int <= max_existing:
            raise ValueError(
                f"new sparkle:version ({build_int}) must be strictly greater than existing maximum ({max_existing})"
            )

    new_item = build_new_item(
        version=args.version,
        build=build_int,
        dmg_length=dmg_length,
        url=enclosure_url,
        ed_signature=args.ed_signature,
        min_system_version=args.min_system_version,
        phased_rollout=phased_rollout,
        description_text=description_text,
        pub_date=pub_date,
    )

    xml_output = serialize_appcast([new_item, *previous_items])
    # Sanity-check that the emitted XML parses cleanly before writing.
    ET.fromstring(xml_output)
    atomic_write(args.out, xml_output)
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(verify_signed_appcast(sys.argv[2:]) if sys.argv[1:2] == ["verify"] else main())
    except (OSError, ValueError) as exc:
        sys.exit(f"sparkle-appcast: {exc}")
