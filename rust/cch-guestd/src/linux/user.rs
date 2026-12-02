use std::{
    ffi::{CString, OsStr, OsString},
    io,
    os::unix::{ffi::OsStrExt, process::CommandExt},
    path::{Path, PathBuf},
    process::Stdio,
    time::Duration,
};

use nix::unistd::{User, getgrouplist};
use tokio::{io::AsyncReadExt, process::Command, time::timeout};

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
        let mut command = Command::new(program);
        command
            .env_clear()
            .env("PATH", &self.path)
            .env("HOME", &self.home)
            .env("USER", &self.name)
            .env("LOGNAME", &self.name)
            .env("SHELL", &self.shell)
            .env("LANG", "C.UTF-8")
            .env("TERM", "xterm-256color")
            .env("DISPLAY", &self.display)
            .env("XAUTHORITY", &self.xauthority)
            .env("BROWSER", "/usr/local/bin/cch-open-url")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .kill_on_drop(true);
        let effective = unsafe { libc::geteuid() };
        if effective != 0 && effective != self.uid {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "daemon cannot assume guest identity",
            ));
        }
        let home = c_path(&self.home)?;
        let cwd = options.cwd.as_deref().and_then(|path| c_path(path).ok());
        let groups = self.groups.clone();
        let (uid, gid) = (self.uid, self.gid);
        // SAFETY: the child performs only async-signal-safe syscalls until exec.
        // Child stdio has already been attached when this callback runs.
        unsafe {
            command.as_std_mut().pre_exec(move || {
                if options.pty
                    && (libc::setsid() < 0
                        || libc::ioctl(libc::STDIN_FILENO, libc::TIOCSCTTY, 0) < 0)
                {
                    return Err(io::Error::last_os_error());
                }
                // Refuse to launch the auth-status command if it cannot be network-isolated.
                if options.offline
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
}

fn c_path(path: &Path) -> io::Result<CString> {
    CString::new(path.as_os_str().as_bytes()).map_err(io::Error::other)
}

#[derive(Default)]
pub(crate) struct Spawn {
    pub(crate) pty: bool,
    pub(crate) offline: bool,
    pub(crate) cwd: Option<PathBuf>,
}

pub(crate) async fn bounded_output(
    mut command: Command,
    max: usize,
    duration: Duration,
) -> io::Result<(std::process::ExitStatus, Vec<u8>)> {
    command.stdout(Stdio::piped());
    let mut child = command.spawn()?;
    let out = child
        .stdout
        .take()
        .ok_or_else(|| io::Error::other("missing child stdout"))?;
    timeout(duration, async {
        let mut output = Vec::new();
        out.take((max + 1) as u64).read_to_end(&mut output).await?;
        if output.len() > max {
            return Err(io::Error::other("guest subprocess output exceeds limit"));
        }
        Ok((child.wait().await?, output))
    })
    .await
    .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "guest subprocess timed out"))?
}
