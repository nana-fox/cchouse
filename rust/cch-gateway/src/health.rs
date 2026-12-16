use std::{
    collections::VecDeque,
    future::{Future, poll_fn},
    io::ErrorKind,
    net::SocketAddrV4,
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    task::Poll,
    time::Duration,
};

use parking_lot::Mutex as SyncMutex;
use tokio::{
    net::TcpStream,
    sync::{Notify, oneshot},
    time::{Instant, Sleep, sleep_until, timeout_at},
};

use crate::{
    activity::{Activity, Pending},
    config::{PORT_53_CANDIDATES, ProxyConfig, TCP_DNS_RESOLVERS},
    dns::{self, ProbeOutcome},
    socks5::{self, StreamSlot},
};

const ADMISSION_HEAD_START: Duration = Duration::from_secs(5);
#[derive(Clone, Copy)]
pub(crate) struct Timing {
    pub(crate) connect: Duration,
    pub(crate) cold_query: Duration,
    pub(crate) cold_limit: Duration,
    pub(crate) stall: Duration,
    pub(crate) warm_head_start: Duration,
    pub(crate) warm_query: Duration,
    pub(crate) recheck: Duration,
}

impl Timing {
    pub(crate) const fn sibling_grace(self) -> Duration {
        // Bound how long a stalled sibling can delay completion after the
        // other warm socket already confirmed the path, so the next round
        // keeps its full cold fallback budget.
        Duration::from_nanos((self.recheck.as_nanos() / 3 * 2) as u64)
    }
}

pub(crate) const PRODUCTION: Timing = Timing {
    connect: Duration::from_secs(12),
    cold_query: Duration::from_secs(4),
    cold_limit: Duration::from_millis(19_500),
    stall: Duration::from_millis(2_500),
    // Give warm sockets an exclusive head-start before hedging cold dials.
    // Healthy 1.4s-2.2s RTT warm sockets reply within this window (0 cold dials),
    // while silently dropped warm sockets still leave 14.5s inside cold_limit.
    warm_head_start: Duration::from_millis(2_500),
    // Keep warm sockets alive concurrently with hedged cold dials up to this
    // limit so a jitter-spiked warm reply (e.g. a single TCP retransmit) can
    // still confirm health and preserve the warm connection.
    warm_query: Duration::from_secs(5),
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

    async fn acquire(&self, primary: bool) -> Duration {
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
        let mut queued_at: Option<Instant> = None;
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
                            return queued_at.map_or(Duration::ZERO, |start| start.elapsed());
                        }
                    }
                } else {
                    notified.as_mut().enable();
                    None
                }
            };
            if queued_at.is_none() {
                queued_at = Some(Instant::now());
            }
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

pub(crate) struct Connection {
    stream: TcpStream,
    next_id: u16,
}

impl Connection {
    fn can_reuse(&self) -> bool {
        // A readable idle socket means EOF or unexpected bytes. A new
        // exchange never consumes bytes from a previous exchange.
        matches!(self.stream.try_read(&mut [0]), Err(error) if error.kind() == ErrorKind::WouldBlock)
    }

    pub(crate) fn close(self) {
        // Revocation drops the socket with the original abortive linger.
        // On ordinary retirement, restore TCP's normal closing behavior.
        socks5::clear_linger(&self.stream);
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum FatalReason {
    Hijack,
    Auth,
}

impl FatalReason {
    pub(crate) fn merge(current: Option<Self>, next: Self) -> Option<Self> {
        match (current, next) {
            (Some(Self::Hijack), _) | (_, Self::Hijack) => Some(Self::Hijack),
            _ => Some(Self::Auth),
        }
    }
}

pub(crate) const HEALTH_STATS_CAPACITY: usize = 128;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub(crate) enum ConfirmTrigger {
    Stall = 0,
    FastFail = 1,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub(crate) enum ConfirmWinner {
    Warm = 0,
    Cold = 1,
    Business = 2,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct ConfirmTelemetry {
    pub(crate) trigger: ConfirmTrigger,
    pub(crate) had_warm: bool,
    pub(crate) started_cold: bool,
    pub(crate) winner: ConfirmWinner,
    pub(crate) queue_wait_ms: u32,
    pub(crate) first_proof_ms: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(C)]
pub struct CchGatewayConfirmSample {
    pub seq: u64,
    pub monotonic_ms: u64,
    pub trigger: u8,
    pub had_warm: u8,
    pub started_cold: u8,
    pub winner: u8,
    pub queue_wait_ms: u32,
    pub first_proof_ms: u32,
    pub _reserved: u32,
}

impl CchGatewayConfirmSample {
    pub const ZERO: Self = Self {
        seq: 0,
        monotonic_ms: 0,
        trigger: 0,
        had_warm: 0,
        started_cold: 0,
        winner: 0,
        queue_wait_ms: 0,
        first_proof_ms: 0,
        _reserved: 0,
    };
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(C)]
pub struct CchGatewayHealthStats {
    pub struct_size: u32,
    pub _reserved0: u32,
    pub generation: u64,
    pub now_monotonic_ms: u64,
    pub last_admit_ms: u32,
    pub sample_count: u32,
    pub total_rounds: u64,
    pub samples: [CchGatewayConfirmSample; HEALTH_STATS_CAPACITY],
}

struct HealthStatsState {
    generation: u64,
    last_admit_ms: u32,
    total_rounds: u64,
    last_monotonic_ms: u64,
    samples: VecDeque<CchGatewayConfirmSample>,
}

/// Raw per-generation health confirmation ring buffer (zero policy/thresholds).
/// Written exclusively by the single-threaded `gateway.rs` loop; read via short mutex lock.
pub(crate) struct HealthStatsStore {
    origin: std::time::Instant,
    state: SyncMutex<HealthStatsState>,
}

impl HealthStatsStore {
    pub(crate) fn new() -> Self {
        Self {
            origin: std::time::Instant::now(),
            state: SyncMutex::new(HealthStatsState {
                generation: 0,
                last_admit_ms: 0,
                total_rounds: 0,
                last_monotonic_ms: 0,
                samples: VecDeque::with_capacity(HEALTH_STATS_CAPACITY),
            }),
        }
    }

    fn elapsed_ms(&self) -> u64 {
        self.origin
            .elapsed()
            .as_millis()
            .min(u128::from(u64::MAX)) as u64
    }

    pub(crate) fn reset(&self, generation: u64) {
        let mut state = self.state.lock();
        state.generation = generation;
        state.last_admit_ms = 0;
        state.total_rounds = 0;
        state.samples.clear();
    }

    pub(crate) fn record_admit(&self, generation: u64, admit_ms: u32) {
        let mut state = self.state.lock();
        if state.generation == generation {
            state.last_admit_ms = admit_ms;
        }
    }

    pub(crate) fn record_confirm(&self, generation: u64, telemetry: ConfirmTelemetry) {
        let mut state = self.state.lock();
        if state.generation != generation {
            return;
        }
        let monotonic_ms = self.elapsed_ms().max(state.last_monotonic_ms);
        state.last_monotonic_ms = monotonic_ms;
        state.total_rounds = state.total_rounds.saturating_add(1);
        let sample = CchGatewayConfirmSample {
            seq: state.total_rounds,
            monotonic_ms,
            trigger: telemetry.trigger as u8,
            had_warm: u8::from(telemetry.had_warm),
            started_cold: u8::from(telemetry.started_cold),
            winner: telemetry.winner as u8,
            queue_wait_ms: telemetry.queue_wait_ms,
            first_proof_ms: telemetry.first_proof_ms,
            _reserved: 0,
        };
        if state.samples.len() == HEALTH_STATS_CAPACITY {
            state.samples.pop_front();
        }
        state.samples.push_back(sample);
    }

    pub(crate) fn snapshot(&self) -> CchGatewayHealthStats {
        let state = self.state.lock();
        let now_monotonic_ms = self.elapsed_ms().max(state.last_monotonic_ms);
        let mut out = CchGatewayHealthStats {
            struct_size: std::mem::size_of::<CchGatewayHealthStats>() as u32,
            _reserved0: 0,
            generation: state.generation,
            now_monotonic_ms,
            last_admit_ms: state.last_admit_ms,
            sample_count: state.samples.len() as u32,
            total_rounds: state.total_rounds,
            samples: [CchGatewayConfirmSample::ZERO; HEALTH_STATS_CAPACITY],
        };
        for (dst, src) in out.samples.iter_mut().zip(state.samples.iter()) {
            *dst = *src;
        }
        out
    }
}

pub(crate) fn duration_to_u32_ms(duration: Duration) -> u32 {
    duration.as_millis().min(u128::from(u32::MAX)) as u32
}

enum AttemptOutcome {
    Ok(Connection, Duration),
    Transient,
    Fatal(FatalReason),
}

struct TrackedAttempt<'a> {
    future: Pin<Box<dyn Future<Output = AttemptOutcome> + Send + 'a>>,
    slot: StreamSlot,
}

impl<'a> TrackedAttempt<'a> {
    fn new(
        slot: StreamSlot,
        future: impl Future<Output = AttemptOutcome> + Send + 'a,
    ) -> Self {
        Self {
            future: Box::pin(future),
            slot,
        }
    }
}

/// Remaining pending candidates from the single admission round of this
/// generation, sharing the original 16 s admission deadline.
pub(crate) struct PendingAdmission {
    attempts: [Option<TrackedAttempt<'static>>; TCP_DNS_RESOLVERS.len()],
    deadline: Instant,
}

pub(crate) enum BackfillOutcome {
    Added {
        index: usize,
        connection: Connection,
    },
    Fatal(FatalReason),
    Exhausted,
}

impl PendingAdmission {
    fn has_remaining(&self) -> bool {
        self.attempts.iter().any(Option::is_some)
    }

    pub(crate) async fn complete(mut self) -> BackfillOutcome {
        let result = timeout_at(
            self.deadline,
            poll_attempts(&mut self.attempts, TCP_DNS_RESOLVERS.len(), 1),
        )
        .await;
        match result {
            Ok(PollBatch::Fatal(reason)) => BackfillOutcome::Fatal(reason),
            Ok(PollBatch::Winners(winners)) => {
                let mut iter = winners.into_iter();
                let (index, connection, _) = iter.next().expect("non-empty winners");
                for (_, extra, _) in iter {
                    extra.close();
                }
                BackfillOutcome::Added { index, connection }
            }
            Ok(PollBatch::Exhausted) | Err(_) => BackfillOutcome::Exhausted,
        }
    }
}

pub(crate) enum AdmissionOutcome {
    Connected {
        health: Box<Health>,
        verified_indices: [Option<usize>; 2],
        pending: Option<Box<PendingAdmission>>,
        admit_ms: u32,
    },
    Fatal(FatalReason),
    Failed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ConfirmOutcome {
    Verified {
        verified_at: Instant,
        telemetry: ConfirmTelemetry,
    },
    Failed {
        had_warm: bool,
        started_cold: bool,
    },
    Fatal(FatalReason),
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
}

#[derive(Clone, Copy)]
struct WarmCheck {
    hedge: Instant,
    deadline: Instant,
}

#[derive(Clone, Copy)]
pub(crate) struct Check {
    pub(crate) due: Instant,
    pub(crate) fast_fail: bool,
    warm: Option<WarmCheck>,
    pub(crate) cold_deadline: Instant,
}

pub(crate) struct Health {
    paths: [Option<Path>; 2],
    next_round: Instant,
    last_verified: Instant,
    timing: Timing,
}

impl Health {
    pub(crate) async fn admit(proxy: &ProxyConfig, timing: Timing) -> AdmissionOutcome {
        let start = Instant::now();
        let budget = timing.connect + timing.cold_query;
        let deadline = start + budget;
        let head_start = start + ADMISSION_HEAD_START.min(budget / 3);
        let mut attempts = TCP_DNS_RESOLVERS.map(|target| {
            let slot = StreamSlot::default();
            let proxy = proxy.clone();
            let future = admit_cold_query(proxy, target, timing, deadline, slot.clone());
            Some(TrackedAttempt::new(slot, future))
        });

        let mut prefer_port_53 = true;
        loop {
            let batch = if prefer_port_53 {
                match timeout_at(
                    head_start,
                    poll_attempts(&mut attempts, PORT_53_CANDIDATES, 2),
                )
                .await
                {
                    Ok(PollBatch::Exhausted) | Err(_) => {
                        prefer_port_53 = false;
                        continue;
                    }
                    Ok(batch) => batch,
                }
            } else {
                match timeout_at(
                    deadline,
                    poll_attempts(&mut attempts, TCP_DNS_RESOLVERS.len(), 2),
                )
                .await
                {
                    Ok(batch) => batch,
                    Err(_) => return AdmissionOutcome::Failed,
                }
            };

            match batch {
                PollBatch::Fatal(reason) => return AdmissionOutcome::Fatal(reason),
                PollBatch::Exhausted => return AdmissionOutcome::Failed,
                PollBatch::Winners(winners) => {
                    let (paths, verified_indices) = select_admitted_paths(winners);
                    let now = Instant::now();
                    let admit_ms = duration_to_u32_ms(now.saturating_duration_since(start));
                    let pending = if paths[1].is_none() {
                        let candidate = PendingAdmission { attempts, deadline };
                        candidate.has_remaining().then(|| Box::new(candidate))
                    } else {
                        None
                    };
                    return AdmissionOutcome::Connected {
                        health: Box::new(Self {
                            paths,
                            next_round: now,
                            last_verified: now,
                            timing,
                        }),
                        verified_indices,
                        pending,
                        admit_ms,
                    };
                }
            }
        }
    }

    pub(crate) fn primary_resolver_index(&self) -> Option<usize> {
        let target = self.paths[0].as_ref()?.target;
        TCP_DNS_RESOLVERS
            .iter()
            .position(|&resolver| resolver == target)
    }

    /// Merges a background backfill path into the backup slot (promoting a late
    /// `:53` ahead of `:443` without overwriting slot 0). Never refreshes
    /// `last_verified` so old unanswered business requests keep their original
    /// 19.5 s software deadline. Returns `true` if the merged resolver became
    /// the new primary.
    pub(crate) fn merge_backfill(&mut self, index: usize, connection: Connection) -> bool {
        if self.paths[1].is_some() {
            connection.close();
            return false;
        }
        let target = TCP_DNS_RESOLVERS[index];
        self.paths[1] = Some(Path {
            target,
            connection: Some(connection),
        });
        if self.paths[0]
            .as_ref()
            .is_some_and(|path| path.target.port() == 443)
            && target.port() == 53
        {
            self.paths.swap(0, 1);
            true
        } else {
            false
        }
    }

    pub(crate) fn clear_recheck_delay(&mut self) {
        self.next_round = Instant::now();
    }

    pub(crate) fn mark_verified(&mut self, at: Instant) {
        self.last_verified = self.last_verified.max(at);
    }

    pub(crate) fn due(&mut self, activity: &Activity) -> Option<Check> {
        let Pending {
            waiting_since,
            fast_fail,
        } = activity.pending()?;
        for path in self.paths.iter_mut().flatten() {
            path.discard_closed();
        }
        // Reserve the entire confirmation window at the first unanswered request.
        // Rate-limiter queueing and recheck delays never extend the deadline.
        let waiting_deadline =
            waiting_since.map(|since| since.max(self.last_verified) + self.timing.cold_limit);
        if let Some(fast_fail) = fast_fail {
            // Consecutive <stall fast failures force a fresh cold confirmation even
            // when old warm sockets remain open, so a broken new-connection path
            // (e.g. TLS/REALITY mismatch or refused CONNECT) cannot hide behind them.
            // Clamp the failure anchor to keep at least (cold_limit - stall) budget
            // when earlier failures in the streak happened several seconds ago.
            let anchor = fast_fail
                .first
                .max(
                    fast_fail
                        .triggered
                        .checked_sub(self.timing.stall)
                        .unwrap_or(fast_fail.first),
                )
                .max(self.last_verified);
            let fail_deadline = anchor + self.timing.cold_limit;
            let cold_deadline =
                waiting_deadline.map_or(fail_deadline, |deadline| deadline.min(fail_deadline));
            let due = fast_fail.triggered.max(self.next_round).min(cold_deadline);
            return Some(Check {
                due,
                fast_fail: true,
                warm: None,
                cold_deadline,
            });
        }
        let since = waiting_since?;
        let cold_deadline = waiting_deadline?;
        let has_warm = self
            .paths
            .iter()
            .flatten()
            .any(|path| path.connection.is_some());
        let due = (since + self.timing.stall)
            .max(self.next_round)
            .min(cold_deadline);
        if has_warm {
            let deadline = (due + self.timing.warm_query).min(cold_deadline);
            let hedge = (due + self.timing.warm_head_start).min(deadline);
            Some(Check {
                due,
                fast_fail: false,
                warm: Some(WarmCheck { hedge, deadline }),
                cold_deadline,
            })
        } else {
            Some(Check {
                due,
                fast_fail: false,
                warm: None,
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
        backfill_rx: Option<oneshot::Receiver<(usize, Connection)>>,
    ) -> ConfirmOutcome {
        let outcome = self
            .run_confirm(proxy, limiter, activity, check, began, backfill_rx)
            .await;
        match outcome {
            ConfirmOutcome::Verified { verified_at, .. } => {
                self.next_round = Instant::now() + self.timing.recheck;
                self.last_verified = self.last_verified.max(verified_at);
            }
            ConfirmOutcome::Failed { .. } | ConfirmOutcome::Fatal(_) => {
                self.next_round = Instant::now() + self.timing.recheck;
            }
        }
        outcome
    }

    /// Runs a single confirmation round strictly bounded by `check.cold_deadline`.
    ///
    /// - When `check.fast_fail == true`, warm sockets (including any arriving
    ///   backfill warm connection) are NEVER probed; only fresh cold dials
    ///   (including any newly merged backfill target) or business progress may
    ///   verify the round.
    /// - When a same-generation backfill arrives via `backfill_rx` before
    ///   `check.cold_deadline`, it is adopted concurrently without interrupting
    ///   in-flight probes or cold dials and without extending `check.cold_deadline`.
    /// - Linger is cleared (FIN) ONLY in the synchronous winner-election branch
    ///   when a legal winner exists with zero fatals; fatal errors, winnerless
    ///   timeouts, and cancellations always preserve `SO_LINGER(0)` (RST).
    async fn run_confirm(
        &mut self,
        proxy: &ProxyConfig,
        limiter: &DialLimiter,
        activity: &Activity,
        check: Check,
        began: Instant,
        mut backfill_rx: Option<oneshot::Receiver<(usize, Connection)>>,
    ) -> ConfirmOutcome {
        let cold_deadline = check.cold_deadline;
        let fast_fail = check.fast_fail;
        let trigger = if fast_fail {
            ConfirmTrigger::FastFail
        } else {
            ConfirmTrigger::Stall
        };
        activity.begin_confirmation(began);
        let had_warm = self
            .paths
            .iter()
            .flatten()
            .any(|path| path.connection.is_some());
        let started_cold = Arc::new(AtomicBool::new(false));
        let mut targets = [
            self.paths[0].as_ref().map(|path| path.target),
            self.paths[1].as_ref().map(|path| path.target),
        ];

        let mut warm_probes: [Option<TrackedWarmProbe>; 2] = if let Some(warm) = check.warm {
            debug_assert!(!fast_fail, "fast_fail rounds must never run warm probes");
            [
                self.paths[0]
                    .as_mut()
                    .and_then(|path| path.connection.take())
                    .map(|conn| TrackedWarmProbe::new(conn, warm.deadline)),
                self.paths[1]
                    .as_mut()
                    .and_then(|path| path.connection.take())
                    .map(|conn| TrackedWarmProbe::new(conn, warm.deadline)),
            ]
        } else {
            [None, None]
        };

        let mut warm_ok: [Option<Instant>; 2] = [None, None];
        let mut first_warm_proof: Option<Instant> = None;
        let mut warm_winners: [Option<Connection>; 2] = [None, None];
        let mut warm_losers: Vec<Connection> = Vec::new();
        let mut extra_conns: Vec<Connection> = Vec::new();
        let mut backfill_info: Option<usize> = None;
        let mut backfill_parked: Option<Connection> = None;
        let mut cold_result: Option<(usize, Connection, Instant, Duration)> = None;
        let mut business_ok: Option<Instant> = None;
        let mut fatal_reason: Option<FatalReason> = None;

        // Phase 1 (warm-only head-start) runs only when `check.warm` is set (`!fast_fail`).
        let mut enter_phase2 = check.warm.is_none();
        if let Some(warm) = check.warm {
            let hedge_sleep = sleep_until(warm.hedge);
            tokio::pin!(hedge_sleep);

            let phase1_fatal = poll_fn(|cx| {
                if let Some(rx) = backfill_rx.as_mut()
                    && let Poll::Ready(res) = Pin::new(rx).poll(cx)
                {
                    backfill_rx = None;
                    if let Ok((index, conn)) = res {
                        let now = Instant::now();
                        if targets[1].is_none() && now < cold_deadline {
                            let target = TCP_DNS_RESOLVERS[index];
                            targets[1] = Some(target);
                            backfill_info = Some(index);
                            let warm_deadline = (now + self.timing.warm_query).min(cold_deadline);
                            warm_probes[1] = Some(TrackedWarmProbe::new(conn, warm_deadline));
                        } else {
                            extra_conns.push(conn);
                        }
                    }
                }

                let mut fatal = None;
                for i in 0..2 {
                    if let Some(probe) = warm_probes[i].as_mut()
                        && let Poll::Ready((res, conn)) = probe.future.as_mut().poll(cx)
                    {
                        warm_probes[i] = None;
                        match res {
                            ProbeSlotResult::Verified(at) => {
                                warm_ok[i] = Some(at);
                                warm_winners[i] = conn;
                            }
                            ProbeSlotResult::Fatal(reason) => {
                                fatal = FatalReason::merge(fatal, reason);
                            }
                            ProbeSlotResult::Transient => {
                                if let Some(c) = conn {
                                    warm_losers.push(c);
                                }
                            }
                        }
                    }
                }
                if fatal.is_some() {
                    return Poll::Ready(fatal);
                }
                if warm_ok.iter().any(Option::is_some)
                    || warm_probes.iter().all(Option::is_none)
                    || hedge_sleep.as_mut().poll(cx).is_ready()
                {
                    return Poll::Ready(None);
                }
                Poll::Pending
            })
            .await;

            if let Some(reason) = phase1_fatal {
                fatal_reason = Some(reason);
            } else if let Some(first_verified) = warm_ok.into_iter().flatten().max() {
                first_warm_proof = warm_ok.into_iter().flatten().min();
                // One warm socket already confirmed health. Give any in-flight sibling
                // a bounded grace window to preserve it without starving the next round.
                let sibling_deadline = warm
                    .deadline
                    .min(first_verified + self.timing.sibling_grace());
                for i in 0..2 {
                    if fatal_reason.is_some() {
                        break;
                    }
                    if let Some(mut probe) = warm_probes[i].take() {
                        match timeout_at(sibling_deadline, &mut probe.future).await {
                            Ok((ProbeSlotResult::Verified(at), conn)) => {
                                warm_ok[i] = Some(at);
                                warm_winners[i] = conn;
                            }
                            Ok((ProbeSlotResult::Fatal(reason), _)) => {
                                fatal_reason = FatalReason::merge(fatal_reason, reason);
                            }
                            Ok((ProbeSlotResult::Transient, conn)) => {
                                if let Some(c) = conn {
                                    warm_losers.push(c);
                                }
                            }
                            Err(_) => {
                                // Grace timed out with legal winner already elected and
                                // zero fatals: retire losing warm probe cleanly with FIN.
                                probe.slot.clear_linger();
                                drop(probe);
                            }
                        }
                    }
                }
            } else if let Some(at) = activity.last_received_since(began) {
                for probe in warm_probes.iter_mut().filter_map(Option::take) {
                    probe.slot.clear_linger();
                    drop(probe);
                }
                business_ok = Some(at);
            } else {
                enter_phase2 = true;
            }
        }

        // Phase 2: concurrent warm probes (when `!fast_fail`), cold dials,
        // same-generation backfill adoption, and business activity, strictly
        // bounded by `cold_deadline`.
        if enter_phase2 && fatal_reason.is_none() {
            let mut cold_attempts: [Option<TrackedAttempt<'_>>; 2] = [
                targets[0].map(|target| {
                    make_cold_attempt(
                        target,
                        true,
                        proxy,
                        limiter,
                        self.timing,
                        cold_deadline,
                        Arc::clone(&started_cold),
                    )
                }),
                targets[1].map(|target| {
                    make_cold_attempt(
                        target,
                        false,
                        proxy,
                        limiter,
                        self.timing,
                        cold_deadline,
                        Arc::clone(&started_cold),
                    )
                }),
            ];
            let mut backfill_cold_hedge: Option<Pin<Box<Sleep>>> = None;
            let business = activity.wait_received_since(began);
            let deadline_sleep = sleep_until(cold_deadline);
            tokio::pin!(business);
            tokio::pin!(deadline_sleep);

            poll_fn(|cx| {
                // 1. Adopt same-generation backfill concurrently within `cold_deadline`
                //    without interrupting any in-flight warm probe or cold dial.
                if let Some(rx) = backfill_rx.as_mut()
                    && let Poll::Ready(res) = Pin::new(rx).poll(cx)
                {
                    backfill_rx = None;
                    if let Ok((index, conn)) = res {
                        let now = Instant::now();
                        if targets[1].is_none() && now < cold_deadline {
                            let target = TCP_DNS_RESOLVERS[index];
                            targets[1] = Some(target);
                            backfill_info = Some(index);
                            if fast_fail {
                                // Fast-fail rounds strictly forbid warm rescue: park the
                                // backfill connection untouched and launch a fresh cold dial
                                // for the newly admitted target within the same cold_deadline.
                                backfill_parked = Some(conn);
                                cold_attempts[1] = Some(make_cold_attempt(
                                    target,
                                    false,
                                    proxy,
                                    limiter,
                                    self.timing,
                                    cold_deadline,
                                    Arc::clone(&started_cold),
                                ));
                            } else {
                                let warm_deadline =
                                    (now + self.timing.warm_query).min(cold_deadline);
                                let hedge_at =
                                    (now + self.timing.warm_head_start).min(cold_deadline);
                                warm_probes[1] = Some(TrackedWarmProbe::new(conn, warm_deadline));
                                backfill_cold_hedge = Some(Box::pin(sleep_until(hedge_at)));
                            }
                        } else {
                            extra_conns.push(conn);
                        }
                    }
                }

                // 2. Poll ALL active warm probes BEFORE polling cold attempts so a warm
                //    fatal immediately short-circuits without letting the cold group
                //    clear linger on any losing cold sibling.
                let mut newly_warm = false;
                let mut warm_fatal = None;
                for i in 0..2 {
                    if let Some(probe) = warm_probes[i].as_mut()
                        && let Poll::Ready((res, conn)) = probe.future.as_mut().poll(cx)
                    {
                        warm_probes[i] = None;
                        match res {
                            ProbeSlotResult::Verified(at) => {
                                warm_ok[i] = Some(at);
                                warm_winners[i] = conn;
                                newly_warm = true;
                            }
                            ProbeSlotResult::Fatal(reason) => {
                                warm_fatal = FatalReason::merge(warm_fatal, reason);
                            }
                            ProbeSlotResult::Transient => {
                                if let Some(c) = conn {
                                    warm_losers.push(c);
                                }
                                if i == 1
                                    && backfill_cold_hedge.take().is_some()
                                    && cold_attempts[1].is_none()
                                    && let Some(target) = targets[1]
                                {
                                    cold_attempts[1] = Some(make_cold_attempt(
                                        target,
                                        false,
                                        proxy,
                                        limiter,
                                        self.timing,
                                        cold_deadline,
                                        Arc::clone(&started_cold),
                                    ));
                                }
                            }
                        }
                    }
                }
                if let Some(reason) = warm_fatal {
                    fatal_reason = FatalReason::merge(fatal_reason, reason);
                    return Poll::Ready(());
                }

                // 3. Fire delayed cold hedge for a non-fast-fail backfill once its warm
                //    head-start elapses (skip spawning a new dial if warm already won).
                if !newly_warm
                    && let Some(hedge) = backfill_cold_hedge.as_mut()
                    && hedge.as_mut().poll(cx).is_ready()
                {
                    backfill_cold_hedge = None;
                    if cold_attempts[1].is_none()
                        && let Some(target) = targets[1]
                    {
                        cold_attempts[1] = Some(make_cold_attempt(
                            target,
                            false,
                            proxy,
                            limiter,
                            self.timing,
                            cold_deadline,
                            Arc::clone(&started_cold),
                        ));
                    }
                }

                // 4. Poll ALL active cold attempts in one pass BEFORE deciding whether a
                //    warm or cold OK wins, so a same-poll cold FatalHijack / FatalAuth
                //    always overrides a same-poll warm OK and preserves SO_LINGER(0).
                let mut cold_fatal = None;
                let mut cold_winners = Vec::new();
                for (index, slot) in cold_attempts.iter_mut().enumerate() {
                    if let Some(attempt) = slot.as_mut()
                        && let Poll::Ready(outcome) = attempt.future.as_mut().poll(cx)
                    {
                        *slot = None;
                        match outcome {
                            AttemptOutcome::Fatal(reason) => {
                                cold_fatal = FatalReason::merge(cold_fatal, reason);
                            }
                            AttemptOutcome::Ok(conn, queue_wait) => {
                                cold_winners.push((index, conn, queue_wait));
                            }
                            AttemptOutcome::Transient => {}
                        }
                    }
                }
                if let Some(reason) = cold_fatal {
                    fatal_reason = FatalReason::merge(fatal_reason, reason);
                    return Poll::Ready(());
                }

                // 5. Legal warm winner with zero fatals across both warm and cold ->
                //    retire any same-poll cold winners and remaining cold/warm losers
                //    synchronously with FIN (zero `.await` before drop).
                if newly_warm {
                    first_warm_proof = warm_ok.into_iter().flatten().min();
                    for (_, extra, _) in cold_winners {
                        extra.close();
                    }
                    for attempt in cold_attempts.iter_mut().filter_map(Option::take) {
                        attempt.slot.clear_linger();
                        drop(attempt);
                    }
                    for probe in warm_probes.iter_mut().filter_map(Option::take) {
                        probe.slot.clear_linger();
                        drop(probe);
                    }
                    return Poll::Ready(());
                }

                if !cold_winners.is_empty() {
                    cold_winners.sort_by_key(|(idx, _, _)| {
                        usize::from(targets[*idx].is_some_and(|t| t.port() == 443))
                    });
                    let mut iter = cold_winners.into_iter();
                    let (winner_idx, winner_conn, winner_queue_wait) =
                        iter.next().expect("non-empty winners");
                    for (_, extra, _) in iter {
                        extra.close();
                    }
                    for attempt in cold_attempts.iter_mut().filter_map(Option::take) {
                        attempt.slot.clear_linger();
                        drop(attempt);
                    }
                    for probe in warm_probes.iter_mut().filter_map(Option::take) {
                        probe.slot.clear_linger();
                        drop(probe);
                    }
                    cold_result = Some((
                        winner_idx,
                        winner_conn,
                        Instant::now(),
                        winner_queue_wait,
                    ));
                    return Poll::Ready(());
                }

                // 6. Business progress observed since `began` (zero fatals).
                if let Poll::Ready(at) = business.as_mut().poll(cx) {
                    for attempt in cold_attempts.iter_mut().filter_map(Option::take) {
                        attempt.slot.clear_linger();
                        drop(attempt);
                    }
                    for probe in warm_probes.iter_mut().filter_map(Option::take) {
                        probe.slot.clear_linger();
                        drop(probe);
                    }
                    business_ok = Some(at);
                    return Poll::Ready(());
                }

                // 7. Strict original `cold_deadline`: never extend confirmation past it,
                //    and never clear linger on winnerless timeout (RST).
                if deadline_sleep.as_mut().poll(cx).is_ready() {
                    return Poll::Ready(());
                }

                // 8. All active attempts finished transiently and no backfill is pending.
                if warm_probes.iter().all(Option::is_none)
                    && cold_attempts.iter().all(Option::is_none)
                    && backfill_cold_hedge.is_none()
                    && backfill_rx.is_none()
                {
                    return Poll::Ready(());
                }

                Poll::Pending
            })
            .await;
        }

        if let Some(reason) = fatal_reason {
            // Revocation path: drop all connections without clearing linger (RST).
            return ConfirmOutcome::Fatal(reason);
        }

        let has_winner =
            cold_result.is_some() || warm_ok.iter().any(Option::is_some) || business_ok.is_some();
        if !has_winner {
            // Winnerless timeout/failure: keep SO_LINGER(0) intact (RST) on every socket.
            // Still record a verified backfill target (without connection or last_verified
            // bump) in case gateway.rs rescues via a concurrent business reply.
            if let Some(index) = backfill_info
                && self.paths[1].is_none()
            {
                let target = TCP_DNS_RESOLVERS[index];
                self.paths[1] = Some(Path {
                    target,
                    connection: None,
                });
                if self.paths[0]
                    .as_ref()
                    .is_some_and(|path| path.target.port() == 443)
                    && target.port() == 53
                {
                    self.paths.swap(0, 1);
                }
            }
            return ConfirmOutcome::Failed {
                had_warm,
                started_cold: started_cold.load(Ordering::Acquire),
            };
        }

        // Legal winner elected with zero fatals: install backfill path (if any), restore
        // verified connections, close defeated connections cleanly with FIN, and promote
        // late `:53` ahead of `:443`.
        if let Some(index) = backfill_info
            && self.paths[1].is_none()
        {
            self.paths[1] = Some(Path {
                target: TCP_DNS_RESOLVERS[index],
                connection: None,
            });
        }
        for (index, conn) in warm_winners.into_iter().enumerate() {
            if let Some(conn) = conn
                && let Some(old) = self.paths[index]
                    .as_mut()
                    .expect("verified target")
                    .connection
                    .replace(conn)
            {
                old.close();
            }
        }
        let cold_verified = cold_result.as_ref().map(|(_, _, at, wait)| (*at, *wait));
        if let Some((index, conn, _, _)) = cold_result
            && let Some(old) = self.paths[index]
                .as_mut()
                .expect("verified target")
                .connection
                .replace(conn)
        {
            old.close();
        }
        if let Some(conn) = backfill_parked {
            if let Some(path) = self.paths[1].as_mut()
                && path.connection.is_none()
            {
                path.connection = Some(conn);
            } else {
                conn.close();
            }
        }
        for conn in warm_losers {
            conn.close();
        }
        for conn in extra_conns {
            conn.close();
        }
        if self.paths[0]
            .as_ref()
            .is_some_and(|path| path.target.port() == 443)
            && self.paths[1]
                .as_ref()
                .is_some_and(|path| path.target.port() == 53)
        {
            self.paths.swap(0, 1);
        }

        let (verified_at, winner, first_proof_at, queue_wait) =
            if let Some((at, wait)) = cold_verified {
                (at, ConfirmWinner::Cold, at, wait)
            } else if let Some(first_at) = first_warm_proof {
                let latest = warm_ok.into_iter().flatten().max().unwrap_or(first_at);
                (latest, ConfirmWinner::Warm, first_at, Duration::ZERO)
            } else {
                let latest = business_ok.expect("has_winner checked above");
                let first_at = activity.first_received_since(began).unwrap_or(latest);
                (latest, ConfirmWinner::Business, first_at, Duration::ZERO)
            };

        ConfirmOutcome::Verified {
            verified_at,
            telemetry: ConfirmTelemetry {
                trigger,
                had_warm,
                started_cold: started_cold.load(Ordering::Acquire),
                winner,
                queue_wait_ms: duration_to_u32_ms(queue_wait),
                first_proof_ms: duration_to_u32_ms(first_proof_at.saturating_duration_since(began)),
            },
        }
    }
}

fn select_admitted_paths(
    winners: Vec<(usize, Connection, Duration)>,
) -> ([Option<Path>; 2], [Option<usize>; 2]) {
    let mut paths = [None, None];
    let mut verified_indices = [None, None];
    let mut iter = winners.into_iter();
    for slot_idx in 0..2 {
        let Some((resolver_idx, conn, _)) = iter.next() else {
            break;
        };
        paths[slot_idx] = Some(Path {
            target: TCP_DNS_RESOLVERS[resolver_idx],
            connection: Some(conn),
        });
        verified_indices[slot_idx] = Some(resolver_idx);
    }
    for (_, extra, _) in iter {
        extra.close();
    }
    if paths[0]
        .as_ref()
        .is_some_and(|p| p.target.port() == 443)
        && paths[1]
            .as_ref()
            .is_some_and(|p| p.target.port() == 53)
    {
        paths.swap(0, 1);
        verified_indices.swap(0, 1);
    }
    (paths, verified_indices)
}

enum ProbeSlotResult {
    Verified(Instant),
    Transient,
    Fatal(FatalReason),
}

struct TrackedWarmProbe {
    slot: StreamSlot,
    future: Pin<Box<dyn Future<Output = (ProbeSlotResult, Option<Connection>)> + Send>>,
}

impl TrackedWarmProbe {
    fn new(conn: Connection, deadline: Instant) -> Self {
        let slot = StreamSlot::default();
        let arc = Arc::new(conn.stream);
        slot.bind(&arc);
        let mut shared = socks5::SharedStream::from_arc(arc);
        let id = conn.next_id;
        let next_id = id.wrapping_add(1);
        let clear_slot = slot.clone();
        let future = Box::pin(async move {
            match timeout_at(deadline, dns::probe_io(&mut shared, id)).await {
                Ok(ProbeOutcome::Ok) => {
                    clear_slot.clear();
                    (
                        ProbeSlotResult::Verified(Instant::now()),
                        Some(Connection {
                            stream: shared.into_inner(),
                            next_id,
                        }),
                    )
                }
                Ok(ProbeOutcome::FatalHijack(_)) => {
                    // Keep SO_LINGER(0) intact on hijack.
                    (ProbeSlotResult::Fatal(FatalReason::Hijack), None)
                }
                Ok(ProbeOutcome::Transient) | Err(_) => {
                    // Preserve SO_LINGER(0): caller clears linger (FIN) ONLY when the
                    // round elects a legal winner with zero fatals.
                    clear_slot.clear();
                    (
                        ProbeSlotResult::Transient,
                        Some(Connection {
                            stream: shared.into_inner(),
                            next_id,
                        }),
                    )
                }
            }
        });
        Self { slot, future }
    }
}

fn make_cold_attempt<'a>(
    target: SocketAddrV4,
    primary: bool,
    proxy: &ProxyConfig,
    limiter: &'a DialLimiter,
    timing: Timing,
    deadline: Instant,
    started_cold: Arc<AtomicBool>,
) -> TrackedAttempt<'a> {
    let slot = StreamSlot::default();
    let dial_slot = slot.clone();
    let proxy = proxy.clone();
    TrackedAttempt {
        future: Box::pin(async move {
            let Ok(queue_wait) = timeout_at(deadline, limiter.acquire(primary)).await else {
                return AttemptOutcome::Transient;
            };
            if Instant::now() >= deadline {
                return AttemptOutcome::Transient;
            }
            started_cold.store(true, Ordering::Release);
            match steady_cold_query(proxy, target, timing, deadline, dial_slot).await {
                AttemptOutcome::Ok(conn, _) => AttemptOutcome::Ok(conn, queue_wait),
                other => other,
            }
        }),
        slot,
    }
}

async fn admit_cold_query(
    proxy: ProxyConfig,
    target: SocketAddrV4,
    timing: Timing,
    deadline: Instant,
    slot: StreamSlot,
) -> AttemptOutcome {
    let now = Instant::now();
    if now >= deadline {
        return AttemptOutcome::Transient;
    }
    let mut shared = match socks5::connect_tracked(
        &proxy,
        target,
        deadline.min(now + timing.connect),
        &slot,
    )
    .await
    {
        Ok(shared) => shared,
        Err(err) if err.is_auth_failure() => return AttemptOutcome::Fatal(FatalReason::Auth),
        Err(_) => return AttemptOutcome::Transient,
    };
    let mut next_id = 0u16;
    match timeout_at(deadline, dns::admit_probe_io(&mut shared, &mut next_id)).await {
        Ok(ProbeOutcome::Ok) => {
            slot.clear();
            AttemptOutcome::Ok(
                Connection {
                    stream: shared.into_inner(),
                    next_id,
                },
                Duration::ZERO,
            )
        }
        Ok(ProbeOutcome::FatalHijack(_)) => AttemptOutcome::Fatal(FatalReason::Hijack),
        // Winnerless timeout or transient probe failure keeps SO_LINGER(0) intact (RST).
        Ok(ProbeOutcome::Transient) | Err(_) => AttemptOutcome::Transient,
    }
}

async fn steady_cold_query(
    proxy: ProxyConfig,
    target: SocketAddrV4,
    timing: Timing,
    deadline: Instant,
    slot: StreamSlot,
) -> AttemptOutcome {
    let now = Instant::now();
    if now >= deadline {
        return AttemptOutcome::Transient;
    }
    let mut shared = match socks5::connect_tracked(
        &proxy,
        target,
        deadline.min(now + timing.connect),
        &slot,
    )
    .await
    {
        Ok(shared) => shared,
        Err(err) if err.is_auth_failure() => return AttemptOutcome::Fatal(FatalReason::Auth),
        Err(_) => return AttemptOutcome::Transient,
    };
    match timeout_at(deadline, dns::probe_io(&mut shared, 0)).await {
        Ok(ProbeOutcome::Ok) => {
            slot.clear();
            AttemptOutcome::Ok(
                Connection {
                    stream: shared.into_inner(),
                    next_id: 1,
                },
                Duration::ZERO,
            )
        }
        Ok(ProbeOutcome::FatalHijack(_)) => AttemptOutcome::Fatal(FatalReason::Hijack),
        // Winnerless timeout or transient probe failure keeps SO_LINGER(0) intact (RST).
        Ok(ProbeOutcome::Transient) | Err(_) => AttemptOutcome::Transient,
    }
}

enum PollBatch {
    Winners(Vec<(usize, Connection, Duration)>),
    Fatal(FatalReason),
    Exhausted,
}

/// Polls `attempts[..active_len]` in a single synchronous pass per wake.
///
/// - Any `Fatal` (`Hijack` or `Auth`) in the polled pass overrides all same-pass
///   `Ok` results and leaves every remaining socket with `SO_LINGER(0)` intact.
/// - When `winners.len() >= retire_threshold`, the final winners for this group
///   are known with zero fatals, so all remaining pending losers across the
///   entire `attempts` array have `clear_linger()` called and are dropped in
///   the same synchronous poll branch (zero `.await` between clearing linger
///   and dropping).
/// - When `winners.len() < retire_threshold` (e.g., first path won during
///   admission while remaining candidates move to background backfill), losing
///   candidates are NOT cleared or dropped here.
async fn poll_attempts(
    attempts: &mut [Option<TrackedAttempt<'_>>],
    active_len: usize,
    retire_threshold: usize,
) -> PollBatch {
    poll_fn(|cx| {
        let mut fatal = None;
        let mut winners = Vec::new();
        for (index, slot) in attempts[..active_len].iter_mut().enumerate() {
            if let Some(attempt) = slot.as_mut()
                && let Poll::Ready(outcome) = attempt.future.as_mut().poll(cx)
            {
                *slot = None;
                match outcome {
                    AttemptOutcome::Fatal(reason) => {
                        fatal = FatalReason::merge(fatal, reason);
                    }
                    AttemptOutcome::Ok(conn, queue_wait) => {
                        winners.push((index, conn, queue_wait));
                    }
                    AttemptOutcome::Transient => {}
                }
            }
        }
        if let Some(reason) = fatal {
            // Revocation path: keep SO_LINGER(0) on all sockets.
            return Poll::Ready(PollBatch::Fatal(reason));
        }
        if !winners.is_empty() {
            // Prefer :53 ahead of :443 when multiple candidates succeed in the same poll.
            winners.sort_by_key(|(idx, _, _)| usize::from(TCP_DNS_RESOLVERS[*idx].port() == 443));
            if winners.len() >= retire_threshold {
                for entry in attempts.iter_mut() {
                    if let Some(loser) = entry.take() {
                        loser.slot.clear_linger();
                        drop(loser);
                    }
                }
            }
            return Poll::Ready(PollBatch::Winners(winners));
        }
        if attempts[..active_len].iter().all(Option::is_none) {
            Poll::Ready(PollBatch::Exhausted)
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

    #[test]
    fn cold_due_respects_stall_window_when_no_warm_sockets() {
        let now = Instant::now();
        let past = now - Duration::from_secs(10);
        let mut health = Health {
            paths: [
                Some(Path {
                    target: TCP_DNS_RESOLVERS[0],
                    connection: None,
                }),
                None,
            ],
            next_round: past,
            last_verified: past,
            timing: PRODUCTION,
        };
        let activity = Activity::new(Arc::new(Notify::new()), PRODUCTION.stall);
        let mut tracked = activity.track();
        tracked.waiting();
        let pending_since = activity.pending().unwrap().waiting_since.unwrap();
        let check = health.due(&activity).expect("pending work yields check");
        assert!(check.warm.is_none());
        assert!(!check.fast_fail);
        assert_eq!(check.due, pending_since + PRODUCTION.stall);
        assert_eq!(check.cold_deadline, pending_since + PRODUCTION.cold_limit);
    }

    #[test]
    fn fast_fail_spaced_across_window_preserves_cold_budget_when_no_waiting_flow() {
        let now = Instant::now();
        let first = now - Duration::from_secs(25);
        let second = now - Duration::from_secs(12);
        let past = now - Duration::from_secs(60);
        let mut health = Health {
            paths: [
                Some(Path {
                    target: TCP_DNS_RESOLVERS[0],
                    connection: None,
                }),
                None,
            ],
            next_round: past,
            last_verified: past,
            timing: PRODUCTION,
        };
        let activity = Activity::new(Arc::new(Notify::new()), PRODUCTION.stall);
        activity.record_fast_failure_at(first);
        activity.record_fast_failure_at(second);
        activity.record_fast_failure_at(now);

        let pending = activity.pending().expect("spaced fast failures trigger");
        assert!(pending.waiting_since.is_none());
        let check = health.due(&activity).expect("fast fail yields check");
        assert!(check.warm.is_none());
        assert!(check.fast_fail);
        assert_eq!(check.due, now);
        assert!(
            check.cold_deadline >= now + PRODUCTION.cold_limit - PRODUCTION.stall,
            "spaced fast failures must keep full cold budget: due={:?}, cold_deadline={:?}",
            check.due,
            check.cold_deadline
        );
    }

    #[test]
    fn fast_fail_due_forces_cold_check_with_full_high_rtt_budget() {
        let now = Instant::now();
        let past = now - Duration::from_secs(30);
        let mut health = Health {
            paths: [
                Some(Path {
                    target: TCP_DNS_RESOLVERS[0],
                    connection: None,
                }),
                None,
            ],
            next_round: past,
            last_verified: past,
            timing: PRODUCTION,
        };
        let activity = Activity::new(Arc::new(Notify::new()), PRODUCTION.stall);
        for _ in 0..crate::activity::FAST_FAIL_THRESHOLD {
            activity.record_fast_failure();
        }
        let fast_fail = activity.pending().unwrap().fast_fail.unwrap();
        let check = health.due(&activity).expect("fast fail yields check");
        assert!(check.warm.is_none());
        assert_eq!(check.due, fast_fail.triggered);
        assert!(
            check.cold_deadline.saturating_duration_since(check.due)
                >= PRODUCTION.cold_limit - PRODUCTION.stall,
            "cold budget must preserve high-RTT headroom"
        );
    }

    #[test]
    fn production_timing_preserves_silent_loss_and_high_rtt_invariants() {
        // Hard #41 silent-loss upper bound (<=20s including revocation flush).
        assert!(PRODUCTION.cold_limit <= Duration::from_millis(19_500));
        // Admission cold budget stays within 16s.
        assert!(PRODUCTION.connect + PRODUCTION.cold_query <= Duration::from_secs(16));
        // Stall & warm head-start absorb steady 1.4s-2.2s RTT turns without premature probes/dials.
        assert!(PRODUCTION.stall >= Duration::from_millis(2_500));
        assert!(PRODUCTION.warm_head_start >= Duration::from_millis(2_500));
        assert!(PRODUCTION.warm_head_start <= PRODUCTION.warm_query);
        // Round 1 silent warm drop still leaves >=14.5s for high-RTT cold dial.
        let round1_cold = PRODUCTION.cold_limit - PRODUCTION.stall - PRODUCTION.warm_head_start;
        assert!(
            round1_cold >= Duration::from_millis(14_500),
            "round 1 cold budget too tight: {round1_cold:?}"
        );
        // Round 2 after a stalled warm sibling still leaves >=14.5s for cold dial.
        let round2_cold = PRODUCTION.cold_limit
            - PRODUCTION.sibling_grace()
            - PRODUCTION.recheck
            - PRODUCTION.warm_head_start;
        assert!(
            round2_cold >= Duration::from_millis(14_500),
            "round 2 cold budget too tight: {round2_cold:?}"
        );
        // Cold-only path (!has_warm) after stall preserves full connect + cold_query
        // budget and keeps >=14.5s even after a recheck throttle interval.
        assert!(
            PRODUCTION.cold_limit - PRODUCTION.stall >= PRODUCTION.connect + PRODUCTION.cold_query,
            "cold-only path budget too tight"
        );
        assert!(
            PRODUCTION.cold_limit - PRODUCTION.stall - PRODUCTION.recheck
                >= Duration::from_millis(14_500),
            "post-recheck cold budget too tight"
        );
    }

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

    #[test]
    fn dial_limiter_orders_and_spaces_across_five_independent_runtimes() {
        let limiter = Arc::new(DialLimiter::new(Duration::from_millis(40)));
        let setup_rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        setup_rt.block_on(limiter.acquire(false));

        let barrier = Arc::new(std::sync::Barrier::new(5));
        let recorded = Arc::new(SyncMutex::new(Vec::new()));
        let mut handles = Vec::new();
        for account in 0..5 {
            let limiter = Arc::clone(&limiter);
            let barrier = Arc::clone(&barrier);
            let recorded = Arc::clone(&recorded);
            handles.push(std::thread::spawn(move || {
                let rt = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                    .unwrap();
                rt.block_on(async move {
                    // Enqueue backup first, then yield so primary preempts across runtimes.
                    let l_backup = Arc::clone(&limiter);
                    let r_backup = Arc::clone(&recorded);
                    let backup = tokio::spawn(async move {
                        l_backup.acquire(false).await;
                        r_backup
                            .lock()
                            .push((account, false, std::time::Instant::now()));
                    });
                    tokio::task::yield_now().await;
                    barrier.wait();
                    limiter.acquire(true).await;
                    recorded
                        .lock()
                        .push((account, true, std::time::Instant::now()));
                    backup.await.unwrap();
                });
            }));
        }
        for handle in handles {
            handle.join().unwrap();
        }
        let mut granted = recorded.lock().clone();
        granted.sort_by_key(|entry| entry.2);
        assert_eq!(granted.len(), 10);
        assert!(
            granted[..5].iter().all(|(_, primary, _)| *primary),
            "all 5 primaries must precede backups across runtimes: {granted:?}"
        );
        assert!(
            granted[5..].iter().all(|(_, primary, _)| !*primary),
            "all 5 backups follow primaries: {granted:?}"
        );
        for pair in granted.windows(2) {
            assert!(
                pair[1].2.saturating_duration_since(pair[0].2) >= Duration::from_millis(30),
                "multi-runtime spacing violated between {:?} and {:?}",
                pair[0],
                pair[1]
            );
        }
    }

    #[tokio::test]
    async fn same_poll_three_winners_closes_third_connection_with_fin() {
        use socket2::SockRef;
        use tokio::io::AsyncReadExt;
        use tokio::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();

        let mut servers = Vec::new();
        let mut clients = Vec::new();
        for _ in 0..3 {
            let connect = TcpStream::connect(addr);
            let accept = listener.accept();
            let (client, server) = tokio::join!(connect, accept);
            let client = client.unwrap();
            let (server, _) = server.unwrap();
            // Arm SO_LINGER(0) just like socks5::connect_tracked does.
            SockRef::from(&client)
                .set_linger(Some(Duration::ZERO))
                .unwrap();
            clients.push(Connection {
                stream: client,
                next_id: 2,
            });
            servers.push(server);
        }

        // All 3 candidates become ready in the exact same poll tick.
        let mut c = clients.into_iter();
        let c0 = c.next().unwrap();
        let c1 = c.next().unwrap();
        let c2 = c.next().unwrap();
        let mut attempts = [
            Some(TrackedAttempt::new(
                StreamSlot::default(),
                async move { AttemptOutcome::Ok(c0, Duration::ZERO) },
            )),
            Some(TrackedAttempt::new(
                StreamSlot::default(),
                async move { AttemptOutcome::Ok(c1, Duration::ZERO) },
            )),
            Some(TrackedAttempt::new(
                StreamSlot::default(),
                async move { AttemptOutcome::Ok(c2, Duration::ZERO) },
            )),
            None,
            None,
        ];

        let batch = poll_attempts(&mut attempts, PORT_53_CANDIDATES, 2).await;
        let PollBatch::Winners(winners) = batch else {
            panic!("expected 3 same-poll winners");
        };
        assert_eq!(winners.len(), 3);

        // Exercise the production selection helper directly: keep top 2 and close 3rd+ with FIN.
        let (paths, verified) = select_admitted_paths(winners);
        assert!(verified[0].is_some() && verified[1].is_some());

        // Peer of the 3rd winner must see clean EOF (FIN), not ConnectionReset (RST).
        let mut third_peer = servers.remove(2);
        let mut buf = [0u8; 1];
        let read = tokio::time::timeout(Duration::from_secs(1), third_peer.read(&mut buf))
            .await
            .expect("3rd winner closed promptly");
        assert!(
            matches!(read, Ok(0)),
            "3rd excess same-poll winner must close with FIN, got {read:?}"
        );

        // Clean up the 2 kept connections cleanly too.
        for path in paths.into_iter().flatten() {
            if let Some(conn) = path.connection {
                conn.close();
            }
        }
    }

    #[tokio::test]
    async fn warm_fatal_same_poll_with_ready_cold_winner_and_stalled_cold_loser_sends_rst() {
        use hickory_proto::{
            op::Message,
            rr::{RData, Record, rdata::A},
        };
        use socket2::SockRef;
        use std::net::{Ipv4Addr, SocketAddr};
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::net::TcpListener;

        let build_reply = |query: &[u8], ip: Ipv4Addr| -> Vec<u8> {
            let parsed = Message::from_vec(query).unwrap();
            let mut answer = parsed.into_response();
            let name = answer.queries[0].name().clone();
            answer.add_answer(Record::from_rdata(name, 60, RData::A(A(ip))));
            answer.to_vec().unwrap()
        };

        // Dedicated warm connection for slot 0 (with SO_LINGER(0) armed).
        let warm_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let warm_addr = warm_listener.local_addr().unwrap();
        let (warm_client, warm_accepted) =
            tokio::join!(TcpStream::connect(warm_addr), warm_listener.accept());
        let warm_client = warm_client.unwrap();
        SockRef::from(&warm_client)
            .set_linger(Some(Duration::ZERO))
            .unwrap();
        let (mut warm_server, _) = warm_accepted.unwrap();

        // Local SOCKS5 listener serving Phase 2 cold dials: slot 0 succeeds cleanly,
        // slot 1 stalls in DNS-wait.
        let proxy_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let SocketAddr::V4(proxy_endpoint) = proxy_listener.local_addr().unwrap() else {
            unreachable!()
        };

        let cold0_ready = Arc::new(Notify::new());
        let cold1_stalled = Arc::new(Notify::new());
        let release_cold0 = Arc::new(Notify::new());
        let (cold0_close_tx, cold0_close_rx) = oneshot::channel::<bool>();
        let (cold1_close_tx, cold1_close_rx) = oneshot::channel::<bool>();

        let c0_ready = Arc::clone(&cold0_ready);
        let c1_stalled = Arc::clone(&cold1_stalled);
        let c0_release = Arc::clone(&release_cold0);
        let proxy_task = tokio::spawn(async move {
            let mut c0_tx = Some(cold0_close_tx);
            let mut c1_tx = Some(cold1_close_tx);
            let mut joins = Vec::new();
            for _ in 0..2 {
                let (mut sock, _) = proxy_listener.accept().await.unwrap();
                let mut greeting = [0u8; 3];
                sock.read_exact(&mut greeting).await.unwrap();
                sock.write_all(&[5, 0]).await.unwrap();
                let mut req = [0u8; 10];
                sock.read_exact(&mut req).await.unwrap();
                let dst = SocketAddrV4::new(
                    Ipv4Addr::new(req[4], req[5], req[6], req[7]),
                    u16::from_be_bytes([req[8], req[9]]),
                );
                sock.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0])
                    .await
                    .unwrap();
                if dst == TCP_DNS_RESOLVERS[0] {
                    let ready = Arc::clone(&c0_ready);
                    let release = Arc::clone(&c0_release);
                    let tx = c0_tx.take().unwrap();
                    joins.push(tokio::spawn(async move {
                        let len = sock.read_u16().await.unwrap();
                        let mut q = vec![0u8; usize::from(len)];
                        sock.read_exact(&mut q).await.unwrap();
                        ready.notify_one();
                        release.notified().await;
                        let reply = build_reply(&q, Ipv4Addr::new(8, 8, 4, 4));
                        let _ = sock.write_u16(reply.len() as u16).await;
                        let _ = sock.write_all(&reply).await;
                        let mut buf = [0u8; 1];
                        let is_reset = matches!(
                            sock.read(&mut buf).await,
                            Err(ref e) if e.kind() == ErrorKind::ConnectionReset
                        );
                        let _ = tx.send(is_reset);
                    }));
                } else {
                    assert_eq!(dst, TCP_DNS_RESOLVERS[1]);
                    let stalled = Arc::clone(&c1_stalled);
                    let tx = c1_tx.take().unwrap();
                    joins.push(tokio::spawn(async move {
                        let len = sock.read_u16().await.unwrap();
                        let mut q = vec![0u8; usize::from(len)];
                        sock.read_exact(&mut q).await.unwrap();
                        stalled.notify_one();
                        let mut buf = [0u8; 1];
                        let is_reset = matches!(
                            sock.read(&mut buf).await,
                            Err(ref e) if e.kind() == ErrorKind::ConnectionReset
                        );
                        let _ = tx.send(is_reset);
                    }));
                }
            }
            for handle in joins {
                let _ = handle.await;
            }
        });

        let warm_task = tokio::spawn(async move {
            let len = warm_server.read_u16().await.unwrap();
            let mut q = vec![0u8; usize::from(len)];
            warm_server.read_exact(&mut q).await.unwrap();
            // Wait until BOTH cold dials are live in Phase 2 (slot 0 ready to win,
            // slot 1 stalled in DNS-wait), then fire warm FatalHijack alongside slot 0.
            cold0_ready.notified().await;
            cold1_stalled.notified().await;
            let hijack = build_reply(&q, Ipv4Addr::new(198, 18, 0, 1));
            warm_server.write_u16(hijack.len() as u16).await.unwrap();
            warm_server.write_all(&hijack).await.unwrap();
            release_cold0.notify_one();
        });

        let timing = Timing {
            connect: Duration::from_secs(2),
            cold_query: Duration::from_secs(2),
            cold_limit: Duration::from_secs(4),
            stall: Duration::from_millis(50),
            warm_head_start: Duration::from_millis(50),
            warm_query: Duration::from_secs(2),
            recheck: Duration::from_millis(200),
        };
        let now = Instant::now();
        let mut health = Health {
            paths: [
                Some(Path {
                    target: TCP_DNS_RESOLVERS[0],
                    connection: Some(Connection {
                        stream: warm_client,
                        next_id: 1,
                    }),
                }),
                Some(Path {
                    target: TCP_DNS_RESOLVERS[1],
                    connection: None,
                }),
            ],
            next_round: now,
            last_verified: now,
            timing,
        };
        let limiter = DialLimiter::new(Duration::from_millis(1));
        let activity = Activity::new(Arc::new(Notify::new()), timing.stall);
        let check = Check {
            due: now,
            fast_fail: false,
            warm: Some(WarmCheck {
                hedge: now + timing.warm_head_start,
                deadline: now + timing.warm_query,
            }),
            cold_deadline: now + timing.cold_limit,
        };
        let proxy = ProxyConfig {
            endpoint: proxy_endpoint,
            auth: None,
        };

        let outcome = health
            .confirm(&proxy, &limiter, &activity, check, now, None)
            .await;
        assert_eq!(
            outcome,
            ConfirmOutcome::Fatal(FatalReason::Hijack),
            "warm FatalHijack must override same-poll ready cold winner"
        );

        let cold1_rst = tokio::time::timeout(Duration::from_secs(1), cold1_close_rx)
            .await
            .expect("stalled cold loser closed promptly")
            .unwrap();
        assert!(
            cold1_rst,
            "stalled cold sibling must close with RST (never FIN) when warm FatalHijack arrives alongside ready cold winner"
        );
        let cold0_rst = tokio::time::timeout(Duration::from_secs(1), cold0_close_rx)
            .await
            .expect("ready cold sibling closed promptly")
            .unwrap();
        assert!(
            cold0_rst,
            "ready cold sibling aborted by warm FatalHijack must also close with RST"
        );

        let _ = warm_task.await;
        let _ = proxy_task.await;
    }

    #[tokio::test]
    async fn warm_ok_same_poll_with_ready_cold_fatal_returns_fatal_and_keeps_rst() {
        use hickory_proto::{
            op::Message,
            rr::{RData, Record, rdata::A},
        };
        use socket2::SockRef;
        use std::net::{Ipv4Addr, SocketAddr};
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::net::TcpListener;

        let build_framed_reply = |query: &[u8], ip: Ipv4Addr| -> Vec<u8> {
            let parsed = Message::from_vec(query).unwrap();
            let mut answer = parsed.into_response();
            let name = answer.queries[0].name().clone();
            answer.add_answer(Record::from_rdata(name, 60, RData::A(A(ip))));
            let body = answer.to_vec().unwrap();
            let mut framed = Vec::with_capacity(2 + body.len());
            framed.extend_from_slice(&(body.len() as u16).to_be_bytes());
            framed.extend_from_slice(&body);
            framed
        };

        // Dedicated warm connection for slot 0 (with SO_LINGER(0) armed).
        let warm_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let warm_addr = warm_listener.local_addr().unwrap();
        let (warm_client, warm_accepted) =
            tokio::join!(TcpStream::connect(warm_addr), warm_listener.accept());
        let warm_client = warm_client.unwrap();
        SockRef::from(&warm_client)
            .set_linger(Some(Duration::ZERO))
            .unwrap();
        let (mut warm_server, _) = warm_accepted.unwrap();

        // Local SOCKS5 listener serving Phase 2 cold dials: slot 0 replies FatalHijack,
        // slot 1 stalls in DNS-wait.
        let proxy_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let SocketAddr::V4(proxy_endpoint) = proxy_listener.local_addr().unwrap() else {
            unreachable!()
        };

        let (warm_ready_tx, warm_ready_rx) = oneshot::channel::<(TcpStream, Vec<u8>)>();
        let (cold0_ready_tx, cold0_ready_rx) = oneshot::channel::<(TcpStream, Vec<u8>)>();
        let (cold1_stalled_tx, cold1_stalled_rx) = oneshot::channel::<TcpStream>();

        let warm_reader = tokio::spawn(async move {
            let len = warm_server.read_u16().await.unwrap();
            let mut q = vec![0u8; usize::from(len)];
            warm_server.read_exact(&mut q).await.unwrap();
            let _ = warm_ready_tx.send((warm_server, q));
        });

        let proxy_task = tokio::spawn(async move {
            let mut c0_tx = Some(cold0_ready_tx);
            let mut c1_tx = Some(cold1_stalled_tx);
            for _ in 0..2 {
                let (mut sock, _) = proxy_listener.accept().await.unwrap();
                let mut greeting = [0u8; 3];
                sock.read_exact(&mut greeting).await.unwrap();
                sock.write_all(&[5, 0]).await.unwrap();
                let mut req = [0u8; 10];
                sock.read_exact(&mut req).await.unwrap();
                let dst = SocketAddrV4::new(
                    Ipv4Addr::new(req[4], req[5], req[6], req[7]),
                    u16::from_be_bytes([req[8], req[9]]),
                );
                sock.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0])
                    .await
                    .unwrap();
                if dst == TCP_DNS_RESOLVERS[0] {
                    let tx = c0_tx.take().unwrap();
                    tokio::spawn(async move {
                        let len = sock.read_u16().await.unwrap();
                        let mut q = vec![0u8; usize::from(len)];
                        sock.read_exact(&mut q).await.unwrap();
                        let _ = tx.send((sock, q));
                    });
                } else {
                    assert_eq!(dst, TCP_DNS_RESOLVERS[1]);
                    let tx = c1_tx.take().unwrap();
                    tokio::spawn(async move {
                        let len = sock.read_u16().await.unwrap();
                        let mut q = vec![0u8; usize::from(len)];
                        sock.read_exact(&mut q).await.unwrap();
                        let _ = tx.send(sock);
                    });
                }
            }
        });

        // Coordinator task: waits until warm, cold0, and cold1 are ALL parked waiting
        // for replies inside Phase 2, then writes cold0's hijacked reply AND warm's OK
        // reply synchronously in the same turn (zero `.await` between writes) so both
        // sockets are readable on the exact same poll wake of confirm_warm Phase 2.
        let coordinator = tokio::spawn(async move {
            let (warm_sock, warm_q) = warm_ready_rx.await.unwrap();
            let (cold0_sock, cold0_q) = cold0_ready_rx.await.unwrap();
            let cold1_sock = cold1_stalled_rx.await.unwrap();

            let hijack_frame = build_framed_reply(&cold0_q, Ipv4Addr::new(198, 18, 0, 1));
            let ok_frame = build_framed_reply(&warm_q, Ipv4Addr::new(8, 8, 4, 4));
            assert_eq!(cold0_sock.try_write(&hijack_frame).unwrap(), hijack_frame.len());
            assert_eq!(warm_sock.try_write(&ok_frame).unwrap(), ok_frame.len());

            let mut buf = [0u8; 1];
            let read_rst = |mut s: TcpStream| async move {
                matches!(
                    tokio::time::timeout(Duration::from_secs(1), s.read(&mut buf)).await,
                    Ok(Err(ref e)) if e.kind() == ErrorKind::ConnectionReset
                )
            };
            tokio::join!(
                read_rst(warm_sock),
                read_rst(cold0_sock),
                read_rst(cold1_sock)
            )
        });

        let timing = Timing {
            connect: Duration::from_secs(2),
            cold_query: Duration::from_secs(2),
            cold_limit: Duration::from_secs(4),
            stall: Duration::from_millis(50),
            warm_head_start: Duration::from_millis(50),
            warm_query: Duration::from_secs(2),
            recheck: Duration::from_millis(200),
        };
        let now = Instant::now();
        let mut health = Health {
            paths: [
                Some(Path {
                    target: TCP_DNS_RESOLVERS[0],
                    connection: Some(Connection {
                        stream: warm_client,
                        next_id: 1,
                    }),
                }),
                Some(Path {
                    target: TCP_DNS_RESOLVERS[1],
                    connection: None,
                }),
            ],
            next_round: now,
            last_verified: now,
            timing,
        };
        let limiter = DialLimiter::new(Duration::from_millis(1));
        let activity = Activity::new(Arc::new(Notify::new()), timing.stall);
        let check = Check {
            due: now,
            fast_fail: false,
            warm: Some(WarmCheck {
                hedge: now + timing.warm_head_start,
                deadline: now + timing.warm_query,
            }),
            cold_deadline: now + timing.cold_limit,
        };
        let proxy = ProxyConfig {
            endpoint: proxy_endpoint,
            auth: None,
        };

        let outcome = health
            .confirm(&proxy, &limiter, &activity, check, now, None)
            .await;
        assert_eq!(
            outcome,
            ConfirmOutcome::Fatal(FatalReason::Hijack),
            "same-poll cold FatalHijack must override same-poll warm OK"
        );
        // Drop `health` just like gateway revocation does so every socket closes immediately.
        drop(health);

        let (warm_rst, cold0_rst, cold1_rst) = coordinator.await.unwrap();
        assert!(warm_rst, "warm socket must close with RST on cold FatalHijack");
        assert!(cold0_rst, "hijacked cold socket must close with RST");
        assert!(
            cold1_rst,
            "stalled cold sibling must close with RST (never FIN) when cold FatalHijack overrides warm OK"
        );

        let _ = warm_reader.await;
        let _ = proxy_task.await;
    }

    #[test]
    fn health_stats_ring_buffer_wraps_at_128_and_resets_cleanly() {
        let store = HealthStatsStore::new();
        store.reset(3);
        store.record_admit(3, 420);
        // Stale generation writes are ignored.
        store.record_admit(2, 999);
        store.record_confirm(
            2,
            ConfirmTelemetry {
                trigger: ConfirmTrigger::Stall,
                had_warm: true,
                started_cold: false,
                winner: ConfirmWinner::Warm,
                queue_wait_ms: 0,
                first_proof_ms: 55,
            },
        );

        for i in 1..=150u32 {
            store.record_confirm(
                3,
                ConfirmTelemetry {
                    trigger: if i % 2 == 0 {
                        ConfirmTrigger::FastFail
                    } else {
                        ConfirmTrigger::Stall
                    },
                    had_warm: i % 3 == 0,
                    started_cold: i % 2 == 0,
                    winner: match i % 3 {
                        0 => ConfirmWinner::Warm,
                        1 => ConfirmWinner::Cold,
                        _ => ConfirmWinner::Business,
                    },
                    queue_wait_ms: if i % 3 == 1 { i * 5 } else { 0 },
                    first_proof_ms: i * 10,
                },
            );
        }

        let snap = store.snapshot();
        assert_eq!(snap.struct_size as usize, std::mem::size_of::<CchGatewayHealthStats>());
        assert_eq!(snap._reserved0, 0);
        assert_eq!(snap.generation, 3);
        assert_eq!(snap.last_admit_ms, 420);
        assert_eq!(snap.total_rounds, 150);
        assert_eq!(snap.sample_count, 128);
        assert_eq!(snap.samples[0].seq, 23);
        assert_eq!(snap.samples[127].seq, 150);
        assert!(snap.now_monotonic_ms >= snap.samples[127].monotonic_ms);
        for (idx, sample) in snap.samples.iter().enumerate() {
            assert_eq!(sample._reserved, 0);
            assert_eq!(sample.seq, 23 + idx as u64);
            assert_eq!(sample.first_proof_ms, (23 + idx as u32) * 10);
            if idx > 0 {
                assert!(sample.monotonic_ms >= snap.samples[idx - 1].monotonic_ms);
            }
        }

        store.reset(4);
        let cleared = store.snapshot();
        assert_eq!(cleared.generation, 4);
        assert_eq!(cleared.last_admit_ms, 0);
        assert_eq!(cleared.total_rounds, 0);
        assert_eq!(cleared.sample_count, 0);
        assert!(cleared.samples.iter().all(|s| *s == CchGatewayConfirmSample::ZERO));
    }

    #[tokio::test]
    async fn warm_first_proof_ms_excludes_sibling_grace_wait() {
        use hickory_proto::{
            op::Message,
            rr::{RData, Record, rdata::A},
        };
        use std::net::{Ipv4Addr, SocketAddr};
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::net::TcpListener;

        let build_reply = |query: &[u8]| -> Vec<u8> {
            let parsed = Message::from_vec(query).unwrap();
            let mut answer = parsed.into_response();
            let name = answer.queries[0].name().clone();
            answer.add_answer(Record::from_rdata(
                name,
                60,
                RData::A(A(Ipv4Addr::new(8, 8, 4, 4))),
            ));
            answer.to_vec().unwrap()
        };

        let l0 = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let l1 = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let (c0, a0) = tokio::join!(TcpStream::connect(l0.local_addr().unwrap()), l0.accept());
        let (c1, a1) = tokio::join!(TcpStream::connect(l1.local_addr().unwrap()), l1.accept());
        let (mut s0, _) = a0.unwrap();
        let (mut s1, _) = a1.unwrap();

        // Primary replies after 15ms; sibling stalls past the 400ms sibling_grace window.
        let t0 = tokio::spawn(async move {
            let len = s0.read_u16().await.unwrap();
            let mut q = vec![0u8; usize::from(len)];
            s0.read_exact(&mut q).await.unwrap();
            tokio::time::sleep(Duration::from_millis(15)).await;
            let reply = build_reply(&q);
            s0.write_u16(reply.len() as u16).await.unwrap();
            s0.write_all(&reply).await.unwrap();
        });
        let t1 = tokio::spawn(async move {
            let len = s1.read_u16().await.unwrap();
            let mut q = vec![0u8; usize::from(len)];
            s1.read_exact(&mut q).await.unwrap();
            tokio::time::sleep(Duration::from_secs(2)).await;
        });

        let timing = Timing {
            connect: Duration::from_secs(2),
            cold_query: Duration::from_secs(2),
            cold_limit: Duration::from_secs(4),
            stall: Duration::from_millis(50),
            warm_head_start: Duration::from_secs(1),
            warm_query: Duration::from_secs(2),
            // sibling_grace = 600 * 2 / 3 = 400ms
            recheck: Duration::from_millis(600),
        };
        let now = Instant::now();
        let mut health = Health {
            paths: [
                Some(Path {
                    target: TCP_DNS_RESOLVERS[0],
                    connection: Some(Connection {
                        stream: c0.unwrap(),
                        next_id: 1,
                    }),
                }),
                Some(Path {
                    target: TCP_DNS_RESOLVERS[1],
                    connection: Some(Connection {
                        stream: c1.unwrap(),
                        next_id: 1,
                    }),
                }),
            ],
            next_round: now,
            last_verified: now,
            timing,
        };
        let limiter = DialLimiter::new(Duration::from_millis(1));
        let activity = Activity::new(Arc::new(Notify::new()), timing.stall);
        let check = Check {
            due: now,
            fast_fail: false,
            warm: Some(WarmCheck {
                hedge: now + timing.warm_head_start,
                deadline: now + timing.warm_query,
            }),
            cold_deadline: now + timing.cold_limit,
        };
        let proxy = ProxyConfig {
            endpoint: SocketAddrV4::new(Ipv4Addr::LOCALHOST, 1),
            auth: None,
        };

        let total_start = Instant::now();
        let outcome = health
            .confirm(&proxy, &limiter, &activity, check, now, None)
            .await;
        let wall_ms = total_start.elapsed().as_millis();
        // Wall time waited for ~400ms sibling grace, while first_proof_ms excluded it.
        assert!(
            wall_ms >= 350,
            "expected sibling grace wait >= 350ms, got {wall_ms}ms"
        );
        let ConfirmOutcome::Verified { telemetry, .. } = outcome else {
            panic!("expected verified warm outcome, got {outcome:?}");
        };
        assert_eq!(telemetry.trigger, ConfirmTrigger::Stall);
        assert!(telemetry.had_warm);
        assert!(!telemetry.started_cold);
        assert_eq!(telemetry.winner, ConfirmWinner::Warm);
        assert_eq!(telemetry.queue_wait_ms, 0);
        assert!(
            telemetry.first_proof_ms < 200,
            "first_proof_ms ({}) must exclude sibling grace wait ({wall_ms}ms)",
            telemetry.first_proof_ms
        );

        let _ = t0.await;
        t1.abort();
        let _ = t1.await;
        let _ = SocketAddr::V4(proxy.endpoint);
    }

    #[tokio::test]
    async fn cold_confirm_records_exact_queue_wait_and_zero_when_unqueued() {
        use hickory_proto::{
            op::Message,
            rr::{RData, Record, rdata::A},
        };
        use std::net::{Ipv4Addr, SocketAddr};
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let SocketAddr::V4(proxy_endpoint) = listener.local_addr().unwrap() else {
            unreachable!()
        };
        let server = tokio::spawn(async move {
            for _ in 0..2 {
                let (mut sock, _) = listener.accept().await.unwrap();
                tokio::spawn(async move {
                    let mut greeting = [0u8; 3];
                    sock.read_exact(&mut greeting).await.unwrap();
                    sock.write_all(&[5, 0]).await.unwrap();
                    let mut req = [0u8; 10];
                    sock.read_exact(&mut req).await.unwrap();
                    sock.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0])
                        .await
                        .unwrap();
                    let len = sock.read_u16().await.unwrap();
                    let mut q = vec![0u8; usize::from(len)];
                    sock.read_exact(&mut q).await.unwrap();
                    tokio::time::sleep(Duration::from_millis(30)).await;
                    let parsed = Message::from_vec(&q).unwrap();
                    let mut answer = parsed.into_response();
                    let name = answer.queries[0].name().clone();
                    answer.add_answer(Record::from_rdata(
                        name,
                        60,
                        RData::A(A(Ipv4Addr::new(8, 8, 4, 4))),
                    ));
                    let body = answer.to_vec().unwrap();
                    sock.write_u16(body.len() as u16).await.unwrap();
                    sock.write_all(&body).await.unwrap();
                });
            }
        });

        let timing = Timing {
            connect: Duration::from_secs(2),
            cold_query: Duration::from_secs(2),
            cold_limit: Duration::from_secs(4),
            stall: Duration::from_millis(50),
            warm_head_start: Duration::from_millis(50),
            warm_query: Duration::from_secs(1),
            recheck: Duration::from_millis(50),
        };
        let proxy = ProxyConfig {
            endpoint: proxy_endpoint,
            auth: None,
        };
        let activity = Activity::new(Arc::new(Notify::new()), timing.stall);
        let limiter = DialLimiter::new(Duration::from_millis(220));

        // Round 1: unqueued cold confirm -> queue_wait_ms == 0.
        let now = Instant::now();
        let mut health = Health {
            paths: [
                Some(Path {
                    target: TCP_DNS_RESOLVERS[0],
                    connection: None,
                }),
                None,
            ],
            next_round: now,
            last_verified: now,
            timing,
        };
        let check1 = Check {
            due: now,
            fast_fail: false,
            warm: None,
            cold_deadline: now + timing.cold_limit,
        };
        let ConfirmOutcome::Verified { telemetry: t1, .. } = health
            .confirm(&proxy, &limiter, &activity, check1, now, None)
            .await
        else {
            panic!("expected round 1 cold verify");
        };
        assert_eq!(t1.winner, ConfirmWinner::Cold);
        assert!(!t1.had_warm);
        assert!(t1.started_cold);
        assert_eq!(t1.queue_wait_ms, 0, "unqueued cold dial must report 0ms queue wait");
        assert!(t1.first_proof_ms >= 20 && t1.first_proof_ms < 200);

        // Round 2: immediately after Round 1 (within 220ms limiter spacing) -> queued!
        let _ = health.paths[0].as_mut().unwrap().connection.take();
        let now2 = Instant::now();
        let check2 = Check {
            due: now2,
            fast_fail: true,
            warm: None,
            cold_deadline: now2 + timing.cold_limit,
        };
        let ConfirmOutcome::Verified { telemetry: t2, .. } = health
            .confirm(&proxy, &limiter, &activity, check2, now2, None)
            .await
        else {
            panic!("expected round 2 cold verify");
        };
        assert_eq!(t2.trigger, ConfirmTrigger::FastFail);
        assert_eq!(t2.winner, ConfirmWinner::Cold);
        assert!(!t2.had_warm);
        assert!(t2.started_cold);
        assert!(
            t2.queue_wait_ms >= 100,
            "queued cold dial must record limiter wait >= 100ms, got {}ms",
            t2.queue_wait_ms
        );
        assert!(
            t2.first_proof_ms >= t2.queue_wait_ms + 20,
            "first_proof_ms ({}) must include queue_wait_ms ({}) + dial/probe time",
            t2.first_proof_ms,
            t2.queue_wait_ms
        );

        let _ = server.await;
    }

    #[tokio::test]
    async fn business_winner_first_proof_ms_uses_earliest_receive_not_latest() {
        use std::net::Ipv4Addr;
        use tokio::io::AsyncReadExt;
        use tokio::net::TcpListener;

        // Warm socket that stalls past warm_head_start (320ms) without replying.
        let warm_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let (warm_client, warm_accept) = tokio::join!(
            TcpStream::connect(warm_listener.local_addr().unwrap()),
            warm_listener.accept()
        );
        let (mut warm_server, _) = warm_accept.unwrap();
        let warm_hold = tokio::spawn(async move {
            let mut buf = [0u8; 64];
            let _ = warm_server.read(&mut buf).await;
            tokio::time::sleep(Duration::from_secs(2)).await;
        });

        let timing = Timing {
            connect: Duration::from_secs(2),
            cold_query: Duration::from_secs(2),
            cold_limit: Duration::from_secs(4),
            stall: Duration::from_millis(50),
            warm_head_start: Duration::from_millis(320),
            warm_query: Duration::from_secs(1),
            recheck: Duration::from_millis(100),
        };
        let began = Instant::now();
        let mut health = Health {
            paths: [
                Some(Path {
                    target: TCP_DNS_RESOLVERS[0],
                    connection: Some(Connection {
                        stream: warm_client.unwrap(),
                        next_id: 1,
                    }),
                }),
                None,
            ],
            next_round: began,
            last_verified: began,
            timing,
        };
        let limiter = DialLimiter::new(Duration::from_millis(1));
        let activity = Arc::new(Activity::new(Arc::new(Notify::new()), timing.stall));
        activity.begin_confirmation(began);

        // Deliver two valid business receives during Phase 1: t1 ≈ 40ms, t2 ≈ 240ms.
        let act = Arc::clone(&activity);
        let business_task = tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(40)).await;
            let mut tr1 = act.track();
            tr1.received();
            tokio::time::sleep(Duration::from_millis(200)).await;
            let mut tr2 = act.track();
            tr2.received();
        });

        let check = Check {
            due: began,
            fast_fail: false,
            warm: Some(WarmCheck {
                hedge: began + timing.warm_head_start,
                deadline: began + timing.warm_query,
            }),
            cold_deadline: began + timing.cold_limit,
        };
        let proxy = ProxyConfig {
            endpoint: SocketAddrV4::new(Ipv4Addr::LOCALHOST, 1),
            auth: None,
        };

        let outcome = health
            .confirm(&proxy, &limiter, &activity, check, began, None)
            .await;
        let _ = business_task.await;
        warm_hold.abort();
        let _ = warm_hold.await;

        let ConfirmOutcome::Verified {
            verified_at,
            telemetry,
        } = outcome
        else {
            panic!("expected business-verified outcome, got {outcome:?}");
        };
        assert_eq!(telemetry.winner, ConfirmWinner::Business);
        assert!(telemetry.had_warm);
        assert!(!telemetry.started_cold);
        assert_eq!(telemetry.queue_wait_ms, 0);
        // `verified_at` still tracks the latest receive (~240ms), while `first_proof_ms`
        // tracks the earliest receive (~40ms) rather than ~240ms.
        let latest_ms = verified_at.saturating_duration_since(began).as_millis();
        assert!(
            latest_ms >= 200,
            "expected latest business timestamp >= 200ms, got {latest_ms}ms"
        );
        assert!(
            telemetry.first_proof_ms >= 25 && telemetry.first_proof_ms < 160,
            "first_proof_ms ({}) must reflect earliest business packet (~40ms), not latest ({latest_ms}ms)",
            telemetry.first_proof_ms
        );
    }

    #[tokio::test]
    async fn warm_win_while_cold_attempt_is_still_queued_in_limiter_keeps_started_cold_false() {
        use hickory_proto::{
            op::Message,
            rr::{RData, Record, rdata::A},
        };
        use std::net::Ipv4Addr;
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::net::TcpListener;

        let warm_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let (warm_client, warm_accept) = tokio::join!(
            TcpStream::connect(warm_listener.local_addr().unwrap()),
            warm_listener.accept()
        );
        let (mut warm_server, _) = warm_accept.unwrap();

        // Warm probe replies at 160ms (> warm_head_start 60ms so Phase 2 is entered,
        // but < limiter spacing 500ms so the queued cold attempt has NOT passed the limiter).
        let warm_task = tokio::spawn(async move {
            let len = warm_server.read_u16().await.unwrap();
            let mut q = vec![0u8; usize::from(len)];
            warm_server.read_exact(&mut q).await.unwrap();
            tokio::time::sleep(Duration::from_millis(160)).await;
            let parsed = Message::from_vec(&q).unwrap();
            let mut answer = parsed.into_response();
            let name = answer.queries[0].name().clone();
            answer.add_answer(Record::from_rdata(
                name,
                60,
                RData::A(A(Ipv4Addr::new(8, 8, 4, 4))),
            ));
            let body = answer.to_vec().unwrap();
            warm_server.write_u16(body.len() as u16).await.unwrap();
            warm_server.write_all(&body).await.unwrap();
        });

        // Pre-occupy the limiter with 500ms spacing so Phase 2 cold dial stays queued past 160ms.
        let limiter = DialLimiter::new(Duration::from_millis(500));
        limiter.acquire(true).await;

        let timing = Timing {
            connect: Duration::from_secs(2),
            cold_query: Duration::from_secs(2),
            cold_limit: Duration::from_secs(4),
            stall: Duration::from_millis(50),
            warm_head_start: Duration::from_millis(60),
            warm_query: Duration::from_secs(1),
            recheck: Duration::from_millis(100),
        };
        let began = Instant::now();
        let mut health = Health {
            paths: [
                Some(Path {
                    target: TCP_DNS_RESOLVERS[0],
                    connection: Some(Connection {
                        stream: warm_client.unwrap(),
                        next_id: 1,
                    }),
                }),
                None,
            ],
            next_round: began,
            last_verified: began,
            timing,
        };
        let activity = Activity::new(Arc::new(Notify::new()), timing.stall);
        let check = Check {
            due: began,
            fast_fail: false,
            warm: Some(WarmCheck {
                hedge: began + timing.warm_head_start,
                deadline: began + timing.warm_query,
            }),
            cold_deadline: began + timing.cold_limit,
        };
        // Unreachable proxy port: if cold had actually dialed, it would have connected/failed,
        // but it stays parked in DialLimiter until warm wins at 160ms.
        let proxy = ProxyConfig {
            endpoint: SocketAddrV4::new(Ipv4Addr::LOCALHOST, 1),
            auth: None,
        };

        let outcome = health
            .confirm(&proxy, &limiter, &activity, check, began, None)
            .await;
        let _ = warm_task.await;

        let ConfirmOutcome::Verified { telemetry, .. } = outcome else {
            panic!("expected warm-verified outcome, got {outcome:?}");
        };
        assert_eq!(telemetry.winner, ConfirmWinner::Warm);
        assert!(telemetry.had_warm);
        assert!(
            !telemetry.started_cold,
            "cold attempt still queued in DialLimiter when warm won must keep started_cold == false"
        );
        assert_eq!(telemetry.queue_wait_ms, 0);
        assert!(telemetry.first_proof_ms >= 120 && telemetry.first_proof_ms < 400);
    }
}
