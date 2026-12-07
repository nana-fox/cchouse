//! Passive, read-only detection of a local claude.ai browser session.
//!
//! Only `host_key`, `name` and `expires_utc` are queried; cookie contents are never read.

use std::{
    fs, io,
    os::unix::{ffi::OsStrExt, fs::MetadataExt},
    path::{Path, PathBuf},
};

/// The whole probe in one Python process and one `immutable=1` SQLite connection, so nothing
/// reopens the user-controlled file between the schema checks and the query. Takes the database
/// URI as `argv[1]`; prints only `0` or `1`, any other outcome exits non-zero.
///
/// - Statement-level `PRAGMA main.table_list` / `table_xinfo` are grammar, not `FROM` lookups, so
///   no user table, view or virtual table can stand in for them. `cookies` must be the one `main`
///   base table, and each queried column must appear once with `hidden == 0`; that rejects views,
///   virtual tables and generated columns (whose expressions the authorizer never sees).
/// - The authorizer then lets the query read only those three columns of `main.cookies` and call
///   only `strftime`, so anything else the statement would touch fails to prepare.
///
/// Constant text: no external input is interpolated and cookie contents are never selected.
pub const PROBE_SCRIPT: &str = r#"import sqlite3, sys
COLUMNS = ("host_key", "name", "expires_utc")
QUERY = "SELECT EXISTS(SELECT 1 FROM main.cookies WHERE host_key IN ('.claude.ai','claude.ai') AND name='sessionKey' AND expires_utc > (CAST(strftime('%s','now') AS INTEGER)+11644473600)*1000000)"
conn = sqlite3.connect(sys.argv[1], uri=True)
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
print(row[0])
"#;

/// Pinned interpreter: the guest PATH starts with the user-writable `~/.local/bin`.
pub const PYTHON: &str = "/usr/bin/python3";
/// `1`/`0` plus a newline; anything longer is not a valid answer.
pub const OUTPUT_LIMIT: usize = 64;
/// Matches the 2 s auth command that bounds `claude_status`, so the joined worst case stays 2 s
/// while a cold `python3` start still fits.
pub const TIMEOUT: std::time::Duration = std::time::Duration::from_secs(2);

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
pub fn probe_args(uri: &str) -> [&str; 4] {
    ["-I", "-c", PROBE_SCRIPT, uri]
}

/// Runs one probe process from `command` (already dropped to the guest user on Linux) against
/// `uri` within [`OUTPUT_LIMIT`] and [`TIMEOUT`]. Any spawn error, timeout, oversized output,
/// non-zero exit or unexpected answer is `None`.
#[cfg(any(test, target_os = "linux"))]
pub(crate) async fn query(mut command: tokio::process::Command, uri: &str) -> Option<bool> {
    command.args(probe_args(uri));
    let (status, text) = crate::bounded::bounded_output(command, OUTPUT_LIMIT, TIMEOUT)
        .await
        .ok()?;
    if !status.success() {
        return None;
    }
    parse(&text)
}

/// Accepts only an exact `1` or `0`; anything else is treated as unknown.
pub fn parse(output: &[u8]) -> Option<bool> {
    match std::str::from_utf8(output).ok()?.trim() {
        "1" => Some(true),
        "0" => Some(false),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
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
            self.probe_with(PROBE_SCRIPT)
        }

        fn probe_with(&self, script: &str) -> Option<bool> {
            WARM_PYTHON.call_once(|| {
                let _ = Command::new(PYTHON)
                    .args(["-I", "-c", "import sqlite3"])
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .status();
            });
            let path = cookie_db(&self.0, uid()).ok()?;
            let uri = sqlite_uri(&path)?;
            let mut command = command(PYTHON);
            command.args(["-I", "-c", script, &uri]);
            let (status, text) = block_on(crate::bounded::bounded_output(
                command,
                OUTPUT_LIMIT,
                TIMEOUT,
            ))
            .ok()?;
            if !status.success() {
                return None;
            }
            parse(&text)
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
        let mut command = command("/bin/sh");
        command.arg("-c").arg(script);
        block_on(query(command, "file:/x"))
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
        let script = format!("echo run >> '{}'; echo 1", log.display());
        assert_eq!(scripted(&script), Some(true));
        assert_eq!(fs::read_to_string(&log).unwrap(), "run\n");
        assert_eq!(scripted("echo -1"), None);
        assert_eq!(scripted("echo 1; exit 4"), None);
    }

    #[test]
    fn slow_probe_is_killed_at_the_deadline() {
        let started = std::time::Instant::now();
        assert_eq!(scripted("exec sleep 5"), None);
        assert!(started.elapsed() < TIMEOUT * 2, "{:?}", started.elapsed());
        assert_eq!(scripted("sleep 0.1; echo 1"), Some(true));
    }

    #[test]
    fn output_over_the_limit_is_unknown() {
        // Padded `1` lines that `parse` alone would accept once trimmed.
        let padded = |width: usize| format!("printf '%{width}s\\n' 1");
        assert_eq!(scripted(&padded(OUTPUT_LIMIT - 1)), Some(true));
        assert_eq!(scripted(&padded(OUTPUT_LIMIT)), None);
        assert_eq!(
            parse(format!("{:>1$}\n", 1, OUTPUT_LIMIT).as_bytes()),
            Some(true)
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
        assert_eq!(parse(b"1\n"), Some(true));
        assert_eq!(parse(b" 0 \n"), Some(false));
        for output in [
            &b""[..],
            b"2",
            b"1\n1\n",
            b"true",
            b"Error: malformed",
            b"\xff",
        ] {
            assert_eq!(parse(output), None);
        }
    }

    #[test]
    fn query_never_reads_cookie_contents() {
        let script = PROBE_SCRIPT.to_ascii_lowercase();
        assert!(!script.contains("value"));
        assert!(!script.contains("encrypted"));
        assert!(query_sql().starts_with("SELECT EXISTS(SELECT 1 FROM main.cookies WHERE "));
    }
}
