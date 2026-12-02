use std::net::Ipv4Addr;

use crate::Result;

pub(crate) fn is_ethernet_interface(name: &str) -> bool {
    name.strip_prefix("en")
        .is_some_and(|index| !index.is_empty() && index.bytes().all(|b| b.is_ascii_digit()))
        && name.len() < 16
}

#[cfg(target_os = "macos")]
pub(crate) fn first_hop_interface(address: Ipv4Addr) -> Result<Option<String>> {
    if cch_gateway::is_reserved_ipv4(address) {
        return Ok(None);
    }
    let node = route_to(&address.to_string()).ok_or(crate::Error::FirstHopBinding)?;
    // Clash-style Fake-IP routes can catch even a literal, public node address.
    select_interface(&node, || route_to("default"))
}

#[cfg(not(target_os = "macos"))]
pub(crate) fn first_hop_interface(_: Ipv4Addr) -> Result<Option<String>> {
    Ok(None)
}

#[cfg(any(test, target_os = "macos"))]
fn select_interface(
    node: &Route,
    default_route: impl FnOnce() -> Option<Route>,
) -> Result<Option<String>> {
    if !is_fake_ip_tun(node) {
        return Ok(None);
    }
    let default = default_route()
        .filter(|route| is_ethernet_interface(&route.interface))
        .ok_or(crate::Error::FirstHopBinding)?;
    Ok(Some(default.interface))
}

#[cfg(any(test, target_os = "macos"))]
struct Route {
    gateway: Option<Ipv4Addr>,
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
        gateway: field("gateway").and_then(|gateway| gateway.parse().ok()),
        interface: field("interface")?.to_owned(),
    })
}

#[cfg(any(test, target_os = "macos"))]
fn is_fake_ip_tun(route: &Route) -> bool {
    route
        .interface
        .strip_prefix("utun")
        .is_some_and(|index| !index.is_empty() && index.bytes().all(|b| b.is_ascii_digit()))
        && route
            .gateway
            .is_some_and(|ip| matches!(ip.octets(), [198, 18 | 19, _, _]))
}

#[cfg(target_os = "macos")]
fn route_to(target: &str) -> Option<Route> {
    use std::process::Command;

    let output = Command::new("/sbin/route")
        .args(["-n", "get", "-inet", target])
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
        ] {
            let route = parse_route(&format!(
                "    gateway: {gateway}\n  interface: {interface}\n"
            ))
            .unwrap();
            assert_eq!(is_fake_ip_tun(&route), expected);
        }
        assert!(is_ethernet_interface("en1"));
        assert!(!is_ethernet_interface("utun11"));
        assert!(!is_ethernet_interface("en"));
    }

    #[test]
    fn fake_ip_tun_requires_a_physical_default_route() {
        let fake = parse_route("gateway: 198.18.0.1\ninterface: utun3").unwrap();
        let vpn = || parse_route("gateway: link#36\ninterface: utun6");
        let ethernet = || parse_route("gateway: 192.168.1.1\ninterface: en7");
        assert!(matches!(
            select_interface(&fake, || None),
            Err(crate::Error::FirstHopBinding)
        ));
        assert!(matches!(
            select_interface(&fake, vpn),
            Err(crate::Error::FirstHopBinding)
        ));
        assert_eq!(
            select_interface(&fake, ethernet).unwrap().as_deref(),
            Some("en7")
        );
        assert!(
            select_interface(&ethernet().unwrap(), || panic!("ordinary route"))
                .unwrap()
                .is_none()
        );
    }
}
