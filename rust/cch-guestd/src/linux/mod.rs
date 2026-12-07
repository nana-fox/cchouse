mod browser_session;
mod chromium_pause;
mod control;
mod desktop;
mod ime;
mod pty;
mod scroll;
mod share;
mod user;
mod x11;

use std::{io, sync::Arc, time::Duration};

use tokio::{
    io::copy_bidirectional,
    net::TcpStream,
    sync::Semaphore,
    time::{sleep, timeout},
};
use tokio_vsock::{VMADDR_CID_ANY, VMADDR_CID_HOST, VsockAddr, VsockListener, VsockStream};

use crate::protocol::{CONTROL_PORT, PTY_PORT, SSH_PORT};
use user::GuestUser;

pub fn run() -> io::Result<()> {
    let user = Arc::new(GuestUser::load()?);
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?
        .block_on(async {
            let share_user = Arc::clone(&user);
            tokio::spawn(async move { share::mount_on_start(&share_user).await });
            let control_listen = listen(CONTROL_PORT)?;
            let pty_listen = listen(PTY_PORT)?;
            let ssh_listen = listen(SSH_PORT)?;
            let browser_listen = control::bind_open_url(&user)?;
            let control = Arc::new(control::Control::new(Arc::clone(&user))?);
            let pty_user = Arc::clone(&user);
            let vsock_control = Arc::clone(&control);
            tokio::try_join!(
                serve(control_listen, 8, move |stream| {
                    Arc::clone(&vsock_control).serve(stream)
                }),
                serve(pty_listen, 32, move |stream| {
                    pty::serve(Arc::clone(&pty_user), stream)
                }),
                serve(ssh_listen, 32, ssh),
                control.serve_open_url(browser_listen),
            )?;
            Ok(())
        })
}

fn listen(port: u32) -> io::Result<VsockListener> {
    VsockListener::bind(VsockAddr::new(VMADDR_CID_ANY, port))
}

async fn serve<F, Task>(listener: VsockListener, limit: usize, handler: F) -> io::Result<()>
where
    F: Fn(VsockStream) -> Task,
    Task: Future<Output = io::Result<()>> + Send + 'static,
{
    let slots = Arc::new(Semaphore::new(limit));
    loop {
        let (stream, peer) = match listener.accept().await {
            Ok(accepted) => accepted,
            Err(error)
                if matches!(
                    error.kind(),
                    io::ErrorKind::Interrupted | io::ErrorKind::ConnectionAborted
                ) =>
            {
                sleep(Duration::from_millis(10)).await;
                continue;
            }
            Err(error) => return Err(error),
        };
        // VMADDR_CID_ANY binds the device, but only the host may exercise its privileged services.
        if peer.cid() != VMADDR_CID_HOST {
            continue;
        }
        let Ok(slot) = Arc::clone(&slots).try_acquire_owned() else {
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
