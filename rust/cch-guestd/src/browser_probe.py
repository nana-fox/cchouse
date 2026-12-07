import json, os, re, sqlite3, stat, struct, sys, time

START = time.monotonic()
O_CLOEXEC = getattr(os, "O_CLOEXEC", 0)
DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | O_CLOEXEC
FILE_FLAGS = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | O_CLOEXEC
HOME = sys.argv[2]
UID = int(sys.argv[3])
PROFILE_DIRS = (".config", "chromium", "Default")


class Degrade(Exception):
    pass


def fail():
    raise Degrade()


# -- files: every component is opened relative to its parent with O_NOFOLLOW and checked by fstat


def open_dir(parent, name, uid):
    fd = os.open(name, DIR_FLAGS, dir_fd=parent)
    info = os.fstat(fd)
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != uid:
        os.close(fd)
        fail()
    return fd


def walk(root, names, uid):
    fd = os.dup(root)
    try:
        for name in names:
            child = open_dir(fd, name, uid)
            os.close(fd)
            fd = child
    except BaseException:
        os.close(fd)
        raise
    return fd


def open_file(dfd, name, uid):
    """A regular file owned by `uid` with a single link, or a failure."""
    fd = os.open(name, FILE_FLAGS, dir_fd=dfd)
    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode) or info.st_uid != uid or info.st_nlink != 1:
        os.close(fd)
        fail()
    return fd, info


def identity(info):
    return (info.st_dev, info.st_ino)


# The one `Default` profile both stages read: opened before the cookie gate, never by path again.
_root = os.open(HOME, DIR_FLAGS)
if not stat.S_ISDIR(os.fstat(_root).st_mode):
    fail()
PROFILE = walk(_root, PROFILE_DIRS, UID)
os.close(_root)
# cookie probe: begin
COLUMNS = ("host_key", "name", "expires_utc")
QUERY = "SELECT EXISTS(SELECT 1 FROM main.cookies WHERE host_key IN ('.claude.ai','claude.ai') AND name='sessionKey' AND expires_utc > (CAST(strftime('%s','now') AS INTEGER)+11644473600)*1000000)"
# `Network/Cookies` wins; `Cookies` only when `Network` or `Network/Cookies` does not exist.
cookie_fd = None
try:
    network = open_dir(PROFILE, "Network", UID)
except FileNotFoundError:
    network = None
if network is not None:
    try:
        cookie_fd, cookie_info = open_file(network, "Cookies", UID)
        relative = "Network/Cookies"
    except FileNotFoundError:
        pass
    finally:
        os.close(network)
if cookie_fd is None:
    cookie_fd, cookie_info = open_file(PROFILE, "Cookies", UID)
    relative = "Cookies"
# argv[1] must be the URI the host built for the same file; SQLite itself never opens that path.
profile_path = HOME.rstrip("/") + "/" + "/".join(PROFILE_DIRS)
cookie_path = profile_path + "/" + relative
uri = "file:" + "".join(
    chr(b) if chr(b).isascii() and (chr(b).isalnum() or chr(b) in "-._~/") else "%%%02X" % b
    for b in os.fsencode(cookie_path)
) + "?mode=ro&immutable=1"
if sys.argv[1] != uri:
    sys.exit(5)
pinned = identity(cookie_info)
FD_DIR = "/proc/self/fd" if sys.platform.startswith("linux") else "/dev/fd"


def opened():
    """(st_dev, st_ino) of every descriptor this process holds."""
    result = {}
    for name in os.listdir(FD_DIR):
        try:
            result[int(name)] = identity(os.fstat(int(name)))
        except OSError:
            pass
    return result


def sqlite_reads_pinned(before):
    # SQLite resolves symlinks in the name it is given (`/proc/self/fd/N` is one), so the
    # descriptors it opened are checked too: each must be the verified file, and one must exist.
    fresh = [ident for fd, ident in opened().items() if before.get(fd) != ident]
    if not fresh or any(ident != pinned for ident in fresh):
        sys.exit(5)


# The connection reads the already verified descriptor, never the user-controlled path.
try:
    before = opened()
    conn = sqlite3.connect("file:%s/%d?mode=ro&immutable=1" % (FD_DIR, cookie_fd), uri=True)
    sqlite_reads_pinned(before)
    conn.execute("PRAGMA trusted_schema = OFF")
    # schema checks
    tables = conn.execute("PRAGMA main.table_list('cookies')").fetchall()
    if len(tables) != 1 or tables[0][:3] != ("main", "cookies", "table"):
        sys.exit(2)
    columns = conn.execute("PRAGMA main.table_xinfo('cookies')").fetchall()
    for column in COLUMNS:
        found = [row for row in columns if row[1] == column]
        if len(found) != 1 or found[0][6] != 0:
            sys.exit(3)
    # authorizer
    def auth(action, arg1, arg2, db, source):
        if action == sqlite3.SQLITE_READ:
            allowed = db == "main" and arg1 == "cookies" and arg2 in COLUMNS
            return sqlite3.SQLITE_OK if allowed else sqlite3.SQLITE_DENY
        if action == sqlite3.SQLITE_SELECT:
            return sqlite3.SQLITE_OK
        if action == sqlite3.SQLITE_FUNCTION:
            return sqlite3.SQLITE_OK if arg2 == "strftime" else sqlite3.SQLITE_DENY
        return sqlite3.SQLITE_DENY
    conn.set_authorizer(auth)
    row = conn.execute(QUERY).fetchone()
    if not row or row[0] not in (0, 1):
        sys.exit(4)
    conn.close()
finally:
    os.close(cookie_fd)
LOGGED_IN = row[0] == 1
del conn, row
# cookie probe: end
# Metadata: runs only after the gate above found an unexpired session, never reopens that
# database, and degrades any failure to the bare session line.

BUDGET = 0.9
OUTPUT_LIMIT = 1024
MAX_ENTRIES = 512
MAX_FILES = 64
MAX_READ = 32 << 20
MAX_INFLATE = 16 << 20
MAX_DEPTH = 32
MAX_NODES = 200000
BLOCK = 32768
ORIGIN = "https://claude.ai"
LS_KEYS = ("rq-cache-confirmed-account", "shell:whose", "shell:org")
IDB_KEY = "react-query-cache"
PLANS = ("Free", "Pro", "Max", "Max 5x", "Max 20x", "Team", "Enterprise")
BIDI = frozenset("\u061c\u200e\u200f\u202a\u202b\u202c\u202d\u202e\u2066\u2067\u2068\u2069")
UUID = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\Z")
DB_FILE = re.compile(r"(?:CURRENT|MANIFEST-[0-9]{1,20}|[0-9]{1,20}\.(?:ldb|sst|log))\Z")
HEX = re.compile(r"[0-9a-f]{1,16}\Z")


class Limits:
    def __init__(self):
        self.read = 0
        self.inflated = 0
        self.files = 0
        self.nodes = 0

    def tick(self):
        if time.monotonic() - START > BUDGET:
            fail()

    def charge_read(self, size):
        self.tick()
        self.files += 1
        self.read += size
        if self.files > MAX_FILES or self.read > MAX_READ:
            fail()

    def charge_inflate(self, size):
        self.inflated += size
        if self.inflated > MAX_INFLATE:
            fail()

    def charge_node(self, count=1):
        self.nodes += count
        if self.nodes > MAX_NODES:
            fail()
        if count > 1 or not self.nodes & 1023:
            self.tick()


LIMITS = Limits()

# masked CRC32C (Castagnoli), sliced four bytes at a time
_T0 = []
for _i in range(256):
    _c = _i
    for _ in range(8):
        _c = (_c >> 1) ^ (0x82F63B78 if _c & 1 else 0)
    _T0.append(_c)
_T1 = [_T0[c & 0xFF] ^ (c >> 8) for c in _T0]
_T2 = [_T0[c & 0xFF] ^ (c >> 8) for c in _T1]
_T3 = [_T0[c & 0xFF] ^ (c >> 8) for c in _T2]
_WIDE = []


def crc32c(view, crc=0):
    crc ^= 0xFFFFFFFF
    view = memoryview(view)
    n = len(view) & ~3
    if n >= 4096 and sys.byteorder == "little":
        if not _WIDE:
            _WIDE.append([_T3[x & 0xFF] ^ _T2[x >> 8] for x in range(65536)])
            _WIDE.append([_T1[x & 0xFF] ^ _T0[x >> 8] for x in range(65536)])
        low, high = _WIDE
        for word in view[:n].cast("I"):
            crc ^= word
            crc = low[crc & 0xFFFF] ^ high[crc >> 16]
        view = view[n:]
    for byte in view:
        crc = _T0[(crc ^ byte) & 0xFF] ^ (crc >> 8)
    return crc ^ 0xFFFFFFFF


def masked(crc):
    return (((crc >> 15) | (crc << 17)) + 0xA282EAD8) & 0xFFFFFFFF


def varint(data, pos, bits=64, end=None):
    end = len(data) if end is None else end
    result = 0
    shift = 0
    while True:
        if pos >= end or shift >= bits:
            fail()
        byte = data[pos]
        pos += 1
        result |= (byte & 0x7F) << shift
        shift += 7
        if not byte & 0x80:
            if result >> bits:
                fail()
            return result, pos


def prefixed(data, pos):
    size, pos = varint(data, pos, 32)
    if pos + size > len(data):
        fail()
    return data[pos:pos + size], pos + size


def snappy(src):
    size, pos = varint(src, 0, 32)
    if size > MAX_INFLATE:
        fail()
    LIMITS.charge_inflate(size)
    out = bytearray()
    end = len(src)
    steps = 0
    while pos < end:
        steps += 1
        if not steps & 4095:
            LIMITS.tick()
        tag = src[pos]
        pos += 1
        kind = tag & 3
        if kind == 0:
            length = tag >> 2
            if length >= 60:
                width = length - 59
                if pos + width > end:
                    fail()
                length = int.from_bytes(src[pos:pos + width], "little")
                pos += width
            length += 1
            if pos + length > end or len(out) + length > size:
                fail()
            out += src[pos:pos + length]
            pos += length
            continue
        if kind == 1:
            if pos + 1 > end:
                fail()
            length = ((tag >> 2) & 7) + 4
            offset = ((tag >> 5) << 8) | src[pos]
            pos += 1
        else:
            width = 2 if kind == 2 else 4
            if pos + width > end:
                fail()
            length = (tag >> 2) + 1
            offset = int.from_bytes(src[pos:pos + width], "little")
            pos += width
        if offset == 0 or offset > len(out) or len(out) + length > size:
            fail()
        start = len(out) - offset
        if offset >= length:
            out += out[start:start + length]
        else:
            pattern = bytes(out[start:])
            out += (pattern * (length // offset + 1))[:length]
    if len(out) != size:
        fail()
    return bytes(out)


def list_dir(fd):
    names = []
    with os.scandir(fd) as entries:
        for entry in entries:
            if len(names) >= MAX_ENTRIES:
                fail()
            names.append(entry.name)
    return names


def snapshot(info):
    return (info.st_ino, info.st_size, info.st_mtime_ns)


def read_file(dfd, name, uid, pattern=DB_FILE):
    if not pattern.match(name):
        fail()
    fd = os.open(name, FILE_FLAGS, dir_fd=dfd)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != uid or info.st_nlink != 1:
            fail()
        size = info.st_size
        LIMITS.charge_read(size)
        chunks = []
        left = size
        while left:
            chunk = os.read(fd, min(left, 1 << 20))
            if not chunk:
                fail()
            chunks.append(chunk)
            left -= len(chunk)
        if os.read(fd, 1) or snapshot(os.fstat(fd)) != snapshot(info):
            fail()
        return b"".join(chunks), snapshot(info)
    finally:
        os.close(fd)


def unchanged(dfd, seen):
    for name, snap in seen.items():
        info = os.stat(name, dir_fd=dfd, follow_symlinks=False)
        if snapshot(info) != snap:
            fail()


# -- LevelDB, read-only and lock-free: CURRENT -> MANIFEST -> live tables + logs, CRC-checked


def log_records(data):
    records = []
    fragments = None
    pos = 0
    end = len(data)
    while pos < end:
        left = BLOCK - pos % BLOCK
        if left < 7:
            pos += left
            continue
        if end - pos < 7:
            fail()
        crc, length, kind = struct.unpack_from("<IHB", data, pos)
        if kind == 0 and length == 0 and crc == 0:
            pos += left
            continue
        if 7 + length > left or pos + 7 + length > end:
            fail()
        payload = data[pos + 7:pos + 7 + length]
        if masked(crc32c(payload, crc32c(bytes((kind,))))) != crc:
            fail()
        pos += 7 + length
        if kind == 1:
            if fragments is not None:
                fail()
            records.append(payload)
        elif kind == 2:
            if fragments is not None:
                fail()
            fragments = [payload]
        elif kind in (3, 4):
            if fragments is None:
                fail()
            fragments.append(payload)
            if kind == 4:
                records.append(b"".join(fragments))
                fragments = None
        else:
            fail()
        LIMITS.tick()
    if fragments is not None:
        fail()
    return records


def version_edits(manifest, comparator):
    """Replays MANIFEST edits into the live table set and the log numbers recovery would read."""
    files = {}
    seen_comparator = None
    log_number = None
    prev_log = 0
    for record in log_records(manifest):
        pos = 0
        while pos < len(record):
            tag, pos = varint(record, pos, 32)
            if tag == 1:
                name, pos = prefixed(record, pos)
                seen_comparator = bytes(name)
            elif tag == 2:
                log_number, pos = varint(record, pos)
            elif tag in (3, 4):
                _, pos = varint(record, pos)
            elif tag == 9:
                prev_log, pos = varint(record, pos)
            elif tag == 5:
                _, pos = varint(record, pos, 32)
                _, pos = prefixed(record, pos)
            elif tag == 6:
                level, pos = varint(record, pos, 32)
                number, pos = varint(record, pos)
                if files.pop(number, None) is None:
                    fail()
            elif tag == 7:
                level, pos = varint(record, pos, 32)
                number, pos = varint(record, pos)
                size, pos = varint(record, pos)
                _, pos = prefixed(record, pos)
                _, pos = prefixed(record, pos)
                if level > 6 or number in files:
                    fail()
                files[number] = size
            else:
                fail()
    if seen_comparator != comparator or log_number is None:
        fail()
    return files, log_number, prev_log


def block_entries(block):
    end = len(block)
    if end < 4:
        fail()
    restarts = struct.unpack_from("<I", block, end - 4)[0]
    limit = end - 4 - 4 * restarts
    # Each restart point starts a distinct entry, so there are never more of them than bytes.
    if restarts < 1 or limit < 0 or restarts > limit + 1:
        fail()
    LIMITS.charge_node(restarts)

    def point(i):
        return struct.unpack_from("<I", block, limit + 4 * i)[0]

    # Restart points are matched in order against entry starts, without materializing them:
    # one that is not an entry start, repeats or does not increase is passed over and fails.
    if point(0) != 0:
        fail()
    matched = 0
    key = b""
    pos = 0
    while pos < limit:
        LIMITS.charge_node()
        LIMITS.tick()
        restart = matched < restarts and point(matched) == pos
        if restart:
            matched += 1
        elif matched < restarts and point(matched) < pos:
            fail()
        shared, pos = varint(block, pos, 32)
        unshared, pos = varint(block, pos, 32)
        size, pos = varint(block, pos, 32)
        if shared > len(key) or (restart and shared) or pos + unshared + size > limit:
            fail()
        key = key[:shared] + block[pos:pos + unshared]
        pos += unshared
        yield key, block[pos:pos + size]
        pos += size
    # An empty block has the single restart point 0; otherwise every point names an entry.
    if pos != limit or (matched != restarts and (limit or restarts != 1)):
        fail()


def read_block(data, handle, limit):
    offset, pos = varint(handle, 0)
    size, pos = varint(handle, pos)
    if offset + size + 5 > limit:
        fail()
    contents = data[offset:offset + size]
    kind = data[offset + size]
    crc = struct.unpack_from("<I", data, offset + size + 1)[0]
    if masked(crc32c(data[offset:offset + size + 1])) != crc:
        fail()
    if kind == 0:
        return contents, pos
    if kind == 1:
        return snappy(contents), pos
    fail()


def table_entries(data):
    end = len(data)
    if end < 48 or struct.unpack_from("<Q", data, end - 8)[0] != 0xDB4775248B80FB57:
        fail()
    footer = data[end - 48:end - 8]
    _, pos = varint(footer, 0)
    _, pos = varint(footer, pos)
    index, used = read_block(data, footer[pos:], end - 48)
    for _, handle in block_entries(index):
        block, used = read_block(data, handle, end - 48)
        if used != len(handle):
            fail()
        for key, value in block_entries(block):
            yield key, value
        LIMITS.tick()


def batch_entries(record):
    if len(record) < 12:
        fail()
    sequence, count = struct.unpack_from("<QI", record, 0)
    pos = 12
    for index in range(count):
        if pos >= len(record):
            fail()
        kind = record[pos]
        key, pos = prefixed(record, pos + 1)
        value = None
        if kind == 1:
            value, pos = prefixed(record, pos)
        elif kind != 0:
            fail()
        yield key, sequence + index, kind, value
    if pos != len(record) or (sequence + count) >> 56:
        fail()


def read_leveldb(dfd, uid, comparator, wanted):
    """Latest live value per wanted user key; deletions resolve to None. Any change while reading
    (compaction, a new log, a rewrite) or any corruption degrades."""
    seen = {}
    current, seen["CURRENT"] = read_file(dfd, "CURRENT", uid)
    match = re.match(rb"(MANIFEST-[0-9]{1,20})\n\Z", current)
    if not match:
        fail()
    manifest_name = match.group(1).decode("ascii")
    manifest, seen[manifest_name] = read_file(dfd, manifest_name, uid)
    files, log_number, prev_log = version_edits(manifest, comparator)
    names = set(list_dir(dfd))
    found = {}

    def record(key, sequence, kind, value):
        if not wanted(key):
            return
        old = found.get(key)
        if old is not None and old[0] == sequence and old[1:] != (kind, value):
            fail()
        if old is None or sequence > old[0]:
            found[key] = (sequence, kind, value)

    for number, size in sorted(files.items()):
        candidates = [n for n in ("%06d.ldb" % number, "%06d.sst" % number) if n in names]
        if len(candidates) != 1:
            fail()
        data, seen[candidates[0]] = read_file(dfd, candidates[0], uid)
        if len(data) != size:
            fail()
        for internal, value in table_entries(data):
            if len(internal) < 8:
                fail()
            tag = struct.unpack_from("<Q", internal, len(internal) - 8)[0]
            kind = tag & 0xFF
            if kind not in (0, 1):
                fail()
            record(internal[:-8], tag >> 8, kind, value if kind else None)
    logs = sorted(
        (int(name[:-4]), name)
        for name in names
        if re.match(r"[0-9]{1,20}\.log\Z", name)
        and (int(name[:-4]) >= log_number or int(name[:-4]) == prev_log)
    )
    for _, name in logs:
        data, seen[name] = read_file(dfd, name, uid)
        for batch in log_records(data):
            for key, sequence, kind, value in batch_entries(batch):
                record(key, sequence, kind, value)
    unchanged(dfd, seen)
    live = {n for n in list_dir(dfd) if DB_FILE.match(n)}
    if live != {n for n in names if DB_FILE.match(n)}:
        fail()
    current, _ = read_file(dfd, "CURRENT", uid)
    if not current.startswith(manifest_name.encode() + b"\n"):
        fail()
    return {key: value for key, (_, kind, value) in found.items() if kind == 1}


# -- Local Storage: exact `_https://claude.ai\x00` keys only


def ls_string(raw):
    if not raw:
        fail()
    if raw[0] == 0:
        if len(raw) % 2 == 0:
            fail()
        return raw[1:].decode("utf-16-le")
    if raw[0] == 1:
        return raw[1:].decode("latin-1")
    fail()


def ls_key_variants(name):
    base = b"_" + ORIGIN.encode() + b"\x00"
    return (base + b"\x01" + name.encode("latin-1"), base + b"\x00" + name.encode("utf-16-le"))


INVALID = object()


def uuid_value(text):
    text = text.strip()
    if text.startswith('"'):
        try:
            text = json.loads(text)
        except ValueError:
            return None
        if not isinstance(text, str):
            return None
    return text if UUID.match(text) else None


def local_storage(root, uid):
    keys = {}
    for name in LS_KEYS:
        for key in ls_key_variants(name):
            keys[key] = name
    dfd = walk(root, ("Local Storage", "leveldb"), uid)
    try:
        values = read_leveldb(dfd, uid, b"leveldb.BytewiseComparator", keys.__contains__)
    finally:
        os.close(dfd)
    result = {}
    for key, raw in values.items():
        name = keys[key]
        if name in result:
            fail()
        value = uuid_value(ls_string(raw))
        if value is None:
            # A corrupt account pointer stops here; a corrupt org pointer only drops the plan.
            if name != "shell:org":
                fail()
            value = INVALID
        result[name] = value
    return tuple(result.get(name) for name in LS_KEYS)


# -- IndexedDB (idb_cmp1 LevelDB backing store)


def idb_string(text):
    units = text.encode("utf-16-be")
    out = bytearray()
    n = len(units) // 2
    while True:
        out.append((n & 0x7F) | (0x80 if n > 0x7F else 0))
        n >>= 7
        if not n:
            break
    return bytes(out) + units


ENCODED_KEY = b"\x01" + idb_string(IDB_KEY)


def key_prefix(key):
    if not key:
        return None
    first = key[0]
    sizes = ((first >> 5) + 1, ((first >> 2) & 7) + 1, (first & 3) + 1)
    if 1 + sum(sizes) > len(key):
        return None
    ids = []
    pos = 1
    for size in sizes:
        ids.append(int.from_bytes(key[pos:pos + size], "little"))
        pos += size
    return ids, key[pos:]


SCOPES = b"\x00\x00\x00\x00\x32\x01"


def idb_wanted(key):
    if key.startswith(SCOPES):
        return True
    parsed = key_prefix(key)
    if parsed is None:
        return False
    (db, store, index), rest = parsed
    if db and store and index in (1, 3):
        return rest == ENCODED_KEY
    if db and not store and not index and rest[:1] == b"\x32":
        return rest[-1:] == b"\x00"
    return False


def proto_has_field_one(data):
    pos = 0
    while pos < len(data):
        tag, pos = varint(data, pos, 32)
        field, wire = tag >> 3, tag & 7
        if field == 1:
            return True
        if wire == 0:
            _, pos = varint(data, pos)
        elif wire == 1:
            pos += 8
        elif wire == 2:
            _, pos = prefixed(data, pos)
        elif wire == 5:
            pos += 4
        else:
            fail()
        if pos > len(data):
            fail()
    return False


def blob_infos(raw):
    infos = []
    pos = 0
    while pos < len(raw):
        LIMITS.charge_node()
        LIMITS.tick()
        if raw[pos] != 0:
            fail()
        number, pos = varint(raw, pos + 1)
        length, pos = varint(raw, pos, 32)
        if pos + 2 * length > len(raw):
            fail()
        pos += 2 * length
        size, pos = varint(raw, pos)
        infos.append((number, size))
    return infos


def unwrap(body, blob):
    if body[:3] == b"\xff\x11\x02":
        return snappy(body[3:])
    if body[:3] == b"\xff\x11\x01":
        if blob is None:
            fail()
        size, pos = varint(body, 3)
        index, pos = varint(body, pos, 32)
        if pos != len(body):
            fail()
        return unwrap(blob(size, index), None)
    if body[:2] == b"\xff\x15":
        return body
    fail()


def indexed_db(root, uid):
    idb = walk(root, ("IndexedDB",), uid)
    try:
        dfd = walk(idb, ("https_claude.ai_0.indexeddb.leveldb",), uid)
        try:
            values = read_leveldb(dfd, uid, b"idb_cmp1", idb_wanted)
        finally:
            os.close(dfd)
        stores = set()
        records = {}
        blobs = {}
        for key, value in values.items():
            if key.startswith(SCOPES):
                if proto_has_field_one(value):
                    fail()
                continue
            (db, store, index), rest = key_prefix(key)
            if index == 1:
                records[(db, store)] = value
            elif index == 3:
                blobs[(db, store)] = value
            else:
                store_id, pos = varint(rest, 1)
                if pos + 1 == len(rest):
                    stores.add((db, store_id))
        if len(records) != 1:
            return None
        (db, store), value = next(iter(records.items()))
        if (db, store) not in stores:
            return None
        _, pos = varint(value, 0)

        def blob(size, index):
            infos = blob_infos(blobs.get((db, store), b""))
            # The wrapped value is always the last blob of its record (`idb_value_wrapping.cc`).
            if not infos or index != len(infos) - 1 or infos[index][1] != size:
                fail()
            number = infos[index][0]
            folder = walk(idb, ("https_claude.ai_0.indexeddb.blob", "%x" % db, "%02x" % ((number >> 8) & 0xFF)), uid)
            try:
                data, _ = read_file(folder, "%x" % number, uid, HEX)
            finally:
                os.close(folder)
            if len(data) != size:
                fail()
            return data

        return unwrap(value[pos:], blob)
    finally:
        os.close(idb)


# -- Blink / V8 SerializedScriptValue, verified tags only


UNDEFINED = object()


class V8:
    def __init__(self, data, pos, end):
        self.data = data
        self.pos = pos
        self.end = end
        self.objects = {}
        self.next_id = 0

    def byte(self):
        if self.pos >= self.end:
            fail()
        value = self.data[self.pos]
        self.pos += 1
        return value

    def varint(self, bits=32):
        value, self.pos = varint(self.data, self.pos, bits, self.end)
        return value

    def raw(self, size):
        if size > self.end - self.pos:
            fail()
        value = self.data[self.pos:self.pos + size]
        self.pos += size
        return value

    def tag(self):
        while True:
            tag = self.byte()
            if tag:
                return chr(tag)

    def string(self, tag):
        if tag == "S":
            return self.raw(self.varint()).decode("utf-8")
        if tag == '"':
            return self.raw(self.varint()).decode("latin-1")
        if tag == "c":
            size = self.varint()
            if size % 2:
                fail()
            return self.raw(size).decode("utf-16-le")
        return None

    def new_id(self):
        ident = self.next_id
        self.next_id += 1
        return ident

    def properties(self, target, end_tag, depth):
        count = 0
        while True:
            tag = self.tag()
            if tag == end_tag:
                if self.varint() != count:
                    fail()
                return
            key = self.value(depth, tag)
            if isinstance(key, bool) or not isinstance(key, (str, int, float)):
                fail()
            if isinstance(key, float):
                if key != int(key):
                    fail()
                key = int(key)
            key = str(key)
            if key in target:
                fail()
            target[key] = self.value(depth)
            count += 1

    def value(self, depth, tag=None):
        if depth > MAX_DEPTH:
            fail()
        LIMITS.charge_node()
        if tag is None:
            tag = self.tag()
        text = self.string(tag)
        if text is not None:
            return text
        if tag in "_-":
            return UNDEFINED
        if tag == "0":
            return None
        if tag in "TF":
            return tag == "T"
        if tag == "I":
            raw = self.varint()
            return (raw >> 1) ^ -(raw & 1)
        if tag == "U":
            return self.varint()
        if tag == "N":
            return struct.unpack("<d", self.raw(8))[0]
        if tag == "^":
            ident = self.varint()
            if ident not in self.objects or self.objects[ident] is UNDEFINED:
                fail()
            return self.objects[ident]
        if tag == "o":
            ident = self.new_id()
            self.objects[ident] = UNDEFINED
            result = {}
            self.properties(result, "{", depth + 1)
            self.objects[ident] = result
            return result
        if tag == "A":
            ident = self.new_id()
            self.objects[ident] = UNDEFINED
            length = self.varint()
            if length > self.end - self.pos:
                fail()
            result = [self.value(depth + 1) for _ in range(length)]
            extra = {}
            self.properties(extra, "$", depth + 1)
            if self.varint() != length:
                fail()
            self.objects[ident] = result
            return result
        if tag == "a":
            ident = self.new_id()
            self.objects[ident] = UNDEFINED
            length = self.varint()
            result = {}
            self.properties(result, "@", depth + 1)
            if self.varint() != length:
                fail()
            # Chromium writes small arrays such as React Query's `queryKey` sparse; one holding
            # exactly the indices 0..length-1 is that array, anything else stays a mapping.
            if length <= MAX_NODES and len(result) == length and all(str(i) in result for i in range(length)):
                LIMITS.charge_node(length)
                result = [result[str(i)] for i in range(length)]
            self.objects[ident] = result
            return result
        if tag == "D":
            ident = self.new_id()
            self.objects[ident] = struct.unpack("<d", self.raw(8))[0]
            return self.objects[ident]
        if tag in "yx":
            ident = self.new_id()
            self.objects[ident] = tag == "y"
            return self.objects[ident]
        if tag == "n":
            ident = self.new_id()
            self.objects[ident] = struct.unpack("<d", self.raw(8))[0]
            return self.objects[ident]
        if tag == "s":
            ident = self.new_id()
            self.objects[ident] = UNDEFINED
            inner = self.string(self.tag())
            if inner is None:
                fail()
            self.objects[ident] = inner
            return inner
        fail()


def ssv_value(ssv):
    if ssv[:2] != b"\xff\x15":
        fail()
    pos = 2
    end = len(ssv)
    if ssv[pos:pos + 1] == b"\xfe":
        if pos + 13 > end:
            fail()
        offset, size = struct.unpack_from(">QI", ssv, pos + 1)
        pos += 13
        if offset:
            if offset < pos or offset + size != end:
                fail()
            end = offset
        elif size:
            fail()
    if ssv[pos:pos + 1] != b"\xff":
        fail()
    reader = V8(ssv, pos + 1, end)
    version = reader.varint()
    if not 13 <= version <= 16:
        fail()
    value = reader.value(0)
    if any(ssv[reader.pos:end]):
        fail()
    return value


# -- identity and plan


def valid_email(value):
    if not isinstance(value, str) or not value:
        return False
    try:
        if len(value.encode("utf-8")) > 320:
            return False
    except UnicodeError:
        return False
    if value.count("@") != 1:
        return False
    local, domain = value.split("@")
    if not local or not domain:
        return False
    for ch in value:
        code = ord(ch)
        if ch.isspace() or code < 0x20 or 0x7F <= code <= 0x9F or ch in BIDI or 0xD800 <= code <= 0xDFFF:
            return False
    return True


ANALYTICS = {
    "claude_free": "Free",
    "claude_pro": "Pro",
    "claude_max": "Max",
    "claude_max_5x": "Max 5x",
    "claude_max_20x": "Max 20x",
    "claude_team": "Team",
    "claude_enterprise": "Enterprise",
}
RAVEN = {"team": "Team", "enterprise": "Enterprise"}
TIERS = {"default_claude_max_5x": "Max 5x", "default_claude_max_20x": "Max 20x"}
LABELS = {plan.lower(): plan for plan in PLANS}


def text(value):
    return value if isinstance(value, str) else None


def plan_label(value):
    value = text(value)
    if value is None:
        return None
    words = value.replace("(", " ").replace(")", " ").lower().split()
    if words[:1] == ["claude"]:
        words = words[1:]
    if words[-1:] == ["plan"]:
        words = words[:-1]
    return LABELS.get(" ".join(words))


def plan_of(org):
    tier = text(org.get("rate_limit_tier"))
    plan = (
        plan_label(org.get("plan_display_name"))
        or plan_label(org.get("plan_display_label"))
        or ANALYTICS.get(text(org.get("analytics_subscription_plan")) or "")
        or RAVEN.get(text(org.get("raven_type")) or "")
        or TIERS.get(tier or "")
    )
    capabilities = org.get("capabilities")
    capabilities = capabilities if isinstance(capabilities, list) else []
    if plan is None:
        if "claude_max" in capabilities:
            plan = "Max"
        elif "claude_pro" in capabilities:
            plan = "Pro"
    # Free only with no sign of any paid plan at all.
    if (
        plan is None
        and tier == "default_claude_ai"
        and "billing_type" in org
        and org["billing_type"] is None
        and org.get("raven_type") is None
        and not any(paid in capabilities for paid in ("claude_pro", "claude_max", "raven"))
    ):
        plan = "Free"
    if plan == "Max" and tier in TIERS:
        plan = TIERS[tier]
    return plan if plan in PLANS else None


def active_org(account, org_uuid):
    memberships = account.get("memberships")
    if not isinstance(memberships, list):
        return None
    orgs = [m.get("organization") for m in memberships if isinstance(m, dict)]
    orgs = [o for o in orgs if isinstance(o, dict) and isinstance(o.get("uuid"), str)]
    if org_uuid is INVALID:
        return None
    if org_uuid is not None:
        matches = [o for o in orgs if o["uuid"] == org_uuid]
        return matches[0] if len(matches) == 1 else None
    if len(memberships) == 1 and len(orgs) == 1:
        return orgs[0]
    chat = [o for o in orgs if isinstance(o.get("capabilities"), list) and "chat" in o["capabilities"]]
    return chat[0] if len(chat) == 1 else None


def account_from(cache, uuid, org_uuid):
    """The one `current_account` query whose `data.account.uuid` is `uuid`. claude.ai keys it by the
    active organization (`["current_account", <shell:org>]`); a key by the account uuid is accepted
    too. With a valid `shell:org` only those two keys count and the organization key settles a tie;
    without one, the account's query must be unique whatever it is keyed by."""
    # The persisted cache is a V8 object; nothing here parses JSON text out of it.
    if not isinstance(cache, dict):
        return None
    state = cache.get("clientState")
    queries = state.get("queries") if isinstance(state, dict) else None
    if not isinstance(queries, list):
        return None
    found = []
    for query in queries:
        key = query.get("queryKey") if isinstance(query, dict) else None
        if not isinstance(key, list) or not key or key[0] != "current_account":
            continue
        state = query.get("state")
        data = state.get("data") if isinstance(state, dict) else None
        account = data.get("account") if isinstance(data, dict) else None
        if isinstance(account, dict) and account.get("uuid") == uuid:
            found.append((key[1] if len(key) == 2 and isinstance(key[1], str) else None, account))
    if isinstance(org_uuid, str):
        found = [entry for entry in found if entry[0] in (uuid, org_uuid)]
        if len(found) > 1:
            found = [entry for entry in found if entry[0] == org_uuid]
    return found[0][1] if len(found) == 1 else None


def account_metadata(profile, uid):
    before = local_storage(profile, uid)
    confirmed, whose, org_uuid = before
    if confirmed and whose and confirmed != whose:
        return None
    uuid = confirmed or whose
    if uuid is None:
        return None
    ssv = indexed_db(profile, uid)
    if ssv is None or local_storage(profile, uid) != before:
        return None
    account = account_from(ssv_value(ssv), uuid, org_uuid)
    if account is None:
        return None
    LIMITS.tick()
    result = {}
    email = account.get("email_address")
    if valid_email(email):
        result["email"] = email
    org = active_org(account, org_uuid)
    plan = plan_of(org) if org is not None else None
    if plan is not None:
        result["plan"] = plan
    return result


def write(line):
    sys.stdout.buffer.write(line + b"\n")
    sys.stdout.buffer.flush()


# Line 1 is the gate's answer, flushed at once, so a crash or the host's hard timeout during the
# metadata stage still leaves the confirmed session. Line 2, only with metadata, fits the limit.
if not LOGGED_IN:
    write(b'{"logged_in":false}')
    sys.exit(0)
GATE = b'{"logged_in":true}'
write(GATE)
try:
    meta = account_metadata(PROFILE, UID)
except BaseException:
    meta = None
if meta:
    result = {"logged_in": True}
    result.update(meta)
    line = json.dumps(result, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if len(GATE) + 1 + len(line) + 1 <= OUTPUT_LIMIT:
        write(line)
