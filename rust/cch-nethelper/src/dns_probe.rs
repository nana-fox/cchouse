use std::{
    io::{self, Read, Write},
    net::{IpAddr, Ipv4Addr, SocketAddrV4, TcpStream},
    time::{Duration, Instant},
};

use cch_gateway::TCP_DNS_RESOLVERS;
use hickory_proto::{
    op::{Message, MessageType, OpCode, Query, ResponseCode},
    rr::{DNSClass, Name, RData, RecordType},
};
use zeroize::Zeroizing;

use crate::{Auth, Error, ProbeRequest, Result};

// Match the gateway's transport. Use two candidates on each port to leave
// enough time for a DNS reply even when the previous connects silently stall.
const RESOLVERS: [SocketAddrV4; 4] = [
    TCP_DNS_RESOLVERS[0],
    TCP_DNS_RESOLVERS[1],
    TCP_DNS_RESOLVERS[3],
    TCP_DNS_RESOLVERS[4],
];
const CHECK_NAME: &str = "www.gstatic.com.";
const PORT_443_BUDGET: Duration = Duration::from_secs(4);

pub(crate) fn check(request: &ProbeRequest, deadline: Instant) -> Result<()> {
    let name = Name::from_ascii(CHECK_NAME).expect("fixed DNS probe name");
    let mut reached_proxy = false;
    for (index, resolver) in RESOLVERS.into_iter().enumerate() {
        let now = Instant::now();
        if now >= deadline {
            break;
        }
        let remaining = deadline - now;
        let share = remaining / (RESOLVERS.len() - index) as u32;
        let budget = if resolver.port() == 443 {
            remaining.min(share.max(PORT_443_BUDGET))
        } else {
            share
        };
        match check_resolver(request, resolver, now + budget, &name) {
            Err(Error::DnsProbe) => reached_proxy = true,
            Err(Error::UpstreamConnect) => {}
            result => return result,
        }
    }
    Err(if reached_proxy {
        Error::DnsProbe
    } else {
        Error::UpstreamConnect
    })
}

fn check_resolver(
    request: &ProbeRequest,
    resolver: SocketAddrV4,
    deadline: Instant,
    name: &Name,
) -> Result<()> {
    let mut tunnel = tunnel(request, resolver, deadline)?;
    for kind in [RecordType::A, RecordType::AAAA] {
        let mut id = [0; 2];
        getrandom::fill(&mut id).map_err(|_| Error::Entropy)?;
        let mut query = Message::new(u16::from_be_bytes(id), MessageType::Query, OpCode::Query);
        query.metadata.recursion_desired = true;
        query.add_query(Query::query(name.clone(), kind));
        let reply = exchange(&mut tunnel, &query).map_err(|_| Error::DnsProbe)?;
        for record in &reply.answers {
            let addr = match &record.data {
                RData::A(addr) => IpAddr::V4(addr.0),
                RData::AAAA(addr) => IpAddr::V6(addr.0),
                _ => continue,
            };
            check_address(addr)?;
        }
        // Some networks don't serve AAAA. A known public IPv4 name must still
        // produce an A answer, otherwise this route isn't ready for guest DNS.
        if kind == RecordType::A && ipv4_answer(&reply, name)?.is_none() {
            return Err(Error::DnsProbe);
        }
    }
    Ok(())
}

pub(crate) fn ipv4_answer<'a>(reply: &'a Message, mut owner: &'a Name) -> Result<Option<Ipv4Addr>> {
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
                    check_address(ip.0.into())?;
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

pub(crate) fn check_address(address: IpAddr) -> Result<()> {
    if is_reserved_address(address) {
        return Err(Error::DnsHijackFakeIp(address));
    }
    Ok(())
}

pub(crate) fn is_reserved_address(address: IpAddr) -> bool {
    match address {
        IpAddr::V4(ip) => cch_gateway::is_reserved_ipv4(ip),
        IpAddr::V6(ip) => match ip.segments() {
            // NAT64 well-known prefix. Apply the IPv4 policy to the embedded address.
            [0x64, 0xff9b, 0, 0, 0, 0, ..] => {
                cch_gateway::is_reserved_ipv4(Ipv4Addr::from_bits(ip.to_bits() as u32))
            }
            [0x64, 0xff9b, 1, ..] // local-use NAT64
            | [0x2001, 0x0db8, ..] | [0x3fff, 0..=0x0fff, ..] // documentation
            | [0x2001, 2, 0, ..] // benchmarking
            | [0x100, 0, 0, 0, ..] // discard-only
            | [0xfec0..=0xfeff, ..] // deprecated site-local
            | [0x2002, ..] => true, // 6to4
            _ => {
                ip.is_loopback()
                    || ip.is_unique_local()
                    || ip.is_unicast_link_local()
                    || ip.is_unspecified()
                    || ip.is_multicast()
                    || ip.to_ipv4_mapped().is_some_and(cch_gateway::is_reserved_ipv4)
            }
        },
    }
}

fn tunnel(
    request: &ProbeRequest,
    resolver: SocketAddrV4,
    deadline: Instant,
) -> Result<DeadlineStream> {
    let socket = remaining(deadline)
        .and_then(|timeout| TcpStream::connect_timeout(&request.proxy, timeout))
        .map_err(|_| Error::UpstreamConnect)?;
    let mut stream = DeadlineStream { socket, deadline };
    let method = if request.auth.is_some() { 2 } else { 0 };
    let mut response = [0; 2];
    stream
        .write_all(&[5, 1, method])
        .and_then(|()| stream.read_exact(&mut response))
        .map_err(|_| Error::UpstreamConnect)?;
    if response != [5, method] {
        return Err(if response[0] == 5 {
            Error::ProxyAuth
        } else {
            Error::UpstreamConnect
        });
    }
    if let Some(auth) = &request.auth {
        authenticate(&mut stream, auth)?;
    }
    connect_resolver(&mut stream, resolver).map_err(|_| Error::DnsProbe)?;
    Ok(stream)
}

fn connect_resolver(stream: &mut DeadlineStream, resolver: SocketAddrV4) -> io::Result<()> {
    let [a, b, c, d] = resolver.ip().octets();
    let [high, low] = resolver.port().to_be_bytes();
    stream.write_all(&[5, 1, 0, 1, a, b, c, d, high, low])?;
    let mut response = [0; 4];
    stream.read_exact(&mut response)?;
    if response[..3] != [5, 0, 0] {
        return Err(io::Error::other("SOCKS5 DNS CONNECT refused"));
    }
    let bound_len = match response[3] {
        1 => 4,
        4 => 16,
        3 => {
            let mut size = [0];
            stream.read_exact(&mut size)?;
            usize::from(size[0])
        }
        _ => return Err(io::Error::other("invalid SOCKS5 reply")),
    };
    stream.read_exact(&mut [0; 257][..bound_len + 2])?;
    Ok(())
}

fn authenticate(stream: &mut DeadlineStream, auth: &Auth) -> Result<()> {
    let user = auth.username.as_bytes();
    let pass = auth.password.as_bytes();
    let user_len = u8::try_from(user.len()).map_err(|_| Error::ProxyAuth)?;
    let pass_len = u8::try_from(pass.len()).map_err(|_| Error::ProxyAuth)?;
    let mut request = Zeroizing::new(Vec::with_capacity(user.len() + pass.len() + 3));
    request.extend([1, user_len]);
    request.extend(user);
    request.push(pass_len);
    request.extend(pass);
    let mut response = [0; 2];
    stream
        .write_all(&request)
        .and_then(|()| stream.read_exact(&mut response))
        .map_err(|_| Error::UpstreamConnect)?;
    if response != [1, 0] {
        return Err(Error::ProxyAuth);
    }
    Ok(())
}

fn exchange(stream: &mut (impl Read + Write), query: &Message) -> io::Result<Message> {
    let wire = query.to_vec().map_err(io::Error::other)?;
    let len = u16::try_from(wire.len()).map_err(io::Error::other)?;
    stream.write_all(&len.to_be_bytes())?;
    stream.write_all(&wire)?;
    let mut len = [0; 2];
    stream.read_exact(&mut len)?;
    let mut wire = vec![0; usize::from(u16::from_be_bytes(len))];
    stream.read_exact(&mut wire)?;
    let reply = Message::from_vec(&wire).map_err(io::Error::other)?;
    if reply.metadata.message_type != MessageType::Response
        || reply.metadata.id != query.metadata.id
        || reply.metadata.op_code != query.metadata.op_code
        || reply.metadata.response_code != ResponseCode::NoError
        || reply.metadata.truncation
        || reply.queries != query.queries
    {
        return Err(io::Error::other("invalid DNS probe reply"));
    }
    Ok(reply)
}

pub(crate) fn remaining(deadline: Instant) -> io::Result<Duration> {
    deadline
        .checked_duration_since(Instant::now())
        .filter(|duration| !duration.is_zero())
        .ok_or_else(|| io::ErrorKind::TimedOut.into())
}

struct DeadlineStream {
    socket: TcpStream,
    deadline: Instant,
}

impl Read for DeadlineStream {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.socket
            .set_read_timeout(Some(remaining(self.deadline)?))?;
        self.socket.read(buf)
    }
}

impl Write for DeadlineStream {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.socket
            .set_write_timeout(Some(remaining(self.deadline)?))?;
        self.socket.write(buf)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.socket.flush()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_reserved_ipv6_prefixes_and_reserved_nat64_targets() {
        let missed: Vec<_> = [
            "64:ff9b::198.18.0.1",
            "64:ff9b:1::1",
            "2001:db8::1",
            "3fff:fff:ffff::1",
            "2001:2:0:ffff::1",
            "100::ffff:ffff:ffff:ffff",
            "fec0::1",
            "feff::1",
            "2002:808:808::1",
        ]
        .into_iter()
        .filter(|address| {
            let ip = address.parse().unwrap();
            !matches!(check_address(ip), Err(Error::DnsHijackFakeIp(found)) if found == ip)
        })
        .collect();
        assert!(
            missed.is_empty(),
            "missed reserved IPv6 addresses: {missed:?}"
        );
        for address in [
            "64:ff9b::8.8.8.8",
            "64:ff9b:2::1",
            "2001:db9::1",
            "3fff:1000::1",
            "2001:2:1::1",
            "100:0:0:2::1",
            "2003::1",
        ] {
            assert!(check_address(address.parse().unwrap()).is_ok(), "{address}");
        }
    }
}
