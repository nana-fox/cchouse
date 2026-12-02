// Adapted and modified for cchouse S1 from Claude Manager cm-netstack. See MODIFICATIONS.md.
//! One frame per datagram over an `AF_UNIX`/`SOCK_DGRAM` socket, as used by
//! Virtualization.framework's file-handle network attachment.

use std::io;
use std::os::fd::OwnedFd;
use std::os::unix::net::UnixDatagram as StdDatagram;
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use bytes::Bytes;
use socket2::{Domain, SockRef, Type};
use tokio::net::UnixDatagram;

use super::{ETHERNET_HEADER_LEN, Frame, FrameLink, FrameSink, FrameSource};

const SEND_BUFFER: usize = 1 << 20;
// Apple requires the receive buffer to be at least twice the send buffer; 4x is recommended.
const RECV_BUFFER: usize = 4 << 20;
/// Slack beyond the largest valid frame, so oversized datagrams are recognisable.
const RECV_SLACK: usize = 64;
const RETRY_FIRST: Duration = Duration::from_micros(50);
const RETRY_MAX: Duration = Duration::from_millis(2);

fn tune(socket: &StdDatagram) -> io::Result<()> {
    let sock = SockRef::from(socket);
    if sock.r#type()? != Type::DGRAM || sock.local_addr()?.domain() != Domain::UNIX {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "expected AF_UNIX SOCK_DGRAM",
        ));
    }
    socket.peer_addr()?;
    // Darwin may clamp the requested limits. Verify the actual ratio after setting them.
    sock.set_send_buffer_size(SEND_BUFFER)?;
    sock.set_recv_buffer_size(RECV_BUFFER)?;
    if sock.recv_buffer_size()? < 2 * sock.send_buffer_size()? {
        return Err(io::Error::other(
            "socket receive buffer must be at least twice the send buffer",
        ));
    }
    Ok(())
}

pub(crate) fn socket_pair() -> io::Result<(StdDatagram, StdDatagram)> {
    let (gateway, guest) = StdDatagram::pair()?;
    tune(&gateway)?;
    tune(&guest)?;
    Ok((gateway, guest))
}

impl FrameLink {
    /// Wraps one end of a datagram socket pair. Must be called inside a Tokio runtime.
    pub fn unix_datagram(fd: OwnedFd, mtu: u16) -> io::Result<Self> {
        let socket = StdDatagram::from(fd);
        tune(&socket)?;
        socket.set_nonblocking(true)?;
        let socket = Arc::new(UnixDatagram::from_std(socket)?);
        let buffer_len = usize::from(mtu) + ETHERNET_HEADER_LEN + RECV_SLACK;
        Ok(Self {
            source: Box::new(DatagramSource {
                socket: Arc::clone(&socket),
                buffer: vec![0; buffer_len],
            }),
            sink: Box::new(DatagramSink {
                socket,
                #[cfg(test)]
                retries: 0,
            }),
            mtu,
        })
    }
}

struct DatagramSource {
    socket: Arc<UnixDatagram>,
    buffer: Vec<u8>,
}

#[async_trait]
impl FrameSource for DatagramSource {
    async fn recv(&mut self) -> io::Result<Frame> {
        // Oversized datagrams are truncated to the buffer and dropped later as too long.
        let len = self.socket.recv(&mut self.buffer).await?;
        if len == 0 {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "frame socket closed",
            ));
        }
        Ok(Bytes::copy_from_slice(&self.buffer[..len]))
    }
}

struct DatagramSink {
    socket: Arc<UnixDatagram>,
    #[cfg(test)]
    retries: u64,
}

#[async_trait]
impl FrameSink for DatagramSink {
    async fn send(&mut self, frame: Frame) -> io::Result<()> {
        // macOS reports a full peer buffer as ENOBUFS right away, even on non-blocking
        // sockets, and kqueue writability does not signal when it drains. Keep the
        // frame and retry with a short, capped backoff.
        let mut delay = RETRY_FIRST;
        loop {
            match self.socket.send(&frame).await {
                Ok(_) => return Ok(()),
                Err(error) if error.raw_os_error() == Some(libc::ENOBUFS) => {
                    #[cfg(test)]
                    {
                        self.retries += 1;
                    }
                    tokio::time::sleep(delay).await;
                    delay = (delay * 2).min(RETRY_MAX);
                }
                Err(error) => return Err(error),
            }
        }
    }

    #[cfg(test)]
    fn retries(&self) -> u64 {
        self.retries
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pair() -> (FrameLink, StdDatagram) {
        let (ours, peer) = StdDatagram::pair().expect("socket pair");
        let link = FrameLink::unix_datagram(OwnedFd::from(ours), 1500).expect("link");
        peer.set_nonblocking(true).expect("non-blocking peer");
        (link, peer)
    }

    #[tokio::test]
    async fn carries_one_frame_per_datagram_both_ways() {
        let (mut link, peer) = pair();
        peer.send(&[1u8; 60]).expect("peer send");
        let frame = link.source.recv().await.expect("frame");
        assert_eq!(frame.as_ref(), [1u8; 60]);

        link.sink
            .send(Bytes::from_static(&[2u8; 1514]))
            .await
            .expect("send");
        let mut buffer = [0u8; 2048];
        let len = peer.recv(&mut buffer).expect("peer recv");
        assert_eq!(&buffer[..len], [2u8; 1514]);
    }

    #[tokio::test]
    async fn oversized_datagrams_arrive_longer_than_any_valid_frame() {
        let (mut link, peer) = pair();
        SockRef::from(&peer)
            .set_send_buffer_size(8192)
            .expect("peer buffer");
        peer.send(&[3u8; 4000]).expect("peer send");
        let frame = link.source.recv().await.expect("frame");
        assert!(frame.len() > 1514);
    }

    #[tokio::test]
    async fn a_full_peer_is_retried_until_it_drains() {
        let (link, peer) = pair();
        SockRef::from(&peer)
            .set_recv_buffer_size(8 * 1024)
            .expect("small peer buffer");
        let mut sink = link.sink;
        let frames = 200;
        let sender = tokio::spawn(async move {
            for _ in 0..frames {
                sink.send(Bytes::from_static(&[7u8; 1400]))
                    .await
                    .expect("eventually sent");
            }
            sink
        });
        tokio::time::sleep(Duration::from_millis(20)).await;
        let mut buffer = [0u8; 2048];
        let mut received = 0;
        while received < frames {
            match peer.recv(&mut buffer) {
                Ok(len) => {
                    assert_eq!(len, 1400);
                    received += 1;
                }
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                    tokio::time::sleep(Duration::from_millis(1)).await;
                }
                Err(error) => panic!("peer receive failed: {error}"),
            }
        }
        let sink = sender.await.expect("sender finished");
        assert!(sink.retries() > 0, "the peer never filled up");
    }

    // kqueue reports no readiness for a datagram socket whose peer closed, so the
    // closed peer is noticed on the next send.
    #[tokio::test]
    async fn a_closed_peer_fails_the_next_send() {
        let (mut link, peer) = pair();
        drop(peer);
        assert!(
            link.sink
                .send(Bytes::from_static(&[0u8; 60]))
                .await
                .is_err()
        );
    }

    #[test]
    fn rejects_stream_sockets() {
        let (ours, _peer) = std::os::unix::net::UnixStream::pair().expect("pair");
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .expect("runtime");
        let _guard = runtime.enter();
        let error = FrameLink::unix_datagram(OwnedFd::from(ours), 1500).expect_err("stream fd");
        assert_eq!(error.kind(), io::ErrorKind::InvalidInput);
    }
}
