// Adapted and modified for cchouse S1 from Claude Manager cm-netstack. See MODIFICATIONS.md.
//! Modified from cm-netstack. The only Internet dial uses a configured IPv4 literal.

mod codec;
mod error;
mod handshake;

use std::io;
use std::net::SocketAddrV4;
use std::pin::Pin;
use std::sync::{Arc, Weak};
use std::task::{Context, Poll};
use std::time::Duration;

use parking_lot::Mutex as SyncMutex;
use socket2::SockRef;
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::net::TcpStream;
use tokio::time::{Instant, timeout_at};

use self::error::{ConnectError, Stage};
use crate::config::ProxyConfig;

const CONNECT_TIMEOUT: Duration = Duration::from_secs(8);

pub(crate) async fn connect(
    proxy: &ProxyConfig,
    destination: SocketAddrV4,
) -> Result<TcpStream, ConnectError> {
    connect_until(proxy, destination, Instant::now() + CONNECT_TIMEOUT).await
}

/// Restores normal TCP close semantics (`FIN`) on ordinary retirement.
/// Dropping a stream without calling this keeps `SO_LINGER(0)` so revocation
/// aborts the upstream connection with an immediate `RST`.
pub(crate) fn clear_linger(stream: &TcpStream) {
    let _ = SockRef::from(stream).set_linger(None);
}

/// Weak handle to an in-flight candidate socket used for synchronous `FIN`
/// retirement when a sibling explicitly wins a race.
///
/// Intentionally has no `Drop` implementation: dropping a candidate on
/// revocation, abort, cancellation, or half-handshake failure leaves
/// `SO_LINGER(0)` intact so the upstream socket is aborted with `RST`.
#[derive(Clone, Default)]
pub(crate) struct StreamSlot(Arc<SyncMutex<Option<Weak<TcpStream>>>>);

impl StreamSlot {
    pub(crate) fn bind(&self, stream: &Arc<TcpStream>) {
        *self.0.lock() = Some(Arc::downgrade(stream));
    }

    pub(crate) fn clear(&self) {
        *self.0.lock() = None;
    }

    /// Restores normal `FIN` close semantics on the currently tracked socket.
    /// Call only in the synchronous winner-election poll branch right before
    /// dropping the losing candidate future (zero `.await` in between).
    pub(crate) fn clear_linger(&self) {
        if let Some(stream) = self.0.lock().take().and_then(|weak| weak.upgrade()) {
            clear_linger(&stream);
        }
    }
}

/// Owned `Arc<TcpStream>` adapter implementing `AsyncRead` / `AsyncWrite` so a
/// candidate future can be the sole strong owner while exposing a `Weak` handle
/// in `StreamSlot`.
pub(crate) struct SharedStream(Arc<TcpStream>);

impl SharedStream {
    pub(crate) fn from_arc(stream: Arc<TcpStream>) -> Self {
        Self(stream)
    }

    pub(crate) fn into_inner(self) -> TcpStream {
        Arc::try_unwrap(self.0).expect("candidate future is sole strong owner")
    }
}

impl AsyncRead for SharedStream {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        loop {
            match self.0.poll_read_ready(cx) {
                Poll::Pending => return Poll::Pending,
                Poll::Ready(Err(err)) => return Poll::Ready(Err(err)),
                Poll::Ready(Ok(())) => match self.0.try_read_buf(buf) {
                    Ok(_) => return Poll::Ready(Ok(())),
                    Err(ref err) if err.kind() == io::ErrorKind::WouldBlock => continue,
                    Err(err) => return Poll::Ready(Err(err)),
                },
            }
        }
    }
}

impl AsyncWrite for SharedStream {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        loop {
            match self.0.poll_write_ready(cx) {
                Poll::Pending => return Poll::Pending,
                Poll::Ready(Err(err)) => return Poll::Ready(Err(err)),
                Poll::Ready(Ok(())) => match self.0.try_write(buf) {
                    Ok(n) => return Poll::Ready(Ok(n)),
                    Err(ref err) if err.kind() == io::ErrorKind::WouldBlock => continue,
                    Err(err) => return Poll::Ready(Err(err)),
                },
            }
        }
    }

    fn poll_flush(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Poll::Ready(Ok(()))
    }

    fn poll_shutdown(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Poll::Ready(Ok(()))
    }
}

/// Connects through SOCKS5 while publishing a weak reference to `slot` right
/// after `SO_LINGER(0)` is armed. Half-handshake errors, timeouts, and
/// cancellations keep `SO_LINGER(0)` intact (`RST`); only an explicit winner
/// election may call `slot.clear_linger()` before dropping the loser.
pub(crate) async fn connect_tracked(
    proxy: &ProxyConfig,
    destination: SocketAddrV4,
    deadline: Instant,
    slot: &StreamSlot,
) -> Result<SharedStream, ConnectError> {
    timeout_at(deadline, async {
        let stream = TcpStream::connect(proxy.endpoint)
            .await
            .map_err(ConnectError::io(Stage::ProxyTcp))?;
        stream
            .set_nodelay(true)
            .map_err(ConnectError::io(Stage::ProxyTcp))?;
        SockRef::from(&stream)
            .set_linger(Some(Duration::ZERO))
            .map_err(ConnectError::io(Stage::ProxyTcp))?;
        let arc = Arc::new(stream);
        slot.bind(&arc);
        let mut shared = SharedStream(arc);
        handshake::negotiate(&mut shared, proxy.auth.as_ref()).await?;
        handshake::connect(&mut shared, destination).await?;
        Ok(shared)
    })
    .await
    .map_err(|_| ConnectError::Timeout(Stage::ConnectReply))?
}

pub(crate) async fn connect_until(
    proxy: &ProxyConfig,
    destination: SocketAddrV4,
    deadline: Instant,
) -> Result<TcpStream, ConnectError> {
    timeout_at(deadline, async {
        let stream = TcpStream::connect(proxy.endpoint)
            .await
            .map_err(ConnectError::io(Stage::ProxyTcp))?;
        let mut stream = stream;
        stream
            .set_nodelay(true)
            .map_err(ConnectError::io(Stage::ProxyTcp))?;
        // Drop also resets the host side when a pending or active task is revoked.
        SockRef::from(&stream)
            .set_linger(Some(Duration::ZERO))
            .map_err(ConnectError::io(Stage::ProxyTcp))?;
        if let Err(error) = handshake::negotiate(&mut stream, proxy.auth.as_ref()).await {
            if !error.is_auth_failure() {
                clear_linger(&stream);
            }
            return Err(error);
        }
        if let Err(error) = handshake::connect(&mut stream, destination).await {
            clear_linger(&stream);
            return Err(error);
        }
        Ok(stream)
    })
    .await
    .map_err(|_| ConnectError::Timeout(Stage::ConnectReply))?
}
