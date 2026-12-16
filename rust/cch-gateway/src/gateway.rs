use std::{
    future::pending,
    io,
    sync::{
        Arc,
        atomic::{AtomicI32, Ordering},
    },
    time::Duration,
};

use parking_lot::Mutex;
use smoltcp::wire::Icmpv4DstUnreachable;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    sync::{Notify, Semaphore, mpsc, oneshot, watch},
    task::JoinSet,
    time::{Instant, sleep, sleep_until, timeout},
};

use crate::{
    activity::{Activity, Stream},
    addressing::Addressing,
    classify::{self, Echo, TcpSegment, Udp, UdpService, Verdict},
    config::{LinkSpec, ProxyConfig},
    core::{FlowId, LinkCore},
    dns,
    health::{
        self, AdmissionOutcome, BackfillOutcome, ConfirmOutcome, ConfirmTelemetry, ConfirmTrigger,
        ConfirmWinner, Connection, DialLimiter, FatalReason, Health, HealthStatsStore, Timing,
    },
    link::{Frame, FrameLink, FrameSource},
    output::{self, OutputQueue},
    packet::{self, L2},
    policy, socks5,
    stream::SmolTcpStream,
};

const RESET_FLUSH_TIMEOUT: Duration = Duration::from_millis(175);
const MAX_TCP: usize = 128;
const MAX_DNS: usize = 64;
const FRAME_QUEUE: usize = 256;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(i32)]
pub(crate) enum State {
    PausedDisconnected = 0,
    Connected = 1,
    // Report the existing CCH_GATEWAY_FLUSH_FAILED status on the state callback as well.
    FlushFailed = -3,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(i32)]
pub(crate) enum PauseReason {
    None = 0,
    ProbeFailed = 1,
    DnsHijack = 2,
    ProxyAuth = 3,
}

impl PauseReason {
    fn from_fatal(reason: FatalReason) -> Self {
        match reason {
            FatalReason::Hijack => Self::DnsHijack,
            FatalReason::Auth => Self::ProxyAuth,
        }
    }
}

pub(crate) enum Change {
    SetProxy(ProxyConfig),
    Pause,
    Stop,
}

pub(crate) struct Command {
    pub(crate) change: Change,
    pub(crate) done: oneshot::Sender<bool>,
}

enum ProbeResult {
    Admission(AdmissionOutcome),
    Backfill(BackfillOutcome),
    Confirmation {
        health: Box<Health>,
        began: Instant,
        fast_fail: bool,
        cold_deadline: Instant,
        outcome: ConfirmOutcome,
    },
}

struct Upstream {
    proxy: ProxyConfig,
    dns: dns::Pool,
    activity: Activity,
    generation: u64,
    fatal: mpsc::UnboundedSender<(u64, FatalReason)>,
}

impl Upstream {
    fn report_fatal(&self, reason: FatalReason) {
        let _ = self.fatal.send((self.generation, reason));
    }
}

struct Gateway {
    addressing: Addressing,
    core: Arc<Mutex<LinkCore>>,
    notify: Arc<Notify>,
    queue: OutputQueue,
    generation: watch::Sender<u64>,
    tasks: JoinSet<Option<FlowId>>,
    state: State,
    pause_reason: Arc<AtomicI32>,
    health_stats: Arc<HealthStatsStore>,
    upstream: Option<Arc<Upstream>>,
    timing: Timing,
    health: Option<Health>,
    backfill_active: bool,
    confirm_backfill_tx: Option<oneshot::Sender<(usize, Connection)>>,
    pending_backfill: Option<(usize, Connection)>,
    fatal_tx: mpsc::UnboundedSender<(u64, FatalReason)>,
    fatal_rx: mpsc::UnboundedReceiver<(u64, FatalReason)>,
    probes: JoinSet<ProbeResult>,
    limiter: &'static DialLimiter,
    udp_dns_slots: Arc<Semaphore>,
}

pub(crate) async fn run(
    link: FrameLink,
    commands: mpsc::UnboundedReceiver<Command>,
    pause_reason: Arc<AtomicI32>,
    health_stats: Arc<HealthStatsStore>,
    state_changed: impl Fn(State),
) -> io::Result<()> {
    run_inner(
        link,
        commands,
        pause_reason,
        health_stats,
        state_changed,
        health::PRODUCTION,
        &health::STEADY_DIALS,
    )
    .await
}

#[cfg(test)]
pub(crate) async fn run_with_probe_timing(
    link: FrameLink,
    commands: mpsc::UnboundedReceiver<Command>,
    pause_reason: Arc<AtomicI32>,
    health_stats: Arc<HealthStatsStore>,
    state_changed: impl Fn(State),
    timing: Timing,
    limiter: &'static DialLimiter,
) -> io::Result<()> {
    run_inner(
        link,
        commands,
        pause_reason,
        health_stats,
        state_changed,
        timing,
        limiter,
    )
    .await
}

async fn run_inner(
    link: FrameLink,
    mut commands: mpsc::UnboundedReceiver<Command>,
    pause_reason: Arc<AtomicI32>,
    health_stats: Arc<HealthStatsStore>,
    state_changed: impl Fn(State),
    timing: Timing,
    limiter: &'static DialLimiter,
) -> io::Result<()> {
    let (queue, outgoing) = mpsc::channel(FRAME_QUEUE);
    let (generation, read_generation) = watch::channel(0);
    let (fatal_tx, fatal_rx) = mpsc::unbounded_channel();
    let addressing =
        Addressing::from_spec(&LinkSpec::vm("vm", LinkSpec::MAC)).map_err(io::Error::other)?;
    if addressing.mtu != link.mtu {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "frame link MTU differs from guest MTU",
        ));
    }
    let core = Arc::new(Mutex::new(LinkCore::new(&addressing, queue.clone())));
    pause_reason.store(PauseReason::None as i32, Ordering::Release);
    health_stats.reset(0);
    let mut gateway = Gateway {
        addressing,
        core,
        queue,
        notify: Arc::new(Notify::new()),
        generation,
        tasks: JoinSet::new(),
        state: State::PausedDisconnected,
        pause_reason,
        health_stats,
        upstream: None,
        timing,
        health: None,
        backfill_active: false,
        confirm_backfill_tx: None,
        pending_backfill: None,
        fatal_tx,
        fatal_rx,
        probes: JoinSet::new(),
        limiter,
        udp_dns_slots: Arc::new(Semaphore::new(MAX_DNS)),
    };
    let mut writer = tokio::spawn(output::write(link.sink, outgoing, read_generation));
    let state_changed = &state_changed;
    state_changed(gateway.state);
    let result = gateway
        .run(link.source, &mut commands, state_changed, &mut writer)
        .await;
    if gateway.upstream.is_some() {
        // Link failure must also close all upstream TCP and DNS, even if sending RST is impossible.
        gateway.revoke(None, PauseReason::ProbeFailed).await;
        state_changed(gateway.state);
    }
    writer.abort();
    result
}

impl Gateway {
    async fn run(
        &mut self,
        mut source: Box<dyn FrameSource>,
        commands: &mut mpsc::UnboundedReceiver<Command>,
        state_changed: &impl Fn(State),
        writer: &mut tokio::task::JoinHandle<io::Result<()>>,
    ) -> io::Result<()> {
        loop {
            let (blocked, repoll) = {
                let mut core = self.core.lock();
                let result = core.egress();
                core.reap();
                result
            };
            let notify = Arc::clone(&self.notify);
            let due = self.health.as_mut().and_then(|health| {
                self.upstream
                    .as_ref()
                    .and_then(|upstream| health.due(&upstream.activity))
            });
            tokio::select! {
                biased;
                command = commands.recv() => {
                    let Some(Command { change, done }) = command else {
                        let previous = self.state;
                        self.revoke(None, PauseReason::None).await;
                        if previous != State::FlushFailed {
                            state_changed(self.state);
                        }
                        return Ok(());
                    };
                    let previous = self.state;
                    let stopping = matches!(change, Change::Stop);
                    let proxy = match change {
                        Change::SetProxy(proxy) => Some(proxy),
                        Change::Pause | Change::Stop => None,
                    };
                    let delivered = self.revoke(proxy, PauseReason::None).await;
                    if self.state != previous {
                        state_changed(self.state);
                    }
                    let _ = done.send(delivered);
                    if stopping {
                        return Ok(());
                    }
                }
                terminated = &mut *writer => return terminated.map_err(io::Error::other)?,
                Some((epoch_gen, reason)) = self.fatal_rx.recv() => {
                    let current_gen = *self.generation.borrow();
                    if epoch_gen == current_gen {
                        let mut fatal = Some(reason);
                        while let Ok((next_gen, next_reason)) = self.fatal_rx.try_recv() {
                            if next_gen == current_gen {
                                fatal = FatalReason::merge(fatal, next_reason);
                            }
                        }
                        self.revoke(None, PauseReason::from_fatal(fatal.unwrap())).await;
                        state_changed(self.state);
                    }
                }
                Some(first) = self.probes.join_next() => {
                    let mut ready = vec![first];
                    while let Some(next) = self.probes.try_join_next() {
                        ready.push(next);
                    }
                    let mut results = Vec::with_capacity(ready.len());
                    for item in ready {
                        results.push(item.map_err(io::Error::other)?);
                    }
                    let current_gen = *self.generation.borrow();
                    let mut fatal: Option<FatalReason> = None;
                    while let Ok((epoch_gen, reason)) = self.fatal_rx.try_recv() {
                        if epoch_gen == current_gen {
                            fatal = FatalReason::merge(fatal, reason);
                        }
                    }
                    for res in &results {
                        match res {
                            ProbeResult::Admission(AdmissionOutcome::Fatal(reason))
                            | ProbeResult::Backfill(BackfillOutcome::Fatal(reason))
                            | ProbeResult::Confirmation {
                                outcome: ConfirmOutcome::Fatal(reason),
                                ..
                            } => {
                                fatal = FatalReason::merge(fatal, *reason);
                            }
                            _ => {}
                        }
                    }
                    if let Some(reason) = fatal {
                        self.revoke(None, PauseReason::from_fatal(reason)).await;
                        state_changed(self.state);
                        continue;
                    }

                    let mut admissions = Vec::new();
                    let mut backfills = Vec::new();
                    let mut confirmations = Vec::new();
                    for res in results {
                        match res {
                            ProbeResult::Admission(outcome) => admissions.push(outcome),
                            ProbeResult::Backfill(outcome) => backfills.push(outcome),
                            ProbeResult::Confirmation {
                                health,
                                began,
                                fast_fail,
                                cold_deadline,
                                outcome,
                            } => confirmations.push((health, began, fast_fail, cold_deadline, outcome)),
                        }
                    }

                    let mut revoked = false;
                    for outcome in admissions {
                        let upstream = Arc::clone(self.upstream.as_ref().expect("probe has an upstream"));
                        match outcome {
                            AdmissionOutcome::Connected {
                                health,
                                verified_indices,
                                pending,
                                admit_ms,
                            } => {
                                for idx in verified_indices.into_iter().flatten() {
                                    upstream.dns.allow_resolver(idx);
                                }
                                if let Some(index) = health.primary_resolver_index() {
                                    upstream.dns.set_preferred(index);
                                }
                                self.health = Some(*health);
                                if let Some(pending) = pending {
                                    self.backfill_active = true;
                                    self.probes.spawn(async move {
                                        ProbeResult::Backfill(pending.complete().await)
                                    });
                                } else {
                                    self.backfill_active = false;
                                }
                                self.health_stats.record_admit(current_gen, admit_ms);
                                self.pause_reason
                                    .store(PauseReason::None as i32, Ordering::Release);
                                self.state = State::Connected;
                                state_changed(self.state);
                            }
                            AdmissionOutcome::Failed => {
                                self.revoke(None, PauseReason::ProbeFailed).await;
                                state_changed(self.state);
                                revoked = true;
                                break;
                            }
                            AdmissionOutcome::Fatal(_) => unreachable!("handled above"),
                        }
                    }
                    if revoked {
                        continue;
                    }

                    for outcome in backfills {
                        let upstream = Arc::clone(self.upstream.as_ref().expect("backfill has an upstream"));
                        self.backfill_active = false;
                        match outcome {
                            BackfillOutcome::Added { index, connection } => {
                                upstream.dns.allow_resolver(index);
                                if let Some(health) = self.health.as_mut() {
                                    if health.merge_backfill(index, connection) {
                                        upstream.dns.set_preferred(index);
                                    }
                                } else if let Some(tx) = self.confirm_backfill_tx.take() {
                                    if let Err((index, connection)) = tx.send((index, connection))
                                        && let Some((_, old)) =
                                            self.pending_backfill.replace((index, connection))
                                    {
                                        old.close();
                                    }
                                } else if let Some((_, old)) =
                                    self.pending_backfill.replace((index, connection))
                                {
                                    old.close();
                                }
                            }
                            BackfillOutcome::Exhausted => {
                                // Drop sender so any in-flight confirm stops waiting for backfill.
                                self.confirm_backfill_tx = None;
                            }
                            BackfillOutcome::Fatal(_) => unreachable!("handled above"),
                        }
                    }

                    for (mut health, began, fast_fail, cold_deadline, outcome) in confirmations {
                        let upstream = Arc::clone(self.upstream.as_ref().expect("confirm has an upstream"));
                        self.confirm_backfill_tx = None;
                        let stashed = self.pending_backfill.take();
                        let merge_stashed = |h: &mut Health, s: Option<(usize, Connection)>| -> bool {
                            if let Some((index, connection)) = s {
                                upstream.dns.allow_resolver(index);
                                let _ = h.merge_backfill(index, connection);
                                true
                            } else {
                                false
                            }
                        };
                        match outcome {
                            ConfirmOutcome::Verified {
                                verified_at,
                                telemetry,
                            } => {
                                merge_stashed(&mut health, stashed);
                                if let Some(index) = health.primary_resolver_index() {
                                    upstream.dns.set_preferred(index);
                                }
                                health.mark_verified(verified_at);
                                upstream.activity.on_confirmation_succeeded(fast_fail, began);
                                self.health_stats.record_confirm(current_gen, telemetry);
                                self.health = Some(*health);
                            }
                            ConfirmOutcome::Failed {
                                had_warm,
                                started_cold,
                            } => {
                                if let Some(at) = upstream.activity.last_received_since(began) {
                                    let first_at = upstream
                                        .activity
                                        .first_received_since(began)
                                        .unwrap_or(at);
                                    merge_stashed(&mut health, stashed);
                                    if let Some(index) = health.primary_resolver_index() {
                                        upstream.dns.set_preferred(index);
                                    }
                                    health.mark_verified(at);
                                    upstream.activity.on_confirmation_succeeded(fast_fail, began);
                                    self.health_stats.record_confirm(
                                        current_gen,
                                        ConfirmTelemetry {
                                            trigger: if fast_fail {
                                                ConfirmTrigger::FastFail
                                            } else {
                                                ConfirmTrigger::Stall
                                            },
                                            had_warm,
                                            started_cold,
                                            winner: ConfirmWinner::Business,
                                            queue_wait_ms: 0,
                                            first_proof_ms: health::duration_to_u32_ms(
                                                first_at.saturating_duration_since(began),
                                            ),
                                        },
                                    );
                                    self.health = Some(*health);
                                } else if Instant::now() < cold_deadline
                                    && merge_stashed(&mut health, stashed)
                                {
                                    // Stashed backfill arrived just as confirm returned early
                                    // while original cold_deadline has not elapsed yet: re-check
                                    // strictly within the SAME cold_deadline (never extended).
                                    if let Some(index) = health.primary_resolver_index() {
                                        upstream.dns.set_preferred(index);
                                    }
                                    health.clear_recheck_delay();
                                    self.health = Some(*health);
                                } else {
                                    // Original cold_deadline expired or no remaining path:
                                    // drop any stashed socket with SO_LINGER(0) (RST) and revoke.
                                    self.revoke(None, PauseReason::ProbeFailed).await;
                                    state_changed(self.state);
                                    break;
                                }
                            }
                            ConfirmOutcome::Fatal(_) => unreachable!("handled above"),
                        }
                    }
                }
                () = wait_for_check(due.map(|check| check.due)) => {
                    let upstream = Arc::clone(self.upstream.as_ref().expect("health has an upstream"));
                    if let Some(mut health) = self.health.take() {
                        // The timer and an activity notification may be ready at the same time.
                        let began = Instant::now();
                        if let Some(check) = health.due(&upstream.activity)
                            && check.due <= began
                        {
                            upstream.activity.begin_confirmation(began);
                            let limiter = self.limiter;
                            let backfill_rx = if self.backfill_active {
                                let (tx, rx) = oneshot::channel();
                                self.confirm_backfill_tx = Some(tx);
                                Some(rx)
                            } else {
                                None
                            };
                            self.probes.spawn(async move {
                                let outcome = health
                                    .confirm(
                                        &upstream.proxy,
                                        limiter,
                                        &upstream.activity,
                                        check,
                                        began,
                                        backfill_rx,
                                    )
                                    .await;
                                ProbeResult::Confirmation {
                                    health: Box::new(health),
                                    began,
                                    fast_fail: check.fast_fail,
                                    cold_deadline: check.cold_deadline,
                                    outcome,
                                }
                            });
                        } else {
                            self.health = Some(health);
                        }
                    }
                }
                Some(joined) = self.tasks.join_next() => {
                    match joined {
                        Ok(Some(flow)) => self.core.lock().finished(flow),
                        Ok(None) => {}
                        Err(error) if error.is_cancelled() => {}
                        Err(error) => return Err(io::Error::other(error)),
                    }
                }
                () = notify.notified() => {}
                frame = source.recv() => self.ingress(frame?),
                () = async { drop(self.queue.reserve().await) }, if blocked => {}
                () = sleep(repoll), if !blocked => {}
            }
        }
    }

    async fn revoke(&mut self, proxy: Option<ProxyConfig>, reason: PauseReason) -> bool {
        // The old streams are already gone. This guest link can never be armed again.
        if self.state == State::FlushFailed {
            return false;
        }
        self.pause_reason.store(reason as i32, Ordering::Release);
        self.state = State::PausedDisconnected;
        // Drop the pool owner, stashed backfill socket (keeping SO_LINGER(0) -> RST),
        // then join cancellation of every remaining pool borrower and background probe.
        // Both idle and in-flight DNS/backfill sockets are gone before ACK/RST.
        self.upstream = None;
        self.health = None;
        self.backfill_active = false;
        self.confirm_backfill_tx = None;
        self.pending_backfill = None;
        let generation = *self.generation.borrow() + 1;
        self.generation.send_replace(generation);
        self.health_stats.reset(generation);
        // Current-thread runtime: between changing the gate and aborting, no data task can run.
        self.core.lock().revoke(generation);
        tokio::join!(self.probes.shutdown(), self.tasks.shutdown());
        while self.fatal_rx.try_recv().is_ok() {}
        let delivered = timeout(RESET_FLUSH_TIMEOUT, async {
            loop {
                let (blocked, _) = self.core.lock().egress();
                if !blocked {
                    break;
                }
                if self.queue.reserve().await.is_err() {
                    return false;
                }
            }
            output::flush(&self.queue, RESET_FLUSH_TIMEOUT).await
        })
        .await
        .unwrap_or(false);
        self.core.lock().reap();
        if !delivered {
            self.state = State::FlushFailed;
            return false;
        }
        if let Some(proxy) = proxy {
            let upstream = Arc::new(Upstream {
                proxy,
                dns: dns::Pool::default(),
                activity: Activity::new(Arc::clone(&self.notify), self.timing.stall),
                generation,
                fatal: self.fatal_tx.clone(),
            });
            self.upstream = Some(Arc::clone(&upstream));
            let timing = self.timing;
            self.probes.spawn(async move {
                ProbeResult::Admission(Health::admit(&upstream.proxy, timing).await)
            });
        }
        true
    }

    fn ingress(&mut self, frame: Frame) {
        if frame.len() > self.addressing.max_frame_len() {
            return;
        }
        match classify::classify(&frame, &self.addressing) {
            Verdict::ArpRequest { .. } | Verdict::ArpReply => {
                self.core.lock().ingress(frame.clone())
            }
            Verdict::Tcp(segment) => self.tcp(&segment, &frame),
            Verdict::Udp(udp) if udp.service == UdpService::Dns => self.udp_dns(&udp),
            Verdict::Udp(udp) if udp.service == UdpService::Unreachable => {
                self.core.lock().send(packet::icmp_unreachable(
                    self.l2(udp.guest_mac),
                    self.addressing.gw_ip,
                    *udp.src.ip(),
                    Icmpv4DstUnreachable::PortUnreachable,
                    udp.quote,
                ))
            }
            Verdict::EchoRequest(Echo {
                dst_is_local: true,
                src,
                dst,
                guest_mac,
                ident,
                seq_no,
                data,
            }) => {
                self.core.lock().send(packet::icmp_echo_reply(
                    self.l2(guest_mac),
                    dst,
                    src,
                    ident,
                    seq_no,
                    data,
                ));
            }
            _ => {}
        }
    }

    fn active_upstream(&self) -> Option<Arc<Upstream>> {
        self.upstream
            .as_ref()
            .filter(|_| self.state == State::Connected)
            .cloned()
    }

    fn tcp(&mut self, segment: &TcpSegment<'_>, frame: &Frame) {
        let local_dns = segment.dst_is_local && segment.dst.port() == 53;
        if !local_dns && (segment.dst_is_local || policy::is_blocked_tcp(segment.dst)) {
            if segment.is_initial_syn() {
                self.core.lock().send(packet::icmp_unreachable(
                    self.l2(segment.guest_mac),
                    self.addressing.gw_ip,
                    *segment.src.ip(),
                    Icmpv4DstUnreachable::CommProhibited,
                    segment.quote,
                ));
            }
            return;
        }
        let mut core = self.core.lock();
        if core.existing(segment, frame) {
            return;
        }
        let Some(upstream) = self
            .active_upstream()
            .filter(|_| segment.is_initial_syn() && core.len() < MAX_TCP)
        else {
            // No listener: smoltcp sends an immediate TCP reset.
            // Do not feed malformed SYNs with data or FIN to a listener.
            core.ingress(frame.clone());
            return;
        };
        let dns = segment.dst.port() == 53;
        let Some(flow) = core.open(frame.clone(), segment, !dns) else {
            return;
        };
        let dst = segment.dst;
        let link = Arc::clone(&self.core);
        let notify = Arc::clone(&self.notify);
        let task = self.tasks.spawn(async move {
            let mut guest = SmolTcpStream::new(Arc::clone(&link), flow, Arc::clone(&notify));
            if dns {
                match upstream
                    .dns
                    .tcp(&upstream.proxy, &mut guest, &upstream.activity)
                    .await
                {
                    Ok(()) => {
                        let _ = guest.shutdown().await;
                        // Allow an idle keep-alive guest to reply with FIN so `core.finished`
                        // does not abort a `FinWait1`/`FinWait2` socket. Half-closing guests
                        // (already in `LastAck`) return `Ok(0)` immediately.
                        let _ = timeout(Duration::from_secs(1), guest.read(&mut [0u8; 1])).await;
                    }
                    Err(dns::TcpDnsError::FatalAuth) => {
                        upstream.report_fatal(FatalReason::Auth);
                        guest.abort();
                    }
                    Err(dns::TcpDnsError::Io) => {
                        guest.abort();
                    }
                }
            } else {
                let dial_started = Instant::now();
                let mut dialing = upstream.activity.track();
                dialing.waiting();
                let result = socks5::connect(&upstream.proxy, dst).await;
                drop(dialing);
                let socket = match result {
                    Ok(socket) => socket,
                    Err(err) => {
                        if err.is_auth_failure() {
                            upstream.report_fatal(FatalReason::Auth);
                            return Some(flow);
                        }
                        if dial_started.elapsed() < upstream.activity.fast_fail_max_age() {
                            upstream.activity.record_fast_failure();
                        }
                        return Some(flow);
                    }
                };
                let mut socket = Stream::new(socket, &upstream.activity);
                if !link.lock().activate(flow) {
                    socks5::clear_linger(socket.inner());
                    return Some(flow);
                }
                notify.notify_one();
                if tokio::io::copy_bidirectional(&mut guest, &mut socket)
                    .await
                    .is_err()
                {
                    guest.abort();
                }
                // Ordinary teardown restores FIN semantics; revocation aborts this task
                // while suspended and drops `socket` with SO_LINGER(0) intact.
                socks5::clear_linger(socket.inner());
            }
            Some(flow)
        });
        core.set_task(flow, task);
    }

    fn udp_dns(&mut self, udp: &Udp<'_>) {
        let Some(upstream) = self.active_upstream() else {
            return;
        };
        let Ok(slot) = Arc::clone(&self.udp_dns_slots).try_acquire_owned() else {
            return;
        };
        let l2 = self.l2(udp.guest_mac);
        let (from, to) = (udp.dst, udp.src);
        let query = udp.payload.to_vec();
        let limit = usize::from(self.addressing.mtu) - 28;
        let queue = self.queue.clone();
        let generation = *self.generation.borrow();
        self.tasks.spawn(async move {
            let _slot = slot;
            match upstream
                .dns
                .udp(&upstream.proxy, &query, limit, &upstream.activity)
                .await
            {
                dns::DnsReply::Reply(reply) => {
                    output::enqueue(&queue, generation, packet::udp(l2, from, to, &reply));
                }
                dns::DnsReply::Drop => {}
                dns::DnsReply::FatalAuth => {
                    upstream.report_fatal(FatalReason::Auth);
                }
            }
            None
        });
    }

    fn l2(&self, dst: smoltcp::wire::EthernetAddress) -> L2 {
        L2 {
            src: self.addressing.gw_mac,
            dst,
        }
    }
}

async fn wait_for_check(due: Option<Instant>) {
    if let Some(due) = due {
        sleep_until(due).await;
    } else {
        pending().await
    }
}
