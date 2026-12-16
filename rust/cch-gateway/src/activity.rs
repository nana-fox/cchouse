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
/// Cooldown applied after a fast-fail confirmation proves the proxy healthy
/// (doubling up to `FAST_FAIL_COOLDOWN_MAX`, cleared on real upstream progress),
/// so a guest repeatedly retrying one dead remote host cannot spin cold dials.
pub(crate) const FAST_FAIL_COOLDOWN_INITIAL: Duration = Duration::from_secs(30);
pub(crate) const FAST_FAIL_COOLDOWN_MAX: Duration = Duration::from_secs(300);

#[derive(Default)]
struct Progress {
    next_id: u64,
    waiting: BTreeMap<u64, Instant>,
    incoming: Option<Instant>,
    confirm_began: Option<Instant>,
    first_incoming_since_confirm: Option<Instant>,
    fast_fail_count: u32,
    fast_fail_first: Option<Instant>,
    fast_fail_last: Option<Instant>,
    fast_fail_triggered: Option<Instant>,
    fast_fail_backoff: Duration,
    fast_fail_cooldown_until: Option<Instant>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct FastFail {
    pub(crate) first: Instant,
    pub(crate) triggered: Instant,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Pending {
    pub(crate) waiting_since: Option<Instant>,
    pub(crate) fast_fail: Option<FastFail>,
}

/// Business evidence belongs to a single upstream generation.
pub(crate) struct Activity {
    progress: Mutex<Progress>,
    changed: Arc<Notify>,
    incoming_tx: watch::Sender<Option<Instant>>,
    fast_fail_max_age: Duration,
}

impl Activity {
    pub(crate) fn new(changed: Arc<Notify>, fast_fail_max_age: Duration) -> Self {
        Self {
            progress: Mutex::default(),
            changed,
            incoming_tx: watch::channel(None).0,
            fast_fail_max_age,
        }
    }

    pub(crate) fn fast_fail_max_age(&self) -> Duration {
        self.fast_fail_max_age
    }

    pub(crate) fn track(&self) -> Tracked<'_> {
        self.track_at(Instant::now())
    }

    fn track_at(&self, opened: Instant) -> Tracked<'_> {
        Tracked {
            activity: self,
            id: None,
            opened,
        }
    }

    pub(crate) fn record_fast_failure(&self) {
        self.record_fast_failure_at(Instant::now());
    }

    pub(crate) fn record_fast_failure_at(&self, now: Instant) {
        let mut progress = self.progress.lock();
        if progress
            .fast_fail_cooldown_until
            .is_some_and(|until| now < until)
        {
            return;
        }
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

    pub(crate) fn begin_confirmation(&self, began: Instant) {
        let mut progress = self.progress.lock();
        if progress.confirm_began == Some(began) {
            return;
        }
        progress.confirm_began = Some(began);
        progress.first_incoming_since_confirm = progress.incoming.filter(|&at| at >= began);
    }

    pub(crate) fn on_confirmation_succeeded(&self, was_fast_fail: bool, began: Instant) {
        self.on_confirmation_succeeded_at(was_fast_fail, began, Instant::now());
    }

    fn on_confirmation_succeeded_at(&self, was_fast_fail: bool, began: Instant, now: Instant) {
        let mut progress = self.progress.lock();
        progress.confirm_began = None;
        progress.first_incoming_since_confirm = None;
        progress.fast_fail_count = 0;
        progress.fast_fail_first = None;
        progress.fast_fail_last = None;
        progress.fast_fail_triggered = None;
        if was_fast_fail && progress.incoming.is_none_or(|at| at < began) {
            let next = if progress.fast_fail_backoff.is_zero() {
                FAST_FAIL_COOLDOWN_INITIAL
            } else {
                (progress.fast_fail_backoff * 2).min(FAST_FAIL_COOLDOWN_MAX)
            };
            progress.fast_fail_backoff = next;
            progress.fast_fail_cooldown_until = Some(now + next);
        }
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
        if waiting_since.is_none() && fast_fail.is_none() {
            None
        } else {
            Some(Pending {
                waiting_since,
                fast_fail,
            })
        }
    }

    pub(crate) fn last_received_since(&self, start: Instant) -> Option<Instant> {
        self.progress.lock().incoming.filter(|&at| at >= start)
    }

    /// Returns the *earliest* valid business receive timestamp recorded at or after `start`
    /// for the active confirmation round (rather than the latest), so `winner == Business`
    /// reports accurate `first_proof_ms`.
    pub(crate) fn first_received_since(&self, start: Instant) -> Option<Instant> {
        let progress = self.progress.lock();
        if progress.confirm_began == Some(start) {
            progress
                .first_incoming_since_confirm
                .or_else(|| progress.incoming.filter(|&at| at >= start))
        } else {
            progress.incoming.filter(|&at| at >= start)
        }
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
    opened: Instant,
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
        if progress.confirm_began.is_some_and(|began| now >= began)
            && progress.first_incoming_since_confirm.is_none()
        {
            progress.first_incoming_since_confirm = Some(now);
        }
        // Only a flow/query opened at or after the start of the fast-fail streak
        // (or when no streak is active) proves new connections are working again.
        // Pre-breakage sockets receiving keepalives must not mask 100% new-flow failure.
        if progress
            .fast_fail_first
            .is_none_or(|first| self.opened >= first)
        {
            progress.fast_fail_count = 0;
            progress.fast_fail_first = None;
            progress.fast_fail_last = None;
            progress.fast_fail_triggered = None;
            progress.fast_fail_backoff = Duration::ZERO;
            progress.fast_fail_cooldown_until = None;
        }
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
    opened: Instant,
    first_write: Option<Instant>,
    can_receive: bool,
    wrote_any: bool,
    received_any: bool,
    shutdown_sent: bool,
    reported_failure: bool,
}

impl<'a> Stream<'a> {
    pub(crate) fn new(inner: TcpStream, activity: &'a Activity) -> Self {
        let opened = Instant::now();
        Self {
            inner,
            tracked: activity.track_at(opened),
            opened,
            first_write: None,
            can_receive: true,
            wrote_any: false,
            received_any: false,
            shutdown_sent: false,
            reported_failure: false,
        }
    }

    pub(crate) fn inner(&self) -> &TcpStream {
        &self.inner
    }

    fn is_fast_failure(&self) -> bool {
        let reference = self.first_write.unwrap_or(self.opened);
        reference.elapsed() < self.tracked.activity.fast_fail_max_age()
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
            let is_fast = self.is_fast_failure();
            self.tracked = activity.track();
            let is_err = matches!(result, Poll::Ready(Err(_)));
            if !self.received_any
                && !self.reported_failure
                && is_fast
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
            if self.first_write.is_none() {
                self.first_write = Some(Instant::now());
            }
            self.wrote_any = true;
            if self.can_receive {
                self.tracked.waiting();
            }
        } else if matches!(result, Poll::Ready(Err(_)))
            && !self.received_any
            && !self.reported_failure
            && self.is_fast_failure()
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
        let activity = Activity::new(Arc::new(Notify::new()), Duration::from_millis(2_500));
        let t0 = Instant::now();

        activity.record_fast_failure_at(t0);
        activity.record_fast_failure_at(t0 + Duration::from_millis(50));
        assert!(activity.pending().is_none());

        // Real upstream progress on a new flow clears the partial streak.
        let mut tracked = activity.track_at(t0 + Duration::from_millis(60));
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

        // Clearing after healthy fast-fail confirmation removes trigger and starts cooldown.
        activity.on_confirmation_succeeded_at(true, t_trip, t_trip + Duration::from_millis(10));
        assert!(activity.pending().is_none());

        // Retries during cooldown do not re-trigger cold dials.
        for i in 1..=5 {
            activity.record_fast_failure_at(t_trip + Duration::from_secs(i));
        }
        assert!(activity.pending().is_none());

        // After cooldown expires, 3 new failures re-trigger and confirmation doubles backoff.
        let after_cooldown = t_trip + FAST_FAIL_COOLDOWN_INITIAL + Duration::from_secs(1);
        for i in 0..FAST_FAIL_THRESHOLD {
            activity.record_fast_failure_at(after_cooldown + Duration::from_millis(u64::from(i)));
        }
        assert!(activity.pending().and_then(|p| p.fast_fail).is_some());
        activity.on_confirmation_succeeded_at(
            true,
            after_cooldown + Duration::from_millis(5),
            after_cooldown + Duration::from_millis(10),
        );
        // Backoff is now 2x initial: still quiet at +initial + 1s.
        for i in 0..FAST_FAIL_THRESHOLD {
            activity.record_fast_failure_at(
                after_cooldown + FAST_FAIL_COOLDOWN_INITIAL + Duration::from_secs(1 + u64::from(i)),
            );
        }
        assert!(activity.pending().is_none());

        // Fresh upstream progress clears cooldown immediately.
        let mut fresh = activity.track();
        fresh.received();
        let now = Instant::now();
        for i in 0..FAST_FAIL_THRESHOLD {
            activity.record_fast_failure_at(now + Duration::from_millis(u64::from(i)));
        }
        assert!(activity.pending().and_then(|p| p.fast_fail).is_some());
    }

    #[test]
    fn pre_breakage_socket_progress_does_not_reset_new_connection_fast_fail_streak() {
        let activity = Activity::new(Arc::new(Notify::new()), Duration::from_millis(2_500));
        let now = Instant::now();
        let mut old_socket = activity.track_at(now - Duration::from_secs(10));

        activity.record_fast_failure_at(now);
        activity.record_fast_failure_at(now + Duration::from_millis(10));
        // Keepalive byte on a pre-breakage socket must not clear the streak.
        old_socket.received();
        activity.record_fast_failure_at(now + Duration::from_millis(20));

        assert!(
            activity.pending().and_then(|p| p.fast_fail).is_some(),
            "old socket keepalive must not mask consecutive new-connection fast failures"
        );
    }

    #[tokio::test]
    async fn long_lived_idle_zero_byte_eof_does_not_count_as_fast_failure() {
        use tokio::{io::AsyncReadExt, net::TcpListener};

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            tokio::time::sleep(Duration::from_millis(80)).await;
            drop(socket);
        });
        let client = TcpStream::connect(addr).await.unwrap();
        let activity = Activity::new(Arc::new(Notify::new()), Duration::from_millis(30));
        let mut stream = Stream::new(client, &activity);
        let mut buf = [0u8; 8];
        assert_eq!(stream.read(&mut buf).await.unwrap(), 0);
        server.await.unwrap();
        // Even after two more fast failures, total count is 2 (< 3) because the
        // 80ms idle close exceeded max_age (30ms).
        activity.record_fast_failure();
        activity.record_fast_failure();
        assert!(activity.pending().is_none());
    }
}
