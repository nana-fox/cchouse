//! Strict OPEN2 sessions on port 1025: admission before fork, strict working directories,
//! PTY or pipe I/O, end-to-end input credit, and unconditional process-tree cleanup.

use std::{
    ffi::CString,
    fs::File,
    io,
    os::fd::{AsRawFd, FromRawFd, OwnedFd},
    process::Stdio,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};

use serde_json::{Value, json};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, unix::AsyncFd},
    process::{Child, ChildStdin},
    sync::{OwnedRwLockReadGuard, mpsc},
    time::{Instant, sleep, timeout, timeout_at},
};

use super::{
    cgroup::Leaf,
    pty::{openpty, read_pty, session_command, window_size, write_pty_chunk},
    state::{Fence, GuestState, SHARE_RETRY, open_share},
    user::{GuestUser, Spawn, StrictCwd},
};
use crate::protocol::{
    CwdSpec, DATA, Dimensions, ERROR, EXIT, ErrorCode, INITIAL_WINDOW, OPENED, Open2, OpenError,
    RESIZE, SIGNAL, STDERR, STDIN_EOF, SignalName, SignalRequest, StdinMode, WINDOW, WINDOW_RETURN,
    read_frame_with_limit, write_frame,
};

/// Bound on waiting for the share fence and for a committed share to appear.
const ADMISSION_TIMEOUT: Duration = Duration::from_secs(5);
/// After the child exits, how long its output may take to reach EOF.
pub(super) const FINAL_OUTPUT_TIMEOUT: Duration = Duration::from_secs(2);
/// Absolute deadline for writing a frame to the host.
const WRITE_STALL_TIMEOUT: Duration = Duration::from_secs(15);
const REAP_TIMEOUT: Duration = Duration::from_secs(2);
const OUTPUT_QUEUE: usize = 16;
const READ_CHUNK: usize = 32 * 1024;

const SPAWN_FAILED: OpenError = OpenError::new(
    ErrorCode::SpawnFailed,
    "the session process could not start",
);
const CWD_UNAVAILABLE: OpenError = OpenError::new(
    ErrorCode::CwdUnavailable,
    "the working directory is unavailable",
);

enum Frame {
    Bytes(u8, Vec<u8>),
    Window(u64),
}

pub(super) async fn serve<R, W>(
    user: Arc<GuestUser>,
    state: Arc<GuestState>,
    payload: &[u8],
    reader: &mut R,
    writer: &mut W,
) -> io::Result<()>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let admitted = Open2::parse(payload).and_then(|open| {
        open.validate(&state.caps())?;
        Ok(open)
    });
    let started = match admitted {
        Ok(open) => start(user, Arc::clone(&state), open).await,
        Err(error) => Err(error),
    };
    match started {
        Ok((open, session)) => run(session, &open, &state, reader, writer).await,
        Err(error) => refuse(writer, error).await,
    }
}

/// Writes a refusal as the only frame and closes the connection.
pub(super) async fn refuse<W: AsyncWrite + Unpin>(
    writer: &mut W,
    error: OpenError,
) -> io::Result<()> {
    timeout(WRITE_STALL_TIMEOUT, async {
        write_frame(writer, ERROR, &error.payload()).await?;
        writer.shutdown().await
    })
    .await
    .map_err(|_| stalled())?
}

fn stalled() -> io::Error {
    io::Error::new(io::ErrorKind::TimedOut, "host stopped reading")
}

enum SessionIo {
    Pty(AsyncFd<OwnedFd>),
    Pipe {
        stdin: Option<ChildStdin>,
        stdout: tokio::process::ChildStdout,
        stderr: tokio::process::ChildStderr,
    },
}

struct Started {
    guard: SessionGuard,
    exited: AsyncFd<OwnedFd>,
    io: SessionIo,
}

/// Owns a session's process tree and reaps it on every path: explicitly through
/// [`SessionGuard::cleanup`], or from `Drop` when a session is abandoned.
pub(super) struct SessionGuard {
    child: Option<Child>,
    pid: libc::pid_t,
    leaf: Option<Leaf>,
    done: bool,
}

impl SessionGuard {
    fn kill_tree(&self) {
        let killed = self.leaf.as_ref().is_some_and(|leaf| leaf.kill().is_ok());
        if !killed {
            // SAFETY: kill() takes no pointers. The child led a new session, so its pid is its
            // process group; the group outlives the child while any member remains.
            unsafe { libc::kill(-self.pid, libc::SIGKILL) };
        }
    }

    pub(super) async fn cleanup(&mut self) {
        if self.done {
            return;
        }
        self.kill_tree();
        if let Some(leaf) = self.leaf.take() {
            let _ = leaf.reap().await;
        }
        if let Some(child) = self.child.as_mut() {
            let _ = timeout(REAP_TIMEOUT, child.wait()).await;
        }
        self.done = true;
    }
}

impl Drop for SessionGuard {
    fn drop(&mut self) {
        if self.done {
            return;
        }
        self.kill_tree();
        let (child, leaf) = (self.child.take(), self.leaf.take());
        // Without a runtime, the child's kill_on_drop and the leaf's own Drop still apply.
        if let Ok(runtime) = tokio::runtime::Handle::try_current() {
            runtime.spawn(async move {
                if let Some(leaf) = leaf {
                    let _ = leaf.reap().await;
                }
                if let Some(mut child) = child {
                    let _ = timeout(REAP_TIMEOUT, child.wait()).await;
                }
            });
        }
    }
}

async fn start(
    user: Arc<GuestUser>,
    state: Arc<GuestState>,
    open: Open2,
) -> Result<(Open2, Started), OpenError> {
    let deadline = Instant::now() + ADMISSION_TIMEOUT;
    // A host_path session holds the fence until its child has entered the directory.
    let (cwd, admission) = match &open.cwd {
        CwdSpec::GuestHome {} => (StrictCwd::Home, None),
        CwdSpec::GuestPath { path } => {
            if path.len() >= libc::PATH_MAX as usize {
                return Err(CWD_UNAVAILABLE);
            }
            let components = path
                .split('/')
                .filter(|part| !part.is_empty())
                .map(CString::new)
                .collect::<Result<_, _>>()
                .map_err(|_| CWD_UNAVAILABLE)?;
            (StrictCwd::Path(components), None)
        }
        CwdSpec::HostPath {
            share_name,
            rel_components,
            expected_guestd_boot_id,
            expected_share_generation,
            same_path,
        } => {
            if expected_guestd_boot_id != state.boot_id() {
                return Err(OpenError::new(
                    ErrorCode::CwdUnavailable,
                    "guestd instance changed",
                ));
            }
            let (fence, root, mapped_path) = admit(
                &state,
                share_name,
                *expected_share_generation,
                *same_path,
                deadline,
            )
            .await?;
            let same_path = mapped_path
                .map(|mut path| {
                    for part in rel_components {
                        path.push('/');
                        path.push_str(part);
                    }
                    if path.len() >= libc::PATH_MAX as usize {
                        return Err(CWD_UNAVAILABLE);
                    }
                    CString::new(path).map_err(|_| CWD_UNAVAILABLE)
                })
                .transpose()?;
            let components = rel_components
                .iter()
                .map(|part| CString::new(part.as_str()))
                .collect::<Result<_, _>>()
                .map_err(|_| CWD_UNAVAILABLE)?;
            (
                StrictCwd::Share {
                    root,
                    components,
                    same_path,
                },
                Some(fence),
            )
        }
    };
    // fork/exec waits for the child's cwd check. Keep VirtioFS and cgroup I/O off the
    // current-thread reactor, while holding the admission guard through spawn.
    tokio::task::spawn_blocking(move || {
        let _admission = admission;
        let leaf = state
            .cgroups
            .as_ref()
            .map(|cgroups| cgroups.create_leaf())
            .transpose()
            .map_err(|_| SPAWN_FAILED)?;
        if Instant::now() >= deadline {
            return Err(OpenError::new(
                ErrorCode::Busy,
                "session admission timed out",
            ));
        }
        let (child, io) = match spawn(
            &user,
            &open,
            cwd,
            leaf.as_ref(),
            #[cfg(test)]
            &state,
        ) {
            Ok(session) => session,
            Err(error) => {
                if let Some(leaf) = leaf {
                    let _ = leaf.reap_blocking();
                }
                return Err(error);
            }
        };
        let pid = child.id().ok_or(SPAWN_FAILED)? as libc::pid_t;
        let guard = SessionGuard {
            child: Some(child),
            pid,
            leaf,
            done: false,
        };
        let exited = pidfd(pid).map_err(|_| SPAWN_FAILED)?;
        Ok((open, Started { guard, exited, io }))
    })
    .await
    .map_err(|_| SPAWN_FAILED)?
}

/// Observe exit without reaping the group leader. This keeps its PID from being reused
/// until signal delivery and process-group cleanup are finished.
fn pidfd(pid: libc::pid_t) -> io::Result<AsyncFd<OwnedFd>> {
    // SAFETY: pidfd_open takes a PID and flags, and returns a fresh CLOEXEC descriptor.
    let fd = unsafe { libc::syscall(libc::SYS_pidfd_open, pid, 0) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    let fd = unsafe { OwnedFd::from_raw_fd(fd as i32) };
    // SAFETY: a pidfd is pollable without blocking, with a stable owned descriptor.
    Ok(unsafe { AsyncFd::register(fd)? })
}

async fn observe_exit(exited: &AsyncFd<OwnedFd>, pid: libc::pid_t) -> io::Result<i32> {
    let _ready = exited.readable().await?;
    // SAFETY: info is writable and zero-initialized. WNOWAIT preserves the exit status.
    let mut info: libc::siginfo_t = unsafe { std::mem::zeroed() };
    loop {
        let result = unsafe {
            libc::waitid(
                libc::P_PID,
                pid as libc::id_t,
                &mut info,
                libc::WEXITED | libc::WNOWAIT,
            )
        };
        if result == 0 {
            let status = unsafe { info.si_status() };
            return Ok(if info.si_code == libc::CLD_EXITED {
                status
            } else {
                128 + status
            });
        }
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::Interrupted {
            return Err(error);
        }
    }
}

/// Checks the fence for a host_path session and opens its share root. The returned guard
/// keeps fence transitions out until the session's child has started.
async fn admit(
    state: &GuestState,
    share: &str,
    generation: u64,
    same_path: bool,
    deadline: Instant,
) -> Result<(OwnedRwLockReadGuard<Fence>, OwnedFd, Option<String>), OpenError> {
    let mut attempt_deadline = deadline;
    let mut retry_until = None;
    let mut backoff = Duration::from_millis(25);
    loop {
        let fence = timeout_at(attempt_deadline, state.fence())
            .await
            .map_err(|_| OpenError::new(ErrorCode::Busy, "the share fence is busy"))?;
        let Some(expected_inode) = fence.expected_inode(share, generation) else {
            return Err(OpenError::new(
                ErrorCode::CwdUnavailable,
                "the share is not committed at this generation",
            ));
        };
        let bind = if same_path {
            Some(
                fence
                    .verified_bind(share, generation)
                    .ok_or(CWD_UNAVAILABLE)?
                    .clone(),
            )
        } else {
            None
        };
        let mapped_path = bind.as_ref().map(|bind| bind.host_path.clone());
        let root = state.share_root().to_owned();
        let name = share.to_owned();
        let (fence, opened) = timeout_at(
            attempt_deadline,
            tokio::task::spawn_blocking(move || {
                let opened = match bind {
                    Some(bind) => expected_inode
                        .ok_or_else(|| io::Error::other("no committed inode"))
                        .and_then(|ino| bind.open(ino)),
                    None => open_share(&root, &name, expected_inode),
                };
                (fence, opened)
            }),
        )
        .await
        .map_err(|_| CWD_UNAVAILABLE)?
        .map_err(|_| CWD_UNAVAILABLE)?;
        match opened {
            Ok(root) => return Ok((fence, root, mapped_path)),
            // A committed share can briefly vanish while VirtioFS settles.
            Err(error) if !same_path && error.kind() == io::ErrorKind::NotFound => {
                drop(fence);
                let now = Instant::now();
                attempt_deadline = *retry_until.get_or_insert((now + SHARE_RETRY).min(deadline));
                if now + backoff >= attempt_deadline {
                    return Err(CWD_UNAVAILABLE);
                }
                sleep(backoff).await;
                backoff = (backoff * 2).min(Duration::from_millis(200));
            }
            Err(_) => return Err(CWD_UNAVAILABLE),
        }
    }
}

fn spawn(
    user: &GuestUser,
    open: &Open2,
    cwd: StrictCwd,
    leaf: Option<&Leaf>,
    #[cfg(test)] state: &GuestState,
) -> Result<(Child, SessionIo), OpenError> {
    let (status, status_writer) = status_pipe().map_err(|_| SPAWN_FAILED)?;
    let options = Spawn {
        pty: open.tty,
        new_session: true,
        strict_cwd: Some(cwd),
        env: open.env.clone(),
        term: Some(if open.tty { "xterm-256color" } else { "dumb" }),
        cgroup_procs: leaf.and_then(Leaf::procs_fd),
        cwd_status: Some(status_writer.as_raw_fd()),
        ..Spawn::default()
    };
    let mut command = session_command(user, &open.cmd, options).map_err(|_| SPAWN_FAILED)?;
    let master = if open.tty {
        let size = Dimensions {
            cols: open.cols,
            rows: open.rows,
        };
        let (master, slave) = openpty(&size).map_err(|_| SPAWN_FAILED)?;
        let slave = File::from(slave);
        let (input, output) = (
            slave.try_clone().map_err(|_| SPAWN_FAILED)?,
            slave.try_clone().map_err(|_| SPAWN_FAILED)?,
        );
        command
            .stdin(Stdio::from(input))
            .stdout(Stdio::from(output))
            .stderr(Stdio::from(slave));
        // Register first so a registration error cannot leave a spawned child.
        // SAFETY: master is nonblocking and the owned fd stays live and unchanged.
        Some(unsafe { AsyncFd::register(master) }.map_err(|_| SPAWN_FAILED)?)
    } else {
        let stdin = match open.stdin_mode() {
            StdinMode::Pipe => Stdio::piped(),
            StdinMode::Null => Stdio::null(),
        };
        command
            .stdin(stdin)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        None
    };
    #[cfg(test)]
    state.count_spawn();
    let spawned = command.spawn();
    // Close the parent's slave, share root, and status-writer copies before reading status.
    drop(command);
    drop(status_writer);
    let mut child = match spawned {
        Ok(child) => child,
        Err(_) if cwd_failed(&status) => return Err(CWD_UNAVAILABLE),
        Err(_) => return Err(SPAWN_FAILED),
    };
    let io = match master {
        Some(master) => SessionIo::Pty(master),
        None => match (child.stdout.take(), child.stderr.take()) {
            (Some(stdout), Some(stderr)) => SessionIo::Pipe {
                stdin: child.stdin.take(),
                stdout,
                stderr,
            },
            _ => return Err(SPAWN_FAILED),
        },
    };
    Ok((child, io))
}

/// A CLOEXEC pipe whose nonblocking read end learns whether the child failed in its strict
/// working directory rather than in exec.
fn status_pipe() -> io::Result<(OwnedFd, OwnedFd)> {
    let mut fds = [-1; 2];
    // SAFETY: fds has room for the two descriptors pipe2 returns.
    if unsafe { libc::pipe2(fds.as_mut_ptr(), libc::O_CLOEXEC | libc::O_NONBLOCK) } != 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: pipe2 returned two new descriptors.
    Ok(unsafe { (OwnedFd::from_raw_fd(fds[0]), OwnedFd::from_raw_fd(fds[1])) })
}

fn cwd_failed(status: &OwnedFd) -> bool {
    let mut byte = 0u8;
    // SAFETY: byte is writable for one byte; the descriptor is live.
    unsafe { libc::read(status.as_raw_fd(), (&raw mut byte).cast(), 1) == 1 }
}

#[derive(Debug, PartialEq, Eq)]
enum Outcome {
    Exited(i32),
    Incomplete(i32),
    Protocol(&'static str),
    /// The host went away; nothing more is written.
    Abort,
}

async fn run<R, W>(
    mut session: Started,
    open: &Open2,
    state: &GuestState,
    reader: &mut R,
    writer: &mut W,
) -> io::Result<()>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let opened = json!({
        "caps": state.caps(),
        "cgroup_reap": session.guard.leaf.is_some(),
        "guestd_boot_id": state.boot_id(),
    });
    let credit = AtomicU64::new(0);
    let (frames, queue) = mpsc::channel(OUTPUT_QUEUE);
    // OPENED and the initial credit precede every output frame.
    for frame in [
        Frame::Bytes(OPENED, encode(&opened)),
        Frame::Window(INITIAL_WINDOW.into()),
    ] {
        frames.try_send(frame).expect("a new queue has room");
    }
    let output = write_frames(writer, queue, &credit);
    tokio::pin!(output);
    let outcome = tokio::select! {
        biased;
        // The writer only returns early when the host stalled or the connection failed.
        _ = &mut output => None,
        outcome = drive(&mut session, open, reader, &frames, &credit) => Some(outcome),
    };
    session.guard.cleanup().await;
    let last = match outcome {
        Some(Outcome::Exited(code)) => (EXIT, encode(&json!({"code": code}))),
        Some(Outcome::Incomplete(code)) => (
            ERROR,
            encode(&json!({
                "code": ErrorCode::OutputIncomplete,
                "exit_code": code,
                "message": "output did not finish after the process exited",
            })),
        ),
        Some(Outcome::Protocol(message)) => (
            ERROR,
            OpenError::new(ErrorCode::ProtocolError, message).payload(),
        ),
        Some(Outcome::Abort) | None => return Ok(()),
    };
    let (_, written) = tokio::join!(
        async move {
            let _ = frames.send(Frame::Bytes(last.0, last.1)).await;
        },
        output
    );
    written
}

fn encode(value: &Value) -> Vec<u8> {
    serde_json::to_vec(value).expect("JSON values serialize")
}

/// The session's only writer: each frame is written whole, or the connection is dropped.
async fn write_frames<W: AsyncWrite + Unpin>(
    writer: &mut W,
    mut queue: mpsc::Receiver<Frame>,
    credit: &AtomicU64,
) -> io::Result<()> {
    while let Some(frame) = queue.recv().await {
        let (kind, payload, grant) = match frame {
            Frame::Bytes(kind, payload) => (kind, payload, 0),
            Frame::Window(bytes) => (WINDOW, encode(&json!({"bytes": bytes})), bytes),
        };
        timeout(WRITE_STALL_TIMEOUT, write_frame(writer, kind, &payload))
            .await
            .map_err(|_| stalled())??;
        // A grant is spendable only once its frame has been written to the connection.
        if grant != 0 {
            credit
                .fetch_update(Ordering::AcqRel, Ordering::Acquire, |left| {
                    left.checked_add(grant)
                        .filter(|total| *total <= u64::from(INITIAL_WINDOW))
                })
                .map_err(|_| io::Error::other("invalid input credit"))?;
        }
    }
    timeout(WRITE_STALL_TIMEOUT, writer.shutdown())
        .await
        .map_err(|_| stalled())?
}

async fn drive<R: AsyncRead + Unpin>(
    session: &mut Started,
    open: &Open2,
    reader: &mut R,
    frames: &mpsc::Sender<Frame>,
    credit: &AtomicU64,
) -> Outcome {
    // At most a window's worth of DATA and one EOF can be queued. Empty frames are rejected.
    let (inputs, queued) = mpsc::unbounded_channel();
    let Started { guard, exited, io } = session;
    let (master, sink, source) = match io {
        SessionIo::Pty(master) => {
            let master = &*master;
            (Some(master), Sink::Pty(master), Source::Pty(master))
        }
        SessionIo::Pipe {
            stdin,
            stdout,
            stderr,
        } => (None, Sink::Pipe(stdin.take()), Source::Pipe(stdout, stderr)),
    };
    let control = Control {
        tty: open.tty,
        stdin: open.stdin_mode(),
        pid: guard.pid,
        master,
    };
    let output = async move {
        match source {
            Source::Pty(master) => forward_pty(master, frames).await,
            Source::Pipe(stdout, stderr) => {
                tokio::try_join!(
                    forward(stdout, DATA, frames),
                    forward(stderr, STDERR, frames)
                )?;
                Ok(())
            }
        }
    };
    let dispatch = dispatch(reader, &control, credit, inputs);
    let input = feed(sink, queued, frames);
    let wait = observe_exit(exited, guard.pid);
    tokio::pin!(output, dispatch, input, wait);
    let (mut input_done, mut output_done) = (false, false);
    let status = loop {
        tokio::select! {
            status = &mut wait => break status,
            outcome = &mut dispatch => return outcome,
            () = &mut input, if !input_done => input_done = true,
            result = &mut output, if !output_done => {
                if result.is_err() {
                    return Outcome::Abort;
                }
                output_done = true;
            }
        }
    };
    let Ok(code) = status else {
        return Outcome::Abort;
    };
    let drained = sleep(FINAL_OUTPUT_TIMEOUT);
    tokio::pin!(drained);
    while !output_done {
        tokio::select! {
            result = &mut output => {
                if result.is_err() {
                    return Outcome::Incomplete(code);
                }
                output_done = true;
            }
            // A descendant still holds an output descriptor: never report a clean EXIT.
            () = &mut drained => return Outcome::Incomplete(code),
            outcome = &mut dispatch => return outcome,
            () = &mut input, if !input_done => input_done = true,
        }
    }
    Outcome::Exited(code)
}

async fn forward<R: AsyncRead + Unpin>(
    reader: &mut R,
    kind: u8,
    frames: &mpsc::Sender<Frame>,
) -> io::Result<()> {
    let mut buffer = vec![0; READ_CHUNK];
    loop {
        let count = reader.read(&mut buffer).await?;
        if count == 0 {
            return Ok(());
        }
        frames
            .send(Frame::Bytes(kind, buffer[..count].to_vec()))
            .await
            .map_err(|_| io::ErrorKind::BrokenPipe)?;
    }
}

async fn forward_pty(master: &AsyncFd<OwnedFd>, frames: &mpsc::Sender<Frame>) -> io::Result<()> {
    let mut buffer = vec![0; READ_CHUNK];
    loop {
        let count = read_pty(master, &mut buffer).await?;
        if count == 0 {
            return Ok(());
        }
        frames
            .send(Frame::Bytes(DATA, buffer[..count].to_vec()))
            .await
            .map_err(|_| io::ErrorKind::BrokenPipe)?;
    }
}

enum Source<'a> {
    Pty(&'a AsyncFd<OwnedFd>),
    Pipe(
        &'a mut tokio::process::ChildStdout,
        &'a mut tokio::process::ChildStderr,
    ),
}

enum Input {
    Data(Vec<u8>),
    Eof,
}

/// Where host input goes. A sink that fails (EPIPE, or a closed terminal) turns into a
/// discard sink, which still consumes input so its credit returns to the host.
enum Sink<'a> {
    Pty(&'a AsyncFd<OwnedFd>),
    Pipe(Option<ChildStdin>),
}

impl Sink<'_> {
    async fn consume(&mut self, bytes: &[u8]) -> usize {
        let written = match self {
            Sink::Pty(master) => write_pty_chunk(master, bytes).await,
            Sink::Pipe(Some(stdin)) => stdin.write(bytes).await,
            Sink::Pipe(None) => return bytes.len(),
        };
        match written {
            Ok(count @ 1..) => count,
            _ => {
                self.close();
                bytes.len()
            }
        }
    }

    fn close(&mut self) {
        *self = Sink::Pipe(None);
    }
}

/// Writes queued input to the child, and returns consumed (or discarded) bytes as credit:
/// at most once per byte, in batches of `WINDOW_RETURN` or whenever the queue drains.
async fn feed(
    mut sink: Sink<'_>,
    mut queued: mpsc::UnboundedReceiver<Input>,
    frames: &mpsc::Sender<Frame>,
) {
    let mut consumed = 0u64;
    while let Some(input) = queued.recv().await {
        match input {
            Input::Data(bytes) => {
                let mut pending = bytes.as_slice();
                while !pending.is_empty() {
                    let count = sink.consume(pending).await;
                    pending = &pending[count..];
                    consumed += count as u64;
                    if consumed >= u64::from(WINDOW_RETURN) {
                        if frames.send(Frame::Window(consumed)).await.is_err() {
                            return;
                        }
                        consumed = 0;
                    }
                }
            }
            Input::Eof => sink.close(),
        }
        if consumed > 0 && queued.is_empty() {
            if frames.send(Frame::Window(consumed)).await.is_err() {
                return;
            }
            consumed = 0;
        }
    }
}

struct Control<'a> {
    tty: bool,
    stdin: StdinMode,
    pid: libc::pid_t,
    master: Option<&'a AsyncFd<OwnedFd>>,
}

/// Reads host frames. It never waits on the child, so SIGNAL and RESIZE take effect at once
/// even while input is backed up.
async fn dispatch<R: AsyncRead + Unpin>(
    reader: &mut R,
    control: &Control<'_>,
    credit: &AtomicU64,
    inputs: mpsc::UnboundedSender<Input>,
) -> Outcome {
    let mut eof = false;
    loop {
        let frame = match read_frame_with_limit(reader, INITIAL_WINDOW as usize).await {
            Ok(Some(frame)) => frame,
            Ok(None) => return Outcome::Abort,
            Err(error) if error.kind() == io::ErrorKind::InvalidData => {
                return Outcome::Protocol("frame exceeds the size limit");
            }
            Err(error) if error.kind() == io::ErrorKind::UnexpectedEof => {
                return Outcome::Protocol("incomplete frame");
            }
            Err(_) => return Outcome::Abort,
        };
        if let Err(message) = control.handle(frame.kind, frame.payload, &mut eof, credit, &inputs) {
            return Outcome::Protocol(message);
        }
    }
}

impl Control<'_> {
    fn handle(
        &self,
        kind: u8,
        payload: Vec<u8>,
        eof: &mut bool,
        credit: &AtomicU64,
        inputs: &mpsc::UnboundedSender<Input>,
    ) -> Result<(), &'static str> {
        match kind {
            DATA => {
                if payload.is_empty() {
                    return Err("empty DATA frame");
                }
                if *eof {
                    return Err("DATA after STDIN_EOF");
                }
                if !self.tty && self.stdin == StdinMode::Null {
                    return Err("DATA without a stdin pipe");
                }
                let len = payload.len() as u64;
                credit
                    .fetch_update(Ordering::AcqRel, Ordering::Acquire, |left| {
                        left.checked_sub(len)
                    })
                    .map_err(|_| "DATA exceeds the input window")?;
                let _ = inputs.send(Input::Data(payload));
            }
            STDIN_EOF => {
                if self.tty {
                    return Err("STDIN_EOF requires a pipe session");
                }
                if !payload.is_empty() || std::mem::replace(eof, true) {
                    return Err("invalid STDIN_EOF");
                }
                let _ = inputs.send(Input::Eof);
            }
            RESIZE => {
                let Some(master) = self.master else {
                    return Err("RESIZE requires a PTY session");
                };
                let size: Dimensions =
                    serde_json::from_slice(&payload).map_err(|_| "invalid RESIZE")?;
                size.check().map_err(|_| "invalid RESIZE")?;
                let size = window_size(&size);
                // SAFETY: master is a live PTY fd and size is valid for this ioctl.
                unsafe { libc::ioctl(master.as_raw_fd(), libc::TIOCSWINSZ, &size) };
            }
            SIGNAL => {
                let request: SignalRequest =
                    serde_json::from_slice(&payload).map_err(|_| "invalid SIGNAL")?;
                self.signal(request.sig);
            }
            _ => return Err("unexpected frame in an OPEN2 session"),
        }
        Ok(())
    }

    /// Delivers a gentle signal to the terminal's foreground group, or the session's own
    /// group. Never `cgroup.kill`: that is reserved for teardown.
    fn signal(&self, name: SignalName) {
        let signal = match name {
            SignalName::Int => libc::SIGINT,
            SignalName::Term => libc::SIGTERM,
            SignalName::Hup => libc::SIGHUP,
            SignalName::Quit => libc::SIGQUIT,
        };
        if let Some(master) = self.master {
            // SAFETY: master is a live PTY descriptor; kill() takes no pointers.
            let group = unsafe { libc::tcgetpgrp(master.as_raw_fd()) };
            if group > 0 && unsafe { libc::kill(-group, signal) } == 0 {
                return;
            }
        }
        // SAFETY: kill() takes no pointers; the child leads its own process group.
        unsafe { libc::kill(-self.pid, signal) };
    }
}

#[cfg(test)]
#[path = "open2_tests.rs"]
pub(crate) mod tests;
