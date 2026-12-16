use std::{
    ffi::{CStr, c_char, c_int, c_void},
    io,
    net::{Ipv4Addr, SocketAddrV4},
    os::fd::{FromRawFd, IntoRawFd, OwnedFd},
    panic::{AssertUnwindSafe, catch_unwind},
    ptr,
    sync::{
        Arc,
        atomic::{AtomicI32, Ordering},
    },
    thread::{self, JoinHandle},
};

use tokio::sync::{mpsc, oneshot};
use zeroize::Zeroizing;

use crate::{
    config::{LinkSpec, ProxyAuth, ProxyConfig},
    gateway::{self, Change, Command, PauseReason, State},
    health::{CchGatewayHealthStats, HealthStatsStore},
    link::{FrameLink, socket_pair},
    policy::{BLOCKED, CchReservedIpv4Range},
};

const OK: c_int = 0;
const INVALID: c_int = -1;
const IO: c_int = -2;
const FLUSH_FAILED: c_int = -3;

type StateCallback = unsafe extern "C" fn(c_int, *mut c_void);

pub struct CchGateway {
    commands: mpsc::UnboundedSender<Command>,
    pause_reason: Arc<AtomicI32>,
    health_stats: Arc<HealthStatsStore>,
    thread: JoinHandle<io::Result<()>>,
}

impl CchGateway {
    fn command(&self, change: Change) -> c_int {
        let (done, reply) = oneshot::channel();
        if self.commands.send(Command { change, done }).is_err() {
            return IO;
        }
        match reply.blocking_recv() {
            Ok(true) => OK,
            Ok(false) => FLUSH_FAILED,
            Err(_) => IO,
        }
    }
}

fn guard(f: impl FnOnce() -> c_int) -> c_int {
    catch_unwind(AssertUnwindSafe(f)).unwrap_or(IO)
}

#[unsafe(no_mangle)]
pub extern "C" fn cch_gateway_reserved_ipv4_count() -> usize {
    BLOCKED.len()
}

#[unsafe(no_mangle)]
pub extern "C" fn cch_gateway_reserved_ipv4_ranges() -> *const CchReservedIpv4Range {
    BLOCKED.as_ptr()
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn cch_gateway_socketpair(out: *mut c_int) -> c_int {
    guard(|| {
        if out.is_null() {
            return INVALID;
        }
        let Ok((gateway, guest)) = socket_pair() else {
            return IO;
        };
        // SAFETY: out denotes two writable C ints.
        unsafe {
            *out = gateway.into_raw_fd();
            *out.add(1) = guest.into_raw_fd();
        }
        OK
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn cch_gateway_start(
    frame_fd: c_int,
    callback: Option<StateCallback>,
    context: *mut c_void,
    out: *mut *mut CchGateway,
) -> c_int {
    guard(|| {
        if out.is_null() || frame_fd < 0 {
            return INVALID;
        }
        // SAFETY: out points to a writable handle slot; fcntl does not take fd ownership.
        unsafe {
            *out = ptr::null_mut();
        }
        let fd = unsafe { libc::fcntl(frame_fd, libc::F_DUPFD_CLOEXEC, 0) };
        if fd < 0 {
            return IO;
        }
        // SAFETY: successful fcntl produced a fresh descriptor.
        let fd = unsafe { OwnedFd::from_raw_fd(fd) };
        let (commands, rx) = mpsc::unbounded_channel();
        let (ready, result) = std::sync::mpsc::sync_channel(0);
        let pause_reason = Arc::new(AtomicI32::new(PauseReason::None as i32));
        let worker_pause_reason = Arc::clone(&pause_reason);
        let health_stats = Arc::new(HealthStatsStore::new());
        let worker_health_stats = Arc::clone(&health_stats);
        let context = context as usize;
        let thread = thread::Builder::new()
            .name("cch-gateway".into())
            .spawn(move || {
                let runtime = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()?;
                runtime.block_on(async move {
                    let link = FrameLink::unix_datagram(fd, LinkSpec::MTU)?;
                    let _ = ready.send(());
                    gateway::run(
                        link,
                        rx,
                        worker_pause_reason,
                        worker_health_stats,
                        |state: State| {
                            if let Some(callback) = callback {
                                // SAFETY: caller keeps its function and context alive until stop returns.
                                unsafe {
                                    callback(state as c_int, context as *mut c_void);
                                }
                            }
                        },
                    )
                    .await
                })
            });
        let Ok(thread) = thread else {
            return IO;
        };
        if result.recv().is_err() {
            let _ = thread.join();
            return IO;
        }
        // SAFETY: out is writable and the handle transfers to the caller.
        unsafe {
            *out = Box::into_raw(Box::new(CchGateway {
                commands,
                pause_reason,
                health_stats,
                thread,
            }));
        }
        OK
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn cch_gateway_set_proxy(
    gateway: *mut CchGateway,
    ipv4: *const c_char,
    port: u16,
    username: *const c_char,
    password: *const c_char,
) -> c_int {
    guard(|| {
        if gateway.is_null()
            || ipv4.is_null()
            || port == 0
            || username.is_null() != password.is_null()
        {
            return INVALID;
        }
        // SAFETY: caller provides a live handle and NUL-terminated strings for this call.
        let Some(ip) = (unsafe { CStr::from_ptr(ipv4) })
            .to_str()
            .ok()
            .and_then(|s| s.parse::<Ipv4Addr>().ok())
        else {
            return INVALID;
        };
        if ip.is_unspecified() || ip.is_multicast() || ip.is_broadcast() {
            return INVALID;
        }
        let auth = if username.is_null() {
            None
        } else {
            let username = unsafe { CStr::from_ptr(username) }.to_str().ok();
            let password = unsafe { CStr::from_ptr(password) }.to_str().ok();
            let (Some(username), Some(password)) = (username, password) else {
                return INVALID;
            };
            if username.is_empty()
                || password.is_empty()
                || username.len() > 255
                || password.len() > 255
            {
                return INVALID;
            }
            Some(ProxyAuth {
                username: username.to_owned(),
                password: Zeroizing::new(password.to_owned()),
            })
        };
        unsafe { &*gateway }.command(Change::SetProxy(ProxyConfig {
            endpoint: SocketAddrV4::new(ip, port),
            auth,
        }))
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn cch_gateway_pause(gateway: *mut CchGateway) -> c_int {
    guard(|| {
        if gateway.is_null() {
            return INVALID;
        }
        // SAFETY: caller owns a valid handle and serializes calls.
        unsafe { &*gateway }.command(Change::Pause)
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn cch_gateway_last_pause_reason(gateway: *const CchGateway) -> c_int {
    guard(|| {
        if gateway.is_null() {
            return INVALID;
        }
        // SAFETY: caller owns a valid handle and serializes calls.
        unsafe { &*gateway }.pause_reason.load(Ordering::Acquire) as c_int
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn cch_gateway_health_stats(
    gateway: *mut CchGateway,
    out: *mut CchGatewayHealthStats,
) -> i32 {
    guard(|| {
        if gateway.is_null() || out.is_null() {
            return INVALID;
        }
        // SAFETY: caller initializes the leading `struct_size` capacity field before calling.
        // Read only those 4 bytes via raw pointer so a short buffer never causes UB or overrun.
        let caller_size = unsafe { ptr::read_unaligned(out.cast::<u32>()) };
        if (caller_size as usize) < std::mem::size_of::<CchGatewayHealthStats>() {
            return INVALID;
        }
        // SAFETY: caller owns a live handle and serializes calls with stop/pause/set_proxy.
        let gw = unsafe { &*gateway };
        if gw.commands.is_closed() {
            return IO;
        }
        let snapshot = gw.health_stats.snapshot();
        // SAFETY: `caller_size >= size_of::<CchGatewayHealthStats>()` verified above.
        unsafe {
            out.write(snapshot);
        }
        OK
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn cch_gateway_stop(gateway: *mut CchGateway) -> c_int {
    guard(|| {
        if gateway.is_null() {
            return INVALID;
        }
        // SAFETY: caller transfers the live handle once and stops using it.
        let gateway = unsafe { Box::from_raw(gateway) };
        let status = gateway.command(Change::Stop);
        match gateway.thread.join() {
            Ok(Ok(())) => status,
            _ => IO,
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::health::{CchGatewayConfirmSample, HEALTH_STATS_CAPACITY};
    use std::mem::{align_of, offset_of, size_of};

    #[test]
    fn health_stats_abi_layout_matches_c_header() {
        assert_eq!(HEALTH_STATS_CAPACITY, 128);
        assert_eq!(size_of::<CchGatewayConfirmSample>(), 32);
        assert_eq!(align_of::<CchGatewayConfirmSample>(), 8);
        assert_eq!(offset_of!(CchGatewayConfirmSample, seq), 0);
        assert_eq!(offset_of!(CchGatewayConfirmSample, monotonic_ms), 8);
        assert_eq!(offset_of!(CchGatewayConfirmSample, trigger), 16);
        assert_eq!(offset_of!(CchGatewayConfirmSample, had_warm), 17);
        assert_eq!(offset_of!(CchGatewayConfirmSample, started_cold), 18);
        assert_eq!(offset_of!(CchGatewayConfirmSample, winner), 19);
        assert_eq!(offset_of!(CchGatewayConfirmSample, queue_wait_ms), 20);
        assert_eq!(offset_of!(CchGatewayConfirmSample, first_proof_ms), 24);
        assert_eq!(offset_of!(CchGatewayConfirmSample, _reserved), 28);

        assert_eq!(size_of::<CchGatewayHealthStats>(), 40 + 128 * 32);
        assert_eq!(size_of::<CchGatewayHealthStats>(), 4136);
        assert_eq!(align_of::<CchGatewayHealthStats>(), 8);
        assert_eq!(offset_of!(CchGatewayHealthStats, struct_size), 0);
        assert_eq!(offset_of!(CchGatewayHealthStats, _reserved0), 4);
        assert_eq!(offset_of!(CchGatewayHealthStats, generation), 8);
        assert_eq!(offset_of!(CchGatewayHealthStats, now_monotonic_ms), 16);
        assert_eq!(offset_of!(CchGatewayHealthStats, last_admit_ms), 24);
        assert_eq!(offset_of!(CchGatewayHealthStats, sample_count), 28);
        assert_eq!(offset_of!(CchGatewayHealthStats, total_rounds), 32);
        assert_eq!(offset_of!(CchGatewayHealthStats, samples), 40);
    }

    #[test]
    fn health_stats_ffi_validates_null_short_buffer_reserved_zero_and_exited_worker() {
        let mut fds = [-1 as c_int; 2];
        assert_eq!(unsafe { cch_gateway_socketpair(fds.as_mut_ptr()) }, OK);
        let mut gw: *mut CchGateway = ptr::null_mut();
        assert_eq!(
            unsafe { cch_gateway_start(fds[0], None, ptr::null_mut(), &mut gw) },
            OK
        );
        unsafe {
            libc::close(fds[0]);
        }
        assert!(!gw.is_null());

        // Null pointer guards
        let mut stats = CchGatewayHealthStats {
            struct_size: size_of::<CchGatewayHealthStats>() as u32,
            _reserved0: 0xDEAD_BEEF,
            generation: 99,
            now_monotonic_ms: 99,
            last_admit_ms: 99,
            sample_count: 99,
            total_rounds: 99,
            samples: [CchGatewayConfirmSample {
                seq: 1,
                monotonic_ms: 2,
                trigger: 3,
                had_warm: 4,
                started_cold: 5,
                winner: 6,
                queue_wait_ms: 7,
                first_proof_ms: 8,
                _reserved: 0xCAFE_BABE,
            }; HEALTH_STATS_CAPACITY],
        };
        assert_eq!(
            unsafe { cch_gateway_health_stats(ptr::null_mut(), &mut stats) },
            INVALID
        );
        assert_eq!(
            unsafe { cch_gateway_health_stats(gw, ptr::null_mut()) },
            INVALID
        );

        // Short buffer: must return INVALID and leave every trailing canary byte untouched.
        for short_len in [0u32, 4u32, 16u32, (size_of::<CchGatewayHealthStats>() - 1) as u32] {
            let mut small = [short_len, 0xAAAA_AAAA, 0xBBBB_BBBB, 0xCCCC_CCCC];
            let rc = unsafe {
                cch_gateway_health_stats(gw, small.as_mut_ptr().cast::<CchGatewayHealthStats>())
            };
            assert_eq!(rc, INVALID, "short buffer {short_len} must be rejected");
            assert_eq!(
                small,
                [short_len, 0xAAAA_AAAA, 0xBBBB_BBBB, 0xCCCC_CCCC],
                "short buffer {short_len} must not be overwritten"
            );
        }

        // Valid buffer: overwrites all fields and zeroes every reserved field and unused slot.
        assert_eq!(unsafe { cch_gateway_health_stats(gw, &mut stats) }, OK);
        assert_eq!(stats.struct_size, size_of::<CchGatewayHealthStats>() as u32);
        assert_eq!(stats._reserved0, 0);
        assert_eq!(stats.generation, 0);
        assert_eq!(stats.last_admit_ms, 0);
        assert_eq!(stats.sample_count, 0);
        assert_eq!(stats.total_rounds, 0);
        for sample in &stats.samples {
            assert_eq!(*sample, CchGatewayConfirmSample::ZERO);
        }

        // Larger caller buffer (forward-compat) is accepted and reports written struct_size.
        stats.struct_size = (size_of::<CchGatewayHealthStats>() + 64) as u32;
        assert_eq!(unsafe { cch_gateway_health_stats(gw, &mut stats) }, OK);
        assert_eq!(stats.struct_size, size_of::<CchGatewayHealthStats>() as u32);

        // Clean stop.
        assert_eq!(unsafe { cch_gateway_stop(gw) }, OK);
        unsafe {
            libc::close(fds[1]);
        }

        // Exited worker returns IO (-2) without overwriting caller buffer.
        let mut fds2 = [-1 as c_int; 2];
        assert_eq!(unsafe { cch_gateway_socketpair(fds2.as_mut_ptr()) }, OK);
        let mut gw2: *mut CchGateway = ptr::null_mut();
        assert_eq!(
            unsafe { cch_gateway_start(fds2[0], None, ptr::null_mut(), &mut gw2) },
            OK
        );
        unsafe {
            libc::close(fds2[0]);
        }
        // Send Stop directly through internal channel so handle stays alive while worker exits.
        let (done_tx, done_rx) = oneshot::channel();
        unsafe { &*gw2 }
            .commands
            .send(Command {
                change: Change::Stop,
                done: done_tx,
            })
            .unwrap();
        let _ = done_rx.blocking_recv();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
        while !unsafe { &*gw2 }.commands.is_closed() && std::time::Instant::now() < deadline {
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        assert!(unsafe { &*gw2 }.commands.is_closed());
        stats.struct_size = size_of::<CchGatewayHealthStats>() as u32;
        stats.generation = 777;
        assert_eq!(unsafe { cch_gateway_health_stats(gw2, &mut stats) }, IO);
        assert_eq!(stats.generation, 777);
        let _ = unsafe { cch_gateway_stop(gw2) };
        unsafe {
            libc::close(fds2[1]);
        }
    }
}
