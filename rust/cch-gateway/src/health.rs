use std::{
    collections::VecDeque,
    future::{Future, poll_fn},
    io::ErrorKind,
    net::{IpAddr, SocketAddrV4},
    pin::Pin,
    task::Poll,
    time::Duration,
};

use parking_lot::Mutex as SyncMutex;
use tokio::{
    net::TcpStream,
    sync::{Notify, oneshot},
    time::{Instant, sleep_until, timeout_at},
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

pub(crate) struct Connection {
    stream: TcpStream,
    next_id: u16,
}

impl Connection {
    async fn query(&mut self, deadline: Instant) -> ProbeOutcome {
        let id = self.next_id;
        self.next_id = id.wrapping_add(1);
        timeout_at(deadline, dns::probe_io(&mut self.stream, id))
            .await
            .unwrap_or(ProbeOutcome::Transient)
    }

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

enum AttemptOutcome {
    Ok(Connection),
    Transient,
    FatalHijack(IpAddr),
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
    FatalHijack,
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
            Ok(PollBatch::FatalHijack(_)) => BackfillOutcome::FatalHijack,
            Ok(PollBatch::Winners(mut winners)) => {
                let (index, connection) = winners.remove(0);
                for (_, extra) in winners {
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
    },
    FatalHijack,
    Failed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ConfirmOutcome {
    Verified(Instant),
    RetryWithBackfill,
    Failed,
    FatalHijack,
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
                PollBatch::FatalHijack(_) => return AdmissionOutcome::FatalHijack,
                PollBatch::Exhausted => return AdmissionOutcome::Failed,
                PollBatch::Winners(mut winners) => {
                    let mut paths = [None, None];
                    let mut verified_indices = [None, None];
                    for (slot_idx, (resolver_idx, conn)) in winners.drain(..).take(2).enumerate() {
                        paths[slot_idx] = Some(Path {
                            target: TCP_DNS_RESOLVERS[resolver_idx],
                            connection: Some(conn),
                        });
                        verified_indices[slot_idx] = Some(resolver_idx);
                    }
                    for (_, extra) in winners {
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
                    let now = Instant::now();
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

    pub(crate) fn needs_backfill(&self) -> bool {
        self.paths[1].is_none()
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
        backfill_ready: Option<oneshot::Receiver<()>>,
    ) -> ConfirmOutcome {
        let outcome = if let Some(warm) = check.warm {
            self.confirm_warm(
                proxy,
                limiter,
                activity,
                warm,
                check.cold_deadline,
                began,
                backfill_ready,
            )
            .await
        } else {
            self.confirm_cold(
                proxy,
                limiter,
                activity,
                check.cold_deadline,
                began,
                backfill_ready,
            )
            .await
        };
        match outcome {
            ConfirmOutcome::Verified(at) => {
                self.next_round = Instant::now() + self.timing.recheck;
                self.last_verified = self.last_verified.max(at);
            }
            ConfirmOutcome::RetryWithBackfill => {
                self.next_round = Instant::now();
            }
            ConfirmOutcome::Failed | ConfirmOutcome::FatalHijack => {
                self.next_round = Instant::now() + self.timing.recheck;
            }
        }
        outcome
    }

    async fn confirm_cold(
        &mut self,
        proxy: &ProxyConfig,
        limiter: &DialLimiter,
        activity: &Activity,
        deadline: Instant,
        began: Instant,
        mut backfill_ready: Option<oneshot::Receiver<()>>,
    ) -> ConfirmOutcome {
        let targets = [
            self.paths[0].as_ref().map(|path| path.target),
            self.paths[1].as_ref().map(|path| path.target),
        ];
        enum ColdRace {
            Connected(usize, Connection, Instant),
            Business(Instant),
            RetryWithBackfill,
            Failed,
            FatalHijack,
        }

        let race = {
            let cold_slots = [StreamSlot::default(), StreamSlot::default()];
            let wake = wake_targets(
                targets,
                proxy,
                limiter,
                self.timing,
                deadline,
                cold_slots.clone(),
            );
            let business = activity.wait_received_since(began);
            tokio::pin!(wake);
            tokio::pin!(business);

            poll_fn(|cx| {
                let wake_poll = wake.as_mut().poll(cx);
                if matches!(wake_poll, Poll::Ready(WakeOutcome::FatalHijack(_))) {
                    return Poll::Ready(ColdRace::FatalHijack);
                }
                if let Poll::Ready(WakeOutcome::Connected(index, conn, at)) = wake_poll {
                    return Poll::Ready(ColdRace::Connected(index, conn, at));
                }
                if let Poll::Ready(at) = business.as_mut().poll(cx) {
                    for slot in &cold_slots {
                        slot.clear_linger();
                    }
                    return Poll::Ready(ColdRace::Business(at));
                }
                if matches!(wake_poll, Poll::Ready(WakeOutcome::Failed)) {
                    return Poll::Ready(ColdRace::Failed);
                }
                if let Some(rx) = backfill_ready.as_mut()
                    && let Poll::Ready(Ok(())) = Pin::new(rx).poll(cx)
                {
                    return Poll::Ready(ColdRace::RetryWithBackfill);
                }
                Poll::Pending
            })
            .await
        };

        match race {
            ColdRace::Connected(index, connection, at) => {
                if let Some(old) = self.paths[index]
                    .as_mut()
                    .expect("verified target")
                    .connection
                    .replace(connection)
                {
                    old.close();
                }
                ConfirmOutcome::Verified(at)
            }
            ColdRace::Business(at) => ConfirmOutcome::Verified(at),
            ColdRace::RetryWithBackfill => ConfirmOutcome::RetryWithBackfill,
            ColdRace::Failed => ConfirmOutcome::Failed,
            ColdRace::FatalHijack => ConfirmOutcome::FatalHijack,
        }
    }

    #[allow(clippy::too_many_arguments)]
    async fn confirm_warm(
        &mut self,
        proxy: &ProxyConfig,
        limiter: &DialLimiter,
        activity: &Activity,
        warm: WarmCheck,
        cold_deadline: Instant,
        began: Instant,
        mut backfill_ready: Option<oneshot::Receiver<()>>,
    ) -> ConfirmOutcome {
        let targets = [
            self.paths[0].as_ref().map(|path| path.target),
            self.paths[1].as_ref().map(|path| path.target),
        ];
        let [mut first_conn, mut second_conn] = [
            self.paths[0]
                .as_mut()
                .and_then(|path| path.connection.take()),
            self.paths[1]
                .as_mut()
                .and_then(|path| path.connection.take()),
        ];
        let mut warm_ok = [None, None];
        let mut cold_result = None;
        let mut business_ok = None;
        let mut fatal_hijack = None;
        let mut retry_with_backfill = false;

        {
            let mut warm_done = [first_conn.is_none(), second_conn.is_none()];
            let first = probe_slot(&mut first_conn, warm.deadline);
            let second = probe_slot(&mut second_conn, warm.deadline);
            tokio::pin!(first);
            tokio::pin!(second);
            let hedge_sleep = sleep_until(warm.hedge);
            tokio::pin!(hedge_sleep);

            // Phase 1: give warm sockets an exclusive head-start before hedging cold dials.
            // Poll both warm sockets in each turn so FatalHijack overrides a same-turn Verified.
            let phase1_hijack = poll_fn(|cx| {
                let mut fatal = None;
                if !warm_done[0]
                    && let Poll::Ready(res) = first.as_mut().poll(cx)
                {
                    warm_done[0] = true;
                    match res {
                        ProbeSlotResult::Verified(at) => warm_ok[0] = Some(at),
                        ProbeSlotResult::FatalHijack(ip) => {
                            fatal.get_or_insert(ip);
                        }
                        ProbeSlotResult::Transient => {}
                    }
                }
                if !warm_done[1]
                    && let Poll::Ready(res) = second.as_mut().poll(cx)
                {
                    warm_done[1] = true;
                    match res {
                        ProbeSlotResult::Verified(at) => warm_ok[1] = Some(at),
                        ProbeSlotResult::FatalHijack(ip) => {
                            fatal.get_or_insert(ip);
                        }
                        ProbeSlotResult::Transient => {}
                    }
                }
                if let Some(ip) = fatal {
                    return Poll::Ready(Some(ip));
                }
                if warm_ok.iter().any(Option::is_some) || (warm_done[0] && warm_done[1]) {
                    return Poll::Ready(None);
                }
                if hedge_sleep.as_mut().poll(cx).is_ready() {
                    return Poll::Ready(None);
                }
                Poll::Pending
            })
            .await;

            if let Some(ip) = phase1_hijack {
                fatal_hijack = Some(ip);
            } else if let Some(first_verified) = warm_ok.into_iter().flatten().max() {
                // One warm socket already confirmed health. Give the sibling a bounded
                // grace window to preserve it without starving the next round's budget.
                let sibling_deadline = warm
                    .deadline
                    .min(first_verified + self.timing.sibling_grace());
                if !warm_done[0]
                    && let Ok(res) = timeout_at(sibling_deadline, &mut first).await
                {
                    match res {
                        ProbeSlotResult::Verified(at) => warm_ok[0] = Some(at),
                        ProbeSlotResult::FatalHijack(ip) => fatal_hijack = Some(ip),
                        ProbeSlotResult::Transient => {}
                    }
                }
                if fatal_hijack.is_none()
                    && !warm_done[1]
                    && let Ok(res) = timeout_at(sibling_deadline, &mut second).await
                {
                    match res {
                        ProbeSlotResult::Verified(at) => warm_ok[1] = Some(at),
                        ProbeSlotResult::FatalHijack(ip) => fatal_hijack = Some(ip),
                        ProbeSlotResult::Transient => {}
                    }
                }
            } else if let Some(at) = activity.last_received_since(began) {
                business_ok = Some(at);
            } else {
                // Phase 2: warm sockets failed early (EOF/RST) or remained silent past
                // warm_head_start. Hedge cold dials concurrently while any still-pending
                // warm probes keep running up to warm_deadline, ending immediately once
                // warm, cold, business progress, or FatalHijack resolves the round.
                let cold_slots = [StreamSlot::default(), StreamSlot::default()];
                let cold = wake_targets(
                    targets,
                    proxy,
                    limiter,
                    self.timing,
                    cold_deadline,
                    cold_slots.clone(),
                );
                let business = activity.wait_received_since(began);
                tokio::pin!(cold);
                tokio::pin!(business);
                let mut cold_done = false;
                poll_fn(|cx| {
                    let mut fatal = None;
                    let mut newly_warm = false;
                    let mut newly_cold = None;

                    if !warm_done[0]
                        && let Poll::Ready(res) = first.as_mut().poll(cx)
                    {
                        warm_done[0] = true;
                        match res {
                            ProbeSlotResult::Verified(at) => {
                                warm_ok[0] = Some(at);
                                newly_warm = true;
                            }
                            ProbeSlotResult::FatalHijack(ip) => {
                                fatal.get_or_insert(ip);
                            }
                            ProbeSlotResult::Transient => {}
                        }
                    }
                    if !warm_done[1]
                        && let Poll::Ready(res) = second.as_mut().poll(cx)
                    {
                        warm_done[1] = true;
                        match res {
                            ProbeSlotResult::Verified(at) => {
                                warm_ok[1] = Some(at);
                                newly_warm = true;
                            }
                            ProbeSlotResult::FatalHijack(ip) => {
                                fatal.get_or_insert(ip);
                            }
                            ProbeSlotResult::Transient => {}
                        }
                    }
                    if !cold_done
                        && let Poll::Ready(res) = cold.as_mut().poll(cx)
                    {
                        cold_done = true;
                        match res {
                            WakeOutcome::Connected(index, conn, at) => {
                                newly_cold = Some((index, conn, at));
                            }
                            WakeOutcome::FatalHijack(ip) => {
                                fatal.get_or_insert(ip);
                            }
                            WakeOutcome::Failed => {}
                        }
                    }

                    if let Some(ip) = fatal {
                        fatal_hijack = Some(ip);
                        return Poll::Ready(());
                    }
                    if newly_warm {
                        // Final winner elected in this synchronous poll branch (zero `.await`
                        // before `cold` drops at block end): retire losing cold dials with FIN.
                        for slot in &cold_slots {
                            slot.clear_linger();
                        }
                        if let Some((_, conn, _)) = newly_cold {
                            conn.close();
                        }
                        return Poll::Ready(());
                    }
                    if let Some(cold_winner) = newly_cold {
                        cold_result = Some(cold_winner);
                        return Poll::Ready(());
                    }
                    if let Poll::Ready(at) = business.as_mut().poll(cx) {
                        for slot in &cold_slots {
                            slot.clear_linger();
                        }
                        business_ok = Some(at);
                        return Poll::Ready(());
                    }
                    if warm_done[0] && warm_done[1] && cold_done {
                        return Poll::Ready(());
                    }
                    if let Some(rx) = backfill_ready.as_mut()
                        && let Poll::Ready(Ok(())) = Pin::new(rx).poll(cx)
                    {
                        retry_with_backfill = true;
                        return Poll::Ready(());
                    }
                    Poll::Pending
                })
                .await;
            }
        }

        if fatal_hijack.is_some() {
            // Revocation path: drop all connections without clearing linger (RST).
            return ConfirmOutcome::FatalHijack;
        }
        if retry_with_backfill {
            // Unanswered warm probes cannot be reused; drop and re-confirm with backfill path.
            for conn in [first_conn, second_conn].into_iter().flatten() {
                conn.close();
            }
            return ConfirmOutcome::RetryWithBackfill;
        }

        for (index, conn) in [first_conn, second_conn].into_iter().enumerate() {
            if let Some(conn) = conn {
                if warm_ok[index].is_some() {
                    self.paths[index]
                        .as_mut()
                        .expect("verified target")
                        .connection = Some(conn);
                } else {
                    conn.close();
                }
            }
        }
        if let Some((index, conn, at)) = cold_result {
            self.paths[index]
                .as_mut()
                .expect("verified target")
                .connection = Some(conn);
            return ConfirmOutcome::Verified(at);
        }
        match warm_ok.into_iter().flatten().max().or(business_ok) {
            Some(at) => ConfirmOutcome::Verified(at),
            None => ConfirmOutcome::Failed,
        }
    }
}

enum ProbeSlotResult {
    Verified(Instant),
    Transient,
    FatalHijack(IpAddr),
}

async fn probe_slot(slot: &mut Option<Connection>, deadline: Instant) -> ProbeSlotResult {
    let Some(conn) = slot.as_mut() else {
        return ProbeSlotResult::Transient;
    };
    match conn.query(deadline).await {
        ProbeOutcome::Ok => ProbeSlotResult::Verified(Instant::now()),
        ProbeOutcome::FatalHijack(ip) => {
            // Keep SO_LINGER(0) intact on hijack.
            let _ = slot.take();
            ProbeSlotResult::FatalHijack(ip)
        }
        ProbeOutcome::Transient => {
            if let Some(connection) = slot.take() {
                connection.close();
            }
            ProbeSlotResult::Transient
        }
    }
}

enum WakeOutcome {
    Connected(usize, Connection, Instant),
    Failed,
    FatalHijack(IpAddr),
}

async fn wake_targets(
    targets: [Option<SocketAddrV4>; 2],
    proxy: &ProxyConfig,
    limiter: &DialLimiter,
    timing: Timing,
    deadline: Instant,
    slots: [StreamSlot; 2],
) -> WakeOutcome {
    let [first, second] = targets;
    let [slot0, slot1] = slots;
    let mut attempts = [
        (first, true, slot0),
        (second, false, slot1),
    ]
    .map(|(target, primary, slot)| {
        target.map(|target| {
            let proxy = proxy.clone();
            let dial_slot = slot.clone();
            TrackedAttempt {
                future: Box::pin(async move {
                    if timeout_at(deadline, limiter.acquire(primary))
                        .await
                        .is_err()
                    {
                        return AttemptOutcome::Transient;
                    }
                    steady_cold_query(proxy, target, timing, deadline, dial_slot).await
                }),
                slot,
            }
        })
    });

    match poll_attempts(&mut attempts, 2, 1).await {
        PollBatch::FatalHijack(ip) => WakeOutcome::FatalHijack(ip),
        PollBatch::Winners(mut winners) => {
            let (index, conn) = winners.remove(0);
            for (_, extra) in winners {
                extra.close();
            }
            WakeOutcome::Connected(index, conn, Instant::now())
        }
        PollBatch::Exhausted => WakeOutcome::Failed,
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
    let Ok(mut shared) =
        socks5::connect_tracked(&proxy, target, deadline.min(now + timing.connect), &slot).await
    else {
        return AttemptOutcome::Transient;
    };
    let mut next_id = 0u16;
    match timeout_at(deadline, dns::admit_probe_io(&mut shared, &mut next_id)).await {
        Ok(ProbeOutcome::Ok) => {
            slot.clear();
            AttemptOutcome::Ok(Connection {
                stream: shared.into_inner(),
                next_id,
            })
        }
        Ok(ProbeOutcome::FatalHijack(ip)) => AttemptOutcome::FatalHijack(ip),
        Ok(ProbeOutcome::Transient) | Err(_) => {
            shared.clear_linger();
            AttemptOutcome::Transient
        }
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
    let Ok(mut shared) =
        socks5::connect_tracked(&proxy, target, deadline.min(now + timing.connect), &slot).await
    else {
        return AttemptOutcome::Transient;
    };
    match timeout_at(deadline, dns::probe_io(&mut shared, 0)).await {
        Ok(ProbeOutcome::Ok) => {
            slot.clear();
            AttemptOutcome::Ok(Connection {
                stream: shared.into_inner(),
                next_id: 1,
            })
        }
        Ok(ProbeOutcome::FatalHijack(ip)) => AttemptOutcome::FatalHijack(ip),
        Ok(ProbeOutcome::Transient) | Err(_) => {
            shared.clear_linger();
            AttemptOutcome::Transient
        }
    }
}

enum PollBatch {
    Winners(Vec<(usize, Connection)>),
    FatalHijack(IpAddr),
    Exhausted,
}

/// Polls `attempts[..active_len]` in a single synchronous pass per wake.
///
/// - Any `FatalHijack` in the polled pass overrides all same-pass `Ok` results
///   and leaves every remaining socket with `SO_LINGER(0)` intact.
/// - When `winners.len() >= retire_threshold`, the final winners for this group
///   are known, so all remaining pending losers across the entire `attempts`
///   array have `clear_linger()` called and are dropped in the same synchronous
///   poll branch (zero `.await` between clearing linger and dropping).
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
                    AttemptOutcome::FatalHijack(ip) => {
                        fatal.get_or_insert(ip);
                    }
                    AttemptOutcome::Ok(conn) => {
                        winners.push((index, conn));
                    }
                    AttemptOutcome::Transient => {}
                }
            }
        }
        if let Some(ip) = fatal {
            // Revocation path: keep SO_LINGER(0) on all sockets.
            return Poll::Ready(PollBatch::FatalHijack(ip));
        }
        if !winners.is_empty() {
            // Prefer :53 ahead of :443 when multiple candidates succeed in the same poll.
            winners.sort_by_key(|(idx, _)| usize::from(TCP_DNS_RESOLVERS[*idx].port() == 443));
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
}
