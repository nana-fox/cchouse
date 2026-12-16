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
                    gateway::run(link, rx, worker_pause_reason, |state: State| {
                        if let Some(callback) = callback {
                            // SAFETY: caller keeps its function and context alive until stop returns.
                            unsafe {
                                callback(state as c_int, context as *mut c_void);
                            }
                        }
                    })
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
