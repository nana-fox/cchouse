//! Passive, read-only detection of a local claude.ai browser session.
//!
//! The cookie gate queries only `host_key`, `name` and `expires_utc`; cookie contents are never
//! read. Only after it finds an unexpired `sessionKey` does the same process read the account
//! email and plan offline from Chromium's Local Storage and IndexedDB LevelDB files.

use std::{
    fs, io,
    os::unix::{ffi::OsStrExt, fs::MetadataExt},
    path::{Path, PathBuf},
};

use serde_json::Value;

/// The whole probe in one Python process. Takes the cookie database URI as `argv[1]`, the guest
/// home as `argv[2]` and the guest uid as `argv[3]`. Any cookie-gate failure exits non-zero
/// before printing; otherwise line 1 is the gate's answer, flushed at once, and line 2 (only for
/// a live session with verified metadata) adds the account.
///
/// Both stages read one `Default` profile directory, opened from `home` with `O_NOFOLLOW` and
/// `fstat` before the gate. The gate opens `Network/Cookies` (or, only when that or `Network`
/// does not exist, `Cookies`) relative to it and requires `argv[1]` to be the URI for that file.
/// SQLite then opens the verified descriptor (`/proc/self/fd/N`, `/dev/fd/N` on macOS), never the
/// path, and every descriptor it opened must be that file (`st_dev`, `st_ino`).
///
/// Cookie gate (between the `# cookie probe:` markers), one `immutable=1` SQLite connection so
/// nothing reopens the user-controlled file between the schema checks and the query:
/// - Statement-level `PRAGMA main.table_list` / `table_xinfo` are grammar, not `FROM` lookups, so
///   no user table, view or virtual table can stand in for them. `cookies` must be the one `main`
///   base table, and each queried column must appear once with `hidden == 0`; that rejects views,
///   virtual tables and generated columns (whose expressions the authorizer never sees).
/// - The authorizer then lets the query read only those three columns of `main.cookies` and call
///   only `strftime`, so anything else the statement would touch fails to prepare.
///
/// Metadata, only when the gate answered 1 and with the connection already closed: every
/// directory and file below the profile is opened relative to its parent with `O_NOFOLLOW` and checked
/// by `fstat` (owner, type, single link); `LOCK` is never opened. A read-only LevelDB reader
/// follows `CURRENT` -> `MANIFEST` -> live tables and logs, checks masked CRC32C everywhere and
/// resolves sequence numbers and tombstones, then the Blink/V8 value of `react-query-cache` is
/// cross-checked against the Local Storage account and organization. Any failure, a soft budget
/// overrun or a file changing mid-read leaves line 1 alone.
///
/// Constant text: no external input is interpolated.
pub const PROBE_SCRIPT: &str = include_str!("browser_probe.py");

/// Pinned interpreter: the guest PATH starts with the user-writable `~/.local/bin`.
pub const PYTHON: &str = "/usr/bin/python3";
/// Both lines together; the script leaves out line 2 rather than cross this.
pub const OUTPUT_LIMIT: usize = 1024;
/// Matches the 2 s auth command that bounds `claude_status`, so the joined worst case stays 2 s
/// while a cold `python3` start still fits. The metadata stage stops itself well before this.
pub const TIMEOUT: std::time::Duration = std::time::Duration::from_secs(2);

/// What the browser holds: an unexpired session, plus the account it belongs to when that could
/// be read and verified offline.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct BrowserSession {
    pub logged_in: bool,
    pub email: Option<String>,
    pub plan: Option<String>,
}

const PROFILE_DIRS: [&str; 3] = [".config", "chromium", "Default"];

/// Returns the Default profile cookie database after checking that every component below
/// `home` is a real directory (and the database a regular file) owned by `uid`.
///
/// Chromium keeps it at `Default/Cookies` (Debian's default) until `TriggerNetworkDataMigration`
/// moves it to `Default/Network/Cookies`. The migrated one wins; the legacy one is used only when
/// `Network` or `Network/Cookies` does not exist, never when either is unsafe.
pub fn cookie_db(home: &Path, uid: u32) -> io::Result<PathBuf> {
    resolve(home, |path, dir| owned(path, uid, dir))
}

fn resolve(home: &Path, check: impl Fn(&Path, bool) -> io::Result<()>) -> io::Result<PathBuf> {
    let mut profile = home.to_path_buf();
    for dir in PROFILE_DIRS {
        profile.push(dir);
        check(&profile, true)?;
    }
    let network = profile.join("Network");
    let migrated = network.join("Cookies");
    match check(&network, true).and_then(|()| check(&migrated, false)) {
        Ok(()) => return Ok(migrated),
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => return Err(error),
    }
    let legacy = profile.join("Cookies");
    check(&legacy, false)?;
    Ok(legacy)
}

fn owned(path: &Path, uid: u32, dir: bool) -> io::Result<()> {
    let meta = fs::symlink_metadata(path)?;
    let kind = meta.file_type();
    let real = if dir { kind.is_dir() } else { kind.is_file() };
    if !real || meta.uid() != uid {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "unsafe chromium profile path",
        ));
    }
    Ok(())
}

/// Builds a lock-free read-only SQLite URI; `immutable=1` never touches locks or journals.
pub fn sqlite_uri(path: &Path) -> Option<String> {
    let bytes = path.as_os_str().as_bytes();
    if !path.is_absolute() {
        return None;
    }
    let mut uri = String::from("file:");
    for &byte in bytes {
        if byte.is_ascii_alphanumeric() || b"-._~/".contains(&byte) {
            uri.push(char::from(byte));
        } else {
            uri.push_str(&format!("%{byte:02X}"));
        }
    }
    uri.push_str("?mode=ro&immutable=1");
    Some(uri)
}

/// Arguments for [`PYTHON`]: `-I` ignores `PYTHON*` variables, user site-packages and the cwd.
/// `home` must be an absolute UTF-8 path; the script anchors every later open at it.
pub fn probe_args(uri: &str, home: &Path, uid: u32) -> Option<Vec<String>> {
    let home = home.to_str().filter(|_| home.is_absolute())?;
    Some(vec![
        "-I".into(),
        "-c".into(),
        PROBE_SCRIPT.into(),
        uri.into(),
        home.into(),
        uid.to_string(),
    ])
}

/// Runs one probe process from `command` (already dropped to the guest user on Linux) within
/// [`OUTPUT_LIMIT`] and [`TIMEOUT`]. A clean exit is read by [`parse`]. A timeout, oversized
/// output or non-zero exit keeps only a gate line the script had already flushed, by
/// [`parse_interrupted`]; a spawn error or no such line is `None`.
#[cfg(any(test, target_os = "linux"))]
pub(crate) async fn query(
    mut command: tokio::process::Command,
    args: Vec<String>,
) -> Option<BrowserSession> {
    command.args(args);
    let run = crate::bounded::bounded_partial_output(command, OUTPUT_LIMIT, TIMEOUT)
        .await
        .ok()?;
    match run.end {
        crate::bounded::End::Exited(status) if status.success() => parse(&run.output),
        _ => parse_interrupted(&run.output),
    }
}

/// Line 1 exactly as the script writes it.
fn gate(line: &[u8]) -> Option<bool> {
    match line {
        br#"{"logged_in":true}"# => Some(true),
        br#"{"logged_in":false}"# => Some(false),
        _ => None,
    }
}

/// A probe that exited cleanly: the gate line, then for a live session at most one metadata line,
/// each newline-terminated and nothing else.
pub fn parse(output: &[u8]) -> Option<BrowserSession> {
    let text = output.strip_suffix(b"\n")?;
    let mut lines = text.split(|&byte| byte == b'\n');
    let logged_in = gate(lines.next()?)?;
    let meta = lines.next();
    if lines.next().is_some() {
        return None;
    }
    match (logged_in, meta) {
        (false, None) => Some(BrowserSession::default()),
        (true, None) => Some(BrowserSession {
            logged_in,
            ..BrowserSession::default()
        }),
        (true, Some(line)) => metadata(line),
        (false, Some(_)) => None,
    }
}

/// A probe that timed out, crashed or overflowed: only a complete gate line it had flushed counts,
/// and anything after it (metadata still being read) is dropped.
pub fn parse_interrupted(output: &[u8]) -> Option<BrowserSession> {
    let end = output.iter().position(|&byte| byte == b'\n')?;
    Some(BrowserSession {
        logged_in: gate(&output[..end])?,
        ..BrowserSession::default()
    })
}

/// Line 2: a JSON object with `logged_in: true` and nothing beyond `email` and `plan`, which are
/// kept only when they pass the same checks as the script's.
fn metadata(line: &[u8]) -> Option<BrowserSession> {
    let value: Value = serde_json::from_slice(line).ok()?;
    let object = value.as_object()?;
    if object
        .keys()
        .any(|key| !matches!(key.as_str(), "logged_in" | "email" | "plan"))
    {
        return None;
    }
    if !object.get("logged_in")?.as_bool()? || object.len() < 2 {
        return None;
    }
    let field = |key: &str, valid: fn(&str) -> bool| {
        object
            .get(key)
            .and_then(Value::as_str)
            .filter(|value| valid(value))
            .map(str::to_owned)
    };
    Some(BrowserSession {
        logged_in: true,
        email: field("email", crate::claude::valid_browser_email),
        plan: field("plan", crate::claude::valid_browser_plan),
    })
}

/// The cookie gate's text, between its markers: the only part that touches the cookie database.
#[cfg(test)]
pub(crate) fn cookie_section() -> &'static str {
    let start = PROBE_SCRIPT.find("# cookie probe: begin").unwrap();
    let end = PROBE_SCRIPT.find("# cookie probe: end").unwrap();
    &PROBE_SCRIPT[start..end]
}

#[cfg(test)]
#[path = "browser_fixtures.rs"]
mod fixtures;

#[cfg(test)]
mod tests {
    use super::fixtures::*;
    use super::*;
    use std::{
        os::unix::fs::symlink,
        process::{Command, Stdio},
        sync::atomic::{AtomicU32, Ordering},
    };

    static NEXT: AtomicU32 = AtomicU32::new(0);
    /// Starts the interpreter once before parallel probes, so they do not all pay (and race) a
    /// cold `/usr/bin/python3` shim start against `TIMEOUT` on CI runners.
    static WARM_PYTHON: std::sync::Once = std::sync::Once::new();

    /// Debian's default layout, and the one `TriggerNetworkDataMigration` moves it to.
    const LEGACY: &str = "Default/Cookies";
    const MIGRATED: &str = "Default/Network/Cookies";
    const LAYOUTS: [&str; 2] = [LEGACY, MIGRATED];

    /// A temporary home whose fixtures go to the cookie database at `.config/chromium/<.1>`.
    struct Home(PathBuf, &'static str);

    impl Home {
        fn new() -> Self {
            Self::at(MIGRATED)
        }

        fn at(layout: &'static str) -> Self {
            let path = std::env::temp_dir().join(format!(
                "cch-browser-session-{}-{} dir?#%",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
            let _ = fs::remove_dir_all(&path);
            fs::create_dir_all(&path).unwrap();
            Self(path, layout)
        }

        fn profile(&self) -> PathBuf {
            self.0.join(".config/chromium/Default")
        }

        fn network(&self) -> PathBuf {
            self.profile().join("Network")
        }

        fn cookies(&self) -> PathBuf {
            self.0.join(".config/chromium").join(self.1)
        }

        fn db(&self, setup: &str) -> &Self {
            self.db_at(self.1, setup)
        }

        fn db_at(&self, layout: &str, setup: &str) -> &Self {
            let path = self.0.join(".config/chromium").join(layout);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            let status = Command::new("sqlite3")
                .arg(path)
                .arg(setup)
                .stdout(Stdio::null())
                .status()
                .unwrap();
            assert!(status.success());
            self
        }

        fn probe(&self) -> Option<bool> {
            self.session().map(|session| session.logged_in)
        }

        fn probe_with(&self, script: &str) -> Option<bool> {
            self.session_with(script, &[])
                .map(|session| session.logged_in)
        }

        fn session(&self) -> Option<BrowserSession> {
            self.session_with(PROBE_SCRIPT, &[])
        }

        /// Runs `script` exactly as `query` would, plus `extra` arguments after the uid.
        fn session_with(&self, script: &str, extra: &[&str]) -> Option<BrowserSession> {
            WARM_PYTHON.call_once(|| {
                let _ = Command::new(PYTHON)
                    .args(["-I", "-c", "import sqlite3, json"])
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .status();
            });
            let path = cookie_db(&self.0, uid()).ok()?;
            let uri = sqlite_uri(&path)?;
            let mut args = probe_args(&uri, &self.0, uid())?;
            args[2] = script.to_string();
            args.extend(extra.iter().map(|arg| arg.to_string()));
            block_on(query(command(PYTHON), args))
        }

        /// The query without any guard: proves a fixture would match if it were read.
        fn unguarded(&self) -> String {
            let raw = Command::new("sqlite3")
                .arg(self.cookies())
                .arg(format!("{};", query_sql()))
                .output()
                .unwrap();
            String::from_utf8_lossy(&raw.stdout).trim().to_string()
        }
    }

    fn query_sql() -> &'static str {
        PROBE_SCRIPT
            .split("QUERY = \"")
            .nth(1)
            .unwrap()
            .split("\"\n")
            .next()
            .unwrap()
    }

    /// Mirrors `GuestUser::command`: no stdin/stderr and the child dies with its handle.
    fn command(program: &str) -> tokio::process::Command {
        let mut command = tokio::process::Command::new(program);
        command
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .kill_on_drop(true);
        command
    }

    fn block_on<F: std::future::Future>(future: F) -> F::Output {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(future)
    }

    /// Runs `query` with a shell script in place of the interpreter (the probe arguments land in
    /// `$0..`, unused). Scripts that may be killed must `exec`, so no grandchild outlives them.
    fn scripted(script: &str) -> Option<bool> {
        scripted_session(script).map(|session| session.logged_in)
    }

    fn scripted_session(script: &str) -> Option<BrowserSession> {
        let mut command = command("/bin/sh");
        command.arg("-c").arg(script);
        let args = probe_args("file:/x", Path::new("/x"), 0).unwrap();
        block_on(query(command, args))
    }

    /// The first virtual-table module this sqlite3 build has (macOS 15 lacks fts5).
    fn fts_module() -> &'static str {
        ["fts5", "fts4", "fts3"]
            .into_iter()
            .find(|module| {
                Command::new("sqlite3")
                    .arg(":memory:")
                    .arg(format!("CREATE VIRTUAL TABLE t USING {module}(a);"))
                    .stderr(Stdio::null())
                    .status()
                    .is_ok_and(|status| status.success())
            })
            .expect("sqlite3 has no fts5/fts4/fts3 module")
    }

    impl Drop for Home {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn uid() -> u32 {
        let home = Home::new();
        fs::metadata(&home.0).unwrap().uid()
    }

    const FUTURE: &str = "(CAST(strftime('%s','now') AS INTEGER)+11644473600+86400)*1000000";
    const PAST: &str = "(CAST(strftime('%s','now') AS INTEGER)+11644473600-86400)*1000000";

    fn cookie(host: &str, name: &str, expires: &str) -> String {
        format!(
            "CREATE TABLE cookies(host_key TEXT, name TEXT, value TEXT, encrypted_value BLOB, expires_utc INTEGER);\
             INSERT INTO cookies VALUES('{host}','{name}','','',{expires});"
        )
    }

    #[test]
    fn unexpired_session_cookie_on_either_host_is_detected() {
        for layout in LAYOUTS {
            for host in [".claude.ai", "claude.ai"] {
                let home = Home::at(layout);
                assert_eq!(
                    home.db(&cookie(host, "sessionKey", FUTURE)).probe(),
                    Some(true),
                    "{layout} {host}"
                );
            }
        }
    }

    #[test]
    fn expired_session_and_lookalike_cookies_are_not_detected() {
        for (host, name, expires) in [
            (".claude.ai", "sessionKey", PAST),
            (".claude.ai", "sessionKey", "0"),
            ("api.claude.ai", "sessionKey", FUTURE),
            ("evilclaude.ai", "sessionKey", FUTURE),
            (".evilclaude.ai", "sessionKey", FUTURE),
            (".claude.ai", "sessionKeyX", FUTURE),
            (".claude.ai", "other", FUTURE),
        ] {
            for layout in LAYOUTS {
                let home = Home::at(layout);
                assert_eq!(
                    home.db(&cookie(host, name, expires)).probe(),
                    Some(false),
                    "{layout} {host} {name} {expires}"
                );
            }
        }
    }

    #[test]
    fn missing_file_table_or_corrupt_database_is_unknown() {
        let home = Home::new();
        assert_eq!(home.probe(), None);
        fs::create_dir_all(home.network()).unwrap();
        assert_eq!(home.probe(), None);

        for layout in LAYOUTS {
            let home = Home::at(layout);
            assert_eq!(home.db("CREATE TABLE other(x);").probe(), None, "{layout}");

            let home = Home::at(layout);
            fs::create_dir_all(home.cookies().parent().unwrap()).unwrap();
            fs::write(home.cookies(), b"not a sqlite database at all").unwrap();
            assert_eq!(home.probe(), None, "{layout}");
        }
    }

    #[test]
    fn views_virtual_tables_and_generated_columns_are_unknown() {
        // Generated columns must be deterministic, so expiry is a literal in the year ~5000.
        const FAR: &str = "99999999999999999";
        let insert = |table: &str| {
            format!(
                "INSERT INTO {table}(host_key,name,expires_utc) VALUES('.claude.ai','sessionKey',{FAR});"
            )
        };
        let real = format!(
            "CREATE TABLE real(host_key TEXT, name TEXT, expires_utc INTEGER);{}",
            insert("real")
        );
        let mut setups = vec![
            (
                "view",
                format!("{real}CREATE VIEW cookies AS SELECT * FROM real;"),
            ),
            (
                "virtual",
                format!(
                    "CREATE VIRTUAL TABLE cookies USING {}(host_key, name, expires_utc);{}",
                    fts_module(),
                    insert("cookies")
                ),
            ),
        ];
        for kind in ["VIRTUAL", "STORED"] {
            for (column, expr) in [
                ("host_key", "'.claude.ai'"),
                ("name", "'sessionKey'"),
                ("expires_utc", FAR),
            ] {
                let columns = [
                    "host_key TEXT",
                    "name TEXT",
                    "expires_utc INTEGER",
                    "seed TEXT",
                ]
                .map(|def| {
                    if def.starts_with(&format!("{column} ")) {
                        format!("{def} GENERATED ALWAYS AS ({expr}) {kind}")
                    } else {
                        def.to_string()
                    }
                })
                .join(",");
                let values: Vec<_> = [
                    ("host_key", "'.claude.ai'".to_string()),
                    ("name", "'sessionKey'".to_string()),
                    ("expires_utc", FAR.to_string()),
                ]
                .into_iter()
                .filter(|(name, _)| *name != column)
                .collect();
                let names = values.iter().map(|(n, _)| *n).collect::<Vec<_>>().join(",");
                let exprs = values
                    .iter()
                    .map(|(_, v)| v.as_str())
                    .collect::<Vec<_>>()
                    .join(",");
                setups.push((
                    "generated",
                    format!(
                        "CREATE TABLE cookies({columns});INSERT INTO cookies(seed,{names}) VALUES('x',{exprs});"
                    ),
                ));
            }
        }
        for (kind, setup) in setups {
            for layout in LAYOUTS {
                let home = Home::at(layout);
                home.db(&setup);
                // Each fixture would match if read: the schema checks alone must reject it.
                assert_eq!(home.unguarded(), "1", "{layout} {kind}: {setup}");
                assert_eq!(home.probe(), None, "{layout} {kind}: {setup}");
            }
        }
    }

    #[test]
    fn user_tables_named_like_pragmas_cannot_vouch_for_cookies() {
        let module = fts_module();
        // Forged answers for the table-valued `pragma_table_list` / `pragma_table_xinfo` lookups.
        let shadows = format!(
            "CREATE VIRTUAL TABLE pragma_table_list USING {module}(schema, name, type, ncol, wr, strict);\
             INSERT INTO pragma_table_list VALUES('main','cookies','table',3,0,0);\
             CREATE VIRTUAL TABLE pragma_table_xinfo USING {module}(cid, name, type, hidden);\
             INSERT INTO pragma_table_xinfo VALUES(0,'host_key','TEXT',0),(1,'name','TEXT',0),(2,'expires_utc','INTEGER',0);"
        );
        let real = "CREATE TABLE real(host_key TEXT, name TEXT, expires_utc INTEGER);\
                    INSERT INTO real VALUES('.claude.ai','sessionKey',99999999999999999);";
        for (kind, cookies) in [
            ("view", format!("{real}CREATE VIEW cookies AS SELECT * FROM real;")),
            (
                "generated",
                "CREATE TABLE cookies(host_key TEXT, name TEXT GENERATED ALWAYS AS ('sessionKey') VIRTUAL, \
                 expires_utc INTEGER);INSERT INTO cookies VALUES('.claude.ai',99999999999999999);"
                    .to_string(),
            ),
        ] {
            let home = Home::new();
            home.db(&format!("{shadows}{cookies}"));
            assert_eq!(home.unguarded(), "1", "{kind}");
            assert_eq!(home.probe(), None, "{kind}");
        }
    }

    #[test]
    fn columns_beyond_the_three_cannot_feed_the_query() {
        const FAR: &str = "99999999999999999";
        let real = format!(
            "CREATE TABLE real(host_key TEXT, name TEXT, expires_utc INTEGER, secret TEXT);\
             INSERT INTO real VALUES('x','sessionKey',{FAR},'.claude.ai');"
        );
        let setups = [
            format!(
                "CREATE TABLE cookies(secret TEXT, host_key TEXT GENERATED ALWAYS AS (secret) VIRTUAL, \
                 name TEXT, expires_utc INTEGER);INSERT INTO cookies(secret,name,expires_utc) VALUES('.claude.ai','sessionKey',{FAR});"
            ),
            format!(
                "CREATE TABLE cookies(secret TEXT, host_key TEXT GENERATED ALWAYS AS (secret) STORED, \
                 name TEXT, expires_utc INTEGER);INSERT INTO cookies(secret,name,expires_utc) VALUES('.claude.ai','sessionKey',{FAR});"
            ),
            format!(
                "{real}CREATE VIEW cookies AS SELECT secret AS host_key, name, expires_utc FROM real;"
            ),
        ];
        for setup in &setups {
            let home = Home::new();
            home.db(setup);
            assert_eq!(home.unguarded(), "1", "{setup}");
            assert_eq!(home.probe(), None, "{setup}");
        }

        // The authorizer alone, with the schema checks cut out, still refuses a view over other
        // columns, while a plain table keeps working. (Generated-column expressions bypass the
        // authorizer, which is why the same connection checks `hidden == 0` first.)
        let start = PROBE_SCRIPT.find("# schema checks").unwrap();
        let end = PROBE_SCRIPT.find("# authorizer").unwrap();
        let authorizer_only = format!("{}{}", &PROBE_SCRIPT[..start], &PROBE_SCRIPT[end..]);
        let home = Home::new();
        home.db(&setups[2]);
        assert_eq!(home.probe_with(&authorizer_only), None);
        let home = Home::new();
        home.db(&format!(
            "CREATE TABLE cookies(host_key TEXT, name TEXT, expires_utc INTEGER, secret TEXT);\
             INSERT INTO cookies VALUES('.claude.ai','sessionKey',{FAR},'s');"
        ));
        assert_eq!(home.probe_with(&authorizer_only), Some(true));
        assert_eq!(home.probe(), Some(true));
    }

    #[test]
    fn probe_is_one_process() {
        let home = Home::new();
        let log = home.0.join("runs");
        let script = format!(
            "echo run >> '{}'; echo '{{\"logged_in\":true}}'",
            log.display()
        );
        assert_eq!(scripted(&script), Some(true));
        assert_eq!(fs::read_to_string(&log).unwrap(), "run\n");
        assert_eq!(scripted("echo -1"), None);
        assert_eq!(scripted("exit 4"), None);
    }

    #[test]
    fn a_flushed_gate_line_survives_a_crash_or_the_deadline() {
        let gate = r#"echo '{"logged_in":true}'"#;
        let dead = r#"echo '{"logged_in":false}'"#;
        let meta = r#"echo '{"logged_in":true,"email":"a@example.invalid"}'"#;
        // Crash or kill after line 1: the confirmed answer stays, partial metadata never counts.
        assert_eq!(scripted_session(&format!("{gate}; exit 4")), bare());
        assert_eq!(scripted_session(&format!("{gate}; {meta}; exit 4")), bare());
        assert_eq!(
            scripted_session(&format!("{dead}; exit 4")),
            Some(BrowserSession::default())
        );
        let started = std::time::Instant::now();
        assert_eq!(scripted_session(&format!("{gate}; exec sleep 5")), bare());
        assert!(started.elapsed() < TIMEOUT * 2, "{:?}", started.elapsed());
        assert_eq!(
            scripted_session(&format!(
                "{gate}; printf '{{\"logged_in\":true,'; exec sleep 5"
            )),
            bare()
        );
        // Nothing complete before the crash or the deadline: unknown.
        assert_eq!(
            scripted("printf '{\"logged_in\":true}'; exec sleep 5"),
            None
        );
        assert_eq!(scripted("printf '{\"logged_in\":true}'; exit 4"), None);
        assert_eq!(scripted("echo '{\"logged_in\":1}'; exit 4"), None);
        // A clean exit still reads both lines.
        assert_eq!(
            scripted_session(&format!("{gate}; {meta}")),
            found(Some("a@example.invalid"), None)
        );
    }

    #[test]
    fn the_real_probe_keeps_the_session_when_metadata_hangs_or_crashes() {
        let entry = "def account_metadata(profile, uid):\n";
        let home = Home::new();
        home.standard();
        let started = std::time::Instant::now();
        assert_eq!(
            home.patched(entry, &format!("{entry}    time.sleep(5)\n")),
            bare(),
            "hard timeout during metadata"
        );
        assert!(started.elapsed() < TIMEOUT * 2, "{:?}", started.elapsed());
        assert_eq!(
            home.patched(entry, &format!("{entry}    os._exit(9)\n")),
            bare(),
            "crash during metadata"
        );
        // Before the gate has answered there is nothing to keep.
        let end = "# cookie probe: end\n";
        assert_eq!(home.patched(end, &format!("time.sleep(5)\n{end}")), None);
        assert_eq!(home.patched(end, &format!("os._exit(9)\n{end}")), None);
        assert_eq!(home.session(), found(Some(EMAIL), Some("Max 20x")));
    }

    #[test]
    fn slow_probe_is_killed_at_the_deadline() {
        let started = std::time::Instant::now();
        assert_eq!(scripted("exec sleep 5"), None);
        assert!(started.elapsed() < TIMEOUT * 2, "{:?}", started.elapsed());
        assert_eq!(
            scripted("sleep 0.1; echo '{\"logged_in\":true}'"),
            Some(true)
        );
    }

    #[test]
    fn output_over_the_limit_keeps_only_the_gate_line() {
        // A padded metadata line that `parse` alone would accept, filling the limit exactly.
        let gate = r#"{"logged_in":true}"#;
        let meta = r#"{"logged_in":true,"plan":"Pro"}"#;
        let width = OUTPUT_LIMIT - gate.len() - 2;
        let padded = |width: usize| format!("printf '%s\\n%{width}s\\n' '{gate}' '{meta}'");
        assert_eq!(scripted_session(&padded(width)), found(None, Some("Pro")));
        assert_eq!(scripted_session(&padded(width + 1)), bare());
        // A gate line that does not fit at all is unknown.
        assert_eq!(
            scripted(&format!("printf '%{OUTPUT_LIMIT}s\\n' '{gate}'")),
            None
        );
    }

    #[test]
    fn symlinked_profile_components_are_rejected() {
        let real = Home::new();
        real.db(&cookie(".claude.ai", "sessionKey", FUTURE));
        assert_eq!(real.probe(), Some(true));

        let home = Home::new();
        symlink(real.0.join(".config"), home.0.join(".config")).unwrap();
        assert_eq!(home.probe(), None);

        for dir in ["chromium", "Default", "Network"] {
            let home = Home::new();
            let mut parent = home.0.clone();
            let mut source = real.0.clone();
            for component in [".config", "chromium", "Default", "Network"] {
                source.push(component);
                if component == dir {
                    symlink(&source, parent.join(component)).unwrap();
                    break;
                }
                parent.push(component);
                fs::create_dir_all(&parent).unwrap();
            }
            assert_eq!(home.probe(), None, "{dir}");
        }

        let home = Home::new();
        fs::create_dir_all(home.network()).unwrap();
        symlink(
            real.network().join("Cookies"),
            home.network().join("Cookies"),
        )
        .unwrap();
        assert_eq!(home.probe(), None);
    }

    #[test]
    fn migrated_database_takes_precedence_over_the_legacy_one() {
        let home = Home::at(LEGACY);
        home.db_at(LEGACY, &cookie(".claude.ai", "sessionKey", FUTURE));
        assert_eq!(home.probe(), Some(true));
        home.db_at(MIGRATED, &cookie(".claude.ai", "sessionKey", PAST));
        assert_eq!(
            cookie_db(&home.0, uid()).unwrap(),
            home.network().join("Cookies")
        );
        assert_eq!(home.probe(), Some(false));

        let home = Home::at(MIGRATED);
        home.db_at(LEGACY, &cookie(".claude.ai", "sessionKey", PAST));
        home.db_at(MIGRATED, &cookie(".claude.ai", "sessionKey", FUTURE));
        assert_eq!(home.probe(), Some(true));

        // An empty `Network` directory (no database yet) still falls back.
        let home = Home::at(LEGACY);
        home.db(&cookie(".claude.ai", "sessionKey", FUTURE));
        fs::create_dir_all(home.network()).unwrap();
        assert_eq!(home.probe(), Some(true));
    }

    #[test]
    fn unsafe_migrated_path_never_falls_back_to_the_legacy_database() {
        let real = Home::new();
        real.db(&cookie(".claude.ai", "sessionKey", FUTURE));

        let home = Home::at(LEGACY);
        home.db(&cookie(".claude.ai", "sessionKey", FUTURE));
        assert_eq!(home.probe(), Some(true));
        symlink(real.network(), home.network()).unwrap();
        assert_eq!(home.probe(), None, "Network symlink");

        let home = Home::at(LEGACY);
        home.db(&cookie(".claude.ai", "sessionKey", FUTURE));
        symlink(real.0.join("missing"), home.network()).unwrap();
        assert_eq!(home.probe(), None, "dangling Network symlink");

        let home = Home::at(LEGACY);
        home.db(&cookie(".claude.ai", "sessionKey", FUTURE));
        fs::create_dir_all(home.network()).unwrap();
        symlink(real.cookies(), home.network().join("Cookies")).unwrap();
        assert_eq!(home.probe(), None, "Network/Cookies symlink");

        let home = Home::at(LEGACY);
        home.db(&cookie(".claude.ai", "sessionKey", FUTURE));
        fs::create_dir_all(home.network().join("Cookies")).unwrap();
        assert_eq!(home.probe(), None, "Network/Cookies directory");

        let home = Home::at(LEGACY);
        home.db(&cookie(".claude.ai", "sessionKey", FUTURE));
        fs::write(home.network(), b"").unwrap();
        assert_eq!(home.probe(), None, "Network file");

        let home = Home::new();
        fs::create_dir_all(home.profile()).unwrap();
        symlink(real.cookies(), home.profile().join("Cookies")).unwrap();
        assert_eq!(home.probe(), None, "legacy Cookies symlink");
    }

    #[test]
    fn foreign_owned_migrated_path_never_falls_back_to_the_legacy_database() {
        let uid = uid();
        let home = Home::at(LEGACY);
        home.db_at(LEGACY, &cookie(".claude.ai", "sessionKey", FUTURE));
        home.db_at(MIGRATED, &cookie(".claude.ai", "sessionKey", FUTURE));
        let foreign = |target: PathBuf| {
            resolve(&home.0, |path, dir| {
                let owner = if path == target {
                    uid.wrapping_add(1)
                } else {
                    uid
                };
                owned(path, owner, dir)
            })
        };
        assert_eq!(
            foreign(home.0.join("unrelated")).unwrap(),
            home.network().join("Cookies")
        );
        for target in [home.network(), home.network().join("Cookies")] {
            let error = foreign(target.clone()).unwrap_err();
            assert_eq!(error.kind(), io::ErrorKind::PermissionDenied, "{target:?}");
        }
        fs::remove_file(home.network().join("Cookies")).unwrap();
        assert_eq!(
            foreign(home.network()).unwrap_err().kind(),
            io::ErrorKind::PermissionDenied
        );
        assert_eq!(
            foreign(home.0.join("unrelated")).unwrap(),
            home.profile().join("Cookies")
        );
        let error = foreign(home.profile().join("Cookies")).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::PermissionDenied);
    }

    #[test]
    fn foreign_owner_is_rejected() {
        for layout in LAYOUTS {
            let home = Home::at(layout);
            home.db(&cookie(".claude.ai", "sessionKey", FUTURE));
            assert!(
                cookie_db(&home.0, uid().wrapping_add(1)).is_err(),
                "{layout}"
            );
        }
    }

    #[test]
    fn uri_escapes_reserved_bytes_and_requires_absolute_path() {
        assert_eq!(
            sqlite_uri(Path::new("/home/a b/?#%/Cookies")).unwrap(),
            "file:/home/a%20b/%3F%23%25/Cookies?mode=ro&immutable=1"
        );
        assert_eq!(sqlite_uri(Path::new("relative/Cookies")), None);
    }

    #[test]
    fn output_parser_is_strict() {
        let live = |email: Option<&str>, plan: Option<&str>| BrowserSession {
            logged_in: true,
            email: email.map(str::to_owned),
            plan: plan.map(str::to_owned),
        };
        let gate = r#"{"logged_in":true}"#;
        let two = |meta: &str| format!("{gate}\n{meta}\n").into_bytes();
        assert_eq!(parse(b"{\"logged_in\":true}\n"), Some(live(None, None)));
        assert_eq!(
            parse(b"{\"logged_in\":false}\n"),
            Some(BrowserSession::default())
        );
        assert_eq!(
            parse(&two(
                r#"{"logged_in":true,"email":"a@example.invalid","plan":"Max 20x"}"#
            )),
            Some(live(Some("a@example.invalid"), Some("Max 20x")))
        );
        // Invalid metadata values are dropped without losing the session.
        for (meta, email, plan) in [
            (
                r#"{"logged_in":true,"email":7,"plan":"Pro"}"#,
                None,
                Some("Pro"),
            ),
            (
                r#"{"logged_in":true,"email":"a b@example.invalid","plan":"pro"}"#,
                None,
                None,
            ),
            (
                r#"{"logged_in":true,"email":"a@example.invalid","plan":null}"#,
                Some("a@example.invalid"),
                None,
            ),
            (
                r#"{"logged_in":true,"email":"a\u202e@example.invalid"}"#,
                None,
                None,
            ),
        ] {
            assert_eq!(parse(&two(meta)), Some(live(email, plan)), "{meta}");
        }
        for output in [
            &b""[..],
            b"1\n",
            b"0\n",
            b"{\"logged_in\":true}",
            b"{\"logged_in\":true}\n{\"logged_in\":true}\n",
            b"{\"logged_in\":true}\n{\"logged_in\":false,\"plan\":\"Pro\"}\n",
            b"{\"logged_in\":true}\n{\"logged_in\":true,\"token\":\"x\"}\n",
            b"{\"logged_in\":true}\n{\"logged_in\":true,\"plan\":\"Pro\"}",
            b"{\"logged_in\":true}\n{\"plan\":\"Pro\"}\n{\"plan\":\"Pro\"}\n",
            // A dead session never carries metadata, nor a single line its own.
            b"{\"logged_in\":false}\n{\"logged_in\":true,\"plan\":\"Pro\"}\n",
            b"{\"logged_in\":true,\"email\":\"a@example.invalid\"}\n",
            b"{\"logged_in\":false,\"email\":\"a@example.invalid\"}\n",
            b" {\"logged_in\":true}\n",
            b"{\"logged_in\": true}\n",
            b"{\"logged_in\":1}\n",
            b"{\"logged_in\":\"true\"}\n",
            b"[true]\n",
            b"true\n",
            b"Error: malformed\n",
            b"\xff\n",
        ] {
            assert_eq!(parse(output), None, "{:?}", String::from_utf8_lossy(output));
        }

        // Interrupted: only a complete first line, exactly as the gate writes it.
        assert_eq!(
            parse_interrupted(b"{\"logged_in\":true}\n{\"logged_in\":tr"),
            Some(live(None, None))
        );
        assert_eq!(
            parse_interrupted(&two(r#"{"logged_in":true,"plan":"Pro"}"#)),
            Some(live(None, None))
        );
        assert_eq!(
            parse_interrupted(b"{\"logged_in\":false}\n"),
            Some(BrowserSession::default())
        );
        for output in [
            &b""[..],
            b"{\"logged_in\":true}",
            b"{\"logged_in\":true,\"plan\":\"Pro\"}\n",
            b"{\"logged_in\":1}\n",
            b"\n{\"logged_in\":true}\n",
        ] {
            assert_eq!(
                parse_interrupted(output),
                None,
                "{:?}",
                String::from_utf8_lossy(output)
            );
        }
    }

    #[test]
    fn query_never_reads_cookie_contents() {
        let section = cookie_section().to_ascii_lowercase();
        assert!(!section.contains("value"));
        assert!(!section.contains("encrypted"));
        assert!(query_sql().starts_with("SELECT EXISTS(SELECT 1 FROM main.cookies WHERE "));
        assert_eq!(PROBE_SCRIPT.matches("main.cookies").count(), 1);
        // The metadata stage never refers back to the cookie database or its connection.
        let rest = &PROBE_SCRIPT[PROBE_SCRIPT.find("# cookie probe: end").unwrap()..];
        for needle in ["sqlite", "argv[1]", "conn", "Cookies", "QUERY"] {
            assert!(!rest.contains(needle), "{needle}");
        }
        assert!(cookie_section().contains("conn.close()"));
    }

    // -- account metadata (Local Storage + IndexedDB), only behind a live cookie

    const ACCOUNT: &str = "0b5f2a4e-8f7d-4c1e-9a3b-6d2e1f0c9a87";
    const OTHER: &str = "11111111-2222-4333-8444-555555555555";
    const ORG: &str = "6c1d0e9f-3b2a-4f5e-8d7c-1a2b3c4d5e6f";
    const ORG2: &str = "7d2e1f0a-4c3b-4a6f-9e8d-2b3c4d5e6f70";
    const EMAIL: &str = "alice@example.invalid";
    const RQ: &str = "react-query-cache";

    type Owned = (Vec<u8>, u64, Option<Vec<u8>>);

    fn borrowed(entries: &[Owned]) -> Vec<Entry<'_>> {
        entries
            .iter()
            .map(|(key, sequence, value)| (key.as_slice(), *sequence, value.as_deref()))
            .collect()
    }

    fn put(key: Vec<u8>, sequence: u64, value: Vec<u8>) -> Owned {
        (key, sequence, Some(value))
    }

    fn found(email: Option<&str>, plan: Option<&str>) -> Option<BrowserSession> {
        Some(BrowserSession {
            logged_in: true,
            email: email.map(str::to_owned),
            plan: plan.map(str::to_owned),
        })
    }

    fn bare() -> Option<BrowserSession> {
        found(None, None)
    }

    fn max_org(uuid: &str) -> V {
        org(
            uuid,
            vec![
                ("capabilities", V::Arr(vec![s("chat"), s("claude_max")])),
                ("rate_limit_tier", s("default_claude_max_20x")),
                ("billing_type", s("stripe_subscription")),
            ],
        )
    }

    fn plan_org(uuid: &str, plan: &str) -> V {
        org(uuid, vec![("plan_display_name", s(plan))])
    }

    fn cache_for(uuid: &str, email: V, orgs: Vec<V>) -> V {
        cache(vec![rq_query(
            "current_account",
            uuid,
            account(uuid, email, orgs),
        )])
    }

    fn standard_cache() -> V {
        cache_for(ACCOUNT, s(EMAIL), vec![max_org(ORG)])
    }

    fn pointers() -> Vec<(&'static str, String)> {
        vec![
            ("rq-cache-confirmed-account", ACCOUNT.into()),
            ("shell:whose", ACCOUNT.into()),
            ("shell:org", ORG.into()),
        ]
    }

    /// The store layout `react-query-cache` lives in, in one compressed table.
    fn idb_entries(db: u64, store: u64, body: &[u8]) -> Vec<Owned> {
        vec![
            put(store_name_key(db, store), 3, store_name("keyval")),
            put(data_key(db, store, RQ), 4, record(1, body)),
        ]
    }

    impl Home {
        fn ls_dir(&self) -> PathBuf {
            self.profile().join("Local Storage/leveldb")
        }

        fn idb_dir(&self) -> PathBuf {
            self.profile()
                .join("IndexedDB/https_claude.ai_0.indexeddb.leveldb")
        }

        fn blob_dir(&self) -> PathBuf {
            self.profile()
                .join("IndexedDB/https_claude.ai_0.indexeddb.blob")
        }

        fn live(&self) -> &Self {
            self.db(&cookie(".claude.ai", "sessionKey", FUTURE))
        }

        fn local_storage(&self, pointers: &[(&str, String)]) -> &Self {
            let pairs: Vec<_> = pointers
                .iter()
                .map(|(name, value)| (ls_key(name), ls_latin1(value)))
                .collect();
            let ops: Vec<_> = pairs.iter().map(|(k, v)| Op::Put(k, v)).collect();
            let mut db = Db::new(b"leveldb.BytewiseComparator");
            db.log_number = 5;
            db.log(5, &[batch(10, &ops)]);
            db.write(&self.ls_dir());
            self
        }

        fn indexed_db(&self, entries: &[Owned]) -> &Self {
            let mut db = Db::new(b"idb_cmp1");
            db.log_number = 7;
            db.table(5, &borrowed(entries), true);
            db.write(&self.idb_dir());
            self
        }

        fn standard(&self) -> &Self {
            self.live()
                .local_storage(&pointers())
                .indexed_db(&idb_entries(1, 1, &compressed(&ssv(&standard_cache()))))
        }

        fn with_cache(&self, value: &V) -> Option<BrowserSession> {
            self.live()
                .local_storage(&pointers())
                .indexed_db(&idb_entries(1, 1, &compressed(&ssv(value))))
                .session()
        }

        /// The probe with `pattern` replaced (once) by `replacement`.
        fn patched(&self, pattern: &str, replacement: &str) -> Option<BrowserSession> {
            assert_eq!(PROBE_SCRIPT.matches(pattern).count(), 1, "{pattern}");
            self.session_with(&PROBE_SCRIPT.replacen(pattern, replacement, 1), &[])
        }
    }

    fn with_cache(value: &V) -> Option<BrowserSession> {
        Home::new().with_cache(value)
    }

    fn flip(path: &Path, offset: usize) {
        let mut data = fs::read(path).unwrap();
        data[offset] ^= 0x40;
        fs::write(path, data).unwrap();
    }

    #[test]
    fn account_email_and_plan_are_read_offline() {
        let home = Home::new();
        home.standard();
        assert_eq!(home.session(), found(Some(EMAIL), Some("Max 20x")));
        // A second run reads the same, untouched files.
        assert_eq!(home.session(), found(Some(EMAIL), Some("Max 20x")));

        // The value in the log instead of a table, uncompressed (raw Blink 0xff 0x15).
        let home = Home::new();
        home.live().local_storage(&pointers());
        let key = data_key(1, 1, RQ);
        let name_key = store_name_key(1, 1);
        let name = store_name("keyval");
        let value = record(2, &ssv(&standard_cache()));
        let mut db = Db::new(b"idb_cmp1");
        db.log_number = 3;
        db.log(
            3,
            &[batch(
                1,
                &[Op::Put(&name_key, &name), Op::Put(&key, &value)],
            )],
        );
        db.write(&home.idb_dir());
        assert_eq!(home.session(), found(Some(EMAIL), Some("Max 20x")));
    }

    #[test]
    fn local_storage_values_may_be_utf16_or_json_quoted() {
        let home = Home::new();
        home.live()
            .indexed_db(&idb_entries(1, 1, &compressed(&ssv(&standard_cache()))));
        let entries = vec![
            put(ls_key("rq-cache-confirmed-account"), 1, ls_utf16(ACCOUNT)),
            put(
                ls_key("shell:whose"),
                2,
                ls_latin1(&format!("\"{ACCOUNT}\"")),
            ),
            put(ls_key("shell:org"), 3, ls_utf16(&format!("\"{ORG}\""))),
        ];
        let mut db = Db::new(b"leveldb.BytewiseComparator");
        db.table(4, &borrowed(&entries), false);
        db.write(&home.ls_dir());
        assert_eq!(home.session(), found(Some(EMAIL), Some("Max 20x")));
    }

    #[test]
    fn dead_or_failed_cookie_gate_never_reads_browser_storage() {
        // `account_metadata` touches a marker file the moment it is entered.
        let marked = |home: &Home| {
            let marker = home.0.join("entered");
            let script = PROBE_SCRIPT.replacen(
                "def account_metadata(profile, uid):\n",
                "def account_metadata(profile, uid):\n    open(sys.argv[4], \"w\").close()\n",
                1,
            );
            let result = home.session_with(&script, &[marker.to_str().unwrap()]);
            (result, marker.exists())
        };
        let home = Home::new();
        home.standard();
        assert_eq!(marked(&home), (found(Some(EMAIL), Some("Max 20x")), true));

        for (host, name, expires) in [
            (".claude.ai", "sessionKey", PAST),
            ("api.claude.ai", "sessionKey", FUTURE),
            (".claude.ai", "other", FUTURE),
        ] {
            let home = Home::new();
            home.db(&cookie(host, name, expires))
                .local_storage(&pointers())
                .indexed_db(&idb_entries(1, 1, &compressed(&ssv(&standard_cache()))));
            assert_eq!(marked(&home), (Some(BrowserSession::default()), false));
        }

        let home = Home::new();
        home.db("CREATE TABLE other(x);")
            .local_storage(&pointers())
            .indexed_db(&idb_entries(1, 1, &compressed(&ssv(&standard_cache()))));
        assert_eq!(marked(&home), (None, false));
    }

    #[test]
    fn newest_sequence_and_tombstones_win() {
        let other_cache = cache_for(ACCOUNT, s("old@example.invalid"), vec![max_org(ORG)]);
        let stale = record(1, &compressed(&ssv(&other_cache)));
        let fresh = record(2, &compressed(&ssv(&standard_cache())));
        let key = data_key(1, 1, RQ);
        let name_key = store_name_key(1, 1);
        let name = store_name("keyval");

        // Local Storage: the table's old pointer is overridden by the log, a deleted one is gone.
        let home = Home::new();
        home.live();
        let ls = vec![
            put(ls_key("rq-cache-confirmed-account"), 1, ls_latin1(OTHER)),
            put(ls_key("shell:whose"), 2, ls_latin1(OTHER)),
            put(ls_key("shell:org"), 3, ls_latin1(ORG2)),
        ];
        let confirmed = ls_key("rq-cache-confirmed-account");
        let account = ls_latin1(ACCOUNT);
        let whose = ls_key("shell:whose");
        let org_key = ls_key("shell:org");
        let org_value = ls_latin1(ORG);
        let mut db = Db::new(b"leveldb.BytewiseComparator");
        db.log_number = 8;
        db.table(4, &borrowed(&ls), true).log(
            8,
            &[
                batch(20, &[Op::Put(&confirmed, &account), Op::Del(&whose)]),
                batch(22, &[Op::Put(&org_key, &org_value)]),
            ],
        );
        db.write(&home.ls_dir());

        // IndexedDB: the newer log record wins over the table.
        let mut db = Db::new(b"idb_cmp1");
        db.log_number = 9;
        let table = [
            put(name_key.clone(), 3, name.clone()),
            put(key.clone(), 4, stale.clone()),
        ];
        db.table(5, &borrowed(&table), true)
            .log(9, &[batch(30, &[Op::Put(&key, &fresh)])]);
        db.write(&home.idb_dir());
        assert_eq!(home.session(), found(Some(EMAIL), Some("Max 20x")));

        // A newer tombstone in the log removes it; a put after a table tombstone restores it.
        let mut db = Db::new(b"idb_cmp1");
        db.log_number = 9;
        db.table(5, &borrowed(&table), true)
            .log(9, &[batch(30, &[Op::Del(&key)])]);
        fs::remove_dir_all(home.idb_dir()).unwrap();
        db.write(&home.idb_dir());
        assert_eq!(home.session(), bare());

        let mut db = Db::new(b"idb_cmp1");
        db.log_number = 9;
        let deleted = [
            put(name_key.clone(), 3, name.clone()),
            (key.clone(), 40, None),
        ];
        db.table(5, &borrowed(&deleted), true)
            .log(9, &[batch(41, &[Op::Put(&key, &fresh)])]);
        fs::remove_dir_all(home.idb_dir()).unwrap();
        db.write(&home.idb_dir());
        assert_eq!(home.session(), found(Some(EMAIL), Some("Max 20x")));
    }

    #[test]
    fn obsolete_tables_and_old_logs_are_ignored() {
        let other = record(
            9,
            &compressed(&ssv(&cache_for(
                ACCOUNT,
                s("old@example.invalid"),
                vec![max_org(ORG)],
            ))),
        );
        let fresh = record(1, &compressed(&ssv(&standard_cache())));
        let key = data_key(1, 1, RQ);
        let entries = idb_entries(1, 1, &compressed(&ssv(&standard_cache())));
        let home = Home::new();
        home.live().local_storage(&pointers());
        let mut db = Db::new(b"idb_cmp1");
        db.log_number = 12;
        db.prev_log = 10;
        db.table(5, &borrowed(&entries), true)
            // Compacted away in the MANIFEST but still on disk, with a higher sequence.
            .obsolete_table(6, &borrowed(&[put(key.clone(), 500, other.clone())]))
            // Below `log_number` and not `prev_log_number`: already flushed.
            .log(11, &[batch(600, &[Op::Put(&key, &other)])]);
        db.write(&home.idb_dir());
        assert_eq!(home.session(), found(Some(EMAIL), Some("Max 20x")));

        // `prev_log_number` is still replayed.
        let mut db = Db::new(b"idb_cmp1");
        db.log_number = 12;
        db.prev_log = 10;
        db.table(5, &borrowed(&entries), true)
            .log(10, &[batch(600, &[Op::Put(&key, &other)])])
            .log(12, &[batch(700, &[Op::Put(&key, &fresh)])]);
        fs::remove_dir_all(home.idb_dir()).unwrap();
        db.write(&home.idb_dir());
        assert_eq!(home.session(), found(Some(EMAIL), Some("Max 20x")));
        let mut db = Db::new(b"idb_cmp1");
        db.log_number = 12;
        db.prev_log = 10;
        db.table(5, &borrowed(&entries), true)
            .log(10, &[batch(600, &[Op::Put(&key, &other)])]);
        fs::remove_dir_all(home.idb_dir()).unwrap();
        db.write(&home.idb_dir());
        assert_eq!(
            home.session(),
            found(Some("old@example.invalid"), Some("Max 20x"))
        );
    }

    #[test]
    fn write_batches_spanning_log_blocks_are_reassembled() {
        // ~100 KiB of incompressible-ish text makes one record span four 32 KiB blocks.
        let filler: String = (0..100_000u32)
            .map(|i| char::from(b'a' + ((i * 7919 + i / 13) % 26) as u8))
            .collect();
        let mut value = standard_cache();
        if let V::Obj(fields) = &mut value {
            fields.push(("filler".into(), s(&filler)));
        }
        let body = record(1, &ssv(&value));
        let key = data_key(1, 1, RQ);
        let name_key = store_name_key(1, 1);
        let name = store_name("keyval");
        let home = Home::new();
        home.live().local_storage(&pointers());
        let mut db = Db::new(b"idb_cmp1");
        db.log_number = 3;
        let records = batch(1, &[Op::Put(&name_key, &name), Op::Put(&key, &body)]);
        assert!(records.len() > 3 * BLOCK);
        db.log(3, &[batch(0, &[]), records]);
        db.write(&home.idb_dir());
        assert_eq!(home.session(), found(Some(EMAIL), Some("Max 20x")));

        // Damage in a middle fragment fails the whole store, never the session.
        flip(&home.idb_dir().join("000003.log"), BLOCK + 100);
        assert_eq!(home.session(), bare());
    }

    #[test]
    fn corrupt_or_inconsistent_stores_degrade_to_the_bare_session() {
        let table = |home: &Home| home.idb_dir().join("000005.ldb");
        type Damage = Box<dyn Fn(&Home)>;
        let cases: Vec<(&str, Damage)> = vec![
            (
                "table data CRC",
                Box::new(move |home: &Home| flip(&table(home), 20)),
            ),
            (
                "table footer magic",
                Box::new(move |home: &Home| {
                    let len = fs::metadata(table(home)).unwrap().len() as usize;
                    flip(&table(home), len - 1)
                }),
            ),
            (
                "table size differs from MANIFEST",
                Box::new(move |home: &Home| {
                    let mut data = fs::read(table(home)).unwrap();
                    data.insert(0, 0);
                    fs::write(table(home), data).unwrap();
                }),
            ),
            (
                "Local Storage log CRC",
                Box::new(|home: &Home| flip(&home.ls_dir().join("000005.log"), 30)),
            ),
            (
                "truncated log",
                Box::new(|home: &Home| {
                    let path = home.ls_dir().join("000005.log");
                    let data = fs::read(&path).unwrap();
                    fs::write(&path, &data[..data.len() - 3]).unwrap();
                }),
            ),
            (
                "MANIFEST CRC",
                Box::new(|home: &Home| flip(&home.idb_dir().join("MANIFEST-000900"), 12)),
            ),
            (
                "CURRENT names a missing MANIFEST",
                Box::new(|home: &Home| {
                    fs::write(home.idb_dir().join("CURRENT"), "MANIFEST-000901\n").unwrap()
                }),
            ),
            (
                "CURRENT without newline",
                Box::new(|home: &Home| {
                    fs::write(home.ls_dir().join("CURRENT"), "MANIFEST-000900").unwrap()
                }),
            ),
            (
                "live table missing",
                Box::new(move |home: &Home| fs::remove_file(table(home)).unwrap()),
            ),
            (
                "live table duplicated as .sst",
                Box::new(move |home: &Home| {
                    fs::copy(table(home), home.idb_dir().join("000005.sst")).unwrap();
                }),
            ),
        ];
        for (name, damage) in cases {
            let home = Home::new();
            home.standard();
            damage(&home);
            assert_eq!(home.session(), bare(), "{name}");
        }

        // The comparator must be the one each store is written with.
        let home = Home::new();
        home.live().local_storage(&pointers());
        let mut db = Db::new(b"leveldb.BytewiseComparator");
        db.table(
            5,
            &borrowed(&idb_entries(1, 1, &compressed(&ssv(&standard_cache())))),
            true,
        );
        db.write(&home.idb_dir());
        assert_eq!(home.session(), bare());

        // A legacy `.sst` name for a live table is accepted.
        let home = Home::new();
        home.standard();
        fs::rename(table(&home), home.idb_dir().join("000005.sst")).unwrap();
        assert_eq!(home.session(), found(Some(EMAIL), Some("Max 20x")));
    }

    #[test]
    fn files_changing_mid_read_degrade() {
        let check = "    unchanged(dfd, seen)\n";
        for mutation in [
            // A write appended to the newest log.
            "    _fd = os.open(sorted(n for n in os.listdir(dfd) if n.endswith('.log'))[-1], os.O_WRONLY | os.O_APPEND, dir_fd=dfd); os.write(_fd, b'x'); os.close(_fd)\n",
            // A compaction output appearing.
            "    os.close(os.open('000999.ldb', os.O_WRONLY | os.O_CREAT, 0o600, dir_fd=dfd))\n",
            // A MANIFEST switch rewriting CURRENT.
            "    os.rename('MANIFEST-000900', 'MANIFEST-000901', src_dir_fd=dfd, dst_dir_fd=dfd)\n",
        ] {
            let home = Home::new();
            home.standard();
            assert_eq!(
                home.patched(check, &format!("{mutation}{check}")),
                bare(),
                "{mutation}"
            );
        }
        // Local Storage switching accounts between the two reads around IndexedDB.
        let home = Home::new();
        home.standard();
        let swap = "    ssv = indexed_db(profile, uid)\n";
        let mutation = format!(
            "{swap}    _d = walk(profile, ('Local Storage', 'leveldb'), uid); _f = os.open('000005.log', os.O_WRONLY | os.O_TRUNC, dir_fd=_d); os.write(_f, open(sys.argv[4], 'rb').read()); os.close(_f); os.close(_d)\n"
        );
        let other_ls = Home::new();
        other_ls.local_storage(&[("rq-cache-confirmed-account", OTHER.into())]);
        let replacement = other_ls.ls_dir().join("000005.log");
        assert_eq!(
            home.session_with(
                &PROBE_SCRIPT.replacen(swap, &mutation, 1),
                &[replacement.to_str().unwrap()]
            ),
            bare()
        );
    }

    #[test]
    fn uncommitted_scopes_degrade() {
        for (locked, expected) in [(true, bare()), (false, found(Some(EMAIL), Some("Max 20x")))] {
            let home = Home::new();
            let mut entries = idb_entries(1, 1, &compressed(&ssv(&standard_cache())));
            entries.insert(0, put(scope_key(1), 2, scope_value(locked)));
            home.live().local_storage(&pointers()).indexed_db(&entries);
            assert_eq!(home.session(), expected, "{locked}");
        }
    }

    #[test]
    fn the_store_is_located_by_key_and_must_be_unique() {
        let body = compressed(&ssv(&standard_cache()));
        // Any database / object store id, including multi-byte ones.
        let home = Home::new();
        home.live()
            .local_storage(&pointers())
            .indexed_db(&idb_entries(3, 300, &body));
        assert_eq!(home.session(), found(Some(EMAIL), Some("Max 20x")));

        let mut both = idb_entries(1, 1, &body);
        both.extend(idb_entries(2, 1, &body));
        let home = Home::new();
        home.live().local_storage(&pointers()).indexed_db(&both);
        assert_eq!(home.session(), bare(), "two stores");

        let home = Home::new();
        home.live().local_storage(&pointers()).indexed_db(&[put(
            data_key(1, 1, RQ),
            4,
            record(1, &body),
        )]);
        assert_eq!(home.session(), bare(), "no object store metadata");

        let home = Home::new();
        home.live().local_storage(&pointers()).indexed_db(&[
            put(store_name_key(1, 1), 3, store_name("keyval")),
            put(data_key(1, 1, "react-query-cache2"), 4, record(1, &body)),
        ]);
        assert_eq!(home.session(), bare(), "other key");

        let home = Home::new();
        home.live().local_storage(&pointers());
        assert_eq!(home.session(), bare(), "no IndexedDB");
        let home = Home::new();
        home.live().indexed_db(&idb_entries(1, 1, &body));
        assert_eq!(home.session(), bare(), "no Local Storage");
    }

    fn blob_home(blob: &[u8], declared: u64, wrapper: u64) -> Home {
        blob_home_with(blob, blob_infos(&[(0x1a2, declared)]), blob_ref(wrapper, 0))
    }

    /// The blob file `1/01/1a2` with any blob-info list and wrapper.
    fn blob_home_with(blob: &[u8], infos: Vec<u8>, wrapper: Vec<u8>) -> Home {
        let home = Home::new();
        let mut entries = idb_entries(1, 1, &wrapper);
        entries.push(put(blob_key(1, 1, RQ), 5, infos));
        home.live().local_storage(&pointers()).indexed_db(&entries);
        let dir = home.blob_dir().join("1/01");
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("1a2"), blob).unwrap();
        home
    }

    #[test]
    fn external_blobs_are_read_and_verified() {
        let blob = compressed(&ssv(&standard_cache()));
        let size = blob.len() as u64;
        let home = blob_home(&blob, size, size);
        assert_eq!(home.session(), found(Some(EMAIL), Some("Max 20x")));
        let raw = ssv(&standard_cache());
        let home = blob_home(&raw, raw.len() as u64, raw.len() as u64);
        assert_eq!(home.session(), found(Some(EMAIL), Some("Max 20x")));

        assert_eq!(
            blob_home(&blob, size + 1, size + 1).session(),
            bare(),
            "file size"
        );
        assert_eq!(
            blob_home(&blob, size, size + 1).session(),
            bare(),
            "declared size"
        );

        let home = blob_home(&blob, size, size);
        let file = home.blob_dir().join("1/01/1a2");
        fs::rename(&file, home.0.join("elsewhere")).unwrap();
        symlink(home.0.join("elsewhere"), &file).unwrap();
        assert_eq!(home.session(), bare(), "symlinked blob");

        let home = blob_home(&blob, size, size);
        fs::hard_link(file_of(&home), home.0.join("second-link")).unwrap();
        assert_eq!(home.session(), bare(), "hard-linked blob");

        let home = blob_home(&blob, size, size);
        fs::remove_file(file_of(&home)).unwrap();
        assert_eq!(home.session(), bare(), "missing blob");

        // A blob may not point at another blob.
        let nested = blob_ref(size, 0);
        assert_eq!(
            blob_home(&nested, nested.len() as u64, nested.len() as u64).session(),
            bare()
        );
    }

    fn file_of(home: &Home) -> PathBuf {
        home.blob_dir().join("1/01/1a2")
    }

    #[test]
    fn verified_v8_tags_decode() {
        let email = "ü@例え.テスト";
        let fields = |email: V| {
            obj(vec![
                ("uuid", V::Utf8(ACCOUNT.into())),
                ("email_address", email),
                ("count", V::Int(-5)),
                ("big", V::Uint(4_000_000_000)),
                ("joined", V::Date(1.7e12)),
                ("nothing", V::Null),
                ("missing", V::Undefined),
                ("flag", V::Bool(true)),
                ("sparse", V::Sparse(10, vec![("3".into(), s("x"))])),
                (
                    "memberships",
                    V::Arr(vec![obj(vec![("organization", max_org(ORG))])]),
                ),
            ])
        };
        for email_value in [V::TwoByte(email.into()), V::Utf8(email.into())] {
            let value = cache(vec![rq_query(
                "current_account",
                ACCOUNT,
                fields(email_value),
            )]);
            assert_eq!(with_cache(&value), found(Some(email), Some("Max 20x")));
        }

        // A back-reference to a finished object (object ids count every object and array).
        let value = obj(vec![
            ("shared", plan_org(ORG, "Pro")),
            (
                "clientState",
                obj(vec![
                    ("mutations", V::Arr(vec![])),
                    (
                        "queries",
                        V::Arr(vec![rq_query(
                            "current_account",
                            ACCOUNT,
                            obj(vec![
                                ("uuid", s(ACCOUNT)),
                                ("email_address", s(EMAIL)),
                                (
                                    "memberships",
                                    V::Arr(vec![obj(vec![("organization", V::Ref(1))])]),
                                ),
                            ]),
                        )]),
                    ),
                ]),
            ),
        ]);
        assert_eq!(with_cache(&value), found(Some(EMAIL), Some("Pro")));

        // A JSON string holding the same cache is not what Chromium persists: it is never parsed.
        let json = r#"{"clientState":{"queries":[{"queryKey":["current_account","ACCOUNT"],"state":{"data":{"account":{"uuid":"ACCOUNT","email_address":"alice@example.invalid","memberships":[{"organization":{"uuid":"ORG","plan_display_name":"Team"}}]}}}}]}}"#
            .replace("ACCOUNT", ACCOUNT)
            .replace("ORG", ORG);
        assert_eq!(with_cache(&s(&json)), bare());
        assert_eq!(with_cache(&V::TwoByte(json)), bare());
    }

    #[test]
    fn unverified_or_hostile_v8_values_degrade() {
        let inside_account = |extra: V| {
            let mut account = account(ACCOUNT, s(EMAIL), vec![max_org(ORG)]);
            if let V::Obj(fields) = &mut account {
                fields.push(("extra".into(), extra));
            }
            cache(vec![rq_query("current_account", ACCOUNT, account)])
        };
        let mut deep = s("leaf");
        for _ in 0..40 {
            deep = obj(vec![("n", deep)]);
        }
        let mut shallow = s("leaf");
        for _ in 0..20 {
            shallow = obj(vec![("n", shallow)]);
        }
        assert_eq!(
            with_cache(&inside_account(shallow)),
            found(Some(EMAIL), Some("Max 20x"))
        );
        let cases = [
            ("depth", inside_account(deep)),
            // The account itself (object id 8) is still being read.
            ("cycle", inside_account(V::Ref(8))),
            ("unknown ref", inside_account(V::Ref(999))),
            ("ArrayBuffer", inside_account(V::Raw(vec![b'B', 1, 0]))),
            ("Map", inside_account(V::Raw(vec![b';', b':', 0]))),
            ("host object", inside_account(V::Raw(vec![b'\\', 1]))),
            (
                "duplicate key",
                inside_account(V::Raw(b"o\"\x01a\"\x01x\"\x01a\"\x01y{\x02".to_vec())),
            ),
            (
                "wrong property count",
                inside_account(V::Raw(b"o\"\x01a\"\x01x{\x02".to_vec())),
            ),
            (
                "array longer than the data",
                inside_account(V::Raw(vec![b'A', 0xFF, 0xFF, 0x03])),
            ),
            (
                "object key",
                inside_account(V::Raw(b"oo{\x00\"\x01x{\x01".to_vec())),
            ),
        ];
        for (name, value) in cases {
            assert_eq!(with_cache(&value), bare(), "{name}");
        }

        // Truncated, trailing garbage, unknown Blink versions and wrappers.
        let good = ssv(&standard_cache());
        let mut bad_version = good.clone();
        bad_version[1] = 0x16;
        let mut trailing = good.clone();
        trailing.push(b'T');
        let mut padded = good.clone();
        padded.extend_from_slice(&[0, 0]);
        for (name, body, expected) in [
            ("truncated", compressed(&good[..good.len() - 5]), bare()),
            ("trailing value", compressed(&trailing), bare()),
            (
                "trailing padding",
                compressed(&padded),
                found(Some(EMAIL), Some("Max 20x")),
            ),
            ("blink version", compressed(&bad_version), bare()),
            (
                "unknown wrapper",
                [&[0xFF, 0x11, 0x03][..], &good].concat(),
                bare(),
            ),
            ("not a value", b"hello".to_vec(), bare()),
            (
                "snappy length lies",
                {
                    let mut body = compressed(&good);
                    body[3] ^= 1;
                    body
                },
                bare(),
            ),
            (
                "snappy over the inflate cap",
                vec![0xFF, 0x11, 0x02, 0x80, 0x80, 0x80, 0x10, 0x00, b'x'],
                bare(),
            ),
        ] {
            let home = Home::new();
            home.live()
                .local_storage(&pointers())
                .indexed_db(&idb_entries(1, 1, &body));
            assert_eq!(home.session(), expected, "{name}");
        }
    }

    #[test]
    fn identity_must_match_local_storage() {
        let home_with = |pointers: &[(&str, String)], value: &V| {
            let home = Home::new();
            home.live().local_storage(pointers).indexed_db(&idb_entries(
                1,
                1,
                &compressed(&ssv(value)),
            ));
            home.session()
        };
        let full = found(Some(EMAIL), Some("Max 20x"));
        let only =
            |name: &'static str| vec![(name, ACCOUNT.to_string()), ("shell:org", ORG.into())];
        assert_eq!(home_with(&only("shell:whose"), &standard_cache()), full);
        assert_eq!(
            home_with(&only("rq-cache-confirmed-account"), &standard_cache()),
            full
        );
        assert_eq!(
            home_with(&[("shell:org", ORG.into())], &standard_cache()),
            bare()
        );
        let split = vec![
            ("rq-cache-confirmed-account", ACCOUNT.to_string()),
            ("shell:whose", OTHER.into()),
        ];
        assert_eq!(
            home_with(&split, &standard_cache()),
            bare(),
            "pointers disagree"
        );
        let other = vec![("rq-cache-confirmed-account", OTHER.to_string())];
        assert_eq!(
            home_with(&other, &standard_cache()),
            bare(),
            "other account"
        );

        // Another account's cached query is never used.
        let two = cache(vec![
            rq_query(
                "current_account",
                OTHER,
                account(OTHER, s("bob@example.invalid"), vec![max_org(ORG)]),
            ),
            rq_query(
                "current_account",
                ACCOUNT,
                account(ACCOUNT, s(EMAIL), vec![max_org(ORG)]),
            ),
        ]);
        assert_eq!(home_with(&pointers(), &two), full);
        let duplicate = cache(vec![
            rq_query(
                "current_account",
                ACCOUNT,
                account(ACCOUNT, s(EMAIL), vec![max_org(ORG)]),
            ),
            rq_query(
                "current_account",
                ACCOUNT,
                account(ACCOUNT, s(EMAIL), vec![max_org(ORG)]),
            ),
        ]);
        assert_eq!(
            home_with(&pointers(), &duplicate),
            bare(),
            "duplicate query"
        );
        let mismatch = cache(vec![rq_query(
            "current_account",
            ACCOUNT,
            account(OTHER, s(EMAIL), vec![max_org(ORG)]),
        )]);
        assert_eq!(
            home_with(&pointers(), &mismatch),
            bare(),
            "data.account.uuid"
        );
        let wrong_key = cache(vec![rq_query(
            "current_account_v2",
            ACCOUNT,
            account(ACCOUNT, s(EMAIL), vec![max_org(ORG)]),
        )]);
        assert_eq!(home_with(&pointers(), &wrong_key), bare(), "query key");
    }

    #[test]
    fn active_organization_selection() {
        let run = |org: Option<&str>, orgs: Vec<V>| {
            let mut ls = vec![("rq-cache-confirmed-account", ACCOUNT.to_string())];
            if let Some(org) = org {
                ls.push(("shell:org", org.into()));
            }
            let home = Home::new();
            home.live().local_storage(&ls).indexed_db(&idb_entries(
                1,
                1,
                &compressed(&ssv(&cache_for(ACCOUNT, s(EMAIL), orgs))),
            ));
            home.session()
        };
        let chat = |uuid: &str, plan: &str| {
            org(
                uuid,
                vec![
                    ("plan_display_name", s(plan)),
                    ("capabilities", V::Arr(vec![s("chat")])),
                ],
            )
        };
        let api = |uuid: &str, plan: &str| {
            org(
                uuid,
                vec![
                    ("plan_display_name", s(plan)),
                    ("capabilities", V::Arr(vec![s("api")])),
                ],
            )
        };
        let email = Some(EMAIL);
        assert_eq!(
            run(Some(ORG2), vec![chat(ORG, "Pro"), api(ORG2, "Team")]),
            found(email, Some("Team"))
        );
        assert_eq!(
            run(Some(OTHER), vec![chat(ORG, "Pro"), api(ORG2, "Team")]),
            found(email, None)
        );
        assert_eq!(
            run(None, vec![api(ORG2, "Team"), chat(ORG, "Pro")]),
            found(email, Some("Pro"))
        );
        assert_eq!(
            run(None, vec![chat(ORG, "Pro"), chat(ORG2, "Team")]),
            found(email, None)
        );
        assert_eq!(
            run(None, vec![api(ORG2, "Team")]),
            found(email, Some("Team"))
        );
        assert_eq!(run(None, vec![]), found(email, None));
    }

    #[test]
    fn plans_map_only_to_the_allowlist() {
        type Fields = Vec<(&'static str, V)>;
        let cases: Vec<(Fields, Option<&str>)> = vec![
            (vec![("plan_display_name", s("Max"))], Some("Max")),
            (vec![("plan_display_name", s("Claude Pro"))], Some("Pro")),
            (vec![("plan_display_name", s("Max (5x)"))], Some("Max 5x")),
            (vec![("plan_display_label", s("Team plan"))], Some("Team")),
            (
                vec![
                    ("plan_display_name", s("Ultra")),
                    ("analytics_subscription_plan", s("claude_free")),
                ],
                Some("Free"),
            ),
            (
                vec![
                    ("plan_display_name", V::Int(3)),
                    ("raven_type", s("enterprise")),
                ],
                Some("Enterprise"),
            ),
            (
                vec![("analytics_subscription_plan", s("claude_max"))],
                Some("Max"),
            ),
            (
                vec![
                    ("analytics_subscription_plan", s("claude_max")),
                    ("rate_limit_tier", s("default_claude_max_20x")),
                ],
                Some("Max 20x"),
            ),
            (
                vec![("rate_limit_tier", s("default_claude_max_5x"))],
                Some("Max 5x"),
            ),
            (
                vec![
                    ("rate_limit_tier", s("default_claude_ai")),
                    ("billing_type", V::Null),
                ],
                Some("Free"),
            ),
            (
                vec![
                    ("rate_limit_tier", s("default_claude_ai")),
                    ("billing_type", s("stripe")),
                ],
                None,
            ),
            (vec![("rate_limit_tier", s("default_claude_ai"))], None),
            (
                vec![("capabilities", V::Arr(vec![s("chat"), s("claude_pro")]))],
                Some("Pro"),
            ),
            (vec![("capabilities", V::Arr(vec![s("chat")]))], None),
            // A paid capability or Raven type always beats the free-tier fallback.
            (
                vec![
                    ("rate_limit_tier", s("default_claude_ai")),
                    ("billing_type", V::Null),
                    ("capabilities", V::Arr(vec![s("chat"), s("claude_pro")])),
                ],
                Some("Pro"),
            ),
            (
                vec![
                    ("rate_limit_tier", s("default_claude_ai")),
                    ("billing_type", V::Null),
                    ("capabilities", V::Arr(vec![s("chat"), s("claude_max")])),
                ],
                Some("Max"),
            ),
            (
                vec![
                    ("rate_limit_tier", s("default_claude_ai")),
                    ("billing_type", V::Null),
                    ("capabilities", V::Arr(vec![s("chat"), s("raven")])),
                ],
                None,
            ),
            (
                vec![
                    ("rate_limit_tier", s("default_claude_ai")),
                    ("billing_type", V::Null),
                    ("raven_type", s("classroom")),
                ],
                None,
            ),
            (
                vec![
                    ("rate_limit_tier", s("default_claude_ai")),
                    ("billing_type", V::Null),
                    ("capabilities", V::Arr(vec![s("chat")])),
                ],
                Some("Free"),
            ),
            (
                vec![("analytics_subscription_plan", s("claude_ultra"))],
                None,
            ),
            (vec![], None),
        ];
        for (fields, plan) in cases {
            let label = format!("{fields:?}");
            let value = cache_for(ACCOUNT, s(EMAIL), vec![org(ORG, fields)]);
            assert_eq!(with_cache(&value), found(Some(EMAIL), plan), "{label}");
        }
    }

    #[test]
    fn emails_are_validated_in_the_probe() {
        let at_limit = format!(
            "{}@example.invalid",
            "a".repeat(320 - "@example.invalid".len())
        );
        assert_eq!(at_limit.len(), 320);
        let over = format!("a{at_limit}");
        for (email, keep) in [
            (at_limit.as_str(), true),
            (over.as_str(), false),
            ("a b@example.invalid", false),
            ("a\t@example.invalid", false),
            ("a\u{2028}@example.invalid", false),
            ("a\u{202e}@example.invalid", false),
            ("a\u{2066}@example.invalid", false),
            ("a\u{061c}@example.invalid", false),
            ("a\u{200f}@example.invalid", false),
            ("a\u{7f}@example.invalid", false),
            ("a@b@example.invalid", false),
            ("a@\u{301}@example.invalid", false),
            ("a@\u{301}example.invalid", true),
            ("@example.invalid", false),
            ("a@", false),
            ("", false),
        ] {
            let value = cache_for(ACCOUNT, V::TwoByte(email.into()), vec![max_org(ORG)]);
            let expected = found(keep.then_some(email), Some("Max 20x"));
            assert_eq!(with_cache(&value), expected, "{email:?}");
        }
        let value = cache_for(ACCOUNT, V::Int(1), vec![max_org(ORG)]);
        assert_eq!(with_cache(&value), found(None, Some("Max 20x")));
    }

    #[test]
    fn soft_budget_and_oversized_output_degrade() {
        let home = Home::new();
        home.standard();
        assert_eq!(home.patched("BUDGET = 0.9\n", "BUDGET = 0\n"), bare());

        // An answer over the output limit falls back to the bare session inside the script.
        let home = Home::new();
        let long = format!("{}@example.invalid", "a".repeat(1100));
        home.live()
            .local_storage(&pointers())
            .indexed_db(&idb_entries(
                1,
                1,
                &compressed(&ssv(&cache_for(ACCOUNT, s(&long), vec![max_org(ORG)]))),
            ));
        assert_eq!(
            home.patched("    if valid_email(email):\n", "    if True:\n"),
            bare()
        );
    }

    #[test]
    fn unsafe_store_paths_degrade() {
        let real = Home::new();
        real.standard();
        let link_dir = |relative: &str| {
            let home = Home::new();
            home.standard();
            let path = home.profile().join(relative);
            fs::remove_dir_all(&path).unwrap();
            symlink(real.profile().join(relative), &path).unwrap();
            home.session()
        };
        for relative in [
            "Local Storage",
            "Local Storage/leveldb",
            "IndexedDB",
            "IndexedDB/https_claude.ai_0.indexeddb.leveldb",
        ] {
            assert_eq!(link_dir(relative), bare(), "{relative}");
        }
        for file in ["CURRENT", "MANIFEST-000900", "000005.ldb"] {
            let home = Home::new();
            home.standard();
            let path = home.idb_dir().join(file);
            fs::remove_file(&path).unwrap();
            symlink(real.idb_dir().join(file), &path).unwrap();
            assert_eq!(home.session(), bare(), "{file} symlink");

            let home = Home::new();
            home.standard();
            fs::hard_link(home.idb_dir().join(file), home.0.join("link")).unwrap();
            assert_eq!(home.session(), bare(), "{file} hard link");
        }
        let home = Home::new();
        home.standard();
        let fifo = home.ls_dir().join("000006.log");
        assert!(
            Command::new("mkfifo")
                .arg(&fifo)
                .status()
                .unwrap()
                .success()
        );
        assert_eq!(home.session(), bare(), "fifo log");

        // Too many directory entries.
        let home = Home::new();
        home.standard();
        for i in 0..600 {
            fs::write(home.ls_dir().join(format!("junk-{i}")), b"").unwrap();
        }
        assert_eq!(home.session(), bare(), "directory entries");
    }

    #[test]
    fn the_wrapped_value_must_be_the_last_blob() {
        let blob = compressed(&ssv(&standard_cache()));
        let size = blob.len() as u64;
        let last = blob_infos(&[(0x1a1, 7), (0x1a2, size)]);
        assert_eq!(
            blob_home_with(&blob, last.clone(), blob_ref(size, 1)).session(),
            found(Some(EMAIL), Some("Max 20x"))
        );
        let first = blob_infos(&[(0x1a2, size), (0x1a1, 7)]);
        assert_eq!(
            blob_home_with(&blob, first, blob_ref(size, 0)).session(),
            bare(),
            "first of two"
        );
        assert_eq!(
            blob_home_with(&blob, last, blob_ref(size, 2)).session(),
            bare(),
            "past the end"
        );
        assert_eq!(
            blob_home_with(&blob, Vec::new(), blob_ref(size, 0)).session(),
            bare(),
            "no blob infos"
        );
    }

    #[test]
    fn crafted_blob_infos_fail_within_budget() {
        let blob = compressed(&ssv(&standard_cache()));
        let size = blob.len() as u64;
        // A type string longer than the rest of the list.
        let mut truncated = vec![0, 0xA2, 0x03];
        varint(&mut truncated, 1 << 20);
        truncated.extend_from_slice(b"\0t");
        // More entries than the node budget, each four bytes.
        let mut many = [0u8, 0, 0, 0].repeat(250_000);
        many.extend_from_slice(&blob_infos(&[(0x1a2, size)]));
        for (name, infos) in [("truncated type", truncated), ("too many", many)] {
            let index = if name == "too many" { 250_000 } else { 0 };
            let home = blob_home_with(&blob, infos, blob_ref(size, index));
            let started = std::time::Instant::now();
            assert_eq!(home.session(), bare(), "{name}");
            assert!(
                started.elapsed() < TIMEOUT,
                "{name}: {:?}",
                started.elapsed()
            );
        }
    }

    #[test]
    fn crafted_restart_arrays_fail_within_budget() {
        let entries = idb_entries(1, 1, &compressed(&ssv(&standard_cache())));
        let good: Vec<_> = entries
            .iter()
            .map(|(key, sequence, value)| {
                (internal_key(key, *sequence, true), value.clone().unwrap())
            })
            .collect();
        let last = good.last().unwrap().0.clone();
        let with_restarts = |region: usize, points: &[u32], count: u32| {
            let mut block = vec![0u8; region];
            for point in points {
                block.extend_from_slice(&point.to_le_bytes());
            }
            block.extend_from_slice(&count.to_le_bytes());
            block
        };
        let many: Vec<u32> = (0..300_000).collect();
        // The well-formed block's entries (it has the single restart point 0).
        let valid = block(&good);
        let region = (valid.len() - 8) as u32;
        let entries_with = |points: &[u32]| {
            let mut block = valid[..region as usize].to_vec();
            for point in points {
                block.extend_from_slice(&point.to_le_bytes());
            }
            block.extend_from_slice(&(points.len() as u32).to_le_bytes());
            block
        };
        let cases = [
            // More restart points than the node budget, each a real offset into the block.
            ("too many", with_restarts(300_000, &many, 300_000)),
            // A count far beyond the block.
            ("huge count", with_restarts(16, &[0], u32::MAX)),
            // More restart points than entry bytes.
            ("denser than bytes", with_restarts(1, &[0, 1, 2], 3)),
            // Real entries with a point inside one, past them, repeated or not starting at 0.
            ("inside an entry", entries_with(&[0, 2])),
            ("past the entries", entries_with(&[0, region + 4])),
            ("at the end", entries_with(&[0, region])),
            ("repeated", entries_with(&[0, 0])),
            ("not at 0", entries_with(&[1])),
        ];
        for (name, block) in cases {
            let home = Home::new();
            home.live().local_storage(&pointers());
            let mut db = Db::new(b"idb_cmp1");
            db.log_number = 7;
            let blocks = vec![(last.clone(), block)];
            db.tables
                .push(("000005.ldb".into(), raw_table(&blocks, false)));
            db.write(&home.idb_dir());
            let started = std::time::Instant::now();
            assert_eq!(home.session(), bare(), "{name}");
            assert!(
                started.elapsed() < TIMEOUT,
                "{name}: {:?}",
                started.elapsed()
            );
        }
        // The same entries in a well-formed block still read.
        let home = Home::new();
        home.live().local_storage(&pointers());
        let mut db = Db::new(b"idb_cmp1");
        db.log_number = 7;
        let blocks = vec![(last, valid)];
        db.tables
            .push(("000005.ldb".into(), raw_table(&blocks, false)));
        db.write(&home.idb_dir());
        assert_eq!(home.session(), found(Some(EMAIL), Some("Max 20x")));
    }

    #[test]
    fn corrupt_local_storage_pointers_are_never_guessed_around() {
        let run = |pointers: &[(&str, String)], orgs: Vec<V>| {
            let home = Home::new();
            home.live().local_storage(pointers).indexed_db(&idb_entries(
                1,
                1,
                &compressed(&ssv(&cache_for(ACCOUNT, s(EMAIL), orgs))),
            ));
            home.session()
        };
        let garbage = ["not-a-uuid", "\"not-a-uuid\"", "\"7\"", "\"", ""];
        for bad in garbage {
            for name in ["rq-cache-confirmed-account", "shell:whose"] {
                let mut ls = pointers();
                ls.iter_mut().find(|(n, _)| *n == name).unwrap().1 = bad.into();
                assert_eq!(run(&ls, vec![max_org(ORG)]), bare(), "{name} = {bad:?}");
            }
            // A corrupt org keeps the verified email and never infers a plan, not even from
            // the account's only membership.
            let mut ls = pointers();
            ls[2].1 = bad.into();
            assert_eq!(
                run(&ls, vec![max_org(ORG)]),
                found(Some(EMAIL), None),
                "shell:org = {bad:?}"
            );
        }
        let mut ls = pointers();
        ls.truncate(2);
        assert_eq!(
            run(&ls, vec![max_org(ORG)]),
            found(Some(EMAIL), Some("Max 20x")),
            "no shell:org"
        );
    }

    #[test]
    fn the_cookie_gate_and_metadata_read_one_pinned_profile() {
        // The gate's file is swapped for another (live) database after it was opened by fd and
        // before SQLite connects: the connection reads the pinned (expired) file, or, where SQLite
        // resolves `/proc/self/fd/N` back to the path, the descriptor check refuses it. The live
        // database is never believed.
        let connect = "    conn = sqlite3.connect(\"file:%s/%d?mode=ro&immutable=1\" % (FD_DIR, cookie_fd), uri=True)\n";
        let swapped = |connect_line: &str| {
            let home = Home::new();
            home.db(&cookie(".claude.ai", "sessionKey", PAST))
                .local_storage(&pointers())
                .indexed_db(&idb_entries(1, 1, &compressed(&ssv(&standard_cache()))));
            let live = Home::new();
            live.live();
            let script = PROBE_SCRIPT.replacen(
                connect,
                &format!("    os.rename(sys.argv[4], cookie_path)\n{connect_line}"),
                1,
            );
            assert_ne!(script, PROBE_SCRIPT);
            home.session_with(&script, &[live.cookies().to_str().unwrap()])
        };
        let result = swapped(connect);
        if cfg!(target_os = "linux") {
            assert!(matches!(
                result,
                None | Some(BrowserSession {
                    logged_in: false,
                    ..
                })
            ));
        } else {
            assert_eq!(result, Some(BrowserSession::default()));
        }
        // SQLite opening the path instead (as it would after resolving a symlink): refused.
        let by_path = "    conn = sqlite3.connect(uri, uri=True)\n";
        assert_eq!(swapped(by_path), None);
        // The same by-path connection to the untouched, verified file passes the check.
        let home = Home::new();
        home.standard();
        assert_eq!(
            home.patched(connect, by_path),
            found(Some(EMAIL), Some("Max 20x"))
        );

        // The profile moved away and replaced (by another account's) right after the gate: the
        // metadata stage keeps reading the directory the gate used.
        let home = Home::new();
        home.standard();
        let other = Home::new();
        other
            .live()
            .local_storage(&[("rq-cache-confirmed-account", OTHER.into())])
            .indexed_db(&idb_entries(
                1,
                1,
                &compressed(&ssv(&cache_for(
                    OTHER,
                    s("bob@example.invalid"),
                    vec![plan_org(ORG, "Pro")],
                ))),
            ));
        let end = "# cookie probe: end\n";
        let script = PROBE_SCRIPT.replacen(
            end,
            &format!(
                "{end}os.rename(profile_path, profile_path + '.moved')\nos.symlink(sys.argv[4], profile_path)\n"
            ),
            1,
        );
        assert_eq!(
            home.session_with(&script, &[other.profile().to_str().unwrap()]),
            found(Some(EMAIL), Some("Max 20x"))
        );
        assert!(home.0.join(".config/chromium/Default.moved").is_dir());

        // `argv[1]` must name the file the script itself resolved.
        let home = Home::new();
        home.standard();
        let decoy = Home::new();
        decoy.live();
        let uri = sqlite_uri(&decoy.cookies()).unwrap();
        let mut args = probe_args(&uri, &home.0, uid()).unwrap();
        assert_eq!(block_on(query(command(PYTHON), args.clone())), None);
        args[3] = sqlite_uri(&home.cookies()).unwrap();
        assert_eq!(
            block_on(query(command(PYTHON), args)),
            found(Some(EMAIL), Some("Max 20x"))
        );

        // A hard-linked cookie database is refused by the script itself.
        let home = Home::new();
        home.standard();
        fs::hard_link(home.cookies(), home.0.join("cookie-link")).unwrap();
        assert_eq!(home.session(), None);
    }

    /// `["current_account", <id>]` as Chromium 156 serializes it: a sparse array.
    fn sparse_key(id: &str) -> V {
        V::Sparse(
            2,
            vec![("0".into(), s("current_account")), ("1".into(), s(id))],
        )
    }

    fn keyed(id: &str, account_uuid: &str, email: &str, orgs: Vec<V>) -> V {
        rq_query_with(
            sparse_key(id),
            &format!("[\"current_account\",\"{id}\"]"),
            account(account_uuid, s(email), orgs),
        )
    }

    #[test]
    fn v8_format_version_16_is_read() {
        for (version, expected) in [
            (13, found(Some(EMAIL), Some("Max 20x"))),
            (15, found(Some(EMAIL), Some("Max 20x"))),
            (16, found(Some(EMAIL), Some("Max 20x"))),
            (12, bare()),
            (17, bare()),
        ] {
            let home = Home::new();
            home.live()
                .local_storage(&pointers())
                .indexed_db(&idb_entries(
                    1,
                    1,
                    &compressed(&ssv_version(&standard_cache(), version)),
                ));
            assert_eq!(home.session(), expected, "V8 version {version}");
        }
    }

    #[test]
    fn contiguous_sparse_arrays_are_lists() {
        // The query key as Chromium 156 writes it, keyed by the account.
        let value = cache(vec![keyed(ACCOUNT, ACCOUNT, EMAIL, vec![max_org(ORG)])]);
        assert_eq!(with_cache(&value), found(Some(EMAIL), Some("Max 20x")));
        // Holes, extra or out-of-range indices keep it a mapping, which is never a query key.
        for (name, key) in [
            (
                "hole",
                V::Sparse(
                    3,
                    vec![("0".into(), s("current_account")), ("2".into(), s(ACCOUNT))],
                ),
            ),
            (
                "named property",
                V::Sparse(
                    2,
                    vec![
                        ("0".into(), s("current_account")),
                        ("1".into(), s(ACCOUNT)),
                        ("x".into(), s("y")),
                    ],
                ),
            ),
            (
                "length beyond the entries",
                V::Sparse(
                    5,
                    vec![("0".into(), s("current_account")), ("1".into(), s(ACCOUNT))],
                ),
            ),
        ] {
            let value = cache(vec![rq_query_with(
                key,
                "x",
                account(ACCOUNT, s(EMAIL), vec![max_org(ORG)]),
            )]);
            assert_eq!(with_cache(&value), bare(), "{name}");
        }
    }

    #[test]
    fn current_account_may_be_keyed_by_the_active_organization() {
        let run = |org: Option<&str>, queries: Vec<V>| {
            let mut ls = vec![("rq-cache-confirmed-account", ACCOUNT.to_string())];
            if let Some(org) = org {
                ls.push(("shell:org", org.into()));
            }
            let home = Home::new();
            home.live().local_storage(&ls).indexed_db(&idb_entries(
                1,
                1,
                &compressed(&ssv(&cache(queries))),
            ));
            home.session()
        };
        let orgs = || vec![max_org(ORG), plan_org(ORG2, "Team")];
        let bob = "bob@example.invalid";
        // Real claude.ai: keyed by `shell:org`, the account found by `data.account.uuid`.
        assert_eq!(
            run(Some(ORG), vec![keyed(ORG, ACCOUNT, EMAIL, orgs())]),
            found(Some(EMAIL), Some("Max 20x"))
        );
        // Keyed by the account uuid still works, with or without `shell:org`.
        assert_eq!(
            run(Some(ORG2), vec![keyed(ACCOUNT, ACCOUNT, EMAIL, orgs())]),
            found(Some(EMAIL), Some("Team"))
        );
        // Without `shell:org`, the account's only query counts whatever it is keyed by.
        assert_eq!(
            run(None, vec![keyed(ORG, ACCOUNT, EMAIL, vec![max_org(ORG)])]),
            found(Some(EMAIL), Some("Max 20x"))
        );
        // A key naming neither the account nor the active organization is not this session's.
        assert_eq!(
            run(Some(ORG2), vec![keyed(ORG, ACCOUNT, EMAIL, orgs())]),
            bare()
        );
        // Another account under the active organization's key is never used.
        assert_eq!(
            run(Some(ORG), vec![keyed(ORG, OTHER, bob, orgs())]),
            bare(),
            "data.account.uuid"
        );
        // One query per organization: `shell:org` picks; without it the choice is ambiguous.
        let both = || {
            vec![
                keyed(ORG, ACCOUNT, EMAIL, orgs()),
                keyed(ORG2, ACCOUNT, bob, orgs()),
            ]
        };
        assert_eq!(run(Some(ORG2), both()), found(Some(bob), Some("Team")));
        assert_eq!(run(Some(ORG), both()), found(Some(EMAIL), Some("Max 20x")));
        assert_eq!(run(None, both()), bare());
        // Keyed by the account and by the organization: the organization's wins.
        assert_eq!(
            run(
                Some(ORG2),
                vec![
                    keyed(ACCOUNT, ACCOUNT, EMAIL, orgs()),
                    keyed(ORG2, ACCOUNT, bob, orgs())
                ]
            ),
            found(Some(bob), Some("Team"))
        );
        // Two queries under the same key stay ambiguous.
        assert_eq!(
            run(
                Some(ORG),
                vec![
                    keyed(ORG, ACCOUNT, EMAIL, orgs()),
                    keyed(ORG, ACCOUNT, bob, orgs())
                ]
            ),
            bare()
        );
        // A corrupt `shell:org` keeps the account's only query (email only, never a guessed plan).
        let home = Home::new();
        home.live()
            .local_storage(&[
                ("rq-cache-confirmed-account", ACCOUNT.into()),
                ("shell:org", "not-a-uuid".into()),
            ])
            .indexed_db(&idb_entries(
                1,
                1,
                &compressed(&ssv(&cache(vec![keyed(
                    ORG,
                    ACCOUNT,
                    EMAIL,
                    vec![max_org(ORG)],
                )]))),
            ));
        assert_eq!(home.session(), found(Some(EMAIL), None));
    }
}
