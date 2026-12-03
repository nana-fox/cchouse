use std::{
    collections::VecDeque,
    future::{Future, poll_fn},
    io::ErrorKind,
    net::{Ipv4Addr, SocketAddrV4},
    task::Poll,
    time::Duration,
};

use socket2::SockRef;
use tokio::{
    net::TcpStream,
    sync::Mutex,
    time::{Instant, sleep_until, timeout},
};

use crate::{
    activity::Activity,
    config::{DNS, ProxyConfig},
    dns, socks5,
};

const CANDIDATES: [SocketAddrV4; 3] = [
    DNS,
    SocketAddrV4::new(Ipv4Addr::new(1, 1, 1, 1), 53),
    SocketAddrV4::new(Ipv4Addr::new(9, 9, 9, 9), 53),
];
const MAX_SAMPLES: usize = 32;

#[derive(Clone, Copy)]
pub(crate) struct Timing {
    pub(crate) connect: Duration,
    pub(crate) cold_query: Duration,
    pub(crate) initial_rtt: Duration,
    pub(crate) stall_floor: Duration,
    pub(crate) warm_min: Duration,
    pub(crate) warm_max: Duration,
    pub(crate) jitter_margin: Duration,
    pub(crate) recheck_floor: Duration,
    pub(crate) query_spacing: Duration,
}

pub(crate) const PRODUCTION: Timing = Timing {
    connect: Duration::from_secs(12),
    cold_query: Duration::from_secs(4),
    initial_rtt: Duration::from_millis(1500),
    stall_floor: Duration::from_secs(2),
    warm_min: Duration::from_secs(1),
    warm_max: Duration::from_secs(8),
    jitter_margin: Duration::from_millis(250),
    recheck_floor: Duration::from_secs(5),
    query_spacing: Duration::from_secs(1),
};

impl Timing {
    fn remaining_cold_query(self, dial_started: Instant) -> Duration {
        // Xray may acknowledge the local CONNECT before the outer dial and
        // handshake are done. The first DNS response must fit the whole cold
        // exchange window, with at least the reserved DNS time.
        self.connect.saturating_sub(dial_started.elapsed()) + self.cold_query
    }
}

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
    async fn connect(proxy: &ProxyConfig, target: SocketAddrV4, budget: Duration) -> Option<Self> {
        let stream = socks5::connect_until(proxy, target, Instant::now() + budget)
            .await
            .ok()?;
        Some(Self { stream, next_id: 0 })
    }

    async fn query(&mut self, budget: Duration) -> bool {
        let id = self.next_id;
        self.next_id = id.wrapping_add(1);
        timeout(budget, dns::probe(&mut self.stream, id))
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

pub(crate) struct Health {
    primary: SocketAddrV4,
    backup: Option<SocketAddrV4>,
    connection: Option<Connection>,
    samples: VecDeque<Duration>,
    p95: Duration,
    warm: Duration,
    next_query: Instant,
    next_round: Instant,
    timing: Timing,
}

impl Health {
    pub(crate) async fn admit(proxy: &ProxyConfig, timing: Timing) -> Option<Self> {
        let mut candidates = CANDIDATES.map(|target| {
            Some(Box::pin(async move {
                let dial_started = Instant::now();
                let mut connection = Connection::connect(proxy, target, timing.connect).await?;
                if connection
                    .query(timing.remaining_cold_query(dial_started))
                    .await
                {
                    Some(connection)
                } else {
                    connection.close();
                    None
                }
            }))
        });
        let mut primary = None;
        let mut backup = None;
        loop {
            let result = poll_fn(|cx| {
                for (index, attempt) in candidates.iter_mut().enumerate() {
                    if let Some(future) = attempt
                        && let Poll::Ready(result) = future.as_mut().poll(cx)
                    {
                        *attempt = None;
                        return Poll::Ready(Some((CANDIDATES[index], result)));
                    }
                }
                if candidates.iter().all(Option::is_none) {
                    Poll::Ready(None)
                } else {
                    Poll::Pending
                }
            })
            .await;
            let Some((target, connection)) = result else {
                break;
            };
            if let Some(connection) = connection {
                if primary.is_none() {
                    primary = Some((target, connection));
                } else {
                    connection.close();
                    backup = Some(target);
                    break;
                }
            }
        }
        let (primary, connection) = primary?;
        let now = Instant::now();
        Some(Self {
            primary,
            backup,
            connection: Some(connection),
            samples: VecDeque::new(),
            p95: timing.initial_rtt,
            warm: timing.warm_max,
            next_query: now + timing.query_spacing,
            next_round: now,
            timing,
        })
    }

    pub(crate) fn due(&self, activity: &Activity) -> Option<Instant> {
        let stall = self.timing.stall_floor.max(self.p95 * 2);
        activity
            .next_check(stall)
            .map(|due| due.max(self.next_round))
    }

    pub(crate) async fn confirm(
        &mut self,
        proxy: &ProxyConfig,
        activity: &Activity,
        limiter: &DialLimiter,
        began: Instant,
    ) -> bool {
        let mut reachable = self.check_primary(proxy, limiter).await;
        if !reachable && !activity.received_since(began) {
            let target = self.backup.unwrap_or(self.primary);
            if let Some(connection) = self.cold(proxy, target, limiter).await {
                if self.backup.is_some() {
                    self.backup = Some(self.primary);
                    self.primary = target;
                }
                self.connection = Some(connection);
                reachable = true;
            }
        }
        self.next_round = Instant::now() + self.timing.recheck_floor.max(self.warm * 2);
        reachable
    }

    async fn check_primary(&mut self, proxy: &ProxyConfig, limiter: &DialLimiter) -> bool {
        if let Some(mut connection) = self.connection.take() {
            if connection.can_reuse() {
                let sent = self.wait_to_query().await;
                if connection.query(self.warm).await {
                    self.record_sample(sent.elapsed());
                    self.connection = Some(connection);
                    return true;
                }
                connection.close();
                return false;
            }
            connection.close();
        }
        self.connection = self.cold(proxy, self.primary, limiter).await;
        self.connection.is_some()
    }

    async fn cold(
        &mut self,
        proxy: &ProxyConfig,
        target: SocketAddrV4,
        limiter: &DialLimiter,
    ) -> Option<Connection> {
        // Waiting for a rate slot does not consume any connect/query budget.
        limiter.acquire().await;
        let dial_started = Instant::now();
        let mut connection = Connection::connect(proxy, target, self.timing.connect).await?;
        let query_budget = self.timing.remaining_cold_query(dial_started);
        self.wait_to_query().await;
        if connection.query(query_budget).await {
            Some(connection)
        } else {
            connection.close();
            None
        }
    }

    async fn wait_to_query(&mut self) -> Instant {
        sleep_until(self.next_query).await;
        let sent = Instant::now();
        self.next_query = sent + self.timing.query_spacing;
        sent
    }

    fn record_sample(&mut self, rtt: Duration) {
        if self.samples.len() == MAX_SAMPLES {
            self.samples.pop_front();
        }
        self.samples.push_back(rtt);
        if self.samples.len() < 3 {
            return;
        }
        let mut sorted: Vec<_> = self.samples.iter().copied().collect();
        sorted.sort_unstable();
        let p50 = sorted[(sorted.len() - 1) / 2];
        self.p95 = sorted[(sorted.len() * 95).div_ceil(100) - 1];
        self.warm = (self.p95 * 2 + (self.p95 - p50) * 4 + self.timing.jitter_margin)
            .clamp(self.timing.warm_min, self.timing.warm_max);
    }
}
