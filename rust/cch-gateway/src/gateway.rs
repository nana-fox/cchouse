use std::{io, sync::Arc, time::Duration};

use parking_lot::Mutex;
use smoltcp::wire::Icmpv4DstUnreachable;
use tokio::{
    sync::{Notify, Semaphore, mpsc, oneshot, watch},
    task::JoinSet,
    time::{Instant, sleep, sleep_until, timeout, timeout_at},
};

use crate::{
    addressing::Addressing,
    classify::{self, Echo, TcpSegment, Udp, UdpService, Verdict},
    config::{LinkSpec, ProxyConfig},
    core::{FlowId, LinkCore},
    dns,
    link::{Frame, FrameLink, FrameSource},
    output::{self, OutputQueue},
    packet::{self, L2},
    policy, socks5,
    stream::SmolTcpStream,
};

const CONNECT_PROBE_TIMEOUT: Duration = Duration::from_secs(8);
const HEALTH_PROBE_INTERVAL: Duration = Duration::from_millis(150);
// Leave time for cancellation and guest reset flushing within the one-second budget.
const HEALTH_WINDOW: Duration = Duration::from_millis(790);
const RESET_FLUSH_TIMEOUT: Duration = Duration::from_millis(175);
const MAX_TCP: usize = 128;
const MAX_DNS: usize = 64;
const FRAME_QUEUE: usize = 256;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(i32)]
pub(crate) enum State {
    PausedDisconnected = 0,
    Connected = 1,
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

pub(crate) struct ProbeTiming {
    pub(crate) interval: Duration,
    pub(crate) connect_timeout: Duration,
    pub(crate) health_window: Duration,
}

struct Upstream {
    proxy: ProxyConfig,
    dns: dns::Pool,
}

struct Gateway {
    addressing: Addressing,
    core: Arc<Mutex<LinkCore>>,
    notify: Arc<Notify>,
    queue: OutputQueue,
    generation: watch::Sender<u64>,
    tasks: JoinSet<Option<FlowId>>,
    state: State,
    upstream: Option<Arc<Upstream>>,
    probe_timing: ProbeTiming,
    next_probe: Instant,
    last_proof: Instant,
    probes: JoinSet<(Instant, bool)>,
    udp_dns_slots: Arc<Semaphore>,
}

pub(crate) async fn run(
    link: FrameLink,
    commands: mpsc::UnboundedReceiver<Command>,
    state_changed: impl Fn(State),
) -> io::Result<()> {
    run_with_probe_timing(
        link,
        commands,
        state_changed,
        ProbeTiming {
            interval: HEALTH_PROBE_INTERVAL,
            connect_timeout: CONNECT_PROBE_TIMEOUT,
            health_window: HEALTH_WINDOW,
        },
    )
    .await
}

pub(crate) async fn run_with_probe_timing(
    link: FrameLink,
    mut commands: mpsc::UnboundedReceiver<Command>,
    state_changed: impl Fn(State),
    probe_timing: ProbeTiming,
) -> io::Result<()> {
    let (queue, outgoing) = mpsc::channel(FRAME_QUEUE);
    let (generation, read_generation) = watch::channel(0);
    let addressing =
        Addressing::from_spec(&LinkSpec::vm("vm", LinkSpec::MAC)).map_err(io::Error::other)?;
    if addressing.mtu != link.mtu {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "frame link MTU differs from guest MTU",
        ));
    }
    let core = Arc::new(Mutex::new(LinkCore::new(&addressing, queue.clone())));
    let mut gateway = Gateway {
        addressing,
        core,
        queue,
        notify: Arc::new(Notify::new()),
        generation,
        tasks: JoinSet::new(),
        state: State::PausedDisconnected,
        upstream: None,
        probe_timing,
        next_probe: Instant::now(),
        last_proof: Instant::now(),
        probes: JoinSet::new(),
        udp_dns_slots: Arc::new(Semaphore::new(MAX_DNS)),
    };
    let mut writer = tokio::spawn(output::write(link.sink, outgoing, read_generation));
    let state_changed = &state_changed;
    state_changed(gateway.state);
    let result = gateway
        .run(link.source, &mut commands, state_changed, &mut writer)
        .await;
    if gateway.state != State::PausedDisconnected {
        // Link failure must also close all upstream TCP and DNS, even if sending RST is impossible.
        gateway.revoke(None).await;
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
            tokio::select! {
                biased;
                command = commands.recv() => {
                    let Some(Command { change, done }) = command else {
                        self.revoke(None).await;
                        state_changed(self.state);
                        return Ok(());
                    };
                    let had_connection = self.state == State::Connected;
                    let stopping = matches!(change, Change::Stop);
                    let proxy = match change {
                        Change::SetProxy(proxy) => Some(proxy),
                        Change::Pause | Change::Stop => None,
                    };
                    let delivered = self.revoke(proxy).await;
                    if had_connection {
                        state_changed(self.state);
                    }
                    let _ = done.send(delivered);
                    if stopping {
                        return Ok(());
                    }
                }
                terminated = &mut *writer => return terminated.map_err(io::Error::other)?,
                () = sleep_until(self.last_proof + self.probe_timing.health_window),
                    if self.state == State::Connected => {
                    // Closing a generation requires explicit reconfiguration to resume.
                    self.revoke(None).await;
                    state_changed(self.state);
                }
                Some(result) = self.probes.join_next() => {
                    let (started, worked) = result.map_err(io::Error::other)?;
                    if self.state == State::Connected {
                        // Overlapping probes allow slow replies and isolated misses.
                        // Credit the probe's start, so a late pre-fault reply cannot
                        // extend the window by its transit time.
                        if worked {
                            self.last_proof = self.last_proof.max(started);
                        }
                    } else if worked {
                        self.last_proof = Instant::now();
                        self.next_probe = self.last_proof;
                        self.state = State::Connected;
                        state_changed(self.state);
                    } else {
                        // Report a failed SetProxy attempt even if it never opened the gate.
                        self.revoke(None).await;
                        state_changed(self.state);
                    }
                }
                () = sleep_until(self.next_probe), if self.upstream.is_some()
                    && (self.state == State::Connected || self.probes.is_empty()) => {
                    let upstream = Arc::clone(self.upstream.as_ref().expect("configured upstream"));
                    let started = Instant::now();
                    self.next_probe = started + self.probe_timing.interval;
                    let budget = if self.state == State::Connected {
                        self.probe_timing.health_window
                    } else {
                        self.probe_timing.connect_timeout
                    };
                    self.probes.spawn(async move {
                        let worked = timeout_at(started + budget, dns::probe(&upstream.proxy))
                            .await
                            .unwrap_or(false);
                        (started, worked)
                    });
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

    async fn revoke(&mut self, proxy: Option<ProxyConfig>) -> bool {
        self.state = State::PausedDisconnected;
        // Drop the pool owner, then join cancellation of every remaining pool
        // borrower. Both idle and in-flight DNS sockets are gone before ACK/RST.
        self.upstream = None;
        let generation = *self.generation.borrow() + 1;
        self.generation.send_replace(generation);
        // Current-thread runtime: between changing the gate and aborting, no data task can run.
        self.core.lock().revoke(generation);
        tokio::join!(self.probes.shutdown(), self.tasks.shutdown());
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
        // Keep the new node closed if the old guest link could not be flushed.
        if delivered {
            self.upstream = proxy.map(|proxy| {
                Arc::new(Upstream {
                    proxy,
                    dns: dns::Pool::default(),
                })
            });
            self.next_probe = Instant::now();
        }
        delivered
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
                let _ = upstream.dns.tcp(&upstream.proxy, &mut guest).await;
                guest.abort();
            } else {
                let Ok(mut upstream) = socks5::connect(&upstream.proxy, dst).await else {
                    return Some(flow);
                };
                if !link.lock().activate(flow) {
                    return Some(flow);
                }
                notify.notify_one();
                if tokio::io::copy_bidirectional(&mut guest, &mut upstream)
                    .await
                    .is_err()
                {
                    guest.abort();
                }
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
            if let Some(reply) = upstream.dns.udp(&upstream.proxy, &query, limit).await {
                output::enqueue(&queue, generation, packet::udp(l2, from, to, &reply));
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
