// Adapted and modified for cchouse S1 from Claude Manager cm-netstack. See MODIFICATIONS.md.
//! Validated addressing of one link.

use std::net::Ipv4Addr;

use smoltcp::wire::EthernetAddress;

use crate::config::LinkSpec;
use crate::link::max_frame_len;

const MIN_MTU: u16 = 576;
const MAX_MTU: u16 = 9000;
const MAX_NAME_LEN: usize = 64;

/// Why a link specification was refused.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("invalid link specification: {0}")]
pub(crate) struct AttachError(&'static str);

#[derive(Debug, Clone)]
pub(crate) struct Addressing {
    pub(crate) gw_mac: EthernetAddress,
    pub(crate) gw_ip: Ipv4Addr,
    pub(crate) prefix: u8,
    /// Addresses the gateway answers for; the gateway address comes first.
    pub(crate) local_ips: Vec<Ipv4Addr>,
    pub(crate) mtu: u16,
}

impl Addressing {
    pub(crate) fn from_spec(spec: &LinkSpec) -> Result<Self, AttachError> {
        let invalid = |reason| Err(AttachError(reason));
        if spec.name.is_empty() || spec.name.len() > MAX_NAME_LEN {
            return invalid("name must be 1 to 64 bytes");
        }
        let gw_mac = EthernetAddress(spec.gw_mac);
        if !gw_mac.is_unicast() {
            return invalid("gateway MAC must be a unicast address");
        }
        if !(8..=30).contains(&spec.prefix) {
            return invalid("prefix must be between 8 and 30");
        }
        if !(MIN_MTU..=MAX_MTU).contains(&spec.mtu) {
            return invalid("MTU must be between 576 and 9000");
        }
        let mut addressing = Self {
            gw_mac,
            gw_ip: spec.gw_ip,
            prefix: spec.prefix,
            local_ips: vec![spec.gw_ip],
            mtu: spec.mtu,
        };
        if !addressing.is_host_address(spec.gw_ip) {
            return invalid("gateway address must be a host address of its subnet");
        }
        for &ip in &spec.extra_ips {
            if !addressing.is_host_address(ip) || addressing.local_ips.contains(&ip) {
                return invalid("extra addresses must be distinct host addresses of the subnet");
            }
            addressing.local_ips.push(ip);
        }
        Ok(addressing)
    }

    pub(crate) fn is_local(&self, ip: Ipv4Addr) -> bool {
        self.local_ips.contains(&ip)
    }

    pub(crate) fn is_broadcast(&self, ip: Ipv4Addr) -> bool {
        ip == Ipv4Addr::BROADCAST || ip == self.subnet_broadcast()
    }

    /// An address the guest may legitimately use as its own.
    pub(crate) fn is_guest_source(&self, ip: Ipv4Addr) -> bool {
        ip == LinkSpec::GUEST_IP && self.is_host_address(ip) && !self.is_local(ip)
    }

    pub(crate) fn subnet_broadcast(&self) -> Ipv4Addr {
        Ipv4Addr::from(u32::from(self.gw_ip) | !self.mask())
    }

    pub(crate) fn max_frame_len(&self) -> usize {
        max_frame_len(self.mtu)
    }

    fn mask(&self) -> u32 {
        u32::MAX << (32 - u32::from(self.prefix))
    }

    fn is_host_address(&self, ip: Ipv4Addr) -> bool {
        let mask = self.mask();
        let (ip, net) = (u32::from(ip), u32::from(self.gw_ip) & mask);
        ip & mask == net && ip != net && ip != net | !mask
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const MAC: [u8; 6] = [2, 0, 0, 0, 0, 1];

    #[test]
    fn default_specs_are_valid() {
        let vm = Addressing::from_spec(&LinkSpec::vm("vm", MAC)).expect("vm spec");
        assert_eq!(vm.subnet_broadcast(), Ipv4Addr::new(10, 98, 0, 255));
        assert!(vm.is_guest_source(Ipv4Addr::new(10, 98, 0, 2)));
        assert!(!vm.is_guest_source(Ipv4Addr::new(10, 98, 0, 1)));
        assert!(!vm.is_guest_source(Ipv4Addr::new(10, 98, 0, 0)));
        assert!(!vm.is_guest_source(Ipv4Addr::new(10, 98, 1, 2)));
        assert!(vm.is_broadcast(Ipv4Addr::new(10, 98, 0, 255)));
    }

    #[test]
    fn extra_addresses_are_local_and_never_a_guest_source() {
        let mut spec = LinkSpec::vm("vm", MAC);
        spec.extra_ips.push(Ipv4Addr::new(10, 98, 0, 3));
        let addressing = Addressing::from_spec(&spec).expect("vm spec with a DNS address");
        for ip in [Ipv4Addr::new(10, 98, 0, 1), Ipv4Addr::new(10, 98, 0, 3)] {
            assert!(addressing.is_local(ip));
            assert!(!addressing.is_guest_source(ip));
        }
        assert!(addressing.is_guest_source(Ipv4Addr::new(10, 98, 0, 2)));
        spec.extra_ips.push(Ipv4Addr::new(10, 98, 0, 1));
        assert!(
            Addressing::from_spec(&spec).is_err(),
            "duplicate of the gateway"
        );
    }

    #[test]
    fn rejects_unusable_specs() {
        let base = LinkSpec::vm("vm", MAC);
        let mut cases = Vec::new();
        cases.push(LinkSpec {
            gw_mac: [1, 0, 0, 0, 0, 1],
            ..base.clone()
        });
        cases.push(LinkSpec {
            prefix: 31,
            ..base.clone()
        });
        cases.push(LinkSpec {
            mtu: 100,
            ..base.clone()
        });
        cases.push(LinkSpec {
            gw_ip: Ipv4Addr::new(10, 98, 0, 255),
            ..base.clone()
        });
        cases.push(LinkSpec {
            extra_ips: vec![Ipv4Addr::new(192, 168, 1, 1)],
            ..base.clone()
        });
        cases.push(LinkSpec {
            name: String::new(),
            ..base
        });
        for spec in cases {
            assert!(Addressing::from_spec(&spec).is_err(), "{spec:?}");
        }
    }
}
