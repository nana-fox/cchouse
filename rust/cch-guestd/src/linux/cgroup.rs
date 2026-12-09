//! Session-level cgroup v2 leaves under the cgroup systemd delegated to this service.
//!
//! A leaf holds every process a session starts, including ones that left the session's
//! process group with `setsid`, so `cgroup.kill` can reap the whole tree.

use std::{
    ffi::{CStr, CString, OsStr},
    fs::{self, DirBuilder, File, OpenOptions, Permissions},
    io::{self, Read, Write},
    os::{
        fd::{AsRawFd, FromRawFd, RawFd},
        unix::{
            ffi::OsStrExt,
            fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt},
            process::CommandExt,
        },
    },
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::atomic::{AtomicU64, Ordering},
    time::{Duration, Instant},
};

use super::share::open_dir;

const CGROUP2_ROOT: &str = "/sys/fs/cgroup";
const CGROUP2_SUPER_MAGIC: u64 = 0x6367_7270;
const SERVICE_CGROUP: &str = "/sys/fs/cgroup/system.slice/cch-guestd.service";
const DELEGATE_DROPIN: &str = "10-cch-delegate.conf";
const DELEGATE_CONFIG: &[u8] = b"[Service]\nDelegate=yes\n";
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
    #[cfg(test)]
    pub(crate) fn detect() -> Option<Self> {
        Self::layout().0
    }

    /// Session support and the candidate plugin subtree have independent admission checks.
    pub(crate) fn layout() -> (Option<Self>, Option<PathBuf>) {
        let Some(base) = delegated_root() else {
            return (None, None);
        };
        let sessions = (|| {
            Self { base: base.clone() }.sweep()?;
            let sessions = Self {
                base: subgroup(&base, "sessions")?,
            };
            sessions.sweep()?;
            sessions.self_test()?;
            Ok::<_, io::Error>(sessions)
        })()
        .ok();
        (sessions, Some(base))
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
}

fn delegated_root() -> Option<PathBuf> {
    let base = own_cgroup().ok()?;
    if !delegated(&base) {
        try_enable_service_delegation(&base);
        if !delegated(&base) {
            return None;
        }
    }
    let daemon = subgroup(&base, "daemon").ok()?;
    // Write our own PID before starting the session self-test or plugin work. When
    // testing inside a scope, moving only ourselves preserves unrelated processes.
    fs::write(daemon.join("cgroup.procs"), b"0").ok()?;
    Some(base)
}

pub(super) fn subgroup(parent: &Path, name: &str) -> io::Result<PathBuf> {
    let path = parent.join(name);
    match fs::create_dir(&path) {
        Ok(()) => {}
        Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
        Err(error) => return Err(error),
    }
    open_dir(libc::AT_FDCWD, &CString::new(path.as_os_str().as_bytes())?)?;
    Ok(path)
}

impl Cgroups {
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
    let staged = stage_service_dropin(
        Path::new("/etc/systemd/system/cch-guestd.service.d"),
        Path::new("/run/cch-guestd/delegate-attempted"),
    );
    if !matches!(staged, Ok(true)) || !systemctl(&["daemon-reload"], Duration::from_secs(5)) {
        return;
    }
    if delegated(base) {
        return;
    }

    // Delegate=yes takes effect on service start. GuestState::new has not opened a vsock
    // listener yet, so the first connection lands on the restarted daemon.
    if systemctl(
        &["--no-block", "restart", "cch-guestd.service"],
        Duration::from_secs(2),
    ) {
        std::thread::sleep(Duration::from_secs(2));
    }
    // Restart=always also covers a failed enqueue or a SIGTERM that has not arrived.
    // The marker makes the next invocation proceed even if delegation still failed.
    std::process::exit(75);
}

fn systemctl(args: &[&str], timeout: Duration) -> bool {
    let start = |bin: &str| {
        Command::new(bin)
            .args(args)
            .env_clear()
            .env(
                "PATH",
                "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
            )
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
    };
    let deadline = Instant::now() + timeout;
    let child = start("/bin/systemctl").or_else(|error| {
        if error.kind() == io::ErrorKind::NotFound {
            start("/usr/bin/systemctl")
        } else {
            Err(error)
        }
    });
    let Ok(mut child) = child else { return false };
    loop {
        match child.try_wait() {
            Ok(Some(status)) => return status.success(),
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
    false
}

fn stage_service_dropin(dropin_dir: &Path, attempt_marker: &Path) -> io::Result<bool> {
    let (marker_parent, marker_name) = parent_and_name(attempt_marker)?;
    let runtime_dir = create_upgrade_dir(marker_parent)?;
    match OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o644)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open(fd_path(&runtime_dir).join(marker_name))
    {
        Ok(marker) => marker.set_permissions(Permissions::from_mode(0o644))?,
        Err(error) if error.kind() == io::ErrorKind::AlreadyExists => return Ok(false),
        Err(error) => return Err(error),
    }

    let directory = create_upgrade_dir(dropin_dir)?;
    let dropin = fd_path(&directory).join(DELEGATE_DROPIN);
    match OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(&dropin)
    {
        Ok(file) => {
            let metadata = file.metadata()?;
            if !metadata.is_file()
                || metadata.uid() != unsafe { libc::geteuid() }
                || metadata.mode() & 0o022 != 0
            {
                return Err(io::Error::other("unsafe guestd delegation drop-in"));
            }
            let mut content = Vec::new();
            file.take((DELEGATE_CONFIG.len() + 1) as u64)
                .read_to_end(&mut content)?;
            if content == DELEGATE_CONFIG && metadata.mode() & 0o7777 == 0o644 {
                return Ok(true);
            }
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => (),
        Err(error) => return Err(error),
    }

    let template = dropin.with_file_name(".cch-delegate-XXXXXX");
    let mut template = CString::new(template.as_os_str().as_bytes())?.into_bytes_with_nul();
    // SAFETY: the template is writable, NUL-terminated and ends in six Xs.
    let fd = unsafe { libc::mkostemp(template.as_mut_ptr().cast(), libc::O_CLOEXEC) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: mkostemp returned a new descriptor and retained the NUL terminator.
    let mut file = unsafe { File::from_raw_fd(fd) };
    let name = CStr::from_bytes_with_nul(&template).expect("mkostemp path");
    let temporary = Path::new(OsStr::from_bytes(name.to_bytes()));
    let result = (|| {
        file.write_all(DELEGATE_CONFIG)?;
        file.set_permissions(Permissions::from_mode(0o644))?;
        file.sync_all()?;
        fs::rename(temporary, dropin)?;
        directory.sync_all()
    })();
    if result.is_err() {
        let _ = fs::remove_file(temporary);
    }
    result.map(|()| true)
}

fn parent_and_name(path: &Path) -> io::Result<(&Path, &OsStr)> {
    path.parent()
        .zip(path.file_name())
        .ok_or_else(|| io::Error::other("invalid guestd delegation path"))
}

fn fd_path(directory: &File) -> PathBuf {
    PathBuf::from(format!("/proc/self/fd/{}", directory.as_raw_fd()))
}

fn create_upgrade_dir(path: &Path) -> io::Result<File> {
    let (parent, name) = parent_and_name(path)?;
    let parent = open_upgrade_dir(parent)?;
    let path = fd_path(&parent).join(name);
    let created = match DirBuilder::new().mode(0o755).create(&path) {
        Ok(()) => true,
        Err(error) if error.kind() == io::ErrorKind::AlreadyExists => false,
        Err(error) => return Err(error),
    };
    let directory = open_upgrade_dir(&path)?;
    if created {
        directory.set_permissions(Permissions::from_mode(0o755))?;
        parent.sync_all()?;
    }
    Ok(directory)
}

fn open_upgrade_dir(path: &Path) -> io::Result<File> {
    let path = CString::new(path.as_os_str().as_bytes())?;
    let directory = File::from(open_dir(libc::AT_FDCWD, &path)?);
    let metadata = directory.metadata()?;
    // The upgrade caller is root. Comparing against the effective UID lets tests stage
    // a drop-in in scratch directories owned by an unprivileged user.
    if metadata.uid() != unsafe { libc::geteuid() } || metadata.mode() & 0o022 != 0 {
        return Err(io::Error::other("unsafe guestd delegation directory"));
    }
    Ok(directory)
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
    use super::super::state::tests::Scratch;
    use super::*;
    use std::os::unix::fs::symlink;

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
        let scope = Scratch::new("undelegated");
        let path = scope.0.join("cch-guestd.service");
        fs::create_dir(&path).unwrap();
        assert!(!delegated(&path));
        try_enable_service_delegation(&path);
        assert!(!delegated(&path));
    }

    #[test]
    fn stages_delegation_once_per_boot() {
        let scratch = Scratch::new("delegate");
        let dropin_dir = scratch.0.join("cch-guestd.service.d");
        let dropin = dropin_dir.join("10-cch-delegate.conf");
        let marker = scratch.0.join("cch-guestd/delegate-attempted");
        assert!(stage_service_dropin(&dropin_dir, &marker).unwrap());
        assert_eq!(fs::read(&dropin).unwrap(), b"[Service]\nDelegate=yes\n");
        for (path, mode) in [(&dropin_dir, 0o755), (&dropin, 0o644), (&marker, 0o644)] {
            assert_eq!(
                fs::metadata(path).unwrap().permissions().mode() & 0o777,
                mode
            );
        }
        assert_eq!(
            fs::metadata(marker.parent().unwrap())
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o755
        );
        let original_inode = fs::metadata(&dropin).unwrap().ino();
        assert!(!stage_service_dropin(&dropin_dir, &marker).unwrap());
        fs::remove_file(&marker).unwrap(); // Reboot clears /run, but not the drop-in.
        assert!(stage_service_dropin(&dropin_dir, &marker).unwrap());
        assert_eq!(fs::metadata(&dropin).unwrap().ino(), original_inode);
        assert!(!stage_service_dropin(&dropin_dir, &marker).unwrap());
    }

    #[test]
    fn refuses_symlinked_delegation_paths() {
        let scratch = Scratch::new("delegate-links");
        let target = scratch.0.join("target");
        let dropin_dir = scratch.0.join("cch-guestd.service.d");
        let marker = scratch.0.join("cch-guestd/delegate-attempted");
        fs::create_dir(&target).unwrap();
        symlink(&target, &dropin_dir).unwrap();
        assert!(stage_service_dropin(&dropin_dir, &marker).is_err());
        assert_eq!(fs::read_dir(&target).unwrap().count(), 0);
        assert!(!stage_service_dropin(&dropin_dir, &marker).unwrap());

        fs::remove_file(&marker).unwrap();
        fs::remove_file(&dropin_dir).unwrap();
        fs::create_dir(&dropin_dir).unwrap();
        let dropin = dropin_dir.join("10-cch-delegate.conf");
        let target = target.join("other.conf");
        fs::write(&target, b"unchanged").unwrap();
        symlink(&target, &dropin).unwrap();
        assert!(stage_service_dropin(&dropin_dir, &marker).is_err());
        assert!(fs::symlink_metadata(&dropin).unwrap().is_symlink());
        assert_eq!(fs::read(&target).unwrap(), b"unchanged");
        assert!(!stage_service_dropin(&dropin_dir, &marker).unwrap());

        fs::remove_file(&marker).unwrap();
        symlink(&target, &marker).unwrap();
        assert!(!stage_service_dropin(&dropin_dir, &marker).unwrap());
        assert_eq!(fs::read(&target).unwrap(), b"unchanged");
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
