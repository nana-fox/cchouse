#![deny(unsafe_op_in_unsafe_fn)]

mod config;
mod dial_ip;
mod dns_probe;
mod host_route;
mod probe;
mod probe_race;
mod strict_json;
mod uri;
mod xray_diagnostic;

pub use config::{Auth, Node, Protocol, RenderRequest, Security, Transport, render, validate};
pub use dial_ip::{DialIpRequest, resolve_dial_ip};
pub use probe::{ProbeRequest, ProbeResult, probe, probe_dns, probe_exit};
pub use strict_json::validate_json;
pub use uri::{UriRequest, parse_uri};
pub use xray_diagnostic::classify_xray;

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("{0}")]
    Config(&'static str),
    #[error("could not generate account credentials")]
    Entropy,
    #[error("出口查询服务未返回有效结果，请稍后再试。")]
    Probe,
    #[error("无法经代理连接远端，请检查节点地址、端口、前置节点和宿主路由。")]
    UpstreamConnect,
    #[error("无法确定首跳的物理出口，请检查宿主路由或 Clash TUN 设置。")]
    FirstHopBinding,
    #[error("HTTPS DNS 查询未返回可用的公网 IPv4 地址，请检查域名或手动填写拨号 IP。")]
    DialIpResolution,
    #[error("TLS/REALITY 握手失败，请检查节点的 SNI、证书或 REALITY 参数。")]
    TlsHandshake,
    #[error("代理拒绝认证，请检查节点的认证信息。")]
    ProxyAuth,
    #[error(
        "经节点的客机 TCP DNS（TCP 53 / 443）检查失败，请确认节点允许访问解析器并能返回有效 DNS 应答。"
    )]
    DnsProbe,
    #[error("出口或 DNS 返回了保留地址 {0}，请检查本机代理的 Fake-IP、DNS 劫持或内网解析设置。")]
    DnsHijackFakeIp(std::net::IpAddr),
    #[error("helper I/O failed")]
    Io,
}

impl Error {
    pub fn code(&self) -> &'static str {
        match self {
            Self::Config(_) => "invalid_config",
            Self::Entropy => "entropy_failed",
            Self::Probe => "exit_lookup_failed",
            Self::UpstreamConnect => "upstream_connect_failed",
            Self::FirstHopBinding => "first_hop_binding_failed",
            Self::DialIpResolution => "dial_ip_resolve_failed",
            Self::TlsHandshake => "tls_handshake_failed",
            Self::ProxyAuth => "proxy_auth_failed",
            Self::DnsProbe => "dns_probe_failed",
            Self::DnsHijackFakeIp(_) => "dns_hijack_fake_ip",
            Self::Io => "helper_io_failed",
        }
    }
}

pub type Result<T> = std::result::Result<T, Error>;
