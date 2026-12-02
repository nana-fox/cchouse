// Adapted and modified for cchouse S1 from Claude Manager cm-netstack. See MODIFICATIONS.md.
//! Modified from cm-netstack. The only Internet dial uses a configured IPv4 literal.

mod codec;
mod error;
mod handshake;

use std::net::SocketAddrV4;
use std::time::Duration;

use socket2::SockRef;
use tokio::net::TcpStream;
use tokio::time::timeout;

use self::error::{ConnectError, Stage};
use crate::config::ProxyConfig;

const CONNECT_TIMEOUT: Duration = Duration::from_secs(8);

pub(crate) async fn connect(
    proxy: &ProxyConfig,
    destination: SocketAddrV4,
) -> Result<TcpStream, ConnectError> {
    timeout(CONNECT_TIMEOUT, async {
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
        handshake::negotiate(&mut stream, proxy.auth.as_ref()).await?;
        handshake::connect(&mut stream, destination).await?;
        Ok(stream)
    })
    .await
    .map_err(|_| ConnectError::Timeout(Stage::ConnectReply))?
}
