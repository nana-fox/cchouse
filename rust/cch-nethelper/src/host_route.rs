use std::net::IpAddr;

use crate::Result;
#[cfg(any(test, target_os = "macos"))]
use crate::{Error, dns_probe};

pub(crate) fn is_ethernet_interface(name: &str) -> bool {
    name.strip_prefix("en")
        .is_some_and(|index| !index.is_empty() && index.bytes().all(|b| b.is_ascii_digit()))
        && name.len() < 16
}

#[cfg(target_os = "macos")]
pub(crate) fn first_hop_interface(address: IpAddr) -> Result<Option<String>> {
    select_interface(address, route_to)
}

#[cfg(not(target_os = "macos"))]
pub(crate) fn first_hop_interface(_: IpAddr) -> Result<Option<String>> {
    Ok(None)
}

#[cfg(any(test, target_os = "macos"))]
fn select_interface(
    address: IpAddr,
    route_to: impl Fn(&str, &str) -> Option<Route>,
) -> Result<Option<String>> {
    if dns_probe::is_reserved_address(address) {
        return Ok(None);
    }
    // Mapped literals are dialed as IPv4, so look up the route Xray will use.
    let target = address.to_canonical();
    let family = if target.is_ipv4() { "-inet" } else { "-inet6" };
    let node = route_to(family, &target.to_string()).ok_or(Error::FirstHopBinding)?;
    // The IPv6 route can have a link gateway even when it uses the IPv4 Fake-IP TUN.
    // Query a public IPv4 route as a reference without connecting to the target.
    let fake_ip_tun = is_fake_ip_tun(&node)
        || (target.is_ipv6()
            && is_tun_interface(&node.interface)
            && route_to("-inet", "8.8.8.8")
                .is_some_and(|route| route.interface == node.interface && is_fake_ip_tun(&route)));
    if !fake_ip_tun {
        return Ok(None);
    }
    if address.is_ipv6() {
        return Err(Error::FirstHopBinding);
    }
    let default = route_to("-inet", "default")
        .filter(|route| is_ethernet_interface(&route.interface))
        .ok_or(Error::FirstHopBinding)?;
    Ok(Some(default.interface))
}

#[cfg(any(test, target_os = "macos"))]
struct Route {
    gateway: Option<IpAddr>,
    interface: String,
}

#[cfg(any(test, target_os = "macos"))]
fn parse_route(output: &str) -> Option<Route> {
    let field = |key| {
        output.lines().find_map(|line| {
            let (label, value) = line.trim().split_once(':')?;
            (label == key).then(|| value.trim())
        })
    };
    Some(Route {
        gateway: field("gateway").and_then(|gateway| {
            let address = gateway
                .split_once('%')
                .map_or(gateway, |(address, _)| address);
            address.parse().ok()
        }),
        interface: field("interface")?.to_owned(),
    })
}

#[cfg(any(test, target_os = "macos"))]
fn is_fake_ip_tun(route: &Route) -> bool {
    is_tun_interface(&route.interface)
        && route.gateway.is_some_and(|ip| match ip {
            IpAddr::V4(ip) => matches!(ip.octets(), [198, 18 | 19, _, _]),
            IpAddr::V6(ip) => ip.is_unique_local(),
        })
}

#[cfg(any(test, target_os = "macos"))]
fn is_tun_interface(interface: &str) -> bool {
    interface
        .strip_prefix("utun")
        .is_some_and(|index| !index.is_empty() && index.bytes().all(|b| b.is_ascii_digit()))
}

#[cfg(target_os = "macos")]
fn route_to(family: &str, target: &str) -> Option<Route> {
    use std::process::Command;

    let output = Command::new("/sbin/route")
        .args(["-n", "get", family, target])
        .env_clear()
        .env("LC_ALL", "C")
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    parse_route(std::str::from_utf8(&output.stdout).ok()?)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn identifies_only_fake_ip_tun_routes() {
        for (gateway, interface, expected) in [
            ("198.18.0.1", "utun11", true),
            ("198.19.0.1", "utun5", true),
            ("198.18.0.1", "en1", false),
            ("10.0.0.1", "utun11", false),
            ("192.168.1.1", "en1", false),
            ("link#36", "utun1", false),
            ("fdfe:dcba:9876::1", "utun11", true),
            ("fdfe:dcba:9876::1", "en1", false),
            ("fe80::1%utun1", "utun1", false),
        ] {
            let route = parse_route(&format!(
                "    gateway: {gateway}\n  interface: {interface}\n"
            ))
            .unwrap();
            assert_eq!(is_fake_ip_tun(&route), expected, "{gateway} on {interface}");
        }
        assert!(is_ethernet_interface("en1"));
        assert!(!is_ethernet_interface("utun11"));
        assert!(!is_ethernet_interface("en"));
    }

    #[test]
    fn fake_ip_tun_requires_a_physical_default_route() {
        let address = "8.8.8.8".parse().unwrap();
        let route = |default: Option<&str>| {
            select_interface(address, |family, target| match (family, target) {
                ("-inet", "8.8.8.8") => parse_route("gateway: 198.18.0.1\ninterface: utun3"),
                ("-inet", "default") => default.and_then(parse_route),
                _ => panic!("unexpected route lookup"),
            })
        };
        assert!(matches!(route(None), Err(Error::FirstHopBinding)));
        assert!(matches!(
            route(Some("gateway: link#36\ninterface: utun6")),
            Err(Error::FirstHopBinding)
        ));
        assert_eq!(
            route(Some("gateway: 192.168.1.1\ninterface: en7"))
                .unwrap()
                .as_deref(),
            Some("en7")
        );
        let ordinary = select_interface(address, |family, target| {
            assert_eq!((family, target), ("-inet", "8.8.8.8"));
            parse_route("gateway: 192.168.1.1\ninterface: en7")
        });
        assert!(matches!(ordinary, Ok(None)));
    }

    #[test]
    fn ipv6_fake_ip_routes_fail_closed_and_ordinary_vpns_pass() {
        let address = "2001:4860:4860::8844".parse().unwrap();
        for (gateway, interface, rejected) in [
            ("fdfe:dcba:9876::1%utun11", "utun11", true),
            ("link#36", "utun11", true),
            ("link#36", "utun6", false),
            ("fdfe:dcba:9876::1", "en7", false),
        ] {
            let result = select_interface(address, |family, target| match (family, target) {
                ("-inet6", "2001:4860:4860::8844") => {
                    parse_route(&format!("gateway: {gateway}\ninterface: {interface}"))
                }
                ("-inet", "8.8.8.8") => parse_route("gateway: 198.18.0.1\ninterface: utun11"),
                _ => panic!("unexpected route lookup"),
            });
            if rejected {
                assert!(
                    matches!(result, Err(Error::FirstHopBinding)),
                    "{gateway} on {interface}: {result:?}"
                );
            } else {
                assert!(
                    matches!(result, Ok(None)),
                    "{gateway} on {interface}: {result:?}"
                );
            }
        }
    }

    #[test]
    fn skips_reserved_addresses_and_checks_mapped_ipv4_routes() {
        for address in [
            "192.0.2.1",
            "::1",
            "fd00::1",
            "2001:db8::1",
            "::ffff:198.18.0.1",
        ] {
            let result =
                select_interface(address.parse().unwrap(), |_, _| panic!("reserved address"));
            assert!(matches!(result, Ok(None)));
        }
        let mapped = select_interface("::ffff:8.8.8.8".parse().unwrap(), |family, target| {
            assert_eq!((family, target), ("-inet", "8.8.8.8"));
            parse_route("gateway: 198.18.0.1\ninterface: utun11")
        });
        assert!(matches!(mapped, Err(Error::FirstHopBinding)));
    }
}
