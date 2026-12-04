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
    sync::{Notify, watch},
    time::Instant,
};

#[derive(Default)]
struct Progress {
    next_id: u64,
    waiting: BTreeMap<u64, Instant>,
    incoming: Option<Instant>,
}

pub(crate) struct Pending {
    pub(crate) since: Instant,
}

/// Business evidence belongs to a single upstream generation.
pub(crate) struct Activity {
    progress: Mutex<Progress>,
    changed: Arc<Notify>,
    incoming_tx: watch::Sender<Option<Instant>>,
}

impl Activity {
    pub(crate) fn new(changed: Arc<Notify>) -> Self {
        Self {
            progress: Mutex::default(),
            changed,
            incoming_tx: watch::channel(None).0,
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
            since: progress.incoming.unwrap_or(oldest).max(oldest),
        })
    }

    pub(crate) fn last_received_since(&self, start: Instant) -> Option<Instant> {
        self.progress.lock().incoming.filter(|&at| at >= start)
    }

    pub(crate) async fn wait_received_since(&self, start: Instant) -> Instant {
        let mut rx = self.incoming_tx.subscribe();
        let guard = rx
            .wait_for(|at| at.is_some_and(|t| t >= start))
            .await
            .expect("incoming_tx stays alive with Activity");
        guard.expect("incoming timestamp is Some")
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
            progress.waiting.insert(id, Instant::now());
            self.id = Some(id);
            self.activity.changed.notify_one();
        }
    }

    pub(crate) fn received(&mut self) {
        let now = Instant::now();
        let mut progress = self.activity.progress.lock();
        progress.incoming = Some(now);
        if let Some(id) = self.id.take() {
            progress.waiting.remove(&id);
        }
        self.activity.incoming_tx.send_replace(Some(now));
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
