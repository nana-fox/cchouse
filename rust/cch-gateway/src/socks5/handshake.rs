// Adapted and modified for cchouse S1 from Claude Manager cm-netstack. See MODIFICATIONS.md.
//! The SOCKS5 exchange over an already connected stream.

use std::net::SocketAddrV4;

use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

use super::codec::{self, BoundAddress};
use super::error::{ConnectError, Stage};
use crate::config::ProxyAuth;

/// Method negotiation plus RFC 1929 authentication when credentials are configured.
pub(crate) async fn negotiate<S>(
    stream: &mut S,
    auth: Option<&ProxyAuth>,
) -> Result<(), ConnectError>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let io = || ConnectError::io(Stage::Handshake);
    let method = if auth.is_some() {
        codec::METHOD_PASSWORD
    } else {
        codec::METHOD_NO_AUTH
    };
    stream
        .write_all(&codec::greeting(method))
        .await
        .map_err(io())?;
    let mut reply = [0u8; 2];
    stream.read_exact(&mut reply).await.map_err(io())?;
    codec::check_method_selection(reply, method)?;

    if let Some(auth) = auth {
        let request = codec::password_request(&auth.username, &auth.password)?;
        stream.write_all(&request).await.map_err(io())?;
        stream.read_exact(&mut reply).await.map_err(io())?;
        codec::check_password_reply(reply)?;
    }
    Ok(())
}

/// Sends CONNECT and consumes the complete reply, including the variable-length
/// bound address, so the stream is positioned at the first relayed byte.
pub(crate) async fn connect<S>(stream: &mut S, target: SocketAddrV4) -> Result<(), ConnectError>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let io = || ConnectError::io(Stage::ConnectReply);
    stream
        .write_all(&codec::connect_request(target))
        .await
        .map_err(io())?;

    let mut head = [0u8; 4];
    stream.read_exact(&mut head).await.map_err(io())?;
    let bound_len = match codec::parse_reply_head(head)? {
        BoundAddress::Fixed(len) => len,
        BoundAddress::Domain => {
            let mut len = [0u8; 1];
            stream.read_exact(&mut len).await.map_err(io())?;
            usize::from(len[0]) + 2
        }
    };
    let mut bound = [0u8; 255 + 2];
    stream
        .read_exact(&mut bound[..bound_len])
        .await
        .map_err(io())?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use std::net::Ipv4Addr;

    use tokio::io::{AsyncReadExt, AsyncWriteExt, DuplexStream, duplex};
    use zeroize::Zeroizing;

    use super::*;
    use crate::socks5::error::Rep;

    fn target() -> SocketAddrV4 {
        SocketAddrV4::new(Ipv4Addr::new(1, 2, 3, 4), 443)
    }

    fn credentials() -> ProxyAuth {
        ProxyAuth {
            username: "user".into(),
            password: Zeroizing::new("secret".into()),
        }
    }

    async fn expect_bytes(server: &mut DuplexStream, expected: &[u8]) {
        let mut received = vec![0u8; expected.len()];
        server
            .read_exact(&mut received)
            .await
            .expect("client sent bytes");
        assert_eq!(received, expected);
    }

    #[tokio::test]
    async fn no_auth_handshake_then_connect_with_ipv4_bound_address() {
        let (mut client, mut server) = duplex(1024);
        let proxy = tokio::spawn(async move {
            expect_bytes(&mut server, &[5, 1, 0]).await;
            server.write_all(&[5, 0]).await.expect("write");
            expect_bytes(&mut server, &[5, 1, 0, 1, 1, 2, 3, 4, 1, 187]).await;
            server
                .write_all(&[5, 0, 0, 1, 9, 9, 9, 9, 0, 80, b'x'])
                .await
                .expect("write");
            server
        });
        negotiate(&mut client, None).await.expect("negotiated");
        connect(&mut client, target()).await.expect("connected");
        let mut first = [0u8; 1];
        client.read_exact(&mut first).await.expect("relayed byte");
        assert_eq!(&first, b"x", "reply consumed exactly");
        drop(proxy.await);
    }

    #[tokio::test]
    async fn password_handshake_sends_credentials() {
        let (mut client, mut server) = duplex(1024);
        let proxy = tokio::spawn(async move {
            expect_bytes(&mut server, &[5, 1, 2]).await;
            server.write_all(&[5, 2]).await.expect("write");
            expect_bytes(&mut server, b"\x01\x04user\x06secret").await;
            server.write_all(&[1, 0]).await.expect("write");
            server
        });
        negotiate(&mut client, Some(&credentials()))
            .await
            .expect("authenticated");
        drop(proxy.await);
    }

    #[tokio::test]
    async fn rejected_credentials() {
        let (mut client, mut server) = duplex(1024);
        let proxy = tokio::spawn(async move {
            expect_bytes(&mut server, &[5, 1, 2]).await;
            server.write_all(&[5, 2]).await.expect("write");
            let mut request = [0u8; 13];
            server.read_exact(&mut request).await.expect("auth request");
            server.write_all(&[1, 1]).await.expect("write");
            server
        });
        let result = negotiate(&mut client, Some(&credentials())).await;
        assert!(matches!(result, Err(ConnectError::AuthRejected)));
        drop(proxy.await);
    }

    #[tokio::test]
    async fn proxy_closing_mid_handshake_is_an_io_error_in_the_handshake_stage() {
        let (mut client, mut server) = duplex(1024);
        let proxy = tokio::spawn(async move {
            expect_bytes(&mut server, &[5, 1, 0]).await;
            drop(server);
        });
        let result = negotiate(&mut client, None).await;
        assert!(matches!(
            result,
            Err(ConnectError::ProxyIo {
                stage: Stage::Handshake,
                ..
            })
        ));
        drop(proxy.await);
    }

    #[tokio::test]
    async fn every_bound_address_type_is_consumed() {
        let replies: [&[u8]; 3] = [
            &[5, 0, 0, 1, 10, 0, 0, 1, 0, 80],
            &[
                5, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 80,
            ],
            &[5, 0, 0, 3, 4, b'h', b'o', b's', b't', 0, 80],
        ];
        for reply in replies {
            let (mut client, mut server) = duplex(1024);
            let mut wire = reply.to_vec();
            wire.push(b'!');
            let proxy = tokio::spawn(async move {
                let mut request = [0u8; 10];
                server.read_exact(&mut request).await.expect("request");
                server.write_all(&wire).await.expect("write");
                server
            });
            connect(&mut client, target()).await.expect("connected");
            let mut next = [0u8; 1];
            client.read_exact(&mut next).await.expect("payload");
            assert_eq!(&next, b"!");
            drop(proxy.await);
        }
    }

    #[tokio::test]
    async fn failure_codes_surface_as_replies() {
        for code in 1..=8u8 {
            let (mut client, mut server) = duplex(1024);
            let proxy = tokio::spawn(async move {
                let mut request = [0u8; 10];
                server.read_exact(&mut request).await.expect("request");
                server
                    .write_all(&[5, code, 0, 1, 0, 0, 0, 0, 0, 0])
                    .await
                    .expect("write");
                server
            });
            let result = connect(&mut client, target()).await;
            assert!(
                matches!(result, Err(ConnectError::Reply(rep)) if rep == Rep::from_code(code).expect("failure code"))
            );
            drop(proxy.await);
        }
    }
}
