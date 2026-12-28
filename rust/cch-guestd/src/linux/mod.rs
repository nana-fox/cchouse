mod appearance;
mod binds;
mod browser_session;
mod cgroup;
mod chromium_pause;
mod chromium_policy;
mod clipboard_image;
mod control;
mod desktop;
mod desktop_apps;
mod digest;
mod fs_safe;
mod geo;
mod gitconfig;
mod ime;
mod open2;
mod plugins;
mod pty;
mod refresh;
mod scroll;
mod share;
mod state;
mod user;
mod x11;

use std::{io, sync::Arc, time::Duration};

use tokio::{
    io::{AsyncRead, AsyncWrite, copy_bidirectional},
    net::TcpStream,
    sync::Semaphore,
    time::{sleep, timeout},
};
use tokio_vsock::{VMADDR_CID_ANY, VMADDR_CID_HOST, VsockAddr, VsockListener, VsockStream};

use crate::protocol::{CONTROL_PORT, ErrorCode, OpenError, PTY_PORT, SSH_PORT};
use state::GuestState;
use user::GuestUser;

/// Concurrent "busy" replies on port 1025 once all session slots are taken.
const BUSY_REPLIES: usize = 8;
/// Absolute bound on writing one "busy" reply.
const BUSY_DEADLINE: Duration = Duration::from_secs(1);

pub fn run() -> io::Result<()> {
    let user = Arc::new(GuestUser::load()?);
    // The existing session cgroup self-test precedes session admission.
    let state = Arc::new(GuestState::new(user.home.clone())?);
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?
        .block_on(async {
            let maintenance = desktop_apps::maintenance();
            if !maintenance {
                chromium_policy::ensure_start_page();
            }
            refresh::refresh_stock_files(&user, maintenance);
            if !maintenance {
                chromium_policy::ensure_managed_policy();
                let share_user = Arc::clone(&user);
                tokio::spawn(async move { share::mount_on_start(&share_user).await });
                state.plugins.start(user.home.clone());
            }
            let control_listen = listen(CONTROL_PORT)?;
            let control = Arc::new(control::Control::new(
                Arc::clone(&user),
                Arc::clone(&state),
                maintenance,
            )?);
            if maintenance {
                return serve(
                    control_listen, 8, move |stream| Arc::clone(&control).serve(stream),
                    None::<fn(VsockStream)>,
                ).await;
            }
            let pty_listen = listen(PTY_PORT)?;
            let ssh_listen = listen(SSH_PORT)?;
            let browser_listen = control::bind_open_url(&user)?;
            let pty_user = Arc::clone(&user);
            let vsock_control = Arc::clone(&control);
            let busy = Arc::new(Semaphore::new(BUSY_REPLIES));
            tokio::try_join!(
                serve(
                    control_listen,
                    8,
                    move |stream| Arc::clone(&vsock_control).serve(stream),
                    None::<fn(VsockStream)>,
                ),
                serve(
                    pty_listen,
                    32,
                    move |stream| pty::serve(Arc::clone(&pty_user), Arc::clone(&state), stream),
                    Some(move |stream| reject_busy(&busy, stream)),
                ),
                serve(ssh_listen, 32, ssh, None::<fn(VsockStream)>),
                control.serve_open_url(browser_listen),
            )?;
            Ok(())
        })
}

fn listen(port: u32) -> io::Result<VsockListener> {
    VsockListener::bind(VsockAddr::new(VMADDR_CID_ANY, port))
}

/// A source of accepted host connections; `None` skips a connection that must be ignored.
trait Listener {
    type Stream: AsyncRead + AsyncWrite + Unpin + Send + 'static;
    async fn next(&mut self) -> io::Result<Option<Self::Stream>>;
}

impl Listener for VsockListener {
    type Stream = VsockStream;

    async fn next(&mut self) -> io::Result<Option<VsockStream>> {
        match self.accept().await {
            // VMADDR_CID_ANY binds the device, but only the host may exercise its privileged services.
            Ok((stream, peer)) => Ok((peer.cid() == VMADDR_CID_HOST).then_some(stream)),
            Err(error)
                if matches!(
                    error.kind(),
                    io::ErrorKind::Interrupted | io::ErrorKind::ConnectionAborted
                ) =>
            {
                sleep(Duration::from_millis(10)).await;
                Ok(None)
            }
            Err(error) => Err(error),
        }
    }
}

/// Serves up to `limit` connections at once. With every slot taken, `on_full` gets the
/// connection, otherwise it is dropped. Neither path blocks the accept loop.
async fn serve<L, F, Task, Full>(
    mut listener: L,
    limit: usize,
    handler: F,
    on_full: Option<Full>,
) -> io::Result<()>
where
    L: Listener,
    F: Fn(L::Stream) -> Task,
    Task: Future<Output = io::Result<()>> + Send + 'static,
    Full: Fn(L::Stream),
{
    let slots = Arc::new(Semaphore::new(limit));
    loop {
        let Some(stream) = listener.next().await? else {
            continue;
        };
        let Ok(slot) = Arc::clone(&slots).try_acquire_owned() else {
            if let Some(on_full) = &on_full {
                on_full(stream);
            }
            continue;
        };
        let task = handler(stream);
        tokio::spawn(async move {
            let _slot = slot;
            // Do not log request data, terminal buffers, clipboard text, or OAuth URLs.
            let _ = task.await;
        });
    }
}

/// Tells a host that all session slots are taken, from a bounded pool of reply tasks.
/// When that pool is also full, the connection is dropped at once.
fn reject_busy<S>(replies: &Arc<Semaphore>, mut stream: S)
where
    S: AsyncWrite + Unpin + Send + 'static,
{
    let Ok(reply) = Arc::clone(replies).try_acquire_owned() else {
        return;
    };
    tokio::spawn(async move {
        let _reply = reply;
        let busy = OpenError::new(ErrorCode::Busy, "all session slots are in use");
        let _ = timeout(BUSY_DEADLINE, open2::refuse(&mut stream, busy)).await;
    });
}

async fn ssh(mut stream: VsockStream) -> io::Result<()> {
    let mut sshd = timeout(
        Duration::from_secs(3),
        TcpStream::connect((std::net::Ipv4Addr::LOCALHOST, 22)),
    )
    .await
    .map_err(io::Error::other)??;
    copy_bidirectional(&mut stream, &mut sshd).await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::{ERROR, read_frame};
    use tokio::{
        io::{DuplexStream, duplex},
        sync::{Notify, mpsc},
        time::Instant,
    };

    struct Queue(mpsc::UnboundedReceiver<DuplexStream>);

    impl Listener for Queue {
        type Stream = DuplexStream;

        async fn next(&mut self) -> io::Result<Option<DuplexStream>> {
            self.0
                .recv()
                .await
                .map(Some)
                .ok_or_else(|| io::Error::other("test listener closed"))
        }
    }

    #[tokio::test]
    async fn full_session_port_replies_busy_and_drops_once_replies_saturate() {
        let (connect, accepted) = mpsc::unbounded_channel();
        let release = Arc::new(Notify::new());
        let replies = Arc::new(Semaphore::new(1));
        let server = {
            let (release, replies) = (Arc::clone(&release), Arc::clone(&replies));
            tokio::spawn(serve(
                Queue(accepted),
                1,
                move |stream| {
                    let release = Arc::clone(&release);
                    async move {
                        release.notified().await;
                        drop(stream);
                        Ok(())
                    }
                },
                Some(move |stream| reject_busy(&replies, stream)),
            ))
        };
        let pair = |size| {
            let (host, guest) = duplex(size);
            connect.send(guest).unwrap();
            host
        };
        let _held = pair(1024);

        // The only slot is taken: the next host learns why, then the connection closes.
        let mut busy = pair(1024);
        let frame = timeout(Duration::from_secs(1), read_frame(&mut busy))
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(frame.kind, ERROR);
        let error: serde_json::Value = serde_json::from_slice(&frame.payload).unwrap();
        assert_eq!(error["code"], "busy");
        assert!(read_frame(&mut busy).await.unwrap().is_none());

        // A host that never reads occupies the only reply task, for at most the deadline.
        let stalled = pair(1);
        sleep(Duration::from_millis(50)).await;
        let started = Instant::now();
        let mut dropped = pair(1024);
        assert!(
            timeout(Duration::from_millis(500), read_frame(&mut dropped))
                .await
                .unwrap()
                .unwrap()
                .is_none(),
            "a saturated reply pool must drop the connection at once"
        );
        assert!(started.elapsed() < Duration::from_millis(500));
        let _permit = timeout(BUSY_DEADLINE * 2, replies.acquire())
            .await
            .expect("the stalled reply outlived its deadline")
            .unwrap();
        drop(stalled);
        release.notify_one();
        server.abort();
    }
}
