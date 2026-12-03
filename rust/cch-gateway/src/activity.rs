use std::{
    collections::BTreeMap,
    io,
    pin::Pin,
    sync::Arc,
    task::{Context, Poll},
};

use parking_lot::Mutex;
use tokio::{
    io::{AsyncRead, AsyncWrite, ReadBuf},
    net::TcpStream,
    sync::Notify,
    time::Instant,
};

#[derive(Default)]
struct Progress {
    next_id: u64,
    period: u64,
    waiting: BTreeMap<u64, Instant>,
    incoming: Option<Instant>,
}

pub(crate) struct Pending {
    pub(crate) period: u64,
    pub(crate) since: Instant,
}

/// Business evidence belongs to a single upstream generation.
pub(crate) struct Activity {
    progress: Mutex<Progress>,
    changed: Arc<Notify>,
}

impl Activity {
    pub(crate) fn new(changed: Arc<Notify>) -> Self {
        Self {
            progress: Mutex::default(),
            changed,
        }
    }

    pub(crate) fn track(&self) -> Tracked<'_> {
        Tracked {
            activity: self,
            id: None,
        }
    }

    pub(crate) fn pending(&self) -> Option<Pending> {
        let progress = self.progress.lock();
        let oldest = *progress.waiting.first_key_value()?.1;
        Some(Pending {
            period: progress.period,
            since: progress.incoming.unwrap_or(oldest).max(oldest),
        })
    }

    pub(crate) fn received_since(&self, start: Instant) -> bool {
        self.progress.lock().incoming.is_some_and(|at| at >= start)
    }
}

pub(crate) struct Tracked<'a> {
    activity: &'a Activity,
    id: Option<u64>,
}

impl Tracked<'_> {
    pub(crate) fn waiting(&mut self) {
        if self.id.is_none() {
            let mut progress = self.activity.progress.lock();
            let id = progress.next_id;
            progress.next_id += 1;
            if progress.waiting.is_empty() {
                progress.period = id;
            }
            progress.waiting.insert(id, Instant::now());
            self.id = Some(id);
            self.activity.changed.notify_one();
        }
    }

    pub(crate) fn received(&mut self) {
        let mut progress = self.activity.progress.lock();
        progress.incoming = Some(Instant::now());
        if let Some(id) = self.id.take() {
            progress.waiting.remove(&id);
        }
        self.activity.changed.notify_one();
    }
}

impl Drop for Tracked<'_> {
    fn drop(&mut self) {
        if let Some(id) = self.id {
            self.activity.progress.lock().waiting.remove(&id);
            self.activity.changed.notify_one();
        }
    }
}

/// Observe real proxy stream bytes without changing copy_bidirectional's buffering or teardown.
pub(crate) struct Stream<'a> {
    inner: TcpStream,
    tracked: Tracked<'a>,
    can_receive: bool,
}

impl<'a> Stream<'a> {
    pub(crate) fn new(inner: TcpStream, activity: &'a Activity) -> Self {
        Self {
            inner,
            tracked: activity.track(),
            can_receive: true,
        }
    }
}

impl AsyncRead for Stream<'_> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let before = buf.filled().len();
        let could_receive = buf.remaining() > 0;
        let result = Pin::new(&mut self.inner).poll_read(cx, buf);
        if matches!(result, Poll::Ready(Ok(()))) && buf.filled().len() > before {
            self.tracked.received();
        } else if could_receive && matches!(result, Poll::Ready(_)) {
            // EOF/error ends the read side. It is not positive path evidence.
            self.can_receive = false;
            self.tracked = self.tracked.activity.track();
        }
        result
    }
}

impl AsyncWrite for Stream<'_> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bytes: &[u8],
    ) -> Poll<io::Result<usize>> {
        let result = Pin::new(&mut self.inner).poll_write(cx, bytes);
        if self.can_receive && matches!(result, Poll::Ready(Ok(count)) if count > 0) {
            self.tracked.waiting();
        }
        result
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}
