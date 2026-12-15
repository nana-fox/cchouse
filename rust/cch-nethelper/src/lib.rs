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
    #[error("无法生成本地连接凭据，请稍后重试。")]
    Entropy,
    #[error("出口查询服务未返回有效结果，请稍后再试。")]
    Probe,
    #[error("无法经此网络连接远端，请检查网络地址、端口、中转网络和这台 Mac 的网络设置。")]
    UpstreamConnect,
    #[error("无法确定这台 Mac 的网络出口，请检查本机网络路由或 Clash TUN 等虚拟网卡设置。")]
    FirstHopBinding,
    #[error("无法解析网络地址对应的公网 IPv4，请检查域名是否正确或稍后重试。")]
    DialIpResolution,
    #[error("TLS/REALITY 握手失败，请检查网络地址的 SNI、证书或 REALITY 参数。")]
    TlsHandshake,
    #[error("网络拒绝认证，请检查用户名、密码或 UUID。")]
    ProxyAuth,
    #[error(
        "经此网络的 TCP 网址解析（TCP 53 / 443）检查失败，请确认网络允许访问解析器并能返回有效结果。"
    )]
    DnsProbe,
    #[error(
        "出口或网址解析返回了保留地址 {0}，请检查这台 Mac 上代理软件的 Fake-IP、DNS 劫持或内网解析设置。"
    )]
    DnsHijackFakeIp(std::net::IpAddr),
    #[error("网络检测组件读写失败，请重试。")]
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::{IpAddr, Ipv4Addr};

    #[test]
    fn user_facing_errors_use_unified_chinese_terminology() {
        let samples = [
            Error::Entropy,
            Error::Probe,
            Error::UpstreamConnect,
            Error::FirstHopBinding,
            Error::DialIpResolution,
            Error::TlsHandshake,
            Error::ProxyAuth,
            Error::DnsProbe,
            Error::DnsHijackFakeIp(IpAddr::V4(Ipv4Addr::new(198, 18, 0, 1))),
            Error::Io,
        ];
        let forbidden = [
            "宿主",
            "客机",
            "拨号 IP",
            "前置节点",
            "could not generate",
            "helper I/O",
        ];
        for err in &samples {
            let msg = err.to_string();
            assert!(
                msg.chars().any(|c| ('\u{4E00}'..='\u{9FFF}').contains(&c)),
                "expected Chinese message for {:?}: {msg}",
                err.code()
            );
            for term in forbidden {
                assert!(
                    !msg.contains(term),
                    "forbidden term '{term}' in {:?}: {msg}",
                    err.code()
                );
            }
        }
    }
}
