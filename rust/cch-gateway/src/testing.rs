// Adapted and modified for cchouse S1 from Claude Manager cm-netstack. See MODIFICATIONS.md.
//! Frame builders for unit tests, written from the guest's point of view.

use std::net::{Ipv4Addr, SocketAddrV4};

use bytes::BytesMut;
use smoltcp::phy::ChecksumCapabilities;
use smoltcp::wire::{
    ArpOperation, ArpPacket, ArpRepr, EthernetAddress, EthernetFrame, EthernetProtocol,
    EthernetRepr, Icmpv4Packet, Icmpv4Repr, IpProtocol, Ipv4Repr, TcpControl, TcpPacket, TcpRepr,
    TcpSeqNumber,
};

use crate::addressing::Addressing;
use crate::config::LinkSpec;
use crate::link::Frame;
use crate::packet::{self, L2};

pub(crate) const GW_MAC: EthernetAddress = EthernetAddress([2, 0, 0, 0, 0, 1]);
pub(crate) const GUEST_MAC: EthernetAddress = EthernetAddress([2, 0, 0, 0, 0, 2]);
pub(crate) const GW_IP: Ipv4Addr = Ipv4Addr::new(10, 98, 0, 1);
pub(crate) const GUEST_IP: Ipv4Addr = LinkSpec::GUEST_IP;

pub(crate) fn vm_addressing() -> Addressing {
    Addressing::from_spec(&LinkSpec::vm("vm", GW_MAC.0)).expect("valid test spec")
}

pub(crate) fn to_gateway() -> L2 {
    L2 {
        src: GUEST_MAC,
        dst: GW_MAC,
    }
}

pub(crate) fn guest(port: u16) -> SocketAddrV4 {
    SocketAddrV4::new(GUEST_IP, port)
}

pub(crate) fn udp(src: SocketAddrV4, dst: SocketAddrV4, payload: &[u8]) -> Frame {
    packet::udp(to_gateway(), src, dst, payload)
}

pub(crate) fn tcp(src: SocketAddrV4, dst: SocketAddrV4, control: TcpControl, ack: bool) -> Frame {
    tcp_segment(src, dst, control, 1000, ack.then_some(1), &[])
}

pub(crate) fn tcp_segment(
    src: SocketAddrV4,
    dst: SocketAddrV4,
    control: TcpControl,
    seq: i32,
    ack: Option<i32>,
    data: &[u8],
) -> Frame {
    let repr = TcpRepr {
        src_port: src.port(),
        dst_port: dst.port(),
        control,
        seq_number: TcpSeqNumber(seq),
        ack_number: ack.map(TcpSeqNumber),
        window_len: 64240,
        window_scale: None,
        max_seg_size: (control == TcpControl::Syn).then_some(1460),
        sack_permitted: false,
        sack_ranges: [None; 3],
        timestamp: None,
        payload: data,
    };
    let ip = Ipv4Repr {
        src_addr: *src.ip(),
        dst_addr: *dst.ip(),
        next_header: IpProtocol::Tcp,
        payload_len: repr.buffer_len(),
        hop_limit: 64,
    };
    packet::ipv4(to_gateway(), ip, |buffer| {
        repr.emit(
            &mut TcpPacket::new_unchecked(buffer),
            &(*src.ip()).into(),
            &(*dst.ip()).into(),
            &ChecksumCapabilities::default(),
        );
    })
}

pub(crate) fn echo_request(src: Ipv4Addr, dst: Ipv4Addr, data: &[u8]) -> Frame {
    let icmp = Icmpv4Repr::EchoRequest {
        ident: 1,
        seq_no: 2,
        data,
    };
    let ip = Ipv4Repr {
        src_addr: src,
        dst_addr: dst,
        next_header: IpProtocol::Icmp,
        payload_len: icmp.buffer_len(),
        hop_limit: 64,
    };
    packet::ipv4(to_gateway(), ip, |buffer| {
        icmp.emit(
            &mut Icmpv4Packet::new_unchecked(buffer),
            &ChecksumCapabilities::default(),
        );
    })
}

pub(crate) fn raw_ipv4(src: Ipv4Addr, dst: Ipv4Addr, protocol: u8, payload: &[u8]) -> Frame {
    let ip = Ipv4Repr {
        src_addr: src,
        dst_addr: dst,
        next_header: IpProtocol::from(protocol),
        payload_len: payload.len(),
        hop_limit: 64,
    };
    packet::ipv4(to_gateway(), ip, |buffer| buffer.copy_from_slice(payload))
}

pub(crate) fn arp(operation: ArpOperation, sender_ip: Ipv4Addr, target_ip: Ipv4Addr) -> Frame {
    let repr = ArpRepr::EthernetIpv4 {
        operation,
        source_hardware_addr: GUEST_MAC,
        source_protocol_addr: sender_ip,
        target_hardware_addr: EthernetAddress([0; 6]),
        target_protocol_addr: target_ip,
    };
    ethernet(
        EthernetAddress::BROADCAST,
        EthernetProtocol::Arp,
        repr.buffer_len(),
        |buffer| {
            repr.emit(&mut ArpPacket::new_unchecked(buffer));
        },
    )
}

pub(crate) fn ipv6() -> Frame {
    ethernet(GW_MAC, EthernetProtocol::Ipv6, 40, |buffer| {
        buffer[0] = 0x60
    })
}

pub(crate) fn ethernet(
    dst: EthernetAddress,
    ethertype: EthernetProtocol,
    payload_len: usize,
    fill: impl FnOnce(&mut [u8]),
) -> Frame {
    let mut buffer = BytesMut::zeroed(EthernetFrame::<&[u8]>::buffer_len(payload_len));
    let mut frame = EthernetFrame::new_unchecked(&mut buffer[..]);
    EthernetRepr {
        src_addr: GUEST_MAC,
        dst_addr: dst,
        ethertype,
    }
    .emit(&mut frame);
    fill(frame.payload_mut());
    buffer.freeze()
}
