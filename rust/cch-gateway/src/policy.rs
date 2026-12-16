// Adapted and modified for cchouse S1 from Claude Manager cm-netstack. See MODIFICATIONS.md.
//! IPv4 destinations blocked before any proxy CONNECT can be created.

use std::net::{IpAddr, Ipv4Addr, SocketAddrV4};

#[repr(C)]
pub struct CchReservedIpv4Range {
    pub network: u32,
    pub prefix: u8,
}

const fn range(network: [u8; 4], prefix: u8) -> CchReservedIpv4Range {
    CchReservedIpv4Range {
        network: u32::from_be_bytes(network),
        prefix,
    }
}

/// Private, shared, loopback, link-local, documentation, benchmarking, multicast and
/// reserved space (RFC 6890). Gateway services are matched before this table is consulted.
pub(crate) static BLOCKED: &[CchReservedIpv4Range] = &[
    range([0, 0, 0, 0], 8),
    range([10, 0, 0, 0], 8),
    range([100, 64, 0, 0], 10),
    range([127, 0, 0, 0], 8),
    range([169, 254, 0, 0], 16),
    range([172, 16, 0, 0], 12),
    range([192, 0, 0, 0], 24),
    range([192, 0, 2, 0], 24),
    range([192, 88, 99, 0], 24),
    range([192, 168, 0, 0], 16),
    range([198, 18, 0, 0], 15),
    range([198, 51, 100, 0], 24),
    range([203, 0, 113, 0], 24),
    range([224, 0, 0, 0], 4),
    range([240, 0, 0, 0], 4),
];

/// Whether the gateway blocks an IPv4 destination before creating a proxy tunnel.
pub fn is_blocked_ip(ip: Ipv4Addr) -> bool {
    let ip = u32::from(ip);
    BLOCKED
        .iter()
        .any(|range| ip & mask(range.prefix) == range.network)
}

/// Whether an IPv4 or IPv6 address belongs to a reserved, private, loopback,
/// link-local, documentation, benchmarking, multicast, or synthetic (NAT64/6to4)
/// range that must never appear in public DNS answers.
pub fn is_reserved_ip(address: IpAddr) -> bool {
    match address {
        IpAddr::V4(ip) => is_blocked_ip(ip),
        IpAddr::V6(ip) => match ip.segments() {
            // NAT64 well-known prefix. Apply the IPv4 policy to the embedded address.
            [0x64, 0xff9b, 0, 0, 0, 0, ..] => {
                is_blocked_ip(Ipv4Addr::from_bits(ip.to_bits() as u32))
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
                    || ip.to_ipv4_mapped().is_some_and(is_blocked_ip)
            }
        },
    }
}

pub(crate) fn is_blocked_tcp(dst: SocketAddrV4) -> bool {
    dst.port() == 0 || is_blocked_ip(*dst.ip())
}

fn mask(prefix: u8) -> u32 {
    u32::MAX.checked_shl(32 - u32::from(prefix)).unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ip(s: &str) -> Ipv4Addr {
        s.parse().expect("valid test address")
    }

    #[test]
    fn table_entries_are_canonical_networks() {
        for &CchReservedIpv4Range { network, prefix } in BLOCKED {
            assert_eq!(network & !mask(prefix), 0, "{network}/{prefix}");
        }
    }

    #[test]
    fn blocks_every_reserved_range_at_both_edges() {
        let edges = [
            ("0.0.0.0", "0.255.255.255"),
            ("10.0.0.0", "10.255.255.255"),
            ("100.64.0.0", "100.127.255.255"),
            ("127.0.0.0", "127.255.255.255"),
            ("169.254.0.0", "169.254.255.255"),
            ("172.16.0.0", "172.31.255.255"),
            ("192.0.0.0", "192.0.0.255"),
            ("192.0.2.0", "192.0.2.255"),
            ("192.88.99.0", "192.88.99.255"),
            ("192.168.0.0", "192.168.255.255"),
            ("198.18.0.0", "198.19.255.255"),
            ("198.51.100.0", "198.51.100.255"),
            ("203.0.113.0", "203.0.113.255"),
            ("224.0.0.0", "239.255.255.255"),
            ("240.0.0.0", "255.255.255.255"),
        ];
        for (first, last) in edges {
            assert!(is_blocked_ip(ip(first)), "{first}");
            assert!(is_blocked_ip(ip(last)), "{last}");
        }
    }

    #[test]
    fn allows_public_addresses_next_to_blocked_ranges() {
        for allowed in [
            "1.1.1.1",
            "8.8.8.8",
            "9.255.255.255",
            "11.0.0.0",
            "100.63.255.255",
            "100.128.0.0",
            "126.255.255.255",
            "128.0.0.0",
            "169.253.255.255",
            "172.15.255.255",
            "172.32.0.0",
            "192.0.1.0",
            "192.167.255.255",
            "192.169.0.0",
            "198.17.255.255",
            "198.20.0.0",
            "223.255.255.255",
        ] {
            assert!(!is_blocked_ip(ip(allowed)), "{allowed}");
        }
    }

    #[test]
    fn tcp_port_zero_is_blocked_even_for_public_hosts() {
        assert!(is_blocked_tcp(SocketAddrV4::new(ip("1.1.1.1"), 0)));
        assert!(!is_blocked_tcp(SocketAddrV4::new(ip("1.1.1.1"), 443)));
        assert!(is_blocked_tcp(SocketAddrV4::new(ip("10.0.2.2"), 22)));
    }

    #[test]
    fn reserved_ip_blocks_ipv4_ipv6_nat64_and_mapped_ranges() {
        for reserved in [
            "198.18.0.1",
            "10.0.0.1",
            "127.0.0.1",
            "100.64.0.1",
            "203.0.113.1",
            "::",
            "::1",
            "::ffff:198.18.0.1",
            "::ffff:10.0.0.1",
            "64:ff9b::198.18.0.1",
            "64:ff9b:1::1",
            "2001:db8::1",
            "3fff:fff:ffff::1",
            "2001:2:0:ffff::1",
            "100::ffff:ffff:ffff:ffff",
            "fec0::1",
            "feff::1",
            "2002:808:808::1",
            "fc00::1",
            "fd12:3456::1",
            "fe80::1",
            "ff02::1",
        ] {
            let addr: IpAddr = reserved.parse().unwrap();
            assert!(is_reserved_ip(addr), "expected reserved: {reserved}");
        }
        use std::net::Ipv6Addr;

        for public in [
            IpAddr::V4(Ipv4Addr::new(1, 1, 1, 1)),
            IpAddr::V4(Ipv4Addr::new(8, 8, 4, 4)),
            IpAddr::V6(Ipv6Addr::new(0, 0, 0, 0, 0, 0xffff, 0x0808, 0x0808)),
            IpAddr::V6(Ipv6Addr::new(0x64, 0xff9b, 0, 0, 0, 0, 0x0808, 0x0808)),
            IpAddr::V6(Ipv6Addr::new(0x64, 0xff9b, 2, 0, 0, 0, 0, 1)),
            IpAddr::V6(Ipv6Addr::new(0x2001, 0x4860, 0x4860, 0, 0, 0, 0, 0x8844)),
            IpAddr::V6(Ipv6Addr::new(0x2001, 0x0db9, 0, 0, 0, 0, 0, 1)),
            IpAddr::V6(Ipv6Addr::new(0x3fff, 0x1000, 0, 0, 0, 0, 0, 1)),
            IpAddr::V6(Ipv6Addr::new(0x2001, 2, 1, 0, 0, 0, 0, 1)),
            IpAddr::V6(Ipv6Addr::new(0x100, 0, 0, 2, 0, 0, 0, 1)),
            IpAddr::V6(Ipv6Addr::new(0x2003, 0, 0, 0, 0, 0, 0, 1)),
        ] {
            assert!(!is_reserved_ip(public), "expected public: {public}");
        }
    }
}
