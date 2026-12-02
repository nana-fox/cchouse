// Adapted and modified for cchouse S1 from Claude Manager cm-netstack. See MODIFICATIONS.md.
//! First look at every guest frame, before smoltcp sees anything.
//!
//! smoltcp runs with `any_ip`, which makes it answer ARP for every address (breaking
//! duplicate address detection), so ARP, ICMP and UDP are handled here and only TCP
//! and ARP replies reach smoltcp.

use std::net::{Ipv4Addr, SocketAddrV4};

use smoltcp::wire::{
    ArpOperation, ArpPacket, ArpRepr, EthernetAddress, EthernetFrame, EthernetProtocol,
    Icmpv4Message, Icmpv4Packet, IpProtocol, Ipv4Packet, TcpPacket, UdpPacket,
};

use crate::addressing::Addressing;
use crate::link::ETHERNET_HEADER_LEN;
use crate::packet::icmp_quote;

const DNS_PORT: u16 = 53;

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Verdict<'a> {
    Drop(DropKind),
    /// Someone asks for one of our addresses; answer with the gateway MAC.
    ArpRequest {
        sender_mac: EthernetAddress,
        sender_ip: Ipv4Addr,
        target_ip: Ipv4Addr,
    },
    /// Fills smoltcp's neighbour cache.
    ArpReply,
    Udp(Udp<'a>),
    EchoRequest(Echo<'a>),
    Tcp(TcpSegment<'a>),
    ProtocolUnreachable(Unreachable<'a>),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum DropKind {
    Ipv6,
    /// Malformed, fragmented, misaddressed, unsupported, or deliberately ignored.
    Other,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum UdpService {
    Dns,
    /// Unicast to anything else: answer with ICMP port unreachable.
    Unreachable,
    /// Broadcast or multicast we do not serve: drop without a reply.
    Ignored,
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Udp<'a> {
    pub(crate) service: UdpService,
    pub(crate) src: SocketAddrV4,
    pub(crate) dst: SocketAddrV4,
    pub(crate) guest_mac: EthernetAddress,
    pub(crate) payload: &'a [u8],
    pub(crate) quote: &'a [u8],
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Echo<'a> {
    pub(crate) src: Ipv4Addr,
    pub(crate) dst: Ipv4Addr,
    pub(crate) guest_mac: EthernetAddress,
    /// The gateway answers itself; any other destination needs LAN access.
    pub(crate) dst_is_local: bool,
    pub(crate) ident: u16,
    pub(crate) seq_no: u16,
    pub(crate) data: &'a [u8],
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct TcpSegment<'a> {
    pub(crate) src: SocketAddrV4,
    pub(crate) dst: SocketAddrV4,
    pub(crate) guest_mac: EthernetAddress,
    pub(crate) syn: bool,
    pub(crate) ack: bool,
    pub(crate) rst: bool,
    pub(crate) dst_is_local: bool,
    /// IP header plus the first 8 TCP bytes, for ICMP errors.
    pub(crate) quote: &'a [u8],
}

impl TcpSegment<'_> {
    /// A connection request: SYN without ACK or RST.
    pub(crate) fn is_initial_syn(&self) -> bool {
        self.syn && !self.ack && !self.rst
    }
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Unreachable<'a> {
    pub(crate) src: Ipv4Addr,
    pub(crate) dst: Ipv4Addr,
    pub(crate) guest_mac: EthernetAddress,
    pub(crate) protocol: u8,
    pub(crate) quote: &'a [u8],
}

pub(crate) fn classify<'a>(frame: &'a [u8], addressing: &Addressing) -> Verdict<'a> {
    let Ok(ethernet) = EthernetFrame::new_checked(frame) else {
        return Verdict::Drop(DropKind::Other);
    };
    let dst_mac = ethernet.dst_addr();
    let src_mac = ethernet.src_addr();
    if !src_mac.is_unicast()
        || !(dst_mac == addressing.gw_mac || dst_mac.is_broadcast() || dst_mac.is_multicast())
    {
        return Verdict::Drop(DropKind::Other);
    }
    let payload = &frame[ETHERNET_HEADER_LEN..];
    match ethernet.ethertype() {
        EthernetProtocol::Arp => classify_arp(payload, addressing),
        EthernetProtocol::Ipv4 => classify_ipv4(payload, src_mac, addressing),
        EthernetProtocol::Ipv6 => Verdict::Drop(DropKind::Ipv6),
        _ => Verdict::Drop(DropKind::Other),
    }
}

fn classify_arp<'a>(payload: &[u8], addressing: &Addressing) -> Verdict<'a> {
    let repr = ArpPacket::new_checked(payload).and_then(|packet| ArpRepr::parse(&packet));
    let Ok(ArpRepr::EthernetIpv4 {
        operation,
        source_hardware_addr,
        source_protocol_addr,
        target_protocol_addr,
        ..
    }) = repr
    else {
        return Verdict::Drop(DropKind::Other);
    };
    // Probes (sender 0.0.0.0) and announcements fail the source check and are ignored.
    if !source_hardware_addr.is_unicast() || !addressing.is_guest_source(source_protocol_addr) {
        return Verdict::Drop(DropKind::Other);
    }
    match operation {
        ArpOperation::Request if addressing.is_local(target_protocol_addr) => Verdict::ArpRequest {
            sender_mac: source_hardware_addr,
            sender_ip: source_protocol_addr,
            target_ip: target_protocol_addr,
        },
        ArpOperation::Reply => Verdict::ArpReply,
        _ => Verdict::Drop(DropKind::Other),
    }
}

fn classify_ipv4<'a>(
    bytes: &'a [u8],
    guest_mac: EthernetAddress,
    addressing: &Addressing,
) -> Verdict<'a> {
    let Ok(packet) = Ipv4Packet::new_checked(bytes) else {
        return Verdict::Drop(DropKind::Other);
    };
    if packet.version() != 4 || !packet.verify_checksum() {
        return Verdict::Drop(DropKind::Other);
    }
    if packet.more_frags() || packet.frag_offset() != 0 {
        return Verdict::Drop(DropKind::Other);
    }
    let header_len = usize::from(packet.header_len());
    let ip_bytes = &bytes[..usize::from(packet.total_len())];
    let ip = Ip {
        src: packet.src_addr(),
        dst: packet.dst_addr(),
        guest_mac,
        payload: &ip_bytes[header_len..],
        quote: icmp_quote(ip_bytes, header_len),
    };
    let protocol = packet.next_header();

    if addressing.is_broadcast(ip.dst) || ip.dst.is_multicast() {
        return match protocol {
            IpProtocol::Udp => classify_udp(&ip, addressing, true),
            _ => Verdict::Drop(DropKind::Other),
        };
    }
    if !addressing.is_guest_source(ip.src) {
        return Verdict::Drop(DropKind::Other);
    }
    match protocol {
        IpProtocol::Udp => classify_udp(&ip, addressing, false),
        IpProtocol::Icmp => classify_icmp(&ip, addressing),
        IpProtocol::Tcp => classify_tcp(&ip, addressing),
        other => Verdict::ProtocolUnreachable(Unreachable {
            src: ip.src,
            dst: ip.dst,
            guest_mac,
            protocol: other.into(),
            quote: ip.quote,
        }),
    }
}

struct Ip<'a> {
    src: Ipv4Addr,
    dst: Ipv4Addr,
    guest_mac: EthernetAddress,
    payload: &'a [u8],
    quote: &'a [u8],
}

fn classify_udp<'a>(ip: &Ip<'a>, addressing: &Addressing, is_broadcast: bool) -> Verdict<'a> {
    let Ok(datagram) = UdpPacket::new_checked(ip.payload) else {
        return Verdict::Drop(DropKind::Other);
    };
    if !datagram.verify_checksum(&ip.src.into(), &ip.dst.into()) {
        return Verdict::Drop(DropKind::Other);
    }
    let (src_port, dst_port) = (datagram.src_port(), datagram.dst_port());
    let service = if is_broadcast {
        UdpService::Ignored
    } else {
        match dst_port {
            DNS_PORT
                if addressing.is_guest_source(ip.src)
                    && (addressing.is_local(ip.dst) || !crate::policy::is_blocked_ip(ip.dst)) =>
            {
                UdpService::Dns
            }
            _ => UdpService::Unreachable,
        }
    };
    Verdict::Udp(Udp {
        service,
        src: SocketAddrV4::new(ip.src, src_port),
        dst: SocketAddrV4::new(ip.dst, dst_port),
        guest_mac: ip.guest_mac,
        payload: datagram.payload(),
        quote: ip.quote,
    })
}

fn classify_icmp<'a>(ip: &Ip<'a>, addressing: &Addressing) -> Verdict<'a> {
    let Ok(icmp) = Icmpv4Packet::new_checked(ip.payload) else {
        return Verdict::Drop(DropKind::Other);
    };
    if !icmp.verify_checksum() {
        return Verdict::Drop(DropKind::Other);
    }
    if icmp.msg_type() != Icmpv4Message::EchoRequest || icmp.msg_code() != 0 {
        return Verdict::Drop(DropKind::Other);
    }
    Verdict::EchoRequest(Echo {
        src: ip.src,
        dst: ip.dst,
        guest_mac: ip.guest_mac,
        dst_is_local: addressing.is_local(ip.dst),
        ident: icmp.echo_ident(),
        seq_no: icmp.echo_seq_no(),
        data: icmp.data(),
    })
}

fn classify_tcp<'a>(ip: &Ip<'a>, addressing: &Addressing) -> Verdict<'a> {
    let Ok(segment) = TcpPacket::new_checked(ip.payload) else {
        return Verdict::Drop(DropKind::Other);
    };
    if !segment.verify_checksum(&ip.src.into(), &ip.dst.into()) {
        return Verdict::Drop(DropKind::Other);
    }
    Verdict::Tcp(TcpSegment {
        src: SocketAddrV4::new(ip.src, segment.src_port()),
        dst: SocketAddrV4::new(ip.dst, segment.dst_port()),
        guest_mac: ip.guest_mac,
        syn: segment.syn() && !segment.fin() && segment.payload().is_empty(),
        ack: segment.ack(),
        rst: segment.rst(),
        dst_is_local: addressing.is_local(ip.dst),
        quote: ip.quote,
    })
}

#[cfg(test)]
mod tests;
