use std::{
    error::Error as _,
    io::{self, Read},
    net::{IpAddr, SocketAddr},
    sync::Arc,
    time::{Duration, Instant},
};

use reqwest::{
    Proxy,
    blocking::Client,
    dns::{Name, Resolve, Resolving},
    redirect::Policy,
};
use serde::{Deserialize, Serialize};

use crate::{Auth, Error, Result, dns_probe};

const MAX_RESPONSE: u64 = 64 * 1024;
const LOOKUPS: [Lookup; 2] = [Lookup::IpWho, Lookup::IpInfo];

#[derive(Clone, Copy)]
enum Lookup {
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

    fn parse(self, payload: &[u8], latency_ms: u64) -> Result<ProbeResult> {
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

#[derive(Deserialize)]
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

fn probe_timeout(request: &ProbeRequest) -> Result<Duration> {
    let timeout = request.timeout_ms.unwrap_or(10_000);
    if request.proxy.port() == 0
        || request.proxy.ip().is_unspecified()
        || request.proxy.ip().is_multicast()
        || !(1..=15_000).contains(&timeout)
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
        .build()
        .map_err(|_| Error::Probe)
}

pub fn probe(request: &ProbeRequest) -> Result<ProbeResult> {
    let timeout = probe_timeout(request)?;
    let start = Instant::now();
    let deadline = start + timeout;
    // First establish the actual HTTPS path. Only then identify failures on TCP 53 as DNS failures.
    // Reserve part of the total budget for DNS even when the primary lookup stalls.
    let result = lookup(request, deadline - timeout / 4)?;
    dns_probe::check(request, deadline)?;
    Ok(result)
}

pub fn probe_exit(request: &ProbeRequest) -> Result<ProbeResult> {
    lookup(request, Instant::now() + probe_timeout(request)?)
}

pub fn probe_dns(request: &ProbeRequest) -> Result<()> {
    dns_probe::check(request, Instant::now() + probe_timeout(request)?)
}

fn lookup(request: &ProbeRequest, deadline: Instant) -> Result<ProbeResult> {
    let client = client(request)?;
    let mut previous = Error::UpstreamConnect;
    for (index, source) in LOOKUPS.iter().enumerate() {
        let remaining = dns_probe::remaining(deadline).map_err(|_| Error::UpstreamConnect)?;
        // A stuck primary must leave time for an independent HTTPS source.
        let budget = remaining / (LOOKUPS.len() - index) as u32;
        match fetch(&client, *source, budget) {
            result @ (Ok(_) | Err(Error::ProxyAuth | Error::DnsHijackFakeIp(_))) => return result,
            Err(error) => {
                // HTTP-level evidence means CONNECT and TLS worked. An explicit TLS
                // failure is likewise more informative than a generic connect failure.
                if matches!(error, Error::Probe) || matches!(previous, Error::UpstreamConnect) {
                    previous = error;
                }
            }
        }
    }
    Err(previous)
}

fn fetch(client: &Client, lookup: Lookup, timeout: Duration) -> Result<ProbeResult> {
    let start = Instant::now();
    let response = client
        .get(lookup.url())
        .timeout(timeout)
        .send()
        .map_err(|error| classify_request_error(&error))?;
    if !response.status().is_success() {
        return Err(Error::Probe);
    }
    let mut payload = Vec::new();
    response
        .take(MAX_RESPONSE + 1)
        .read_to_end(&mut payload)
        .map_err(|_| Error::Probe)?;
    if payload.len() as u64 > MAX_RESPONSE {
        return Err(Error::Probe);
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
        op::Message,
        rr::{
            RData, Record, RecordType,
            rdata::{A, AAAA},
        },
    };
    use serde_json::json;
    use std::{
        io::{Read, Write},
        net::{TcpListener, TcpStream},
        thread,
    };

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
        // BND.ADDR is the proxy's local address, not the DNS answer.
        client.write_all(&[5, 0, 0, 1, 127, 0, 0, 1, 0, 0]).unwrap();
        for kind in [RecordType::A, RecordType::AAAA] {
            let mut query = read_dns(&mut client);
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

    #[test]
    fn tries_each_lookup_only_via_remote_dns() {
        let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
        let endpoint = proxy.local_addr().unwrap();
        let server = thread::spawn(move || {
            for name in [b"ipwho.is\x01\xbb".as_slice(), b"ipinfo.io\x01\xbb"] {
                let mut client = accept_lookup(&proxy, name);
                client.write_all(&[5, 2, 0, 1, 0, 0, 0, 0, 0, 0]).unwrap();
                let mut next = [0; 1];
                assert_eq!(client.read(&mut next).unwrap(), 0);
            }
        });
        let result = probe(&ProbeRequest {
            proxy: endpoint,
            auth: None,
            timeout_ms: Some(2000),
        });
        assert!(matches!(result, Err(Error::UpstreamConnect)));
        server.join().unwrap();
    }

    fn accept_lookup(proxy: &TcpListener, name: &[u8]) -> TcpStream {
        let (mut client, _) = proxy.accept().unwrap();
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
        assert_eq!(destination, name);
        client
    }

    #[test]
    fn reports_tls_error_when_the_proxy_connects_but_tls_is_invalid() {
        let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
        let endpoint = proxy.local_addr().unwrap();
        let server = thread::spawn(move || {
            for name in [b"ipwho.is\x01\xbb".as_slice(), b"ipinfo.io\x01\xbb"] {
                let mut client = accept_lookup(&proxy, name);
                client.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).unwrap();
                assert!(client.read(&mut [0; 2048]).unwrap() > 0);
                client.write_all(b"HTTP/1.1 200 OK\r\n\r\n").unwrap();
            }
        });
        let result = probe(&ProbeRequest {
            proxy: endpoint,
            auth: None,
            timeout_ms: Some(2000),
        });
        assert!(matches!(result, Err(Error::TlsHandshake)), "{result:?}");
        server.join().unwrap();
    }

    #[test]
    fn reports_proxy_auth_rejection_without_attempting_another_source() {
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
}
