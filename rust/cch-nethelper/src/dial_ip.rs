use std::{
    io::Read,
    net::{IpAddr, Ipv4Addr, SocketAddr},
    sync::Arc,
    time::{Duration, Instant},
};

use hickory_proto::{
    op::{Message, MessageType, OpCode, Query, ResponseCode},
    rr::{Name, RecordType},
};
use reqwest::{blocking::Client, header, redirect::Policy};
use serde::{Deserialize, Serialize};

use crate::{Error, Result, config::valid_dns_name, dns_probe, probe::NoLocalDns};

const DNS_MESSAGE: &str = "application/dns-message";
const MAX_REPLY: u64 = u16::MAX as u64;
// Pinned bootstrap addresses. TLS still verifies the provider hostname.
type Resolver = (&'static str, Ipv4Addr, &'static str);
const PRIMARY_BUDGET: Duration = Duration::from_millis(1500);
const RESOLVERS: [Resolver; 4] = [
    ("dns.google", Ipv4Addr::new(8, 8, 8, 8), "google_doh"),
    (
        "cloudflare-dns.com",
        Ipv4Addr::new(1, 1, 1, 1),
        "cloudflare_doh",
    ),
    ("dns.alidns.com", Ipv4Addr::new(223, 5, 5, 5), "alidns_doh"),
    ("doh.pub", Ipv4Addr::new(1, 12, 12, 12), "dnspod_doh"),
];

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DialIpRequest {
    pub host: String,
    pub timeout_ms: Option<u64>,
}

#[derive(Serialize)]
pub struct DialIpResult {
    pub host: String,
    pub ip: Ipv4Addr,
    pub source: &'static str,
}

pub fn resolve_dial_ip(request: DialIpRequest) -> Result<DialIpResult> {
    resolve_with_resolvers(request, &RESOLVERS, fetch)
}

fn resolve_with_resolvers(
    request: DialIpRequest,
    resolvers: &[Resolver],
    mut fetch: impl FnMut(&str, Ipv4Addr, &[u8], Duration) -> Result<Vec<u8>>,
) -> Result<DialIpResult> {
    let timeout = request.timeout_ms.unwrap_or(5000);
    if !(1..=15_000).contains(&timeout) {
        return Err(Error::Config("invalid dial_ip resolution timeout"));
    }
    let host = request.host.strip_suffix('.').unwrap_or(&request.host);
    if !valid_dns_name(host) || !host.contains('.') || host.parse::<IpAddr>().is_ok() {
        return Err(Error::Config("dial_ip resolution requires a domain name"));
    }
    let name = Name::from_ascii(format!("{host}."))
        .map_err(|_| Error::Config("invalid dial_ip domain name"))?;
    // RFC 8484 recommends ID zero: HTTPS identifies each request independently.
    let mut query = Message::new(0, MessageType::Query, OpCode::Query);
    query.metadata.recursion_desired = true;
    query.add_query(Query::query(name, RecordType::A));
    let wire = query.to_vec().map_err(|_| Error::DialIpResolution)?;
    let deadline = Instant::now() + Duration::from_millis(timeout);
    for (index, &(server, address, source)) in resolvers.iter().enumerate() {
        let remaining = dns_probe::remaining(deadline).map_err(|_| Error::DialIpResolution)?;
        let share = remaining / (resolvers.len() - index) as u32;
        let budget = if index < 2 {
            share.min(PRIMARY_BUDGET)
        } else {
            share
        };
        if let Ok(reply) = fetch(server, address, &wire, budget) {
            match parse_reply(&reply, &query) {
                Ok(ip) => {
                    return Ok(DialIpResult {
                        host: request.host,
                        ip,
                        source,
                    });
                }
                Err(error @ Error::DnsHijackFakeIp(_)) => return Err(error),
                Err(_) => {}
            }
        }
    }
    Err(Error::DialIpResolution)
}

fn fetch(server: &str, address: Ipv4Addr, query: &[u8], timeout: Duration) -> Result<Vec<u8>> {
    let client = Client::builder()
        .no_proxy()
        .dns_resolver(Arc::new(NoLocalDns))
        .resolve(server, SocketAddr::new(address.into(), 443))
        .https_only(true)
        .redirect(Policy::none())
        .retry(reqwest::retry::never())
        .timeout(timeout)
        .build()
        .map_err(|_| Error::DialIpResolution)?;
    let response = client
        .post(format!("https://{server}/dns-query"))
        .header(header::CONTENT_TYPE, DNS_MESSAGE)
        .header(header::ACCEPT, DNS_MESSAGE)
        .body(query.to_owned())
        .send()
        .map_err(|_| Error::DialIpResolution)?;
    if !response.status().is_success()
        || response
            .headers()
            .get(header::CONTENT_TYPE)
            .is_none_or(|value| value != DNS_MESSAGE)
    {
        return Err(Error::DialIpResolution);
    }
    let mut wire = Vec::new();
    response
        .take(MAX_REPLY + 1)
        .read_to_end(&mut wire)
        .map_err(|_| Error::DialIpResolution)?;
    if wire.len() as u64 > MAX_REPLY {
        return Err(Error::DialIpResolution);
    }
    Ok(wire)
}

fn parse_reply(wire: &[u8], query: &Message) -> Result<Ipv4Addr> {
    let reply = Message::from_vec(wire).map_err(|_| Error::DialIpResolution)?;
    if reply.metadata.message_type != MessageType::Response
        || reply.metadata.id != query.metadata.id
        || reply.metadata.op_code != query.metadata.op_code
        || reply.metadata.response_code != ResponseCode::NoError
        || reply.metadata.truncation
        || reply.queries != query.queries
    {
        return Err(Error::DialIpResolution);
    }
    dns_probe::ipv4_answer(&reply, query.queries[0].name())?.ok_or(Error::DialIpResolution)
}

#[cfg(test)]
mod tests {
    use super::*;
    use hickory_proto::rr::{
        RData, Record,
        rdata::{A, CNAME},
    };

    #[test]
    fn primary_timeouts_leave_budget_for_pinned_doh_and_fake_ip_remains_fatal() {
        for (ip, is_fake) in [
            (Ipv4Addr::new(8, 8, 8, 8), false),
            (Ipv4Addr::new(198, 18, 0, 1), true),
        ] {
            let mut attempted = Vec::new();
            let result = resolve_with_resolvers(
                DialIpRequest {
                    host: "node.example.com".into(),
                    timeout_ms: Some(5000),
                },
                &RESOLVERS,
                |server, address, wire, budget| {
                    attempted.push(address);
                    match server {
                        "dns.google" | "cloudflare-dns.com" => {
                            assert!(!budget.is_zero() && budget <= PRIMARY_BUDGET);
                            std::thread::sleep(budget);
                            Err(Error::DialIpResolution)
                        }
                        "dns.alidns.com" => {
                            assert!(budget >= Duration::from_secs(1));
                            let mut reply = Message::from_vec(wire).unwrap().into_response();
                            reply.add_answer(Record::from_rdata(
                                reply.queries[0].name().clone(),
                                60,
                                RData::A(A(ip)),
                            ));
                            Ok(reply.to_vec().unwrap())
                        }
                        other => panic!("unexpected resolver {other}"),
                    }
                },
            );
            assert_eq!(
                attempted,
                [
                    Ipv4Addr::new(8, 8, 8, 8),
                    Ipv4Addr::new(1, 1, 1, 1),
                    Ipv4Addr::new(223, 5, 5, 5),
                ]
            );
            if is_fake {
                assert!(matches!(result, Err(Error::DnsHijackFakeIp(found)) if found == ip));
            } else {
                let result = result.unwrap();
                assert_eq!(result.ip, ip);
                assert_eq!(result.source, "alidns_doh");
            }
        }
    }

    #[test]
    fn resolves_only_the_matching_public_a_record_or_cname() {
        let host = Name::from_ascii("node.example.com.").unwrap();
        let origin = Name::from_ascii("origin.example.com.").unwrap();
        let mut query = Message::new(0, MessageType::Query, OpCode::Query);
        query.add_query(Query::query(host.clone(), RecordType::A));
        let mut reply = query.clone().into_response();
        reply.add_answer(Record::from_rdata(
            origin.clone(),
            60,
            RData::A(A(Ipv4Addr::new(1, 1, 1, 1))),
        ));
        assert!(parse_reply(&reply.to_vec().unwrap(), &query).is_err());
        reply.add_answer(Record::from_rdata(
            host,
            60,
            RData::CNAME(CNAME(origin.clone())),
        ));
        assert_eq!(
            parse_reply(&reply.to_vec().unwrap(), &query).unwrap(),
            Ipv4Addr::new(1, 1, 1, 1)
        );
        for ip in [Ipv4Addr::new(198, 18, 0, 1), Ipv4Addr::new(192, 0, 2, 1)] {
            let mut mixed = reply.clone();
            mixed.add_answer(Record::from_rdata(origin.clone(), 60, RData::A(A(ip))));
            assert!(
                matches!(parse_reply(&mixed.to_vec().unwrap(), &query), Err(Error::DnsHijackFakeIp(addr)) if addr == ip)
            );
        }
        reply.metadata.id = 1;
        assert!(parse_reply(&reply.to_vec().unwrap(), &query).is_err());
    }
}
