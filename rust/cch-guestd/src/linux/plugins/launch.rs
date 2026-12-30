use std::{
    collections::VecDeque,
    ffi::{CStr, CString},
    fs::{self, File},
    io,
    os::fd::{AsRawFd, OwnedFd, RawFd},
    ptr,
    sync::atomic::{AtomicBool, Ordering},
    time::Duration,
};

use tokio::{io::unix::AsyncFd, task::JoinHandle, time::sleep};

use super::{
    fs as safe,
    group::{self, Group},
    identity::Identity,
    isolation,
};

const LOG_LIMIT: usize = 256 * 1024;
const CLONE_INTO_CGROUP: u64 = 1 << 33;
const CAP_AMBIENT: libc::c_int = 47;
const CAP_AMBIENT_IS_SET: libc::c_int = 1;
const CAP_AMBIENT_CLEAR_ALL: libc::c_int = 4;
const MASK_ERROR: u8 = 1;
const SPAWN_ERROR: u8 = 2;
const SPAWN_FAILED: &str = "spawn_failed";

#[repr(C)]
#[derive(Default)]
struct CloneArgs {
    flags: u64,
    pidfd: u64,
    child_tid: u64,
    parent_tid: u64,
    exit_signal: u64,
    stack: u64,
    stack_size: u64,
    tls: u64,
    set_tid: u64,
    set_tid_size: u64,
    cgroup: u64,
}

pub(super) struct Program<'a> {
    pub management: Option<OwnedFd>,
    pub id: &'a str,
    pub executable: &'a File,
    pub args: &'a [String],
    pub home: &'a File,
    pub socket: &'a str,
    pub identity: &'a Identity,
    pub console: bool,
    pub masks: &'a [CString],
    pub mask_source: &'a CStr,
}

pub(super) fn start(group: &Group, program: Program<'_>) -> io::Result<(Child, Startup)> {
    spawn(group, program, false)
}

pub(super) fn start_trial(group: &Group, program: Program<'_>) -> io::Result<(Child, Startup)> {
    spawn(group, program, true)
}

fn spawn(group: &Group, program: Program<'_>, trial: bool) -> io::Result<(Child, Startup)> {
    let uid = program.identity.uid;
    let gid = program.identity.gid;
    if uid == 0 || gid == 0 {
        return Err(safe::invalid());
    }
    let (status_read, status_write) = pipe()?;
    let (log_read, log_write) = pipe()?;
    let null = File::open("/dev/null")?;
    let home = program.identity.home.to_str().ok_or_else(safe::invalid)?;
    let mut environment = vec![
        "PATH=/usr/local/bin:/usr/bin:/bin".to_owned(),
        format!("HOME={home}"),
        format!("USER={}", program.identity.name),
        format!("LOGNAME={}", program.identity.name),
        "LANG=C.UTF-8".into(),
        format!("CCH_PLUGIN_ID={}", program.id),
        format!("CCH_PLUGIN_SOCKET={}", program.socket),
        format!("CCH_PLUGIN_DATA={home}"),
    ];
    if program.console {
        environment.push("CCH_CONSOLE=1".to_owned());
        environment.push("XDG_CONFIG_HOME=/var/lib/cch-plugins/.user".to_owned());
    }
    let environment = environment
        .into_iter()
        .map(CString::new)
        .collect::<Result<Vec<_>, _>>()?;
    let args = std::iter::once(program.id)
        .chain(program.args.iter().map(String::as_str))
        .map(CString::new)
        .collect::<Result<Vec<_>, _>>()?;
    let argv = pointers(&args);
    let envp = pointers(&environment);
    let cap_last = fs::read_to_string("/proc/sys/kernel/cap_last_cap")?
        .trim()
        .parse::<i32>()
        .ok()
        .filter(|n| (0..64).contains(n))
        .ok_or_else(safe::invalid)?;
    let mut buffer = vec![0; isolation::MOUNTINFO_MAX];
    let mut pidfd = -1;
    let clone_args = CloneArgs {
        flags: CLONE_INTO_CGROUP
            | libc::CLONE_PIDFD as u64
            | if trial { libc::CLONE_NEWNET as u64 } else { 0 },
        pidfd: (&raw mut pidfd) as u64,
        exit_signal: libc::SIGCHLD as u64,
        cgroup: group.dir.as_raw_fd() as u64,
        ..Default::default()
    };
    // SAFETY: without CLONE_VM or CLONE_FILES this has fork semantics. In the
    // child, every path below uses async-signal-safe calls and exits or execs without unwinding.
    let pid = unsafe {
        libc::syscall(
            libc::SYS_clone3,
            &clone_args,
            std::mem::size_of::<CloneArgs>(),
        )
    } as i32;
    if pid == 0 {
        let mut status = status_write.as_raw_fd();
        if !isolation::apply(program.masks, program.mask_source, &mut buffer, program.console) {
            fail(status, MASK_ERROR);
        }
        let mut exec = program.executable.as_raw_fd();
        let ok = unsafe {
            libc::fchdir(program.home.as_raw_fd()) == 0
                && libc::setsid() >= 0
                && libc::dup2(null.as_raw_fd(), 0) == 0
                && libc::dup2(log_write.as_raw_fd(), 1) == 1
                && libc::dup2(log_write.as_raw_fd(), 2) == 2
        } && retain_fds(
            &mut exec,
            &mut status,
            program.management.as_ref().map(AsRawFd::as_raw_fd),
        ) && reset_sigpipe()
            && drop_privileges(uid, gid, cap_last);
        if !ok {
            fail(status, SPAWN_ERROR);
        }
        if !isolation::probe_access(program.masks) {
            fail(status, MASK_ERROR);
        }
        // Private data created by the extension starts owner-only.
        unsafe {
            libc::umask(0o077);
            libc::syscall(
                libc::SYS_execveat,
                exec,
                c"".as_ptr(),
                argv.as_ptr(),
                envp.as_ptr(),
                libc::AT_EMPTY_PATH,
            );
        }
        fail(status, SPAWN_ERROR);
    }
    drop(program.management);
    safe::checked(pid)?;
    let pidfd = safe::owned(pidfd)?;
    drop(status_write);
    drop(log_write);
    let log = tokio::spawn(drain_log(log_read));
    Ok((
        Child {
            pid,
            pidfd,
            log,
            reaped: AtomicBool::new(false),
        },
        Startup(status_read),
    ))
}

fn reset_sigpipe() -> bool {
    // The Rust daemon ignores SIGPIPE. execveat preserves an ignored disposition.
    // sigaction, sigemptyset, sigaddset and sigprocmask are async-signal-safe.
    unsafe {
        let mut action: libc::sigaction = std::mem::zeroed();
        action.sa_sigaction = libc::SIG_DFL;
        let mut unblocked: libc::sigset_t = std::mem::zeroed();
        libc::sigemptyset(&mut action.sa_mask) == 0
            && libc::sigaction(libc::SIGPIPE, &action, ptr::null_mut()) == 0
            && libc::sigemptyset(&mut unblocked) == 0
            && libc::sigaddset(&mut unblocked, libc::SIGPIPE) == 0
            && libc::sigprocmask(libc::SIG_UNBLOCK, &unblocked, ptr::null_mut()) == 0
    }
}

fn pointers(strings: &[CString]) -> Vec<*const libc::c_char> {
    strings
        .iter()
        .map(|value| value.as_ptr())
        .chain(std::iter::once(ptr::null()))
        .collect()
}

fn pipe() -> io::Result<(AsyncFd<OwnedFd>, OwnedFd)> {
    let mut fds = [-1; 2];
    safe::checked(unsafe { libc::pipe2(fds.as_mut_ptr(), libc::O_CLOEXEC) })?;
    let (read, write) = (safe::owned(fds[0])?, safe::owned(fds[1])?);
    safe::checked(unsafe { libc::fcntl(read.as_raw_fd(), libc::F_SETFL, libc::O_NONBLOCK) })?;
    // SAFETY: this is a nonblocking, pollable pipe whose fd is owned by AsyncFd.
    Ok((unsafe { AsyncFd::register(read)? }, write))
}

fn fail(status: RawFd, code: u8) -> ! {
    unsafe {
        libc::write(status, (&raw const code).cast(), 1);
        libc::_exit(127);
    }
}

// Called only in the forked child, after changing directory and replacing stdio.
// If the optional socket cannot be installed, keep the original exec path.
fn retain_fds(exec: &mut RawFd, status: &mut RawFd, socket: Option<RawFd>) -> bool {
    let installed = socket.is_some_and(|source| install_socket(exec, status, source, 3));
    close_other_fds(*exec, *status, if installed { 4 } else { 3 })
}

fn install_socket(exec: &mut RawFd, status: &mut RawFd, source: RawFd, target: RawFd) -> bool {
    if source < 3 || *exec < 3 || *status < 3 || *exec == *status {
        return false;
    }
    // SAFETY: fcntl and dup2 are async-signal-safe. Move either collision
    // first, retaining CLOEXEC on both internal descriptors.
    unsafe {
        for fd in [exec, status] {
            if *fd == target {
                let copy = libc::fcntl(*fd, libc::F_DUPFD_CLOEXEC, target + 1);
                if copy < 0 {
                    return false;
                }
                *fd = copy;
            }
        }
        if source == target {
            libc::fcntl(source, libc::F_SETFD, 0) == 0
        } else {
            libc::dup2(source, target) == target
        }
    }
}

fn close_other_fds(exec: RawFd, status: RawFd, first: u32) -> bool {
    if exec < 3 || status < 3 || exec == status {
        return false;
    }
    let low = exec.min(status) as u32;
    let high = exec.max(status) as u32;
    let ranges = [(first, low - 1), (low + 1, high - 1), (high + 1, u32::MAX)];
    ranges.into_iter().all(|(first, last)| {
        first > last || unsafe { libc::syscall(libc::SYS_close_range, first, last, 0) == 0 }
    })
}

#[repr(C)]
struct CapHeader {
    version: u32,
    pid: i32,
}

#[repr(C)]
struct CapData {
    effective: u32,
    permitted: u32,
    inheritable: u32,
}

fn drop_privileges(uid: u32, gid: u32, cap_last: i32) -> bool {
    // Raw setxid syscalls act only on this child, without libc's threaded signal protocol.
    unsafe {
        for cap in 0..=cap_last {
            if libc::prctl(libc::PR_CAPBSET_DROP, cap, 0, 0, 0) != 0 {
                return false;
            }
        }
        if libc::prctl(CAP_AMBIENT, CAP_AMBIENT_CLEAR_ALL, 0, 0, 0) != 0
            || libc::prctl(libc::PR_SET_KEEPCAPS, 0, 0, 0, 0) != 0
            || libc::prctl(libc::PR_GET_KEEPCAPS, 0, 0, 0, 0) != 0
            || libc::syscall(libc::SYS_setgroups, 0, ptr::null::<libc::gid_t>()) != 0
            || libc::syscall(libc::SYS_setresgid, gid, gid, gid) != 0
            || libc::syscall(libc::SYS_setresuid, uid, uid, uid) != 0
        {
            return false;
        }
        let (mut r, mut e, mut s) = (0, 0, 0);
        if libc::getresuid(&mut r, &mut e, &mut s) != 0
            || [r, e, s] != [uid; 3]
            || libc::getresgid(&mut r, &mut e, &mut s) != 0
            || [r, e, s] != [gid; 3]
            || libc::getgroups(0, ptr::null_mut()) != 0
        {
            return false;
        }
        let mut header = CapHeader {
            version: 0x2008_0522,
            pid: 0,
        };
        let mut data: [CapData; 2] = std::mem::zeroed();
        libc::syscall(libc::SYS_capget, &mut header, data.as_mut_ptr()) == 0
            && data
                .iter()
                .all(|cap| cap.effective == 0 && cap.permitted == 0 && cap.inheritable == 0)
            && (0..=cap_last).all(|cap| {
                libc::prctl(CAP_AMBIENT, CAP_AMBIENT_IS_SET, cap, 0, 0) == 0
                    && libc::prctl(libc::PR_CAPBSET_READ, cap, 0, 0, 0) == 0
            })
            && libc::prctl(libc::PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) == 0
            && libc::prctl(libc::PR_GET_NO_NEW_PRIVS, 0, 0, 0, 0) == 1
            && libc::prctl(libc::PR_SET_DUMPABLE, 0, 0, 0, 0) == 0
    }
}

pub(super) struct Startup(AsyncFd<OwnedFd>);

impl Startup {
    pub async fn confirm(self) -> Result<(), &'static str> {
        let mut status = [0];
        match read_pipe(&self.0, &mut status).await {
            Ok(0) => Ok(()), // execveat closed the only write end via CLOEXEC.
            Ok(1) if status[0] == MASK_ERROR => Err("mask_failed"),
            _ => Err(SPAWN_FAILED),
        }
    }
}

pub(super) struct Child {
    pub pid: i32,
    pidfd: OwnedFd,
    log: JoinHandle<()>,
    reaped: AtomicBool,
}

impl Child {
    pub fn alive(&self) -> bool {
        group::alive(self.pidfd.as_raw_fd())
    }

    pub async fn exited(&self) {
        while self.alive() {
            sleep(Duration::from_millis(50)).await;
        }
    }

    pub fn reap(&self) -> io::Result<()> {
        if self.reaped.load(Ordering::Relaxed) {
            return Ok(());
        }
        let result = unsafe { libc::waitpid(self.pid, ptr::null_mut(), libc::WNOHANG) };
        if result == self.pid {
            self.reaped.store(true, Ordering::Relaxed);
            self.log.abort();
            return Ok(());
        }
        Err(safe::invalid())
    }
}

impl Drop for Child {
    fn drop(&mut self) {
        self.log.abort();
        if !self.reaped.load(Ordering::Relaxed) {
            let _ = group::signal(self.pidfd.as_raw_fd(), libc::SIGKILL);
            let _ = self.reap();
        }
    }
}

async fn read_pipe(pipe: &AsyncFd<OwnedFd>, buffer: &mut [u8]) -> io::Result<usize> {
    loop {
        let mut readable = pipe.readable().await?;
        if let Ok(result) = readable.try_io(|fd| {
            let count =
                unsafe { libc::read(fd.as_raw_fd(), buffer.as_mut_ptr().cast(), buffer.len()) };
            if count < 0 {
                Err(io::Error::last_os_error())
            } else {
                Ok(count as usize)
            }
        }) {
            return result;
        }
    }
}

async fn drain_log(read: AsyncFd<OwnedFd>) {
    let mut recent = VecDeque::<u8>::with_capacity(LOG_LIMIT);
    let mut chunk = [0; 8192];
    while let Ok(count @ 1..) = read_pipe(&read, &mut chunk).await {
        let overflow = (recent.len() + count).saturating_sub(LOG_LIMIT);
        recent.drain(..overflow);
        recent.extend(chunk[..count].iter().copied());
        tokio::task::yield_now().await;
    }
    // Logs remain private even if the process closes its stdio before stopping.
    std::future::pending::<()>().await;
    drop(recent);
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::{fd::FromRawFd, unix::net::UnixStream};

    #[test]
    fn management_fd_preserves_exec_status_and_clears_cloexec_even_in_place() {
        for collision in 0..3 {
            let a = File::open("/dev/null").unwrap();
            let b = File::open("/dev/null").unwrap();
            let (socket, peer) = UnixStream::pair().unwrap();
            let (mut exec, mut status, source) = (a.as_raw_fd(), b.as_raw_fd(), socket.as_raw_fd());
            let target = [exec, status, source][collision];
            assert!(install_socket(&mut exec, &mut status, source, target));
            assert_eq!(unsafe { libc::fcntl(target, libc::F_GETFD) }, 0);
            let mut byte = 0u8;
            assert_eq!(
                unsafe { libc::write(peer.as_raw_fd(), b"x".as_ptr().cast(), 1) },
                1
            );
            assert_eq!(
                unsafe { libc::recv(target, (&mut byte as *mut u8).cast(), 1, libc::MSG_DONTWAIT) },
                1
            );
            assert_eq!(byte, b'x');
            for fd in [exec, status] {
                assert_ne!(fd, target);
                assert_eq!(unsafe { libc::fcntl(fd, libc::F_GETFD) }, libc::FD_CLOEXEC);
                if fd != a.as_raw_fd() && fd != b.as_raw_fd() {
                    // SAFETY: install_socket created this new descriptor with F_DUPFD_CLOEXEC.
                    drop(unsafe { OwnedFd::from_raw_fd(fd) });
                }
            }
        }
    }
}
