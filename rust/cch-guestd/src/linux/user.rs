use std::{
    collections::BTreeMap,
    ffi::{CStr, CString, OsStr, OsString},
    io,
    os::{
        fd::{AsRawFd, OwnedFd, RawFd},
        unix::{ffi::OsStrExt, process::CommandExt},
    },
    path::{Path, PathBuf},
    process::Stdio,
};

use nix::unistd::{User, getgrouplist};
use tokio::process::Command;

use super::{cgroup, share::open_dir};
use crate::protocol::RESERVED_SHARE;

pub(crate) use crate::bounded::bounded_output;

pub(crate) struct GuestUser {
    uid: u32,
    gid: u32,
    groups: Vec<libc::gid_t>,
    pub(crate) name: String,
    pub(crate) home: PathBuf,
    pub(crate) shell: PathBuf,
    pub(crate) display: String,
    pub(crate) xauthority: PathBuf,
    path: OsString,
}

impl GuestUser {
    pub(crate) fn load() -> io::Result<Self> {
        let name = std::env::var("CCH_GUEST_USER").unwrap_or_else(|_| "claude".into());
        let user = User::from_name(&name)
            .map_err(io::Error::other)?
            .ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::NotFound,
                    "configured guest user does not exist",
                )
            })?;
        let uid = user.uid.as_raw();
        if uid == 0 || !user.dir.is_absolute() || !user.shell.is_absolute() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "a non-root guest user is required",
            ));
        }
        let name_c = CString::new(user.name.as_str()).map_err(io::Error::other)?;
        let groups = getgrouplist(&name_c, user.gid)
            .map_err(io::Error::other)?
            .into_iter()
            .map(|gid| gid.as_raw())
            .collect();
        let display = std::env::var("CCH_DISPLAY").unwrap_or_else(|_| ":0".into());
        if !display.strip_prefix(':').is_some_and(|s| {
            !s.is_empty()
                && s.split('.')
                    .all(|part| !part.is_empty() && part.bytes().all(|b| b.is_ascii_digit()))
        }) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "a local X11 display is required",
            ));
        }
        let xauthority = std::env::var_os("XAUTHORITY")
            .map_or_else(|| user.dir.join(".Xauthority"), PathBuf::from);
        let path = std::env::join_paths([
            user.dir.join(".local/bin"),
            PathBuf::from("/usr/local/bin"),
            PathBuf::from("/usr/bin"),
            PathBuf::from("/bin"),
        ])
        .map_err(io::Error::other)?;
        Ok(Self {
            uid,
            gid: user.gid.as_raw(),
            groups,
            name: user.name,
            home: user.dir,
            shell: user.shell,
            display,
            xauthority,
            path,
        })
    }

    pub(crate) fn uid(&self) -> u32 {
        self.uid
    }
    pub(crate) fn gid(&self) -> u32 {
        self.gid
    }

    pub(crate) fn command(
        &self,
        program: impl AsRef<OsStr>,
        options: Spawn,
    ) -> io::Result<Command> {
        let Spawn {
            pty,
            new_session,
            offline,
            cwd,
            strict_cwd,
            env,
            term,
            cgroup_procs,
            cwd_status,
        } = options;
        let mut command = Command::new(program);
        // LANG is a default that allowlisted host variables may override; the identity and
        // display variables after them are always the daemon's own.
        command.env_clear().env("LANG", "C.UTF-8").envs(&env);
        command
            .env("PATH", &self.path)
            .env("HOME", &self.home)
            .env("USER", &self.name)
            .env("LOGNAME", &self.name)
            .env("SHELL", &self.shell)
            .env("TERM", term.unwrap_or("xterm-256color"))
            .env("DISPLAY", &self.display)
            .env("XAUTHORITY", &self.xauthority)
            .env("BROWSER", "/usr/local/bin/cch-open-url")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .kill_on_drop(true);
        if let Some(StrictCwd::Share {
            same_path: Some(path),
            ..
        }) = &strict_cwd
        {
            command.env("PWD", OsStr::from_bytes(path.to_bytes()));
        }
        let effective = unsafe { libc::geteuid() };
        if effective != 0 && effective != self.uid {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "daemon cannot assume guest identity",
            ));
        }
        let home = c_path(&self.home)?;
        let cwd = cwd.as_deref().and_then(|path| c_path(path).ok());
        let groups = self.groups.clone();
        let (uid, gid) = (self.uid, self.gid);
        // SAFETY: the child performs only async-signal-safe syscalls until exec.
        // Child stdio has already been attached when this callback runs.
        unsafe {
            command.as_std_mut().pre_exec(move || {
                if new_session && libc::setsid() < 0 {
                    return Err(io::Error::last_os_error());
                }
                if pty && libc::ioctl(libc::STDIN_FILENO, libc::TIOCSCTTY, 0) < 0 {
                    return Err(io::Error::last_os_error());
                }
                // Join the session's cgroup while still privileged to write cgroup.procs.
                if let Some(procs) = cgroup_procs {
                    cgroup::join(procs)?;
                }
                // Refuse to launch the auth-status command if it cannot be network-isolated.
                if offline
                    && (libc::unshare(libc::CLONE_NEWNET) < 0
                        || libc::prctl(libc::PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) < 0)
                {
                    return Err(io::Error::last_os_error());
                }
                if effective == 0
                    && (libc::setgroups(groups.len(), groups.as_ptr()) < 0
                        || libc::setgid(gid) < 0
                        || libc::setuid(uid) < 0)
                {
                    return Err(io::Error::last_os_error());
                }
                if let Some(target) = &strict_cwd {
                    // Never fall back to $HOME: fail before exec and tell the parent why.
                    return enter(target, &home).inspect_err(|_| {
                        if let Some(status) = cwd_status {
                            libc::write(status, b"c".as_ptr().cast(), 1);
                        }
                    });
                }
                if cwd.as_ref().is_none_or(|dir| libc::chdir(dir.as_ptr()) < 0)
                    && libc::chdir(home.as_ptr()) < 0
                {
                    return Err(io::Error::last_os_error());
                }
                Ok(())
            });
        }
        Ok(command)
    }

    #[cfg(test)]
    pub(crate) fn current(home: PathBuf) -> Self {
        // SAFETY: getuid() and getgid() have no preconditions.
        let (uid, gid) = unsafe { (libc::getuid(), libc::getgid()) };
        Self {
            uid,
            gid,
            groups: vec![gid],
            name: "cch-test".into(),
            home,
            shell: PathBuf::from("/bin/sh"),
            display: ":0".into(),
            xauthority: PathBuf::from("/nonexistent/.Xauthority"),
            path: OsString::from("/usr/local/bin:/usr/bin:/bin"),
        }
    }
}

/// Enters a strict working directory in the forked child, after dropping privileges.
/// Async-signal-safe: no allocation, and getcwd uses a caller-owned buffer.
fn enter(target: &StrictCwd, home: &CStr) -> io::Result<()> {
    let checked = |rc: libc::c_int| {
        if rc < 0 {
            Err(io::Error::last_os_error())
        } else {
            Ok(rc)
        }
    };
    match target {
        // SAFETY: home is NUL-terminated.
        StrictCwd::Home => checked(unsafe { libc::chdir(home.as_ptr()) }).map(drop),
        StrictCwd::Path(path) => {
            let flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC;
            // SAFETY: path is NUL-terminated; these flags take no mode.
            let fd = checked(unsafe { libc::open(path.as_ptr(), flags) })?;
            // SAFETY: fd was just opened and is closed exactly once.
            let entered = checked(unsafe { libc::fchdir(fd) });
            unsafe { libc::close(fd) };
            entered.and_then(|_| check_guest_path())
        }
        StrictCwd::Share {
            root,
            components,
            same_path,
        } => {
            // Reopen the pinned share as the guest user, including when there are no
            // relative components. This checks access without resolving the share name twice.
            let mut current = open_dir(root.as_raw_fd(), c".")?;
            for component in components {
                current = open_dir(current.as_raw_fd(), component)?;
            }
            // Enter the very descriptor that was verified, not a path that could be swapped.
            // SAFETY: current is an open directory descriptor.
            checked(unsafe { libc::fchdir(current.as_raw_fd()) })?;
            if let Some(path) = same_path {
                let mut actual = [0u8; libc::PATH_MAX as usize];
                // SAFETY: libc writes at most actual.len() bytes and terminates on success.
                let got = unsafe { libc::getcwd(actual.as_mut_ptr().cast(), actual.len()) };
                if got.is_null() || !actual.starts_with(path.to_bytes_with_nul()) {
                    return Err(io::Error::from_raw_os_error(libc::ENOENT));
                }
            }
            Ok(())
        }
    }
}

/// Also rejects a guest_path alias that resolved into the internal transfer tree.
fn check_guest_path() -> io::Result<()> {
    let mut path = [0u8; libc::PATH_MAX as usize];
    // SAFETY: the path is NUL-terminated and the output buffer is writable.
    let len = unsafe {
        libc::readlink(
            c"/proc/self/cwd".as_ptr(),
            path.as_mut_ptr().cast(),
            path.len(),
        )
    };
    if len < 0 {
        return Err(io::Error::last_os_error());
    }
    let path = &path[..len as usize];
    let path = path.strip_suffix(b" (deleted)").unwrap_or(path);
    if len as usize == libc::PATH_MAX as usize
        || path
            .split(|byte| *byte == b'/')
            .any(|part| part == RESERVED_SHARE.as_bytes())
    {
        return Err(io::Error::from_raw_os_error(libc::EACCES));
    }
    Ok(())
}

fn c_path(path: &Path) -> io::Result<CString> {
    CString::new(path.as_os_str().as_bytes()).map_err(io::Error::other)
}

#[derive(Default)]
pub(crate) struct Spawn {
    /// Make the child's stdin its controlling terminal (requires `new_session`).
    pub(crate) pty: bool,
    /// Start a new session and process group led by the child.
    pub(crate) new_session: bool,
    pub(crate) offline: bool,
    /// Legacy best-effort directory: a missing or relative one falls back to `$HOME`.
    pub(crate) cwd: Option<PathBuf>,
    /// A directory the child must enter, or fail before exec.
    pub(crate) strict_cwd: Option<StrictCwd>,
    /// Host-supplied, already allowlisted variables.
    pub(crate) env: BTreeMap<String, String>,
    pub(crate) term: Option<&'static str>,
    /// An open `cgroup.procs` the child joins before dropping privileges.
    pub(crate) cgroup_procs: Option<RawFd>,
    /// Receives one byte when the strict directory, rather than exec, failed.
    pub(crate) cwd_status: Option<RawFd>,
}

pub(crate) enum StrictCwd {
    Home,
    /// An absolute guest path, opened and entered through one descriptor.
    Path(CString),
    /// A walk from an already-open share root, one O_NOFOLLOW component at a time.
    Share {
        root: OwnedFd,
        components: Vec<CString>,
        same_path: Option<CString>,
    },
}
