use std::{
    future::{Future, poll_fn},
    io::ErrorKind,
    net::{Ipv4Addr, SocketAddrV4},
    pin::Pin,
    task::Poll,
    time::Duration,
};

use socket2::SockRef;
use tokio::{
    net::TcpStream,
    sync::Mutex,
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

pub(crate) struct DialLimiter {
    spacing: Duration,
    next: Mutex<Option<Instant>>,
}

impl DialLimiter {
    pub(crate) const fn new(spacing: Duration) -> Self {
        Self {
            spacing,
            next: Mutex::const_new(None),
        }
    }

    async fn acquire(&self) {
        // Tokio's FIFO mutex supports the separate per-account runtimes. Only the
        // paced reservation is serialized. No network I/O holds the lock.
        let mut next = self.next.lock().await;
        if let Some(at) = *next {
            sleep_until(at).await;
        }
        *next = Some(Instant::now() + self.spacing);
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
    deadline: Instant,
    warm: bool,
}

pub(crate) struct Health {
    paths: [Option<Path>; 2],
    warm_period: Option<u64>,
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
            warm_period: None,
            next_round: Instant::now(),
            last_verified: Instant::now(),
            timing,
        })
    }

    pub(crate) fn due(&mut self, activity: &Activity) -> Option<Check> {
        let Pending { since, period } = activity.pending()?;
        for path in self.paths.iter_mut().flatten() {
            path.discard_closed();
        }
        if self
            .paths
            .iter()
            .flatten()
            .any(|path| path.connection.is_some())
        {
            self.warm_period = Some(period);
        }
        // A request already observed on a warm path keeps the warm budget
        // if its health sockets close while business is pending.
        let warm = self.warm_period == Some(period);
        if warm {
            let due = (since + self.timing.stall).max(self.next_round);
            Some(Check {
                due,
                deadline: due + self.timing.warm_query,
                warm,
            })
        } else {
            // Reserve the entire cold window at the first unanswered request.
            // Rate-limiter queueing does not extend the deadline.
            Some(Check {
                due: since.max(self.next_round),
                deadline: since.max(self.last_verified) + self.timing.cold_limit,
                warm,
            })
        }
    }

    pub(crate) async fn confirm(
        &mut self,
        proxy: &ProxyConfig,
        limiter: &DialLimiter,
        check: Check,
    ) -> bool {
        let reachable = if check.warm {
            let [first, second] = self.paths.each_mut();
            let (first, second) = tokio::join!(
                Path::warm_query(first, check.deadline),
                Path::warm_query(second, check.deadline),
            );
            let reachable = first || second;
            if !reachable {
                // A slow business reply can still prove the path within this
                // window even if both health sockets have already closed.
                sleep_until(check.deadline).await;
            }
            reachable
        } else {
            self.wake(proxy, limiter, check.deadline).await
        };
        let completed = Instant::now();
        // Another warm round gets its own full reply window. Two four-second
        // windows plus the 1.5-second gap still fit the active-loss bound.
        self.next_round = completed + self.timing.recheck;
        if reachable {
            self.last_verified = completed;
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
        let mut attempts = self.paths.each_ref().map(|path| {
            path.as_ref().map(|path| {
                let target = path.target;
                Box::pin(async move {
                    timeout_at(deadline, limiter.acquire()).await.ok()?;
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
