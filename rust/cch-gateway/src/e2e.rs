use std::{
    collections::HashMap,
    io,
    net::{Ipv4Addr, SocketAddr, SocketAddrV4},
    os::{
        fd::{AsFd, OwnedFd},
        unix::net::UnixDatagram as StdDatagram,
    },
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicBool, AtomicI32, AtomicU64, AtomicUsize, Ordering},
    },
    time::Duration,
};

use hickory_proto::{
    op::{Message, MessageType, ResponseCode},
    rr::{
        Name, RData, Record, RecordType,
        rdata::{A, AAAA},
    },
};
use smoltcp::wire::{
    ArpOperation, EthernetFrame, EthernetProtocol, Icmpv4Packet, IpProtocol, Ipv4Packet,
    TcpControl, TcpPacket, UdpPacket,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream, UdpSocket, UnixDatagram},
    sync::{Notify, mpsc, oneshot, watch},
    task::{JoinHandle, JoinSet},
    time::{Instant, sleep, timeout},
};

use zeroize::Zeroizing;

use crate::{
    config::{LinkSpec, ProxyAuth, ProxyConfig},
    dns::{CHECK_NAME, DnsReply},
    gateway::{self, Change, Command, PauseReason, State},
    health::{DialLimiter, HealthStatsStore, PRODUCTION, Timing},
    link::{Frame, FrameLink, FrameSink, socket_pair},
    testing::*,
};

const SECOND: Duration = Duration::from_secs(1);
const BUSINESS: SocketAddrV4 = SocketAddrV4::new(Ipv4Addr::new(1, 1, 1, 1), 38471);
const PENDING: SocketAddrV4 = SocketAddrV4::new(Ipv4Addr::new(1, 1, 1, 1), 38472);
const CLOSE_AFTER_REQUEST: SocketAddrV4 = SocketAddrV4::new(Ipv4Addr::new(1, 1, 1, 1), 38473);
const CLEAN_CLOSE_TAIL: SocketAddrV4 = SocketAddrV4::new(Ipv4Addr::new(1, 1, 1, 1), 38474);
const DNS: SocketAddrV4 = SocketAddrV4::new(Ipv4Addr::new(8, 8, 8, 8), 53);
const BACKUP_DNS: SocketAddrV4 = SocketAddrV4::new(Ipv4Addr::new(1, 1, 1, 1), 53);
const THIRD_DNS: SocketAddrV4 = SocketAddrV4::new(Ipv4Addr::new(9, 9, 9, 9), 53);
const DNS_443: SocketAddrV4 = SocketAddrV4::new(Ipv4Addr::new(208, 67, 222, 222), 443);
const BACKUP_DNS_443: SocketAddrV4 = SocketAddrV4::new(Ipv4Addr::new(208, 67, 220, 220), 443);
const TEST_TARGETS: [SocketAddrV4; 5] = [DNS, BACKUP_DNS, THIRD_DNS, DNS_443, BACKUP_DNS_443];
const GUEST_DNS: SocketAddrV4 = SocketAddrV4::new(GW_IP, 53);
const ECHO: &[u8] = b"cchouse-s1-echo";
const QUERY: &[u8] =
    b"\x01\x23\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x02s1\x07invalid\x00\x00\x01\x00\x01";
const HELD_ID: [u8; 2] = [9, 31];
const CLOSE_AFTER_REPLY_ID: [u8; 2] = [9, 32];

#[derive(Debug, PartialEq, Eq)]
enum ProxyEvent {
    Connected(SocketAddrV4),
    Echo(Vec<u8>),
    Dns(Vec<u8>),
    GuestDnsOpened,
    Probe(SocketAddrV4),
    ColdDial(SocketAddrV4, Instant),
    ColdDialConn {
        conn_id: usize,
        dst: SocketAddrV4,
    },
    BlackholedProbeClosed(Instant),
    // EOF or RST as seen by a live proxy peer, independent of the guest reset.
    Closed(SocketAddrV4),
    PeerClose {
        conn_id: usize,
        dst: SocketAddrV4,
        tail: Vec<u8>,
        reset: bool,
    },
}

struct Proxy {
    endpoint: SocketAddrV4,
    events: mpsc::UnboundedReceiver<ProxyEvent>,
    health: Arc<Health>,
    task: JoinHandle<()>,
}

struct Health {
    allowed: AtomicUsize,
    blocked: AtomicUsize,
    reset_connect: AtomicUsize,
    silent_connect: AtomicUsize,
    hold_business: AtomicBool,
    refuse_business: AtomicBool,
    handshake_delay_ms: AtomicU64,
    alternate_delay_ms: AtomicU64,
    target_delay_ms: [AtomicU64; 5],
    target_handshake_delay_ms: [AtomicU64; 5],
    hijack_a_mask: AtomicUsize,
    hijack_aaaa_mask: AtomicUsize,
    hijack_additional_mask: AtomicUsize,
    hijack_business_mask: AtomicUsize,
    accepts: AtomicUsize,
    reject_auth_all: AtomicBool,
    reject_second_auth: AtomicBool,
    release_auth_rejection: Notify,
    record_dials: AtomicBool,
    record_peer_close: AtomicBool,
    record_probe_close: AtomicBool,
    blackhole: AtomicBool,
    skip_next: AtomicBool,
    skip_probes: AtomicUsize,
    expire_health: watch::Sender<u64>,
    delay_ms: AtomicU64,
    replies: AtomicUsize,
    admitted_aaaa: AtomicUsize,
}

impl Default for Health {
    fn default() -> Self {
        Self {
            allowed: AtomicUsize::new(1),
            blocked: AtomicUsize::new(0),
            reset_connect: AtomicUsize::new(0),
            silent_connect: AtomicUsize::new(0),
            hold_business: AtomicBool::new(false),
            refuse_business: AtomicBool::new(false),
            handshake_delay_ms: AtomicU64::new(0),
            alternate_delay_ms: AtomicU64::new(0),
            target_delay_ms: std::array::from_fn(|_| AtomicU64::new(0)),
            target_handshake_delay_ms: std::array::from_fn(|_| AtomicU64::new(0)),
            hijack_a_mask: AtomicUsize::new(0),
            hijack_aaaa_mask: AtomicUsize::new(0),
            hijack_additional_mask: AtomicUsize::new(0),
            hijack_business_mask: AtomicUsize::new(0),
            accepts: AtomicUsize::new(0),
            reject_auth_all: AtomicBool::new(false),
            reject_second_auth: AtomicBool::new(false),
            release_auth_rejection: Notify::new(),
            record_dials: AtomicBool::new(false),
            record_peer_close: AtomicBool::new(false),
            record_probe_close: AtomicBool::new(false),
            blackhole: AtomicBool::new(false),
            skip_next: AtomicBool::new(false),
            skip_probes: AtomicUsize::new(0),
            expire_health: watch::channel(0).0,
            delay_ms: AtomicU64::new(0),
            replies: AtomicUsize::new(0),
            admitted_aaaa: AtomicUsize::new(0),
        }
    }
}

impl Proxy {
    async fn start() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let SocketAddr::V4(endpoint) = listener.local_addr().unwrap() else {
            unreachable!()
        };
        let (send, events) = mpsc::unbounded_channel();
        let health = Arc::new(Health::default());
        let fixture_health = Arc::clone(&health);
        let task = tokio::spawn(async move {
            let mut connections = JoinSet::new();
            loop {
                tokio::select! {
                    accepted = listener.accept() => {
                        let (socket, _) = accepted.unwrap();
                        let events = send.clone();
                        let health = Arc::clone(&fixture_health);
                        connections.spawn(async move {
                            let _ = serve(socket, events, health).await;
                        });
                    }
                    Some(_) = connections.join_next() => {}
                }
            }
        });
        Self {
            endpoint,
            events,
            health,
            task,
        }
    }

    async fn expect(&mut self, matches: impl Fn(&ProxyEvent) -> bool) {
        timeout(SECOND, async {
            while let Some(event) = self.events.recv().await {
                if matches(&event) {
                    return;
                }
            }
            panic!("proxy event channel closed");
        })
        .await
        .expect("proxy event");
    }

    async fn wait_for_replies(&self, target: usize) {
        timeout(Duration::from_secs(5), async {
            while self.health.admitted_aaaa.load(Ordering::SeqCst) < target {
                sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .expect("expected admission replies");
        // Allow the gateway event loop to merge the completed backfill before the test injects faults.
        sleep(Duration::from_millis(10)).await;
    }

    fn assert_only_probes(&mut self) {
        while let Ok(event) = self.events.try_recv() {
            assert!(
                matches!(
                    event,
                    ProxyEvent::Connected(DNS | BACKUP_DNS | THIRD_DNS | DNS_443 | BACKUP_DNS_443)
                        | ProxyEvent::Closed(DNS)
                        | ProxyEvent::BlackholedProbeClosed(_)
                        | ProxyEvent::Probe(_)
                ),
                "unexpected proxy event {event:?}"
            );
        }
    }
}

impl Drop for Proxy {
    fn drop(&mut self) {
        self.task.abort();
    }
}

async fn serve(
    mut socket: TcpStream,
    events: mpsc::UnboundedSender<ProxyEvent>,
    health: Arc<Health>,
) -> io::Result<()> {
    let mut greeting = [0; 3];
    socket.read_exact(&mut greeting).await?;
    let accept_idx = health.accepts.fetch_add(1, Ordering::SeqCst);
    let reject_auth = if health.reject_second_auth.load(Ordering::SeqCst) {
        // A second successful resolver would retire the pending auth attempt.
        match accept_idx {
            0 => false,
            1 => {
                health.release_auth_rejection.notified().await;
                true
            }
            _ => return Ok(()),
        }
    } else {
        health.reject_auth_all.load(Ordering::SeqCst)
    };
    if greeting == [5, 1, 2] {
        socket.write_all(&[5, 2]).await?;
        let mut hdr = [0; 2];
        socket.read_exact(&mut hdr).await?;
        assert_eq!(hdr[0], 1);
        let mut user = vec![0; usize::from(hdr[1])];
        socket.read_exact(&mut user).await?;
        let plen = socket.read_u8().await?;
        let mut pass = vec![0; usize::from(plen)];
        socket.read_exact(&mut pass).await?;
        if reject_auth {
            socket.write_all(&[1, 1]).await?;
            return Ok(());
        }
        socket.write_all(&[1, 0]).await?;
    } else {
        assert_eq!(greeting, [5, 1, 0]);
        if reject_auth {
            socket.write_all(&[5, 0xFF]).await?;
            return Ok(());
        }
        socket.write_all(&[5, 0]).await?;
    }
    let mut request = [0; 10];
    socket.read_exact(&mut request).await?;
    assert_eq!(&request[..4], &[5, 1, 0, 1]);
    let addr = Ipv4Addr::new(request[4], request[5], request[6], request[7]);
    let dst = SocketAddrV4::new(addr, u16::from_be_bytes([request[8], request[9]]));
    let _ = events.send(ProxyEvent::Connected(dst));
    if dst == PENDING {
        assert!(
            socket.read_u8().await.is_err(),
            "pending CONNECT carried business bytes"
        );
        let _ = events.send(ProxyEvent::Closed(dst));
        return Ok(());
    }
    let target = TEST_TARGETS.iter().position(|candidate| *candidate == dst);
    assert!(
        target.is_some() || matches!(dst, BUSINESS | CLOSE_AFTER_REQUEST | CLEAN_CLOSE_TAIL),
        "unexpected proxy destination {dst}"
    );
    if let Some(target) = target {
        if health.record_dials.load(Ordering::SeqCst) {
            let _ = events.send(ProxyEvent::ColdDial(dst, Instant::now()));
            let _ = events.send(ProxyEvent::ColdDialConn {
                conn_id: accept_idx,
                dst,
            });
        }
        if health.silent_connect.load(Ordering::SeqCst) & (1 << target) != 0 {
            let close = socket.read_u8().await;
            assert!(close.is_err(), "pending CONNECT carried DNS bytes");
            if health.record_probe_close.load(Ordering::SeqCst) {
                let reset = matches!(close, Err(ref e) if e.kind() == io::ErrorKind::ConnectionReset);
                let _ = events.send(ProxyEvent::PeerClose {
                    conn_id: accept_idx,
                    dst,
                    tail: Vec::new(),
                    reset,
                });
            }
            return Ok(());
        }
        if health.reset_connect.load(Ordering::SeqCst) & (1 << target) != 0 {
            socket2::SockRef::from(&socket).set_linger(Some(Duration::ZERO))?;
            return Ok(());
        }
        if health.allowed.load(Ordering::SeqCst) & (1 << target) == 0 {
            socket.write_all(&[5, 2, 0, 1, 0, 0, 0, 0, 0, 0]).await?;
            return Ok(());
        }
        let delay = health.handshake_delay_ms.load(Ordering::SeqCst)
            + health.target_handshake_delay_ms[target].load(Ordering::SeqCst)
            + if target == 0 {
                0
            } else {
                health.alternate_delay_ms.load(Ordering::SeqCst)
            };
        if delay != 0 {
            sleep(Duration::from_millis(delay)).await;
        }
    } else if health.refuse_business.load(Ordering::SeqCst) {
        socket.write_all(&[5, 5, 0, 1, 0, 0, 0, 0, 0, 0]).await?;
        return Ok(());
    }
    socket.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).await?;
    let result = if let Some(target) = target {
        let mut guest_dns = false;
        let result = respond_dns(&mut socket, &events, &health, &mut guest_dns, target).await;
        if guest_dns {
            if health.record_peer_close.load(Ordering::SeqCst) {
                let reset =
                    matches!(result, Err(ref e) if e.kind() == io::ErrorKind::ConnectionReset);
                let _ = events.send(ProxyEvent::PeerClose {
                    conn_id: accept_idx,
                    dst,
                    tail: Vec::new(),
                    reset,
                });
            }
            let _ = events.send(ProxyEvent::Closed(dst));
        } else if health.record_probe_close.load(Ordering::SeqCst) {
            let reset = matches!(result, Err(ref e) if e.kind() == io::ErrorKind::ConnectionReset);
            let _ = events.send(ProxyEvent::PeerClose {
                conn_id: accept_idx,
                dst,
                tail: Vec::new(),
                reset,
            });
        }
        result
    } else if dst == CLOSE_AFTER_REQUEST {
        socket.read_u8().await?;
        socket.shutdown().await
    } else if dst == CLEAN_CLOSE_TAIL {
        socket.read_u8().await?;
        socket.write_all(b"ok").await?;
        socket.shutdown().await?;
        // Give the gateway time to complete copy_bidirectional and drop its TcpStream
        // before we drain the remaining buffered bytes and EOF/RST.
        sleep(Duration::from_millis(50)).await;
        let mut tail = Vec::new();
        let read_result = socket.read_to_end(&mut tail).await;
        if health.record_peer_close.load(Ordering::SeqCst) {
            let reset = matches!(
                read_result,
                Err(ref e) if e.kind() == io::ErrorKind::ConnectionReset
            );
            let _ = events.send(ProxyEvent::PeerClose {
                conn_id: accept_idx,
                dst,
                tail,
                reset,
            });
        }
        read_result.map(|_| ())
    } else {
        let result = echo(&mut socket, &events, &health).await;
        if health.record_peer_close.load(Ordering::SeqCst) {
            let reset = matches!(result, Err(ref e) if e.kind() == io::ErrorKind::ConnectionReset);
            let _ = events.send(ProxyEvent::PeerClose {
                conn_id: accept_idx,
                dst,
                tail: Vec::new(),
                reset,
            });
        }
        result
    };
    if target.is_none() {
        let _ = events.send(ProxyEvent::Closed(dst));
    }
    result
}

async fn respond_dns(
    socket: &mut TcpStream,
    events: &mpsc::UnboundedSender<ProxyEvent>,
    health: &Health,
    guest_dns: &mut bool,
    target: usize,
) -> io::Result<()> {
    let mut expire = health.expire_health.subscribe();
    let mut health_connection = false;
    loop {
        let len = tokio::select! {
            biased;
            _ = expire.changed(), if health_connection => {
                socket.shutdown().await?;
                return Ok(());
            }
            len = socket.read_u16() => len?,
        };
        let mut query = vec![0; usize::from(len)];
        socket.read_exact(&mut query).await?;
        let parsed = Message::from_vec(&query).unwrap();
        let q = &parsed.queries[0];
        let qname = q.name().to_ascii();
        let qtype = q.query_type();
        let probe = qname.eq_ignore_ascii_case(CHECK_NAME)
            && matches!(qtype, RecordType::A | RecordType::AAAA);
        let probe_a = probe && qtype == RecordType::A;
        if probe {
            health_connection = true;
            if probe_a {
                let _ = events.send(ProxyEvent::Probe(TEST_TARGETS[target]));
            }
        }
        if !probe {
            if !*guest_dns {
                let _ = events.send(ProxyEvent::GuestDnsOpened);
                *guest_dns = true;
            }
            let _ = events.send(ProxyEvent::Dns(query.clone()));
        }
        let blackholed_probe = probe
            && (health.blackhole.load(Ordering::SeqCst)
                || health.blocked.load(Ordering::SeqCst) & (1 << target) != 0
                || (probe_a
                    && (health.skip_next.swap(false, Ordering::SeqCst)
                        || health
                            .skip_probes
                            .fetch_update(Ordering::SeqCst, Ordering::SeqCst, |n| n.checked_sub(1))
                            .is_ok())));
        if query.starts_with(&HELD_ID) || blackholed_probe {
            let closure = socket.read_u8().await;
            assert!(closure.is_err(), "held DNS handle still carried bytes");
            if blackholed_probe {
                let _ = events.send(ProxyEvent::BlackholedProbeClosed(Instant::now()));
            }
            return closure.map(|_| ());
        }
        if probe_a {
            let delay = health.delay_ms.load(Ordering::SeqCst)
                + health.target_delay_ms[target].load(Ordering::SeqCst);
            if delay != 0 {
                sleep(Duration::from_millis(delay)).await;
            }
        }
        let mut answer = parsed.into_response();
        let name = answer.queries[0].name().clone();
        if probe {
            match qtype {
                RecordType::A => {
                    let ip = if health.hijack_a_mask.load(Ordering::SeqCst) & (1 << target) != 0 {
                        Ipv4Addr::new(198, 18, 0, (target + 1) as u8)
                    } else {
                        Ipv4Addr::new(8, 8, 4, 4)
                    };
                    answer.add_answer(Record::from_rdata(name, 60, RData::A(A(ip))));
                    if health.hijack_additional_mask.load(Ordering::SeqCst) & (1 << target) != 0 {
                        answer.add_additional(Record::from_rdata(
                            Name::from_ascii("glue.gstatic.com.").unwrap(),
                            60,
                            RData::A(A(Ipv4Addr::new(198, 18, 0, 99))),
                        ));
                    }
                }
                RecordType::AAAA => {
                    let ip = if health.hijack_aaaa_mask.load(Ordering::SeqCst) & (1 << target) != 0
                    {
                        "64:ff9b::198.18.0.1".parse().unwrap()
                    } else {
                        "2001:4860:4860::8844".parse().unwrap()
                    };
                    answer.add_answer(Record::from_rdata(name, 60, RData::AAAA(AAAA(ip))));
                }
                _ => {}
            }
        } else if health.hijack_business_mask.load(Ordering::SeqCst) & (1 << target) != 0 {
            answer.add_answer(Record::from_rdata(
                name,
                1,
                RData::A(A(Ipv4Addr::new(198, 18, 0, 77))),
            ));
        } else if matches!(
            qname.as_str(),
            "cache.invalid." | "tcp.invalid." | "evil.invalid."
        ) {
            answer.add_answer(Record::from_rdata(
                name,
                1,
                RData::A(A(Ipv4Addr::new(1, 1, 1, 1))),
            ));
        }
        let bytes = answer.to_vec().unwrap();
        socket.write_u16(bytes.len().try_into().unwrap()).await?;
        socket.write_all(&bytes).await?;
        if probe_a {
            health.replies.fetch_add(1, Ordering::SeqCst);
        } else if probe && qtype == RecordType::AAAA {
            health.admitted_aaaa.fetch_add(1, Ordering::SeqCst);
        }
        if query.starts_with(&CLOSE_AFTER_REPLY_ID) {
            socket.shutdown().await?;
            return Ok(());
        }
    }
}

async fn echo(
    socket: &mut TcpStream,
    events: &mpsc::UnboundedSender<ProxyEvent>,
    health: &Health,
) -> io::Result<()> {
    let mut bytes = [0; 4096];
    loop {
        let len = socket.read(&mut bytes).await?;
        if len == 0 {
            return Ok(());
        }
        let _ = events.send(ProxyEvent::Echo(bytes[..len].to_vec()));
        if !health.hold_business.load(Ordering::SeqCst) {
            socket.write_all(&bytes[..len]).await?;
        }
    }
}

struct Harness {
    nic: UnixDatagram,
    commands: mpsc::UnboundedSender<Command>,
    states: mpsc::UnboundedReceiver<State>,
    pause_reason: Arc<AtomicI32>,
    health_stats: Arc<HealthStatsStore>,
    task: JoinHandle<io::Result<()>>,
}

struct HoldSink {
    sink: Box<dyn FrameSink>,
    blocked: watch::Receiver<bool>,
}

#[async_trait::async_trait]
impl FrameSink for HoldSink {
    async fn send(&mut self, frame: Frame) -> io::Result<()> {
        self.blocked.wait_for(|blocked| !*blocked).await.unwrap();
        self.sink.send(frame).await
    }
}

fn fixture_timing() -> Timing {
    Timing {
        connect: Duration::from_millis(250),
        cold_query: Duration::from_millis(200),
        cold_limit: Duration::from_millis(550),
        stall: Duration::from_millis(90),
        warm_head_start: Duration::from_millis(220),
        warm_query: Duration::from_millis(300),
        recheck: Duration::from_millis(150),
    }
}

static TEST_DIALS: DialLimiter = DialLimiter::new(Duration::ZERO);

impl Harness {
    async fn new() -> Self {
        Self::with_timing(Some(fixture_timing())).await
    }

    async fn with_timing(timing: Option<Timing>) -> Self {
        Self::with_sink(timing, None, &TEST_DIALS).await
    }

    async fn with_sink(
        timing: Option<Timing>,
        blocked: Option<watch::Receiver<bool>>,
        limiter: &'static DialLimiter,
    ) -> Self {
        let (gateway, guest) = socket_pair().unwrap();
        let mut link = FrameLink::unix_datagram(OwnedFd::from(gateway), LinkSpec::MTU).unwrap();
        if let Some(blocked) = blocked {
            link.sink = Box::new(HoldSink {
                sink: link.sink,
                blocked,
            });
        }
        guest.set_nonblocking(true).unwrap();
        let nic = UnixDatagram::from_std(guest).unwrap();
        let (commands, rx) = mpsc::unbounded_channel();
        let (states, state_rx) = mpsc::unbounded_channel();
        let pause_reason = Arc::new(AtomicI32::new(PauseReason::None as i32));
        let worker_pause_reason = Arc::clone(&pause_reason);
        let health_stats = Arc::new(HealthStatsStore::new());
        let worker_health_stats = Arc::clone(&health_stats);
        let task = tokio::spawn(async move {
            let report_state = move |state| {
                let _ = states.send(state);
            };
            if let Some(timing) = timing {
                gateway::run_with_probe_timing(
                    link,
                    rx,
                    worker_pause_reason,
                    worker_health_stats,
                    report_state,
                    timing,
                    limiter,
                )
                .await
            } else {
                gateway::run(
                    link,
                    rx,
                    worker_pause_reason,
                    worker_health_stats,
                    report_state,
                )
                .await
            }
        });
        let mut h = Self {
            nic,
            commands,
            states: state_rx,
            pause_reason,
            health_stats,
            task,
        };
        h.state(State::PausedDisconnected).await;
        h.send(&arp(ArpOperation::Reply, GUEST_IP, GW_IP)).await;
        h
    }

    fn submit(&self, change: Change) -> oneshot::Receiver<bool> {
        let (done, reply) = oneshot::channel();
        self.commands.send(Command { change, done }).unwrap();
        reply
    }

    async fn command(&self, change: Change) {
        assert!(
            timeout(SECOND, self.submit(change)).await.unwrap().unwrap(),
            "reset egress flush failed"
        );
    }

    async fn configure(&mut self, endpoint: SocketAddrV4) {
        self.command(Change::SetProxy(ProxyConfig {
            endpoint,
            auth: None,
        }))
        .await;
    }

    async fn configure_auth(&mut self, endpoint: SocketAddrV4, username: &str, password: &str) {
        self.command(Change::SetProxy(ProxyConfig {
            endpoint,
            auth: Some(ProxyAuth {
                username: username.to_string(),
                password: Zeroizing::new(password.to_string()),
            }),
        }))
        .await;
    }

    async fn state(&mut self, expected: State) {
        let actual = timeout(SECOND, self.states.recv())
            .await
            .expect("state callback deadline");
        assert_eq!(actual, Some(expected));
    }

    fn pause_reason(&self) -> PauseReason {
        match self.pause_reason.load(Ordering::Acquire) {
            1 => PauseReason::ProbeFailed,
            2 => PauseReason::DnsHijack,
            3 => PauseReason::ProxyAuth,
            _ => PauseReason::None,
        }
    }

    async fn send(&self, frame: &[u8]) {
        assert_eq!(self.nic.send(frame).await.unwrap(), frame.len());
    }

    async fn until<T>(&self, parse: impl Fn(&[u8]) -> Option<T>) -> T {
        timeout(SECOND, self.frames_until(parse))
            .await
            .expect("Ethernet response within 1 second")
    }

    async fn frames_until<T>(&self, parse: impl Fn(&[u8]) -> Option<T>) -> T {
        let mut buf = [0; 1600];
        loop {
            let size = self.nic.recv(&mut buf).await.unwrap();
            if let Some(result) = parse(&buf[..size]) {
                return result;
            }
        }
    }

    async fn tcp(&self, local_port: u16, remote: SocketAddrV4) -> Session {
        self.try_tcp(local_port, remote)
            .await
            .expect("SYN unexpectedly refused")
    }

    async fn try_tcp(&self, local_port: u16, remote: SocketAddrV4) -> Option<Session> {
        self.send(&tcp(guest(local_port), remote, TcpControl::Syn, false))
            .await;
        let server_seq = self
            .until(|frame| {
                let t = get_tcp(frame, local_port)?;
                if t.rst() {
                    return Some(None);
                }
                t.syn().then(|| Some(t.seq_number().0.wrapping_add(1)))
            })
            .await?;
        let session = Session {
            local_port,
            remote,
            seq: 1001,
            ack: server_seq,
        };
        session.send(self, &[]).await;
        Some(session)
    }

    async fn refuses(&self, port: u16) {
        self.send(&tcp(guest(port), BUSINESS, TcpControl::Syn, false))
            .await;
        self.until(|frame| {
            let t = get_tcp(frame, port)?;
            assert!(!t.syn(), "new TCP connection accepted while paused");
            t.rst().then_some(())
        })
        .await;
    }
}

struct Session {
    local_port: u16,
    remote: SocketAddrV4,
    seq: i32,
    ack: i32,
}

impl Session {
    async fn send(&self, h: &Harness, bytes: &[u8]) {
        let control = if bytes.is_empty() {
            TcpControl::None
        } else {
            TcpControl::Psh
        };
        h.send(&tcp_segment(
            guest(self.local_port),
            self.remote,
            control,
            self.seq,
            Some(self.ack),
            bytes,
        ))
        .await;
    }

    async fn write(&mut self, h: &Harness, bytes: &[u8]) {
        self.send(h, bytes).await;
        self.seq = self.seq.wrapping_add(bytes.len().try_into().unwrap());
    }

    async fn receive(&mut self, h: &Harness, len: usize) -> Vec<u8> {
        let mut out = Vec::new();
        while out.len() < len {
            let expected = self.ack;
            let data = h
                .until(|frame| {
                    let t = get_tcp(frame, self.local_port)?;
                    assert!(!t.rst(), "stream was reset during echo");
                    (t.seq_number().0 == expected && !t.payload().is_empty())
                        .then(|| t.payload().to_vec())
                })
                .await;
            self.ack = self.ack.wrapping_add(data.len().try_into().unwrap());
            self.send(h, &[]).await;
            out.extend(data);
        }
        out
    }
}

async fn resets(h: &Harness, flows: &[&Session], pending_port: Option<u16>) {
    timeout(SECOND, wait_for_resets(h, flows, pending_port))
        .await
        .expect("Ethernet resets within 1 second");
}

async fn wait_for_resets(h: &Harness, flows: &[&Session], pending_port: Option<u16>) {
    let acknowledgments =
        std::cell::RefCell::new(flows.iter().map(|flow| flow.ack).collect::<Vec<_>>());
    let seen = std::cell::Cell::new(0);
    h.frames_until(|frame| {
        for (index, flow) in flows.iter().enumerate() {
            let Some(tcp) = get_tcp(frame, flow.local_port) else {
                continue;
            };
            let expected = &mut acknowledgments.borrow_mut()[index];
            if tcp.rst() {
                assert_eq!(tcp.seq_number().0, *expected, "guest must accept the reset");
                seen.set(seen.get() | (1 << index));
            } else if tcp.seq_number().0 == *expected {
                // In-flight TCP data or FIN precedes the reset on the guest link.
                *expected = expected.wrapping_add(
                    i32::try_from(tcp.payload().len()).unwrap() + i32::from(tcp.fin()),
                );
            }
        }
        if let Some(tcp) = pending_port.and_then(|port| get_tcp(frame, port)) {
            assert!(!tcp.syn(), "proxy had not acknowledged CONNECT");
            if tcp.rst() {
                assert!(tcp.ack());
                assert_eq!(tcp.ack_number().0, 1001);
                seen.set(seen.get() | (1 << flows.len()));
            }
        }
        let all = (1 << (flows.len() + usize::from(pending_port.is_some()))) - 1;
        (seen.get() == all).then_some(())
    })
    .await;
}

fn ipv4(frame: &[u8], protocol: IpProtocol) -> Option<Ipv4Packet<&[u8]>> {
    let eth = EthernetFrame::new_checked(frame).ok()?;
    if eth.ethertype() != EthernetProtocol::Ipv4 {
        return None;
    }
    let ip = Ipv4Packet::new_checked(&frame[14..]).ok()?;
    (ip.dst_addr() == GUEST_IP && ip.next_header() == protocol).then_some(ip)
}

fn get_tcp(frame: &[u8], port: u16) -> Option<TcpPacket<&[u8]>> {
    let tcp = tcp_packet(frame)?;
    (tcp.dst_port() == port).then_some(tcp)
}

fn tcp_packet(frame: &[u8]) -> Option<TcpPacket<&[u8]>> {
    let ip = ipv4(frame, IpProtocol::Tcp)?;
    TcpPacket::new_checked(
        &frame[14 + usize::from(ip.header_len())..14 + usize::from(ip.total_len())],
    )
    .ok()
}

fn dns_wire(query: &[u8]) -> Vec<u8> {
    let mut bytes = u16::try_from(query.len()).unwrap().to_be_bytes().to_vec();
    bytes.extend(query);
    bytes
}

async fn active(h: &Harness, port: u16) -> Session {
    let mut session = h.tcp(port, BUSINESS).await;
    for _ in 0..5 {
        session.write(h, ECHO).await;
        assert_eq!(session.receive(h, ECHO.len()).await, ECHO);
    }
    session
}

async fn held_queries(h: &Harness, proxy: &mut Proxy, tcp_port: u16) -> Session {
    let mut held = QUERY.to_vec();
    held[..2].copy_from_slice(&HELD_ID);
    let mut tcp = h.tcp(tcp_port, GUEST_DNS).await;
    tcp.write(h, &dns_wire(&held)).await;
    h.send(&udp(guest(43000), GUEST_DNS, &held)).await;
    for _ in 0..2 {
        proxy
            .expect(|event| matches!(event, ProxyEvent::Dns(q) if *q == held))
            .await;
    }
    tcp
}

#[tokio::test]
async fn gateway_only_proxy_and_filters() {
    let mut proxy = Proxy::start().await;
    println!("CCH_TEST_PROXY {}", proxy.endpoint);
    let mut h = Harness::new().await;
    h.refuses(41000).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    let mut business = active(&h, 41001).await;
    proxy
        .expect(|event| matches!(event, ProxyEvent::Echo(bytes) if bytes == ECHO))
        .await;

    // UDP DNS to an arbitrary public IP must go to the gateway's fixed DNS via SOCKS5 TCP.
    let requested = SocketAddrV4::new(Ipv4Addr::new(9, 9, 9, 9), 53);
    h.send(&udp(guest(41100), requested, QUERY)).await;
    let answer = h
        .until(|frame| {
            let ip = ipv4(frame, IpProtocol::Udp)?;
            (ip.src_addr() == *requested.ip()).then(|| {
                UdpPacket::new_checked(ip.payload())
                    .unwrap()
                    .payload()
                    .to_vec()
            })
        })
        .await;
    let answer = Message::from_vec(&answer).unwrap();
    assert_eq!(answer.metadata.message_type, MessageType::Response);
    assert_eq!(answer.metadata.id, 0x0123);
    proxy
        .expect(|event| matches!(event, ProxyEvent::Dns(q) if q == QUERY))
        .await;

    let mut tcp_dns = h.tcp(41002, requested).await;
    tcp_dns.write(&h, &dns_wire(QUERY)).await;
    let response = tcp_dns.receive(&h, QUERY.len() + 2).await;
    assert_eq!(
        Message::from_vec(&response[2..]).unwrap().metadata.id,
        0x0123
    );
    proxy
        .expect(|event| matches!(event, ProxyEvent::Dns(q) if q == QUERY))
        .await;

    let tcp_canary = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let udp_canary = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let v6_canary = UdpSocket::bind("[::1]:0").await.unwrap();
    let local_tcp = tcp_canary.local_addr().unwrap().port();
    let local_udp = udp_canary.local_addr().unwrap().port();
    let reserved = [
        SocketAddrV4::new(Ipv4Addr::LOCALHOST, local_tcp),
        SocketAddrV4::new(Ipv4Addr::new(192, 168, 11, 12), 38471),
        SocketAddrV4::new(Ipv4Addr::new(100, 64, 1, 2), 38471),
        SocketAddrV4::new(Ipv4Addr::new(169, 254, 169, 254), 38471),
        SocketAddrV4::new(Ipv4Addr::new(198, 51, 100, 1), 38471),
    ];
    // Clear positive control records before verifying the negative cases.
    while proxy.events.try_recv().is_ok() {}
    for (i, dst) in reserved.into_iter().enumerate() {
        h.send(&tcp(guest(41200 + i as u16), dst, TcpControl::Syn, false))
            .await;
        h.until(|frame| {
            let ip = ipv4(frame, IpProtocol::Icmp)?;
            let icmp = Icmpv4Packet::new_checked(ip.payload()).unwrap();
            (icmp.msg_code() == 13).then_some(())
        })
        .await;
    }
    for dst in [
        SocketAddrV4::new(*BUSINESS.ip(), 443),
        SocketAddrV4::new(Ipv4Addr::LOCALHOST, local_udp),
        SocketAddrV4::new(Ipv4Addr::new(192, 168, 11, 12), 53),
        SocketAddrV4::new(GW_IP, 123),
    ] {
        h.send(&udp(guest(41401), dst, b"cchouse-s1-forbidden-udp"))
            .await;
        h.until(|frame| {
            let ip = ipv4(frame, IpProtocol::Icmp)?;
            let icmp = Icmpv4Packet::new_checked(ip.payload()).unwrap();
            (icmp.msg_code() == 3).then_some(())
        })
        .await;
    }
    h.send(&loopback_ipv6(v6_canary.local_addr().unwrap().port()))
        .await;
    let observed = tokio::select! {
        _ = tcp_canary.accept() => "TCP direct",
        _ = udp_canary.readable() => "UDP direct",
        _ = v6_canary.readable() => "IPv6 direct",
        _ = sleep(Duration::from_millis(100)) => "no direct canary traffic",
    };
    assert_eq!(observed, "no direct canary traffic");
    proxy.assert_only_probes();
    let outage = Instant::now();
    proxy.health.blackhole.store(true, Ordering::SeqCst);
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    business.write(&h, b"waiting during outage").await;
    proxy
        .expect(
            |event| matches!(event, ProxyEvent::Echo(bytes) if bytes == b"waiting during outage"),
        )
        .await;
    resets(&h, &[&business, &tcp_dns], None).await;
    h.state(State::PausedDisconnected).await;
    h.refuses(41404).await;
    assert!(outage.elapsed() < SECOND);
    business.write(&h, b"post-outage").await;
    h.send(&udp(guest(41405), requested, QUERY)).await;
    sleep(Duration::from_millis(30)).await;
    while let Ok(event) = proxy.events.try_recv() {
        assert!(
            matches!(
                event,
                ProxyEvent::Connected(DNS | BACKUP_DNS | THIRD_DNS | DNS_443 | BACKUP_DNS_443)
                    | ProxyEvent::Closed(BUSINESS | DNS)
                    | ProxyEvent::BlackholedProbeClosed(_)
                    | ProxyEvent::Probe(_)
            ),
            "unexpected traffic during the outage: {event:?}"
        );
    }
    println!(
        "SOCKS positive controls: 5 TCP echoes, UDP and TCP DNS over CONNECT; blocked traffic: {observed}; outage revoked both guest flows"
    );
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

fn loopback_ipv6(port: u16) -> crate::link::Frame {
    let bytes = b"cchouse-s1-forbidden-v6";
    ethernet(GW_MAC, EthernetProtocol::Ipv6, 48 + bytes.len(), |buffer| {
        buffer[0] = 0x60;
        buffer[4..6].copy_from_slice(&(8 + u16::try_from(bytes.len()).unwrap()).to_be_bytes());
        buffer[6] = 17;
        buffer[7] = 64;
        buffer[8..24]
            .copy_from_slice(&std::net::Ipv6Addr::new(0x2001, 0xdb8, 0, 0, 0, 0, 0, 2).octets());
        buffer[39] = 1;
        buffer[40..42].copy_from_slice(&41402u16.to_be_bytes());
        buffer[42..44].copy_from_slice(&port.to_be_bytes());
        buffer[44..46].copy_from_slice(&(8 + u16::try_from(bytes.len()).unwrap()).to_be_bytes());
        buffer[48..].copy_from_slice(bytes);
        // IPv6 UDP checksum includes the pseudo-header. Carry-fold all 16-bit words.
        let mut sum = 17 + 8 + u32::try_from(bytes.len()).unwrap();
        for part in [&buffer[8..40], &buffer[40..]] {
            for word in part.chunks(2) {
                sum += u32::from(u16::from_be_bytes([word[0], *word.get(1).unwrap_or(&0)]));
            }
        }
        while sum > 0xffff {
            sum = (sum & 0xffff) + (sum >> 16);
        }
        let checksum = !(sum as u16);
        buffer[46..48].copy_from_slice(&checksum.to_be_bytes());
    })
}

async fn udp_dns_round_trip(h: &Harness, port: u16, query: &[u8]) -> Message {
    udp_dns_round_trip_with_timeout(h, port, query, SECOND).await
}

async fn udp_dns_round_trip_with_timeout(
    h: &Harness,
    port: u16,
    query: &[u8],
    budget: Duration,
) -> Message {
    h.send(&udp(guest(port), GUEST_DNS, query)).await;
    timeout(
        budget,
        h.frames_until(|frame| {
            let ip = ipv4(frame, IpProtocol::Udp)?;
            let packet = UdpPacket::new_checked(ip.payload()).ok()?;
            if packet.dst_port() != port {
                return None;
            }
            let answer = Message::from_vec(packet.payload()).unwrap();
            assert_eq!(answer.metadata.message_type, MessageType::Response);
            assert_eq!(answer.metadata.id.to_be_bytes(), query[..2]);
            assert_eq!(
                answer.metadata.response_code,
                hickory_proto::op::ResponseCode::NoError
            );
            Some(answer)
        }),
    )
    .await
    .expect("guest received a DNS reply before the deadline")
}

#[tokio::test]
async fn gateway_dns_cache_hits_expires_and_is_discarded_on_reconfiguration() {
    use hickory_proto::{
        op::{OpCode, Query},
        rr::{Name, RecordType},
    };

    fn query(id: u16) -> Vec<u8> {
        let mut q = Message::new(id, MessageType::Query, OpCode::Query);
        q.add_query(Query::query(
            Name::from_ascii("cache.invalid.").unwrap(),
            RecordType::A,
        ));
        q.to_vec().unwrap()
    }

    let mut first = Proxy::start().await;
    let mut second = Proxy::start().await;
    let mut h = Harness::new().await;
    h.configure(first.endpoint).await;
    h.state(State::Connected).await;

    let cold = query(10);
    udp_dns_round_trip(&h, 43301, &cold).await;
    first
        .expect(|event| *event == ProxyEvent::Dns(cold.clone()))
        .await;
    udp_dns_round_trip(&h, 43302, &query(11)).await;
    first.assert_only_probes();

    sleep(Duration::from_millis(1100)).await;
    let expired = query(12);
    udp_dns_round_trip(&h, 43303, &expired).await;
    first
        .expect(|event| *event == ProxyEvent::Dns(expired.clone()))
        .await;

    h.configure(second.endpoint).await;
    h.state(State::PausedDisconnected).await;
    h.state(State::Connected).await;
    let changed = query(13);
    udp_dns_round_trip(&h, 43304, &changed).await;
    second
        .expect(|event| *event == ProxyEvent::Dns(changed.clone()))
        .await;

    h.command(Change::Pause).await;
    h.state(State::PausedDisconnected).await;
    h.configure(second.endpoint).await;
    h.state(State::Connected).await;
    let resumed = query(14);
    udp_dns_round_trip(&h, 43305, &resumed).await;
    second
        .expect(|event| *event == ProxyEvent::Dns(resumed.clone()))
        .await;
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn gateway_reuses_dns_for_udp_and_tcp_reopens_and_revokes_idle_sockets() {
    let mut proxy = Proxy::start().await;
    let mut h = Harness::new().await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    udp_dns_round_trip(&h, 43101, QUERY).await;
    proxy
        .expect(|event| *event == ProxyEvent::GuestDnsOpened)
        .await;

    let mut dns = h.tcp(43102, GUEST_DNS).await;
    let mut second = QUERY.to_vec();
    second[..2].copy_from_slice(&[9, 33]);
    dns.write(&h, &dns_wire(&second)).await;
    let reply = dns.receive(&h, QUERY.len() + 2).await;
    let answer = Message::from_vec(&reply[2..]).unwrap();
    assert_eq!(answer.metadata.id, 0x0921);
    assert_eq!(
        answer.metadata.response_code,
        hickory_proto::op::ResponseCode::NoError
    );
    let mut exchanged = false;
    while let Ok(event) = proxy.events.try_recv() {
        assert_ne!(
            event,
            ProxyEvent::GuestDnsOpened,
            "DNS/TCP failed to reuse the UDP query's upstream"
        );
        exchanged |= event == ProxyEvent::Dns(second.clone());
    }
    assert!(exchanged);

    let mut closing = QUERY.to_vec();
    closing[..2].copy_from_slice(&CLOSE_AFTER_REPLY_ID);
    udp_dns_round_trip(&h, 43103, &closing).await;
    proxy
        .expect(|event| *event == ProxyEvent::Closed(DNS))
        .await;
    udp_dns_round_trip(&h, 43104, QUERY).await;
    proxy
        .expect(|event| *event == ProxyEvent::GuestDnsOpened)
        .await;

    let mut replacement = Proxy::start().await;
    let start = Instant::now();
    h.configure(replacement.endpoint).await;
    proxy
        .expect(|event| *event == ProxyEvent::Closed(DNS))
        .await;
    assert!(
        start.elapsed() < SECOND,
        "old idle DNS pool survived switch"
    );
    h.state(State::PausedDisconnected).await;
    h.state(State::Connected).await;

    for (port, change, next) in [
        (43105, Change::Pause, Some(replacement.endpoint)),
        (43106, Change::Stop, None),
    ] {
        udp_dns_round_trip(&h, port, QUERY).await;
        replacement
            .expect(|event| *event == ProxyEvent::GuestDnsOpened)
            .await;
        let start = Instant::now();
        h.command(change).await;
        replacement
            .expect(|event| *event == ProxyEvent::Closed(DNS))
            .await;
        assert!(
            start.elapsed() < SECOND,
            "idle DNS pool survived pause or stop"
        );
        h.state(State::PausedDisconnected).await;
        if let Some(endpoint) = next {
            h.configure(endpoint).await;
            h.state(State::Connected).await;
        }
    }
    h.task.await.unwrap().unwrap();
    println!(
        "guest UDP and TCP DNS shared one SOCKS5 lane; closed upstream reopened, idle lanes revoked at switch/pause/stop"
    );
}

#[tokio::test]
async fn server_closed_burst_does_not_exhaust_tcp_slots() {
    let proxy = Proxy::start().await;
    let mut h = Harness::new().await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;

    let start = Instant::now();
    let mut refused = Vec::new();
    for (number, port) in (1..=150).zip(44000..44150) {
        if let Some(session) = h.try_tcp(port, CLOSE_AFTER_REQUEST).await {
            finish_server_close(&h, session).await;
        } else {
            refused.push(number);
        }
    }
    assert!(start.elapsed() < Duration::from_secs(10));
    assert!(refused.is_empty(), "SYNs reset in burst: {refused:?}");

    // Reopen the first four-tuple before its original TIME-WAIT would expire.
    let reopened = h.tcp(44000, CLOSE_AFTER_REQUEST).await;
    finish_server_close(&h, reopened).await;
    assert!(start.elapsed() < Duration::from_secs(10));
    println!(
        "150 server-first closes and first four-tuple reuse in {:?}",
        start.elapsed()
    );

    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

async fn finish_server_close(h: &Harness, mut session: Session) {
    session.write(h, b"x").await;
    h.until(|frame| {
        let t = get_tcp(frame, session.local_port)?;
        assert!(!t.rst(), "upstream should close with FIN");
        t.fin().then(|| assert_eq!(t.seq_number().0, session.ack))
    })
    .await;
    session.ack = session.ack.wrapping_add(1);
    // Acknowledge the gateway's FIN and send our FIN in the same segment.
    h.send(&tcp_segment(
        guest(session.local_port),
        session.remote,
        TcpControl::Fin,
        session.seq,
        Some(session.ack),
        &[],
    ))
    .await;
    h.until(|frame| {
        let t = get_tcp(frame, session.local_port)?;
        assert!(!t.rst(), "gateway should ACK the guest FIN");
        (t.ack() && t.ack_number().0 == session.seq.wrapping_add(1)).then_some(())
    })
    .await;
}

#[tokio::test]
async fn pause_and_stop_flush_all_128_active_tcp_resets_before_replying() {
    for (case, change) in [("pause", Change::Pause), ("stop", Change::Stop)] {
        let (hold, blocked) = watch::channel(false);
        let proxy = Proxy::start().await;
        let mut h = Harness::with_sink(Some(fixture_timing()), Some(blocked), &TEST_DIALS).await;
        h.configure(proxy.endpoint).await;
        h.state(State::Connected).await;

        let mut expected = HashMap::new();
        for port in 45000..45128 {
            let mut session = h.tcp(port, BUSINESS).await;
            session.write(&h, ECHO).await;
            assert_eq!(session.receive(&h, ECHO.len()).await, ECHO);
            expected.insert(port, session.ack);
        }
        assert!(h.try_tcp(45128, BUSINESS).await.is_none(), "active limit");

        hold.send_replace(true);
        let start = Instant::now();
        let mut reply = h.submit(change);
        assert!(
            timeout(Duration::from_millis(10), &mut reply)
                .await
                .is_err(),
            "{case} replied while the guest link was blocked"
        );
        hold.send_replace(false);
        assert!(timeout(SECOND, reply).await.unwrap().unwrap(), "{case}");
        let elapsed = start.elapsed();
        assert!(elapsed < SECOND, "{case} took {elapsed:?}");

        // Read the datagrams already in the guest socket at the command ACK,
        // without yielding to the gateway or relying on Tokio readiness.
        let guest = StdDatagram::from(h.nic.as_fd().try_clone_to_owned().unwrap());
        let mut buf = [0; 1600];
        while !expected.is_empty() {
            let size = guest.recv(&mut buf).unwrap_or_else(|error| {
                panic!(
                    "{case} replied with {} guest RSTs missing: {error}",
                    expected.len()
                )
            });
            if let Some(tcp) = tcp_packet(&buf[..size]).filter(|t| t.rst()) {
                let port = tcp.dst_port();
                let seq = expected.remove(&port).expect("unexpected reset port");
                assert_eq!(
                    tcp.seq_number().0,
                    seq,
                    "guest must accept the reset on {port}"
                );
            }
        }
        println!("{case}: all 128 guest RSTs delivered at command ACK in {elapsed:?}");
        h.state(State::PausedDisconnected).await;
        if case == "pause" {
            h.command(Change::Stop).await;
        }
        h.task.await.unwrap().unwrap();
    }
}

#[tokio::test]
async fn gateway_revokes_live_tcp_and_both_dns_transports() {
    for case in ["pause", "replacement", "shutdown", "probe-blackhole"] {
        let mut proxy = Proxy::start().await;
        let mut h = Harness::new().await;
        h.configure(proxy.endpoint).await;
        h.state(State::Connected).await;
        let mut business = active(&h, 42001).await;
        let dns = held_queries(&h, &mut proxy, 42002).await;
        let pending_port = 42004;
        h.send(&tcp(guest(pending_port), PENDING, TcpControl::Syn, false))
            .await;
        proxy
            .expect(|event| *event == ProxyEvent::Connected(PENDING))
            .await;
        let replacement = Proxy::start().await;
        let start = Instant::now();
        let command = match case {
            "pause" => Some(h.submit(Change::Pause)),
            "replacement" => Some(h.submit(Change::SetProxy(ProxyConfig {
                endpoint: replacement.endpoint,
                auth: None,
            }))),
            "shutdown" => Some(h.submit(Change::Stop)),
            _ => {
                proxy.health.blackhole.store(true, Ordering::SeqCst);
                // Old data path remains open when only the health path blackholes.
                business.write(&h, ECHO).await;
                assert_eq!(business.receive(&h, ECHO.len()).await, ECHO);
                None
            }
        };
        resets(&h, &[&business, &dns], Some(pending_port)).await;
        let reset_time = start.elapsed();
        h.state(State::PausedDisconnected).await;
        if let Some(command) = command {
            assert!(timeout(SECOND, command).await.unwrap().unwrap(), "{case}");
        }
        let (tcp_closed, dns_closed, pending_closed) = (
            std::cell::Cell::new(false),
            std::cell::Cell::new(0),
            std::cell::Cell::new(false),
        );
        proxy
            .expect(|event| {
                match event {
                    ProxyEvent::Closed(BUSINESS) => tcp_closed.set(true),
                    ProxyEvent::Closed(DNS) => dns_closed.set(dns_closed.get() + 1),
                    ProxyEvent::Closed(PENDING) => pending_closed.set(true),
                    _ => {}
                }
                tcp_closed.get() && dns_closed.get() == 2 && pending_closed.get()
            })
            .await;
        let settled = start.elapsed();
        assert!(settled < SECOND, "{case} took {settled:?}");
        println!(
            "{case}: guest TCP, pending SYN and DNS RST at {reset_time:?}; state callback and four host sockets closed by {settled:?}"
        );

        match case {
            "replacement" => {
                h.state(State::Connected).await;
                let _ = active(&h, 42003).await;
            }
            "shutdown" => {
                h.task.await.unwrap().unwrap();
                continue;
            }
            _ => {
                let refused = Instant::now();
                h.refuses(42003).await;
                println!("{case}: fresh SYN rejected in {:?}", refused.elapsed());
                business.write(&h, b"post-pause").await;
                sleep(Duration::from_millis(30)).await;
                proxy.assert_only_probes();
            }
        }
        h.command(Change::Stop).await;
        h.task.await.unwrap().unwrap();
    }
}

#[tokio::test]
async fn production_gateway_revokes_within_one_second_of_confirmation() {
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(3, Ordering::SeqCst);
    let mut h = Harness::with_timing(None).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    proxy.wait_for_replies(2).await;
    let mut business = active(&h, 42201).await;
    let dns = held_queries(&h, &mut proxy, 42202).await;
    // The health socket remains open without a reply, FIN or RST. Leave the old
    // sockets usable so their eventual closure requires an active revocation.
    proxy.health.blackhole.store(true, Ordering::SeqCst);
    let fault = Instant::now();
    business.write(&h, ECHO).await;
    assert_eq!(business.receive(&h, ECHO.len()).await, ECHO);

    let wait = Duration::from_secs(34);
    let (detected, reset, host_closed) = timeout(wait, async {
        let flows = [&business, &dns];
        let (reset, host) = tokio::join!(
            async {
                wait_for_resets(&h, &flows, None).await;
                Instant::now()
            },
            async {
                let mut probes_closed = 0;
                let mut last_probe_closed = None;
                let mut tcp_closed = false;
                let mut dns_closed = 0;
                loop {
                    match proxy.events.recv().await.unwrap() {
                        ProxyEvent::BlackholedProbeClosed(at) => {
                            probes_closed += 1;
                            last_probe_closed = Some(at);
                        }
                        ProxyEvent::Closed(BUSINESS) => tcp_closed = true,
                        ProxyEvent::Closed(DNS | BACKUP_DNS) => dns_closed += 1,
                        _ => {}
                    }
                    if let Some(at) = last_probe_closed
                        .filter(|_| probes_closed == 4 && tcp_closed && dns_closed >= 2)
                    {
                        break (at, Instant::now());
                    }
                }
            }
        );
        (host.0, reset, host.1)
    })
    .await
    .expect("production watchdog never closed the guest and upstream sockets");
    h.state(State::PausedDisconnected).await;
    let revoked = reset.max(host_closed);
    let elapsed = revoked - fault;
    println!(
        "production: fault to health socket close {:?}; observed health close to full revocation {:?}; fault to guest resets and host TCP/DNS closed {elapsed:?}",
        detected - fault,
        revoked - detected,
    );
    assert!(
        detected - fault <= Duration::from_secs(20),
        "confirmation took {:?}",
        detected - fault
    );
    assert!(
        revoked - detected <= SECOND,
        "production revocation took {:?}",
        revoked - detected
    );
    h.refuses(42204).await;

    proxy.health.blackhole.store(false, Ordering::SeqCst);
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    let _ = active(&h, 42205).await;
    udp_dns_round_trip(&h, 42206, QUERY).await;
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn cold_backup_has_its_own_budget_and_recovers_a_slow_single_flow() {
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(3, Ordering::SeqCst);
    proxy.health.alternate_delay_ms.store(50, Ordering::SeqCst);
    let mut timing = fixture_timing();
    timing.connect = Duration::from_millis(650);
    timing.cold_limit += timing.stall;
    let mut h = Harness::with_timing(Some(timing)).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    sleep(Duration::from_millis(30)).await;

    while proxy.events.try_recv().is_ok() {}
    proxy.health.blocked.store(1, Ordering::SeqCst);
    proxy.health.handshake_delay_ms.store(370, Ordering::SeqCst);
    proxy.health.delay_ms.store(50, Ordering::SeqCst);
    let mut business = active(&h, 42211).await;
    proxy.health.expire_health.send_modify(|n| *n += 1);
    sleep(Duration::from_millis(40)).await;
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    business.write(&h, ECHO).await;
    proxy
        .expect(|event| matches!(event, ProxyEvent::Probe(BACKUP_DNS)))
        .await;
    assert!(
        timeout(Duration::from_millis(220), h.states.recv())
            .await
            .is_err()
    );
    proxy.health.hold_business.store(false, Ordering::SeqCst);
    business.write(&h, ECHO).await;
    assert_eq!(business.receive(&h, ECHO.len()).await, ECHO);
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn failed_rst_flush_keeps_later_arming_closed() {
    let (hold, blocked) = watch::channel(false);
    let mut proxy = Proxy::start().await;
    let mut h = Harness::with_sink(Some(fixture_timing()), Some(blocked), &TEST_DIALS).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    let session = active(&h, 42217).await;
    hold.send_replace(true);
    let began = Instant::now();
    let switched = h.submit(Change::SetProxy(ProxyConfig {
        endpoint: proxy.endpoint,
        auth: None,
    }));
    assert!(!timeout(SECOND, switched).await.unwrap().unwrap());
    h.state(State::FlushFailed).await;
    proxy
        .expect(|event| *event == ProxyEvent::Closed(BUSINESS))
        .await;
    assert!(began.elapsed() < SECOND);
    hold.send_replace(false);
    resets(&h, &[&session], None).await;
    let mut replacement = Proxy::start().await;
    let retried = h.submit(Change::SetProxy(ProxyConfig {
        endpoint: replacement.endpoint,
        auth: None,
    }));
    assert!(!timeout(SECOND, retried).await.unwrap().unwrap());
    assert!(
        !timeout(SECOND, h.submit(Change::Pause))
            .await
            .unwrap()
            .unwrap()
    );
    h.refuses(42218).await;
    assert!(
        timeout(Duration::from_millis(200), replacement.events.recv())
            .await
            .is_err()
    );
    assert!(
        h.states.try_recv().is_err(),
        "terminal state must not be re-announced"
    );
    assert!(
        !timeout(SECOND, h.submit(Change::Stop))
            .await
            .unwrap()
            .unwrap()
    );
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn failed_admission_flush_reports_terminal_state_while_already_paused() {
    let (hold, blocked) = watch::channel(false);
    let mut proxy = Proxy::start().await;
    proxy.health.blackhole.store(true, Ordering::SeqCst);
    let mut h = Harness::with_sink(Some(fixture_timing()), Some(blocked), &TEST_DIALS).await;
    h.configure(proxy.endpoint).await;
    proxy
        .expect(|event| *event == ProxyEvent::Connected(DNS))
        .await;

    hold.send_replace(true);
    h.send(&arp(ArpOperation::Request, GUEST_IP, GW_IP)).await;
    h.state(State::FlushFailed).await;
    assert!(!h.submit(Change::Stop).await.unwrap());
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn gateway_reports_first_probe_timeout_and_accepts_reconfiguration() {
    let mut proxy = Proxy::start().await;
    proxy.health.blackhole.store(true, Ordering::SeqCst);
    let mut h = Harness::new().await;
    h.configure(proxy.endpoint).await;
    proxy
        .expect(|event| *event == ProxyEvent::Connected(DNS))
        .await;

    // The test proxy holds the first DNS response until the gateway times out.
    // Harness::new has already consumed the initial paused state.
    h.state(State::PausedDisconnected).await;
    h.refuses(42104).await;
    proxy.health.blackhole.store(false, Ordering::SeqCst);
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn gateway_revokes_on_supervisor_pause_after_proxy_exit() {
    let mut child = tokio::process::Command::new("python3")
        .arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fake-socks.py"))
        .stdout(std::process::Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    let stdout = child.stdout.take().unwrap();
    let mut line = String::new();
    timeout(
        SECOND,
        tokio::io::AsyncBufReadExt::read_line(&mut tokio::io::BufReader::new(stdout), &mut line),
    )
    .await
    .unwrap()
    .unwrap();
    let mut h = Harness::new().await;
    h.configure(line.trim().parse().unwrap()).await;
    h.state(State::Connected).await;
    let business = active(&h, 42101).await;
    let dns = h.tcp(42102, GUEST_DNS).await;
    let start = Instant::now();
    child.start_kill().unwrap();
    assert!(!child.wait().await.unwrap().success());
    // The host supervisor observes the process exit and explicitly pauses this gateway.
    h.command(Change::Pause).await;
    resets(&h, &[&business, &dns], None).await;
    h.state(State::PausedDisconnected).await;
    h.refuses(42103).await;
    assert!(start.elapsed() < SECOND);
    println!(
        "SIGKILL: active TCP and idle guest DNS/TCP reset, paused state delivered and fresh SYN rejected by {:?}",
        start.elapsed()
    );
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn idle_and_successful_business_do_not_generate_heartbeats() {
    let proxy = Proxy::start().await;
    let mut h = Harness::new().await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    let admitted = proxy.health.replies.load(Ordering::SeqCst);
    sleep(Duration::from_millis(450)).await;
    assert_eq!(
        proxy.health.replies.load(Ordering::SeqCst),
        admitted,
        "idle gateway sent a probe"
    );
    let mut session = active(&h, 42401).await;
    session.write(&h, ECHO).await;
    assert_eq!(session.receive(&h, ECHO.len()).await, ECHO);
    udp_dns_round_trip(&h, 42402, QUERY).await;
    sleep(Duration::from_millis(450)).await;
    assert_eq!(
        proxy.health.replies.load(Ordering::SeqCst),
        admitted,
        "a completed request left a waiting probe"
    );
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn admission_and_heartbeats_use_the_same_verified_target() {
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(2, Ordering::SeqCst);
    let mut h = Harness::new().await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    proxy
        .expect(|event| matches!(event, ProxyEvent::Probe(BACKUP_DNS)))
        .await;
    while proxy.events.try_recv().is_ok() {}
    let mut session = active(&h, 42403).await;
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    session.write(&h, ECHO).await;
    proxy
        .expect(|event| matches!(event, ProxyEvent::Probe(BACKUP_DNS)))
        .await;
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn admission_seeds_the_first_guest_dns_query_on_a_slow_port_443_route() {
    let mut query = Message::from_vec(QUERY).unwrap();
    query.queries[0].set_name(hickory_proto::rr::Name::from_ascii("cache.invalid.").unwrap());
    let query = query.to_vec().unwrap();
    for silent in [false, true] {
        let mut proxy = Proxy::start().await;
        proxy.health.allowed.store(0b11000, Ordering::SeqCst);
        proxy
            .health
            .handshake_delay_ms
            .store(2200, Ordering::SeqCst);
        if silent {
            proxy.health.silent_connect.store(0b00111, Ordering::SeqCst);
        } else {
            proxy.health.reset_connect.store(1, Ordering::SeqCst);
        }
        let mut h = Harness::with_timing(None).await;
        h.configure(proxy.endpoint).await;
        assert_eq!(
            timeout(Duration::from_secs(16), h.states.recv())
                .await
                .unwrap(),
            Some(State::Connected)
        );
        while proxy.events.try_recv().is_ok() {}

        assert_eq!(
            udp_dns_round_trip_with_timeout(&h, 43117, &query, Duration::from_secs(8))
                .await
                .answers
                .len(),
            1
        );
        let mut targets = Vec::new();
        while let Ok(event) = proxy.events.try_recv() {
            if let ProxyEvent::Connected(target) = event {
                targets.push(target);
            }
        }
        assert!(
            matches!(targets.as_slice(), [DNS_443 | BACKUP_DNS_443]),
            "{targets:?}"
        );
        h.command(Change::Stop).await;
        h.task.await.unwrap().unwrap();
    }
}

#[tokio::test]
async fn unseeded_dns_pool_keeps_time_for_slow_port_443_after_port_53_failures() {
    use crate::{activity::Activity, dns::Pool};

    for silent in [false, true] {
        let mut proxy = Proxy::start().await;
        proxy.health.allowed.store(0b11000, Ordering::SeqCst);
        proxy
            .health
            .handshake_delay_ms
            .store(2200, Ordering::SeqCst);
        if silent {
            proxy.health.silent_connect.store(0b00111, Ordering::SeqCst);
        } else {
            proxy.health.reset_connect.store(1, Ordering::SeqCst);
        }
        let config = ProxyConfig {
            endpoint: proxy.endpoint,
            auth: None,
        };
        let activity = Activity::new(Arc::new(tokio::sync::Notify::new()), PRODUCTION.stall);
        let pool = Pool::default();
        pool.allow_all_for_test();
        let DnsReply::Reply(response) = timeout(
            Duration::from_secs(8),
            pool.udp(&config, QUERY, 1500, &activity),
        )
        .await
        .unwrap()
        else {
            panic!("expected DNS reply from verified pool");
        };
        let answer = Message::from_vec(&response).unwrap();
        assert_eq!(
            answer.metadata.response_code,
            hickory_proto::op::ResponseCode::NoError
        );
        let mut targets = Vec::new();
        while let Ok(event) = proxy.events.try_recv() {
            if let ProxyEvent::Connected(target) = event {
                targets.push(target);
            }
        }
        assert_eq!(targets, [DNS, BACKUP_DNS, THIRD_DNS, DNS_443]);
    }
}

#[tokio::test]
async fn port_443_only_gateway_keeps_warm_and_cold_health_and_reuses_guest_dns() {
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(0b11000, Ordering::SeqCst);
    proxy.health.reset_connect.store(1, Ordering::SeqCst);
    let mut h = Harness::new().await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    // Connected only guarantees the first resolver. Wait for both before collecting probes.
    proxy.wait_for_replies(2).await;
    let mut admitted = Vec::new();
    while let Ok(event) = proxy.events.try_recv() {
        if let ProxyEvent::Probe(target) = event {
            admitted.push(target);
        }
    }
    admitted.sort();
    assert_eq!(admitted, [BACKUP_DNS_443, DNS_443]);

    let mut udp_query = Message::from_vec(QUERY).unwrap();
    udp_query.queries[0].set_name(hickory_proto::rr::Name::from_ascii("cache.invalid.").unwrap());
    let udp_query = udp_query.to_vec().unwrap();
    assert_eq!(
        udp_dns_round_trip(&h, 43111, &udp_query)
            .await
            .answers
            .len(),
        1
    );
    proxy
        .expect(|event| *event == ProxyEvent::GuestDnsOpened)
        .await;
    let mut dns = h.tcp(43112, GUEST_DNS).await;
    let mut closing = Message::from_vec(QUERY).unwrap();
    closing.metadata.id = u16::from_be_bytes(CLOSE_AFTER_REPLY_ID);
    closing.queries[0].set_name(hickory_proto::rr::Name::from_ascii("tcp.invalid.").unwrap());
    let closing = closing.to_vec().unwrap();
    dns.write(&h, &dns_wire(&closing)).await;
    let reply = dns.receive(&h, closing.len() + 2).await;
    assert_eq!(
        usize::from(u16::from_be_bytes([reply[0], reply[1]])),
        reply.len() - 2
    );
    let answer = Message::from_vec(&reply[2..]).unwrap();
    assert_eq!(answer.answers.len(), 1);
    assert_eq!(answer.metadata.id.to_be_bytes(), CLOSE_AFTER_REPLY_ID);
    assert_eq!(
        answer.metadata.response_code,
        hickory_proto::op::ResponseCode::NoError
    );
    let closed_resolver = loop {
        match timeout(SECOND, proxy.events.recv()).await.unwrap().unwrap() {
            ProxyEvent::Closed(target @ (DNS_443 | BACKUP_DNS_443)) => break target,
            ProxyEvent::GuestDnsOpened => panic!("TCP DNS should reuse the UDP lane"),
            _ => {}
        }
    };

    udp_dns_round_trip(&h, 43113, QUERY).await;
    assert_eq!(
        proxy.events.try_recv().unwrap(),
        ProxyEvent::Connected(closed_resolver)
    );
    proxy
        .expect(|event| *event == ProxyEvent::GuestDnsOpened)
        .await;

    let mut business = active(&h, 43114).await;
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    proxy.health.record_dials.store(true, Ordering::SeqCst);
    business.write(&h, ECHO).await;
    loop {
        match timeout(SECOND, proxy.events.recv()).await.unwrap().unwrap() {
            ProxyEvent::Probe(DNS_443 | BACKUP_DNS_443) => break,
            ProxyEvent::ColdDial(..) => panic!("the warm paths should respond without a cold dial"),
            _ => {}
        }
    }
    proxy.health.expire_health.send_modify(|n| *n += 1);
    proxy
        .expect(|event| matches!(event, ProxyEvent::ColdDial(DNS_443 | BACKUP_DNS_443, _)))
        .await;
    proxy
        .expect(|event| matches!(event, ProxyEvent::Probe(DNS_443 | BACKUP_DNS_443)))
        .await;
    assert!(h.states.try_recv().is_err());
    proxy.health.hold_business.store(false, Ordering::SeqCst);
    business.write(&h, ECHO).await;
    assert_eq!(business.receive(&h, ECHO.len()).await, ECHO);
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn port_443_admission_survives_silent_port_53_and_revokes_a_full_blackhole() {
    let mut proxy = Proxy::start().await;
    proxy.health.silent_connect.store(0b00111, Ordering::SeqCst);
    proxy.health.allowed.store(0b11000, Ordering::SeqCst);
    let mut h = Harness::with_timing(None).await;
    let admission = Instant::now();
    h.configure(proxy.endpoint).await;
    assert_eq!(
        timeout(Duration::from_secs(16), h.states.recv())
            .await
            .unwrap(),
        Some(State::Connected)
    );
    // Connected only guarantees the first resolver. Wait for both before counting them.
    proxy.wait_for_replies(2).await;
    let mut probes = Vec::new();
    while let Ok(event) = proxy.events.try_recv() {
        if let ProxyEvent::Probe(target) = event {
            probes.push(target);
        }
    }
    probes.sort();
    assert_eq!(probes, [BACKUP_DNS_443, DNS_443]);

    let mut business = active(&h, 43115).await;
    proxy
        .expect(|event| *event == ProxyEvent::Connected(BUSINESS))
        .await;
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    proxy.health.blackhole.store(true, Ordering::SeqCst);
    let fault = Instant::now();
    business.write(&h, ECHO).await;
    assert_eq!(
        timeout(Duration::from_secs(20), h.states.recv())
            .await
            .unwrap(),
        Some(State::PausedDisconnected)
    );
    timeout(SECOND, wait_for_resets(&h, &[&business], None))
        .await
        .expect("guest received a reset after the proxy blackhole");
    let elapsed = fault.elapsed();
    assert!(
        elapsed <= Duration::from_secs(20),
        "revocation took {elapsed:?}"
    );
    h.refuses(43116).await;
    let mut cold = timeout(SECOND, async {
        let mut cold = Vec::new();
        while let Some(event) = proxy.events.recv().await {
            match event {
                ProxyEvent::Connected(target) => cold.push(target),
                ProxyEvent::Closed(BUSINESS) => return cold,
                _ => {}
            }
        }
        panic!("proxy did not observe closure of the business socket");
    })
    .await
    .expect("host business socket closed");
    cold.sort();
    assert_eq!(cold, [BACKUP_DNS_443, DNS_443]);
    println!(
        "silent port 53: admitted in {:?}, guest reset in {elapsed:?}",
        fault - admission
    );
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn five_accounts_share_cold_backup_rate_without_losing_their_io_budget() {
    static DIALS: DialLimiter = DialLimiter::new(Duration::from_millis(500));
    let mut accounts = JoinSet::new();
    let barrier = Arc::new(tokio::sync::Barrier::new(5));
    let mut timing = fixture_timing();
    timing.cold_limit = Duration::from_secs(6);
    for index in 0..5 {
        let barrier = Arc::clone(&barrier);
        accounts.spawn(async move {
            let mut proxy = Proxy::start().await;
            proxy.health.allowed.store(3, Ordering::SeqCst);
            proxy.health.alternate_delay_ms.store(80, Ordering::SeqCst);
            let mut h = Harness::with_sink(Some(timing), None, &DIALS).await;
            h.configure(proxy.endpoint).await;
            h.state(State::Connected).await;
            proxy.wait_for_replies(2).await;
            sleep(Duration::from_millis(30)).await;

            while proxy.events.try_recv().is_ok() {}
            let mut flow = active(&h, 42500 + index).await;
            proxy.health.expire_health.send_modify(|n| *n += 1);
            sleep(Duration::from_millis(40)).await;
            proxy.health.hold_business.store(true, Ordering::SeqCst);
            proxy.health.blocked.store(1, Ordering::SeqCst);
            proxy.health.record_dials.store(true, Ordering::SeqCst);
            barrier.wait().await;
            flow.write(&h, ECHO).await;
            let issued = timeout(Duration::from_secs(6), async {
                let mut issued = None;
                loop {
                    match proxy.events.recv().await.unwrap() {
                        ProxyEvent::ColdDial(BACKUP_DNS, at) => issued = Some(at),
                        ProxyEvent::Probe(BACKUP_DNS) => return issued.expect("backup was dialed"),
                        _ => {}
                    }
                }
            })
            .await
            .unwrap();
            assert!(
                timeout(Duration::from_millis(240), h.states.recv())
                    .await
                    .is_err()
            );
            h.command(Change::Stop).await;
            h.task.await.unwrap().unwrap();
            issued
        });
    }
    let mut issued = Vec::new();
    while let Some(joined) = accounts.join_next().await {
        issued.push(joined.unwrap());
    }
    issued.sort_unstable();
    for window in issued.windows(3) {
        assert!(
            window[2] - window[0] >= Duration::from_millis(970),
            "three cold backups within one second"
        );
    }
}

async fn start_fixture_xray(endpoint: SocketAddrV4) -> (SocketAddrV4, tokio::process::Child) {
    let binary =
        std::env::var_os("CCH_TEST_XRAY").expect("point CCH_TEST_XRAY at the pinned Xray binary");
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let SocketAddr::V4(inbound) = listener.local_addr().unwrap() else {
        unreachable!()
    };
    drop(listener);
    let config = format!(
        r#"{{"log":{{"loglevel":"none"}},"inbounds":[{{"listen":"127.0.0.1","port":{},
        "protocol":"socks","settings":{{"auth":"noauth"}}}}],
        "outbounds":[{{"protocol":"socks","settings":{{"servers":[{{"address":"127.0.0.1","port":{}}}]}}}}]}}"#,
        inbound.port(),
        endpoint.port(),
    );
    let mut child = tokio::process::Command::new(binary)
        .args(["run", "-c", "stdin:"])
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    child
        .stdin
        .take()
        .unwrap()
        .write_all(config.as_bytes())
        .await
        .unwrap();
    timeout(SECOND, async {
        while TcpStream::connect(inbound).await.is_err() {
            assert!(
                child.try_wait().unwrap().is_none(),
                "Xray exited before listening"
            );
            sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("Xray did not listen");
    (inbound, child)
}

#[tokio::test]
#[ignore = "requires the pinned Xray binary in CCH_TEST_XRAY"]
async fn xray_cold_fallback_survives_slow_proxy_path() {
    // The local Xray processes and its SOCKS hops are real. The endpoint and
    // injected handshake/response delay are controlled fixtures, not a WAN.
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(3, Ordering::SeqCst);
    proxy.health.alternate_delay_ms.store(80, Ordering::SeqCst);
    let (hop, _first) = start_fixture_xray(proxy.endpoint).await;
    let (inbound, _second) = start_fixture_xray(hop).await;

    let mut h = Harness::with_timing(None).await;
    h.configure(inbound).await;
    h.state(State::Connected).await;
    // Connected needs only the fast path; the delayed backup is admitted later.
    proxy.wait_for_replies(2).await;

    while proxy.events.try_recv().is_ok() {}
    let mut flow = active(&h, 42511).await;
    proxy.health.expire_health.send_modify(|n| *n += 1);
    // Let both Xray hops forward the idle half-close before the next request.
    sleep(Duration::from_secs(3)).await;
    // Sample right before the fault so only the cold backup can raise the count.
    let admitted = proxy.health.replies.load(Ordering::SeqCst);
    assert_eq!(admitted, 2, "both admission replies precede the fault");
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    proxy.health.blocked.store(1, Ordering::SeqCst);
    // Xray's local CONNECT can succeed while the remote handshake is pending.
    proxy
        .health
        .handshake_delay_ms
        .store(8500, Ordering::SeqCst);
    proxy.health.delay_ms.store(1875, Ordering::SeqCst);
    let began = Instant::now();
    flow.write(&h, ECHO).await;

    timeout(Duration::from_secs(20), async {
        loop {
            tokio::select! {
                state = h.states.recv() => panic!("healthy slow Xray backup caused {state:?}"),
                () = sleep(Duration::from_millis(100)) => {
                    if proxy.health.replies.load(Ordering::SeqCst) > admitted {
                        break;
                    }
                }
            }
        }
    })
    .await
    .expect("Xray cold backup completed its handshake and DNS query");
    let elapsed = began.elapsed();
    assert!(elapsed > Duration::from_secs(10) && elapsed <= Duration::from_secs(20));
    println!("healthy Xray cold wake succeeded in {elapsed:?}");
    proxy.health.hold_business.store(false, Ordering::SeqCst);
    flow.write(&h, ECHO).await;
    assert_eq!(flow.receive(&h, ECHO.len()).await, ECHO);
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn real_business_progress_during_a_failed_confirmation_keeps_the_account_open() {
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(3, Ordering::SeqCst);
    proxy.health.alternate_delay_ms.store(50, Ordering::SeqCst);
    let mut h = Harness::new().await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    proxy.wait_for_replies(2).await;
    let mut flow = active(&h, 42512).await;
    while proxy.events.try_recv().is_ok() {}
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    proxy.health.blocked.store(3, Ordering::SeqCst);
    flow.write(&h, ECHO).await;
    proxy
        .expect(|event| matches!(event, ProxyEvent::Probe(BACKUP_DNS)))
        .await;
    proxy.health.hold_business.store(false, Ordering::SeqCst);
    flow.write(&h, ECHO).await;
    assert_eq!(flow.receive(&h, ECHO.len()).await, ECHO);
    proxy
        .expect(|event| matches!(event, ProxyEvent::BlackholedProbeClosed(_)))
        .await;
    assert!(
        timeout(Duration::from_millis(100), h.states.recv())
            .await
            .is_err()
    );
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn production_cold_wake_confirms_within_twenty_seconds_of_first_request() {
    let proxy = Proxy::start().await;
    proxy.health.allowed.store(3, Ordering::SeqCst);
    let mut h = Harness::with_timing(None).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    proxy.wait_for_replies(2).await;
    let mut flow = active(&h, 42513).await;
    proxy.health.expire_health.send_modify(|n| *n += 1);
    sleep(Duration::from_millis(100)).await;
    sleep(Duration::from_millis(100)).await;
    let admitted = proxy.health.replies.load(Ordering::SeqCst);
    assert_eq!(admitted, 2);

    proxy.health.hold_business.store(true, Ordering::SeqCst);
    proxy.health.blackhole.store(true, Ordering::SeqCst);
    let began = Instant::now();
    flow.write(&h, ECHO).await;
    let state = timeout(Duration::from_secs(21), h.states.recv()).await;
    assert_eq!(
        state.ok().flatten(),
        Some(State::PausedDisconnected),
        "cold confirmation exceeded 20 seconds"
    );
    assert!(
        began.elapsed() <= Duration::from_secs(20),
        "cold confirmation took {:?}",
        began.elapsed()
    );
    resets(&h, &[&flow], None).await;
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn production_warm_request_falls_back_to_cold_dial_within_twenty_seconds() {
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(3, Ordering::SeqCst);
    let mut h = Harness::with_timing(None).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    let mut flow = active(&h, 42515).await;
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    let began = Instant::now();
    flow.write(&h, ECHO).await;
    proxy
        .expect(|event| matches!(event, ProxyEvent::Echo(bytes) if bytes == ECHO))
        .await;
    // Both health sockets were warm when the business request started, then closed.
    sleep(Duration::from_millis(100)).await;
    proxy.health.blackhole.store(true, Ordering::SeqCst);
    proxy.health.record_dials.store(true, Ordering::SeqCst);
    proxy.health.expire_health.send_modify(|n| *n += 1);

    let paused = tokio::time::timeout_at(began + Duration::from_secs(20), h.states.recv()).await;
    assert_eq!(paused.ok().flatten(), Some(State::PausedDisconnected));
    println!(
        "warm request fell back to cold dial and paused in {:?} after both sockets closed",
        began.elapsed()
    );
    let mut saw_cold_dial = false;
    while let Ok(event) = proxy.events.try_recv() {
        if matches!(event, ProxyEvent::ColdDial(..)) {
            saw_cold_dial = true;
        }
    }
    assert!(
        saw_cold_dial,
        "expected cold dial fallback after warm sockets closed"
    );
    resets(&h, &[&flow], None).await;
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn warm_rtt_jump_keeps_a_healthy_connection_without_cold_dialing() {
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(3, Ordering::SeqCst);
    proxy.health.alternate_delay_ms.store(30, Ordering::SeqCst);
    let mut h = Harness::new().await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    proxy.wait_for_replies(2).await;
    let mut flow = active(&h, 42514).await;
    let admitted = proxy.health.replies.load(Ordering::SeqCst);
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    flow.write(&h, ECHO).await;
    timeout(Duration::from_secs(3), async {
        while proxy.health.replies.load(Ordering::SeqCst) < admitted + 6 {
            sleep(Duration::from_millis(15)).await;
        }
    })
    .await
    .expect("at least three fast warm rounds");
    proxy.health.delay_ms.store(180, Ordering::SeqCst);
    proxy.health.blocked.store(2, Ordering::SeqCst);
    proxy.health.record_dials.store(true, Ordering::SeqCst);
    let before_jump = proxy.health.replies.load(Ordering::SeqCst);
    assert!(
        timeout(Duration::from_millis(925), h.states.recv())
            .await
            .is_err()
    );
    assert!(
        proxy.health.replies.load(Ordering::SeqCst) >= before_jump + 2,
        "slow warm queries did not recover"
    );
    while let Ok(event) = proxy.events.try_recv() {
        assert!(
            !matches!(event, ProxyEvent::ColdDial(..)),
            "warm RTT jump triggered a cold dial"
        );
    }
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn warm_sockets_retired_during_business_fall_back_to_cold_dial() {
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(3, Ordering::SeqCst);
    let mut h = Harness::new().await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;

    let mut flow = active(&h, 42601).await;
    while proxy.events.try_recv().is_ok() {}
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    flow.write(&h, ECHO).await;
    proxy
        .expect(|event| matches!(event, ProxyEvent::Echo(bytes) if bytes == ECHO))
        .await;

    // Public resolvers / proxies retire idle TCP connections during active sessions.
    // A subsequent pause in business replies must fall back to cold dial instead of
    // sending zero probes and revoking.
    proxy.health.record_dials.store(true, Ordering::SeqCst);
    proxy.health.expire_health.send_modify(|n| *n += 1);
    proxy
        .expect(|event| matches!(event, ProxyEvent::ColdDial(..)))
        .await;
    proxy
        .expect(|event| matches!(event, ProxyEvent::Probe(_)))
        .await;
    assert!(
        timeout(Duration::from_millis(600), h.states.recv())
            .await
            .is_err(),
        "healthy proxy falsely revoked after warm socket idle retirement"
    );

    proxy.health.hold_business.store(false, Ordering::SeqCst);
    flow.write(&h, ECHO).await;
    assert_eq!(flow.receive(&h, ECHO.len()).await, ECHO);
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn warm_timeout_spike_recovers_via_cold_dial() {
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(3, Ordering::SeqCst);
    let mut h = Harness::new().await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;

    let mut flow = active(&h, 42602).await;
    while proxy.events.try_recv().is_ok() {}
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    proxy.health.skip_probes.store(2, Ordering::SeqCst);
    proxy.health.record_dials.store(true, Ordering::SeqCst);
    flow.write(&h, ECHO).await;

    proxy
        .expect(|event| matches!(event, ProxyEvent::ColdDial(..)))
        .await;
    proxy
        .expect(|event| matches!(event, ProxyEvent::Probe(_)))
        .await;
    assert!(
        timeout(Duration::from_millis(600), h.states.recv())
            .await
            .is_err(),
        "transient warm probe stall falsely revoked despite healthy cold dial"
    );

    proxy.health.hold_business.store(false, Ordering::SeqCst);
    flow.write(&h, ECHO).await;
    assert_eq!(flow.receive(&h, ECHO.len()).await, ECHO);
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn single_expired_dns_tracker_in_blackhole_still_revokes_within_twenty_seconds() {
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(3, Ordering::SeqCst);
    let mut h = Harness::with_timing(None).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    while proxy.events.try_recv().is_ok() {}

    let mut held = QUERY.to_vec();
    held[..2].copy_from_slice(&HELD_ID);
    proxy.health.blackhole.store(true, Ordering::SeqCst);
    let began = Instant::now();
    h.send(&udp(guest(43603), GUEST_DNS, &held)).await;
    proxy
        .expect(|event| matches!(event, ProxyEvent::Dns(q) if *q == held))
        .await;

    let state = timeout(Duration::from_secs(21), h.states.recv()).await;
    assert_eq!(
        state.ok().flatten(),
        Some(State::PausedDisconnected),
        "blackholed single DNS tracker did not revoke within 20s"
    );
    assert!(
        began.elapsed() <= Duration::from_secs(20),
        "confirmation + revocation took {:?}",
        began.elapsed()
    );
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn cold_rescue_by_early_business_reply_still_detects_following_blackhole_within_twenty_seconds()
 {
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(3, Ordering::SeqCst);
    let mut h = Harness::with_timing(None).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    let mut flow = active(&h, 42604).await;
    while proxy.events.try_recv().is_ok() {}

    // Expire warm sockets so the next unanswered write starts a cold confirmation round.
    proxy.health.expire_health.send_modify(|n| *n += 1);
    sleep(Duration::from_millis(100)).await;

    proxy.health.blackhole.store(true, Ordering::SeqCst);
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    flow.write(&h, ECHO).await;
    proxy
        .expect(|event| matches!(event, ProxyEvent::Echo(bytes) if bytes == ECHO))
        .await;

    // An early business reply rescues the in-flight cold round.
    sleep(Duration::from_millis(100)).await;
    proxy.health.hold_business.store(false, Ordering::SeqCst);
    flow.write(&h, ECHO).await;
    assert_eq!(flow.receive(&h, ECHO.len()).await, ECHO);

    // Immediately issue a new unanswered write into the blackholed proxy.
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    let next_request = Instant::now();
    flow.write(&h, ECHO).await;
    proxy
        .expect(|event| matches!(event, ProxyEvent::Echo(bytes) if bytes == ECHO))
        .await;

    let state = timeout(Duration::from_secs(21), h.states.recv()).await;
    assert_eq!(
        state.ok().flatten(),
        Some(State::PausedDisconnected),
        "following blackholed request took {:?} (exceeded 20s)",
        next_request.elapsed()
    );
    assert!(
        next_request.elapsed() <= Duration::from_secs(20),
        "following blackholed request took {:?}",
        next_request.elapsed()
    );
    resets(&h, &[&flow], None).await;
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

fn scaled_production(divisor: u32) -> Timing {
    Timing {
        connect: PRODUCTION.connect / divisor,
        cold_query: PRODUCTION.cold_query / divisor,
        cold_limit: PRODUCTION.cold_limit / divisor,
        stall: PRODUCTION.stall / divisor,
        warm_head_start: PRODUCTION.warm_head_start / divisor,
        warm_query: PRODUCTION.warm_query / divisor,
        recheck: PRODUCTION.recheck / divisor,
    }
}

#[tokio::test]
async fn high_rtt_silently_dropped_warm_sockets_recover_via_cold_dial_without_false_revoke() {
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(3, Ordering::SeqCst);
    let timing = scaled_production(10);
    let mut h = Harness::with_timing(Some(timing)).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    // Connected only guarantees the first resolver. Wait for both before counting them.
    proxy.wait_for_replies(2).await;
    let admitted = proxy.health.replies.load(Ordering::SeqCst);
    assert_eq!(admitted, 2);

    let mut flow = active(&h, 42610).await;
    while proxy.events.try_recv().is_ok() {}

    // Simulate a 2.2s RTT chain (at 1/10 scale) where both warm sockets were
    // silently dropped (no FIN/RST) and a fresh cold dial takes 13.8s total
    // (11.5s handshake + 2.3s DNS query).
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    proxy.health.skip_probes.store(2, Ordering::SeqCst);
    proxy
        .health
        .handshake_delay_ms
        .store(1150, Ordering::SeqCst);
    proxy.health.delay_ms.store(230, Ordering::SeqCst);
    proxy.health.record_dials.store(true, Ordering::SeqCst);

    let began = Instant::now();
    flow.write(&h, ECHO).await;

    timeout(timing.cold_limit + Duration::from_millis(300), async {
        loop {
            tokio::select! {
                state = h.states.recv() => {
                    panic!(
                        "healthy high-RTT cold fallback falsely revoked at {:?}: {state:?}",
                        began.elapsed()
                    );
                }
                () = sleep(Duration::from_millis(20)) => {
                    if h.health_stats.snapshot().total_rounds > 0 {
                        break;
                    }
                }
            }
        }
    })
    .await
    .expect("high-RTT cold fallback did not recover within cold_limit");

    assert!(
        began.elapsed() <= timing.cold_limit + Duration::from_millis(50),
        "recovery exceeded cold_limit: {:?}",
        began.elapsed()
    );
    assert_eq!(
        h.health_stats.snapshot().samples[0].winner,
        crate::health::ConfirmWinner::Cold as u8
    );
    assert!(
        h.states.try_recv().is_err(),
        "unexpected state change after cold recovery"
    );

    proxy.health.hold_business.store(false, Ordering::SeqCst);
    flow.write(&h, ECHO).await;
    assert_eq!(flow.receive(&h, ECHO.len()).await, ECHO);
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn high_rtt_round_two_after_dead_warm_sibling_preserves_cold_budget() {
    use crate::health::ConfirmWinner;

    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(3, Ordering::SeqCst);
    // The first resolver to answer becomes the primary. Hold the other one back.
    proxy.health.target_delay_ms[1].store(300, Ordering::SeqCst);
    let timing = scaled_production(10);
    let mut h = Harness::with_timing(Some(timing)).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    // Connected only guarantees the first resolver. Wait for both before counting them.
    proxy.wait_for_replies(2).await;
    proxy.health.target_delay_ms[1].store(0, Ordering::SeqCst);
    let admitted = proxy.health.replies.load(Ordering::SeqCst);
    assert_eq!(admitted, 2);

    let mut flow = active(&h, 42611).await;
    while proxy.events.try_recv().is_ok() {}

    // Round 1: primary warm socket replies at 2.1s RTT (210ms scaled) while
    // the backup warm socket is silently dropped.
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    proxy.health.blocked.store(2, Ordering::SeqCst);
    proxy.health.delay_ms.store(210, Ordering::SeqCst);
    proxy.health.record_dials.store(true, Ordering::SeqCst);
    flow.write(&h, ECHO).await;

    timeout(Duration::from_secs(1), async {
        while h.health_stats.snapshot().total_rounds < 1 {
            sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("round 1 primary warm reply");
    assert_eq!(
        h.health_stats.snapshot().samples[0].winner,
        ConfirmWinner::Warm as u8
    );

    // Before round 2, the remaining primary warm socket is also silently
    // dropped and cold fallback takes 13.2s real-time (1320ms scaled).
    proxy.health.blocked.store(0, Ordering::SeqCst);
    proxy.health.skip_probes.store(1, Ordering::SeqCst);
    proxy
        .health
        .handshake_delay_ms
        .store(1100, Ordering::SeqCst);
    proxy.health.delay_ms.store(220, Ordering::SeqCst);

    let round2_wait = Instant::now();
    timeout(timing.cold_limit + Duration::from_millis(500), async {
        loop {
            tokio::select! {
                state = h.states.recv() => {
                    panic!(
                        "round 2 after dead warm sibling falsely revoked at {:?}: {state:?}",
                        round2_wait.elapsed()
                    );
                }
                () = sleep(Duration::from_millis(20)) => {
                    if h.health_stats.snapshot().total_rounds >= 2 {
                        break;
                    }
                }
            }
        }
    })
    .await
    .expect("round 2 cold fallback did not recover");
    assert_eq!(
        h.health_stats.snapshot().samples[1].winner,
        ConfirmWinner::Cold as u8
    );

    proxy.health.hold_business.store(false, Ordering::SeqCst);
    flow.write(&h, ECHO).await;
    assert_eq!(flow.receive(&h, ECHO.len()).await, ECHO);
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn high_rtt_normal_turn_and_healthy_warm_probe_avoid_premature_probes_and_cold_dials() {
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(3, Ordering::SeqCst);
    let timing = scaled_production(10);
    let mut h = Harness::with_timing(Some(timing)).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    proxy.wait_for_replies(2).await;
    let admitted = proxy.health.replies.load(Ordering::SeqCst);
    while proxy.events.try_recv().is_ok() {}

    // 1. Idle period (4.0s scaled): 0 probes and 0 cold dials.
    proxy.health.record_dials.store(true, Ordering::SeqCst);
    sleep(Duration::from_millis(400)).await;
    assert_eq!(
        proxy.health.replies.load(Ordering::SeqCst),
        admitted,
        "idle gateway sent a probe"
    );
    while let Ok(event) = proxy.events.try_recv() {
        assert!(
            !matches!(event, ProxyEvent::Probe(_) | ProxyEvent::ColdDial(..)),
            "unexpected idle probe/dial: {event:?}"
        );
    }

    // 2. Normal 2.2s RTT business turn (220ms scaled): finishes before stall
    // without triggering any warm probe or cold dial.
    let mut flow = active(&h, 42612).await;
    while proxy.events.try_recv().is_ok() {}
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    flow.write(&h, ECHO).await;
    sleep(Duration::from_millis(220)).await;
    proxy.health.hold_business.store(false, Ordering::SeqCst);
    flow.write(&h, ECHO).await;
    assert_eq!(flow.receive(&h, ECHO.len()).await, ECHO);
    while let Ok(event) = proxy.events.try_recv() {
        assert!(
            !matches!(event, ProxyEvent::Probe(_) | ProxyEvent::ColdDial(..)),
            "normal 2.2s turn triggered premature probe/dial: {event:?}"
        );
    }

    // 3. Stalled business turn with healthy 2.1s RTT warm sockets (210ms scaled):
    // warm probes confirm health with 0 cold dials.
    proxy.health.delay_ms.store(210, Ordering::SeqCst);
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    flow.write(&h, ECHO).await;
    timeout(Duration::from_secs(1), async {
        while proxy.health.replies.load(Ordering::SeqCst) < admitted + 2 {
            sleep(Duration::from_millis(15)).await;
        }
    })
    .await
    .expect("healthy high-RTT warm probes replied");
    assert!(
        h.states.try_recv().is_err(),
        "healthy warm probes caused state change"
    );
    while let Ok(event) = proxy.events.try_recv() {
        assert!(
            !matches!(event, ProxyEvent::ColdDial(..)),
            "healthy warm reply triggered unnecessary cold dial: {event:?}"
        );
    }

    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn high_rtt_warm_jitter_spike_recovers_on_warm_socket_during_cold_hedge() {
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(3, Ordering::SeqCst);
    let timing = scaled_production(10);
    let mut h = Harness::with_timing(Some(timing)).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    proxy.wait_for_replies(2).await;
    let admitted = proxy.health.replies.load(Ordering::SeqCst);

    let mut flow = active(&h, 42613).await;
    while proxy.events.try_recv().is_ok() {}

    // Warm probe suffers a 3.5s jitter spike (350ms scaled: past warm_head_start
    // 250ms, within warm_query 500ms) while cold dial takes 11s (1100ms scaled).
    // The warm socket stays alive during cold hedging, wins at 350ms, and is
    // preserved so the following round replies with 0 cold dials.
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    proxy.health.delay_ms.store(350, Ordering::SeqCst);
    proxy
        .health
        .handshake_delay_ms
        .store(1100, Ordering::SeqCst);
    proxy.health.record_dials.store(true, Ordering::SeqCst);

    let began = Instant::now();
    flow.write(&h, ECHO).await;

    timeout(Duration::from_secs(1), async {
        while proxy.health.replies.load(Ordering::SeqCst) < admitted + 1 {
            sleep(Duration::from_millis(15)).await;
        }
    })
    .await
    .expect("jittered warm probe succeeded during hedge");
    assert!(
        began.elapsed() < Duration::from_millis(900),
        "warm probe should win well before the 1.1s cold dial: {:?}",
        began.elapsed()
    );
    assert!(
        h.states.try_recv().is_err(),
        "warm jitter spike caused unexpected state change"
    );

    // Drop delay back to steady 1.8s RTT (180ms scaled) and verify the preserved
    // warm socket handles the next round with 0 cold dials.
    proxy.health.delay_ms.store(180, Ordering::SeqCst);
    sleep(Duration::from_millis(20)).await;
    while proxy.events.try_recv().is_ok() {}
    let after_spike = proxy.health.replies.load(Ordering::SeqCst);
    timeout(Duration::from_secs(1), async {
        while proxy.health.replies.load(Ordering::SeqCst) < after_spike + 1 {
            sleep(Duration::from_millis(15)).await;
        }
    })
    .await
    .expect("preserved warm socket handled next round");
    while let Ok(event) = proxy.events.try_recv() {
        assert!(
            !matches!(event, ProxyEvent::ColdDial(..)),
            "preserved warm socket should not need a cold dial: {event:?}"
        );
    }

    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn fast_failing_socks_connect_revokes_even_with_open_warm_sockets() {
    let proxy = Proxy::start().await;
    proxy.health.allowed.store(3, Ordering::SeqCst);
    // Use PRODUCTION timing (stall = 2.5s) to prove <500ms fast failures
    // are detected without waiting for a 2.5s live flow stall.
    let mut h = Harness::with_timing(Some(PRODUCTION)).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    proxy.wait_for_replies(2).await;
    assert_eq!(proxy.health.replies.load(Ordering::SeqCst), 2);

    // Keep existing warm sockets open and responsive, while rejecting all new
    // SOCKS5 CONNECT attempts (business and cold DNS dials) immediately.
    proxy.health.refuse_business.store(true, Ordering::SeqCst);
    proxy.health.allowed.store(0, Ordering::SeqCst);

    let began = Instant::now();
    for port in 43100..43103 {
        assert!(
            h.try_tcp(port, BUSINESS).await.is_none(),
            "refused SOCKS5 connect should reset guest SYN on port {port}"
        );
    }

    let state = timeout(Duration::from_secs(2), h.states.recv()).await;
    assert_eq!(
        state.ok().flatten(),
        Some(State::PausedDisconnected),
        "consecutive <500ms SOCKS5 connect failures must revoke even with open warm sockets"
    );
    assert!(
        began.elapsed() < Duration::from_secs(2),
        "fast-fail revocation took too long: {:?}",
        began.elapsed()
    );
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn fast_zero_byte_eof_after_connect_revokes_even_with_open_warm_sockets() {
    let proxy = Proxy::start().await;
    proxy.health.allowed.store(3, Ordering::SeqCst);
    let mut h = Harness::with_timing(Some(PRODUCTION)).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    proxy.wait_for_replies(2).await;
    assert_eq!(proxy.health.replies.load(Ordering::SeqCst), 2);

    // Simulate Xray accepting local SOCKS5 CONNECT then immediately closing with
    // zero upstream bytes (e.g. outer TLS/REALITY handshake failure) while old
    // warm health sockets stay open and new cold dials fail.
    proxy.health.allowed.store(0, Ordering::SeqCst);

    let began = Instant::now();
    for port in 43110..43113 {
        let session = h.tcp(port, CLOSE_AFTER_REQUEST).await;
        finish_server_close(&h, session).await;
    }

    let state = timeout(Duration::from_secs(2), h.states.recv()).await;
    assert_eq!(
        state.ok().flatten(),
        Some(State::PausedDisconnected),
        "consecutive <500ms zero-byte EOFs must revoke even with open warm sockets"
    );
    assert!(
        began.elapsed() < Duration::from_secs(2),
        "zero-byte EOF fast-fail revocation took too long: {:?}",
        began.elapsed()
    );
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn fast_dns_exchange_failures_revoke_even_with_open_warm_sockets() {
    let proxy = Proxy::start().await;
    proxy.health.allowed.store(3, Ordering::SeqCst);
    let mut h = Harness::with_timing(Some(PRODUCTION)).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    proxy.wait_for_replies(2).await;
    assert_eq!(proxy.health.replies.load(Ordering::SeqCst), 2);

    // Keep warm health sockets open, reject all new guest DNS & cold health dials.
    proxy.health.allowed.store(0, Ordering::SeqCst);

    let began = Instant::now();
    for (idx, port) in (43120..43123).enumerate() {
        let mut query = QUERY.to_vec();
        query[0] = 0x55;
        query[1] = idx as u8;
        h.send(&udp(guest(port), GUEST_DNS, &query)).await;
        let reply = timeout(
            SECOND,
            h.frames_until(|frame| {
                let ip = ipv4(frame, IpProtocol::Udp)?;
                let packet = UdpPacket::new_checked(ip.payload()).ok()?;
                if packet.dst_port() != port {
                    return None;
                }
                let answer = Message::from_vec(packet.payload()).unwrap();
                assert_eq!(answer.metadata.message_type, MessageType::Response);
                assert_eq!(answer.metadata.id.to_be_bytes(), query[..2]);
                Some(answer)
            }),
        )
        .await
        .expect("guest received ServFail DNS reply");
        assert_eq!(
            reply.metadata.response_code,
            hickory_proto::op::ResponseCode::ServFail
        );
    }

    let state = timeout(Duration::from_secs(2), h.states.recv()).await;
    assert_eq!(
        state.ok().flatten(),
        Some(State::PausedDisconnected),
        "consecutive fast DNS exchange failures must revoke even with open warm sockets"
    );
    assert!(
        began.elapsed() < Duration::from_secs(2),
        "DNS fast-fail revocation took too long: {:?}",
        began.elapsed()
    );
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn isolated_fast_failures_do_not_false_disconnect_healthy_proxy() {
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(3, Ordering::SeqCst);
    let mut h = Harness::new().await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    while proxy.events.try_recv().is_ok() {}
    proxy.health.record_dials.store(true, Ordering::SeqCst);

    // Two isolated zero-byte closes (< threshold) must not trigger any cold dial.
    for port in 43130..43132 {
        let session = h.tcp(port, CLOSE_AFTER_REQUEST).await;
        finish_server_close(&h, session).await;
    }
    sleep(Duration::from_millis(120)).await;
    while let Ok(event) = proxy.events.try_recv() {
        assert!(
            !matches!(event, ProxyEvent::ColdDial(..)),
            "two isolated fast failures should not trigger a cold dial: {event:?}"
        );
    }

    // A third consecutive zero-byte close triggers cold confirmation, which succeeds
    // on a healthy proxy without disconnecting or looping while idle.
    let session = h.tcp(43132, CLOSE_AFTER_REQUEST).await;
    finish_server_close(&h, session).await;
    proxy
        .expect(|event| matches!(event, ProxyEvent::ColdDial(..)))
        .await;
    assert!(
        timeout(Duration::from_millis(300), h.states.recv())
            .await
            .is_err(),
        "healthy proxy must not false-disconnect on isolated host fast failures"
    );

    // Once idle after healthy confirmation, zero further cold dials occur.
    while proxy.events.try_recv().is_ok() {}
    sleep(Duration::from_millis(350)).await;
    while let Ok(event) = proxy.events.try_recv() {
        assert!(
            !matches!(event, ProxyEvent::ColdDial(..) | ProxyEvent::Probe(_)),
            "confirmed healthy proxy must stay silent while idle: {event:?}"
        );
    }

    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn post_idle_cold_path_respects_stall_window_without_immediate_dial() {
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(3, Ordering::SeqCst);
    let mut timing = fixture_timing();
    timing.stall = Duration::from_millis(250);
    let mut h = Harness::with_timing(Some(timing)).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;

    let mut flow = active(&h, 43140).await;
    // Retire all warm sockets while idle (!has_warm).
    proxy.health.expire_health.send_modify(|n| *n += 1);
    sleep(Duration::from_millis(80)).await;
    while proxy.events.try_recv().is_ok() {}
    proxy.health.record_dials.store(true, Ordering::SeqCst);

    // Normal post-idle request stays pending for 80ms (< stall 250ms) then replies -> 0 cold dials.
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    flow.write(&h, ECHO).await;
    proxy
        .expect(|event| matches!(event, ProxyEvent::Echo(bytes) if bytes == ECHO))
        .await;
    sleep(Duration::from_millis(80)).await;
    proxy.health.hold_business.store(false, Ordering::SeqCst);
    flow.write(&h, ECHO).await;
    assert_eq!(flow.receive(&h, ECHO.len()).await, ECHO);
    while let Ok(event) = proxy.events.try_recv() {
        assert!(
            !matches!(event, ProxyEvent::ColdDial(..)),
            "post-idle fast business reply must not trigger immediate cold dial: {event:?}"
        );
    }

    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn clean_close_sends_fin_while_revocation_sends_rst() {
    let mut proxy = Proxy::start().await;
    proxy.health.record_peer_close.store(true, Ordering::SeqCst);
    let mut h = Harness::new().await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;

    // Part 1a: Ordinary bidirectional FIN/FIN close delivers buffered tail bytes and EOF (FIN).
    let mut clean = h.tcp(43150, CLEAN_CLOSE_TAIL).await;
    clean.write(&h, b"q").await;
    let mut reply: Vec<u8> = Vec::new();
    let mut saw_fin = false;
    timeout(SECOND, async {
        while !saw_fin || reply.len() < 2 {
            let expected = clean.ack;
            let (payload, fin) = h
                .until(|frame| {
                    let t = get_tcp(frame, clean.local_port)?;
                    assert!(!t.rst(), "clean upstream half-close must not RST guest");
                    if t.seq_number().0 == expected && (!t.payload().is_empty() || t.fin()) {
                        Some((t.payload().to_vec(), t.fin()))
                    } else {
                        None
                    }
                })
                .await;
            reply.extend(&payload);
            clean.ack = clean
                .ack
                .wrapping_add((payload.len() + usize::from(fin)).try_into().unwrap());
            clean.send(&h, &[]).await;
            if fin {
                saw_fin = true;
            }
        }
    })
    .await
    .expect("upstream reply and FIN");
    assert_eq!(reply, b"ok");
    let tail = b"final-tail-bytes";
    clean.write(&h, tail).await;
    h.send(&tcp_segment(
        guest(clean.local_port),
        clean.remote,
        TcpControl::Fin,
        clean.seq,
        Some(clean.ack),
        &[],
    ))
    .await;
    let close_event = timeout(SECOND, async {
        while let Some(event) = proxy.events.recv().await {
            if matches!(event, ProxyEvent::PeerClose { dst, .. } if dst == CLEAN_CLOSE_TAIL) {
                return event;
            }
        }
        panic!("proxy event channel closed");
    })
    .await
    .expect("clean close peer event");
    assert!(
        matches!(
            close_event,
            ProxyEvent::PeerClose {
                dst: CLEAN_CLOSE_TAIL,
                tail: ref received_tail,
                reset: false,
                ..
            } if received_tail.as_slice() == tail
        ),
        "ordinary TCP teardown must deliver tail bytes and FIN, not RST; got {close_event:?}"
    );

    // Part 1b: Ordinary flow teardown while the upstream proxy socket is still ESTABLISHED
    // (e.g. guest resets a single flow without gateway revocation) must clear SO_LINGER(0)
    // and send FIN to the local proxy instead of RST (`connection reset by peer`).
    let single = active(&h, 43153).await;
    while proxy.events.try_recv().is_ok() {}
    h.send(&tcp_segment(
        guest(single.local_port),
        single.remote,
        TcpControl::Rst,
        single.seq,
        Some(single.ack),
        &[],
    ))
    .await;
    let single_close = timeout(SECOND, async {
        while let Some(event) = proxy.events.recv().await {
            if matches!(event, ProxyEvent::PeerClose { dst, .. } if dst == BUSINESS) {
                return event;
            }
        }
        panic!("proxy event channel closed");
    })
    .await
    .expect("ordinary flow close peer event");
    assert!(
        matches!(
            single_close,
            ProxyEvent::PeerClose {
                dst: BUSINESS,
                ref tail,
                reset: false,
                ..
            } if tail.is_empty()
        ),
        "ordinary non-revoked flow close must send FIN (EOF) to local proxy, not RST; got {single_close:?}"
    );

    // Part 2: Revocation must keep SO_LINGER(0) and send instant RST to both
    // active TCP flows and idle pooled DNS sockets.
    let business = active(&h, 43151).await;
    let mut q = QUERY.to_vec();
    q[..2].copy_from_slice(&[0x44, 0x01]);
    udp_dns_round_trip(&h, 43152, &q).await;
    proxy
        .expect(|event| matches!(event, ProxyEvent::GuestDnsOpened))
        .await;
    while proxy.events.try_recv().is_ok() {}

    h.command(Change::Pause).await;
    resets(&h, &[&business], None).await;
    let mut saw_business_rst = false;
    let mut saw_dns_rst = false;
    timeout(SECOND, async {
        while !(saw_business_rst && saw_dns_rst) {
            let Some(event) = proxy.events.recv().await else {
                panic!("proxy event channel closed");
            };
            if let ProxyEvent::PeerClose { dst, reset, .. } = event {
                if dst == BUSINESS {
                    assert!(reset, "revocation must RST active TCP upstream");
                    saw_business_rst = true;
                } else if dst == DNS {
                    assert!(reset, "revocation must RST pooled DNS upstream");
                    saw_dns_rst = true;
                }
            }
        }
    })
    .await
    .expect("revocation RSTs on both business TCP and pooled DNS");

    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn half_closing_tcp_dns_client_receives_full_reply_without_rst() {
    let proxy = Proxy::start().await;
    let mut h = Harness::new().await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;

    let mut tcp_dns = h.tcp(43160, GUEST_DNS).await;
    let wire = dns_wire(QUERY);
    // Send TCP DNS query and immediately half-close (FIN) before reading the reply,
    // matching `dig +tcp` / one-shot stub resolvers.
    h.send(&tcp_segment(
        guest(tcp_dns.local_port),
        tcp_dns.remote,
        TcpControl::Fin,
        tcp_dns.seq,
        Some(tcp_dns.ack),
        &wire,
    ))
    .await;
    tcp_dns.seq = tcp_dns
        .seq
        .wrapping_add((wire.len() + 1).try_into().unwrap());

    let mut received = Vec::new();
    let mut saw_fin = false;
    timeout(SECOND, async {
        while !saw_fin {
            let expected = tcp_dns.ack;
            let (payload, fin) = h
                .until(|frame| {
                    let t = get_tcp(frame, tcp_dns.local_port)?;
                    assert!(!t.rst(), "half-closing TCP DNS client must not receive RST");
                    if t.seq_number().0 == expected && (!t.payload().is_empty() || t.fin()) {
                        Some((t.payload().to_vec(), t.fin()))
                    } else {
                        None
                    }
                })
                .await;
            received.extend(&payload);
            tcp_dns.ack = tcp_dns
                .ack
                .wrapping_add((payload.len() + usize::from(fin)).try_into().unwrap());
            tcp_dns.send(&h, &[]).await;
            if fin {
                saw_fin = true;
            }
        }
    })
    .await
    .expect("complete TCP DNS reply and FIN");

    assert!(received.len() >= 2, "missing TCP DNS length prefix");
    let reply_len = usize::from(u16::from_be_bytes([received[0], received[1]]));
    assert_eq!(received.len(), reply_len + 2);
    let reply = Message::from_vec(&received[2..]).expect("valid DNS reply");
    assert_eq!(reply.metadata.message_type, MessageType::Response);
    assert_eq!(reply.metadata.id, u16::from_be_bytes([QUERY[0], QUERY[1]]));

    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn single_surviving_path_connects_immediately_without_waiting_sixteen_seconds() {
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(0b00001, Ordering::SeqCst);
    proxy.health.silent_connect.store(0b11110, Ordering::SeqCst);
    let mut h = Harness::with_timing(None).await;
    let began = Instant::now();
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    assert!(
        began.elapsed() < Duration::from_secs(2),
        "single surviving path waited too long to connect: {:?}",
        began.elapsed()
    );

    while proxy.events.try_recv().is_ok() {}
    let reply = udp_dns_round_trip(&h, 43201, QUERY).await;
    assert_eq!(reply.metadata.message_type, MessageType::Response);
    // Verify the guest DNS query itself went to the verified primary (DNS) and
    // never to any unverified resolver (which are still in silent_connect).
    let mut saw_guest_dns = false;
    while let Ok(event) = proxy.events.try_recv() {
        if matches!(event, ProxyEvent::GuestDnsOpened | ProxyEvent::Dns(_)) {
            saw_guest_dns = true;
        }
    }
    assert!(saw_guest_dns, "expected guest DNS query on verified DNS path");

    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn delayed_third_dns_hijack_4s_6s_8s_revokes_with_dns_hijack_reason() {
    async fn run_case(delay_secs: u64) {
        let proxy = Proxy::start().await;
        // DNS (0) and BACKUP_DNS (1) refused; THIRD_DNS (2 = 9.9.9.9:53) delayed & hijacked;
        // DNS_443 (3) healthy, BACKUP_DNS_443 (4) refused.
        proxy.health.allowed.store(0b01100, Ordering::SeqCst);
        proxy.health.target_delay_ms[2].store(delay_secs * 1000, Ordering::SeqCst);
        proxy.health.hijack_a_mask.store(1 << 2, Ordering::SeqCst);
        let mut h = Harness::with_timing(None).await;
        h.configure(proxy.endpoint).await;

        let deadline = Duration::from_secs(delay_secs + 4);
        let mut saw_paused = false;
        timeout(deadline, async {
            while let Some(state) = h.states.recv().await {
                if state == State::PausedDisconnected {
                    saw_paused = true;
                    break;
                }
            }
        })
        .await
        .expect("delayed 9.9.9.9:53 hijack must revoke gateway");
        assert!(saw_paused, "delay={delay_secs}s did not pause");
        assert_eq!(
            h.pause_reason(),
            PauseReason::DnsHijack,
            "delay={delay_secs}s must report DnsHijack pause reason"
        );
        h.command(Change::Stop).await;
        h.task.await.unwrap().unwrap();
    }

    tokio::join!(run_case(4), run_case(6), run_case(8));
}

#[tokio::test]
async fn admission_rejects_aaaa_hijack_even_when_a_record_is_public() {
    let proxy = Proxy::start().await;
    proxy.health.allowed.store(0b00011, Ordering::SeqCst);
    proxy.health.hijack_aaaa_mask.store(0b00011, Ordering::SeqCst);
    let mut h = Harness::new().await;
    h.configure(proxy.endpoint).await;
    h.state(State::PausedDisconnected).await;
    assert_eq!(h.pause_reason(), PauseReason::DnsHijack);
    h.refuses(43210).await;
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn steady_state_confirm_hijack_is_not_rescued_by_business_progress() {
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(0b00011, Ordering::SeqCst);
    let mut h = Harness::new().await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    proxy.wait_for_replies(2).await;

    let mut flow = active(&h, 43220).await;
    while proxy.events.try_recv().is_ok() {}
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    proxy.health.hijack_a_mask.store(0b00001, Ordering::SeqCst);
    proxy.health.delay_ms.store(60, Ordering::SeqCst);
    flow.write(&h, ECHO).await;

    // Wait until warm probe starts, then release real business reply simultaneously.
    proxy
        .expect(|event| matches!(event, ProxyEvent::Probe(DNS)))
        .await;
    proxy.health.hold_business.store(false, Ordering::SeqCst);
    flow.write(&h, ECHO).await;

    h.state(State::PausedDisconnected).await;
    assert_eq!(
        h.pause_reason(),
        PauseReason::DnsHijack,
        "business progress must never rescue a FatalHijack during confirm"
    );
    resets(&h, &[&flow], None).await;
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn business_dns_reserved_reply_returns_servfail_without_dos_while_fixed_probe_hijack_revokes()
{
    // Part 1: UDP business DNS reply containing a reserved IP must NOT trigger whole-VM
    // revocation / holdForUser (prevents remote DoS from domains resolving to 127/8, 10/8, etc.).
    // Instead the gateway returns SERVFAIL, never delivers the reserved IP, never caches it,
    // and never credits business progress.
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(0b00011, Ordering::SeqCst);
    let mut timing = fixture_timing();
    timing.stall = Duration::from_millis(120);
    timing.warm_head_start = Duration::from_millis(80);
    timing.warm_query = Duration::from_millis(200);
    let mut h = Harness::with_timing(Some(timing)).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    proxy.wait_for_replies(2).await;

    let mut flow = active(&h, 43230).await;
    let mut good_query = Message::from_vec(QUERY).unwrap();
    good_query.queries[0].set_name(Name::from_ascii("cache.invalid.").unwrap());
    let good_wire = good_query.to_vec().unwrap();
    // Either resolver may have been admitted first. Close the lane after one reply to learn which one it uses.
    let mut closing = good_query.clone();
    closing.metadata.id = u16::from_be_bytes(CLOSE_AFTER_REPLY_ID);
    closing.queries[0].set_name(Name::from_ascii("tcp.invalid.").unwrap());
    udp_dns_round_trip(&h, 43235, &closing.to_vec().unwrap()).await;
    let resolver = loop {
        if let ProxyEvent::Closed(target @ (DNS | BACKUP_DNS)) =
            timeout(SECOND, proxy.events.recv()).await.unwrap().unwrap()
        {
            break target;
        }
    };
    let good_reply = udp_dns_round_trip(&h, 43231, &good_wire).await;
    assert_eq!(good_reply.answers.len(), 1);
    assert_eq!(
        proxy.events.try_recv().unwrap(),
        ProxyEvent::Connected(resolver)
    );

    // Inject the reserved-IP reply on the reused lane while the other resolver remains clean.
    let lane = TEST_TARGETS.iter().position(|target| *target == resolver);
    proxy
        .health
        .hijack_business_mask
        .store(1 << lane.unwrap(), Ordering::SeqCst);
    let mut evil_query = Message::from_vec(QUERY).unwrap();
    evil_query.metadata.id = 0x55AA;
    evil_query.queries[0].set_name(Name::from_ascii("evil.invalid.").unwrap());
    let evil_wire = evil_query.to_vec().unwrap();
    h.send(&udp(guest(43232), GUEST_DNS, &evil_wire)).await;
    let servfail = timeout(
        SECOND,
        h.frames_until(|frame| {
            let ip = ipv4(frame, IpProtocol::Udp)?;
            let packet = UdpPacket::new_checked(ip.payload()).ok()?;
            if packet.dst_port() != 43232 {
                return None;
            }
            let answer = Message::from_vec(packet.payload()).unwrap();
            assert_eq!(answer.metadata.message_type, MessageType::Response);
            assert_eq!(answer.metadata.id, 0x55AA);
            Some(answer)
        }),
    )
    .await
    .expect("guest received synthesized SERVFAIL");
    assert_eq!(
        servfail.metadata.response_code,
        ResponseCode::ServFail,
        "business reserved-IP UDP answer must synthesize SERVFAIL instead of forwarding"
    );
    assert!(
        servfail.answers.is_empty() && servfail.additionals.is_empty(),
        "SERVFAIL reply must carry no reserved IP records"
    );
    // Environment stays connected and active TCP flow keeps working.
    assert!(
        h.states.try_recv().is_err(),
        "business reserved-IP reply must not revoke a healthy gateway"
    );
    assert_eq!(h.pause_reason(), PauseReason::None);
    flow.write(&h, ECHO).await;
    assert_eq!(flow.receive(&h, ECHO.len()).await, ECHO);

    // Clear the reserved-IP fault and re-query the same name: must get a fresh public answer,
    // proving the reserved/SERVFAIL reply was NOT cached.
    proxy.health.hijack_business_mask.store(0, Ordering::SeqCst);
    let recovered = udp_dns_round_trip(&h, 43234, &evil_wire).await;
    assert_eq!(recovered.metadata.response_code, ResponseCode::NoError);
    assert_eq!(recovered.answers.len(), 1);

    // Part 2: TCP business DNS reply containing a reserved IP also returns SERVFAIL
    // without delivering the reserved IP or tearing down the gateway.
    proxy.health.hijack_business_mask.store(0b00011, Ordering::SeqCst);
    let mut evil_tcp_query = Message::from_vec(QUERY).unwrap();
    evil_tcp_query.metadata.id = 0x55AB;
    evil_tcp_query.queries[0].set_name(Name::from_ascii("evil-tcp.invalid.").unwrap());
    let evil_tcp_wire = evil_tcp_query.to_vec().unwrap();
    let mut tcp_dns = h.tcp(43233, GUEST_DNS).await;
    tcp_dns.write(&h, &dns_wire(&evil_tcp_wire)).await;
    let tcp_raw = tcp_dns.receive(&h, evil_tcp_wire.len() + 2).await;
    let tcp_len = usize::from(u16::from_be_bytes([tcp_raw[0], tcp_raw[1]]));
    let tcp_reply = Message::from_vec(&tcp_raw[2..2 + tcp_len]).unwrap();
    assert_eq!(tcp_reply.metadata.id, 0x55AB);
    assert_eq!(tcp_reply.metadata.response_code, ResponseCode::ServFail);
    assert!(tcp_reply.answers.is_empty() && tcp_reply.additionals.is_empty());
    assert!(
        h.states.try_recv().is_err(),
        "TCP business reserved-IP reply must not revoke a healthy gateway"
    );

    // Part 3: When the fixed-name probe itself is hijacked during runtime confirmation,
    // the gateway revokes with PauseReason::DnsHijack, resets active flows, and leaks no
    // hijacked DNS frame before or after the RST.
    proxy.health.hijack_a_mask.store(0b00011, Ordering::SeqCst);
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    flow.write(&h, ECHO).await;
    h.state(State::PausedDisconnected).await;
    assert_eq!(h.pause_reason(), PauseReason::DnsHijack);

    // Inspect EVERY frame up through the guest RST (do not drain RST before checking leaks).
    let mut saw_flow_rst = false;
    timeout(SECOND, async {
        let mut buf = [0; 1600];
        while !saw_flow_rst {
            let n = h.nic.recv(&mut buf).await.unwrap();
            let frame = &buf[..n];
            if let Some(ip) = ipv4(frame, IpProtocol::Udp)
                && let Ok(packet) = UdpPacket::new_checked(ip.payload())
                && packet.src_port() == GUEST_DNS.port()
            {
                let msg = Message::from_vec(packet.payload()).unwrap();
                panic!("unexpected leaked UDP DNS frame before/during RST: {msg:?}");
            }
            if let Some(ip) = ipv4(frame, IpProtocol::Tcp)
                && let Ok(tcp) = TcpPacket::new_checked(ip.payload())
                && tcp.dst_port() == flow.local_port
                && tcp.rst()
            {
                saw_flow_rst = true;
            }
        }
    })
    .await
    .expect("active flow RST without leaked DNS frames");

    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn first_path_dies_and_backfill_succeeds_during_confirm_avoids_false_revoke() {
    let proxy = Proxy::start().await;
    proxy.health.allowed.store(0b00011, Ordering::SeqCst);
    // Primary (DNS) connects immediately; BACKUP_DNS completes backfill during confirm.
    proxy.health.target_handshake_delay_ms[1].store(320, Ordering::SeqCst);
    let mut timing = fixture_timing();
    timing.connect = Duration::from_secs(2);
    timing.cold_query = Duration::from_secs(2);
    timing.cold_limit = Duration::from_millis(900);
    timing.stall = Duration::from_millis(120);
    timing.warm_head_start = Duration::from_millis(120);
    timing.warm_query = Duration::from_millis(240);
    let mut h = Harness::with_timing(Some(timing)).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;

    // Establish active flow, then immediately break primary (DNS) and hold business past
    // cold_limit so business progress CANNOT mask a failed backfill merge.
    let mut flow = active(&h, 43240).await;
    proxy.health.blocked.store(0b00001, Ordering::SeqCst);
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    flow.write(&h, ECHO).await;

    // Wait for BACKUP_DNS backfill (2nd admitted AAAA) and confirm follow-up probe (>=3 replies),
    // staying past cold_limit while hold_business is STILL true.
    proxy.wait_for_replies(2).await;
    timeout(Duration::from_millis(1500), async {
        while proxy.health.replies.load(Ordering::SeqCst) < 3 {
            sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("confirm should verify the merged BACKUP_DNS backfill");
    sleep(Duration::from_millis(750)).await;
    assert!(
        h.states.try_recv().is_err(),
        "gateway must stay connected past cold_limit once merged backfill is verified"
    );

    proxy.health.hold_business.store(false, Ordering::SeqCst);
    flow.write(&h, ECHO).await;
    assert_eq!(flow.receive(&h, ECHO.len()).await, ECHO);
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn in_flight_confirm_is_not_interrupted_when_backfill_arrives() {
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(0b00011, Ordering::SeqCst);
    // Primary (DNS) wins admission immediately; BACKUP_DNS completes backfill at ~360ms
    // right in the middle of an in-flight confirm cold dial to DNS, and its warm/cold
    // follow-up probes also incur the 360ms reply delay (> warm_query 100ms), so only
    // DNS's uninterrupted in-flight cold dial can confirm within cold_limit.
    proxy.health.target_delay_ms[1].store(360, Ordering::SeqCst);
    let mut timing = fixture_timing();
    timing.stall = Duration::from_millis(80);
    timing.warm_head_start = Duration::from_millis(60);
    timing.warm_query = Duration::from_millis(100);
    timing.connect = Duration::from_millis(650);
    timing.cold_query = Duration::from_millis(650);
    timing.cold_limit = Duration::from_millis(900);
    let mut h = Harness::with_timing(Some(timing)).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;

    let mut flow = active(&h, 43245).await;
    while proxy.events.try_recv().is_ok() {}
    proxy.health.record_dials.store(true, Ordering::SeqCst);
    // Warm DNS probe fails silently, and confirm's cold dial to DNS takes 480ms
    // (starts ~140ms, finishes ~620ms < 900ms cold_limit). If backfill at 360ms interrupted
    // the in-flight confirm, restarting the 480ms dial after 360ms would miss cold_limit.
    proxy.health.skip_next.store(true, Ordering::SeqCst);
    proxy.health.target_handshake_delay_ms[0].store(480, Ordering::SeqCst);
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    flow.write(&h, ECHO).await;

    proxy.wait_for_replies(2).await;

    // Wait past cold_limit while business is still held; confirm must succeed without restarting.
    sleep(Duration::from_millis(650)).await;
    assert!(
        h.states.try_recv().is_err(),
        "in-flight confirm must not be interrupted and falsely revoked when backfill arrives"
    );
    let mut dns_cold_dials = 0;
    while let Ok(event) = proxy.events.try_recv() {
        if matches!(event, ProxyEvent::ColdDial(DNS, _)) {
            dns_cold_dials += 1;
        }
    }
    assert_eq!(
        dns_cold_dials, 1,
        "in-flight confirm cold dial to DNS must complete without being restarted by backfill"
    );

    proxy.health.hold_business.store(false, Ordering::SeqCst);
    flow.write(&h, ECHO).await;
    assert_eq!(flow.receive(&h, ECHO.len()).await, ECHO);
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn backfill_arriving_during_confirm_then_blackholing_still_revokes_within_cold_deadline() {
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(0b00011, Ordering::SeqCst);
    // Primary (DNS) wins admission immediately; BACKUP_DNS completes backfill at ~450ms
    // while confirm is ALREADY running on the broken primary, then every probe_a goes blackhole.
    proxy.health.target_handshake_delay_ms[1].store(420, Ordering::SeqCst);
    proxy.health.target_delay_ms[1].store(30, Ordering::SeqCst);
    let mut timing = fixture_timing();
    timing.stall = Duration::from_millis(180);
    timing.warm_head_start = Duration::from_millis(180);
    timing.warm_query = Duration::from_millis(900);
    timing.connect = Duration::from_millis(1400);
    timing.cold_query = Duration::from_millis(1400);
    timing.cold_limit = Duration::from_millis(1600);
    let mut h = Harness::with_timing(Some(timing)).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;

    let mut flow = active(&h, 43247).await;
    while proxy.events.try_recv().is_ok() {}
    // Break primary immediately and stall business so confirm starts at ~180ms.
    proxy.health.blocked.store(0b00001, Ordering::SeqCst);
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    let began = Instant::now();
    flow.write(&h, ECHO).await;

    // As soon as BACKUP_DNS's admission A probe is accepted (in its 30ms reply delay),
    // arm skip_probes so its admission A+AAAA still completes and delivers into in-flight
    // confirm, while its subsequent warm/cold confirm probes are immediately blackholed
    // with no EOF and zero test-side race.
    proxy
        .expect(|e| matches!(e, ProxyEvent::Probe(BACKUP_DNS)))
        .await;
    proxy.health.skip_probes.store(100, Ordering::SeqCst);
    timeout(Duration::from_secs(2), async {
        while proxy.health.admitted_aaaa.load(Ordering::SeqCst) < 2 {
            sleep(Duration::from_millis(2)).await;
        }
    })
    .await
    .expect("BACKUP_DNS backfill completed during confirm");

    let paused = timeout(Duration::from_millis(2200), h.states.recv()).await;
    assert_eq!(
        paused.ok().flatten(),
        Some(State::PausedDisconnected),
        "silent loss after mid-confirm backfill must revoke"
    );
    let elapsed = began.elapsed();
    assert_eq!(
        proxy.health.replies.load(Ordering::SeqCst),
        2,
        "blackholed backfill must not reply to confirm probes"
    );
    assert!(
        elapsed <= Duration::from_millis(1850),
        "mid-confirm backfill extended revocation past original 1600ms cold_limit: {elapsed:?}"
    );
    assert_eq!(h.pause_reason(), PauseReason::ProbeFailed);
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn fast_fail_round_with_live_warm_sockets_and_backfill_revokes_when_cold_dials_fail() {
    // Part A: Existing warm sockets stay open and healthy, while all new connections fail.
    // A fast_fail confirm MUST NOT probe warm sockets and must revoke when cold dials fail.
    let proxy = Proxy::start().await;
    proxy.health.allowed.store(0b00011, Ordering::SeqCst);
    let mut h = Harness::new().await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    proxy.wait_for_replies(2).await;
    let replies_before = proxy.health.replies.load(Ordering::SeqCst);

    proxy.health.refuse_business.store(true, Ordering::SeqCst);
    proxy.health.allowed.store(0, Ordering::SeqCst);
    for port in [43248u16, 43249, 43251] {
        assert!(h.try_tcp(port, BUSINESS).await.is_none());
    }
    h.state(State::PausedDisconnected).await;
    assert_eq!(h.pause_reason(), PauseReason::ProbeFailed);
    assert_eq!(
        proxy.health.replies.load(Ordering::SeqCst),
        replies_before,
        "fast_fail round must never rescue using existing live warm sockets"
    );

    // Part B: A live backfill warm connection arrives DURING a fast_fail confirm while
    // all fresh cold dials fail. fast_fail MUST NOT rescue with the backfill warm socket.
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(0b00011, Ordering::SeqCst);
    proxy.health.target_handshake_delay_ms[1].store(140, Ordering::SeqCst);
    let mut timing = fixture_timing();
    timing.connect = Duration::from_millis(600);
    timing.cold_query = Duration::from_millis(600);
    timing.cold_limit = Duration::from_millis(1200);
    let mut h2 = Harness::with_timing(Some(timing)).await;
    h2.configure(proxy.endpoint).await;
    h2.state(State::Connected).await;

    // Wait until BACKUP_DNS's admission connection has passed the `allowed` check and entered
    // its 140ms handshake delay, then reject all NEW cold dials and trigger fast_fail.
    proxy
        .expect(|e| matches!(e, ProxyEvent::Connected(BACKUP_DNS)))
        .await;
    sleep(Duration::from_millis(15)).await;
    proxy.health.allowed.store(0, Ordering::SeqCst);
    proxy.health.refuse_business.store(true, Ordering::SeqCst);
    for port in [43252u16, 43253, 43254] {
        assert!(h2.try_tcp(port, BUSINESS).await.is_none());
    }

    h2.state(State::PausedDisconnected).await;
    assert_eq!(h2.pause_reason(), PauseReason::ProbeFailed);
    assert!(
        proxy.health.replies.load(Ordering::SeqCst) <= 2,
        "fast_fail round must never probe warm backfill socket to rescue failed cold dials"
    );

    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
    h2.command(Change::Stop).await;
    h2.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn backfill_completion_does_not_extend_silent_loss_deadline() {
    let proxy = Proxy::start().await;
    proxy.health.allowed.store(0b00011, Ordering::SeqCst);
    // Primary (DNS) connects immediately; BACKUP_DNS completes backfill at 550ms
    // (before stall=750ms triggers confirm, so confirm has not yet probed BACKUP_DNS).
    proxy.health.target_handshake_delay_ms[1].store(550, Ordering::SeqCst);
    let mut timing = scaled_production(10); // cold_limit = 1950ms
    timing.stall = Duration::from_millis(750);
    let mut h = Harness::with_timing(Some(timing)).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;

    let mut flow = active(&h, 43250).await;
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    let began = Instant::now();
    flow.write(&h, ECHO).await;

    // Wait for BACKUP_DNS backfill to finish at ~550ms, then blackhole everything
    // before stall (750ms) triggers confirm. If backfill had refreshed last_verified
    // to 550ms, revocation would be pushed to ~2500ms instead of <= 1950ms.
    proxy.wait_for_replies(2).await;
    proxy.health.blackhole.store(true, Ordering::SeqCst);

    let paused = timeout(Duration::from_millis(2300), h.states.recv()).await;
    assert_eq!(
        paused.ok().flatten(),
        Some(State::PausedDisconnected),
        "silent loss after backfill exceeded original cold_limit"
    );
    let elapsed = began.elapsed();
    assert!(
        elapsed <= Duration::from_millis(2150),
        "backfill pushed silent-loss deadline past original 1950ms window: {elapsed:?}"
    );
    assert_eq!(h.pause_reason(), PauseReason::ProbeFailed);
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn late_port_53_backfill_promotes_primary_without_overwriting_inflight_slot() {
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(0b01001, Ordering::SeqCst); // DNS (:53) + DNS_443 (:443)
    // Delay :53 past the fixture head_start so :443 wins admission first, then :53 arrives in backfill.
    let mut timing = fixture_timing();
    timing.connect = Duration::from_millis(900);
    timing.cold_query = Duration::from_millis(900); // budget = 1800ms, head_start = 600ms
    proxy.health.target_handshake_delay_ms[0].store(750, Ordering::SeqCst);
    let mut h = Harness::with_timing(Some(timing)).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;

    // While :53 is still backfilling, issue a guest DNS query (uses :443).
    let first = udp_dns_round_trip(&h, 43260, QUERY).await;
    assert_eq!(first.metadata.message_type, MessageType::Response);

    // Wait for late :53 backfill to complete and promote to primary.
    proxy.wait_for_replies(2).await;
    while proxy.events.try_recv().is_ok() {}

    // Expire pooled guest DNS lane via CLOSE_AFTER_REPLY_ID so the next fresh dial uses preferred (:53).
    let mut close_q = QUERY.to_vec();
    close_q[..2].copy_from_slice(&CLOSE_AFTER_REPLY_ID);
    let _ = udp_dns_round_trip(&h, 43261, &close_q).await;
    sleep(Duration::from_millis(20)).await;
    while proxy.events.try_recv().is_ok() {}

    let mut fresh_q = QUERY.to_vec();
    fresh_q[..2].copy_from_slice(&[0x77, 0x01]);
    let _ = udp_dns_round_trip(&h, 43262, &fresh_q).await;
    let mut dialed = Vec::new();
    while let Ok(event) = proxy.events.try_recv() {
        if let ProxyEvent::Connected(dst) = event {
            dialed.push(dst);
        }
    }
    assert!(
        dialed.contains(&DNS),
        "expected promoted late :53 to become preferred resolver, got {dialed:?}"
    );
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn reconfiguration_cancels_in_flight_backfill_and_ignores_stale_generation_hijack() {
    let bad_proxy = Proxy::start().await;
    bad_proxy.health.allowed.store(0b00101, Ordering::SeqCst);
    bad_proxy.health.target_delay_ms[2].store(250, Ordering::SeqCst);
    bad_proxy.health.hijack_a_mask.store(1 << 2, Ordering::SeqCst);

    let good_proxy = Proxy::start().await;
    good_proxy.health.allowed.store(0b00011, Ordering::SeqCst);

    let mut h = Harness::new().await;
    h.configure(bad_proxy.endpoint).await;
    h.state(State::Connected).await;

    // Immediately switch to good_proxy while bad_proxy's THIRD_DNS backfill is still in flight.
    h.configure(good_proxy.endpoint).await;
    h.state(State::PausedDisconnected).await;
    h.state(State::Connected).await;
    good_proxy.wait_for_replies(2).await;

    // Even well past bad_proxy's 250ms hijack delay, good_proxy stays connected cleanly.
    sleep(Duration::from_millis(350)).await;
    assert!(
        h.states.try_recv().is_err(),
        "stale generation backfill must not disturb new generation"
    );
    assert_eq!(h.pause_reason(), PauseReason::None);
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn candidate_interleaving_sends_fin_on_normal_win_and_rst_on_revocation() {
    // Part A: Normal admission/backfill win sends FIN (reset=false) to losing candidates
    // in BOTH handshake stage (silent_connect) and DNS-wait stage (blocked).
    let mut proxy = Proxy::start().await;
    proxy.health.record_probe_close.store(true, Ordering::SeqCst);
    proxy.health.allowed.store(0b01011, Ordering::SeqCst); // DNS, BACKUP_DNS, DNS_443
    proxy.health.silent_connect.store(1 << 2, Ordering::SeqCst); // THIRD_DNS stalls in SOCKS5 CONNECT
    proxy.health.blocked.store(1 << 3, Ordering::SeqCst); // DNS_443 stalls waiting for DNS reply
    // Ensure THIRD_DNS & DNS_443 have reached their stall points before BACKUP_DNS wins backfill.
    proxy.health.target_handshake_delay_ms[1].store(80, Ordering::SeqCst);
    let mut timing = fixture_timing();
    timing.connect = Duration::from_secs(3);
    timing.cold_query = Duration::from_secs(3);
    let mut h = Harness::with_timing(Some(timing)).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    proxy.wait_for_replies(2).await;

    let mut saw_handshake_fin = false;
    let mut saw_dns_wait_fin = false;
    timeout(Duration::from_secs(2), async {
        while !(saw_handshake_fin && saw_dns_wait_fin) {
            if let ProxyEvent::PeerClose { dst, reset, .. } = proxy.events.recv().await.unwrap() {
                if dst == THIRD_DNS {
                    assert!(!reset, "defeated handshake candidate must close with FIN");
                    saw_handshake_fin = true;
                } else if dst == DNS_443 {
                    assert!(!reset, "defeated DNS-wait candidate must close with FIN");
                    saw_dns_wait_fin = true;
                }
            }
        }
    })
    .await
    .expect("defeated admission candidates closed with FIN");
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();

    // Part B: Revocation (Pause) while candidates are in handshake & DNS-wait stages
    // during background backfill MUST keep SO_LINGER(0) and send RST (reset=true).
    let mut proxy = Proxy::start().await;
    proxy.health.record_probe_close.store(true, Ordering::SeqCst);
    proxy.health.allowed.store(0b00011, Ordering::SeqCst); // DNS wins fast, BACKUP_DNS stalls in DNS-wait
    proxy.health.blocked.store(1 << 1, Ordering::SeqCst); // BACKUP_DNS stalls in DNS-wait
    proxy.health.silent_connect.store(1 << 2, Ordering::SeqCst); // THIRD_DNS stalls in handshake
    let mut h = Harness::with_timing(Some(timing)).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;

    // Wait until BACKUP_DNS is in DNS-wait and THIRD_DNS is connected in handshake.
    let mut backup_probed = false;
    let mut third_connected = false;
    timeout(Duration::from_secs(2), async {
        while !(backup_probed && third_connected) {
            match proxy.events.recv().await.unwrap() {
                ProxyEvent::Probe(BACKUP_DNS) => backup_probed = true,
                ProxyEvent::Connected(THIRD_DNS) => third_connected = true,
                _ => {}
            }
        }
    })
    .await
    .expect("backfill candidates reached handshake & DNS-wait stages");

    h.command(Change::Pause).await;
    h.state(State::PausedDisconnected).await;

    let mut saw_handshake_rst = false;
    let mut saw_dns_wait_rst = false;
    timeout(Duration::from_secs(2), async {
        while !(saw_handshake_rst && saw_dns_wait_rst) {
            if let ProxyEvent::PeerClose { dst, reset, .. } = proxy.events.recv().await.unwrap() {
                if dst == THIRD_DNS {
                    assert!(reset, "revoked handshake backfill candidate must send RST");
                    saw_handshake_rst = true;
                } else if dst == BACKUP_DNS {
                    assert!(reset, "revoked DNS-wait backfill candidate must send RST");
                    saw_dns_wait_rst = true;
                }
            }
        }
    })
    .await
    .expect("revoked backfill candidates sent RST");
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();

    // Part C1: confirm_warm Phase 2 — warm socket wins during cold hedge -> losing cold dial
    // closes with FIN (reset=false).
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(0b00001, Ordering::SeqCst);
    let mut confirm_timing = fixture_timing();
    confirm_timing.stall = Duration::from_millis(80);
    confirm_timing.warm_head_start = Duration::from_millis(80);
    confirm_timing.warm_query = Duration::from_millis(500);
    confirm_timing.cold_limit = Duration::from_secs(4);
    let mut h = Harness::with_timing(Some(confirm_timing)).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    proxy.wait_for_replies(1).await;

    let mut flow = active(&h, 43270).await;
    while proxy.events.try_recv().is_ok() {}
    proxy.health.record_probe_close.store(true, Ordering::SeqCst);
    proxy.health.record_dials.store(true, Ordering::SeqCst);
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    // Warm probe replies at 220ms (> warm_head_start 80ms, < warm_query 500ms);
    // hedged cold dial stalls in handshake (silent_connect = 1) so it is alive when warm wins.
    proxy.health.delay_ms.store(220, Ordering::SeqCst);
    proxy.health.silent_connect.store(0b00001, Ordering::SeqCst);
    flow.write(&h, ECHO).await;

    let mut saw_cold_dial = false;
    let mut saw_cold_fin = false;
    timeout(Duration::from_secs(2), async {
        while !(saw_cold_dial && saw_cold_fin) {
            match proxy.events.recv().await.unwrap() {
                ProxyEvent::ColdDial(DNS, _) => saw_cold_dial = true,
                ProxyEvent::PeerClose { dst: DNS, reset, .. } if saw_cold_dial => {
                    assert!(
                        !reset,
                        "losing cold dial retired when warm socket won confirm_warm must send FIN"
                    );
                    saw_cold_fin = true;
                }
                _ => {}
            }
        }
    })
    .await
    .expect("losing cold dial retired with FIN when warm socket won");
    assert!(h.states.try_recv().is_err());

    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();

    // Part C2: confirm_warm Phase 2 — business activity wins during cold hedge -> losing cold
    // dial closes with FIN (reset=false).
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(0b00001, Ordering::SeqCst);
    let mut h = Harness::with_timing(Some(confirm_timing)).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    proxy.wait_for_replies(1).await;

    let mut flow = active(&h, 43271).await;
    while proxy.events.try_recv().is_ok() {}
    proxy.health.record_probe_close.store(true, Ordering::SeqCst);
    proxy.health.record_dials.store(true, Ordering::SeqCst);
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    proxy.health.delay_ms.store(900, Ordering::SeqCst);
    proxy.health.silent_connect.store(0b00001, Ordering::SeqCst);
    flow.write(&h, ECHO).await;

    // Wait for confirm_warm Phase 2 to start the hedged cold dial, then let business echo win.
    proxy
        .expect(|e| matches!(e, ProxyEvent::ColdDial(DNS, _)))
        .await;
    proxy.health.hold_business.store(false, Ordering::SeqCst);
    flow.write(&h, ECHO).await;
    assert_eq!(flow.receive(&h, ECHO.len()).await, ECHO);

    timeout(Duration::from_secs(2), async {
        loop {
            if let ProxyEvent::PeerClose { dst: DNS, reset, .. } = proxy.events.recv().await.unwrap()
            {
                assert!(
                    !reset,
                    "losing cold dial retired when business activity won confirm_warm must send FIN"
                );
                break;
            }
        }
    })
    .await
    .expect("losing cold dial retired with FIN when business activity won");
    assert!(h.states.try_recv().is_err());
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();

    // Part C3: Pause during confirm_warm Phase 2 MUST keep SO_LINGER(0) and send RST (reset=true).
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(0b00001, Ordering::SeqCst);
    let mut h = Harness::with_timing(Some(confirm_timing)).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    proxy.wait_for_replies(1).await;

    let mut flow = active(&h, 43272).await;
    while proxy.events.try_recv().is_ok() {}
    proxy.health.record_probe_close.store(true, Ordering::SeqCst);
    proxy.health.record_dials.store(true, Ordering::SeqCst);
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    proxy.health.delay_ms.store(900, Ordering::SeqCst);
    proxy.health.silent_connect.store(0b00001, Ordering::SeqCst);
    flow.write(&h, ECHO).await;

    proxy
        .expect(|e| matches!(e, ProxyEvent::ColdDial(DNS, _)))
        .await;
    h.command(Change::Pause).await;
    h.state(State::PausedDisconnected).await;

    timeout(Duration::from_secs(2), async {
        loop {
            if let ProxyEvent::PeerClose { dst: DNS, reset, .. } = proxy.events.recv().await.unwrap()
            {
                assert!(
                    reset,
                    "Pause during confirm_warm Phase 2 must revoke hedged cold dial with RST"
                );
                break;
            }
        }
    })
    .await
    .expect("hedged cold dial sent RST on Pause during confirm_warm");
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn proxy_auth_rejection_revokes_with_proxy_auth_reason_even_when_peer_succeeds() {
    // Part 1: During admission/backfill, first candidate succeeds with RFC 1929 auth while
    // second candidate returns AuthRejected ([1, 1]). FatalAuth must override the OK peer
    // and immediately revoke with PauseReason::ProxyAuth.
    let proxy = Proxy::start().await;
    // Greeting order need not match resolver order. Let the first succeed for any target.
    proxy.health.allowed.store(0b11111, Ordering::SeqCst);
    proxy
        .health
        .reject_second_auth
        .store(true, Ordering::SeqCst);
    let mut timing = fixture_timing();
    timing.connect = Duration::from_secs(2); // Keep the pending handshake alive across the state wait.
    let mut h = Harness::with_timing(Some(timing)).await;
    h.configure_auth(proxy.endpoint, "user", "secret").await;
    h.state(State::Connected).await;
    proxy.health.release_auth_rejection.notify_one();
    h.state(State::PausedDisconnected).await;
    assert_eq!(
        h.pause_reason(),
        PauseReason::ProxyAuth,
        "AuthRejected on backfill peer must override OK primary and report ProxyAuth"
    );

    // Part 2: Post-admission business TCP SOCKS5 AuthRejected immediately revokes the
    // generation with PauseReason::ProxyAuth (not a silent retry).
    proxy
        .health
        .reject_second_auth
        .store(false, Ordering::SeqCst);
    proxy.health.allowed.store(0b00011, Ordering::SeqCst);
    h.configure_auth(proxy.endpoint, "user", "secret").await;
    h.state(State::Connected).await;
    proxy.wait_for_replies(2).await;

    let flow = active(&h, 43280).await;
    proxy.health.reject_auth_all.store(true, Ordering::SeqCst);
    h.send(&tcp(guest(43281), BUSINESS, TcpControl::Syn, false))
        .await;
    h.state(State::PausedDisconnected).await;
    assert_eq!(
        h.pause_reason(),
        PauseReason::ProxyAuth,
        "business TCP AuthRejected must immediately revoke with ProxyAuth"
    );
    resets(&h, &[&flow], None).await;
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn winnerless_timeout_and_fatal_warm_keep_rst_without_clearing_linger() {
    // Part 1a: Winnerless admission timeout during SOCKS5 handshake must NOT clear linger —
    // stalled candidate must close with RST (reset=true), never FIN.
    let mut proxy = Proxy::start().await;
    proxy.health.record_probe_close.store(true, Ordering::SeqCst);
    proxy.health.allowed.store(0b00001, Ordering::SeqCst);
    proxy.health.silent_connect.store(0b00001, Ordering::SeqCst);
    let mut timeout_timing = fixture_timing();
    timeout_timing.connect = Duration::from_millis(120);
    timeout_timing.cold_query = Duration::from_millis(120);
    let mut h = Harness::with_timing(Some(timeout_timing)).await;
    h.configure(proxy.endpoint).await;
    h.state(State::PausedDisconnected).await;
    assert_eq!(h.pause_reason(), PauseReason::ProbeFailed);

    timeout(Duration::from_secs(2), async {
        loop {
            if let ProxyEvent::PeerClose {
                dst: DNS, reset, ..
            } = proxy.events.recv().await.unwrap()
            {
                assert!(
                    reset,
                    "winnerless handshake admission timeout must keep SO_LINGER(0) and send RST"
                );
                break;
            }
        }
    })
    .await
    .expect("winnerless handshake admission timeout sent RST");
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();

    // Part 1b: Winnerless admission timeout AFTER handshake completes (during DNS-wait)
    // must ALSO keep SO_LINGER(0) and send RST (reset=true), never FIN.
    let mut proxy = Proxy::start().await;
    proxy.health.record_probe_close.store(true, Ordering::SeqCst);
    proxy.health.allowed.store(0b00001, Ordering::SeqCst);
    proxy.health.blocked.store(0b00001, Ordering::SeqCst);
    let mut h = Harness::with_timing(Some(timeout_timing)).await;
    h.configure(proxy.endpoint).await;
    proxy
        .expect(|e| matches!(e, ProxyEvent::Probe(DNS)))
        .await;
    h.state(State::PausedDisconnected).await;
    assert_eq!(h.pause_reason(), PauseReason::ProbeFailed);

    timeout(Duration::from_secs(2), async {
        loop {
            if let ProxyEvent::PeerClose {
                dst: DNS, reset, ..
            } = proxy.events.recv().await.unwrap()
            {
                assert!(
                    reset,
                    "winnerless post-handshake DNS timeout must keep SO_LINGER(0) and send RST"
                );
                break;
            }
        }
    })
    .await
    .expect("winnerless DNS-wait admission timeout sent RST");
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();

    // Part 2: Warm FatalHijack during confirm_warm Phase 2 with two cold targets (DNS stalled
    // in handshake, BACKUP_DNS stalled in DNS-wait) must immediately short-circuit and close
    // EACH cold dial connection (distinguished by conn_id) with RST, never FIN.
    let mut proxy = Proxy::start().await;
    proxy.health.allowed.store(0b00011, Ordering::SeqCst);
    let mut confirm_timing = fixture_timing();
    confirm_timing.stall = Duration::from_millis(80);
    confirm_timing.warm_head_start = Duration::from_millis(80);
    confirm_timing.warm_query = Duration::from_millis(500);
    confirm_timing.cold_limit = Duration::from_secs(4);
    let mut h = Harness::with_timing(Some(confirm_timing)).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;
    proxy.wait_for_replies(2).await;

    let mut flow = active(&h, 43285).await;
    while proxy.events.try_recv().is_ok() {}
    proxy.health.record_probe_close.store(true, Ordering::SeqCst);
    proxy.health.record_dials.store(true, Ordering::SeqCst);
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    // Warm DNS replies FatalHijack at 220ms; warm BACKUP_DNS & cold BACKUP_DNS wait in DNS-wait;
    // cold DNS stalls in SOCKS5 handshake.
    proxy.health.target_delay_ms[0].store(220, Ordering::SeqCst);
    proxy.health.hijack_a_mask.store(0b00001, Ordering::SeqCst);
    proxy.health.silent_connect.store(0b00001, Ordering::SeqCst);
    proxy.health.blocked.store(0b00010, Ordering::SeqCst);
    flow.write(&h, ECHO).await;

    let mut cold_dns_id = None;
    let mut cold_backup_id = None;
    let mut saw_cold_dns_rst = false;
    let mut saw_cold_backup_rst = false;
    timeout(Duration::from_secs(2), async {
        while !(saw_cold_dns_rst && saw_cold_backup_rst) {
            match proxy.events.recv().await.unwrap() {
                ProxyEvent::ColdDialConn { conn_id, dst: DNS } => cold_dns_id = Some(conn_id),
                ProxyEvent::ColdDialConn {
                    conn_id,
                    dst: BACKUP_DNS,
                } => cold_backup_id = Some(conn_id),
                ProxyEvent::PeerClose {
                    conn_id,
                    dst,
                    reset,
                    ..
                } => {
                    assert!(
                        reset,
                        "connection {conn_id} ({dst}) aborted by warm FatalHijack must send RST, never FIN"
                    );
                    if Some(conn_id) == cold_dns_id {
                        saw_cold_dns_rst = true;
                    } else if Some(conn_id) == cold_backup_id {
                        saw_cold_backup_rst = true;
                    }
                }
                _ => {}
            }
        }
    })
    .await
    .expect("both cold dial connections closed with RST on warm FatalHijack");
    h.state(State::PausedDisconnected).await;
    assert_eq!(h.pause_reason(), PauseReason::DnsHijack);
    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}

#[tokio::test]
async fn health_stats_records_first_admit_ignores_backfill_tracks_confirm_and_resets_on_revoke() {
    use crate::health::{ConfirmTrigger, ConfirmWinner};

    let mut proxy = Proxy::start().await;
    // Allow DNS (fast, 40ms) and BACKUP_DNS (slow backfill, 350ms).
    proxy.health.allowed.store(0b00011, Ordering::SeqCst);
    proxy.health.target_delay_ms[0].store(40, Ordering::SeqCst);
    proxy.health.target_delay_ms[1].store(350, Ordering::SeqCst);

    let mut timing = fixture_timing();
    timing.stall = Duration::from_millis(80);
    timing.warm_head_start = Duration::from_millis(80);
    timing.warm_query = Duration::from_millis(600);
    timing.recheck = Duration::from_millis(120);
    timing.cold_limit = Duration::from_secs(4);

    let mut h = Harness::with_timing(Some(timing)).await;
    h.configure(proxy.endpoint).await;
    h.state(State::Connected).await;

    let snap_after_first = h.health_stats.snapshot();
    assert_eq!(snap_after_first.generation, 1);
    assert!(
        snap_after_first.last_admit_ms >= 30 && snap_after_first.last_admit_ms < 260,
        "first path admit baseline should reflect fast primary (~40ms), got {}ms",
        snap_after_first.last_admit_ms
    );
    assert_eq!(snap_after_first.sample_count, 0);
    assert_eq!(snap_after_first.total_rounds, 0);

    // Wait for slow backfill (350ms) to finish and merge: last_admit_ms MUST NOT change.
    proxy.wait_for_replies(2).await;
    let snap_after_backfill = h.health_stats.snapshot();
    assert_eq!(snap_after_backfill.generation, 1);
    assert_eq!(
        snap_after_backfill.last_admit_ms, snap_after_first.last_admit_ms,
        "background backfill must never overwrite first-path last_admit_ms"
    );

    // Scenario A: warm hedge triggers cold dial, then warm wins (had_warm=1, started_cold=1, winner=warm).
    let mut flow = active(&h, 43290).await;
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    proxy.health.target_delay_ms[0].store(160, Ordering::SeqCst);
    proxy.health.target_delay_ms[1].store(500, Ordering::SeqCst);
    proxy.health.handshake_delay_ms.store(400, Ordering::SeqCst);
    flow.write(&h, ECHO).await;

    timeout(Duration::from_secs(2), async {
        while h.health_stats.snapshot().total_rounds < 1 {
            sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("warm-after-hedge confirm recorded");

    let snap_a = h.health_stats.snapshot();
    assert_eq!(snap_a.sample_count, 1);
    let s1 = snap_a.samples[0];
    assert_eq!(s1.seq, 1);
    assert_eq!(s1.trigger, ConfirmTrigger::Stall as u8);
    assert_eq!(s1.had_warm, 1);
    assert_eq!(s1.started_cold, 1);
    assert_eq!(s1.winner, ConfirmWinner::Warm as u8);
    assert_eq!(s1.queue_wait_ms, 0);
    assert!(s1.first_proof_ms >= 100 && s1.first_proof_ms < 500);
    assert_eq!(s1._reserved, 0);

    // Release business flow and clear delays, then trigger fast_fail cold confirm.
    proxy.health.hold_business.store(false, Ordering::SeqCst);
    proxy.health.handshake_delay_ms.store(0, Ordering::SeqCst);
    proxy.health.target_delay_ms[0].store(20, Ordering::SeqCst);
    proxy.health.target_delay_ms[1].store(20, Ordering::SeqCst);
    flow.write(&h, ECHO).await;
    assert_eq!(flow.receive(&h, ECHO.len()).await, ECHO);
    sleep(Duration::from_millis(150)).await;

    // Scenario B: fast_fail triggers cold confirm (trigger=fast_fail, started_cold=1, winner=cold).
    proxy.health.refuse_business.store(true, Ordering::SeqCst);
    for port in 43291..43294u16 {
        assert!(h.try_tcp(port, BUSINESS).await.is_none());
    }

    timeout(Duration::from_secs(2), async {
        while h.health_stats.snapshot().total_rounds < 2 {
            sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("fast_fail cold confirm recorded");

    let snap_b = h.health_stats.snapshot();
    assert_eq!(snap_b.sample_count, 2);
    let s2 = snap_b.samples[1];
    assert_eq!(s2.seq, 2);
    assert_eq!(s2.trigger, ConfirmTrigger::FastFail as u8);
    assert_eq!(s2.started_cold, 1);
    assert_eq!(s2.winner, ConfirmWinner::Cold as u8);
    assert!(s2.monotonic_ms >= s1.monotonic_ms);
    assert!(snap_b.now_monotonic_ms >= s2.monotonic_ms);

    // Scenario C: business progress wins while warm/cold probes are slow (winner=business).
    proxy.health.refuse_business.store(false, Ordering::SeqCst);
    proxy.health.record_dials.store(true, Ordering::SeqCst);
    while proxy.events.try_recv().is_ok() {}
    proxy.health.hold_business.store(true, Ordering::SeqCst);
    proxy.health.target_delay_ms[0].store(900, Ordering::SeqCst);
    proxy.health.target_delay_ms[1].store(900, Ordering::SeqCst);
    proxy.health.silent_connect.store(0b00011, Ordering::SeqCst);
    sleep(Duration::from_millis(150)).await;
    flow.write(&h, ECHO).await;
    proxy
        .expect(|e| matches!(e, ProxyEvent::ColdDial(DNS | BACKUP_DNS, _)))
        .await;
    proxy.health.hold_business.store(false, Ordering::SeqCst);
    flow.write(&h, ECHO).await;
    assert_eq!(flow.receive(&h, ECHO.len()).await, ECHO);

    timeout(Duration::from_secs(2), async {
        while h.health_stats.snapshot().total_rounds < 3 {
            sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("business confirm recorded");

    let snap_c = h.health_stats.snapshot();
    assert_eq!(snap_c.sample_count, 3);
    let s3 = snap_c.samples[2];
    assert_eq!(s3.seq, 3);
    assert_eq!(s3.trigger, ConfirmTrigger::Stall as u8);
    assert_eq!(s3.winner, ConfirmWinner::Business as u8);
    assert_eq!(s3.queue_wait_ms, 0);

    // Pause (revoke) must increment generation and clear all per-generation stats.
    h.command(Change::Pause).await;
    h.state(State::PausedDisconnected).await;
    let snap_paused = h.health_stats.snapshot();
    assert_eq!(snap_paused.generation, 2);
    assert_eq!(snap_paused.last_admit_ms, 0);
    assert_eq!(snap_paused.sample_count, 0);
    assert_eq!(snap_paused.total_rounds, 0);

    h.command(Change::Stop).await;
    h.task.await.unwrap().unwrap();
}
