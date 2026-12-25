use std::path::Path;
#[cfg(any(target_os = "linux", test))]
use std::{fs::OpenOptions, io::Read, os::unix::fs::OpenOptionsExt};

pub const SINGLETON_ARTIFACTS: &[&str] = &[
    "SingletonLock",
    "SingletonSocket",
    "SingletonCookie",
    "RunningChromeVersion",
];

/// Direct Chromium ELF path used instead of the Debian `/usr/bin/chromium` wrapper script.
pub const CHROMIUM_BINARY: &str = "/usr/lib/chromium/chromium";

/// Desktop entry name exported by Debian's `/usr/bin/chromium` wrapper so Chromium derives
/// `WM_CLASS=chromium/Chromium` rather than upstream's `chromium-browser/Chromium-browser`.
pub const CHROMIUM_DESKTOP_ID: &str = "chromium.desktop";

/// Wrapper path exported as `CHROME_WRAPPER` for Chromium relaunch / desktop shortcut consistency.
pub const CHROMIUM_WRAPPER_PATH: &str = "/usr/bin/chromium";

/// Debian Safe Browsing / Google API key definitions sourced without running other `/etc/chromium.d/*` hooks.
pub const CHROMIUM_APIKEYS_PATH: &str = "/etc/chromium.d/apikeys";

#[cfg(any(target_os = "linux", test))]
const MAX_APIKEYS_FILE_BYTES: u64 = 16 * 1024;
const ALLOWED_APIKEY_VARS: &[&str] = &[
    "GOOGLE_API_KEY",
    "GOOGLE_DEFAULT_CLIENT_ID",
    "GOOGLE_DEFAULT_CLIENT_SECRET",
];

/// Curated 10-key managed Chromium policy atomically kept in sync on normal boot.
/// Preserves component updates (CRLSet) and WebRTC UDP, disables DICE sign-in reconciliation,
/// allows third-party cookies for isolated per-account profiles, and fixes language preference to en-US/en.
pub const MANAGED_POLICY_CONTENT: &[u8] = concat!(
    "{\n",
    "  \"BackgroundModeEnabled\": false,\n",
    "  \"BlockThirdPartyCookies\": false,\n",
    "  \"BrowserSignin\": 0,\n",
    "  \"ForcedLanguages\": [\"en-US\", \"en\"],\n",
    "  \"GenAILocalFoundationalModelSettings\": 1,\n",
    "  \"MetricsReportingEnabled\": false,\n",
    "  \"NetworkPredictionOptions\": 2,\n",
    "  \"SyncDisabled\": true,\n",
    "  \"TranslateEnabled\": false,\n",
    "  \"UrlKeyedAnonymizedDataCollectionEnabled\": false\n",
    "}\n",
)
.as_bytes();

/// Core `cch-chromium` flags used if `open_url` must cold-spawn Chromium when no live singleton
/// socket is available. Kept strictly identical to `/usr/local/bin/cch-chromium` by unit test; the
/// wrapper alone decides between `about:blank` and session restore.
pub const CHROMIUM_FALLBACK_ARGS: &[&str] = &[
    "--no-first-run",
    "--no-default-browser-check",
    "--password-store=basic",
    "--disable-session-crashed-bubble",
    "--start-maximized",
    "--enable-smooth-scrolling",
    "--disable-domain-reliability",
    "--disable-sync",
    "--metrics-recording-only",
    "--no-pings",
    "--disable-breakpad",
    "--disable-client-side-phishing-detection",
    "--disable-features=Translate,MediaRouter",
];

/// Parses allowlisted Safe Browsing API key assignments from `/etc/chromium.d/apikeys` without
/// invoking a shell. Unrecognized variables, comments, and malformed lines are ignored.
pub fn parse_chromium_apikeys(contents: &str) -> Vec<(&'static str, String)> {
    let mut entries: Vec<(&'static str, String)> = Vec::new();
    for raw_line in contents.lines() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let body = line
            .strip_prefix("export")
            .filter(|rest| rest.starts_with(char::is_whitespace))
            .map(str::trim_start)
            .unwrap_or(line);
        let Some((raw_key, raw_val)) = body.split_once('=') else {
            continue;
        };
        let key_name = raw_key.trim();
        let Some(&allowed_key) = ALLOWED_APIKEY_VARS.iter().find(|&&k| k == key_name) else {
            continue;
        };
        let trimmed = raw_val.trim();
        let value = if trimmed.len() >= 2
            && ((trimmed.starts_with('"') && trimmed.ends_with('"'))
                || (trimmed.starts_with('\'') && trimmed.ends_with('\'')))
        {
            &trimmed[1..trimmed.len() - 1]
        } else {
            trimmed.split_whitespace().next().unwrap_or("")
        };
        if value.is_empty() || value.contains('\0') {
            continue;
        }
        if let Some(existing) = entries.iter_mut().find(|(k, _)| *k == allowed_key) {
            existing.1 = value.to_owned();
        } else {
            entries.push((allowed_key, value.to_owned()));
        }
    }
    entries
}

/// Best-effort read of allowlisted API key env vars from `path` (bounded, symlink-safe).
#[cfg(any(target_os = "linux", test))]
pub fn load_chromium_apikeys(path: &Path) -> Vec<(&'static str, String)> {
    let Ok(file) = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
    else {
        return Vec::new();
    };
    let Ok(meta) = file.metadata() else {
        return Vec::new();
    };
    if !meta.is_file() || meta.len() > MAX_APIKEYS_FILE_BYTES {
        return Vec::new();
    }
    let mut contents = String::new();
    if file
        .take(MAX_APIKEYS_FILE_BYTES + 1)
        .read_to_string(&mut contents)
        .is_err()
    {
        return Vec::new();
    }
    if contents.len() as u64 > MAX_APIKEYS_FILE_BYTES {
        return Vec::new();
    }
    parse_chromium_apikeys(&contents)
}

pub fn is_wrapper_cmdline(raw: &[u8]) -> bool {
    let mut parts: Vec<&[u8]> = raw.split(|&b| b == 0).collect();
    while parts.last().is_some_and(|p| p.is_empty()) {
        parts.pop();
    }
    parts.len() >= 2
        && (parts[0] == b"/bin/sh" || parts[0] == b"sh")
        && parts[1] == b"/usr/local/bin/cch-chromium"
}

/// Returns true when a Chromium `/proc/<pid>/cmdline` belongs to the browser main process rather
/// than a helper child (`--type=utility`, `--type=gpu-process`, `--type=renderer`, `--type=zygote`,
/// etc.). Child helpers use default `SIGTERM` handling and must be torn down by the browser process
/// so `NetworkService` flushes `Cookies` and `Login Data` cleanly.
pub fn is_chromium_main_cmdline(raw: &[u8]) -> bool {
    let mut args = raw.split(|&b| b == 0).filter(|arg| !arg.is_empty());
    let Some(title) = args.next() else {
        return false;
    };
    let is_type = |arg: &[u8]| arg == b"--type" || arg.starts_with(b"--type=");
    // Chromium can overwrite argv with a single space-separated process title.
    // Never split an individual argument in the normal NUL-separated form.
    if let Some(first) = args.next() {
        return !is_type(first) && !args.any(is_type);
    }
    !title.split(u8::is_ascii_whitespace).skip(1).any(is_type)
}

pub fn is_chromium_exe(path: &Path) -> bool {
    let text = path.to_string_lossy();
    text == "/usr/lib/chromium/chromium" || text == "/usr/lib/chromium/chromium (deleted)"
}

pub fn parse_status_real_uid(status: &str) -> Option<u32> {
    for line in status.lines() {
        if let Some(rest) = line.strip_prefix("Uid:") {
            return rest.split_whitespace().next()?.parse::<u32>().ok();
        }
    }
    None
}

pub fn parse_chromium_major(dpkg_version: &str) -> Option<u32> {
    let trimmed = dpkg_version.trim();
    if trimmed.is_empty() {
        return None;
    }
    let without_epoch = match trimmed.split_once(':') {
        Some((epoch, rest)) => {
            if epoch.is_empty() || !epoch.bytes().all(|b| b.is_ascii_digit()) {
                return None;
            }
            rest
        }
        None => trimmed,
    };
    let (major_str, _) = without_epoch.split_once('.')?;
    if major_str.is_empty() || !major_str.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let major = major_str.parse::<u32>().ok()?;
    (major > 0).then_some(major)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn matches_cch_chromium_wrapper_cmdline() {
        assert!(is_wrapper_cmdline(b"/bin/sh\0/usr/local/bin/cch-chromium\0"));
        assert!(is_wrapper_cmdline(b"sh\0/usr/local/bin/cch-chromium"));
        assert!(is_wrapper_cmdline(
            b"/bin/sh\0/usr/local/bin/cch-chromium\0--flag\0"
        ));
        assert!(!is_wrapper_cmdline(b"/bin/sh\0"));
        assert!(!is_wrapper_cmdline(b"/bin/bash\0/usr/local/bin/cch-chromium\0"));
        assert!(!is_wrapper_cmdline(b"/bin/sh\0/usr/bin/chromium\0"));
        assert!(!is_wrapper_cmdline(b""));
    }

    #[test]
    fn matches_chromium_executable_including_deleted() {
        assert!(is_chromium_exe(Path::new("/usr/lib/chromium/chromium")));
        assert!(is_chromium_exe(Path::new(
            "/usr/lib/chromium/chromium (deleted)"
        )));
        assert!(!is_chromium_exe(Path::new("/usr/bin/chromium")));
        assert!(!is_chromium_exe(Path::new("/usr/lib/chromium/chrome_crashpad_handler")));
    }

    #[test]
    fn distinguishes_chromium_main_process_from_helpers() {
        assert!(is_chromium_main_cmdline(
            b"/usr/lib/chromium/chromium\0--no-first-run\0--password-store=basic\0about:blank\0"
        ));
        assert!(is_chromium_main_cmdline(b"/usr/lib/chromium/chromium\0"));
        assert!(is_chromium_main_cmdline(
            b"/usr/lib/chromium/chromium\0https://example.com/?x=--type=utility\0"
        ));
        assert!(!is_chromium_main_cmdline(
            b"/usr/lib/chromium/chromium\0--type=utility\0--utility-sub-type=network.mojom.NetworkService\0"
        ));
        assert!(!is_chromium_main_cmdline(
            b"/usr/lib/chromium/chromium\0--type=gpu-process\0--crashpad-handler-pid=42\0"
        ));
        assert!(!is_chromium_main_cmdline(
            b"/usr/lib/chromium/chromium\0--type=renderer\0"
        ));
        assert!(!is_chromium_main_cmdline(
            b"/usr/lib/chromium/chromium\0--type=zygote\0"
        ));
        assert!(!is_chromium_main_cmdline(
            b"/usr/lib/chromium/chromium\0--type\0utility\0"
        ));
        // Linux Chromium rewrites argv into one process title, with only the final NUL left.
        assert!(!is_chromium_main_cmdline(
            b"/usr/lib/chromium/chromium --type=utility --utility-sub-type=network.mojom.NetworkService\0"
        ));
        assert!(!is_chromium_main_cmdline(b"chromium --type renderer\0"));
        assert!(is_chromium_main_cmdline(b"chromium --no-first-run https://example.org/?x=--type=utility\0"));
        assert!(is_chromium_main_cmdline(b"chromium\0--title=a --type=utility\0"));
        assert!(!is_chromium_main_cmdline(b""));
        assert!(!is_chromium_main_cmdline(b"\0\0"));
    }

    #[test]
    fn fallback_args_match_shipped_cch_chromium_script_exactly() {
        let repo_root = Path::new(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap();
        let script = std::fs::read_to_string(repo_root.join("rust/cch-guestd/src/linux/cch-chromium"))
            .expect("read rust/cch-guestd/src/linux/cch-chromium");

        // Must export Debian desktop identity (preserving WM_CLASS=chromium/Chromium), source only
        // /etc/chromium.d/apikeys, and never override TMPDIR or execute /usr/bin/chromium.
        assert!(script.contains(&format!("export CHROME_DESKTOP={CHROMIUM_DESKTOP_ID}")));
        assert!(script.contains(&format!("export CHROME_WRAPPER={CHROMIUM_WRAPPER_PATH}")));
        assert!(script.contains(CHROMIUM_APIKEYS_PATH));
        assert!(!script.contains("TMPDIR"));

        // Reconstruct logical shell lines by joining trailing backslashes.
        let mut logical_lines = Vec::new();
        let mut current = String::new();
        for raw_line in script.lines() {
            let trimmed = raw_line.trim();
            if trimmed.is_empty() || trimmed.starts_with('#') {
                continue;
            }
            if let Some(prefix) = trimmed.strip_suffix('\\') {
                current.push_str(prefix);
                current.push(' ');
            } else {
                current.push_str(trimmed);
                logical_lines.push(std::mem::take(&mut current));
            }
        }
        assert!(
            !logical_lines
                .iter()
                .any(|line| line.starts_with(CHROMIUM_WRAPPER_PATH)),
            "cch-chromium must not execute {CHROMIUM_WRAPPER_PATH}"
        );
        let launch_line = logical_lines
            .iter()
            .find(|line| line.split_whitespace().next() == Some(CHROMIUM_BINARY))
            .expect("cch-chromium must invoke CHROMIUM_BINARY directly");
        let tokens: Vec<&str> = launch_line.split_whitespace().collect();
        assert_eq!(tokens[0], CHROMIUM_BINARY);
        // The wrapper appends `about:blank` or `--restore-last-session` (#543); cold spawns append the URL.
        assert_eq!(tokens.last().copied(), Some("\"$@\""));
        let script_flags = &tokens[1..tokens.len() - 1];
        assert_eq!(
            script_flags, CHROMIUM_FALLBACK_ARGS,
            "CHROMIUM_FALLBACK_ARGS drifted from rust/cch-guestd/src/linux/cch-chromium"
        );
        assert!(script.contains("set -- about:blank"));
        assert!(script.contains("set -- --restore-last-session"));
        assert!(script.contains("\"exit_type\": *\"SessionEnded\""));
        assert!(!CHROMIUM_FALLBACK_ARGS.contains(&"--restore-last-session"));

        // Required invariants & forbidden flags (shm, background networking, component update, lang, WebGL/SwiftShader).
        assert!(CHROMIUM_FALLBACK_ARGS.contains(&"--password-store=basic"));
        assert!(CHROMIUM_FALLBACK_ARGS.contains(&"--no-first-run"));
        for forbidden in [
            "--disable-dev-shm-usage",
            "--disable-background-networking",
            "--disable-component-update",
            "--lang=zh-CN",
            "--enable-unsafe-swiftshader",
            "--disable-gpu-rasterization",
        ] {
            assert!(
                !CHROMIUM_FALLBACK_ARGS.contains(&forbidden),
                "forbidden flag {forbidden} found in CHROMIUM_FALLBACK_ARGS"
            );
            assert!(
                !script.contains(forbidden),
                "forbidden flag {forbidden} found in cch-chromium"
            );
        }
        assert!(
            !CHROMIUM_FALLBACK_ARGS
                .iter()
                .any(|arg| arg.starts_with("--use-gl") || arg.starts_with("--use-angle"))
        );
    }

    #[test]
    fn managed_policy_contains_exact_curated_ten_keys() {
        let parsed: serde_json::Value =
            serde_json::from_slice(MANAGED_POLICY_CONTENT).expect("valid policy JSON");
        let obj = parsed.as_object().expect("policy must be JSON object");
        assert_eq!(obj.len(), 10);
        assert_eq!(obj["BrowserSignin"], serde_json::json!(0));
        assert_eq!(obj["BlockThirdPartyCookies"], serde_json::json!(false));
        assert_eq!(obj["ForcedLanguages"], serde_json::json!(["en-US", "en"]));
        assert_eq!(obj["SyncDisabled"], serde_json::json!(true));
        assert_eq!(obj["MetricsReportingEnabled"], serde_json::json!(false));
        assert_eq!(
            obj["UrlKeyedAnonymizedDataCollectionEnabled"],
            serde_json::json!(false)
        );
        assert_eq!(obj["TranslateEnabled"], serde_json::json!(false));
        assert_eq!(obj["BackgroundModeEnabled"], serde_json::json!(false));
        assert_eq!(
            obj["GenAILocalFoundationalModelSettings"],
            serde_json::json!(1)
        );
        assert_eq!(obj["NetworkPredictionOptions"], serde_json::json!(2));

        for forbidden in [
            "ComponentUpdatesEnabled",
            "WebRtcIPHandling",
            "WebRtcIPHandlingPolicy",
            "PopupsAllowedForUrls",
            "CloudReportingEnabled",
            "PromotionsEnabled",
            "EnableMediaRouter",
        ] {
            assert!(
                !obj.contains_key(forbidden),
                "unexpected managed policy key {forbidden}"
            );
        }
        assert!(MANAGED_POLICY_CONTENT.ends_with(b"\n"));
    }

    #[test]
    fn parses_allowlisted_chromium_apikeys_safely() {
        let sample = "\
# Debian Chromium API keys
export GOOGLE_API_KEY=\"key-123\"
export GOOGLE_DEFAULT_CLIENT_ID='client-id.apps.googleusercontent.com'
GOOGLE_DEFAULT_CLIENT_SECRET=secret-456
export CHROMIUM_FLAGS=\"--disable-dev-shm-usage\"
export UNRELATED=ignored
";
        let parsed = parse_chromium_apikeys(sample);
        assert_eq!(
            parsed,
            vec![
                ("GOOGLE_API_KEY", "key-123".to_owned()),
                (
                    "GOOGLE_DEFAULT_CLIENT_ID",
                    "client-id.apps.googleusercontent.com".to_owned()
                ),
                ("GOOGLE_DEFAULT_CLIENT_SECRET", "secret-456".to_owned()),
            ]
        );
    }

    #[test]
    fn parses_real_uid_from_proc_status() {
        let sample = "Name:\tchromium\nUmask:\t0022\nState:\tS (sleeping)\nTgid:\t1234\nPid:\t1234\nUid:\t1000\t1000\t1000\t1000\nGid:\t1000\t1000\t1000\t1000\n";
        assert_eq!(parse_status_real_uid(sample), Some(1000));
        assert_eq!(parse_status_real_uid("Uid:\t0\t1000\t1000\t1000\n"), Some(0));
        assert_eq!(parse_status_real_uid("Name:\tchromium\n"), None);
        assert_eq!(parse_status_real_uid("Uid:\tabc\t0\t0\t0\n"), None);
    }

    #[test]
    fn parses_debian_chromium_major_version() {
        assert_eq!(parse_chromium_major("131.0.6778.204-1~deb13u1\n"), Some(131));
        assert_eq!(parse_chromium_major("1:156.0.8078.114-1~deb13u1"), Some(156));
        assert_eq!(parse_chromium_major(""), None);
        assert_eq!(parse_chromium_major("0.1.2"), None);
        assert_eq!(parse_chromium_major(":131.0"), None);
        assert_eq!(parse_chromium_major("131"), None);
        assert_eq!(parse_chromium_major("foo.1.2"), None);
    }
}
