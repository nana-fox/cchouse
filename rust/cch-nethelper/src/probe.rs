use std::{
    error::Error as _,
    io,
    net::{IpAddr, SocketAddr},
    sync::{Arc, mpsc},
    thread,
    time::{Duration, Instant},
};

use reqwest::{
    Client, Proxy,
    dns::{Name, Resolve, Resolving},
    redirect::Policy,
};
use serde::{Deserialize, Serialize};

use crate::{Auth, Error, Result, dns_probe, probe_race};

const MAX_RESPONSE: u64 = 64 * 1024;
pub(crate) const LOOKUPS: [Lookup; 2] = [Lookup::IpWho, Lookup::IpInfo];

#[derive(Clone, Copy)]
pub(crate) enum Lookup {
    IpWho,
    IpInfo,
}

impl Lookup {
    fn url(self) -> &'static str {
        match self {
            Self::IpWho => "https://ipwho.is/",
            Self::IpInfo => "https://ipinfo.io/json",
        }
    }

    pub(crate) fn parse(self, payload: &[u8], latency_ms: u64) -> Result<ProbeResult> {
        match self {
            Self::IpWho => {
                let result: LookupResponse =
                    serde_json::from_slice(payload).map_err(|_| Error::Probe)?;
                if !result.success {
                    return Err(Error::Probe);
                }
                result_from_parts(
                    result.ip,
                    result.city,
                    result.country,
                    &result.country_code,
                    result.connection.isp,
                    latency_ms,
                )
            }
            Self::IpInfo => {
                let result: IpInfoResponse =
                    serde_json::from_slice(payload).map_err(|_| Error::Probe)?;
                result_from_parts(
                    result.ip,
                    result.city,
                    result.country.clone(),
                    &result.country,
                    result.org,
                    latency_ms,
                )
            }
        }
    }
}

#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProbeRequest {
    /// Numeric SOCKS5 address. The lookup hostname is sent to SOCKS5 for resolution.
    pub proxy: SocketAddr,
    #[serde(default)]
    pub auth: Option<Auth>,
    #[serde(default)]
    pub timeout_ms: Option<u64>,
}

#[derive(Debug, Serialize)]
pub struct ProbeResult {
    pub ip: IpAddr,
    pub location: String,
    pub country: String,
    pub city: String,
    pub isp: String,
    pub latency_ms: u64,
}

#[derive(Deserialize)]
struct LookupResponse {
    success: bool,
    ip: IpAddr,
    city: String,
    country: String,
    country_code: String,
    connection: Network,
}

#[derive(Deserialize)]
struct Network {
    isp: String,
}

#[derive(Deserialize)]
struct IpInfoResponse {
    ip: IpAddr,
    #[serde(default)]
    city: String,
    country: String,
    org: String,
}

/// The proxy is a literal and the target is resolved on the other end of SOCKS5.
/// Any accidental request to the HTTP client's local resolver is rejected.
pub(crate) struct NoLocalDns;
impl Resolve for NoLocalDns {
    fn resolve(&self, _: Name) -> Resolving {
        Box::pin(async { Err(io::Error::other("local DNS disabled").into()) })
    }
}

fn probe_timeout(request: &ProbeRequest, default_ms: u64, max_ms: u64) -> Result<Duration> {
    let timeout = request.timeout_ms.unwrap_or(default_ms);
    if request.proxy.port() == 0
        || request.proxy.ip().is_unspecified()
        || request.proxy.ip().is_multicast()
        || !(1..=max_ms).contains(&timeout)
    {
        return Err(Error::Config("invalid SOCKS5 address or probe timeout"));
    }
    if let Some(auth) = &request.auth {
        auth.check()?;
    }
    Ok(Duration::from_millis(timeout))
}

fn client(request: &ProbeRequest) -> Result<Client> {
    let mut proxy = Proxy::all(format!("socks5h://{}", request.proxy)).map_err(|_| Error::Probe)?;
    if let Some(auth) = &request.auth {
        proxy = proxy.basic_auth(&auth.username, &auth.password);
    }
    Client::builder()
        .no_proxy()
        .proxy(proxy)
        .dns_resolver(Arc::new(NoLocalDns))
        .https_only(true)
        .http1_only()
        .redirect(Policy::none())
        .retry(reqwest::retry::never())
        .pool_max_idle_per_host(0)
        .build()
        .map_err(|_| Error::Probe)
}

pub fn probe(request: &ProbeRequest) -> Result<ProbeResult> {
    probe_with_lookup(request, lookup)
}

fn probe_with_lookup(
    request: &ProbeRequest,
    lookup: impl FnOnce(&ProbeRequest, Instant) -> Result<ProbeResult> + Send + 'static,
) -> Result<ProbeResult> {
    let deadline = Instant::now() + probe_timeout(request, 20_000, 30_000)?;
    let request = Arc::new(request.clone());
    let dns_request = Arc::clone(&request);
    probe_checks(
        move || lookup(&request, deadline),
        move || dns_probe::check(&dns_request, deadline),
    )
}

enum ProbeCheck {
    Https(Result<ProbeResult>),
    Dns(Result<()>),
}

fn probe_checks(
    https: impl FnOnce() -> Result<ProbeResult> + Send + 'static,
    dns: impl FnOnce() -> Result<()> + Send + 'static,
) -> Result<ProbeResult> {
    let (sender, receiver) = mpsc::channel();
    let dns_sender = sender.clone();
    // Both checks have the same absolute deadline. A decisive failure can return
    // while the other worker finishes within that deadline.
    thread::Builder::new()
        .spawn(move || {
            let _ = dns_sender.send(ProbeCheck::Dns(dns()));
        })
        .map_err(|_| Error::Io)?;
    thread::Builder::new()
        .spawn(move || {
            let _ = sender.send(ProbeCheck::Https(https()));
        })
        .map_err(|_| Error::Io)?;

    let first = match receiver.recv().map_err(|_| Error::Io)? {
        ProbeCheck::Https(Err(
            error @ (Error::TlsHandshake | Error::ProxyAuth | Error::DnsHijackFakeIp(_)),
        ))
        | ProbeCheck::Dns(Err(error @ (Error::ProxyAuth | Error::DnsHijackFakeIp(_)))) => {
            return Err(error);
        }
        first => first,
    };
    let second = receiver.recv().map_err(|_| Error::Io)?;
    let (https, dns) = match (first, second) {
        (ProbeCheck::Https(https), ProbeCheck::Dns(dns))
        | (ProbeCheck::Dns(dns), ProbeCheck::Https(https)) => (https, dns),
        _ => return Err(Error::Io),
    };
    match (https, dns) {
        (Ok(result), dns) => dns.map(|()| result),
        (Err(Error::UpstreamConnect), Err(Error::ProxyAuth)) => Err(Error::ProxyAuth),
        (Err(error), _) => Err(error),
    }
}

pub fn probe_exit(request: &ProbeRequest) -> Result<ProbeResult> {
    lookup(
        request,
        Instant::now() + probe_timeout(request, 10_000, 15_000)?,
    )
}

pub fn probe_dns(request: &ProbeRequest) -> Result<()> {
    dns_probe::check(
        request,
        Instant::now() + probe_timeout(request, 10_000, 15_000)?,
    )
}

/// Queries all lookup sources concurrently under a single unified deadline, returning the first
/// valid result (or fail-closed error) and dropping the client and runtime immediately so any
/// slower loser task and its underlying SOCKS5/TCP socket are reclaimed without leaking.
fn lookup(request: &ProbeRequest, deadline: Instant) -> Result<ProbeResult> {
    let client = client(request)?;
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|_| Error::Io)?;
    let result = runtime.block_on(probe_race::race_lookups(
        LOOKUPS,
        deadline,
        |source, budget| {
            let client = client.clone();
            async move { fetch(&client, source, budget).await }
        },
    ));
    drop(client);
    drop(runtime);
    result
}

async fn fetch(client: &Client, lookup: Lookup, timeout: Duration) -> Result<ProbeResult> {
    let start = Instant::now();
    let mut response = client
        .get(lookup.url())
        .timeout(timeout)
        .send()
        .await
        .map_err(|error| classify_request_error(&error))?;
    if !response.status().is_success() {
        return Err(Error::Probe);
    }
    let mut payload = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|_| Error::Probe)? {
        if payload.len().saturating_add(chunk.len()) as u64 > MAX_RESPONSE {
            return Err(Error::Probe);
        }
        payload.extend_from_slice(&chunk);
    }
    lookup.parse(&payload, start.elapsed().as_millis() as u64)
}

fn classify_request_error(error: &reqwest::Error) -> Error {
    let mut cause = error.source();
    while let Some(inner) = cause {
        if inner.is::<rustls::Error>()
            || inner
                .downcast_ref::<io::Error>()
                .and_then(io::Error::get_ref)
                .is_some_and(|io_cause| io_cause.is::<rustls::Error>())
        {
            return Error::TlsHandshake;
        }
        // reqwest's locked SOCKS connector keeps this error type private.
        if matches!(
            inner.to_string().as_str(),
            "SOCKS error: credentials not accepted"
                | "SOCKS error: server does not support user/pass authentication"
                | "SOCKS error: server implements authentication incorrectly"
        ) {
            return Error::ProxyAuth;
        }
        cause = inner.source();
    }
    if error.is_connect() || error.is_timeout() {
        Error::UpstreamConnect
    } else {
        Error::Probe
    }
}

fn result_from_parts(
    ip: IpAddr,
    city: String,
    country: String,
    country_code: &str,
    isp: String,
    latency_ms: u64,
) -> Result<ProbeResult> {
    dns_probe::check_address(ip)?;
    if isp.trim().is_empty() {
        return Err(Error::Probe);
    }
    let location = if city.is_empty() {
        country_code.to_owned()
    } else {
        format!("{city}, {country_code}")
    };
    Ok(ProbeResult {
        ip,
        location,
        country,
        city,
        isp,
        latency_ms,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use hickory_proto::{
        op::{Message, ResponseCode},
        rr::{
            RData, Record, RecordType,
            rdata::{A, AAAA},
        },
    };
    use serde_json::json;
    use std::{
        io::{Read, Write},
        net::{TcpListener, TcpStream},
    };

    #[test]
    fn full_probe_returns_https_proxy_auth_while_dns_is_blocked() {
        assert_fast_https_failure(Error::ProxyAuth);
    }

    #[test]
    fn full_probe_returns_tls_failure_while_dns_is_blocked() {
        assert_fast_https_failure(Error::TlsHandshake);
    }

    #[test]
    fn full_probe_returns_fake_exit_ip_while_dns_is_blocked() {
        assert_fast_https_failure(Error::DnsHijackFakeIp("198.18.0.1".parse().unwrap()));
    }

    fn assert_fast_https_failure(error: Error) {
        let expected = error.code();
        let (dns_started, https_wait) = mpsc::channel();
        let (release_dns, dns_wait) = mpsc::channel();
        let start = Instant::now();
        let result = probe_checks(
            move || {
                https_wait.recv().unwrap();
                thread::sleep(Duration::from_millis(50));
                Err(error)
            },
            move || {
                dns_started.send(()).unwrap();
                let _ = dns_wait.recv_timeout(Duration::from_secs(5));
                Err(Error::DnsProbe)
            },
        );
        let elapsed = start.elapsed();
        let _ = release_dns.send(());
        assert_eq!(result.unwrap_err().code(), expected);
        assert!(
            elapsed < Duration::from_secs(1),
            "{expected} took {elapsed:?}"
        );
        eprintln!("{expected} returned in {elapsed:?}");
    }

    #[test]
    fn upstream_connect_waits_for_dns_proxy_auth() {
        let (https_started, dns_wait) = mpsc::channel();
        let result = probe_checks(
            move || {
                https_started.send(()).unwrap();
                Err(Error::UpstreamConnect)
            },
            move || {
                dns_wait.recv().unwrap();
                thread::sleep(Duration::from_millis(50));
                Err(Error::ProxyAuth)
            },
        );
        assert!(matches!(result, Err(Error::ProxyAuth)), "{result:?}");
    }

    fn dns_peer(proxy: &TcpListener, fake: Option<IpAddr>, authenticate: bool) {
        let (mut client, _) = proxy.accept().unwrap();
        client
            .set_read_timeout(Some(Duration::from_secs(2)))
            .unwrap();
        let mut hello = [0; 3];
        client.read_exact(&mut hello).unwrap();
        let method = if authenticate { 2 } else { 0 };
        assert_eq!(hello, [5, 1, method]);
        client.write_all(&[5, method]).unwrap();
        if authenticate {
            let mut auth = [0; 11];
            client.read_exact(&mut auth).unwrap();
            assert_eq!(&auth, b"\x01\x04user\x04pass");
            client.write_all(&[1, 0]).unwrap();
        }
        let mut request = [0; 10];
        client.read_exact(&mut request).unwrap();
        assert_eq!(request, [5, 1, 0, 1, 8, 8, 8, 8, 0, 53]);
        dns_response(client, fake, Duration::ZERO);
    }

    fn dns_response(mut client: TcpStream, fake: Option<IpAddr>, first_reply_delay: Duration) {
        // BND.ADDR is the proxy's local address, not the DNS answer.
        client.write_all(&[5, 0, 0, 1, 127, 0, 0, 1, 0, 0]).unwrap();
        for kind in [RecordType::A, RecordType::AAAA] {
            let mut query = read_dns(&mut client);
            if kind == RecordType::A {
                thread::sleep(first_reply_delay);
            }
            assert_eq!(query.queries[0].name().to_ascii(), "www.gstatic.com.");
            assert_eq!(query.queries[0].query_type(), kind);
            let address = match (kind, fake) {
                (RecordType::A, Some(addr @ IpAddr::V4(_)))
                | (RecordType::AAAA, Some(addr @ IpAddr::V6(_))) => addr,
                (RecordType::A, _) => "8.8.4.4".parse().unwrap(),
                _ => "2001:4860:4860::8844".parse().unwrap(),
            };
            let data = match address {
                IpAddr::V4(ip) => RData::A(A(ip)),
                IpAddr::V6(ip) => RData::AAAA(AAAA(ip)),
            };
            query.add_answer(Record::from_rdata(
                query.queries[0].name().clone(),
                10,
                data,
            ));
            let reply = query.into_response().to_vec().unwrap();
            client
                .write_all(&(reply.len() as u16).to_be_bytes())
                .unwrap();
            client.write_all(&reply).unwrap();
            if Some(address) == fake {
                break;
            }
        }
    }

    fn read_dns(client: &mut TcpStream) -> Message {
        let mut size = [0; 2];
        client.read_exact(&mut size).unwrap();
        let mut query = vec![0; usize::from(u16::from_be_bytes(size))];
        client.read_exact(&mut query).unwrap();
        Message::from_vec(&query).unwrap()
    }

    #[derive(Clone, Copy)]
    enum DnsFault {
        Disconnect,
        Refuse,
        Silent,
        EmptyReply(ResponseCode),
        Answer(Option<IpAddr>),
        SlowAnswer,
    }

    fn dns_fault_matrix(script: &[([u8; 6], DnsFault)], check: impl FnOnce(&ProbeRequest)) {
        dns_fault_matrix_with_timeout(script, Some(1200), check);
    }

    fn dns_fault_matrix_with_timeout(
        script: &[([u8; 6], DnsFault)],
        timeout_ms: Option<u64>,
        check: impl FnOnce(&ProbeRequest),
    ) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let proxy = listener.local_addr().unwrap();
        listener.set_nonblocking(true).unwrap();
        let fixture_budget =
            Duration::from_millis(timeout_ms.unwrap_or(10_000)) + Duration::from_secs(2);
        thread::scope(|scope| {
            let server = scope.spawn(|| {
                let deadline = Instant::now() + fixture_budget;
                for (target, fault) in script {
                    let mut stream = loop {
                        match listener.accept() {
                            Ok((stream, _)) => break stream,
                            Err(error)
                                if error.kind() == io::ErrorKind::WouldBlock
                                    && Instant::now() < deadline =>
                            {
                                thread::sleep(Duration::from_millis(1));
                            }
                            Err(error) => panic!("missing attempt to {target:?}: {error}"),
                        }
                    };
                    stream.set_nonblocking(false).unwrap();
                    stream.set_read_timeout(Some(fixture_budget)).unwrap();
                    let mut hello = [0; 3];
                    stream.read_exact(&mut hello).unwrap();
                    assert_eq!(hello, [5, 1, 0]);
                    stream.write_all(&[5, 0]).unwrap();
                    let mut request = [0; 10];
                    stream.read_exact(&mut request).unwrap();
                    assert_eq!(request[..4], [5, 1, 0, 1]);
                    assert_eq!(request[4..], *target);
                    match *fault {
                        DnsFault::Disconnect => {}
                        DnsFault::Refuse => stream.write_all(&[5, 2, 0, 1]).unwrap(),
                        DnsFault::Silent => assert_eq!(stream.read(&mut [0]).unwrap(), 0),
                        DnsFault::EmptyReply(code) => {
                            stream.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).unwrap();
                            let mut reply = read_dns(&mut stream).into_response();
                            reply.metadata.response_code = code;
                            let wire = reply.to_vec().unwrap();
                            stream
                                .write_all(&(wire.len() as u16).to_be_bytes())
                                .unwrap();
                            stream.write_all(&wire).unwrap();
                        }
                        DnsFault::Answer(fake) => dns_response(stream, fake, Duration::ZERO),
                        DnsFault::SlowAnswer => {
                            thread::sleep(Duration::from_millis(500));
                            dns_response(stream, None, Duration::from_millis(2200));
                        }
                    }
                }
            });
            check(&ProbeRequest {
                proxy,
                auth: None,
                timeout_ms,
            });
            server.join().unwrap();
            assert!(
                matches!(listener.accept(), Err(error) if error.kind() == io::ErrorKind::WouldBlock)
            );
        });
    }

    const FIRST_DNS_53: [u8; 6] = [8, 8, 8, 8, 0, 53];
    const SECOND_DNS_53: [u8; 6] = [1, 1, 1, 1, 0, 53];
    const FIRST_DNS_443: [u8; 6] = [208, 67, 222, 222, 1, 187];
    const SECOND_DNS_443: [u8; 6] = [208, 67, 220, 220, 1, 187];

    #[test]
    fn probe_dns_keeps_the_default_budget_for_a_slow_port_443_after_port_53_blackholes() {
        dns_fault_matrix_with_timeout(
            &[
                (FIRST_DNS_53, DnsFault::Silent),
                (SECOND_DNS_53, DnsFault::Silent),
                (FIRST_DNS_443, DnsFault::SlowAnswer),
            ],
            None,
            |request| probe_dns(request).unwrap(),
        );
    }

    #[test]
    fn probe_dns_reports_upstream_connect_when_the_proxy_is_unreachable() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let proxy = listener.local_addr().unwrap();
        drop(listener);
        let result = probe_dns(&ProbeRequest {
            proxy,
            auth: None,
            timeout_ms: Some(1200),
        });
        assert!(matches!(result, Err(Error::UpstreamConnect)), "{result:?}");
    }

    #[test]
    fn probe_dns_retries_disconnect_and_refusal_over_tcp_443() {
        dns_fault_matrix(
            &[
                (FIRST_DNS_53, DnsFault::Disconnect),
                (SECOND_DNS_53, DnsFault::Refuse),
                (FIRST_DNS_443, DnsFault::Answer(None)),
            ],
            |request| probe_dns(request).unwrap(),
        );
    }

    #[test]
    fn probe_dns_falls_back_when_port_53_does_not_return_a_public_a_record() {
        dns_fault_matrix(
            &[
                (FIRST_DNS_53, DnsFault::EmptyReply(ResponseCode::ServFail)),
                (SECOND_DNS_53, DnsFault::EmptyReply(ResponseCode::NoError)),
                (FIRST_DNS_443, DnsFault::Answer(None)),
            ],
            |request| probe_dns(request).unwrap(),
        );
    }

    #[test]
    fn full_probe_accepts_tcp_443_dns_with_a_valid_exit_lookup() {
        dns_fault_matrix(
            &[
                (FIRST_DNS_53, DnsFault::Disconnect),
                (SECOND_DNS_53, DnsFault::Refuse),
                (FIRST_DNS_443, DnsFault::Answer(None)),
            ],
            |request| {
                let result = probe_with_lookup(request, |_, _| {
                    Lookup::IpInfo.parse(
                        br#"{"ip":"8.8.8.8","country":"US","org":"AS1 Synthetic ISP"}"#,
                        20,
                    )
                })
                .unwrap();
                assert_eq!(result.latency_ms, 20);
            },
        );
    }

    #[test]
    fn probe_dns_stops_at_proxy_auth_rejection() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let proxy = listener.local_addr().unwrap();
        thread::scope(|scope| {
            let server = scope.spawn(|| {
                let (mut client, _) = listener.accept().unwrap();
                client
                    .set_read_timeout(Some(Duration::from_secs(2)))
                    .unwrap();
                let mut hello = [0; 3];
                client.read_exact(&mut hello).unwrap();
                assert_eq!(hello, [5, 1, 0]);
                client.write_all(&[5, 255]).unwrap();
            });
            let result = probe_dns(&ProbeRequest {
                proxy,
                auth: None,
                timeout_ms: Some(1200),
            });
            server.join().unwrap();
            assert!(matches!(result, Err(Error::ProxyAuth)));
            listener.set_nonblocking(true).unwrap();
            assert!(
                matches!(listener.accept(), Err(error) if error.kind() == io::ErrorKind::WouldBlock)
            );
        });
    }

    #[test]
    fn probe_dns_leaves_budget_for_tcp_443_after_silent_port_53() {
        dns_fault_matrix(
            &[
                (FIRST_DNS_53, DnsFault::Silent),
                (SECOND_DNS_53, DnsFault::Silent),
                (FIRST_DNS_443, DnsFault::Refuse),
                (SECOND_DNS_443, DnsFault::Answer(None)),
            ],
            |request| probe_dns(request).unwrap(),
        );
    }

    #[test]
    fn probe_dns_aborts_on_fake_ip_or_private_reply_from_tcp_443() {
        for fake in ["198.18.0.9", "10.0.0.1"] {
            let fake = fake.parse().unwrap();
            dns_fault_matrix(
                &[
                    (FIRST_DNS_53, DnsFault::Refuse),
                    (SECOND_DNS_53, DnsFault::Refuse),
                    (FIRST_DNS_443, DnsFault::Answer(Some(fake))),
                ],
                |request| {
                    assert!(
                        matches!(probe_dns(request), Err(Error::DnsHijackFakeIp(ip)) if ip == fake)
                    )
                },
            );
        }
    }

    #[test]
    fn probe_dns_reports_dns_failure_when_both_ports_are_blocked() {
        dns_fault_matrix(
            &[FIRST_DNS_53, SECOND_DNS_53, FIRST_DNS_443, SECOND_DNS_443]
                .map(|target| (target, DnsFault::Refuse)),
            |request| assert!(matches!(probe_dns(request), Err(Error::DnsProbe))),
        );
    }

    #[test]
    fn tries_each_lookup_only_via_remote_dns() {
        let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
        let endpoint = proxy.local_addr().unwrap();
        let server = thread::spawn(move || {
            // Both sources connect concurrently in unspecified order; verify both use SOCKS5
            // remote domain resolution and close cleanly after CONNECT rejection.
            let mut targets = Vec::new();
            for _ in 0..2 {
                let (mut client, _) = proxy.accept().unwrap();
                targets.push(read_socks5_target(&mut client));
                client.write_all(&[5, 2, 0, 1, 0, 0, 0, 0, 0, 0]).unwrap();
                let mut next = [0; 1];
                assert_eq!(client.read(&mut next).unwrap(), 0);
            }
            targets.sort();
            assert_eq!(
                targets,
                vec![b"ipinfo.io\x01\xbb".to_vec(), b"ipwho.is\x01\xbb".to_vec()]
            );
        });
        let result = probe_exit(&ProbeRequest {
            proxy: endpoint,
            auth: None,
            timeout_ms: Some(2000),
        });
        assert!(matches!(result, Err(Error::UpstreamConnect)));
        server.join().unwrap();
    }

    #[test]
    fn reports_tls_error_when_the_proxy_connects_but_tls_is_invalid() {
        let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
        let endpoint = proxy.local_addr().unwrap();
        let server = thread::spawn(move || {
            // Accept both concurrent sources regardless of arrival order.
            let mut targets = Vec::new();
            for _ in 0..2 {
                let (mut client, _) = proxy.accept().unwrap();
                targets.push(read_socks5_target(&mut client));
                client.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).unwrap();
                assert!(client.read(&mut [0; 2048]).unwrap() > 0);
                client.write_all(b"HTTP/1.1 200 OK\r\n\r\n").unwrap();
            }
            targets.sort();
            assert_eq!(
                targets,
                vec![b"ipinfo.io\x01\xbb".to_vec(), b"ipwho.is\x01\xbb".to_vec()]
            );
        });
        let result = probe_exit(&ProbeRequest {
            proxy: endpoint,
            auth: None,
            timeout_ms: Some(2000),
        });
        assert!(matches!(result, Err(Error::TlsHandshake)), "{result:?}");
        server.join().unwrap();
    }

    #[test]
    fn full_probe_preserves_proxy_auth_when_other_checks_cannot_connect() {
        let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
        let endpoint = proxy.local_addr().unwrap();
        let server = thread::spawn(move || {
            let (mut stream, _) = proxy.accept().unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(2)))
                .unwrap();
            let mut hello = [0; 3];
            stream.read_exact(&mut hello).unwrap();
            assert_eq!(hello, [5, 1, 2]);
            stream.write_all(&[5, 2]).unwrap();
            stream.read_exact(&mut [0; 11]).unwrap();
            stream.write_all(&[1, 1]).unwrap();
        });
        let result = probe(&ProbeRequest {
            proxy: endpoint,
            auth: Some(Auth {
                username: "user".into(),
                password: "pass".into(),
            }),
            timeout_ms: Some(2000),
        });
        assert!(matches!(result, Err(Error::ProxyAuth)), "{result:?}");
        server.join().unwrap();
    }

    #[test]
    fn fails_closed_on_fake_ip_or_private_dns_via_the_configured_proxy() {
        for addr in [
            "198.19.123.45",
            "192.168.10.1",
            "fd00::1234",
            "::ffff:198.18.1.1",
            "64:ff9b::198.18.0.1",
            "2001:db8::1",
        ] {
            let addr = addr.parse::<IpAddr>().unwrap();
            let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
            let endpoint = proxy.local_addr().unwrap();
            let server = thread::spawn(move || dns_peer(&proxy, Some(addr), true));
            let error = probe_dns(&ProbeRequest {
                proxy: endpoint,
                auth: Some(Auth {
                    username: "user".into(),
                    password: "pass".into(),
                }),
                timeout_ms: Some(2000),
            })
            .unwrap_err();
            assert!(matches!(error, Error::DnsHijackFakeIp(ip) if ip == addr));
            assert_eq!(error.code(), "dns_hijack_fake_ip");
            server.join().unwrap();
        }
    }

    #[test]
    fn rejects_fake_or_private_exit_ip_and_keeps_adjacent_public_ranges() {
        for ip in [
            "198.18.0.0",
            "198.19.255.255",
            "10.1.0.1",
            "100.127.0.1",
            "172.16.0.1",
            "127.0.0.1",
            "fdff::2",
        ] {
            let val = json!({"success": true, "ip": ip, "city": "Portland", "country": "United States",
                "country_code": "US", "connection": {"isp": "Synthetic ISP"}});
            assert!(matches!(
                Lookup::IpWho.parse(val.to_string().as_bytes(), 45),
                Err(Error::DnsHijackFakeIp(_))
            ));
        }
        for addr in ["198.17.255.255", "198.20.0.0", "172.32.0.1", "2001:4860::2"] {
            assert!(dns_probe::check_address(addr.parse().unwrap()).is_ok());
        }
    }

    #[test]
    fn reads_only_location_and_network_fields() {
        let val = json!({"success": true, "ip": "8.8.8.8", "city": "Portland", "country": "United States",
            "country_code": "US", "connection": {"isp": "Synthetic ISP"}});
        let result = Lookup::IpWho.parse(val.to_string().as_bytes(), 45).unwrap();
        assert_eq!(result.location, "Portland, US");
        assert_eq!(result.isp, "Synthetic ISP");
        assert_eq!(result.latency_ms, 45);
    }

    #[test]
    fn translates_backup_provider_fields() {
        let result = Lookup::IpInfo
            .parse(
                br#"{"ip":"8.8.8.8","city":"Portland","country":"US","org":"AS1 Synthetic ISP"}"#,
                45,
            )
            .unwrap();
        assert_eq!(result.location, "Portland, US");
        assert_eq!(result.isp, "AS1 Synthetic ISP");
        assert_eq!(result.latency_ms, 45);
    }

    fn read_socks5_target(client: &mut TcpStream) -> Vec<u8> {
        client
            .set_read_timeout(Some(Duration::from_secs(2)))
            .unwrap();
        let mut hello = [0; 3];
        client.read_exact(&mut hello).unwrap();
        assert_eq!(hello, [5, 1, 0]);
        client.write_all(&[5, 0]).unwrap();
        let mut header = [0; 5];
        client.read_exact(&mut header).unwrap();
        assert_eq!(&header[..4], &[5, 1, 0, 3]);
        let mut destination = vec![0; usize::from(header[4]) + 2];
        client.read_exact(&mut destination).unwrap();
        destination
    }

    fn accept_within(proxy: &TcpListener, limit: Duration) -> Option<TcpStream> {
        proxy.set_nonblocking(true).unwrap();
        let deadline = Instant::now() + limit;
        loop {
            match proxy.accept() {
                Ok((stream, _)) => {
                    stream.set_nonblocking(false).unwrap();
                    return Some(stream);
                }
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                    if Instant::now() >= deadline {
                        return None;
                    }
                    thread::sleep(Duration::from_millis(10));
                }
                Err(error) => panic!("accept failed: {error}"),
            }
        }
    }

    #[test]
    fn full_probe_starts_dns_while_both_https_handshakes_are_stalled() {
        let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
        let request = ProbeRequest {
            proxy: proxy.local_addr().unwrap(),
            auth: None,
            timeout_ms: Some(1200),
        };
        let worker = thread::spawn(move || probe(&request));
        let sockets: Vec<_> = (0..3)
            .filter_map(|_| accept_within(&proxy, Duration::from_millis(300)))
            .collect();
        let before_deadline = sockets.len();
        drop(sockets);
        assert!(worker.join().unwrap().is_err());
        assert_eq!(before_deadline, 3, "DNS was serialized behind HTTPS");
    }

    #[test]
    fn launches_both_lookup_sources_concurrently() {
        let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
        let endpoint = proxy.local_addr().unwrap();
        let server = thread::spawn(move || {
            let mut first = accept_within(&proxy, Duration::from_secs(2))
                .expect("first lookup source did not connect");
            let first_target = read_socks5_target(&mut first);
            // Keep `first` stalled and require the second source to connect concurrently.
            let second = accept_within(&proxy, Duration::from_millis(500));
            let Some(mut second) = second else {
                let _ = first.write_all(&[5, 2, 0, 1, 0, 0, 0, 0, 0, 0]);
                panic!("second lookup source did not connect concurrently while first was stalled");
            };
            let second_target = read_socks5_target(&mut second);
            let mut targets = vec![first_target, second_target];
            targets.sort();
            let mut expected = vec![b"ipwho.is\x01\xbb".to_vec(), b"ipinfo.io\x01\xbb".to_vec()];
            expected.sort();
            assert_eq!(targets, expected);
            let _ = first.write_all(&[5, 2, 0, 1, 0, 0, 0, 0, 0, 0]);
            let _ = second.write_all(&[5, 2, 0, 1, 0, 0, 0, 0, 0, 0]);
        });
        let result = probe_exit(&ProbeRequest {
            proxy: endpoint,
            auth: None,
            timeout_ms: Some(2000),
        });
        assert!(matches!(result, Err(Error::UpstreamConnect)), "{result:?}");
        server.join().unwrap();
    }

    #[test]
    fn stalled_primary_reclaims_socket_when_backup_finishes_early() {
        let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
        let endpoint = proxy.local_addr().unwrap();
        let server = thread::spawn(move || {
            let mut first = accept_within(&proxy, Duration::from_secs(2))
                .expect("first lookup source did not connect");
            first
                .set_read_timeout(Some(Duration::from_secs(2)))
                .unwrap();
            let mut hello = [0; 3];
            first.read_exact(&mut hello).unwrap();
            assert_eq!(hello, [5, 1, 2]);
            // Stall first connection after accepting TCP + greeting.
            let second = accept_within(&proxy, Duration::from_millis(500));
            let Some(mut second) = second else {
                drop(first);
                panic!("second lookup source did not connect concurrently while first was stalled");
            };
            second
                .set_read_timeout(Some(Duration::from_secs(2)))
                .unwrap();
            let mut hello2 = [0; 3];
            second.read_exact(&mut hello2).unwrap();
            assert_eq!(hello2, [5, 1, 2]);
            second.write_all(&[5, 2]).unwrap();
            second.read_exact(&mut [0; 11]).unwrap();
            second.write_all(&[1, 1]).unwrap();

            // Loser socket must be closed promptly after early ProxyAuth return.
            first
                .set_read_timeout(Some(Duration::from_millis(500)))
                .unwrap();
            let mut buf = [0; 1];
            match first.read(&mut buf) {
                Ok(0) => {}
                Err(error)
                    if matches!(
                        error.kind(),
                        io::ErrorKind::ConnectionReset | io::ErrorKind::BrokenPipe
                    ) => {}
                other => panic!("expected loser socket to be reclaimed promptly, got {other:?}"),
            }
        });
        let start = Instant::now();
        let result = probe_exit(&ProbeRequest {
            proxy: endpoint,
            auth: Some(Auth {
                username: "user".into(),
                password: "pass".into(),
            }),
            timeout_ms: Some(4000),
        });
        assert!(matches!(result, Err(Error::ProxyAuth)), "{result:?}");
        assert!(
            start.elapsed() < Duration::from_millis(1500),
            "took {:?}, expected prompt concurrent completion",
            start.elapsed()
        );
        server.join().unwrap();
    }

    #[test]
    fn unified_deadline_reclaims_both_stalled_socks5_sockets() {
        let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
        let endpoint = proxy.local_addr().unwrap();
        let server = thread::spawn(move || {
            let mut first = accept_within(&proxy, Duration::from_secs(2))
                .expect("first lookup source did not connect");
            let first_target = read_socks5_target(&mut first);
            let mut second = accept_within(&proxy, Duration::from_millis(500))
                .expect("second lookup source did not connect concurrently");
            let second_target = read_socks5_target(&mut second);
            let mut targets = vec![first_target, second_target];
            targets.sort();
            assert_eq!(
                targets,
                vec![b"ipinfo.io\x01\xbb".to_vec(), b"ipwho.is\x01\xbb".to_vec()]
            );
            for stream in [&mut first, &mut second] {
                stream
                    .set_read_timeout(Some(Duration::from_millis(1000)))
                    .unwrap();
                let mut buf = [0; 1];
                match stream.read(&mut buf) {
                    Ok(0) => {}
                    Err(error)
                        if matches!(
                            error.kind(),
                            io::ErrorKind::ConnectionReset | io::ErrorKind::BrokenPipe
                        ) => {}
                    other => panic!("expected stalled socket to be reclaimed, got {other:?}"),
                }
            }
        });
        let start = Instant::now();
        let result = probe_exit(&ProbeRequest {
            proxy: endpoint,
            auth: None,
            timeout_ms: Some(300),
        });
        assert!(matches!(result, Err(Error::UpstreamConnect)), "{result:?}");
        assert!(
            start.elapsed() < Duration::from_millis(1000),
            "expected unified deadline around 300ms, took {:?}",
            start.elapsed()
        );
        server.join().unwrap();
    }

    struct TempDirGuard(std::path::PathBuf);
    impl Drop for TempDirGuard {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    struct TestPki {
        ca_der: Vec<u8>,
        leaf_der: Vec<u8>,
        leaf_key_der: Vec<u8>,
    }

    fn run_openssl(args: &[&str]) {
        let output = std::process::Command::new("openssl")
            .args(args)
            .output()
            .expect("failed to execute openssl");
        assert!(
            output.status.success(),
            "openssl {args:?} failed: {}",
            String::from_utf8_lossy(&output.stderr)
        );
    }

    fn generate_test_pki() -> TestPki {
        static COUNTER: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
        let id = COUNTER.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "cch-nethelper-test-pki-{}-{id}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let _guard = TempDirGuard(dir.clone());

        let ext = dir.join("ext.cnf");
        let ca_key = dir.join("ca.key");
        let ca_pem = dir.join("ca.pem");
        let ca_der = dir.join("ca.der");
        let leaf_key = dir.join("leaf.key");
        let leaf_key_der = dir.join("leaf.key.der");
        let leaf_csr = dir.join("leaf.csr");
        let leaf_pem = dir.join("leaf.pem");
        let leaf_der = dir.join("leaf.der");

        std::fs::write(
            &ext,
            "[req]\ndistinguished_name = dn\n[dn]\n\
             [v3_ca]\nbasicConstraints = critical, CA:TRUE\nkeyUsage = critical, keyCertSign, cRLSign\n\
             [v3_leaf]\nbasicConstraints = critical, CA:FALSE\nkeyUsage = critical, digitalSignature\n\
             extendedKeyUsage = serverAuth\nsubjectAltName = DNS:ipinfo.io, DNS:ipwho.is\n",
        )
        .unwrap();

        let p = |path: &std::path::Path| path.to_str().unwrap().to_owned();
        run_openssl(&[
            "ecparam",
            "-name",
            "prime256v1",
            "-genkey",
            "-noout",
            "-out",
            &p(&ca_key),
        ]);
        run_openssl(&[
            "req",
            "-new",
            "-x509",
            "-sha256",
            "-key",
            &p(&ca_key),
            "-subj",
            "/CN=cch-test-ca",
            "-days",
            "1",
            "-extensions",
            "v3_ca",
            "-config",
            &p(&ext),
            "-out",
            &p(&ca_pem),
        ]);
        run_openssl(&[
            "x509",
            "-in",
            &p(&ca_pem),
            "-outform",
            "DER",
            "-out",
            &p(&ca_der),
        ]);
        run_openssl(&[
            "ecparam",
            "-name",
            "prime256v1",
            "-genkey",
            "-noout",
            "-out",
            &p(&leaf_key),
        ]);
        run_openssl(&[
            "pkcs8",
            "-topk8",
            "-nocrypt",
            "-in",
            &p(&leaf_key),
            "-outform",
            "DER",
            "-out",
            &p(&leaf_key_der),
        ]);
        run_openssl(&[
            "req",
            "-new",
            "-key",
            &p(&leaf_key),
            "-subj",
            "/CN=ipinfo.io",
            "-config",
            &p(&ext),
            "-out",
            &p(&leaf_csr),
        ]);
        run_openssl(&[
            "x509",
            "-req",
            "-sha256",
            "-in",
            &p(&leaf_csr),
            "-CA",
            &p(&ca_pem),
            "-CAkey",
            &p(&ca_key),
            "-CAcreateserial",
            "-days",
            "1",
            "-extfile",
            &p(&ext),
            "-extensions",
            "v3_leaf",
            "-out",
            &p(&leaf_pem),
        ]);
        run_openssl(&[
            "x509",
            "-in",
            &p(&leaf_pem),
            "-outform",
            "DER",
            "-out",
            &p(&leaf_der),
        ]);

        TestPki {
            ca_der: std::fs::read(&ca_der).unwrap(),
            leaf_der: std::fs::read(&leaf_der).unwrap(),
            leaf_key_der: std::fs::read(&leaf_key_der).unwrap(),
        }
    }

    fn assert_tcp_closed_within(stream: &mut TcpStream, limit: Duration) {
        let deadline = Instant::now() + limit;
        let mut buf = [0u8; 1024];
        loop {
            let remaining = deadline
                .checked_duration_since(Instant::now())
                .filter(|d| !d.is_zero())
                .expect("expected loser TCP socket to close before deadline");
            stream.set_read_timeout(Some(remaining)).unwrap();
            match stream.read(&mut buf) {
                Ok(0) => return,
                Ok(_) => continue,
                Err(error)
                    if matches!(
                        error.kind(),
                        io::ErrorKind::ConnectionReset | io::ErrorKind::BrokenPipe
                    ) =>
                {
                    return;
                }
                Err(error) => {
                    panic!("expected loser TCP socket to be closed promptly, got {error:?}")
                }
            }
        }
    }

    #[test]
    fn real_reqwest_https_backup_success_closes_stalled_primary_socket() {
        let pki = generate_test_pki();
        let server_config = Arc::new(
            rustls::ServerConfig::builder_with_provider(Arc::new(
                rustls::crypto::ring::default_provider(),
            ))
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(
                vec![
                    rustls::pki_types::CertificateDer::from(pki.leaf_der),
                    rustls::pki_types::CertificateDer::from(pki.ca_der.clone()),
                ],
                rustls::pki_types::PrivateKeyDer::Pkcs8(
                    rustls::pki_types::PrivatePkcs8KeyDer::from(pki.leaf_key_der),
                ),
            )
            .unwrap(),
        );

        let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
        let endpoint = proxy.local_addr().unwrap();
        let server = thread::spawn(move || {
            let mut first = accept_within(&proxy, Duration::from_secs(2))
                .expect("first lookup source did not connect");
            let first_target = read_socks5_target(&mut first);
            let mut second = accept_within(&proxy, Duration::from_millis(1000))
                .expect("second lookup source did not connect concurrently");
            let second_target = read_socks5_target(&mut second);

            let (mut primary, mut backup) =
                match (first_target.as_slice(), second_target.as_slice()) {
                    (b"ipwho.is\x01\xbb", b"ipinfo.io\x01\xbb") => (first, second),
                    (b"ipinfo.io\x01\xbb", b"ipwho.is\x01\xbb") => (second, first),
                    other => panic!("unexpected SOCKS5 targets: {other:?}"),
                };

            // Complete SOCKS5 CONNECT for both; stall primary during TLS while backup serves HTTPS.
            primary
                .write_all(&[5, 0, 0, 1, 127, 0, 0, 1, 0, 0])
                .unwrap();
            backup.write_all(&[5, 0, 0, 1, 127, 0, 0, 1, 0, 0]).unwrap();
            backup
                .set_read_timeout(Some(Duration::from_secs(2)))
                .unwrap();
            backup
                .set_write_timeout(Some(Duration::from_secs(2)))
                .unwrap();

            let conn = rustls::ServerConnection::new(server_config).unwrap();
            let mut tls = rustls::StreamOwned::new(conn, backup);
            let mut req_buf = Vec::new();
            let mut chunk = [0u8; 512];
            while !req_buf.windows(4).any(|w| w == b"\r\n\r\n") {
                let n = tls.read(&mut chunk).unwrap();
                assert!(n > 0, "unexpected EOF while reading HTTPS request");
                req_buf.extend_from_slice(&chunk[..n]);
            }
            assert!(
                req_buf.starts_with(b"GET /json HTTP/1.1\r\n"),
                "unexpected request: {}",
                String::from_utf8_lossy(&req_buf)
            );

            let body =
                br#"{"ip":"1.1.1.1","city":"Portland","country":"US","org":"AS1 Synthetic Backup"}"#;
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            tls.write_all(response.as_bytes()).unwrap();
            tls.write_all(body).unwrap();
            tls.flush().unwrap();
            drop(tls);

            // Once backup returns a valid HTTPS result, reqwest must close the stalled primary socket.
            assert_tcp_closed_within(&mut primary, Duration::from_millis(1500));
        });

        let proxy_cfg = Proxy::all(format!("socks5h://{endpoint}")).unwrap();
        let client = Client::builder()
            .no_proxy()
            .proxy(proxy_cfg)
            .dns_resolver(Arc::new(NoLocalDns))
            .https_only(true)
            .http1_only()
            .redirect(Policy::none())
            .retry(reqwest::retry::never())
            .pool_max_idle_per_host(0)
            .add_root_certificate(reqwest::Certificate::from_der(&pki.ca_der).unwrap())
            .build()
            .unwrap();

        let start = Instant::now();
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let result = runtime
            .block_on(probe_race::race_lookups(
                LOOKUPS,
                Instant::now() + Duration::from_secs(4),
                |source, budget| {
                    let client = client.clone();
                    async move { fetch(&client, source, budget).await }
                },
            ))
            .unwrap();
        drop(client);
        drop(runtime);

        assert_eq!(result.ip, "1.1.1.1".parse::<IpAddr>().unwrap());
        assert_eq!(result.location, "Portland, US");
        assert_eq!(result.isp, "AS1 Synthetic Backup");
        assert!(
            start.elapsed() < Duration::from_millis(2000),
            "expected prompt HTTPS backup win, took {:?}",
            start.elapsed()
        );
        server.join().unwrap();
    }
}
