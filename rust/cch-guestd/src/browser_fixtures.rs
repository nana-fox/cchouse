//! Synthetic Chromium LevelDB stores for the browser probe tests: an independent writer for the
//! formats `browser_probe.py` reads (LevelDB log/table/MANIFEST, Snappy, Blink/V8 values and the
//! Local Storage / IndexedDB key encodings).

use std::{fs, path::Path};

pub const BLOCK: usize = 32 * 1024;

pub fn crc32c(data: &[u8]) -> u32 {
    let mut crc = !0u32;
    for &byte in data {
        crc ^= u32::from(byte);
        for _ in 0..8 {
            crc = if crc & 1 != 0 {
                (crc >> 1) ^ 0x82F6_3B78
            } else {
                crc >> 1
            };
        }
    }
    !crc
}

pub fn masked(crc: u32) -> u32 {
    crc.rotate_right(15).wrapping_add(0xA282_EAD8)
}

pub fn varint(out: &mut Vec<u8>, mut value: u64) {
    while value >= 0x80 {
        out.push((value as u8) | 0x80);
        value >>= 7;
    }
    out.push(value as u8);
}

fn prefixed(out: &mut Vec<u8>, data: &[u8]) {
    varint(out, data.len() as u64);
    out.extend_from_slice(data);
}

/// Greedy Snappy with literal runs, 1-byte-offset and 2-byte-offset copies (overlapping ones too).
pub fn snappy(data: &[u8]) -> Vec<u8> {
    fn literal(out: &mut Vec<u8>, data: &[u8]) {
        if data.is_empty() {
            return;
        }
        let n = data.len() - 1;
        if n < 60 {
            out.push((n as u8) << 2);
        } else {
            let bytes = (n as u32).to_le_bytes();
            let width = bytes.iter().rposition(|&b| b != 0).unwrap_or(0) + 1;
            out.push(((59 + width) as u8) << 2);
            out.extend_from_slice(&bytes[..width]);
        }
        out.extend_from_slice(data);
    }
    let mut out = Vec::new();
    varint(&mut out, data.len() as u64);
    let (mut start, mut i) = (0, 0);
    while i < data.len() {
        let mut best = (0, 0);
        for j in i.saturating_sub(256)..i {
            let mut len = 0;
            while i + len < data.len() && len < 64 && data[j + len] == data[i + len] {
                len += 1;
            }
            if len > best.0 {
                best = (len, i - j);
            }
        }
        let (len, offset) = best;
        if len < 4 {
            i += 1;
            continue;
        }
        literal(&mut out, &data[start..i]);
        if len <= 11 && offset < 2048 {
            out.push((((offset >> 8) as u8) << 5) | (((len - 4) as u8) << 2) | 1);
            out.push(offset as u8);
        } else {
            out.push((((len - 1) as u8) << 2) | 2);
            out.extend_from_slice(&(offset as u16).to_le_bytes());
        }
        i += len;
        start = i;
    }
    literal(&mut out, &data[start..]);
    out
}

/// LevelDB log format: 32 KiB blocks, FULL/FIRST/MIDDLE/LAST fragments.
#[derive(Default)]
pub struct Log(pub Vec<u8>);

impl Log {
    pub fn add(&mut self, record: &[u8]) -> &mut Self {
        let mut left = record;
        let mut first = true;
        loop {
            let room = BLOCK - self.0.len() % BLOCK;
            if room < 7 {
                self.0.resize(self.0.len() + room, 0);
                continue;
            }
            let take = left.len().min(room - 7);
            let last = take == left.len();
            let kind = match (first, last) {
                (true, true) => 1u8,
                (true, false) => 2,
                (false, false) => 3,
                (false, true) => 4,
            };
            let mut body = vec![kind];
            body.extend_from_slice(&left[..take]);
            self.0
                .extend_from_slice(&masked(crc32c(&body)).to_le_bytes());
            self.0.extend_from_slice(&(take as u16).to_le_bytes());
            self.0.extend_from_slice(&body);
            left = &left[take..];
            first = false;
            if last {
                return self;
            }
        }
    }
}

pub enum Op<'a> {
    Put(&'a [u8], &'a [u8]),
    Del(&'a [u8]),
}

pub fn batch(sequence: u64, ops: &[Op]) -> Vec<u8> {
    let mut out = sequence.to_le_bytes().to_vec();
    out.extend_from_slice(&(ops.len() as u32).to_le_bytes());
    for op in ops {
        match op {
            Op::Put(key, value) => {
                out.push(1);
                prefixed(&mut out, key);
                prefixed(&mut out, value);
            }
            Op::Del(key) => {
                out.push(0);
                prefixed(&mut out, key);
            }
        }
    }
    out
}

pub fn internal_key(key: &[u8], sequence: u64, put: bool) -> Vec<u8> {
    let mut out = key.to_vec();
    out.extend_from_slice(&((sequence << 8) | u64::from(put)).to_le_bytes());
    out
}

pub fn block(entries: &[(Vec<u8>, Vec<u8>)]) -> Vec<u8> {
    let mut out = Vec::new();
    let mut restarts = Vec::new();
    let mut last: &[u8] = &[];
    for (i, (key, value)) in entries.iter().enumerate() {
        let shared = if i % 4 == 0 {
            restarts.push(out.len() as u32);
            0
        } else {
            last.iter().zip(key).take_while(|(a, b)| a == b).count()
        };
        varint(&mut out, shared as u64);
        varint(&mut out, (key.len() - shared) as u64);
        varint(&mut out, value.len() as u64);
        out.extend_from_slice(&key[shared..]);
        out.extend_from_slice(value);
        last = key;
    }
    if restarts.is_empty() {
        restarts.push(0);
    }
    for restart in &restarts {
        out.extend_from_slice(&restart.to_le_bytes());
    }
    out.extend_from_slice(&(restarts.len() as u32).to_le_bytes());
    out
}

fn put_block(file: &mut Vec<u8>, contents: &[u8], compress: bool) -> Vec<u8> {
    let (data, kind) = if compress {
        (snappy(contents), 1u8)
    } else {
        (contents.to_vec(), 0)
    };
    let mut handle = Vec::new();
    varint(&mut handle, file.len() as u64);
    varint(&mut handle, data.len() as u64);
    let mut body = data;
    body.push(kind);
    let crc = masked(crc32c(&body));
    file.extend_from_slice(&body);
    file.extend_from_slice(&crc.to_le_bytes());
    handle
}

/// A table file over internal-key entries, split into several small data blocks.
pub fn table(entries: &[(Vec<u8>, Vec<u8>)], compress: bool) -> Vec<u8> {
    let blocks: Vec<_> = entries
        .chunks(3)
        .map(|chunk| (chunk.last().unwrap().0.clone(), block(chunk)))
        .collect();
    raw_table(&blocks, compress)
}

/// A table over ready-made data block contents, each indexed by its last internal key.
pub fn raw_table(blocks: &[(Vec<u8>, Vec<u8>)], compress: bool) -> Vec<u8> {
    let mut file = Vec::new();
    let mut index = Vec::new();
    for (last, contents) in blocks {
        let handle = put_block(&mut file, contents, compress);
        index.push((last.clone(), handle));
    }
    let meta = put_block(&mut file, &block(&[]), false);
    let index = put_block(&mut file, &block(&index), compress);
    let mut footer = meta;
    footer.extend_from_slice(&index);
    footer.resize(40, 0);
    footer.extend_from_slice(&0xDB47_7524_8B80_FB57u64.to_le_bytes());
    file.extend_from_slice(&footer);
    file
}

pub type Entry<'a> = (&'a [u8], u64, Option<&'a [u8]>);

fn table_entries(entries: &[Entry]) -> Vec<(Vec<u8>, Vec<u8>)> {
    entries
        .iter()
        .map(|(key, sequence, value)| {
            (
                internal_key(key, *sequence, value.is_some()),
                value.unwrap_or_default().to_vec(),
            )
        })
        .collect()
}

/// A whole LevelDB directory: CURRENT, one MANIFEST, live and obsolete tables, logs, LOCK.
pub struct Db {
    pub comparator: &'static [u8],
    pub tables: Vec<(String, Vec<u8>)>,
    pub obsolete: Vec<(String, Vec<u8>)>,
    pub logs: Vec<(String, Vec<u8>)>,
    pub log_number: u64,
    pub prev_log: u64,
}

impl Db {
    pub fn new(comparator: &'static [u8]) -> Self {
        Self {
            comparator,
            tables: Vec::new(),
            obsolete: Vec::new(),
            logs: Vec::new(),
            log_number: 0,
            prev_log: 0,
        }
    }

    pub fn table(&mut self, number: u64, entries: &[Entry], compress: bool) -> &mut Self {
        let data = table(&table_entries(entries), compress);
        self.tables.push((format!("{number:06}.ldb"), data));
        self
    }

    /// Listed in the first MANIFEST edit, removed by the second (as a compaction would), and
    /// left on disk.
    pub fn obsolete_table(&mut self, number: u64, entries: &[Entry]) -> &mut Self {
        let data = table(&table_entries(entries), false);
        self.obsolete.push((format!("{number:06}.ldb"), data));
        self
    }

    pub fn log(&mut self, number: u64, batches: &[Vec<u8>]) -> &mut Self {
        let mut log = Log::default();
        for batch in batches {
            log.add(batch);
        }
        self.logs.push((format!("{number:06}.log"), log.0));
        self
    }

    fn manifest(&self) -> Vec<u8> {
        let number = |name: &str| name[..6].parse::<u64>().unwrap();
        let mut first = Vec::new();
        varint(&mut first, 1);
        prefixed(&mut first, self.comparator);
        varint(&mut first, 2);
        varint(&mut first, self.log_number);
        varint(&mut first, 9);
        varint(&mut first, self.prev_log);
        varint(&mut first, 3);
        varint(&mut first, 1000);
        varint(&mut first, 4);
        varint(&mut first, 1000);
        for (name, data) in self.tables.iter().chain(&self.obsolete) {
            varint(&mut first, 7);
            varint(&mut first, 0);
            varint(&mut first, number(name));
            varint(&mut first, data.len() as u64);
            prefixed(&mut first, b"a");
            prefixed(&mut first, b"z");
        }
        let mut second = Vec::new();
        for (name, _) in &self.obsolete {
            varint(&mut second, 6);
            varint(&mut second, 0);
            varint(&mut second, number(name));
        }
        let mut log = Log::default();
        log.add(&first);
        if !second.is_empty() {
            log.add(&second);
        }
        log.0
    }

    pub fn write(&self, dir: &Path) {
        fs::create_dir_all(dir).unwrap();
        fs::write(dir.join("CURRENT"), b"MANIFEST-000900\n").unwrap();
        fs::write(dir.join("MANIFEST-000900"), self.manifest()).unwrap();
        for (name, data) in self.tables.iter().chain(&self.obsolete).chain(&self.logs) {
            fs::write(dir.join(name), data).unwrap();
        }
        fs::write(dir.join("LOG"), b"leveldb log\n").unwrap();
        // Unreadable: the probe must never open it.
        let lock = dir.join("LOCK");
        fs::write(&lock, b"").unwrap();
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&lock, fs::Permissions::from_mode(0o000)).unwrap();
    }
}

// -- Chromium Local Storage

pub fn ls_key(name: &str) -> Vec<u8> {
    let mut out = b"_https://claude.ai\x00\x01".to_vec();
    out.extend_from_slice(name.as_bytes());
    out
}

pub fn ls_latin1(text: &str) -> Vec<u8> {
    let mut out = vec![1];
    out.extend(text.chars().map(|c| u8::try_from(u32::from(c)).unwrap()));
    out
}

pub fn ls_utf16(text: &str) -> Vec<u8> {
    let mut out = vec![0];
    for unit in text.encode_utf16() {
        out.extend_from_slice(&unit.to_le_bytes());
    }
    out
}

// -- Chromium IndexedDB

pub fn key_prefix(db: u64, store: u64, index: u64) -> Vec<u8> {
    let width = |id: u64| (8 - (id.leading_zeros() / 8) as usize).max(1);
    let (d, s, i) = (width(db), width(store), width(index));
    let mut out = vec![(((d - 1) << 5) | ((s - 1) << 2) | (i - 1)) as u8];
    out.extend_from_slice(&db.to_le_bytes()[..d]);
    out.extend_from_slice(&store.to_le_bytes()[..s]);
    out.extend_from_slice(&index.to_le_bytes()[..i]);
    out
}

pub fn idb_string_key(text: &str) -> Vec<u8> {
    let units: Vec<u16> = text.encode_utf16().collect();
    let mut out = vec![1];
    varint(&mut out, units.len() as u64);
    for unit in units {
        out.extend_from_slice(&unit.to_be_bytes());
    }
    out
}

pub fn data_key(db: u64, store: u64, key: &str) -> Vec<u8> {
    let mut out = key_prefix(db, store, 1);
    out.extend_from_slice(&idb_string_key(key));
    out
}

pub fn blob_key(db: u64, store: u64, key: &str) -> Vec<u8> {
    let mut out = key_prefix(db, store, 3);
    out.extend_from_slice(&idb_string_key(key));
    out
}

pub fn store_name_key(db: u64, store: u64) -> Vec<u8> {
    let mut out = key_prefix(db, 0, 0);
    out.push(50);
    varint(&mut out, store);
    out.push(0);
    out
}

pub fn store_name(name: &str) -> Vec<u8> {
    name.encode_utf16().flat_map(u16::to_be_bytes).collect()
}

pub fn scope_key(scope: u64) -> Vec<u8> {
    let mut out = vec![0, 0, 0, 0, 50, 1];
    varint(&mut out, scope);
    out
}

/// `LevelDBScopesScopeMetadata` with one lock (field 1) while uncommitted.
pub fn scope_value(locked: bool) -> Vec<u8> {
    if locked {
        vec![0x0A, 0x04, 0x08, 0x01, 0x12, 0x00]
    } else {
        vec![0x10, 0x01]
    }
}

pub fn record(version: u64, body: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    varint(&mut out, version);
    out.extend_from_slice(body);
    out
}

pub fn blob_infos(blobs: &[(u64, u64)]) -> Vec<u8> {
    let mut out = Vec::new();
    for &(number, size) in blobs {
        out.push(0);
        varint(&mut out, number);
        varint(&mut out, 0);
        varint(&mut out, size);
    }
    out
}

pub fn blob_ref(size: u64, index: u64) -> Vec<u8> {
    let mut out = vec![0xFF, 0x11, 0x01];
    varint(&mut out, size);
    varint(&mut out, index);
    out
}

pub fn compressed(ssv: &[u8]) -> Vec<u8> {
    let mut out = vec![0xFF, 0x11, 0x02];
    out.extend_from_slice(&snappy(ssv));
    out
}

// -- Blink / V8 serialized values

#[derive(Clone, Debug)]
pub enum V {
    Undefined,
    Null,
    Bool(bool),
    Int(i32),
    Uint(u32),
    Num(f64),
    Str(String),
    Utf8(String),
    TwoByte(String),
    Obj(Vec<(String, V)>),
    Arr(Vec<V>),
    Sparse(u32, Vec<(String, V)>),
    Date(f64),
    Ref(u32),
    Raw(Vec<u8>),
}

pub fn s(text: &str) -> V {
    V::Str(text.into())
}

pub fn obj(fields: Vec<(&str, V)>) -> V {
    V::Obj(fields.into_iter().map(|(k, v)| (k.into(), v)).collect())
}

impl V {
    pub fn write(&self, out: &mut Vec<u8>) {
        match self {
            V::Undefined => out.push(b'_'),
            V::Null => out.push(b'0'),
            V::Bool(value) => out.push(if *value { b'T' } else { b'F' }),
            V::Int(value) => {
                out.push(b'I');
                varint(out, u64::from(((value << 1) ^ (value >> 31)) as u32));
            }
            V::Uint(value) => {
                out.push(b'U');
                varint(out, u64::from(*value));
            }
            V::Num(value) => {
                out.push(b'N');
                out.extend_from_slice(&value.to_le_bytes());
            }
            V::Str(text) if text.chars().all(|c| u32::from(c) <= 0xFF) => {
                out.push(b'"');
                varint(out, text.chars().count() as u64);
                out.extend(text.chars().map(|c| u32::from(c) as u8));
            }
            V::Str(text) | V::TwoByte(text) => {
                let units: Vec<u16> = text.encode_utf16().collect();
                // Two-byte payloads are aligned with a padding byte, as V8 does.
                if (out.len() + 1 + varint_len(units.len() as u64 * 2)) % 2 == 1 {
                    out.push(0);
                }
                out.push(b'c');
                varint(out, units.len() as u64 * 2);
                for unit in units {
                    out.extend_from_slice(&unit.to_le_bytes());
                }
            }
            V::Utf8(text) => {
                out.push(b'S');
                prefixed(out, text.as_bytes());
            }
            V::Obj(fields) => {
                out.push(b'o');
                for (key, value) in fields {
                    s(key).write(out);
                    value.write(out);
                }
                out.push(b'{');
                varint(out, fields.len() as u64);
            }
            V::Arr(items) => {
                out.push(b'A');
                varint(out, items.len() as u64);
                for item in items {
                    item.write(out);
                }
                out.push(b'$');
                varint(out, 0);
                varint(out, items.len() as u64);
            }
            V::Sparse(length, fields) => {
                out.push(b'a');
                varint(out, u64::from(*length));
                for (key, value) in fields {
                    // V8 writes index keys as Smis.
                    match key.parse::<i32>() {
                        Ok(index) => V::Int(index).write(out),
                        Err(_) => s(key).write(out),
                    }
                    value.write(out);
                }
                out.push(b'@');
                varint(out, fields.len() as u64);
                varint(out, u64::from(*length));
            }
            V::Date(value) => {
                out.push(b'D');
                out.extend_from_slice(&value.to_le_bytes());
            }
            V::Ref(id) => {
                out.push(b'^');
                varint(out, u64::from(*id));
            }
            V::Raw(bytes) => out.extend_from_slice(bytes),
        }
    }
}

fn varint_len(value: u64) -> usize {
    let mut out = Vec::new();
    varint(&mut out, value);
    out.len()
}

/// Blink wire format 21 (with the trailer-offset header) around a V8 version 15 value.
pub fn ssv(value: &V) -> Vec<u8> {
    ssv_version(value, 0x0F)
}

/// The same around any V8 format version (Chromium 156 writes 16).
pub fn ssv_version(value: &V, version: u8) -> Vec<u8> {
    let mut out = vec![0xFF, 0x15, 0xFE];
    out.extend_from_slice(&[0; 12]);
    out.extend_from_slice(&[0xFF, version]);
    value.write(&mut out);
    out
}

// -- claude.ai react-query cache

pub fn org(uuid: &str, fields: Vec<(&str, V)>) -> V {
    let mut all = vec![("uuid", s(uuid)), ("name", s("Org"))];
    all.extend(fields);
    obj(all)
}

pub fn account(uuid: &str, email: V, orgs: Vec<V>) -> V {
    obj(vec![
        ("uuid", s(uuid)),
        ("email_address", email),
        ("full_name", s("Alice")),
        (
            "memberships",
            V::Arr(
                orgs.into_iter()
                    .map(|org| obj(vec![("organization", org), ("role", s("admin"))]))
                    .collect(),
            ),
        ),
    ])
}

pub fn rq_query(key: &str, uuid: &str, account: V) -> V {
    rq_query_with(
        V::Arr(vec![s(key), s(uuid)]),
        &format!("[\"{key}\",\"{uuid}\"]"),
        account,
    )
}

/// A query with any `queryKey` value, e.g. the sparse array Chromium 156 actually writes.
pub fn rq_query_with(query_key: V, hash: &str, account: V) -> V {
    obj(vec![
        ("queryKey", query_key),
        ("queryHash", s(hash)),
        (
            "state",
            obj(vec![
                ("data", obj(vec![("account", account)])),
                ("dataUpdatedAt", V::Num(1.7e12)),
                ("status", s("success")),
            ]),
        ),
    ])
}

pub fn cache(queries: Vec<V>) -> V {
    obj(vec![
        ("buster", s("")),
        ("timestamp", V::Num(1.7e12)),
        (
            "clientState",
            obj(vec![
                ("mutations", V::Arr(vec![])),
                ("queries", V::Arr(queries)),
            ]),
        ),
    ])
}
