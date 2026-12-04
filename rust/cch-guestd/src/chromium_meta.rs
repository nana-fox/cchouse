use std::path::Path;

pub const SINGLETON_ARTIFACTS: &[&str] = &[
    "SingletonLock",
    "SingletonSocket",
    "SingletonCookie",
    "RunningChromeVersion",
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
