use std::path::Path;

pub const SINGLETON_ARTIFACTS: &[&str] = &[
    "SingletonLock",
    "SingletonSocket",
    "SingletonCookie",
    "RunningChromeVersion",
];

/// Managed Chromium policy written on normal boot to disable browser sign-in / DICE reconciliation.
pub const MANAGED_POLICY_CONTENT: &[u8] = b"{\"BrowserSignin\":0}\n";

/// Core `cch-chromium` flags used if `open_url` must cold-spawn Chromium when no live singleton
/// socket is available. Keeps `--password-store=basic` and telemetry/background-networking flags
/// consistent with `/usr/local/bin/cch-chromium`.
pub const CHROMIUM_FALLBACK_ARGS: &[&str] = &[
    "--no-first-run",
    "--no-default-browser-check",
    "--password-store=basic",
    "--disable-session-crashed-bubble",
    "--start-maximized",
    "--enable-smooth-scrolling",
    "--disable-background-networking",
    "--disable-component-update",
    "--disable-domain-reliability",
    "--disable-sync",
    "--metrics-recording-only",
    "--no-pings",
    "--disable-breakpad",
    "--disable-client-side-phishing-detection",
    "--disable-features=Translate,MediaRouter",
    "--lang=zh-CN",
];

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
    let Some(_argv0) = args.next() else {
        return false;
    };
    !args.any(|arg| arg == b"--type" || arg.starts_with(b"--type="))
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
        assert!(!is_chromium_main_cmdline(b""));
        assert!(!is_chromium_main_cmdline(b"\0\0"));
    }

    #[test]
    fn fallback_args_preserve_basic_password_store_and_hardening() {
        assert!(CHROMIUM_FALLBACK_ARGS.contains(&"--password-store=basic"));
        assert!(CHROMIUM_FALLBACK_ARGS.contains(&"--no-first-run"));
        assert!(CHROMIUM_FALLBACK_ARGS.contains(&"--disable-background-networking"));
        assert_eq!(MANAGED_POLICY_CONTENT, b"{\"BrowserSignin\":0}\n");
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
