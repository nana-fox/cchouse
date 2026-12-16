use std::{
    future::pending,
    io,
    net::IpAddr,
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
        self, AdmissionOutcome, BackfillOutcome, ConfirmOutcome, Connection, DialLimiter, Health,
        Timing,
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
    hijack: mpsc::UnboundedSender<(u64, IpAddr)>,
}

impl Upstream {
    fn report_hijack(&self, ip: IpAddr) {
        let _ = self.hijack.send((self.generation, ip));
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
    upstream: Option<Arc<Upstream>>,
    timing: Timing,
    health: Option<Health>,
    pending_backfill: Option<(usize, Connection)>,
    confirm_backfill_tx: Option<oneshot::Sender<()>>,
    hijack_tx: mpsc::UnboundedSender<(u64, IpAddr)>,
    hijack_rx: mpsc::UnboundedReceiver<(u64, IpAddr)>,
    probes: JoinSet<ProbeResult>,
    limiter: &'static DialLimiter,
    udp_dns_slots: Arc<Semaphore>,
}

pub(crate) async fn run(
    link: FrameLink,
    commands: mpsc::UnboundedReceiver<Command>,
    pause_reason: Arc<AtomicI32>,
    state_changed: impl Fn(State),
) -> io::Result<()> {
    run_inner(
        link,
        commands,
        pause_reason,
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
    state_changed: impl Fn(State),
    timing: Timing,
    limiter: &'static DialLimiter,
) -> io::Result<()> {
    run_inner(link, commands, pause_reason, state_changed, timing, limiter).await
}

async fn run_inner(
    link: FrameLink,
    mut commands: mpsc::UnboundedReceiver<Command>,
    pause_reason: Arc<AtomicI32>,
    state_changed: impl Fn(State),
    timing: Timing,
    limiter: &'static DialLimiter,
) -> io::Result<()> {
    let (queue, outgoing) = mpsc::channel(FRAME_QUEUE);
    let (generation, read_generation) = watch::channel(0);
    let (hijack_tx, hijack_rx) = mpsc::unbounded_channel();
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
    let mut gateway = Gateway {
        addressing,
        core,
        queue,
        notify: Arc::new(Notify::new()),
        generation,
        tasks: JoinSet::new(),
        state: State::PausedDisconnected,
        pause_reason,
        upstream: None,
        timing,
        health: None,
        pending_backfill: None,
        confirm_backfill_tx: None,
        hijack_tx,
        hijack_rx,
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
                Some((epoch_gen, _ip)) = self.hijack_rx.recv() => {
                    if epoch_gen == *self.generation.borrow() {
                        self.revoke(None, PauseReason::DnsHijack).await;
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
                    let mut pending_hijack = false;
                    while let Ok((epoch_gen, _ip)) = self.hijack_rx.try_recv() {
                        if epoch_gen == current_gen {
                            pending_hijack = true;
                        }
                    }
                    let saw_probe_hijack = results.iter().any(|res| {
                        matches!(
                            res,
                            ProbeResult::Admission(AdmissionOutcome::FatalHijack)
                                | ProbeResult::Backfill(BackfillOutcome::FatalHijack)
                                | ProbeResult::Confirmation {
                                    outcome: ConfirmOutcome::FatalHijack,
                                    ..
                                }
                        )
                    });
                    if pending_hijack || saw_probe_hijack {
                        self.revoke(None, PauseReason::DnsHijack).await;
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
                            } => {
                                for idx in verified_indices.into_iter().flatten() {
                                    upstream.dns.allow_resolver(idx);
                                }
                                if let Some(index) = health.primary_resolver_index() {
                                    upstream.dns.set_preferred(index);
                                }
                                self.health = Some(*health);
                                if let Some(pending) = pending {
                                    self.probes.spawn(async move {
                                        ProbeResult::Backfill(pending.complete().await)
                                    });
                                }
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
                            AdmissionOutcome::FatalHijack => unreachable!("handled above"),
                        }
                    }
                    if revoked {
                        continue;
                    }

                    for outcome in backfills {
                        let upstream = Arc::clone(self.upstream.as_ref().expect("backfill has an upstream"));
                        match outcome {
                            BackfillOutcome::Added { index, connection } => {
                                upstream.dns.allow_resolver(index);
                                if let Some(health) = self.health.as_mut() {
                                    if health.merge_backfill(index, connection) {
                                        upstream.dns.set_preferred(index);
                                    }
                                } else {
                                    if let Some((_, old)) =
                                        self.pending_backfill.replace((index, connection))
                                    {
                                        old.close();
                                    }
                                    if let Some(tx) = self.confirm_backfill_tx.take() {
                                        let _ = tx.send(());
                                    }
                                }
                            }
                            BackfillOutcome::Exhausted => {}
                            BackfillOutcome::FatalHijack => unreachable!("handled above"),
                        }
                    }

                    for (mut health, began, fast_fail, cold_deadline, outcome) in confirmations {
                        self.confirm_backfill_tx = None;
                        let upstream = Arc::clone(self.upstream.as_ref().expect("confirm has an upstream"));
                        let stashed = self.pending_backfill.take();
                        let merge_stashed = |h: &mut Health, s: Option<(usize, Connection)>| -> bool {
                            if let Some((index, connection)) = s {
                                upstream.dns.allow_resolver(index);
                                if h.merge_backfill(index, connection) {
                                    upstream.dns.set_preferred(index);
                                }
                                true
                            } else {
                                false
                            }
                        };
                        match outcome {
                            ConfirmOutcome::Verified(at) => {
                                merge_stashed(&mut health, stashed);
                                health.mark_verified(at);
                                upstream.activity.on_confirmation_succeeded(fast_fail, began);
                                self.health = Some(*health);
                            }
                            ConfirmOutcome::RetryWithBackfill => {
                                merge_stashed(&mut health, stashed);
                                health.clear_recheck_delay();
                                self.health = Some(*health);
                            }
                            ConfirmOutcome::Failed => {
                                if let Some(at) = upstream.activity.last_received_since(began) {
                                    merge_stashed(&mut health, stashed);
                                    health.mark_verified(at);
                                    upstream.activity.on_confirmation_succeeded(fast_fail, began);
                                    self.health = Some(*health);
                                } else if merge_stashed(&mut health, stashed)
                                    && Instant::now() < cold_deadline
                                {
                                    // Backfill arrived while confirm was running on a single broken
                                    // path: merge without refreshing last_verified and verify the
                                    // newly added path within the original cold_deadline.
                                    health.clear_recheck_delay();
                                    self.health = Some(*health);
                                } else {
                                    self.revoke(None, PauseReason::ProbeFailed).await;
                                    state_changed(self.state);
                                    break;
                                }
                            }
                            ConfirmOutcome::FatalHijack => unreachable!("handled above"),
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
                            let limiter = self.limiter;
                            let backfill_rx = if health.needs_backfill() {
                                let (tx, rx) = oneshot::channel();
                                self.confirm_backfill_tx = Some(tx);
                                Some(rx)
                            } else {
                                self.confirm_backfill_tx = None;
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
        self.pending_backfill = None;
        self.confirm_backfill_tx = None;
        let generation = *self.generation.borrow() + 1;
        self.generation.send_replace(generation);
        // Current-thread runtime: between changing the gate and aborting, no data task can run.
        self.core.lock().revoke(generation);
        tokio::join!(self.probes.shutdown(), self.tasks.shutdown());
        while self.hijack_rx.try_recv().is_ok() {}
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
                hijack: self.hijack_tx.clone(),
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
                    Err(dns::TcpDnsError::FatalHijack(ip)) => {
                        upstream.report_hijack(ip);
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
                let Ok(socket) = result else {
                    if dial_started.elapsed() < upstream.activity.fast_fail_max_age() {
                        upstream.activity.record_fast_failure();
                    }
                    return Some(flow);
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
                dns::DnsReply::FatalHijack(ip) => {
                    upstream.report_hijack(ip);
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
