//! Passive, read-only detection of a local claude.ai browser session.
//!
//! Only `host_key`, `name` and `expires_utc` are queried; cookie contents are never read.

use std::{
    fs, io,
    os::unix::{ffi::OsStrExt, fs::MetadataExt},
    path::{Path, PathBuf},
};

/// Constant query: never interpolate external input and never select cookie contents.
pub const SQL: &str = "SELECT EXISTS(SELECT 1 FROM cookies WHERE host_key IN ('.claude.ai','claude.ai') AND name='sessionKey' AND expires_utc > (CAST(strftime('%s','now') AS INTEGER)+11644473600)*1000000);";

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
pub fn sqlite_args(uri: &str) -> [&str; 7] {
    [
        "-init",
        "/dev/null",
        "-readonly",
        "-batch",
        "-noheader",
        uri,
        SQL,
    ]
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
            let output = Command::new("sqlite3")
                .args(sqlite_args(&uri))
                .stdin(Stdio::null())
                .stderr(Stdio::null())
                .output()
                .ok()?;
            if !output.status.success() {
                return None;
            }
            parse(&output.stdout)
        }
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
        let sql = SQL.to_ascii_lowercase();
        assert!(!sql.contains("value"));
        assert!(!sql.contains("encrypted"));
    }
}
