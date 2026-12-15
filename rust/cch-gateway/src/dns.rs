// Adapted and modified for cchouse S1 from Claude Manager cm-netstack. See MODIFICATIONS.md.
//! DNS-over-TCP exchange and wire validation adapted from cm-netstack's DNS modules.
//! Each gateway generation owns its guest DNS sockets. There are no background
//! pool tasks. Health probes independently exercise a fresh SOCKS5 connection.

use std::{
    collections::HashMap,
    io,
    sync::atomic::{AtomicUsize, Ordering},
    time::Duration,
};

use hickory_proto::{
    op::{Message, MessageType, OpCode, ResponseCode},
    rr::{DNSClass, RData, RecordType},
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::sync::{Mutex, MutexGuard};
use tokio::time::{Instant, timeout, timeout_at};

use crate::socks5;
use crate::{
    activity::Activity,
    config::{PORT_53_CANDIDATES, ProxyConfig, TCP_DNS_RESOLVERS},
};

const HEADER_LEN: usize = 12;
const DNS_TIMEOUT: Duration = Duration::from_secs(8);
const REUSE_HEDGE_DELAY: Duration = Duration::from_millis(2_500);
const PREFERRED_BUDGET: Duration = Duration::from_secs(5);
const PORT_443_BUDGET: Duration = Duration::from_secs(4);
const DNS_IDLE: Duration = Duration::from_secs(10);
const PROBE: &[u8; 17] = &[0, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 1];
const CACHE_ENTRIES: usize = 512;
const CACHE_MAX_TTL: u32 = 300;
const CACHE_MAX_REPLY: usize = 4096;

struct CachedReply {
    received_at: Instant,
    expires_at: Instant,
    message: Message,
}

#[derive(Default)]
struct Cache(HashMap<Vec<u8>, CachedReply>);

impl Cache {
    fn get(&mut self, key: &[u8], id: u16, now: Instant) -> Option<Vec<u8>> {
        let entry = self.0.get(key)?;
        if now >= entry.expires_at {
            self.0.remove(key);
            return None;
        }
        let age = now.duration_since(entry.received_at).as_secs() as u32;
        let mut reply = entry.message.clone();
        reply.metadata.id = id;
        for record in &mut reply.answers {
            record.ttl = record.ttl.min(CACHE_MAX_TTL).saturating_sub(age);
        }
        reply.to_vec().ok()
    }

    fn insert(&mut self, key: &[u8], wire_len: usize, message: Message, now: Instant) {
        if wire_len > CACHE_MAX_REPLY
            || !is_complete_noerror(&message)
            || !message.authorities.is_empty()
            || !message.additionals.is_empty()
            || !simple_edns(&message)
            || !has_cacheable_owners(&message)
        {
            return;
        }
        // A nonzero DNS TTL is already at least one second. Never extend a
        // short authoritative TTL, and never cache a zero-TTL or empty answer.
        let Some(ttl) = message.answers.iter().map(|record| record.ttl).min() else {
            return;
        };
        if ttl == 0 {
            return;
        }
        if self.0.len() >= CACHE_ENTRIES
            && !self.0.contains_key(key)
            && let Some(victim) = self.0.iter().min_by_key(|(_, entry)| entry.expires_at)
        {
            let key = victim.0.clone();
            self.0.remove(&key);
        }
        self.0.insert(
            key.to_owned(),
            CachedReply {
                received_at: now,
                expires_at: now + Duration::from_secs(u64::from(ttl.min(CACHE_MAX_TTL))),
                message,
            },
        );
    }
}

fn cacheable_type(kind: RecordType) -> bool {
    matches!(kind, RecordType::A | RecordType::AAAA | RecordType::CNAME)
}

fn is_complete_noerror(reply: &Message) -> bool {
    reply.metadata.response_code == ResponseCode::NoError && !reply.metadata.truncation
}

fn has_cacheable_owners(reply: &Message) -> bool {
    let [question] = reply.queries.as_slice() else {
        return false;
    };
    // Each owner has either one distinct CNAME target or address records.
    // Index by owner so records may arrive in any wire order.
    let mut owners = HashMap::new();
    for record in &reply.answers {
        if record.dns_class != DNSClass::IN {
            return false;
        }
        let target = match &record.data {
            RData::CNAME(name) => Some(&name.0),
            RData::A(_) | RData::AAAA(_) => None,
            _ => return false,
        };
        if owners
            .insert(&record.name, target)
            .is_some_and(|previous| previous != target)
        {
            return false;
        }
    }

    let mut owner = question.name();
    // Every owner must be reached from the question. A chain may end with a
    // CNAME whose target has no record here, but it may never revisit an owner.
    for visited in 0..=owners.len() {
        match owners.get(owner) {
            Some(Some(target)) => owner = target,
            Some(None) => return visited + 1 == owners.len(),
            None => return visited != 0 && visited == owners.len(),
        }
    }
    false
}

fn simple_edns(message: &Message) -> bool {
    message
        .edns
        .as_ref()
        .is_none_or(|edns| edns.version() == 0 && edns.options().options.is_empty())
}

struct PooledStream {
    resolver: usize,
    stream: TcpStream,
}

#[derive(Default)]
pub(crate) struct Pool {
    lanes: [Mutex<Option<PooledStream>>; 2],
    // Zero starts at resolver index 0 without a verified route. Otherwise this
    // is the index plus one, including when admission verified resolver 0.
    preferred: AtomicUsize,
    cache: parking_lot::Mutex<Cache>,
}

impl Pool {
    pub(crate) fn set_preferred(&self, index: usize) {
        self.preferred.store(index + 1, Ordering::Relaxed);
    }

    async fn acquire(&self) -> MutexGuard<'_, Option<PooledStream>> {
        let [first, second] = &self.lanes;
        if let Ok(lane) = first.try_lock() {
            return lane;
        }
        if let Ok(lane) = second.try_lock() {
            return lane;
        }
        tokio::select! {
            lane = first.lock() => lane,
            lane = second.lock() => lane,
        }
    }

    async fn exchange(
        &self,
        proxy: &ProxyConfig,
        wire: &[u8],
        query: &Message,
        activity: &Activity,
        deadline: Instant,
    ) -> io::Result<(Vec<u8>, Message)> {
        let mut lane = self.acquire().await;
        let mut tracked = activity.track();
        tracked.waiting();
        let mut demoted_resolver = None;
        // The socket lives in this future until we receive and validate the
        // entire reply. Cancellation or timeout therefore cannot leave partial
        // DNS frames in an idle socket.
        if let Some(PooledStream { resolver, stream }) = lane.take() {
            let now = Instant::now();
            if now < deadline {
                let remaining = deadline - now;
                let hedge_at = now + REUSE_HEDGE_DELAY.min(remaining / 2);
                let mut reuse_stream = Some(stream);
                enum ReuseOutcome {
                    Reused(Vec<u8>, Message),
                    HedgedFallback(usize, TcpStream, Vec<u8>, Message),
                    Phase2Failed,
                    RetryCurrent,
                    DemoteResolver,
                }
                let outcome = {
                    let reuse_fut = async {
                        let stream = reuse_stream.as_mut().expect("pooled stream");
                        let answer = query_resolver(stream, wire).await?;
                        let reply = validate_reply(&answer, query)?;
                        Ok::<_, io::Error>((answer, reply))
                    };
                    tokio::pin!(reuse_fut);
                    let hedge_sleep = tokio::time::sleep_until(hedge_at);
                    tokio::pin!(hedge_sleep);

                    // Phase 1: give the pooled socket an exclusive head start so healthy
                    // low/medium-RTT paths avoid extra dials.
                    let phase1 = tokio::select! {
                        biased;
                        result = &mut reuse_fut => Some(result),
                        () = &mut hedge_sleep => None,
                    };
                    match phase1 {
                        Some(Ok((answer, reply))) => ReuseOutcome::Reused(answer, reply),
                        Some(Err(error))
                            if matches!(
                                error.kind(),
                                io::ErrorKind::UnexpectedEof
                                    | io::ErrorKind::BrokenPipe
                                    | io::ErrorKind::ConnectionReset
                                    | io::ErrorKind::ConnectionAborted
                            ) =>
                        {
                            // Idle resolvers may close a lane. Reopen through the
                            // current preferred resolver, then try the rest if needed.
                            ReuseOutcome::RetryCurrent
                        }
                        Some(Err(_)) => {
                            // A malformed/unexpected reply on a reused lane discards the
                            // socket and fails over to a backup resolver first.
                            ReuseOutcome::DemoteResolver
                        }
                        None => {
                            // Phase 2: keep the slow reused lane in flight up to `deadline`
                            // while hedging fresh fallback resolver(s) concurrently so
                            // high-RTT retransmits still succeed without ServFail while
                            // blackholed pooled sockets fail over cleanly.
                            let fallback_fut =
                                self.dial_fresh(proxy, wire, query, deadline, Some(resolver));
                            tokio::pin!(fallback_fut);
                            let mut reuse_done = false;
                            let mut fallback_done = false;
                            let mut phase2 = ReuseOutcome::Phase2Failed;
                            while !reuse_done || !fallback_done {
                                tokio::select! {
                                    biased;
                                    result = &mut reuse_fut, if !reuse_done => {
                                        reuse_done = true;
                                        if let Ok((answer, reply)) = result {
                                            phase2 = ReuseOutcome::Reused(answer, reply);
                                            break;
                                        }
                                    }
                                    result = &mut fallback_fut, if !fallback_done => {
                                        fallback_done = true;
                                        if let Ok((index, stream, answer, reply)) = result {
                                            phase2 = ReuseOutcome::HedgedFallback(
                                                index, stream, answer, reply,
                                            );
                                            break;
                                        }
                                    }
                                }
                            }
                            phase2
                        }
                    }
                };
                match outcome {
                    ReuseOutcome::Reused(answer, reply) => {
                        let stream = reuse_stream.take().expect("pooled stream");
                        *lane = Some(PooledStream { resolver, stream });
                        tracked.received();
                        return Ok((answer, reply));
                    }
                    ReuseOutcome::HedgedFallback(index, stream, answer, reply) => {
                        if let Some(old) = reuse_stream.take() {
                            socks5::clear_linger(&old);
                        }
                        self.set_preferred(index);
                        *lane = Some(PooledStream {
                            resolver: index,
                            stream,
                        });
                        tracked.received();
                        return Ok((answer, reply));
                    }
                    ReuseOutcome::Phase2Failed => {
                        if let Some(old) = reuse_stream.take() {
                            socks5::clear_linger(&old);
                        }
                        return Err(io::Error::other(
                            "no TCP DNS resolver replied through the proxy",
                        ));
                    }
                    ReuseOutcome::RetryCurrent => {
                        if let Some(old) = reuse_stream.take() {
                            socks5::clear_linger(&old);
                        }
                    }
                    ReuseOutcome::DemoteResolver => {
                        if let Some(old) = reuse_stream.take() {
                            socks5::clear_linger(&old);
                        }
                        demoted_resolver = Some(resolver);
                    }
                }
            } else {
                socks5::clear_linger(&stream);
            }
        }
        let (index, stream, answer, reply) = self
            .dial_fresh(proxy, wire, query, deadline, demoted_resolver)
            .await?;
        self.set_preferred(index);
        *lane = Some(PooledStream {
            resolver: index,
            stream,
        });
        tracked.received();
        Ok((answer, reply))
    }

    async fn dial_fresh(
        &self,
        proxy: &ProxyConfig,
        wire: &[u8],
        query: &Message,
        deadline: Instant,
        demoted_resolver: Option<usize>,
    ) -> io::Result<(usize, TcpStream, Vec<u8>, Message)> {
        let preferred = self.preferred.load(Ordering::Relaxed).checked_sub(1);
        let demoted =
            demoted_resolver.is_some_and(|failed| preferred == Some(failed) || preferred.is_none());
        let start = if demoted {
            (demoted_resolver.expect("demoted resolver") + 1) % TCP_DNS_RESOLVERS.len()
        } else {
            preferred.unwrap_or(0)
        };
        for offset in 0..TCP_DNS_RESOLVERS.len() {
            let now = Instant::now();
            if now >= deadline {
                break;
            }
            let remaining = deadline - now;
            let index = (start + offset) % TCP_DNS_RESOLVERS.len();
            let target = TCP_DNS_RESOLVERS[index];
            let share = remaining / (TCP_DNS_RESOLVERS.len() - offset) as u32;
            let budget = if offset == 0 && preferred.is_some() && !demoted {
                remaining.min(PREFERRED_BUDGET)
            } else if target.port() == 443 {
                remaining.min(share.max(PORT_443_BUDGET))
            } else if offset == 0 && demoted {
                remaining.min(share.max(remaining / 2))
            } else if start <= index && index < PORT_53_CANDIDATES {
                // Reserve four seconds for the first :443 path while dialing
                // unverified :53 candidates that precede it in the rotation.
                let before_443 = (PORT_53_CANDIDATES - index) as u32;
                share.min(remaining.saturating_sub(PORT_443_BUDGET) / before_443)
            } else {
                share
            };
            if budget.is_zero() {
                continue;
            }
            let attempt_deadline = now + budget;
            let attempt = async {
                let mut stream = socks5::connect_until(proxy, target, attempt_deadline)
                    .await
                    .map_err(io::Error::other)?;
                let result = match query_resolver(&mut stream, wire).await {
                    Ok(answer) => validate_reply(&answer, query).map(|reply| (answer, reply)),
                    Err(error) => Err(error),
                };
                match result {
                    Ok((answer, reply)) => Ok((stream, answer, reply)),
                    Err(error) => {
                        socks5::clear_linger(&stream);
                        Err(error)
                    }
                }
            };
            if let Ok(Ok((stream, answer, reply))) = timeout_at(attempt_deadline, attempt).await {
                return Ok((index, stream, answer, reply));
            }
        }
        Err(io::Error::other(
            "no TCP DNS resolver replied through the proxy",
        ))
    }

    pub(crate) async fn udp(
        &self,
        proxy: &ProxyConfig,
        wire: &[u8],
        mtu: usize,
        activity: &Activity,
    ) -> Option<Vec<u8>> {
        let query = parse_query(wire)?;
        let answer = self.answer(proxy, wire, &query, activity).await?;
        let udp_limit = query
            .edns
            .as_ref()
            .map_or(512, |edns| usize::from(edns.max_payload()).max(512));
        if answer.len() > mtu.min(udp_limit) {
            return local_reply(&query, true);
        }
        Some(answer)
    }

    pub(crate) async fn tcp(
        &self,
        proxy: &ProxyConfig,
        mut guest: impl AsyncReadExt + AsyncWriteExt + Unpin,
        activity: &Activity,
    ) -> io::Result<()> {
        while let Ok(Ok(wire)) = timeout(DNS_IDLE, read_message(&mut guest)).await {
            let Some(query) = parse_query(&wire) else {
                continue;
            };
            if let Some(answer) = self.answer(proxy, &wire, &query, activity).await {
                write_message(&mut guest, &answer).await?;
            }
        }
        Ok(())
    }

    async fn answer(
        &self,
        proxy: &ProxyConfig,
        wire: &[u8],
        query: &Message,
        activity: &Activity,
    ) -> Option<Vec<u8>> {
        // Preserve the question spelling, flags and EDNS negotiation as part of
        // the key. Only the transaction ID is local to the individual request.
        let q = &query.queries[0];
        let key = (wire.len() <= 512
            && q.query_class() == DNSClass::IN
            && cacheable_type(q.query_type())
            && simple_edns(query))
        .then_some(&wire[2..]);
        if let Some(key) = key
            && let Some(answer) = self
                .cache
                .lock()
                .get(key, query.metadata.id, Instant::now())
        {
            return Some(answer);
        }
        let started = Instant::now();
        let deadline = started + DNS_TIMEOUT;
        match timeout_at(
            deadline,
            self.exchange(proxy, wire, query, activity, deadline),
        )
        .await
        {
            Ok(Ok((answer, reply))) => {
                if let Some(key) = key {
                    self.cache
                        .lock()
                        .insert(key, answer.len(), reply, Instant::now());
                }
                Some(answer)
            }
            _ => {
                if started.elapsed() < activity.fast_fail_max_age() {
                    activity.record_fast_failure();
                }
                local_reply(query, false)
            }
        }
    }
}

pub(crate) async fn probe(stream: &mut TcpStream, id: u16) -> bool {
    async {
        let mut wire = *PROBE;
        wire[..2].copy_from_slice(&id.to_be_bytes());
        let query = parse_query(&wire).ok_or_else(|| io::Error::other("invalid health query"))?;
        let answer = query_resolver(stream, &wire).await?;
        validate_probe_reply(&answer, &query)
    }
    .await
    .is_ok()
}

fn validate_probe_reply(wire: &[u8], query: &Message) -> io::Result<()> {
    if !is_complete_noerror(&validate_reply(wire, query)?) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "DNS health reply failed or was truncated",
        ));
    }
    Ok(())
}

fn parse_query(wire: &[u8]) -> Option<Message> {
    let query = Message::from_vec(wire).ok()?;
    if query.metadata.message_type != MessageType::Query
        || query.metadata.op_code != OpCode::Query
        || query.queries.len() != 1
        || !query.answers.is_empty()
        || !query.authorities.is_empty()
        || !query.additionals.is_empty()
    {
        return None;
    }
    Some(query)
}

fn validate_reply(wire: &[u8], query: &Message) -> io::Result<Message> {
    let reply = Message::from_vec(wire).map_err(io::Error::other)?;
    if reply.metadata.message_type != MessageType::Response
        || reply.metadata.op_code != OpCode::Query
        || reply.metadata.id != query.metadata.id
        || reply.queries != query.queries
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "DNS reply does not match query",
        ));
    }
    Ok(reply)
}

fn local_reply(query: &Message, truncated: bool) -> Option<Vec<u8>> {
    let mut reply = Message::error_msg(
        query.metadata.id,
        OpCode::Query,
        if truncated {
            hickory_proto::op::ResponseCode::NoError
        } else {
            hickory_proto::op::ResponseCode::ServFail
        },
    );
    reply.metadata.recursion_desired = query.metadata.recursion_desired;
    reply.metadata.recursion_available = true;
    reply.metadata.truncation = truncated;
    reply.queries.clone_from(&query.queries);
    reply.to_vec().ok()
}

async fn query_resolver(stream: &mut TcpStream, wire: &[u8]) -> io::Result<Vec<u8>> {
    write_message(stream, wire).await?;
    read_message(stream).await
}

async fn read_message(reader: &mut (impl AsyncReadExt + Unpin)) -> io::Result<Vec<u8>> {
    let len = usize::from(reader.read_u16().await?);
    if len < HEADER_LEN {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "short DNS message",
        ));
    }
    let mut wire = vec![0; len];
    reader.read_exact(&mut wire).await?;
    Ok(wire)
}

async fn write_message(writer: &mut (impl AsyncWriteExt + Unpin), wire: &[u8]) -> io::Result<()> {
    let len = u16::try_from(wire.len()).map_err(io::Error::other)?;
    writer.write_u16(len).await?;
    writer.write_all(wire).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use hickory_proto::{
        op::Query,
        rr::{
            Name, Record,
            rdata::{A, AAAA, CNAME},
        },
    };

    #[test]
    fn probe_rejects_matching_errors_and_truncated_replies() {
        let query = parse_query(PROBE).unwrap();
        let mut reply = query.clone().into_response();
        assert!(validate_probe_reply(&reply.to_vec().unwrap(), &query).is_ok());

        for (code, truncated) in [
            (ResponseCode::ServFail, false),
            (ResponseCode::NXDomain, false),
            (ResponseCode::Refused, false),
            (ResponseCode::NoError, true),
        ] {
            reply.metadata.response_code = code;
            reply.metadata.truncation = truncated;
            let wire = reply.to_vec().unwrap();
            assert!(validate_reply(&wire, &query).is_ok());
            assert!(validate_probe_reply(&wire, &query).is_err());
        }
    }

    #[test]
    fn cache_accepts_only_owners_in_a_single_query_chain() {
        let question = Name::from_ascii("query.example.").unwrap();
        let middle = Name::from_ascii("middle.example.").unwrap();
        let origin = Name::from_ascii("origin.example.").unwrap();
        let foreign = Name::from_ascii("foreign.example.").unwrap();
        let a = |name| Record::from_rdata(name, 60, RData::A(A::new(1, 1, 1, 1)));
        let cname = |name, target| Record::from_rdata(name, 60, RData::CNAME(CNAME(target)));
        let mut query = Message::new(1, MessageType::Query, OpCode::Query);
        query.add_query(Query::query(question.clone(), RecordType::A));
        let reply = query.into_response();
        let now = Instant::now();

        for (records, accepted) in [
            (vec![a(question.clone())], true),
            (vec![a(foreign.clone())], false),
            (vec![a(question.clone()), a(foreign.clone())], false),
            (
                vec![
                    a(origin.clone()),
                    cname(middle.clone(), origin.clone()),
                    cname(question.clone(), middle.clone()),
                ],
                true,
            ),
            (
                vec![cname(question.clone(), middle.clone()), a(origin.clone())],
                false,
            ),
            (vec![cname(question.clone(), middle.clone())], true),
            (
                vec![
                    cname(question.clone(), middle.clone()),
                    cname(middle.clone(), question.clone()),
                ],
                false,
            ),
            (
                vec![
                    cname(question.clone(), middle.clone()),
                    cname(question.clone(), origin),
                ],
                false,
            ),
            (vec![cname(question.clone(), middle), a(question)], false),
        ] {
            let mut answer = reply.clone();
            answer.answers = records;
            let mut cache = Cache::default();
            cache.insert(b"key", answer.to_vec().unwrap().len(), answer, now);
            assert_eq!(cache.get(b"key", 2, now).is_some(), accepted);
        }
    }

    #[test]
    fn caches_only_positive_answers_and_ages_their_ttl() {
        let name = Name::from_ascii("cached.example.").unwrap();
        let origin = Name::from_ascii("origin.example.").unwrap();
        let mut query = Message::new(1, MessageType::Query, OpCode::Query);
        query.add_query(Query::query(name.clone(), RecordType::AAAA));
        let mut answer = query.into_response();
        answer.add_answer(Record::from_rdata(
            name,
            60,
            RData::CNAME(CNAME(origin.clone())),
        ));
        answer.add_answer(Record::from_rdata(
            origin,
            900,
            RData::AAAA(AAAA("2001:4860::1".parse().unwrap())),
        ));
        let now = Instant::now();
        let mut cache = Cache::default();
        for rcode in [
            ResponseCode::ServFail,
            ResponseCode::NXDomain,
            ResponseCode::Refused,
        ] {
            let mut failed = answer.clone();
            failed.metadata.response_code = rcode;
            cache.insert(b"key", 80, failed, now);
            assert!(cache.get(b"key", 2, now).is_none());
        }
        let mut zero_ttl = answer.clone();
        zero_ttl.answers[0].ttl = 0;
        cache.insert(b"key", 80, zero_ttl, now);
        assert!(cache.get(b"key", 2, now).is_none());
        cache.insert(b"key", 80, answer, now);
        let hit = cache
            .get(b"key", 42, now + Duration::from_secs(30))
            .unwrap();
        let reply = Message::from_vec(&hit).unwrap();
        assert_eq!(reply.metadata.id, 42);
        assert_eq!(reply.answers[0].ttl, 30);
        assert_eq!(reply.answers[1].ttl, 270);
        assert!(
            cache
                .get(b"key", 43, now + Duration::from_secs(60))
                .is_none()
        );
    }

    async fn start_mock_socks5_dns(
        mode: &'static str,
    ) -> (ProxyConfig, tokio::task::JoinHandle<()>) {
        use std::net::{Ipv4Addr, SocketAddr, SocketAddrV4};
        use std::sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        };
        use tokio::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let SocketAddr::V4(endpoint) = listener.local_addr().unwrap() else {
            unreachable!()
        };
        let primary_queries = Arc::new(AtomicUsize::new(0));
        let task = tokio::spawn(async move {
            loop {
                let Ok((mut socket, _)) = listener.accept().await else {
                    break;
                };
                let primary_queries = Arc::clone(&primary_queries);
                tokio::spawn(async move {
                    let mut greeting = [0u8; 3];
                    if socket.read_exact(&mut greeting).await.is_err() {
                        return;
                    }
                    if socket.write_all(&[5, 0]).await.is_err() {
                        return;
                    }
                    let mut req = [0u8; 10];
                    if socket.read_exact(&mut req).await.is_err() {
                        return;
                    }
                    let dst = SocketAddrV4::new(
                        Ipv4Addr::new(req[4], req[5], req[6], req[7]),
                        u16::from_be_bytes([req[8], req[9]]),
                    );
                    if mode == "slow_primary_only" && dst != TCP_DNS_RESOLVERS[0] {
                        let _ = socket.write_all(&[5, 2, 0, 1, 0, 0, 0, 0, 0, 0]).await;
                        return;
                    }
                    if socket
                        .write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0])
                        .await
                        .is_err()
                    {
                        return;
                    }
                    while let Ok(wire) = read_message(&mut socket).await {
                        let query = Message::from_vec(&wire).unwrap();
                        if dst == TCP_DNS_RESOLVERS[0] {
                            let n = primary_queries.fetch_add(1, Ordering::SeqCst);
                            if n >= 1 {
                                if mode == "blackhole" {
                                    // Hold socket open silently without replying.
                                    let _ = socket.read_u8().await;
                                    return;
                                } else if mode == "invalid_reply" {
                                    let mut bad = query.into_response();
                                    bad.metadata.id = bad.metadata.id.wrapping_add(1);
                                    let bad_wire = bad.to_vec().unwrap();
                                    let _ = write_message(&mut socket, &bad_wire).await;
                                    return;
                                } else if mode == "slow_primary_only" {
                                    // Reply past the hedge head-start (600ms on a 1200ms deadline)
                                    // but before the overall deadline.
                                    tokio::time::sleep(Duration::from_millis(800)).await;
                                }
                            }
                        }
                        let mut answer = query.into_response();
                        let name = answer.queries[0].name().clone();
                        answer.add_answer(Record::from_rdata(
                            name,
                            60,
                            RData::A(A::new(
                                203,
                                0,
                                113,
                                if dst == TCP_DNS_RESOLVERS[0] { 1 } else { 2 },
                            )),
                        ));
                        let out = answer.to_vec().unwrap();
                        if write_message(&mut socket, &out).await.is_err() {
                            return;
                        }
                    }
                });
            }
        });
        (
            ProxyConfig {
                endpoint,
                auth: None,
            },
            task,
        )
    }

    fn make_query(id: u16, host: &str) -> (Vec<u8>, Message) {
        let mut msg = Message::new(id, MessageType::Query, OpCode::Query);
        msg.add_query(Query::query(Name::from_ascii(host).unwrap(), RecordType::A));
        let wire = msg.to_vec().unwrap();
        let parsed = parse_query(&wire).unwrap();
        (wire, parsed)
    }

    #[tokio::test]
    async fn pooled_socket_timeout_discards_and_fails_over_to_backup_resolver() {
        let (proxy, server) = start_mock_socks5_dns("blackhole").await;
        let pool = Pool::default();
        pool.set_preferred(0);
        let activity = Activity::new(
            std::sync::Arc::new(tokio::sync::Notify::new()),
            crate::health::PRODUCTION.stall,
        );

        let (w1, q1) = make_query(1, "first.example.");
        let (_, r1) = pool
            .exchange(
                &proxy,
                &w1,
                &q1,
                &activity,
                Instant::now() + Duration::from_secs(2),
            )
            .await
            .expect("first query populates pooled lane");
        assert_eq!(
            r1.answers[0].data,
            RData::A(A::new(203, 0, 113, 1)),
            "first query should hit primary"
        );

        let (w2, q2) = make_query(2, "second.example.");
        let deadline = Instant::now() + Duration::from_millis(1200);
        let (_, r2) = timeout_at(
            deadline,
            pool.exchange(&proxy, &w2, &q2, &activity, deadline),
        )
        .await
        .expect("pooled failover must finish before total deadline")
        .expect("blackholed pooled socket should hedge and fail over to backup");
        assert_eq!(
            r2.answers[0].data,
            RData::A(A::new(203, 0, 113, 2)),
            "second query should fail over to backup resolver"
        );
        server.abort();
    }

    #[tokio::test]
    async fn pooled_socket_slow_reply_after_hedge_still_succeeds_without_servfail() {
        let (proxy, server) = start_mock_socks5_dns("slow_primary_only").await;
        let pool = Pool::default();
        pool.set_preferred(0);
        let activity = Activity::new(
            std::sync::Arc::new(tokio::sync::Notify::new()),
            crate::health::PRODUCTION.stall,
        );

        let (w1, q1) = make_query(20, "first.example.");
        let (_, r1) = pool
            .exchange(
                &proxy,
                &w1,
                &q1,
                &activity,
                Instant::now() + Duration::from_secs(2),
            )
            .await
            .expect("first query populates pooled lane");
        assert_eq!(r1.answers[0].data, RData::A(A::new(203, 0, 113, 1)));

        // Query #2 replies on the reused lane at 800ms (> 600ms hedge delay, < 1200ms deadline)
        // while backup resolvers reject connections: hedging must keep the reused lane alive
        // and return its valid answer instead of dropping it at the hedge delay.
        let (w2, q2) = make_query(21, "second.example.");
        let deadline = Instant::now() + Duration::from_millis(1200);
        let (_, r2) = timeout_at(
            deadline,
            pool.exchange(&proxy, &w2, &q2, &activity, deadline),
        )
        .await
        .expect("slow reused lane must finish before deadline")
        .expect("slow-but-healthy reused lane must succeed after hedge delay");
        assert_eq!(r2.answers[0].data, RData::A(A::new(203, 0, 113, 1)));
        server.abort();
    }

    #[tokio::test]
    async fn pooled_socket_invalid_reply_discards_and_fails_over_to_backup_resolver() {
        let (proxy, server) = start_mock_socks5_dns("invalid_reply").await;
        let pool = Pool::default();
        pool.set_preferred(0);
        let activity = Activity::new(
            std::sync::Arc::new(tokio::sync::Notify::new()),
            crate::health::PRODUCTION.stall,
        );

        let (w1, q1) = make_query(10, "first.example.");
        pool.exchange(
            &proxy,
            &w1,
            &q1,
            &activity,
            Instant::now() + Duration::from_secs(2),
        )
        .await
        .expect("first query populates pooled lane");

        let (w2, q2) = make_query(11, "second.example.");
        let (_, r2) = pool
            .exchange(
                &proxy,
                &w2,
                &q2,
                &activity,
                Instant::now() + Duration::from_secs(2),
            )
            .await
            .expect("corrupted pooled reply should discard socket and fail over to backup");
        assert_eq!(r2.answers[0].data, RData::A(A::new(203, 0, 113, 2)));
        server.abort();
    }

    #[tokio::test]
    async fn retired_pooled_dns_socket_sends_fin_while_dropped_pool_sends_rst() {
        use std::net::{Ipv4Addr, SocketAddr, SocketAddrV4};
        use std::sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        };
        use tokio::net::TcpListener;
        use tokio::sync::mpsc;

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let SocketAddr::V4(endpoint) = listener.local_addr().unwrap() else {
            unreachable!()
        };
        let (close_tx, mut close_rx) = mpsc::unbounded_channel::<(SocketAddrV4, bool)>();
        let primary_queries = Arc::new(AtomicUsize::new(0));
        let server = tokio::spawn(async move {
            loop {
                let Ok((mut socket, _)) = listener.accept().await else {
                    break;
                };
                let close_tx = close_tx.clone();
                let primary_queries = Arc::clone(&primary_queries);
                tokio::spawn(async move {
                    let mut greeting = [0u8; 3];
                    if socket.read_exact(&mut greeting).await.is_err() {
                        return;
                    }
                    if socket.write_all(&[5, 0]).await.is_err() {
                        return;
                    }
                    let mut req = [0u8; 10];
                    if socket.read_exact(&mut req).await.is_err() {
                        return;
                    }
                    let dst = SocketAddrV4::new(
                        Ipv4Addr::new(req[4], req[5], req[6], req[7]),
                        u16::from_be_bytes([req[8], req[9]]),
                    );
                    if socket
                        .write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0])
                        .await
                        .is_err()
                    {
                        return;
                    }
                    loop {
                        match read_message(&mut socket).await {
                            Ok(wire) => {
                                let query = Message::from_vec(&wire).unwrap();
                                if dst == TCP_DNS_RESOLVERS[0]
                                    && primary_queries.fetch_add(1, Ordering::SeqCst) == 1
                                {
                                    // Return a mismatched ID so the pool retires this lane,
                                    // then keep reading to observe FIN vs RST from the client.
                                    let mut bad = query.into_response();
                                    bad.metadata.id = bad.metadata.id.wrapping_add(1);
                                    let _ =
                                        write_message(&mut socket, &bad.to_vec().unwrap()).await;
                                    continue;
                                }
                                let mut answer = query.into_response();
                                let name = answer.queries[0].name().clone();
                                answer.add_answer(Record::from_rdata(
                                    name,
                                    60,
                                    RData::A(A::new(203, 0, 113, 1)),
                                ));
                                let out = answer.to_vec().unwrap();
                                if write_message(&mut socket, &out).await.is_err() {
                                    return;
                                }
                            }
                            Err(err) => {
                                let is_rst = err.kind() == io::ErrorKind::ConnectionReset;
                                let _ = close_tx.send((dst, is_rst));
                                return;
                            }
                        }
                    }
                });
            }
        });

        let proxy = ProxyConfig {
            endpoint,
            auth: None,
        };
        let pool = Pool::default();
        pool.set_preferred(0);
        let activity = Activity::new(
            Arc::new(tokio::sync::Notify::new()),
            crate::health::PRODUCTION.stall,
        );

        let (w1, q1) = make_query(30, "first.example.");
        pool.exchange(
            &proxy,
            &w1,
            &q1,
            &activity,
            Instant::now() + Duration::from_secs(2),
        )
        .await
        .expect("first query populates primary lane");

        // Second query gets mismatched ID on primary lane -> retires primary cleanly (FIN)
        // and fails over to backup resolver (which stays pooled).
        let (w2, q2) = make_query(31, "second.example.");
        pool.exchange(
            &proxy,
            &w2,
            &q2,
            &activity,
            Instant::now() + Duration::from_secs(2),
        )
        .await
        .expect("second query fails over cleanly");

        let (retired_dst, retired_rst) = timeout(Duration::from_secs(2), close_rx.recv())
            .await
            .expect("retired socket close event")
            .unwrap();
        assert_eq!(retired_dst, TCP_DNS_RESOLVERS[0]);
        assert!(
            !retired_rst,
            "ordinarily retired pooled DNS socket must send FIN, not RST"
        );

        // Dropping the pool directly (revocation) must still RST the active pooled lane.
        drop(pool);
        let (revoked_dst, revoked_rst) = timeout(Duration::from_secs(2), close_rx.recv())
            .await
            .expect("revoked socket close event")
            .unwrap();
        assert_eq!(revoked_dst, TCP_DNS_RESOLVERS[1]);
        assert!(
            revoked_rst,
            "revoked/dropped DNS pool must still RST pooled upstream sockets"
        );

        server.abort();
    }
}
