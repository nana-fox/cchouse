use std::{
    collections::BTreeMap,
    io,
    pin::Pin,
    sync::Arc,
    task::{Context, Poll},
    time::Duration,
};

use parking_lot::Mutex;
use tokio::{
    io::{AsyncRead, AsyncWrite, ReadBuf},
    net::TcpStream,
    sync::{Notify, watch},
    time::Instant,
};

/// Consecutive zero-progress upstream failures required to trigger a cold
/// health confirmation even when individual flows end faster than `stall`.
/// Two isolated refusals stay quiet; three consecutive failures with zero
/// intervening upstream progress trigger confirmation without waiting for a
/// 2.5s live flow stall.
pub(crate) const FAST_FAIL_THRESHOLD: u32 = 3;
/// Maximum gap between consecutive fast failures before the streak resets.
pub(crate) const FAST_FAIL_WINDOW: Duration = Duration::from_secs(30);

#[derive(Default)]
struct Progress {
    next_id: u64,
    waiting: BTreeMap<u64, Instant>,
    incoming: Option<Instant>,
    fast_fail_count: u32,
    fast_fail_first: Option<Instant>,
    fast_fail_last: Option<Instant>,
    fast_fail_triggered: Option<Instant>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct FastFail {
    pub(crate) first: Instant,
    pub(crate) triggered: Instant,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Pending {
    pub(crate) since: Instant,
    pub(crate) fast_fail: Option<FastFail>,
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

    pub(crate) fn record_fast_failure(&self) {
        self.record_fast_failure_at(Instant::now());
    }

    fn record_fast_failure_at(&self, now: Instant) {
        let mut progress = self.progress.lock();
        let expired = progress.fast_fail_triggered.is_none()
            && progress
                .fast_fail_last
                .is_some_and(|last| now.saturating_duration_since(last) > FAST_FAIL_WINDOW);
        if expired || progress.fast_fail_count == 0 {
            progress.fast_fail_count = 1;
            progress.fast_fail_first = Some(now);
            progress.fast_fail_triggered = None;
        } else {
            progress.fast_fail_count = progress.fast_fail_count.saturating_add(1);
        }
        progress.fast_fail_last = Some(now);
        if progress.fast_fail_count >= FAST_FAIL_THRESHOLD && progress.fast_fail_triggered.is_none()
        {
            progress.fast_fail_triggered = Some(now);
            drop(progress);
            self.changed.notify_one();
        }
    }

    pub(crate) fn clear_fast_failures(&self) {
        let mut progress = self.progress.lock();
        progress.fast_fail_count = 0;
        progress.fast_fail_first = None;
        progress.fast_fail_last = None;
        progress.fast_fail_triggered = None;
    }

    pub(crate) fn pending(&self) -> Option<Pending> {
        let progress = self.progress.lock();
        let fast_fail = match (progress.fast_fail_first, progress.fast_fail_triggered) {
            (Some(first), Some(triggered)) => Some(FastFail { first, triggered }),
            _ => None,
        };
        let waiting_since = progress
            .waiting
            .first_key_value()
            .map(|(_, &oldest)| progress.incoming.unwrap_or(oldest).max(oldest));
        match (waiting_since, fast_fail) {
            (Some(since), fast_fail) => Some(Pending { since, fast_fail }),
            (None, Some(fast_fail)) => Some(Pending {
                since: fast_fail.first,
                fast_fail: Some(fast_fail),
            }),
            (None, None) => None,
        }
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
        progress.fast_fail_count = 0;
        progress.fast_fail_first = None;
        progress.fast_fail_last = None;
        progress.fast_fail_triggered = None;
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
    wrote_any: bool,
    received_any: bool,
    shutdown_sent: bool,
    reported_failure: bool,
}

impl<'a> Stream<'a> {
    pub(crate) fn new(inner: TcpStream, activity: &'a Activity) -> Self {
        Self {
            inner,
            tracked: activity.track(),
            can_receive: true,
            wrote_any: false,
            received_any: false,
            shutdown_sent: false,
            reported_failure: false,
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
            self.received_any = true;
            self.tracked.received();
        } else if could_receive && matches!(result, Poll::Ready(_)) {
            // EOF/error ends the read side. It is not positive path evidence.
            self.can_receive = false;
            let activity = self.tracked.activity;
            self.tracked = activity.track();
            let is_err = matches!(result, Poll::Ready(Err(_)));
            if !self.received_any
                && !self.reported_failure
                && (is_err || self.wrote_any || !self.shutdown_sent)
            {
                self.reported_failure = true;
                activity.record_fast_failure();
            }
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
        if matches!(result, Poll::Ready(Ok(count)) if count > 0) {
            self.wrote_any = true;
            if self.can_receive {
                self.tracked.waiting();
            }
        } else if matches!(result, Poll::Ready(Err(_)))
            && !self.received_any
            && !self.reported_failure
        {
            self.reported_failure = true;
            self.tracked.activity.record_fast_failure();
        }
        result
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let result = Pin::new(&mut self.inner).poll_shutdown(cx);
        if matches!(result, Poll::Ready(Ok(()))) {
            self.shutdown_sent = true;
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fast_fail_streak_triggers_at_threshold_resets_on_progress_and_expires_after_window() {
        let activity = Activity::new(Arc::new(Notify::new()));
        let t0 = Instant::now();

        activity.record_fast_failure_at(t0);
        activity.record_fast_failure_at(t0 + Duration::from_millis(50));
        assert!(activity.pending().is_none());

        // Real upstream progress clears the partial streak.
        let mut tracked = activity.track();
        tracked.received();
        activity.record_fast_failure_at(t0 + Duration::from_millis(100));
        activity.record_fast_failure_at(t0 + Duration::from_millis(150));
        assert!(activity.pending().is_none());

        // A gap larger than FAST_FAIL_WINDOW starts a fresh streak instead of tripping.
        let t_later = t0 + Duration::from_millis(150) + FAST_FAIL_WINDOW + Duration::from_secs(1);
        activity.record_fast_failure_at(t_later);
        assert!(activity.pending().is_none());

        // Two more within the window reach threshold and surface Pending.fast_fail.
        activity.record_fast_failure_at(t_later + Duration::from_millis(20));
        let t_trip = t_later + Duration::from_millis(40);
        activity.record_fast_failure_at(t_trip);
        let pending = activity.pending().expect("threshold triggers pending");
        assert_eq!(
            pending.fast_fail,
            Some(FastFail {
                first: t_later,
                triggered: t_trip,
            })
        );

        // Clearing after confirmation removes the pending trigger.
        activity.clear_fast_failures();
        assert!(activity.pending().is_none());
    }
}
