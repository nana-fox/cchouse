use std::{
    ffi::CString,
    fs::{self, File},
    io,
    os::fd::AsRawFd,
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

use super::{
    super::{cgroup, share::open_dir},
    fs as safe,
    wire::Resources,
};

const CGROUP_ROOT: &str = "/sys/fs/cgroup";
const POLL: Duration = Duration::from_millis(10);
const CONTROLLERS: [&str; 3] = ["memory", "cpu", "pids"];
const LEAF_SWEEP: Duration = Duration::from_secs(2);
pub(super) const SWEEP: Duration = Duration::from_secs(3);

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum SweepState {
    Sweeping,
    Clean,
    Residual,
    Unknown,
}

impl SweepState {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Sweeping => "sweeping",
            Self::Clean => "clean",
            Self::Residual => "residual",
            Self::Unknown => "unknown",
        }
    }
}

pub(super) fn sweep(base: &Path) -> (SweepState, Option<PathBuf>) {
    let deadline = Instant::now() + SWEEP;
    let Ok(root) = cgroup::subgroup(base, "plugins") else {
        return (SweepState::Unknown, None);
    };
    let Ok(entries) = fs::read_dir(&root) else {
        return (SweepState::Unknown, None);
    };
    let mut residual = false;
    for entry in entries {
        if Instant::now() >= deadline {
            return (SweepState::Residual, None);
        }
        let Ok(entry) = entry else {
            return (SweepState::Unknown, None);
        };
        match entry.file_type() {
            Ok(kind) if kind.is_dir() => {
                let per_leaf = deadline.min(Instant::now() + LEAF_SWEEP);
                residual |= reap_old(&entry.path(), per_leaf).is_err();
            }
            Ok(_) => {}
            Err(_) => return (SweepState::Unknown, None),
        }
    }
    if residual {
        (SweepState::Residual, None)
    } else {
        (SweepState::Clean, Some(root))
    }
}

fn reap_old(leaf: &Path, deadline: Instant) -> io::Result<()> {
    if Instant::now() >= deadline {
        return Err(io::ErrorKind::TimedOut.into());
    }
    fs::write(leaf.join("cgroup.kill"), b"1")?;
    loop {
        if !is_populated(leaf)? && Instant::now() < deadline {
            return fs::remove_dir(leaf);
        }
        let time_left = deadline.saturating_duration_since(Instant::now());
        if time_left.is_zero() {
            return Err(io::ErrorKind::TimedOut.into());
        }
        std::thread::sleep(POLL.min(time_left));
    }
}

pub(super) fn enable(base: &Path, plugins: &Path) -> io::Result<()> {
    for dir in [base, plugins] {
        let path = dir.join("cgroup.subtree_control");
        fs::write(&path, b"+memory +cpu +pids")?;
        let actual = fs::read_to_string(path)?;
        if !CONTROLLERS
            .iter()
            .all(|wanted| actual.split_ascii_whitespace().any(|name| &name == wanted))
        {
            return Err(safe::invalid());
        }
    }
    Ok(())
}

pub(super) struct Group {
    pub dir: File,
    pub path: PathBuf,
    member_path: PathBuf,
}

impl Group {
    #[cfg(test)]
    pub fn test_group(current_membership: bool) -> Self {
        let path = PathBuf::from(CGROUP_ROOT);
        let membership = fs::read_to_string("/proc/self/cgroup").unwrap();
        let member_path = if current_membership {
            PathBuf::from(
                membership
                    .lines()
                    .find_map(|line| line.strip_prefix("0::"))
                    .unwrap(),
            )
        } else {
            PathBuf::from("/hello-http")
        };
        Self {
            dir: File::open(&path).unwrap(),
            path,
            member_path,
        }
    }

    pub fn create(root: &Path, name: &str) -> io::Result<Self> {
        let path = root.join(name);
        let member_path = Path::new("/").join(
            path.strip_prefix(CGROUP_ROOT)
                .map_err(|_| safe::invalid())?,
        );
        let parent = safe::open_absolute(root)?;
        fs::create_dir(safe::path(&parent).join(name))?;
        let dir = match open_dir(parent.as_raw_fd(), &CString::new(name)?) {
            Ok(dir) => dir.into(),
            Err(error) => {
                let _ = fs::remove_dir(&path);
                return Err(error);
            }
        };
        Ok(Self {
            dir,
            path,
            member_path,
        })
    }

    pub fn limits(&self, resources: &Resources) -> io::Result<()> {
        for (file, value) in [
            (
                "memory.max",
                (resources.memory_max_mib * 1024 * 1024).to_string(),
            ),
            (
                "cpu.max",
                format!("{} 100000", resources.cpu_max_pct * 1000),
            ),
            ("pids.max", resources.pids_max.to_string()),
        ] {
            let path = safe::path(&self.dir).join(file);
            fs::write(&path, &value)?;
            if fs::read_to_string(path)? != format!("{value}\n") {
                return Err(safe::invalid());
            }
        }
        Ok(())
    }

    pub fn contains(&self, pid: i32) -> bool {
        let Ok(text) = fs::read_to_string(format!("/proc/{pid}/cgroup")) else {
            return false;
        };
        text.lines().any(|line| {
            line.strip_prefix("0::")
                .is_some_and(|path| Path::new(path) == self.member_path)
        })
    }

    pub fn pids(&self) -> io::Result<Vec<i32>> {
        fs::read_to_string(safe::path(&self.dir).join("cgroup.procs"))?
            .lines()
            .map(|line| line.parse().map_err(io::Error::other))
            .collect()
    }

    pub fn kill(&self) -> io::Result<()> {
        fs::write(safe::path(&self.dir).join("cgroup.kill"), b"1")
    }

    pub fn term(&self) -> io::Result<()> {
        for pid in self.pids()? {
            let raw = unsafe { libc::syscall(libc::SYS_pidfd_open, pid, 0) };
            if let Ok(fd) = safe::owned(raw as libc::c_int)
                && self.contains(pid)
            {
                // A pidfd pins the target even if the pid has been reused by now.
                let _ = signal(fd.as_raw_fd(), libc::SIGTERM);
            }
        }
        Ok(())
    }

    pub async fn wait_empty(&self, deadline: tokio::time::Instant) -> io::Result<()> {
        let path = safe::path(&self.dir);
        loop {
            if !is_populated(&path)? && self.pids()?.is_empty() {
                return Ok(());
            }
            let time_left = deadline.saturating_duration_since(tokio::time::Instant::now());
            if time_left.is_zero() {
                return Err(io::ErrorKind::TimedOut.into());
            }
            tokio::time::sleep(POLL.min(time_left)).await;
        }
    }

    pub fn remove(&self) -> io::Result<()> {
        match fs::remove_dir(&self.path) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
            result => result,
        }
    }
}

fn is_populated(path: &Path) -> io::Result<bool> {
    let events = fs::read_to_string(path.join("cgroup.events"))?;
    match events
        .lines()
        .find_map(|line| line.strip_prefix("populated "))
    {
        Some("0") => Ok(false),
        Some("1") => Ok(true),
        _ => Err(safe::invalid()),
    }
}

pub(super) fn signal(fd: libc::c_int, signal: libc::c_int) -> io::Result<()> {
    let rc = unsafe {
        libc::syscall(
            libc::SYS_pidfd_send_signal,
            fd,
            signal,
            std::ptr::null::<libc::siginfo_t>(),
            0,
        )
    };
    safe::checked(rc as i32)
}

pub(super) fn alive(fd: libc::c_int) -> bool {
    let mut poll = libc::pollfd {
        fd,
        events: libc::POLLIN,
        revents: 0,
    };
    signal(fd, 0).is_ok() && unsafe { libc::poll(&mut poll, 1, 0) == 0 }
}

pub(super) fn pidfd_pid(fd: libc::c_int) -> Option<i32> {
    fs::read_to_string(format!("/proc/self/fdinfo/{fd}"))
        .ok()?
        .lines()
        .find_map(|line| line.strip_prefix("Pid:"))?
        .trim()
        .parse()
        .ok()
}

pub(super) fn ids(status: &str, uid: u32, gid: u32) -> bool {
    [("Uid:", uid), ("Gid:", gid)].iter().all(|(key, id)| {
        status
            .lines()
            .find_map(|line| line.strip_prefix(key))
            .is_some_and(|values| {
                let values = values.split_ascii_whitespace();
                values.clone().count() == 4
                    && values
                        .into_iter()
                        .all(|value| value.parse::<u32>() == Ok(*id))
            })
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::linux::state::tests::Scratch;

    #[test]
    fn sweep_leaves_residual_groups_in_place_at_the_total_deadline() {
        let root = Scratch::new("hello-http-sweep");
        let plugins = root.0.join("plugins");
        let leaves = [plugins.join("probe-1"), plugins.join("hello-http-2")];
        for leaf in &leaves {
            fs::create_dir_all(leaf).unwrap();
            fs::write(leaf.join("cgroup.events"), "populated 1\n").unwrap();
        }
        let started = Instant::now();
        assert_eq!(sweep(&root.0), (SweepState::Residual, None));
        let elapsed = started.elapsed();
        assert!(
            elapsed >= SWEEP && elapsed < SWEEP + Duration::from_secs(1),
            "{elapsed:?}"
        );
        for leaf in &leaves {
            assert_eq!(fs::read(leaf.join("cgroup.kill")).unwrap(), b"1");
            assert!(leaf.exists());
        }
    }
}
