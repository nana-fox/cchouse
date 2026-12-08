//! Session-level cgroup v2 leaves under the cgroup systemd delegated to this service.
//!
//! A leaf holds every process a session starts, including ones that left the session's
//! process group with `setsid`, so `cgroup.kill` can reap the whole tree.

use std::{
    ffi::CString,
    fs::{self, File, OpenOptions},
    io,
    os::{
        fd::{AsRawFd, RawFd},
        unix::{ffi::OsStrExt, process::CommandExt},
    },
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::atomic::{AtomicU64, Ordering},
    time::{Duration, Instant},
};

const CGROUP2_ROOT: &str = "/sys/fs/cgroup";
const CGROUP2_SUPER_MAGIC: u64 = 0x6367_7270;
const SERVICE_CGROUP: &str = "/sys/fs/cgroup/system.slice/cch-guestd.service";
const DELEGATION_WAIT: Duration = Duration::from_secs(2);
const LEAF_PREFIX: &str = "cch-session-";
/// How long a killed leaf may take to empty before cleanup gives up on removing it.
const EMPTY_WAIT: Duration = Duration::from_secs(2);
const POLL: Duration = Duration::from_millis(10);

#[derive(Clone)]
pub(crate) struct Cgroups {
    base: PathBuf,
}

impl Cgroups {
    /// Manages session leaves only when systemd delegated this process's cgroup and a probe
    /// leaf can be created, joined, killed, and removed. Leftover leaves are reaped first.
    pub(crate) fn detect() -> Option<Self> {
        let base = own_cgroup().ok()?;
        if !delegated(&base) {
            try_enable_service_delegation(&base);
            if !delegated(&base) {
                return None;
            }
        }
        let cgroups = Self { base };
        cgroups.sweep().ok()?;
        cgroups.self_test().ok()?;
        Some(cgroups)
    }

    /// Creates a new, empty leaf and opens its `cgroup.procs` for a child to join.
    pub(crate) fn create_leaf(&self) -> io::Result<Leaf> {
        static NEXT_LEAF: AtomicU64 = AtomicU64::new(0);
        let name = format!(
            "{LEAF_PREFIX}{}-{}",
            std::process::id(),
            NEXT_LEAF.fetch_add(1, Ordering::Relaxed)
        );
        let path = self.base.join(name);
        fs::create_dir(&path)?;
        // std opens with O_CLOEXEC, so the descriptor never reaches the session's program.
        match OpenOptions::new()
            .write(true)
            .open(path.join("cgroup.procs"))
        {
            Ok(procs) => Ok(Leaf {
                path,
                procs: Some(procs),
                settled: false,
            }),
            Err(error) => {
                let _ = fs::remove_dir(&path);
                Err(error)
            }
        }
    }

    fn sweep(&self) -> io::Result<()> {
        for entry in fs::read_dir(&self.base)? {
            let entry = entry?;
            let is_leaf = entry
                .file_name()
                .as_bytes()
                .starts_with(LEAF_PREFIX.as_bytes())
                && entry.file_type()?.is_dir();
            if is_leaf {
                Leaf {
                    path: entry.path(),
                    procs: None,
                    settled: false,
                }
                .reap_blocking()?;
            }
        }
        Ok(())
    }

    fn self_test(&self) -> io::Result<()> {
        let leaf = self.create_leaf()?;
        let mut command = Command::new("/bin/sleep");
        command
            .arg("30")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        let procs = leaf.procs_fd().expect("a new leaf has cgroup.procs open");
        // SAFETY: the callback only calls async-signal-safe write(2).
        unsafe { command.pre_exec(move || join(procs)) };
        let mut child = match command.spawn() {
            Ok(child) => child,
            Err(error) => {
                let _ = leaf.reap_blocking();
                return Err(error);
            }
        };
        let joined = fs::read_to_string(leaf.path.join("cgroup.procs"))
            .map(|pids| pids.lines().any(|pid| pid == child.id().to_string()))
            .unwrap_or(false);
        let killed = joined && leaf.kill().is_ok();
        if !killed {
            let _ = child.kill();
        }
        let _ = child.wait();
        let reaped = leaf.reap_blocking();
        if !killed {
            return Err(io::Error::other("cgroup leaf self-test failed"));
        }
        reaped
    }
}

fn try_enable_service_delegation(base: &Path) {
    // Older cloned images lack Delegate=yes. Only upgrade our own system unit.
    if base != Path::new(SERVICE_CGROUP) || unsafe { libc::geteuid() } != 0 {
        return;
    }
    let start = |bin: &str| {
        Command::new(bin)
            .args(["set-property", "cch-guestd.service", "Delegate=yes"])
            .env_clear()
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
    };
    let deadline = Instant::now() + DELEGATION_WAIT;
    let child = start("/bin/systemctl").or_else(|error| {
        if error.kind() == io::ErrorKind::NotFound {
            start("/usr/bin/systemctl")
        } else {
            Err(error)
        }
    });
    let Ok(mut child) = child else { return };
    loop {
        match child.try_wait() {
            Ok(Some(_)) => return,
            Ok(None) => (),
            Err(_) => break,
        }
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            break;
        }
        std::thread::sleep(POLL.min(remaining));
    }
    // Kill and reap a child that timed out or could not be polled.
    let _ = child.kill();
    let _ = child.wait();
}

/// Moves the calling (forked, pre-exec) process into the leaf. Async-signal-safe.
pub(crate) fn join(procs: RawFd) -> io::Result<()> {
    // SAFETY: the buffer is a static one-byte string; "0" names the writing process.
    if unsafe { libc::write(procs, b"0".as_ptr().cast(), 1) } != 1 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

pub(crate) struct Leaf {
    path: PathBuf,
    procs: Option<File>,
    /// Set once a reap took over, so `Drop` does not repeat it.
    settled: bool,
}

impl Drop for Leaf {
    fn drop(&mut self) {
        if !self.settled {
            // Last resort when no reap ran: kill now; a leaf that is still busy is swept on
            // the next guestd start.
            let _ = self.kill();
            let _ = fs::remove_dir(&self.path);
        }
    }
}

impl Leaf {
    pub(crate) fn procs_fd(&self) -> Option<RawFd> {
        self.procs.as_ref().map(AsRawFd::as_raw_fd)
    }

    /// SIGKILLs every process in the leaf and its descendants.
    pub(crate) fn kill(&self) -> io::Result<()> {
        fs::write(self.path.join("cgroup.kill"), b"1")
    }

    fn populated(&self) -> io::Result<bool> {
        let events = fs::read_to_string(self.path.join("cgroup.events"))?;
        events
            .lines()
            .find_map(|line| line.strip_prefix("populated "))
            .map(|value| value.trim() != "0")
            .ok_or_else(|| io::Error::other("cgroup.events lacks populated"))
    }

    fn try_remove(&self) -> io::Result<bool> {
        match fs::remove_dir(&self.path) {
            Ok(()) => Ok(true),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(true),
            Err(error) if error.raw_os_error() == Some(libc::EBUSY) => Ok(false),
            Err(error) => Err(error),
        }
    }

    /// Kills the leaf, waits a bounded time for it to empty, and removes it.
    pub(crate) async fn reap(mut self) -> io::Result<()> {
        self.procs = None;
        let deadline = tokio::time::Instant::now() + EMPTY_WAIT;
        let _ = self.kill();
        loop {
            if !self.populated().unwrap_or(false) && self.try_remove()? {
                self.settled = true;
                return Ok(());
            }
            if tokio::time::Instant::now() >= deadline {
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "session cgroup did not empty",
                ));
            }
            tokio::time::sleep(POLL).await;
        }
    }

    pub(super) fn reap_blocking(mut self) -> io::Result<()> {
        self.procs = None;
        let deadline = Instant::now() + EMPTY_WAIT;
        let _ = self.kill();
        loop {
            if !self.populated().unwrap_or(false) && self.try_remove()? {
                self.settled = true;
                return Ok(());
            }
            if Instant::now() >= deadline {
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "session cgroup did not empty",
                ));
            }
            std::thread::sleep(POLL);
        }
    }

    #[cfg(test)]
    pub(crate) fn path(&self) -> &Path {
        &self.path
    }
}

/// The cgroup v2 directory of this process, never the root cgroup.
fn own_cgroup() -> io::Result<PathBuf> {
    let root = CString::new(CGROUP2_ROOT).expect("constant path");
    // SAFETY: zero is a valid initial value for this kernel output struct.
    let mut stat: libc::statfs = unsafe { std::mem::zeroed() };
    // SAFETY: root is NUL-terminated and stat is writable.
    if unsafe { libc::statfs(root.as_ptr(), &mut stat) } != 0 {
        return Err(io::Error::last_os_error());
    }
    #[allow(clippy::unnecessary_cast)]
    if stat.f_type as u64 != CGROUP2_SUPER_MAGIC {
        return Err(io::Error::other("cgroup v2 is not mounted"));
    }
    let text = fs::read_to_string("/proc/self/cgroup")?;
    let relative =
        unified_path(&text).ok_or_else(|| io::Error::other("no delegable cgroup v2 path"))?;
    Ok(Path::new(CGROUP2_ROOT).join(relative))
}

/// The unified-hierarchy path from `/proc/self/cgroup`, relative to the cgroup2 root.
fn unified_path(text: &str) -> Option<&str> {
    text.lines()
        .find_map(|line| line.strip_prefix("0::/"))
        .filter(|path| {
            !path.is_empty()
                && path
                    .split('/')
                    .all(|part| !part.is_empty() && part != "." && part != "..")
        })
}

/// systemd marks a cgroup it delegated with the `trusted.delegate` (system manager) or
/// `user.delegate` (user manager) extended attribute.
fn delegated(path: &Path) -> bool {
    let attributes: &[&std::ffi::CStr] = if path == Path::new(SERVICE_CGROUP) {
        &[c"trusted.delegate"]
    } else {
        &[c"trusted.delegate", c"user.delegate"]
    };
    let Ok(path) = CString::new(path.as_os_str().as_bytes()) else {
        return false;
    };
    attributes.iter().any(|name| {
        let mut value = [0u8; 8];
        // SAFETY: both strings are NUL-terminated and value is writable for its length.
        let len = unsafe {
            libc::getxattr(
                path.as_ptr(),
                name.as_ptr(),
                value.as_mut_ptr().cast(),
                value.len(),
            )
        };
        len == 1 && value[0] == b'1'
    })
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    /// Delegated-cgroup tests run only where CI starts the test binary in a delegated scope
    /// (`systemd-run --scope -p Delegate=yes`), with `CCH_TEST_DELEGATED_CGROUP=1`.
    pub(crate) fn delegated_scope() -> Option<Cgroups> {
        static CGROUPS: std::sync::OnceLock<Cgroups> = std::sync::OnceLock::new();
        std::env::var_os("CCH_TEST_DELEGATED_CGROUP")?;
        // Sweep stale leaves once, before either delegated test starts creating its own.
        Some(
            CGROUPS
                .get_or_init(|| {
                    Cgroups::detect().expect("the test scope must be a usable delegated cgroup")
                })
                .clone(),
        )
    }

    /// Whether a process has exited (a zombie awaiting a reaper counts as gone).
    pub(crate) fn gone(pid: i32) -> bool {
        let deadline = Instant::now() + Duration::from_secs(2);
        loop {
            let state = fs::read_to_string(format!("/proc/{pid}/stat"))
                .ok()
                .and_then(|stat| {
                    stat.rsplit_once(") ")
                        .and_then(|(_, rest)| rest.chars().next())
                });
            if !matches!(state, Some(state) if state != 'Z' && state != 'X') {
                return true;
            }
            if Instant::now() >= deadline {
                return false;
            }
            std::thread::sleep(POLL);
        }
    }

    #[test]
    fn only_a_non_root_unified_cgroup_is_managed() {
        assert_eq!(
            unified_path("12:pids:/x\n0::/system.slice/cch-guestd.service\n"),
            Some("system.slice/cch-guestd.service")
        );
        for text in [
            "0::/\n",
            "1:name=systemd:/a\n",
            "0::/a/../b\n",
            "0::/a//b\n",
            "",
        ] {
            assert_eq!(unified_path(text), None, "{text}");
        }
        assert!(!delegated(Path::new("/nonexistent/cgroup")));
    }

    #[test]
    fn delegation_upgrade_leaves_other_scopes_undelegated() {
        let scope = super::super::state::tests::Scratch::new("undelegated");
        let path = scope.0.join("cch-guestd.service");
        fs::create_dir(&path).unwrap();
        assert!(!delegated(&path));
        try_enable_service_delegation(&path);
        assert!(!delegated(&path));
    }

    #[test]
    fn delegated_leaf_kills_detached_descendants_and_is_removed() {
        let Some(cgroups) = delegated_scope() else {
            return;
        };
        let leaf = cgroups.create_leaf().unwrap();
        let path = leaf.path().to_path_buf();
        let procs = leaf.procs_fd().unwrap();
        let mut command = Command::new("/bin/sh");
        command
            .args(["-c", "setsid sleep 60 </dev/null >/dev/null 2>&1 & echo $!"])
            .stdout(Stdio::piped());
        // SAFETY: the callback only calls async-signal-safe write(2).
        unsafe { command.pre_exec(move || join(procs)) };
        let output = command.output().unwrap();
        let pid: i32 = String::from_utf8(output.stdout)
            .unwrap()
            .trim()
            .parse()
            .unwrap();
        assert!(leaf.populated().unwrap());
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(leaf.reap())
            .unwrap();
        assert!(!path.exists());
        assert!(gone(pid));
    }
}
