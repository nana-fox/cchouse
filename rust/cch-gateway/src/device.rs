// Adapted and modified for cchouse S1 from Claude Manager cm-netstack. See MODIFICATIONS.md.
//! smoltcp device backed by the link's bounded transmit queue.

use bytes::BytesMut;
use smoltcp::phy::{self, DeviceCapabilities, Medium};
use smoltcp::time::Instant;
use tokio::sync::mpsc::Permit;

use crate::link::{Frame, max_frame_len};
use crate::output::{Output, OutputQueue, enqueue};

/// Receives exactly the frame staged by the runner; transmits only while the queue
/// to the guest has room, so smoltcp defers its egress instead of dropping it.
pub(crate) struct LinkDevice {
    staged: Option<Frame>,
    to_guest: OutputQueue,
    mtu: u16,
    is_exhausted: bool,
    pub(crate) generation: u64,
}

impl LinkDevice {
    pub(crate) fn new(to_guest: OutputQueue, mtu: u16) -> Self {
        Self {
            staged: None,
            to_guest,
            mtu,
            is_exhausted: false,
            generation: 0,
        }
    }

    pub(crate) fn stage(&mut self, frame: Frame) {
        self.staged = Some(frame);
    }

    pub(crate) fn clear_staged(&mut self) {
        self.staged = None;
    }

    /// Queues a frame the gateway built itself; dropped if the queue is full.
    pub(crate) fn send(&self, frame: Frame) {
        enqueue(&self.to_guest, self.generation, frame);
    }

    /// Whether smoltcp found the queue full since the last call.
    pub(crate) fn take_exhausted(&mut self) -> bool {
        std::mem::take(&mut self.is_exhausted)
    }
}

impl phy::Device for LinkDevice {
    type RxToken<'a> = RxToken;
    type TxToken<'a> = TxToken<'a>;

    fn receive(&mut self, _timestamp: Instant) -> Option<(Self::RxToken<'_>, Self::TxToken<'_>)> {
        let frame = self.staged.take()?;
        // A reply that finds the queue full is lost; TCP retransmits.
        let permit = self.to_guest.try_reserve().ok();
        Some((RxToken(frame), TxToken { permit }))
    }

    fn transmit(&mut self, _timestamp: Instant) -> Option<Self::TxToken<'_>> {
        match self.to_guest.try_reserve() {
            Ok(permit) => Some(TxToken {
                permit: Some(permit),
            }),
            Err(_) => {
                self.is_exhausted = true;
                None
            }
        }
    }

    fn capabilities(&self) -> DeviceCapabilities {
        let mut capabilities = DeviceCapabilities::default();
        capabilities.medium = Medium::Ethernet;
        capabilities.max_transmission_unit = max_frame_len(self.mtu);
        capabilities
    }
}

pub(crate) struct RxToken(Frame);

impl phy::RxToken for RxToken {
    fn consume<R, F>(self, f: F) -> R
    where
        F: FnOnce(&[u8]) -> R,
    {
        f(&self.0)
    }
}

pub(crate) struct TxToken<'a> {
    permit: Option<Permit<'a, Output>>,
}

impl phy::TxToken for TxToken<'_> {
    fn consume<R, F>(self, len: usize, f: F) -> R
    where
        F: FnOnce(&mut [u8]) -> R,
    {
        let mut buffer = BytesMut::zeroed(len);
        let result = f(&mut buffer);
        if let Some(permit) = self.permit {
            permit.send(Output::Ordered(buffer.freeze()));
        }
        result
    }
}
