// Adapted and modified for cchouse S1 from Claude Manager cm-netstack. See MODIFICATIONS.md.
use std::net::{Ipv4Addr, SocketAddrV4};

use bytes::BytesMut;
use smoltcp::wire::{ArpOperation, EthernetAddress, EthernetProtocol, Ipv4Packet, TcpControl};

use super::*;
use crate::config::LinkSpec;
use crate::packet;
use crate::testing::*;

fn remote(port: u16) -> SocketAddrV4 {
    SocketAddrV4::new(Ipv4Addr::new(93, 184, 216, 34), port)
}

fn gateway(port: u16) -> SocketAddrV4 {
    SocketAddrV4::new(GW_IP, port)
}

const DNS_IP: Ipv4Addr = Ipv4Addr::new(10, 98, 0, 3);

/// The VM link with one more address the gateway answers for.
fn with_dns_address() -> Addressing {
    let mut spec = LinkSpec::vm("vm", GW_MAC.0);
    spec.extra_ips.push(DNS_IP);
    Addressing::from_spec(&spec).expect("valid spec")
}

fn udp_service(frame: &[u8], addressing: &Addressing) -> Option<UdpService> {
    match classify(frame, addressing) {
        Verdict::Udp(udp) => Some(udp.service),
        _ => None,
    }
}

/// Rewrites IPv4 header fields of a built frame and fixes the checksum.
fn patch_ipv4(frame: &[u8], patch: impl FnOnce(&mut Ipv4Packet<&mut [u8]>)) -> Vec<u8> {
    let mut bytes = BytesMut::from(frame);
    let mut packet = Ipv4Packet::new_unchecked(&mut bytes[14..]);
    patch(&mut packet);
    packet.fill_checksum();
    bytes.to_vec()
}

#[test]
fn drops_ipv6_and_unknown_ethertypes() {
    let addressing = vm_addressing();
    assert_eq!(
        classify(&ipv6(), &addressing),
        Verdict::Drop(DropKind::Ipv6)
    );
    let unknown = ethernet(GW_MAC, EthernetProtocol::Unknown(0x88cc), 46, |_| {});
    assert_eq!(
        classify(&unknown, &addressing),
        Verdict::Drop(DropKind::Other)
    );
}

#[test]
fn ignores_frames_for_other_hosts() {
    let mut frame = BytesMut::from(&udp(guest(5000), remote(53), b"q")[..]);
    frame[..6].copy_from_slice(&[2, 9, 9, 9, 9, 9]);
    assert_eq!(
        classify(&frame, &vm_addressing()),
        Verdict::Drop(DropKind::Other)
    );
}

#[test]
fn answers_arp_only_for_local_addresses() {
    let vm = vm_addressing();
    assert_eq!(
        classify(&arp(ArpOperation::Request, GUEST_IP, GW_IP), &vm),
        Verdict::ArpRequest {
            sender_mac: GUEST_MAC,
            sender_ip: GUEST_IP,
            target_ip: GW_IP,
        }
    );
    let elsewhere = Ipv4Addr::new(10, 98, 0, 7);
    assert_eq!(
        classify(&arp(ArpOperation::Request, GUEST_IP, elsewhere), &vm),
        Verdict::Drop(DropKind::Other)
    );

    assert!(matches!(
        classify(&arp(ArpOperation::Request, GUEST_IP, DNS_IP), &with_dns_address()),
        Verdict::ArpRequest { target_ip, .. } if target_ip == DNS_IP
    ));
}

#[test]
fn never_answers_duplicate_address_detection() {
    let vm = vm_addressing();
    let probe = arp(ArpOperation::Request, Ipv4Addr::UNSPECIFIED, GUEST_IP);
    assert_eq!(classify(&probe, &vm), Verdict::Drop(DropKind::Other));
    let probe_for_gateway = arp(ArpOperation::Request, Ipv4Addr::UNSPECIFIED, GW_IP);
    assert_eq!(
        classify(&probe_for_gateway, &vm),
        Verdict::Drop(DropKind::Other)
    );
    let announcement = arp(ArpOperation::Request, GUEST_IP, GUEST_IP);
    assert_eq!(classify(&announcement, &vm), Verdict::Drop(DropKind::Other));
}

#[test]
fn passes_arp_replies_to_the_stack() {
    let reply = arp(ArpOperation::Reply, GUEST_IP, GW_IP);
    assert_eq!(classify(&reply, &vm_addressing()), Verdict::ArpReply);
}

#[test]
fn drops_fragments_and_bad_headers() {
    let addressing = vm_addressing();
    let frame = udp(guest(5000), remote(9999), b"payload");
    let more_fragments = patch_ipv4(&frame, |p| p.set_more_frags(true));
    assert_eq!(
        classify(&more_fragments, &addressing),
        Verdict::Drop(DropKind::Other)
    );
    let later_fragment = patch_ipv4(&frame, |p| p.set_frag_offset(8));
    assert_eq!(
        classify(&later_fragment, &addressing),
        Verdict::Drop(DropKind::Other)
    );

    let mut bad_checksum = frame.to_vec();
    bad_checksum[14 + 10] ^= 0xff;
    assert_eq!(
        classify(&bad_checksum, &addressing),
        Verdict::Drop(DropKind::Other)
    );

    let spoofed = patch_ipv4(&frame, |p| p.set_src_addr(Ipv4Addr::new(10, 98, 1, 2)));
    assert_eq!(
        classify(&spoofed, &addressing),
        Verdict::Drop(DropKind::Other)
    );
}

#[test]
fn routes_udp_by_destination() {
    let vm = vm_addressing();
    let cases = [
        (gateway(53), UdpService::Dns),
        (remote(53), UdpService::Dns),
        (
            SocketAddrV4::new(Ipv4Addr::new(192, 168, 1, 1), 53),
            UdpService::Unreachable,
        ),
        (gateway(123), UdpService::Unreachable),
        (remote(123), UdpService::Unreachable),
        (gateway(67), UdpService::Unreachable),
        (remote(443), UdpService::Unreachable),
    ];
    for (dst, service) in cases {
        assert_eq!(
            udp_service(&udp(guest(40000), dst, b"x"), &vm),
            Some(service),
            "{dst}"
        );
    }

    let local_dns = SocketAddrV4::new(DNS_IP, 53);
    assert_eq!(
        udp_service(&udp(guest(40000), local_dns, b"x"), &with_dns_address()),
        Some(UdpService::Dns)
    );
}

#[test]
fn serves_nothing_on_broadcast() {
    let discover = packet::udp(
        packet::L2 {
            src: GUEST_MAC,
            dst: EthernetAddress::BROADCAST,
        },
        SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, 68),
        SocketAddrV4::new(Ipv4Addr::BROADCAST, 67),
        b"dhcp",
    );
    assert_eq!(
        udp_service(&discover, &vm_addressing()),
        Some(UdpService::Ignored)
    );

    let subnet_broadcast = SocketAddrV4::new(Ipv4Addr::new(10, 98, 0, 255), 137);
    let netbios = udp(guest(137), subnet_broadcast, b"x");
    assert_eq!(
        udp_service(&netbios, &vm_addressing()),
        Some(UdpService::Ignored)
    );

    let mdns = udp(
        guest(5353),
        SocketAddrV4::new(Ipv4Addr::new(224, 0, 0, 251), 5353),
        b"x",
    );
    assert_eq!(
        udp_service(&mdns, &vm_addressing()),
        Some(UdpService::Ignored)
    );

    let multicast_tcp = tcp(
        guest(1),
        SocketAddrV4::new(Ipv4Addr::new(224, 0, 0, 1), 80),
        TcpControl::Syn,
        false,
    );
    assert_eq!(
        classify(&multicast_tcp, &vm_addressing()),
        Verdict::Drop(DropKind::Other)
    );
}

#[test]
fn echo_requests_say_whether_the_gateway_answers_them() {
    let vm = vm_addressing();
    let local = echo_request(GUEST_IP, GW_IP, b"ping");
    assert!(matches!(
        classify(&local, &vm),
        Verdict::EchoRequest(Echo {
            dst_is_local: true,
            ident: 1,
            seq_no: 2,
            data: b"ping",
            ..
        })
    ));
    let remote_ping = echo_request(GUEST_IP, Ipv4Addr::new(192, 168, 1, 1), b"ping");
    assert!(matches!(
        classify(&remote_ping, &vm),
        Verdict::EchoRequest(Echo {
            dst_is_local: false,
            ..
        })
    ));
}

#[test]
fn tcp_segments_carry_flags_and_a_quote() {
    let vm = vm_addressing();
    let syn = tcp(guest(40000), remote(443), TcpControl::Syn, false);
    let Verdict::Tcp(segment) = classify(&syn, &vm) else {
        panic!("expected a TCP verdict");
    };
    assert!(segment.is_initial_syn());
    assert!(!segment.dst_is_local);
    assert_eq!(segment.quote.len(), 28);
    assert_eq!(segment.quote, &syn[14..42]);

    let syn_ack = tcp(guest(40000), remote(443), TcpControl::Syn, true);
    let Verdict::Tcp(segment) = classify(&syn_ack, &vm) else {
        panic!("expected a TCP verdict");
    };
    assert!(!segment.is_initial_syn());

    let dns_tcp = tcp(guest(40001), gateway(53), TcpControl::Syn, false);
    assert!(matches!(
        classify(&dns_tcp, &vm),
        Verdict::Tcp(TcpSegment {
            dst_is_local: true,
            ..
        })
    ));
}

#[test]
fn other_protocols_get_protocol_unreachable() {
    let gre = raw_ipv4(GUEST_IP, Ipv4Addr::new(1, 1, 1, 1), 47, &[0u8; 12]);
    assert!(matches!(
        classify(&gre, &vm_addressing()),
        Verdict::ProtocolUnreachable(Unreachable { protocol: 47, .. })
    ));
}

#[test]
fn ignores_ethernet_padding() {
    let frame = udp(guest(5000), remote(53), b"q");
    let mut padded = frame.to_vec();
    padded.resize(frame.len() + 20, 0);
    let Verdict::Udp(udp) = classify(&padded, &vm_addressing()) else {
        panic!("expected a UDP verdict");
    };
    assert_eq!(udp.payload, b"q");
}

mod fuzz {
    use proptest::prelude::*;

    use super::*;

    proptest! {
        #[test]
        fn arbitrary_bytes_never_panic(bytes in proptest::collection::vec(any::<u8>(), 0..200)) {
            let _ = classify(&bytes, &vm_addressing());
        }

        #[test]
        fn corrupted_valid_frames_never_panic(index in 0usize..60, value in any::<u8>()) {
            let mut frame = tcp(guest(40000), remote(443), TcpControl::Syn, false).to_vec();
            let index = index % frame.len();
            frame[index] = value;
            let _ = classify(&frame, &vm_addressing());
        }
    }
}
