use std::{
    collections::VecDeque,
    future::{Future, poll_fn},
    io::ErrorKind,
    net::{Ipv4Addr, SocketAddrV4},
    pin::Pin,
    task::Poll,
    time::Duration,
};

use parking_lot::Mutex as SyncMutex;
use socket2::SockRef;
use tokio::{
    net::TcpStream,
    sync::Notify,
    time::{Instant, sleep_until, timeout_at},
};

use crate::{
    activity::{Activity, Pending},
    config::{DNS, ProxyConfig},
    dns, socks5,
};

const CANDIDATES: [SocketAddrV4; 3] = [
    DNS,
    SocketAddrV4::new(Ipv4Addr::new(1, 1, 1, 1), 53),
    SocketAddrV4::new(Ipv4Addr::new(9, 9, 9, 9), 53),
];
#[derive(Clone, Copy)]
pub(crate) struct Timing {
    pub(crate) connect: Duration,
    pub(crate) cold_query: Duration,
    pub(crate) cold_limit: Duration,
    pub(crate) stall: Duration,
    pub(crate) warm_query: Duration,
    pub(crate) recheck: Duration,
}

pub(crate) const PRODUCTION: Timing = Timing {
    connect: Duration::from_secs(12),
    cold_query: Duration::from_secs(4),
    cold_limit: Duration::from_millis(19_500),
    stall: Duration::from_secs(2),
    // Both warm paths share this window. A stalled sibling can consume at
    // most four seconds after a successful reply, and the next round four more.
    warm_query: Duration::from_secs(4),
    recheck: Duration::from_millis(1500),
};

pub(crate) static STEADY_DIALS: DialLimiter = DialLimiter::new(Duration::from_millis(500));

struct LimiterState {
    next: Option<Instant>,
    next_id: u64,
    primary: VecDeque<u64>,
    backup: VecDeque<u64>,
}

pub(crate) struct DialLimiter {
    spacing: Duration,
    state: SyncMutex<LimiterState>,
    notify: Notify,
}

struct TicketGuard<'a> {
    limiter: &'a DialLimiter,
    id: u64,
    primary: bool,
    armed: bool,
}

impl Drop for TicketGuard<'_> {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        {
            let mut state = self.limiter.state.lock();
            let queue = if self.primary {
                &mut state.primary
            } else {
                &mut state.backup
            };
            if let Some(pos) = queue.iter().position(|&entry| entry == self.id) {
                queue.remove(pos);
            }
        }
        self.limiter.notify.notify_waiters();
    }
}

impl DialLimiter {
    pub(crate) const fn new(spacing: Duration) -> Self {
        Self {
            spacing,
            state: SyncMutex::new(LimiterState {
                next: None,
                next_id: 0,
                primary: VecDeque::new(),
                backup: VecDeque::new(),
            }),
            notify: Notify::const_new(),
        }
    }

    async fn acquire(&self, primary: bool) {
        let id = {
            let mut state = self.state.lock();
            let id = state.next_id;
            state.next_id = state.next_id.wrapping_add(1);
            if primary {
                state.primary.push_back(id);
            } else {
                state.backup.push_back(id);
            }
            id
        };
        if primary {
            // Wake any backup waiter currently sleeping on the rate-limit timer so
            // a newly arrived primary dial can take the next slot ahead of it.
            self.notify.notify_waiters();
        }
        let mut guard = TicketGuard {
            limiter: self,
            id,
            primary,
            armed: true,
        };
        loop {
            let notified = self.notify.notified();
            tokio::pin!(notified);
            let wait_until = {
                let mut state = self.state.lock();
                let is_head = if primary {
                    state.primary.front().copied() == Some(id)
                } else {
                    state.primary.is_empty() && state.backup.front().copied() == Some(id)
                };
                if is_head {
                    let now = Instant::now();
                    match state.next {
                        Some(at) if at > now => {
                            notified.as_mut().enable();
                            Some(at)
                        }
                        _ => {
                            if primary {
                                state.primary.pop_front();
                            } else {
                                state.backup.pop_front();
                            }
                            state.next = Some(now + self.spacing);
                            guard.armed = false;
                            drop(state);
                            self.notify.notify_waiters();
                            return;
                        }
                    }
                } else {
                    notified.as_mut().enable();
                    None
                }
            };
            if let Some(at) = wait_until {
                tokio::select! {
                    () = sleep_until(at) => {}
                    () = notified => {}
                }
            } else {
                notified.await;
            }
        }
    }
}

struct Connection {
    stream: TcpStream,
    next_id: u16,
}

impl Connection {
    async fn connect(proxy: &ProxyConfig, target: SocketAddrV4, deadline: Instant) -> Option<Self> {
        let stream = socks5::connect_until(proxy, target, deadline).await.ok()?;
        Some(Self { stream, next_id: 0 })
    }

    async fn query(&mut self, deadline: Instant) -> bool {
        let id = self.next_id;
        self.next_id = id.wrapping_add(1);
        timeout_at(deadline, dns::probe(&mut self.stream, id))
            .await
            .unwrap_or(false)
    }

    fn can_reuse(&self) -> bool {
        // A readable idle socket means EOF or unexpected bytes. A new
        // exchange never consumes bytes from a previous exchange.
        matches!(self.stream.try_read(&mut [0]), Err(error) if error.kind() == ErrorKind::WouldBlock)
    }

    fn close(self) {
        // Revocation drops the socket with the original abortive linger.
        // On ordinary retirement, restore TCP's normal closing behavior.
        let _ = SockRef::from(&self.stream).set_linger(None);
    }
}

struct Path {
    target: SocketAddrV4,
    connection: Option<Connection>,
}

impl Path {
    fn discard_closed(&mut self) {
        if self
            .connection
            .as_ref()
            .is_some_and(|connection| !connection.can_reuse())
            && let Some(connection) = self.connection.take()
        {
            connection.close();
        }
    }

    async fn warm_query(path: &mut Option<Self>, deadline: Instant) -> bool {
        let Some(path) = path.as_mut() else {
            return false;
        };
        let Some(mut connection) = path.connection.take() else {
            return false;
        };
        if connection.query(deadline).await {
            path.connection = Some(connection);
            true
        } else {
            connection.close();
            false
        }
    }
}

#[derive(Clone, Copy)]
pub(crate) struct Check {
    pub(crate) due: Instant,
    warm_deadline: Option<Instant>,
    cold_deadline: Instant,
}

pub(crate) struct Health {
    paths: [Option<Path>; 2],
    next_round: Instant,
    last_verified: Instant,
    timing: Timing,
}

impl Health {
    pub(crate) async fn admit(proxy: &ProxyConfig, timing: Timing) -> Option<Self> {
        let deadline = Instant::now() + timing.connect + timing.cold_query;
        let mut candidates =
            CANDIDATES.map(|target| Some(Box::pin(cold_query(proxy, target, timing, deadline))));
        let mut paths = [None, None];
        for path in &mut paths {
            while let Some((index, connection)) = next_finished(&mut candidates).await {
                if let Some(connection) = connection {
                    *path = Some(Path {
                        target: CANDIDATES[index],
                        connection: Some(connection),
                    });
                    break;
                }
            }
        }
        paths[0].as_ref()?;
        Some(Self {
            paths,
            next_round: Instant::now(),
            last_verified: Instant::now(),
            timing,
        })
    }

    pub(crate) fn mark_verified(&mut self, at: Instant) {
        self.last_verified = self.last_verified.max(at);
    }

    pub(crate) fn due(&mut self, activity: &Activity) -> Option<Check> {
        let Pending { since, period } = activity.pending()?;
        let _ = period;
        for path in self.paths.iter_mut().flatten() {
            path.discard_closed();
        }
        let has_warm = self
            .paths
            .iter()
            .flatten()
            .any(|path| path.connection.is_some());
        // Reserve the entire confirmation window at the first unanswered request.
        // Rate-limiter queueing does not extend the deadline.
        let cold_deadline = since.max(self.last_verified) + self.timing.cold_limit;
        if has_warm {
            let due = (since + self.timing.stall).max(self.next_round);
            Some(Check {
                due,
                warm_deadline: Some(due + self.timing.warm_query),
                cold_deadline,
            })
        } else {
            Some(Check {
                due: since.max(self.next_round),
                warm_deadline: None,
                cold_deadline,
            })
        }
    }

    pub(crate) async fn confirm(
        &mut self,
        proxy: &ProxyConfig,
        limiter: &DialLimiter,
        activity: &Activity,
        check: Check,
        began: Instant,
    ) -> bool {
        let reachable = if let Some(warm_deadline) = check.warm_deadline {
            let [first, second] = self.paths.each_mut();
            let deadline = warm_deadline.min(check.cold_deadline);
            let (first, second) = tokio::join!(
                Path::warm_query(first, deadline),
                Path::warm_query(second, deadline),
            );
            if first || second || activity.received_since(began) {
                true
            } else {
                // Warm socket retirement, EOF/RST, or transient warm jitter falls back to
                // fresh SOCKS cold dials within the same unified confirmation window.
                self.wake(proxy, limiter, check.cold_deadline).await
            }
        } else {
            self.wake(proxy, limiter, check.cold_deadline).await
        };
        let completed = Instant::now();
        self.next_round = completed + self.timing.recheck;
        if reachable {
            self.last_verified = self.last_verified.max(completed);
        }
        reachable
    }

    async fn wake(
        &mut self,
        proxy: &ProxyConfig,
        limiter: &DialLimiter,
        deadline: Instant,
    ) -> bool {
        let timing = self.timing;
        let [first, second] = &self.paths;
        let mut attempts = [(first, true), (second, false)].map(|(path, primary)| {
            path.as_ref().map(|path| {
                let target = path.target;
                Box::pin(async move {
                    timeout_at(deadline, limiter.acquire(primary)).await.ok()?;
                    cold_query(proxy, target, timing, deadline).await
                })
            })
        });
        while let Some((index, result)) = next_finished(&mut attempts).await {
            if let Some(connection) = result {
                self.paths[index]
                    .as_mut()
                    .expect("verified target")
                    .connection = Some(connection);
                return true;
            }
        }
        false
    }
}

async fn cold_query(
    proxy: &ProxyConfig,
    target: SocketAddrV4,
    timing: Timing,
    deadline: Instant,
) -> Option<Connection> {
    let now = Instant::now();
    if now >= deadline {
        return None;
    }
    let mut connection =
        Connection::connect(proxy, target, deadline.min(now + timing.connect)).await?;
    // Xray can send a local CONNECT reply before the outer dial and
    // handshake. The remaining deadline covers the first DNS response.
    if connection.query(deadline).await {
        Some(connection)
    } else {
        connection.close();
        None
    }
}

async fn next_finished<F: Future, const N: usize>(
    attempts: &mut [Option<Pin<Box<F>>>; N],
) -> Option<(usize, F::Output)> {
    poll_fn(|cx| {
        for (index, attempt) in attempts.iter_mut().enumerate() {
            if let Some(future) = attempt
                && let Poll::Ready(result) = future.as_mut().poll(cx)
            {
                *attempt = None;
                return Poll::Ready(Some((index, result)));
            }
        }
        if attempts.iter().all(Option::is_none) {
            Poll::Ready(None)
        } else {
            Poll::Pending
        }
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    use tokio::sync::mpsc;

    #[tokio::test]
    async fn dial_limiter_prioritizes_primaries_and_cleans_up_cancelled_waiters() {
        let limiter = Arc::new(DialLimiter::new(Duration::from_millis(40)));
        // Consume initial free slot so subsequent waiters queue behind spacing.
        limiter.acquire(false).await;

        let (tx, mut rx) = mpsc::unbounded_channel();
        // Enqueue 5 backup waiters first, then cancel one, then enqueue 5 primary waiters.
        let mut cancelled_backup = None;
        for i in 0..5 {
            let l = Arc::clone(&limiter);
            let t = tx.clone();
            let handle = tokio::spawn(async move {
                l.acquire(false).await;
                let _ = t.send((false, i, Instant::now()));
            });
            if i == 2 {
                cancelled_backup = Some(handle);
            }
        }
        tokio::task::yield_now().await;
        if let Some(handle) = cancelled_backup {
            handle.abort();
            let _ = handle.await;
        }
        for i in 0..5 {
            let l = Arc::clone(&limiter);
            let t = tx.clone();
            tokio::spawn(async move {
                l.acquire(true).await;
                let _ = t.send((true, i, Instant::now()));
            });
        }
        drop(tx);

        let mut granted = Vec::new();
        while let Some(item) = rx.recv().await {
            granted.push(item);
        }
        assert_eq!(granted.len(), 9);
        assert!(
            granted[..5].iter().all(|(primary, _, _)| *primary),
            "all primary dials must precede backup dials: {granted:?}"
        );
        assert!(
            granted[5..].iter().all(|(primary, _, _)| !*primary),
            "remaining backup dials run after primaries: {granted:?}"
        );
        for pair in granted.windows(2) {
            assert!(
                pair[1].2.saturating_duration_since(pair[0].2) >= Duration::from_millis(30),
                "spacing violated between {:?} and {:?}",
                pair[0],
                pair[1]
            );
        }
    }
}
