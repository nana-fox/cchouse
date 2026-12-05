// Adapted and modified for cchouse S1 from Claude Manager cm-netstack. See MODIFICATIONS.md.
//! Modified from cm-netstack's runner/link_core.rs and runner/link_core/flows.rs.

use std::{
    collections::{HashMap, hash_map::RandomState},
    hash::BuildHasher,
    net::SocketAddrV4,
    time::Duration,
};

use smoltcp::iface::{Config, Interface, PollResult, SocketSet};
use smoltcp::socket::tcp;
use smoltcp::wire::{EthernetAddress, HardwareAddress, IpCidr, IpListenEndpoint};
use tokio::task::AbortHandle;
use tokio::time::Instant;

use crate::addressing::Addressing;
use crate::classify::TcpSegment;
use crate::device::LinkDevice;
use crate::link::Frame;
use crate::output::OutputQueue;
use crate::packet;

pub(crate) type FlowId = u64;
type FlowKey = (SocketAddrV4, SocketAddrV4);
type SocketHandle = smoltcp::iface::SocketHandle;

pub(crate) struct LinkCore {
    iface: Interface,
    device: LinkDevice,
    active: SocketSet<'static>,
    // Paused SYN-ACK sockets live here so poll_egress never busy-loops on them.
    pending: SocketSet<'static>,
    flows: HashMap<FlowId, Flow>,
    keys: HashMap<FlowKey, FlowId>,
    next_id: FlowId,
    started: Instant,
    addressing: Addressing,
}

struct Flow {
    key: FlowKey,
    handle: SocketHandle,
    pending: bool,
    task: Option<AbortHandle>,
    guest_mac: EthernetAddress,
}

impl LinkCore {
    pub(crate) fn new(addressing: &Addressing, queue: OutputQueue) -> Self {
        let started = Instant::now();
        let mut device = LinkDevice::new(queue, addressing.mtu);
        let mut config = Config::new(HardwareAddress::Ethernet(addressing.gw_mac));
        config.random_seed = RandomState::new().hash_one(started);
        let mut iface = Interface::new(config, &mut device, smoltcp::time::Instant::ZERO);
        iface.update_ip_addrs(|addrs| {
            addrs
                .push(IpCidr::new(addressing.gw_ip.into(), addressing.prefix))
                .expect("one link address");
        });
        iface.set_any_ip(true);
        iface
            .routes_mut()
            .add_default_ipv4_route(addressing.gw_ip)
            .expect("one default route");
        Self {
            iface,
            device,
            active: SocketSet::new(Vec::new()),
            pending: SocketSet::new(Vec::new()),
            flows: HashMap::new(),
            keys: HashMap::new(),
            next_id: 0,
            started,
            addressing: addressing.clone(),
        }
    }

    fn now(&self) -> smoltcp::time::Instant {
        let elapsed = self.started.elapsed().as_micros();
        smoltcp::time::Instant::from_micros(i64::try_from(elapsed).unwrap_or(i64::MAX))
    }

    pub(crate) fn ingress(&mut self, frame: Frame) {
        self.ingress_into(frame, false);
    }

    fn ingress_into(&mut self, frame: Frame, pending: bool) {
        let now = self.now();
        self.device.stage(frame);
        let sockets = if pending {
            &mut self.pending
        } else {
            &mut self.active
        };
        self.iface
            .poll_ingress_single(now, &mut self.device, sockets);
        self.device.clear_staged();
    }

    pub(crate) fn existing(&mut self, segment: &TcpSegment<'_>, frame: &Frame) -> bool {
        let key = (segment.src, segment.dst);
        let Some(&id) = self.keys.get(&key) else {
            return false;
        };
        let flow = &self.flows[&id];
        if flow.pending
            || (segment.rst
                && self.active.get::<tcp::Socket>(flow.handle).state() == tcp::State::SynReceived)
        {
            if segment.rst {
                self.remove(id);
            }
            return true;
        }
        let socket = self.active.get::<tcp::Socket>(flow.handle);
        if segment.is_initial_syn()
            && matches!(socket.state(), tcp::State::TimeWait | tcp::State::Closed)
        {
            // Finish a queued reset before allowing this tuple to be reused.
            if socket.state() == tcp::State::Closed && socket.remote_endpoint().is_some() {
                return true;
            }
            self.remove(id);
            return false;
        }
        self.ingress(frame.clone());
        true
    }

    pub(crate) fn open(
        &mut self,
        frame: Frame,
        segment: &TcpSegment<'_>,
        pending: bool,
    ) -> Option<FlowId> {
        let mut socket = tcp::Socket::new(
            tcp::SocketBuffer::new(vec![0; 64 * 1024]),
            tcp::SocketBuffer::new(vec![0; 64 * 1024]),
        );
        socket.set_nagle_enabled(false);
        socket.set_timeout(Some(Duration::from_secs(120).into()));
        socket.set_keep_alive(Some(Duration::from_secs(60).into()));
        socket.pause_synack(pending);
        socket
            .listen(IpListenEndpoint {
                addr: Some((*segment.dst.ip()).into()),
                port: segment.dst.port(),
            })
            .ok()?;
        let sockets = if pending {
            &mut self.pending
        } else {
            &mut self.active
        };
        let handle = sockets.add(socket);
        self.ingress_into(frame, pending);
        let sockets = if pending {
            &mut self.pending
        } else {
            &mut self.active
        };
        if sockets.get::<tcp::Socket>(handle).state() != tcp::State::SynReceived {
            sockets.remove(handle);
            return None;
        }
        self.next_id += 1;
        let id = self.next_id;
        let key = (segment.src, segment.dst);
        self.keys.insert(key, id);
        self.flows.insert(
            id,
            Flow {
                key,
                handle,
                pending,
                task: None,
                guest_mac: segment.guest_mac,
            },
        );
        Some(id)
    }

    pub(crate) fn set_task(&mut self, id: FlowId, task: AbortHandle) {
        self.flows.get_mut(&id).expect("new flow").task = Some(task);
    }

    pub(crate) fn activate(&mut self, id: FlowId) -> bool {
        let Some(flow) = self.flows.get_mut(&id) else {
            return false;
        };
        if !flow.pending {
            return false;
        }
        flow.handle = self.active.add(self.pending.remove(flow.handle));
        flow.pending = false;
        self.active
            .get_mut::<tcp::Socket>(flow.handle)
            .pause_synack(false);
        true
    }

    pub(crate) fn guest_socket(&mut self, id: FlowId) -> Option<&mut tcp::Socket<'static>> {
        let flow = self.flows.get(&id)?;
        (!flow.pending).then(|| self.active.get_mut(flow.handle))
    }

    pub(crate) fn finished(&mut self, id: FlowId) {
        let Some(flow) = self.flows.get_mut(&id) else {
            return;
        };
        flow.task.take();
        if flow.pending {
            abort_socket(flow, &mut self.pending, &mut self.active);
            return;
        }
        let socket = self.active.get_mut::<tcp::Socket>(flow.handle);
        if socket.may_recv()
            || socket.may_send()
            || matches!(socket.state(), tcp::State::SynReceived | tcp::State::Listen)
        {
            socket.abort();
        }
    }

    pub(crate) fn revoke(&mut self, generation: u64) {
        self.device.generation = generation;
        // A quiet guest's ARP entry may expire while TCP is still established.
        // Reinstall the MAC we saw on the validated SYN so a reset needs no ARP round trip.
        let neighbors: std::collections::HashSet<_> = self
            .flows
            .values()
            .map(|flow| (*flow.key.0.ip(), flow.guest_mac))
            .collect();
        for (ip, mac) in neighbors {
            self.ingress(packet::arp_reply(
                mac,
                ip,
                self.addressing.gw_mac,
                self.addressing.gw_ip,
            ));
        }
        for flow in self.flows.values_mut() {
            flow.task.take();
            abort_socket(flow, &mut self.pending, &mut self.active);
        }
    }

    pub(crate) fn send(&self, frame: Frame) {
        self.device.send(frame);
    }

    pub(crate) fn egress(&mut self) -> (bool, Duration) {
        let now = self.now();
        for _ in 0..64 {
            if self
                .iface
                .poll_egress(now, &mut self.device, &mut self.active)
                == PollResult::None
            {
                break;
            }
        }
        let blocked = self.device.take_exhausted();
        let delay = self
            .iface
            .poll_delay(now, &self.active)
            .map_or(Duration::from_millis(100), |d| {
                Duration::from_micros(d.total_micros()).max(Duration::from_millis(1))
            });
        (blocked, delay)
    }

    pub(crate) fn reap(&mut self) {
        let closed: Vec<_> = self
            .flows
            .iter()
            .filter_map(|(&id, flow)| {
                if flow.pending || flow.task.is_some() {
                    return None;
                }
                let socket = self.active.get::<tcp::Socket>(flow.handle);
                // A finished TIME-WAIT flow no longer needs a slot. Keep CLOSED
                // sockets with a remote endpoint until their queued reset is sent.
                (socket.state() == tcp::State::TimeWait
                    || (socket.state() == tcp::State::Closed && socket.remote_endpoint().is_none()))
                .then_some(id)
            })
            .collect();
        for id in closed {
            self.remove(id);
        }
    }

    pub(crate) fn len(&self) -> usize {
        self.flows.len()
    }

    fn remove(&mut self, id: FlowId) {
        let flow = self.flows.remove(&id).expect("existing flow");
        self.keys.remove(&flow.key);
        if let Some(task) = flow.task {
            task.abort();
        }
        if flow.pending {
            self.pending.remove(flow.handle);
        } else {
            self.active.remove(flow.handle);
        }
    }
}

fn abort_socket(
    flow: &mut Flow,
    pending: &mut SocketSet<'static>,
    active: &mut SocketSet<'static>,
) {
    if flow.pending {
        flow.handle = active.add(pending.remove(flow.handle));
        flow.pending = false;
    }
    active.get_mut::<tcp::Socket>(flow.handle).abort();
}
