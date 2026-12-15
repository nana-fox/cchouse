// Adapted and modified for cchouse S1 from Claude Manager cm-netstack. See MODIFICATIONS.md.
//! Modified from cm-netstack. The only Internet dial uses a configured IPv4 literal.

mod codec;
mod error;
mod handshake;

use std::net::SocketAddrV4;
use std::time::Duration;

use socket2::SockRef;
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
            clear_linger(&stream);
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
