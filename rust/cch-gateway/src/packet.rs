// Adapted and modified for cchouse S1 from Claude Manager cm-netstack. See MODIFICATIONS.md.
//! Builders for the frames the gateway originates itself (everything except TCP).

use std::net::{Ipv4Addr, SocketAddrV4};

use bytes::BytesMut;
use smoltcp::phy::ChecksumCapabilities;
use smoltcp::wire::{
    ArpOperation, ArpPacket, ArpRepr, EthernetAddress, EthernetFrame, EthernetProtocol,
    EthernetRepr, Icmpv4DstUnreachable, Icmpv4Message, Icmpv4Packet, Icmpv4Repr, IpProtocol,
    Ipv4Packet, Ipv4Repr, UDP_HEADER_LEN, UdpPacket, UdpRepr,
};

use crate::link::Frame;

const HOP_LIMIT: u8 = 64;
/// ICMP error header: type, code, checksum and four unused bytes.
const ICMP_ERROR_HEADER_LEN: usize = 8;
/// Bytes of the offending datagram's payload quoted in an ICMP error (RFC 792).
const ICMP_QUOTED_PAYLOAD: usize = 8;

/// Ethernet addressing of an outgoing frame.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct L2 {
    pub(crate) src: EthernetAddress,
    pub(crate) dst: EthernetAddress,
}

/// The part of an IPv4 packet an ICMP error quotes: its header plus 8 payload bytes.
pub(crate) fn icmp_quote(ip_packet: &[u8], header_len: usize) -> &[u8] {
    &ip_packet[..ip_packet.len().min(header_len + ICMP_QUOTED_PAYLOAD)]
}

pub(crate) fn ipv4(l2: L2, repr: Ipv4Repr, fill_payload: impl FnOnce(&mut [u8])) -> Frame {
    let ip_len = repr.buffer_len() + repr.payload_len;
    let mut buffer = BytesMut::zeroed(EthernetFrame::<&[u8]>::buffer_len(ip_len));
    let mut frame = EthernetFrame::new_unchecked(&mut buffer[..]);
    EthernetRepr {
        src_addr: l2.src,
        dst_addr: l2.dst,
        ethertype: EthernetProtocol::Ipv4,
    }
    .emit(&mut frame);
    let mut packet = Ipv4Packet::new_unchecked(frame.payload_mut());
    repr.emit(&mut packet, &ChecksumCapabilities::default());
    fill_payload(packet.payload_mut());
    buffer.freeze()
}

pub(crate) fn udp(l2: L2, src: SocketAddrV4, dst: SocketAddrV4, payload: &[u8]) -> Frame {
    let repr = Ipv4Repr {
        src_addr: *src.ip(),
        dst_addr: *dst.ip(),
        next_header: IpProtocol::Udp,
        payload_len: UDP_HEADER_LEN + payload.len(),
        hop_limit: HOP_LIMIT,
    };
    ipv4(l2, repr, |buffer| {
        let mut packet = UdpPacket::new_unchecked(buffer);
        UdpRepr {
            src_port: src.port(),
            dst_port: dst.port(),
        }
        .emit(
            &mut packet,
            &(*src.ip()).into(),
            &(*dst.ip()).into(),
            payload.len(),
            |out| out.copy_from_slice(payload),
            &ChecksumCapabilities::default(),
        );
    })
}

/// Destination-unreachable error quoting the offending packet verbatim.
pub(crate) fn icmp_unreachable(
    l2: L2,
    src: Ipv4Addr,
    dst: Ipv4Addr,
    code: Icmpv4DstUnreachable,
    quoted: &[u8],
) -> Frame {
    let repr = Ipv4Repr {
        src_addr: src,
        dst_addr: dst,
        next_header: IpProtocol::Icmp,
        payload_len: ICMP_ERROR_HEADER_LEN + quoted.len(),
        hop_limit: HOP_LIMIT,
    };
    ipv4(l2, repr, |buffer| {
        let mut packet = Icmpv4Packet::new_unchecked(buffer);
        packet.set_msg_type(Icmpv4Message::DstUnreachable);
        packet.set_msg_code(code.into());
        packet.data_mut().copy_from_slice(quoted);
        packet.fill_checksum();
    })
}

pub(crate) fn icmp_echo_reply(
    l2: L2,
    src: Ipv4Addr,
    dst: Ipv4Addr,
    ident: u16,
    seq_no: u16,
    data: &[u8],
) -> Frame {
    let icmp = Icmpv4Repr::EchoReply {
        ident,
        seq_no,
        data,
    };
    let repr = Ipv4Repr {
        src_addr: src,
        dst_addr: dst,
        next_header: IpProtocol::Icmp,
        payload_len: icmp.buffer_len(),
        hop_limit: HOP_LIMIT,
    };
    ipv4(l2, repr, |buffer| {
        icmp.emit(
            &mut Icmpv4Packet::new_unchecked(buffer),
            &ChecksumCapabilities::default(),
        );
    })
}

/// Answers "who has `answered_ip`" with the gateway's own MAC address.
pub(crate) fn arp_reply(
    gw_mac: EthernetAddress,
    answered_ip: Ipv4Addr,
    requester_mac: EthernetAddress,
    requester_ip: Ipv4Addr,
) -> Frame {
    let arp = ArpRepr::EthernetIpv4 {
        operation: ArpOperation::Reply,
        source_hardware_addr: gw_mac,
        source_protocol_addr: answered_ip,
        target_hardware_addr: requester_mac,
        target_protocol_addr: requester_ip,
    };
    let mut buffer = BytesMut::zeroed(EthernetFrame::<&[u8]>::buffer_len(arp.buffer_len()));
    let mut frame = EthernetFrame::new_unchecked(&mut buffer[..]);
    EthernetRepr {
        src_addr: gw_mac,
        dst_addr: requester_mac,
        ethertype: EthernetProtocol::Arp,
    }
    .emit(&mut frame);
    arp.emit(&mut ArpPacket::new_unchecked(frame.payload_mut()));
    buffer.freeze()
}

#[cfg(test)]
mod tests {
    use smoltcp::phy::ChecksumCapabilities;

    use super::*;

    const GW_MAC: EthernetAddress = EthernetAddress([2, 0, 0, 0, 0, 1]);
    const GUEST_MAC: EthernetAddress = EthernetAddress([2, 0, 0, 0, 0, 2]);
    const GW: Ipv4Addr = Ipv4Addr::new(10, 98, 0, 1);
    const GUEST: Ipv4Addr = Ipv4Addr::new(10, 98, 0, 2);

    fn l2() -> L2 {
        L2 {
            src: GW_MAC,
            dst: GUEST_MAC,
        }
    }

    fn ip_of(frame: &[u8]) -> Ipv4Packet<&[u8]> {
        let ethernet = EthernetFrame::new_checked(frame).expect("ethernet");
        assert_eq!(ethernet.ethertype(), EthernetProtocol::Ipv4);
        let packet = Ipv4Packet::new_checked(&frame[14..]).expect("ipv4");
        assert!(packet.verify_checksum());
        packet
    }

    #[test]
    fn udp_frames_have_valid_checksums() {
        let src = SocketAddrV4::new(GW, 53);
        let dst = SocketAddrV4::new(GUEST, 40000);
        let frame = udp(l2(), src, dst, b"payload");
        let ip = ip_of(&frame);
        let datagram = UdpPacket::new_checked(ip.payload()).expect("udp");
        assert!(datagram.verify_checksum(&GW.into(), &GUEST.into()));
        assert_eq!(datagram.payload(), b"payload");
        assert_eq!((datagram.src_port(), datagram.dst_port()), (53, 40000));
    }

    #[test]
    fn unreachable_quotes_the_original_bytes_verbatim() {
        let original: Vec<u8> = (0..28).collect();
        let frame = icmp_unreachable(
            l2(),
            GW,
            GUEST,
            Icmpv4DstUnreachable::PortUnreachable,
            &original,
        );
        let ip = ip_of(&frame);
        let icmp = Icmpv4Packet::new_checked(ip.payload()).expect("icmp");
        assert!(icmp.verify_checksum());
        assert_eq!(icmp.msg_type(), Icmpv4Message::DstUnreachable);
        assert_eq!(icmp.msg_code(), 3);
        assert_eq!(icmp.data(), original.as_slice());
    }

    #[test]
    fn echo_reply_mirrors_identifiers_and_data() {
        let frame = icmp_echo_reply(l2(), GW, GUEST, 7, 9, b"ping");
        let ip = ip_of(&frame);
        let icmp = Icmpv4Packet::new_checked(ip.payload()).expect("icmp");
        let repr = Icmpv4Repr::parse(&icmp, &ChecksumCapabilities::default()).expect("valid");
        assert_eq!(
            repr,
            Icmpv4Repr::EchoReply {
                ident: 7,
                seq_no: 9,
                data: b"ping"
            }
        );
    }

    #[test]
    fn arp_reply_answers_with_the_gateway_mac() {
        let frame = arp_reply(GW_MAC, GW, GUEST_MAC, GUEST);
        let ethernet = EthernetFrame::new_checked(&frame[..]).expect("ethernet");
        assert_eq!(ethernet.dst_addr(), GUEST_MAC);
        let repr = ArpRepr::parse(&ArpPacket::new_checked(ethernet.payload()).expect("arp"))
            .expect("valid");
        assert_eq!(
            repr,
            ArpRepr::EthernetIpv4 {
                operation: ArpOperation::Reply,
                source_hardware_addr: GW_MAC,
                source_protocol_addr: GW,
                target_hardware_addr: GUEST_MAC,
                target_protocol_addr: GUEST,
            }
        );
    }

    #[test]
    fn quote_is_header_plus_eight_bytes() {
        let packet = [0u8; 100];
        assert_eq!(icmp_quote(&packet, 20).len(), 28);
        assert_eq!(icmp_quote(&packet, 60).len(), 68);
        assert_eq!(icmp_quote(&packet[..24], 20).len(), 24);
    }
}
