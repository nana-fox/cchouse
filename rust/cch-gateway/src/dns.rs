// Adapted and modified for cchouse S1 from Claude Manager cm-netstack. See MODIFICATIONS.md.
//! DNS-over-TCP exchange and wire validation adapted from cm-netstack's DNS modules.
//! Each gateway generation owns its guest DNS sockets. There are no background
//! pool tasks. Health probes independently exercise a fresh SOCKS5 connection.

use std::{
    collections::HashMap,
    future::poll_fn,
    io,
    net::{IpAddr, Ipv4Addr},
    sync::atomic::{AtomicUsize, Ordering},
    task::Poll,
    time::Duration,
};

use hickory_proto::{
    op::{Message, MessageType, OpCode, Query, ResponseCode},
    rr::{DNSClass, Name, RData, RecordType},
};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::sync::{Mutex, MutexGuard};
use tokio::time::{Instant, timeout, timeout_at};

use crate::{
    activity::Activity,
    config::{ProxyConfig, TCP_DNS_RESOLVERS},
    policy, socks5,
};

const HEADER_LEN: usize = 12;
const DNS_TIMEOUT: Duration = Duration::from_secs(8);
const REUSE_HEDGE_DELAY: Duration = Duration::from_millis(2_500);
const PREFERRED_BUDGET: Duration = Duration::from_secs(5);
const PORT_443_BUDGET: Duration = Duration::from_secs(4);
const DNS_IDLE: Duration = Duration::from_secs(10);
pub(crate) const CHECK_NAME: &str = "www.gstatic.com.";
const CACHE_ENTRIES: usize = 512;
const CACHE_MAX_TTL: u32 = 300;
const CACHE_MAX_REPLY: usize = 4096;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ProbeOutcome {
    Ok,
    Transient,
    FatalHijack(IpAddr),
}

#[derive(Debug)]
pub(crate) enum DnsReply {
    Reply(Vec<u8>),
    Drop,
    FatalAuth,
}

#[derive(Debug)]
pub(crate) enum TcpDnsError {
    Io,
    FatalAuth,
}

impl From<io::Error> for TcpDnsError {
    fn from(_error: io::Error) -> Self {
        Self::Io
    }
}

#[derive(Debug)]
enum ExchangeError {
    Transient(io::Error),
    ReservedAddress(IpAddr),
    FatalAuth,
}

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
            || find_reserved_ip(&message).is_some()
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
    // Bitmask of resolver indices verified by this generation's admission.
    // Unverified resolvers are never dialed, reused, hedged, or fallen back to.
    allowed_mask: AtomicUsize,
    // Zero starts at resolver index 0 without a verified route. Otherwise this
    // is the index plus one, including when admission verified resolver 0.
    preferred: AtomicUsize,
    cache: parking_lot::Mutex<Cache>,
}

impl Pool {
    pub(crate) fn allow_resolver(&self, index: usize) {
        if index < TCP_DNS_RESOLVERS.len() {
            self.allowed_mask.fetch_or(1 << index, Ordering::Release);
        }
    }

    pub(crate) fn set_preferred(&self, index: usize) {
        if index < TCP_DNS_RESOLVERS.len() {
            self.preferred.store(index + 1, Ordering::Relaxed);
        }
    }

    #[cfg(test)]
    pub(crate) fn allow_all_for_test(&self) {
        self.allowed_mask
            .store((1 << TCP_DNS_RESOLVERS.len()) - 1, Ordering::Release);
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
    ) -> Result<(Vec<u8>, Message), ExchangeError> {
        let mut lane = self.acquire().await;
        let mut tracked = activity.track();
        tracked.waiting();
        let mut demoted_resolver = None;
        // The socket lives in this future until we receive and validate the
        // entire reply. Cancellation or timeout therefore cannot leave partial
        // DNS frames in an idle socket.
        if let Some(PooledStream { resolver, stream }) = lane.take() {
            let allowed = self.allowed_mask.load(Ordering::Acquire);
            if allowed & (1 << resolver) == 0 {
                socks5::clear_linger(&stream);
            } else {
                let now = Instant::now();
                if now < deadline {
                    let remaining = deadline - now;
                    let hedge_at = now + REUSE_HEDGE_DELAY.min(remaining / 2);
                    let mut reuse_stream = Some(stream);
                    enum ReuseOutcome {
                        Reused(Vec<u8>, Message),
                        HedgedFallback(usize, TcpStream, Vec<u8>, Message),
                        ReservedAddress(IpAddr),
                        FatalAuth,
                        Phase2Failed,
                        RetryCurrent,
                        DemoteResolver,
                    }
                    let outcome = {
                        let reuse_fut = async {
                            let stream = reuse_stream.as_mut().expect("pooled stream");
                            let answer = query_resolver(stream, wire)
                                .await
                                .map_err(ExchangeError::Transient)?;
                            let reply = validate_reply_checked(&answer, query)?;
                            Ok::<_, ExchangeError>((answer, reply))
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
                            Some(Err(ExchangeError::FatalAuth)) => ReuseOutcome::FatalAuth,
                            Some(Err(ExchangeError::ReservedAddress(ip))) => {
                                ReuseOutcome::ReservedAddress(ip)
                            }
                            Some(Err(ExchangeError::Transient(error)))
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
                            Some(Err(ExchangeError::Transient(_))) => {
                                // A malformed/unexpected reply on a reused lane discards the
                                // socket and fails over to a backup resolver first.
                                ReuseOutcome::DemoteResolver
                            }
                            None => {
                                // Phase 2: keep the slow reused lane in flight up to `deadline`
                                // while hedging fresh fallback resolver(s) concurrently.
                                // Poll both branches in each turn so FatalAuth and ReservedAddress
                                // always override a same-turn Ok.
                                let fallback_fut =
                                    self.dial_fresh(proxy, wire, query, deadline, Some(resolver));
                                tokio::pin!(fallback_fut);
                                let mut reuse_done = false;
                                let mut fallback_done = false;
                                poll_fn(|cx| {
                                    let mut reuse_ok = None;
                                    let mut fallback_ok = None;
                                    let mut fatal_auth = false;
                                    let mut reserved = None;

                                    if !reuse_done
                                        && let Poll::Ready(result) = reuse_fut.as_mut().poll(cx)
                                    {
                                        reuse_done = true;
                                        match result {
                                            Ok(ok) => reuse_ok = Some(ok),
                                            Err(ExchangeError::FatalAuth) => fatal_auth = true,
                                            Err(ExchangeError::ReservedAddress(ip)) => {
                                                reserved.get_or_insert(ip);
                                            }
                                            Err(ExchangeError::Transient(_)) => {}
                                        }
                                    }
                                    if !fallback_done
                                        && let Poll::Ready(result) = fallback_fut.as_mut().poll(cx)
                                    {
                                        fallback_done = true;
                                        match result {
                                            Ok(ok) => fallback_ok = Some(ok),
                                            Err(ExchangeError::FatalAuth) => fatal_auth = true,
                                            Err(ExchangeError::ReservedAddress(ip)) => {
                                                reserved.get_or_insert(ip);
                                            }
                                            Err(ExchangeError::Transient(_)) => {}
                                        }
                                    }

                                    if fatal_auth {
                                        return Poll::Ready(ReuseOutcome::FatalAuth);
                                    }
                                    if let Some(ip) = reserved {
                                        return Poll::Ready(ReuseOutcome::ReservedAddress(ip));
                                    }
                                    if let Some((answer, reply)) = reuse_ok {
                                        if let Some((_, stream, _, _)) = fallback_ok {
                                            socks5::clear_linger(&stream);
                                        }
                                        return Poll::Ready(ReuseOutcome::Reused(answer, reply));
                                    }
                                    if let Some((index, stream, answer, reply)) = fallback_ok {
                                        return Poll::Ready(ReuseOutcome::HedgedFallback(
                                            index, stream, answer, reply,
                                        ));
                                    }
                                    if reuse_done && fallback_done {
                                        return Poll::Ready(ReuseOutcome::Phase2Failed);
                                    }
                                    Poll::Pending
                                })
                                .await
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
                        ReuseOutcome::FatalAuth => {
                            // Keep SO_LINGER(0) intact on auth failure; caller revokes generation.
                            return Err(ExchangeError::FatalAuth);
                        }
                        ReuseOutcome::ReservedAddress(ip) => {
                            // Do not pool, update preference, credit activity, cache, or forward.
                            // Caller returns SERVFAIL for this business query without revoking.
                            return Err(ExchangeError::ReservedAddress(ip));
                        }
                        ReuseOutcome::Phase2Failed => {
                            if let Some(old) = reuse_stream.take() {
                                socks5::clear_linger(&old);
                            }
                            return Err(ExchangeError::Transient(io::Error::other(
                                "no TCP DNS resolver replied through the proxy",
                            )));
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
    ) -> Result<(usize, TcpStream, Vec<u8>, Message), ExchangeError> {
        let allowed = self.allowed_mask.load(Ordering::Acquire);
        let preferred = self
            .preferred
            .load(Ordering::Relaxed)
            .checked_sub(1)
            .filter(|&idx| allowed & (1 << idx) != 0);
        let demoted =
            demoted_resolver.is_some_and(|failed| preferred == Some(failed) || preferred.is_none());
        let start = if demoted {
            (demoted_resolver.expect("demoted resolver") + 1) % TCP_DNS_RESOLVERS.len()
        } else {
            preferred.unwrap_or(0)
        };
        let mut candidates = [0usize; TCP_DNS_RESOLVERS.len()];
        let mut count = 0usize;
        for offset in 0..TCP_DNS_RESOLVERS.len() {
            let index = (start + offset) % TCP_DNS_RESOLVERS.len();
            if allowed & (1 << index) != 0 {
                candidates[count] = index;
                count += 1;
            }
        }
        let candidates = &candidates[..count];
        for (offset, &index) in candidates.iter().enumerate() {
            let now = Instant::now();
            if now >= deadline {
                break;
            }
            let remaining = deadline - now;
            let target = TCP_DNS_RESOLVERS[index];
            let share = remaining / (candidates.len() - offset) as u32;
            let first_443 = candidates[offset..]
                .iter()
                .position(|&idx| TCP_DNS_RESOLVERS[idx].port() == 443);
            let budget = if offset == 0 && preferred == Some(index) && !demoted {
                remaining.min(PREFERRED_BUDGET)
            } else if target.port() == 443 {
                remaining.min(share.max(PORT_443_BUDGET))
            } else if offset == 0 && demoted {
                remaining.min(share.max(remaining / 2))
            } else if let Some(before_443) = first_443
                && before_443 > 0
            {
                // Reserve four seconds for the first verified :443 path while dialing
                // :53 candidates that precede it in the rotation.
                share.min(remaining.saturating_sub(PORT_443_BUDGET) / before_443 as u32)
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
                    .map_err(|err| {
                        if err.is_auth_failure() {
                            ExchangeError::FatalAuth
                        } else {
                            ExchangeError::Transient(io::Error::other(err))
                        }
                    })?;
                let result = match query_resolver(&mut stream, wire).await {
                    Ok(answer) => {
                        validate_reply_checked(&answer, query).map(|reply| (answer, reply))
                    }
                    Err(error) => Err(ExchangeError::Transient(error)),
                };
                match result {
                    Ok((answer, reply)) => Ok((stream, answer, reply)),
                    Err(ExchangeError::FatalAuth) => Err(ExchangeError::FatalAuth),
                    Err(ExchangeError::ReservedAddress(ip)) => {
                        // Discard without pooling, updating preference, or crediting activity.
                        Err(ExchangeError::ReservedAddress(ip))
                    }
                    Err(ExchangeError::Transient(error)) => {
                        socks5::clear_linger(&stream);
                        Err(ExchangeError::Transient(error))
                    }
                }
            };
            match timeout_at(attempt_deadline, attempt).await {
                Ok(Ok((stream, answer, reply))) => return Ok((index, stream, answer, reply)),
                Ok(Err(ExchangeError::FatalAuth)) => return Err(ExchangeError::FatalAuth),
                Ok(Err(ExchangeError::ReservedAddress(ip))) => {
                    return Err(ExchangeError::ReservedAddress(ip));
                }
                Ok(Err(ExchangeError::Transient(_))) | Err(_) => {}
            }
        }
        Err(ExchangeError::Transient(io::Error::other(
            "no TCP DNS resolver replied through the proxy",
        )))
    }

    pub(crate) async fn udp(
        &self,
        proxy: &ProxyConfig,
        wire: &[u8],
        mtu: usize,
        activity: &Activity,
    ) -> DnsReply {
        let Some(query) = parse_query(wire) else {
            return DnsReply::Drop;
        };
        let answer = match self.answer(proxy, wire, &query, activity).await {
            DnsReply::Reply(answer) => answer,
            other => return other,
        };
        let udp_limit = query
            .edns
            .as_ref()
            .map_or(512, |edns| usize::from(edns.max_payload()).max(512));
        if answer.len() > mtu.min(udp_limit) {
            return local_reply(&query, true).map_or(DnsReply::Drop, DnsReply::Reply);
        }
        DnsReply::Reply(answer)
    }

    pub(crate) async fn tcp(
        &self,
        proxy: &ProxyConfig,
        mut guest: impl AsyncReadExt + AsyncWriteExt + Unpin,
        activity: &Activity,
    ) -> Result<(), TcpDnsError> {
        while let Ok(Ok(wire)) = timeout(DNS_IDLE, read_message(&mut guest)).await {
            let Some(query) = parse_query(&wire) else {
                continue;
            };
            match self.answer(proxy, &wire, &query, activity).await {
                DnsReply::Reply(answer) => write_message(&mut guest, &answer).await?,
                DnsReply::Drop => {}
                DnsReply::FatalAuth => return Err(TcpDnsError::FatalAuth),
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
    ) -> DnsReply {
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
            return DnsReply::Reply(answer);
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
                DnsReply::Reply(answer)
            }
            Ok(Err(ExchangeError::FatalAuth)) => DnsReply::FatalAuth,
            Ok(Err(ExchangeError::ReservedAddress(_))) => {
                // Do not count business reserved-IP answers as fast failures so
                // private/ad-block hostnames cannot burn cold-confirm budgets.
                local_reply(query, false).map_or(DnsReply::Drop, DnsReply::Reply)
            }
            Ok(Err(ExchangeError::Transient(_))) | Err(_) => {
                if started.elapsed() < activity.fast_fail_max_age() {
                    activity.record_fast_failure();
                }
                local_reply(query, false).map_or(DnsReply::Drop, DnsReply::Reply)
            }
        }
    }
}

/// Full admission equivalence check reusing a single candidate TCP connection:
/// fixed public name `A` (requiring an associated public IPv4 / CNAME chain)
/// followed by `AAAA`, checking both `answers` and `additionals` for reserved
/// IPv4/IPv6 addresses.
pub(crate) async fn admit_probe_io<S>(stream: &mut S, next_id: &mut u16) -> ProbeOutcome
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let name = Name::from_ascii(CHECK_NAME).expect("fixed DNS probe name");
    for kind in [RecordType::A, RecordType::AAAA] {
        let id = *next_id;
        *next_id = id.wrapping_add(1);
        let require_ipv4 = (kind == RecordType::A).then_some(&name);
        match exchange_probe(stream, &name, kind, id, require_ipv4).await {
            ProbeOutcome::Ok => {}
            outcome => return outcome,
        }
    }
    ProbeOutcome::Ok
}

/// Steady-state single-RTT health probe verifying fixed-name `A` resolution,
/// associated public IPv4 / CNAME chain, and absence of reserved IPv4/IPv6
/// records in both `answers` and `additionals`.
pub(crate) async fn probe_io<S>(stream: &mut S, id: u16) -> ProbeOutcome
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let name = Name::from_ascii(CHECK_NAME).expect("fixed DNS probe name");
    exchange_probe(stream, &name, RecordType::A, id, Some(&name)).await
}

async fn exchange_probe<S>(
    stream: &mut S,
    name: &Name,
    kind: RecordType,
    id: u16,
    require_ipv4: Option<&Name>,
) -> ProbeOutcome
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let mut query = Message::new(id, MessageType::Query, OpCode::Query);
    query.metadata.recursion_desired = true;
    query.add_query(Query::query(name.clone(), kind));
    let Ok(wire) = query.to_vec() else {
        return ProbeOutcome::Transient;
    };
    let Ok(answer) = query_resolver(stream, &wire).await else {
        return ProbeOutcome::Transient;
    };
    validate_probe_reply(&answer, &query, require_ipv4)
}

pub(crate) fn find_reserved_ip(reply: &Message) -> Option<IpAddr> {
    reply
        .answers
        .iter()
        .chain(&reply.additionals)
        .find_map(|record| match &record.data {
            RData::A(addr) => {
                let ip = IpAddr::V4(addr.0);
                policy::is_reserved_ip(ip).then_some(ip)
            }
            RData::AAAA(addr) => {
                let ip = IpAddr::V6(addr.0);
                policy::is_reserved_ip(ip).then_some(ip)
            }
            _ => None,
        })
}

fn ipv4_answer<'a>(reply: &'a Message, mut owner: &'a Name) -> Result<Option<Ipv4Addr>, IpAddr> {
    // Follow only the requested name and its CNAME targets, with a bound on cycles.
    for _ in 0..=reply.answers.len() {
        let mut address = None;
        let mut alias = None;
        for record in reply
            .answers
            .iter()
            .filter(|r| &r.name == owner && r.dns_class == DNSClass::IN)
        {
            match &record.data {
                RData::A(ip) => {
                    let addr = IpAddr::V4(ip.0);
                    if policy::is_reserved_ip(addr) {
                        return Err(addr);
                    }
                    address.get_or_insert(ip.0);
                }
                RData::CNAME(name) => {
                    alias = Some(&name.0);
                }
                _ => {}
            }
        }
        match (address, alias) {
            (Some(ip), None) => return Ok(Some(ip)),
            (None, Some(name)) => owner = name,
            _ => break,
        }
    }
    Ok(None)
}

fn validate_probe_reply(
    wire: &[u8],
    query: &Message,
    require_ipv4: Option<&Name>,
) -> ProbeOutcome {
    let Ok(reply) = validate_reply(wire, query) else {
        return ProbeOutcome::Transient;
    };
    if !is_complete_noerror(&reply) {
        return ProbeOutcome::Transient;
    }
    if let Some(ip) = find_reserved_ip(&reply) {
        return ProbeOutcome::FatalHijack(ip);
    }
    if let Some(name) = require_ipv4 {
        match ipv4_answer(&reply, name) {
            Ok(Some(_)) => ProbeOutcome::Ok,
            Ok(None) => ProbeOutcome::Transient,
            Err(ip) => ProbeOutcome::FatalHijack(ip),
        }
    } else {
        ProbeOutcome::Ok
    }
}

fn validate_reply_checked(wire: &[u8], query: &Message) -> Result<Message, ExchangeError> {
    let reply = validate_reply(wire, query).map_err(ExchangeError::Transient)?;
    if let Some(ip) = find_reserved_ip(&reply) {
        return Err(ExchangeError::ReservedAddress(ip));
    }
    Ok(reply)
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

async fn query_resolver<S>(stream: &mut S, wire: &[u8]) -> io::Result<Vec<u8>>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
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
        let name = Name::from_ascii(CHECK_NAME).unwrap();
        let mut query = Message::new(1, MessageType::Query, OpCode::Query);
        query.metadata.recursion_desired = true;
        query.add_query(Query::query(name.clone(), RecordType::A));
        let mut reply = query.clone().into_response();
        reply.add_answer(Record::from_rdata(
            name.clone(),
            60,
            RData::A(A::new(8, 8, 4, 4)),
        ));
        assert_eq!(
            validate_probe_reply(&reply.to_vec().unwrap(), &query, Some(&name)),
            ProbeOutcome::Ok
        );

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
            assert_eq!(
                validate_probe_reply(&wire, &query, Some(&name)),
                ProbeOutcome::Transient
            );
        }

        // Empty NoError for A fails as Transient (must resolve a public IPv4).
        let empty = query.clone().into_response();
        assert_eq!(
            validate_probe_reply(&empty.to_vec().unwrap(), &query, Some(&name)),
            ProbeOutcome::Transient
        );

        // Reserved IP in answers or additionals triggers FatalHijack.
        let mut fake_answer = query.clone().into_response();
        fake_answer.add_answer(Record::from_rdata(
            name.clone(),
            60,
            RData::A(A::new(198, 18, 0, 1)),
        ));
        assert_eq!(
            validate_probe_reply(&fake_answer.to_vec().unwrap(), &query, Some(&name)),
            ProbeOutcome::FatalHijack(IpAddr::V4(Ipv4Addr::new(198, 18, 0, 1)))
        );

        let mut fake_additional = query.clone().into_response();
        fake_additional.add_answer(Record::from_rdata(
            name.clone(),
            60,
            RData::A(A::new(8, 8, 4, 4)),
        ));
        fake_additional.add_additional(Record::from_rdata(
            Name::from_ascii("glue.example.").unwrap(),
            60,
            RData::AAAA(AAAA("64:ff9b::198.18.0.1".parse().unwrap())),
        ));
        assert_eq!(
            validate_probe_reply(&fake_additional.to_vec().unwrap(), &query, Some(&name)),
            ProbeOutcome::FatalHijack("64:ff9b::198.18.0.1".parse().unwrap())
        );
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
                                8,
                                8,
                                4,
                                if dst == TCP_DNS_RESOLVERS[0] { 4 } else { 8 },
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
        pool.allow_resolver(0);
        pool.allow_resolver(1);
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
            RData::A(A::new(8, 8, 4, 4)),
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
            RData::A(A::new(8, 8, 4, 8)),
            "second query should fail over to backup resolver"
        );
        server.abort();
    }

    #[tokio::test]
    async fn pooled_socket_slow_reply_after_hedge_still_succeeds_without_servfail() {
        let (proxy, server) = start_mock_socks5_dns("slow_primary_only").await;
        let pool = Pool::default();
        pool.allow_resolver(0);
        pool.allow_resolver(1);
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
        assert_eq!(r1.answers[0].data, RData::A(A::new(8, 8, 4, 4)));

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
        assert_eq!(r2.answers[0].data, RData::A(A::new(8, 8, 4, 4)));
        server.abort();
    }

    #[tokio::test]
    async fn pooled_socket_invalid_reply_discards_and_fails_over_to_backup_resolver() {
        let (proxy, server) = start_mock_socks5_dns("invalid_reply").await;
        let pool = Pool::default();
        pool.allow_resolver(0);
        pool.allow_resolver(1);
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
        assert_eq!(r2.answers[0].data, RData::A(A::new(8, 8, 4, 8)));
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
                                    RData::A(A::new(8, 8, 4, 4)),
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
        pool.allow_resolver(0);
        pool.allow_resolver(1);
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

    #[tokio::test]
    async fn pool_never_dials_unverified_resolvers() {
        use std::net::{Ipv4Addr, SocketAddr, SocketAddrV4};
        use std::sync::{Arc, Mutex as StdMutex};
        use tokio::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let SocketAddr::V4(endpoint) = listener.local_addr().unwrap() else {
            unreachable!()
        };
        let dialed = Arc::new(StdMutex::new(Vec::<SocketAddrV4>::new()));
        let dialed_srv = Arc::clone(&dialed);
        let server = tokio::spawn(async move {
            loop {
                let Ok((mut socket, _)) = listener.accept().await else {
                    break;
                };
                let dialed = Arc::clone(&dialed_srv);
                tokio::spawn(async move {
                    let mut greeting = [0u8; 3];
                    if socket.read_exact(&mut greeting).await.is_err() {
                        return;
                    }
                    let _ = socket.write_all(&[5, 0]).await;
                    let mut req = [0u8; 10];
                    if socket.read_exact(&mut req).await.is_err() {
                        return;
                    }
                    let dst = SocketAddrV4::new(
                        Ipv4Addr::new(req[4], req[5], req[6], req[7]),
                        u16::from_be_bytes([req[8], req[9]]),
                    );
                    dialed.lock().unwrap().push(dst);
                    // Refuse so dial_fresh would try any other allowed candidate.
                    let _ = socket.write_all(&[5, 2, 0, 1, 0, 0, 0, 0, 0, 0]).await;
                });
            }
        });

        let proxy = ProxyConfig {
            endpoint,
            auth: None,
        };
        let activity = Activity::new(
            Arc::new(tokio::sync::Notify::new()),
            crate::health::PRODUCTION.stall,
        );
        let (wire, query) = make_query(50, "unverified.example.");

        // Unseeded pool dials zero resolvers.
        let unseeded = Pool::default();
        assert!(
            matches!(
                unseeded
                    .exchange(
                        &proxy,
                        &wire,
                        &query,
                        &activity,
                        Instant::now() + Duration::from_secs(1)
                    )
                    .await,
                Err(ExchangeError::Transient(_))
            ),
            "unseeded pool must fail without dialing"
        );
        assert!(
            dialed.lock().unwrap().is_empty(),
            "unseeded pool dialed unverified resolver: {:?}",
            dialed.lock().unwrap()
        );

        // Pool with only resolver 0 allowed never dials 1.1.1.1:53, 9.9.9.9:53, or :443.
        let single = Pool::default();
        single.allow_resolver(0);
        single.set_preferred(0);
        assert!(matches!(
            single
                .exchange(
                    &proxy,
                    &wire,
                    &query,
                    &activity,
                    Instant::now() + Duration::from_secs(1)
                )
                .await,
            Err(ExchangeError::Transient(_))
        ));
        assert_eq!(*dialed.lock().unwrap(), vec![TCP_DNS_RESOLVERS[0]]);
        server.abort();
    }

    #[tokio::test]
    async fn business_dns_reserved_reply_during_real_hedge_returns_servfail_without_caching_or_activity()
     {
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
        let backup_dials = Arc::new(AtomicUsize::new(0));
        let backup_dials_srv = Arc::clone(&backup_dials);
        let server = tokio::spawn(async move {
            loop {
                let Ok((mut socket, _)) = listener.accept().await else {
                    break;
                };
                let primary_queries = Arc::clone(&primary_queries);
                let backup_dials = Arc::clone(&backup_dials_srv);
                tokio::spawn(async move {
                    let mut greeting = [0u8; 3];
                    if socket.read_exact(&mut greeting).await.is_err() {
                        return;
                    }
                    let _ = socket.write_all(&[5, 0]).await;
                    let mut req = [0u8; 10];
                    if socket.read_exact(&mut req).await.is_err() {
                        return;
                    }
                    let dst = SocketAddrV4::new(
                        Ipv4Addr::new(req[4], req[5], req[6], req[7]),
                        u16::from_be_bytes([req[8], req[9]]),
                    );
                    if dst != TCP_DNS_RESOLVERS[0] {
                        backup_dials.fetch_add(1, Ordering::SeqCst);
                    }
                    let _ = socket.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).await;
                    while let Ok(wire) = read_message(&mut socket).await {
                        let query = Message::from_vec(&wire).unwrap();
                        let mut answer = query.into_response();
                        let name = answer.queries[0].name().clone();
                        if dst == TCP_DNS_RESOLVERS[0] {
                            let n = primary_queries.fetch_add(1, Ordering::SeqCst);
                            if n == 0 {
                                answer.add_answer(Record::from_rdata(
                                    name,
                                    60,
                                    RData::A(A::new(8, 8, 4, 4)),
                                ));
                            } else {
                                // Delay past hedge_at (600ms on a 1200ms deadline) so Phase 2
                                // hedging genuinely starts backup concurrently, then return a
                                // reserved IP in additionals.
                                tokio::time::sleep(Duration::from_millis(700)).await;
                                answer.add_answer(Record::from_rdata(
                                    name,
                                    60,
                                    RData::A(A::new(8, 8, 4, 4)),
                                ));
                                answer.add_additional(Record::from_rdata(
                                    Name::from_ascii("glue.example.").unwrap(),
                                    60,
                                    RData::A(A::new(198, 18, 0, 9)),
                                ));
                            }
                        } else {
                            // Hedged backup replies shortly after primary's reserved reply.
                            tokio::time::sleep(Duration::from_millis(200)).await;
                            answer.add_answer(Record::from_rdata(
                                name,
                                60,
                                RData::A(A::new(1, 1, 1, 1)),
                            ));
                        }
                        if write_message(&mut socket, &answer.to_vec().unwrap())
                            .await
                            .is_err()
                        {
                            return;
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
        pool.allow_resolver(0);
        pool.allow_resolver(1);
        pool.set_preferred(0);
        let activity = Activity::new(
            Arc::new(tokio::sync::Notify::new()),
            crate::health::PRODUCTION.stall,
        );

        let (w1, q1) = make_query(60, "warm.example.");
        pool.exchange(
            &proxy,
            &w1,
            &q1,
            &activity,
            Instant::now() + Duration::from_secs(2),
        )
        .await
        .expect("first query populates pooled lane");
        let before_reserved = Instant::now();

        let (w2, q2) = make_query(61, "local-alias.example.");
        let deadline = Instant::now() + Duration::from_millis(1200);
        let outcome = pool.exchange(&proxy, &w2, &q2, &activity, deadline).await;
        assert!(
            matches!(
                outcome,
                Err(ExchangeError::ReservedAddress(ip))
                    if ip == IpAddr::V4(Ipv4Addr::new(198, 18, 0, 9))
            ),
            "expected ReservedAddress during Phase 2 hedge, got {outcome:?}"
        );
        assert!(
            backup_dials.load(Ordering::SeqCst) >= 1,
            "Phase 2 hedge must actually dial backup resolver before reserved reply arrives"
        );
        assert!(
            activity.last_received_since(before_reserved).is_none(),
            "reserved DNS reply must never credit activity progress"
        );
        assert!(
            pool.cache
                .lock()
                .get(&w2[2..], 62, Instant::now())
                .is_none(),
            "reserved DNS reply must never be cached"
        );
        // Through Pool::udp, reserved business reply surfaces as SERVFAIL (not FatalAuth)
        // and must NOT record fast failures that would waste cold-confirm budgets.
        for id in [63u16, 64, 65] {
            let (w_udp, _) = make_query(id, "local-alias-udp.example.");
            let DnsReply::Reply(udp_wire) = pool.udp(&proxy, &w_udp, 1500, &activity).await else {
                panic!("expected local SERVFAIL reply for reserved business DNS");
            };
            let udp_msg = Message::from_vec(&udp_wire).unwrap();
            assert_eq!(udp_msg.metadata.response_code, ResponseCode::ServFail);
            assert!(udp_msg.answers.is_empty());
        }
        assert!(
            activity.pending().and_then(|p| p.fast_fail).is_none(),
            "business reserved-IP SERVFAIL replies must not trigger fast_fail"
        );
        server.abort();
    }

    #[tokio::test]
    async fn business_dns_hedged_auth_rejection_returns_fatal_auth() {
        use std::net::SocketAddr;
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
        let server = tokio::spawn(async move {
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
                    // First connection (primary) succeeds; second connection (hedged backup)
                    // rejects authentication with 0xFF (NoAcceptableMethod).
                    if primary_queries.load(Ordering::SeqCst) >= 1 {
                        let _ = socket.write_all(&[5, 0xFF]).await;
                        return;
                    }
                    let _ = socket.write_all(&[5, 0]).await;
                    let mut req = [0u8; 10];
                    if socket.read_exact(&mut req).await.is_err() {
                        return;
                    }
                    let _ = socket.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).await;
                    while let Ok(wire) = read_message(&mut socket).await {
                        let query = Message::from_vec(&wire).unwrap();
                        let n = primary_queries.fetch_add(1, Ordering::SeqCst);
                        if n >= 1 {
                            // Slow enough to trigger Phase 2 hedge at 600ms.
                            tokio::time::sleep(Duration::from_millis(850)).await;
                        }
                        let mut answer = query.into_response();
                        let name = answer.queries[0].name().clone();
                        answer.add_answer(Record::from_rdata(
                            name,
                            60,
                            RData::A(A::new(8, 8, 4, 4)),
                        ));
                        if write_message(&mut socket, &answer.to_vec().unwrap())
                            .await
                            .is_err()
                        {
                            return;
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
        pool.allow_resolver(0);
        pool.allow_resolver(1);
        pool.set_preferred(0);
        let activity = Activity::new(
            Arc::new(tokio::sync::Notify::new()),
            crate::health::PRODUCTION.stall,
        );

        let (w1, q1) = make_query(70, "warm-auth.example.");
        pool.exchange(
            &proxy,
            &w1,
            &q1,
            &activity,
            Instant::now() + Duration::from_secs(2),
        )
        .await
        .expect("first query populates pooled lane");

        let (w2, q2) = make_query(71, "hedged-auth.example.");
        let deadline = Instant::now() + Duration::from_millis(1200);
        let outcome = pool.exchange(&proxy, &w2, &q2, &activity, deadline).await;
        assert!(
            matches!(outcome, Err(ExchangeError::FatalAuth)),
            "hedged SOCKS5 auth rejection must surface FatalAuth, got {outcome:?}"
        );
        server.abort();
    }
}
