//! Passive, read-only detection of a local claude.ai browser session.
//!
//! Only `host_key`, `name` and `expires_utc` are queried; cookie contents are never read.

use std::{
    fs, io,
    os::unix::{ffi::OsStrExt, fs::MetadataExt},
    path::{Path, PathBuf},
};

/// Step 1, unshadowable schema check. Statement-level `PRAGMA main.table_list` / `table_xinfo`
/// are grammar, not `FROM` lookups, so no user table, view or virtual table can stand in for them.
/// Read with `-json`; see [`schema_ok`].
pub const SCHEMA_SQL: &str = "PRAGMA trusted_schema = OFF; PRAGMA main.table_list('cookies'); PRAGMA main.table_xinfo('cookies');";

/// Step 2, constant session query: never interpolate external input and never select cookie
/// contents. It only runs after [`schema_ok`]; the reserved `main.sqlite_master` re-check yields
/// `-1` (unknown) if `cookies` stopped being a plain table in between.
pub const SQL: &str = "PRAGMA trusted_schema = OFF; SELECT CASE WHEN \
    (SELECT count(*) FROM main.sqlite_master WHERE type = 'table' AND name = 'cookies' \
    AND sql NOT LIKE 'CREATE VIRTUAL%') = 1 \
    THEN EXISTS(SELECT 1 FROM main.cookies WHERE host_key IN ('.claude.ai','claude.ai') AND name='sessionKey' \
    AND expires_utc > (CAST(strftime('%s','now') AS INTEGER)+11644473600)*1000000) \
    ELSE -1 END;";

/// The two pragma results for a Chromium-sized table fit comfortably.
pub const SCHEMA_LIMIT: usize = 8192;
/// `1`/`0` plus a newline; anything longer is not a valid answer.
pub const OUTPUT_LIMIT: usize = 64;
/// One deadline shared by both steps; stays under the 2 s auth command that bounds `claude_status`.
pub const TIMEOUT: std::time::Duration = std::time::Duration::from_millis(1000);

const COLUMNS: [&str; 3] = ["host_key", "name", "expires_utc"];

const PROFILE_DIRS: [&str; 4] = [".config", "chromium", "Default", "Network"];

/// Returns the Default profile cookie database after checking that every component below
/// `home` is a real directory (and the database a regular file) owned by `uid`.
pub fn cookie_db(home: &Path, uid: u32) -> io::Result<PathBuf> {
    let mut path = home.to_path_buf();
    for dir in PROFILE_DIRS {
        path.push(dir);
        owned(&path, uid, true)?;
    }
    path.push("Cookies");
    owned(&path, uid, false)?;
    Ok(path)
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

/// Arguments for the `sqlite3` CLI; `-init /dev/null` skips the user-controlled `~/.sqliterc`.
pub fn sqlite_args<'a>(uri: &'a str, mode: &'a str, sql: &'a str) -> [&'a str; 7] {
    ["-init", "/dev/null", "-readonly", "-batch", mode, uri, sql]
}

/// Accepts exactly the two `-json` arrays of [`SCHEMA_SQL`]: one `main` base table named `cookies`
/// (not a view or virtual table), and each queried column present once as a plain column
/// (`hidden == 0`, so neither hidden nor generated).
pub fn schema_ok(output: &[u8]) -> bool {
    use serde_json::Value;
    let Ok(results) = serde_json::Deserializer::from_slice(output)
        .into_iter::<Value>()
        .collect::<Result<Vec<_>, _>>()
    else {
        return false;
    };
    let [Value::Array(tables), Value::Array(columns)] = results.as_slice() else {
        return false;
    };
    let table = matches!(tables.as_slice(), [t]
        if t["schema"] == "main" && t["name"] == "cookies" && t["type"] == "table");
    table
        && COLUMNS.iter().all(|column| {
            let mut found = columns.iter().filter(|c| c["name"] == *column);
            matches!((found.next(), found.next()), (Some(c), None) if c["hidden"] == 0)
        })
}

/// Runs the two-step probe against `uri`, each step in a fresh command from `command` (already
/// dropped to the guest user on Linux), within one [`TIMEOUT`]. Step 2 never starts unless step 1
/// proves the schema. Any spawn error, timeout, oversized output, non-zero exit, rejected schema
/// or unexpected answer is `None`.
#[cfg(any(test, target_os = "linux"))]
pub(crate) async fn query(
    mut command: impl FnMut() -> Option<tokio::process::Command>,
    uri: &str,
) -> Option<bool> {
    let deadline = std::time::Instant::now() + TIMEOUT;
    let schema = bounded(
        command()?,
        sqlite_args(uri, "-json", SCHEMA_SQL),
        SCHEMA_LIMIT,
        deadline,
    )
    .await?;
    if !schema_ok(&schema) {
        return None;
    }
    let answer = bounded(
        command()?,
        sqlite_args(uri, "-noheader", SQL),
        OUTPUT_LIMIT,
        deadline,
    )
    .await?;
    parse(&answer)
}

#[cfg(any(test, target_os = "linux"))]
async fn bounded(
    mut command: tokio::process::Command,
    args: [&str; 7],
    limit: usize,
    deadline: std::time::Instant,
) -> Option<Vec<u8>> {
    let remaining = deadline
        .checked_duration_since(std::time::Instant::now())
        .filter(|left| !left.is_zero())?;
    command.args(args);
    let (status, text) = crate::bounded::bounded_output(command, limit, remaining)
        .await
        .ok()?;
    status.success().then_some(text)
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

    struct Home(PathBuf);

    impl Home {
        fn new() -> Self {
            let path = std::env::temp_dir().join(format!(
                "cch-browser-session-{}-{} dir?#%",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
            let _ = fs::remove_dir_all(&path);
            fs::create_dir_all(&path).unwrap();
            Self(path)
        }

        fn network(&self) -> PathBuf {
            self.0.join(".config/chromium/Default/Network")
        }

        fn db(&self, setup: &str) -> &Self {
            fs::create_dir_all(self.network()).unwrap();
            let status = Command::new("sqlite3")
                .arg(self.network().join("Cookies"))
                .arg(setup)
                .stdout(Stdio::null())
                .status()
                .unwrap();
            assert!(status.success());
            self
        }

        fn probe(&self) -> Option<bool> {
            let path = cookie_db(&self.0, uid()).ok()?;
            let uri = sqlite_uri(&path)?;
            run(|| Some(sqlite3()), &uri)
        }

        /// The session query without its guard: proves a fixture would match if it were read.
        fn unguarded(&self) -> String {
            let sql = SQL
                .split("THEN ")
                .nth(1)
                .unwrap()
                .split(" ELSE")
                .next()
                .unwrap();
            let raw = Command::new("sqlite3")
                .arg(self.network().join("Cookies"))
                .arg(format!("SELECT {sql};"))
                .output()
                .unwrap();
            String::from_utf8_lossy(&raw.stdout).trim().to_string()
        }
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

    fn sqlite3() -> tokio::process::Command {
        command("sqlite3")
    }

    /// The same two-step bounded path as the guest probe, on a test runtime.
    fn run(command: impl FnMut() -> Option<tokio::process::Command>, uri: &str) -> Option<bool> {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(query(command, uri))
    }

    /// Runs `query` with one shell script per step (extra sqlite3 arguments land in `$0..`, unused)
    /// and returns the answer and how many steps were started. Scripts that may be killed must
    /// `exec` their last command, so no grandchild outlives the shell.
    fn scripted(steps: &[&str]) -> (Option<bool>, usize) {
        let mut started = 0;
        let answer = run(
            || {
                let script = steps.get(started)?;
                started += 1;
                let mut command = command("/bin/sh");
                command.arg("-c").arg(script);
                Some(command)
            },
            "file:/x",
        );
        (answer, started)
    }

    const SCHEMA_JSON: &str = r#"[{"schema":"main","name":"cookies","type":"table"}]
[{"name":"host_key","hidden":0},{"name":"name","hidden":0},{"name":"expires_utc","hidden":0}]"#;

    fn print_schema() -> String {
        format!("printf '%s\\n' '{SCHEMA_JSON}'")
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
        for host in [".claude.ai", "claude.ai"] {
            let home = Home::new();
            assert_eq!(
                home.db(&cookie(host, "sessionKey", FUTURE)).probe(),
                Some(true)
            );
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
            let home = Home::new();
            assert_eq!(
                home.db(&cookie(host, name, expires)).probe(),
                Some(false),
                "{host} {name} {expires}"
            );
        }
    }

    #[test]
    fn missing_file_table_or_corrupt_database_is_unknown() {
        let home = Home::new();
        assert_eq!(home.probe(), None);
        fs::create_dir_all(home.network()).unwrap();
        assert_eq!(home.probe(), None);

        let home = Home::new();
        assert_eq!(home.db("CREATE TABLE other(x);").probe(), None);

        let home = Home::new();
        fs::create_dir_all(home.network()).unwrap();
        fs::write(
            home.network().join("Cookies"),
            b"not a sqlite database at all",
        )
        .unwrap();
        assert_eq!(home.probe(), None);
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
            let home = Home::new();
            home.db(&setup);
            // Each fixture would match if read: the schema checks alone must reject it.
            assert_eq!(home.unguarded(), "1", "{kind}: {setup}");
            assert_eq!(home.probe(), None, "{kind}: {setup}");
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
    fn schema_output_is_parsed_strictly() {
        assert!(schema_ok(SCHEMA_JSON.as_bytes()));
        let table = r#"[{"schema":"main","name":"cookies","type":"table"}]"#;
        let columns = r#"[{"name":"host_key","hidden":0},{"name":"name","hidden":0},{"name":"expires_utc","hidden":0}]"#;
        for bad in [
            String::new(),
            table.to_string(),
            format!("{table}{columns}{columns}"),
            format!("{columns}{table}"),
            format!("{table}{columns} trailing"),
            format!("{}\n{columns}", table.replace("table\"}", "view\"}")),
            format!("{}\n{columns}", table.replace("table\"}", "virtual\"}")),
            format!("{}\n{columns}", table.replace("main", "temp")),
            format!("[{0},{0}]\n{columns}", &table[1..table.len() - 1]),
            format!(
                "{table}\n{}",
                columns.replace(r#""name","hidden":0"#, r#""name","hidden":2"#)
            ),
            format!(
                "{table}\n{}",
                columns.replace(r#""expires_utc","hidden":0"#, r#""expires_utc","hidden":3"#)
            ),
            format!(
                "{table}\n{}",
                columns.replace(r#",{"name":"name","hidden":0}"#, "")
            ),
            format!(
                "{table}\n{}",
                columns.replace("]", r#",{"name":"host_key","hidden":0}]"#)
            ),
            format!(
                "{table}\n{}",
                columns.replace(r#""hidden":0"#, r#""hidden":"0""#)
            ),
        ] {
            assert!(!schema_ok(bad.as_bytes()), "{bad}");
        }
    }

    #[test]
    fn rejected_schema_never_runs_the_session_query() {
        let view = print_schema().replace("table\"}", "view\"}");
        assert_eq!(scripted(&[&view, "echo 1"]), (None, 1));
        assert_eq!(scripted(&["exit 1", "echo 1"]), (None, 1));
        assert_eq!(scripted(&[&print_schema(), "echo 1"]), (Some(true), 2));
        assert_eq!(scripted(&[&print_schema(), "echo 0"]), (Some(false), 2));
        assert_eq!(scripted(&[&print_schema(), "echo -1"]), (None, 2));
    }

    #[test]
    fn slow_steps_are_killed_at_one_shared_deadline() {
        let started = std::time::Instant::now();
        assert_eq!(scripted(&["exec sleep 5", "echo 1"]), (None, 1));
        assert!(started.elapsed() < TIMEOUT * 2, "{:?}", started.elapsed());

        // Each step alone fits in TIMEOUT; together they must not get a second budget.
        let started = std::time::Instant::now();
        let slow_schema = format!("sleep 0.7; {}", print_schema());
        assert_eq!(scripted(&[&slow_schema, "exec sleep 5"]), (None, 2));
        let elapsed = started.elapsed();
        assert!(elapsed < TIMEOUT + TIMEOUT / 2, "{elapsed:?}");

        let quick_schema = format!("sleep 0.2; {}", print_schema());
        assert_eq!(scripted(&[&quick_schema, "echo 1"]), (Some(true), 2));
    }

    #[test]
    fn output_over_either_limit_is_unknown() {
        // Valid answers padded with whitespace that the parsers alone would accept.
        let schema = |pad: usize| format!("printf '%s%{pad}s\\n' '{SCHEMA_JSON}' ''");
        let fits = SCHEMA_LIMIT - SCHEMA_JSON.len() - 1;
        assert_eq!(scripted(&[&schema(fits), "echo 1"]), (Some(true), 2));
        assert_eq!(scripted(&[&schema(fits + 1), "echo 1"]), (None, 1));

        let answer = |width: usize| format!("printf '%{width}s\\n' 1");
        assert_eq!(
            scripted(&[&print_schema(), &answer(OUTPUT_LIMIT - 1)]),
            (Some(true), 2)
        );
        assert_eq!(
            scripted(&[&print_schema(), &answer(OUTPUT_LIMIT)]),
            (None, 2)
        );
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
            for component in PROFILE_DIRS {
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
    fn foreign_owner_is_rejected() {
        let home = Home::new();
        home.db(&cookie(".claude.ai", "sessionKey", FUTURE));
        assert!(cookie_db(&home.0, uid().wrapping_add(1)).is_err());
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
        for sql in [SCHEMA_SQL, SQL] {
            let sql = sql.to_ascii_lowercase();
            assert!(!sql.contains("value"));
            assert!(!sql.contains("encrypted"));
        }
    }
}
