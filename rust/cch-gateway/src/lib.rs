#![deny(unsafe_op_in_unsafe_fn)]

mod activity;
mod addressing;
mod classify;
mod config;
mod core;
mod device;
mod dns;
mod ffi;
mod gateway;
mod health;
mod link;
mod output;
mod packet;
mod policy;
mod socks5;
mod stream;

pub use config::TCP_DNS_RESOLVERS;
pub use policy::{is_blocked_ip as is_reserved_ipv4, is_reserved_ip};

#[cfg(test)]
mod e2e;
#[cfg(test)]
mod testing;
