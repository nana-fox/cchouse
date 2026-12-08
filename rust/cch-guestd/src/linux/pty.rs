use std::{
    fs::File,
    io,
    os::{
        fd::{AsRawFd, FromRawFd, OwnedFd},
        unix::{process::CommandExt, process::ExitStatusExt},
    },
    path::PathBuf,
    process::{ExitStatus, Stdio},
    ptr,
    sync::Arc,
    time::Duration,
};

use serde_json::json;
use tokio::{
    io::{AsyncRead, AsyncWrite, AsyncWriteExt, split, unix::AsyncFd},
    process::{Child, Command},
    time::{Instant, timeout, timeout_at},
};

use super::{
    open2,
    state::GuestState,
    user::{GuestUser, Spawn},
};
use crate::protocol::{
    DATA, Dimensions, ERROR, EXIT, ErrorCode, MAX_FRAME, OPEN, OPEN2, OpenError, PtyOpen, RESIZE,
    invalid, read_frame, read_frame_kind, read_frame_payload, write_frame,
};

const OPEN_TIMEOUT: Duration = Duration::from_secs(8);
const FINAL_OUTPUT_TIMEOUT: Duration = Duration::from_secs(2);

pub(crate) async fn serve<S>(
    user: Arc<GuestUser>,
    state: Arc<GuestState>,
    stream: S,
) -> io::Result<()>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let (mut reader, mut writer) = split(stream);
    let deadline = Instant::now() + OPEN_TIMEOUT;
    let kind = match timeout_at(deadline, read_frame_kind(&mut reader)).await {
        Ok(Ok(Some(kind @ (OPEN | OPEN2)))) => kind,
        _ => return error_frame(&mut writer, "invalid or missing PTY OPEN").await,
    };
    let payload = match timeout_at(deadline, read_frame_payload(&mut reader, MAX_FRAME)).await {
        Ok(Ok(payload)) => payload,
        _ if kind == OPEN2 => {
            return open2::refuse(
                &mut writer,
                OpenError::new(ErrorCode::ProtocolError, "invalid OPEN2 frame"),
            )
            .await;
        }
        _ => return error_frame(&mut writer, "invalid or missing PTY OPEN").await,
    };
    if kind == OPEN2 {
        return open2::serve(user, state, &payload, &mut reader, &mut writer).await;
    }
    let initial: io::Result<PtyOpen> = (|| {
        let open: PtyOpen = serde_json::from_slice(&payload)?;
        open.size.check()?;
        Ok(open)
    })();
    let open = match initial {
        Ok(open) => open,
        _ => return error_frame(&mut writer, "invalid or missing PTY OPEN").await,
    };
    #[cfg(test)]
    state.count_spawn();
    let (master, mut child) = match spawn(&user, open) {
        Ok(session) => session,
        Err(_) => return error_frame(&mut writer, "PTY process could not start").await,
    };
    let outcome = drive(&master, &mut child, &mut reader, &mut writer).await;
    match outcome {
        Ok(Some(status)) => {
            let code = status
                .code()
                .or_else(|| status.signal().map(|signal| 128 + signal))
                .unwrap_or(1);
            let payload = serde_json::to_vec(&json!({"code": code}))?;
            write_frame(&mut writer, EXIT, &payload).await?;
            writer.shutdown().await
        }
        other => {
            if let Some(pid) = child.id() {
                // SAFETY: this child entered a new session and has not been reaped.
                // Kill the session's initial process group on disconnect or protocol error.
                unsafe { libc::kill(-(pid as libc::pid_t), libc::SIGKILL) };
            }
            drop(master);
            let _ = child.wait().await;
            other.map(|_| ())
        }
    }
}

fn spawn(user: &GuestUser, open: PtyOpen) -> io::Result<(AsyncFd<OwnedFd>, Child)> {
    let (master, slave) = openpty(&open.size)?;
    let slave = File::from(slave);
    let input = slave.try_clone()?;
    let output = slave.try_clone()?;
    let options = Spawn {
        pty: true,
        new_session: true,
        cwd: open
            .cwd
            .map(PathBuf::from)
            .filter(|path| path.is_absolute()),
        ..Spawn::default()
    };
    let mut command = session_command(user, &open.cmd, options)?;
    command
        .stdin(Stdio::from(input))
        .stdout(Stdio::from(output))
        .stderr(Stdio::from(slave));
    // Register the fd first so a registration error cannot leave a spawned child.
    // SAFETY: master is nonblocking and the owned fd stays live and unchanged.
    let master = unsafe { AsyncFd::register(master) }.map_err(io::Error::other)?;
    let child = command.spawn()?;
    Ok((master, child))
}

/// Runs `cmd`, or the user's login shell when it is empty.
pub(super) fn session_command(
    user: &GuestUser,
    cmd: &[String],
    options: Spawn,
) -> io::Result<Command> {
    if let Some((program, args)) = cmd.split_first() {
        let mut command = user.command(program, options)?;
        command.args(args);
        return Ok(command);
    }
    let mut command = user.command(&user.shell, options)?;
    let name = user
        .shell
        .file_name()
        .unwrap_or_else(|| std::ffi::OsStr::new("sh"));
    let mut login = std::ffi::OsString::from("-");
    login.push(name);
    command.as_std_mut().arg0(login);
    Ok(command)
}

pub(super) fn openpty(dimensions: &Dimensions) -> io::Result<(OwnedFd, OwnedFd)> {
    let mut master = -1;
    let mut slave = -1;
    let initial = window_size(dimensions);
    // SAFETY: both out pointers and the window size are valid for the duration of the call.
    if unsafe {
        libc::openpty(
            &mut master,
            &mut slave,
            ptr::null_mut(),
            ptr::null(),
            &initial,
        )
    } < 0
    {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: successful openpty returned two new file descriptors.
    let master = unsafe { OwnedFd::from_raw_fd(master) };
    let slave = unsafe { OwnedFd::from_raw_fd(slave) };
    // The daemon spawns processes on one runtime thread. Set CLOEXEC before yielding.
    for fd in [&master, &slave] {
        if unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_SETFD, libc::FD_CLOEXEC) } < 0 {
            return Err(io::Error::last_os_error());
        }
    }
    let flags = unsafe { libc::fcntl(master.as_raw_fd(), libc::F_GETFL) };
    if flags < 0
        || unsafe { libc::fcntl(master.as_raw_fd(), libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0
    {
        return Err(io::Error::last_os_error());
    }
    Ok((master, slave))
}

pub(super) fn window_size(size: &Dimensions) -> libc::winsize {
    libc::winsize {
        ws_row: size.rows,
        ws_col: size.cols,
        ws_xpixel: 0,
        ws_ypixel: 0,
    }
}

async fn drive<R: AsyncRead + Unpin, W: AsyncWrite + Unpin>(
    master: &AsyncFd<OwnedFd>,
    child: &mut Child,
    reader: &mut R,
    writer: &mut W,
) -> io::Result<Option<ExitStatus>> {
    let input = drive_input(master, reader);
    let output = drive_output(master, writer);
    tokio::pin!(input, output);
    tokio::select! {
        result = child.wait() => {
            let status = result?;
            // If the host stops reading or another process retains the tty, close rather
            // than append EXIT after a partially written DATA frame.
            timeout(FINAL_OUTPUT_TIMEOUT, &mut output).await.map_err(io::Error::other)??;
            Ok(Some(status))
        }
        result = &mut input => result.map(|()| None),
        result = &mut output => {
            result?;
            tokio::select! {
                result = child.wait() => result.map(Some),
                result = &mut input => result.map(|()| None),
            }
        }
    }
}

async fn drive_input<R: AsyncRead + Unpin>(
    master: &AsyncFd<OwnedFd>,
    reader: &mut R,
) -> io::Result<()> {
    while let Some(frame) = read_frame(reader).await? {
        match frame.kind {
            DATA => write_pty(master, &frame.payload).await?,
            RESIZE => {
                let dimensions: Dimensions = serde_json::from_slice(&frame.payload)?;
                dimensions.check()?;
                let size = window_size(&dimensions);
                // SAFETY: master is a live PTY fd and size is valid for this ioctl.
                if unsafe { libc::ioctl(master.get_ref().as_raw_fd(), libc::TIOCSWINSZ, &size) } < 0
                {
                    return Err(io::Error::last_os_error());
                }
            }
            _ => return Err(invalid("unsupported PTY input frame")),
        }
    }
    Ok(())
}

async fn drive_output<W: AsyncWrite + Unpin>(
    master: &AsyncFd<OwnedFd>,
    writer: &mut W,
) -> io::Result<()> {
    let mut buffer = [0; 16 * 1024];
    loop {
        match read_pty(master, &mut buffer).await? {
            0 => return Ok(()),
            count => write_frame(writer, DATA, &buffer[..count]).await?,
        }
    }
}

/// Reads terminal output; 0 means every slave descriptor is closed.
pub(super) async fn read_pty(master: &AsyncFd<OwnedFd>, buffer: &mut [u8]) -> io::Result<usize> {
    loop {
        let mut ready = master.readable().await?;
        let result = ready.try_io(|fd| {
            // SAFETY: buffer is writable, and fd stays live through the call.
            let count = unsafe {
                libc::read(
                    fd.get_ref().as_raw_fd(),
                    buffer.as_mut_ptr().cast(),
                    buffer.len(),
                )
            };
            if count < 0 {
                Err(io::Error::last_os_error())
            } else {
                Ok(count as usize)
            }
        });
        match result {
            Ok(Ok(count)) => return Ok(count),
            // Linux PTYs report EIO when the last slave descriptor closes.
            Ok(Err(error)) if error.raw_os_error() == Some(libc::EIO) => return Ok(0),
            Ok(Err(error)) if error.kind() == io::ErrorKind::Interrupted => {}
            Ok(Err(error)) => return Err(error),
            Err(_) => {}
        }
    }
}

pub(super) async fn write_pty(master: &AsyncFd<OwnedFd>, mut bytes: &[u8]) -> io::Result<()> {
    while !bytes.is_empty() {
        let count = write_pty_chunk(master, bytes).await?;
        bytes = &bytes[count..];
    }
    Ok(())
}

pub(super) async fn write_pty_chunk(master: &AsyncFd<OwnedFd>, bytes: &[u8]) -> io::Result<usize> {
    loop {
        let mut ready = master.writable().await?;
        let result = ready.try_io(|fd| {
            // SAFETY: bytes is readable, and fd stays live through the call.
            let count = unsafe {
                libc::write(fd.get_ref().as_raw_fd(), bytes.as_ptr().cast(), bytes.len())
            };
            if count < 0 {
                Err(io::Error::last_os_error())
            } else {
                Ok(count as usize)
            }
        });
        match result {
            Ok(Ok(0)) => return Err(io::ErrorKind::WriteZero.into()),
            Ok(Ok(count)) => return Ok(count),
            Ok(Err(error)) if error.kind() == io::ErrorKind::Interrupted => {}
            Ok(Err(error)) => return Err(error),
            Err(_) => {}
        }
    }
}

async fn error_frame<W: AsyncWrite + Unpin>(
    writer: &mut W,
    message: &'static str,
) -> io::Result<()> {
    let payload = serde_json::to_vec(&json!({"message": message}))?;
    write_frame(writer, ERROR, &payload).await?;
    writer.shutdown().await
}
