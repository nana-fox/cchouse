#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cgroup_checks_require_exact_path_components() {
        let parent = slice(1000);
        let unit = parent.join("cch-desktop-test.service");
        assert!(under(&parent.join("cch-desktop-test.service/code"), &unit));
        assert!(!under(
            &parent.join("cch-desktop-test.service-elsewhere"),
            &unit
        ));
        assert!(!under(
            &parent.join("cch-desktop-test.service/../other.service"),
            &unit
        ));
        assert_eq!(
            unified("0::/init.scope\n").unwrap(),
            Path::new("/init.scope")
        );
        assert!(unified("0::/init.scope\n0::/\n").is_err());
    }

    #[test]
    fn proc_stat_distinguishes_exited_and_kernel_tasks() {
        assert!(
            can_have_exe("18 (kworker+ weird)) I 2 0 0 0 -1 2097152").is_ok_and(|value| !value)
        );
        assert!(can_have_exe("18 (done) Z 2 0 0 0 -1 0").is_ok_and(|value| !value));
        assert!(can_have_exe("18 (worker) S 2 0 0 0 -1 0").is_ok_and(|value| value));
        assert!(can_have_exe("18 (truncated) S").is_err());
    }

    #[test]
    fn scan_preserves_the_identity_of_a_deleted_executable() {
        if unsafe { libc::geteuid() } != 0 {
            return;
        }
        let scratch = crate::linux::state::tests::Scratch::new("desktop-deleted-exe");
        let path = scratch.0.join("program");
        fs::copy("/bin/sleep", &path).unwrap();
        let identities = BTreeSet::from([Identity::from(path.metadata().unwrap())]);
        let mut child = std::process::Command::new(&path).arg("30").spawn().unwrap();
        fs::remove_file(path).unwrap();
        let result = scan(&identities);
        let pid = i32::try_from(child.id()).unwrap();
        let _ = child.kill();
        child.wait().unwrap();
        let matches = result.unwrap();
        assert!(matches.iter().any(|process| process.pid == pid));
    }
}
use std::{
    collections::{BTreeMap, BTreeSet, VecDeque},
    fs, io,
    os::{
        fd::{AsRawFd, FromRawFd, OwnedFd},
        unix::fs::MetadataExt,
    },
    path::{Component, Path, PathBuf},
};

use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Deserialize, Serialize)]
pub(super) struct Identity {
    dev: u64,
    ino: u64,
}

impl From<fs::Metadata> for Identity {
    fn from(value: fs::Metadata) -> Self {
        Self {
            dev: value.dev(),
            ino: value.ino(),
        }
    }
}

pub(super) struct Process {
    pub pid: i32,
    pub start: u64,
    pub group: PathBuf,
    pub identity: Identity,
    fd: OwnedFd,
}

fn unverified() -> io::Error {
    io::Error::other("unverified desktop process")
}

pub(super) fn under(child: &Path, parent: &Path) -> bool {
    child.starts_with(parent)
        && child
            .components()
            .all(|item| matches!(item, Component::Normal(_) | Component::RootDir))
}

fn unified(value: &str) -> io::Result<PathBuf> {
    let mut groups = value.lines().filter_map(|line| line.strip_prefix("0::"));
    let group = PathBuf::from(groups.next().ok_or_else(unverified)?);
    if groups.next().is_some() || !under(&group, Path::new("/")) {
        return Err(unverified());
    }
    Ok(group)
}

pub(super) fn cgroup(pid: i32) -> io::Result<PathBuf> {
    unified(&fs::read_to_string(format!("/proc/{pid}/cgroup"))?)
}

pub(super) fn start_time(pid: i32) -> io::Result<u64> {
    let text = fs::read_to_string(format!("/proc/{pid}/stat"))?;
    text.rsplit_once(") ")
        .and_then(|(_, stat)| stat.split_ascii_whitespace().nth(19))
        .and_then(|value| value.parse().ok())
        .ok_or_else(unverified)
}

pub(super) fn lineage(anchors: &BTreeMap<i32, u64>) -> io::Result<BTreeMap<i32, u64>> {
    let mut tasks = BTreeMap::new();
    let mut children = BTreeMap::<i32, Vec<i32>>::new();
    for entry in fs::read_dir("/proc")? {
        let entry = entry?;
        let Some(pid) = entry
            .file_name()
            .to_str()
            .and_then(|name| name.parse::<i32>().ok())
        else {
            continue;
        };
        let stat = match fs::read_to_string(entry.path().join("stat")) {
            Ok(value) => value,
            Err(error)
                if error.kind() == io::ErrorKind::NotFound
                    || error.raw_os_error() == Some(libc::ESRCH) =>
            {
                continue;
            }
            Err(error) => return Err(error),
        };
        if !can_have_exe(&stat)? {
            continue;
        }
        let (_, fields) = stat.rsplit_once(") ").ok_or_else(unverified)?;
        let mut fields = fields.split_ascii_whitespace();
        let parent = fields
            .nth(1)
            .and_then(|value| value.parse::<i32>().ok())
            .ok_or_else(unverified)?;
        let start = fields
            .nth(17)
            .and_then(|value| value.parse::<u64>().ok())
            .ok_or_else(unverified)?;
        tasks.insert(pid, start);
        children.entry(parent).or_default().push(pid);
    }
    let mut visited = BTreeMap::new();
    let mut queue: VecDeque<_> = anchors
        .iter()
        .filter_map(|(&pid, &start)| (*tasks.get(&pid)? == start).then_some((pid, start)))
        .collect();
    while let Some((pid, start)) = queue.pop_front() {
        if visited.insert(pid, start).is_some() {
            continue;
        }
        if let Some(children) = children.get(&pid) {
            queue.extend(children.iter().filter_map(|&child| {
                let &born = tasks.get(&child)?;
                (born >= start).then_some((child, born))
            }));
        }
    }
    Ok(visited)
}

pub(super) fn placement(pid: i32, start: u64) -> io::Result<Option<PathBuf>> {
    let fd = match pidfd(pid) {
        Ok(fd) => fd,
        Err(error) if error.raw_os_error() == Some(libc::ESRCH) => return Ok(None),
        Err(error) => return Err(error),
    };
    let observation = (|| Ok::<_, io::Error>((start_time(pid)?, cgroup(pid)?)))();
    if !alive(&fd)? {
        return Ok(None);
    }
    let (observed, group) = observation?;
    Ok((observed == start).then_some(group))
}

pub(super) fn slice(uid: u32) -> PathBuf {
    PathBuf::from(format!(
        "/user.slice/user-{uid}.slice/user@{uid}.service/app.slice"
    ))
}

fn cgroup_mount(path: &Path) -> PathBuf {
    Path::new("/sys/fs/cgroup").join(path.strip_prefix("/").expect("absolute cgroup path"))
}

pub(super) fn group_identity(group: &Path) -> io::Result<Identity> {
    let metadata = fs::symlink_metadata(cgroup_mount(group))?;
    if !metadata.is_dir() {
        return Err(unverified());
    }
    Ok(metadata.into())
}

pub(super) fn kill_group(group: &Path, identity: Identity) -> io::Result<()> {
    if group_identity(group)? != identity {
        return Err(unverified());
    }
    fs::write(cgroup_mount(group).join("cgroup.kill"), b"1")
}

pub(super) fn limits(uid: u32) -> io::Result<()> {
    let dir = cgroup_mount(&slice(uid));
    for (name, value) in [
        ("memory.high", "2415919104"),
        ("memory.max", "2684354560"),
        ("memory.swap.max", "0"),
    ] {
        if fs::read_to_string(dir.join(name))?.trim() != value {
            return Err(unverified());
        }
    }
    Ok(())
}

pub(super) fn populated(group: &Path) -> io::Result<bool> {
    match fs::read_to_string(cgroup_mount(group).join("cgroup.events")) {
        Ok(values) => match values
            .lines()
            .find_map(|line| line.strip_prefix("populated "))
        {
            Some("0") => Ok(false),
            Some("1") => Ok(true),
            _ => Err(unverified()),
        },
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(error) => Err(error),
    }
}

fn can_have_exe(stat: &str) -> io::Result<bool> {
    let (_, values) = stat.rsplit_once(") ").ok_or_else(unverified)?;
    let mut fields = values.split_ascii_whitespace();
    let state = fields.next().ok_or_else(unverified)?;
    let flags = fields
        .nth(5)
        .and_then(|value| value.parse::<u32>().ok())
        .ok_or_else(unverified)?;
    const PF_KTHREAD: u32 = 0x0020_0000;
    Ok(!matches!(state, "Z" | "X" | "x") && flags & PF_KTHREAD == 0)
}

pub(super) fn sandboxed(pid: i32) -> io::Result<bool> {
    let command = fs::read(format!("/proc/{pid}/cmdline"))?;
    Ok(!command
        .split(|&byte| byte == 0)
        .any(|arg| matches!(arg, b"--no-sandbox" | b"--password-store=basic")))
}

pub(super) fn pidfd(pid: i32) -> io::Result<OwnedFd> {
    let fd = unsafe { libc::syscall(libc::SYS_pidfd_open, pid, 0) as i32 };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

pub(super) fn alive(fd: &OwnedFd) -> io::Result<bool> {
    let mut poll = libc::pollfd {
        fd: fd.as_raw_fd(),
        events: libc::POLLIN,
        revents: 0,
    };
    match unsafe { libc::poll(&mut poll, 1, 0) } {
        0 => Ok(true),
        1 if poll.revents & (libc::POLLIN | libc::POLLHUP) != 0 => Ok(false),
        _ => Err(unverified()),
    }
}

impl Process {
    pub(super) fn signal(&self, signal: i32) -> io::Result<()> {
        let result = unsafe {
            libc::syscall(
                libc::SYS_pidfd_send_signal,
                self.fd.as_raw_fd(),
                signal,
                std::ptr::null::<libc::siginfo_t>(),
                0,
            )
        };
        if result == 0 {
            return Ok(());
        }
        let error = io::Error::last_os_error();
        if error.raw_os_error() == Some(libc::ESRCH) {
            Ok(())
        } else {
            Err(error)
        }
    }
}

/// Enumerate the initial PID namespace as root. The PID fd is opened before
/// inspecting exe/cgroup; discard observations if that same process exited.
pub(super) fn scan(identities: &BTreeSet<Identity>) -> io::Result<Vec<Process>> {
    if unsafe { libc::geteuid() } != 0 {
        return Err(unverified());
    }
    let mut present = Vec::new();
    for entry in fs::read_dir("/proc")? {
        let entry = entry?;
        let Some(pid) = entry
            .file_name()
            .to_str()
            .and_then(|name| name.parse::<i32>().ok())
        else {
            continue;
        };
        let fd = match pidfd(pid) {
            Ok(fd) => fd,
            Err(error) if error.raw_os_error() == Some(libc::ESRCH) => continue,
            Err(error) => return Err(error),
        };
        let path = entry.path();
        let observation = (|| {
            let exe = path.join("exe");
            let identity = match fs::metadata(&exe) {
                Ok(metadata) => Identity::from(metadata),
                Err(error)
                    if error.kind() == io::ErrorKind::NotFound
                        && !can_have_exe(&fs::read_to_string(path.join("stat"))?)? =>
                {
                    return Ok(None);
                }
                Err(error) => return Err(error),
            };
            if identities.contains(&identity) {
                return Ok(Some((cgroup(pid)?, identity, start_time(pid)?)));
            }
            // Detect known escaped/deleted executables even when the ledger was lost.
            let executable = fs::read_link(exe)?;
            if executable.starts_with("/usr/lib/claude-desktop")
                || executable.starts_with("/opt/Claude Desktop")
            {
                return Ok(Some((cgroup(pid)?, identity, start_time(pid)?)));
            }
            Ok(None)
        })();
        if alive(&fd)?
            && let Some((group, identity, start)) = observation?
        {
            present.push(Process {
                pid,
                start,
                group,
                identity,
                fd,
            });
        }
    }
    Ok(present)
}
