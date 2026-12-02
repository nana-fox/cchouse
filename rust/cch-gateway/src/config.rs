// Adapted and modified for cchouse S1 from Claude Manager cm-netstack. See MODIFICATIONS.md.
// Modified from cm-netstack's config.rs. The ABI fixes the guest link and resolver.
use std::net::{Ipv4Addr, SocketAddrV4};

use zeroize::Zeroizing;

pub(crate) const DNS: SocketAddrV4 = SocketAddrV4::new(Ipv4Addr::new(8, 8, 8, 8), 53);

#[derive(Clone)]
pub(crate) struct ProxyConfig {
    pub(crate) endpoint: SocketAddrV4,
    pub(crate) auth: Option<ProxyAuth>,
}

#[derive(Clone)]
pub(crate) struct ProxyAuth {
    pub(crate) username: String,
    pub(crate) password: Zeroizing<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct LinkSpec {
    pub(crate) name: String,
    pub(crate) gw_mac: [u8; 6],
    pub(crate) gw_ip: Ipv4Addr,
    pub(crate) prefix: u8,
    pub(crate) extra_ips: Vec<Ipv4Addr>,
    pub(crate) mtu: u16,
}

impl LinkSpec {
    pub(crate) const MAC: [u8; 6] = [2, 0, 0, 0, 0, 1];
    pub(crate) const MTU: u16 = 1500;
    pub(crate) const GUEST_IP: Ipv4Addr = Ipv4Addr::new(10, 98, 0, 2);

    pub(crate) fn vm(name: impl Into<String>, gw_mac: [u8; 6]) -> Self {
        Self {
            name: name.into(),
            gw_mac,
            gw_ip: Ipv4Addr::new(10, 98, 0, 1),
            prefix: 24,
            extra_ips: Vec::new(),
            mtu: Self::MTU,
        }
    }
}
