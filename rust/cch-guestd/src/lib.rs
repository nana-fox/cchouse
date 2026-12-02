#![deny(unsafe_op_in_unsafe_fn)]

pub mod claude;
pub mod protocol;

#[cfg(any(test, target_os = "linux"))]
mod clock;
#[cfg(target_os = "linux")]
mod linux;

#[cfg(target_os = "linux")]
pub use linux::run;
