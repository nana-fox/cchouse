#![deny(unsafe_op_in_unsafe_fn)]

pub mod browser_session;
pub mod chromium_meta;
pub mod claude;
pub mod protocol;

#[cfg(any(test, target_os = "linux"))]
mod bounded;
#[cfg(any(test, target_os = "linux"))]
mod clock;
#[cfg(all(test, unix, not(target_os = "linux")))]
#[path = "linux/digest.rs"]
mod digest;
#[cfg(all(test, unix, not(target_os = "linux")))]
#[path = "linux/fs_safe.rs"]
mod fs_safe;
#[cfg(all(test, unix, not(target_os = "linux")))]
#[path = "linux/geo.rs"]
mod geo;
#[cfg(all(test, unix, not(target_os = "linux")))]
#[path = "linux/ime.rs"]
mod ime;
#[cfg(all(test, unix, not(target_os = "linux")))]
#[path = "linux/refresh.rs"]
mod refresh;
#[cfg(target_os = "linux")]
mod linux;

#[cfg(target_os = "linux")]
pub use linux::run;
