// Adapted and modified for cchouse S1 from Claude Manager cm-netstack. See MODIFICATIONS.md.
//! A smoltcp TCP socket seen as a tokio byte stream.

use std::io;
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};

use parking_lot::Mutex;
use smoltcp::socket::tcp;
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::sync::Notify;

use crate::core::{FlowId, LinkCore};

/// The guest side of a flow. Every read or write wakes the link runner so that
/// ACKs, window updates and data go out promptly.
pub(crate) struct SmolTcpStream {
    core: Arc<Mutex<LinkCore>>,
    id: FlowId,
    notify: Arc<Notify>,
    is_shut_down: bool,
}

impl SmolTcpStream {
    pub(crate) fn new(core: Arc<Mutex<LinkCore>>, id: FlowId, notify: Arc<Notify>) -> Self {
        Self {
            core,
            id,
            notify,
            is_shut_down: false,
        }
    }

    /// Resets the connection towards the guest.
    pub(crate) fn abort(&self) {
        if let Some(socket) = self.core.lock().guest_socket(self.id) {
            socket.abort();
        }
        self.notify.notify_one();
    }

    fn closed_error(&self) -> io::Error {
        if self.is_shut_down {
            io::ErrorKind::BrokenPipe.into()
        } else {
            io::ErrorKind::ConnectionReset.into()
        }
    }
}

impl AsyncRead for SmolTcpStream {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        if buf.remaining() == 0 {
            return Poll::Ready(Ok(()));
        }
        {
            let mut core = this.core.lock();
            let Some(socket) = core.guest_socket(this.id) else {
                return Poll::Ready(Err(io::ErrorKind::ConnectionReset.into()));
            };
            if socket.state() == tcp::State::SynReceived {
                socket.register_recv_waker(cx.waker());
                return Poll::Pending;
            }
            let read = socket.recv(|data| {
                let len = data.len().min(buf.remaining());
                buf.put_slice(&data[..len]);
                (len, len)
            });
            match read {
                Ok(0) => {
                    socket.register_recv_waker(cx.waker());
                    return Poll::Pending;
                }
                Ok(_) => {}
                // The guest sent FIN after all data: end of stream.
                Err(tcp::RecvError::Finished) => return Poll::Ready(Ok(())),
                Err(tcp::RecvError::InvalidState) => {
                    return Poll::Ready(Err(io::ErrorKind::ConnectionReset.into()));
                }
            }
        }
        this.notify.notify_one();
        Poll::Ready(Ok(()))
    }
}

impl AsyncWrite for SmolTcpStream {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        data: &[u8],
    ) -> Poll<io::Result<usize>> {
        let this = self.get_mut();
        if data.is_empty() {
            return Poll::Ready(Ok(0));
        }
        let written = {
            let mut core = this.core.lock();
            let Some(socket) = core.guest_socket(this.id) else {
                return Poll::Ready(Err(io::ErrorKind::ConnectionReset.into()));
            };
            if socket.state() == tcp::State::SynReceived {
                socket.register_send_waker(cx.waker());
                return Poll::Pending;
            }
            match socket.send_slice(data) {
                Ok(0) => {
                    // Send buffer full: the guest is not reading. Waiting here is
                    // what stops us from reading more from upstream.
                    socket.register_send_waker(cx.waker());
                    return Poll::Pending;
                }
                Ok(len) => len,
                Err(tcp::SendError::InvalidState) => {
                    return Poll::Ready(Err(this.closed_error()));
                }
            }
        };
        this.notify.notify_one();
        Poll::Ready(Ok(written))
    }

    fn poll_flush(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        // smoltcp owns the send buffer and transmits on its own schedule.
        Poll::Ready(Ok(()))
    }

    fn poll_shutdown(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        if let Some(socket) = this.core.lock().guest_socket(this.id) {
            socket.close();
        }
        this.is_shut_down = true;
        this.notify.notify_one();
        Poll::Ready(Ok(()))
    }
}
