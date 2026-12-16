// Adapted and modified for cchouse S1 from Claude Manager cm-netstack. See MODIFICATIONS.md.
use std::fmt;
use std::io;

/// Phase of a SOCKS5 connection attempt.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Stage {
    /// TCP connection to the proxy itself, including resolving its host name.
    ProxyTcp,
    /// Method negotiation and authentication.
    Handshake,
    /// Waiting for the proxy to answer the CONNECT request.
    ConnectReply,
}

impl fmt::Display for Stage {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Self::ProxyTcp => "proxy connection",
            Self::Handshake => "proxy handshake",
            Self::ConnectReply => "CONNECT reply",
        })
    }
}

/// Non-success REP codes of RFC 1928 §6.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Rep {
    GeneralFailure,
    NotAllowed,
    NetworkUnreachable,
    HostUnreachable,
    ConnectionRefused,
    TtlExpired,
    CommandNotSupported,
    AddressTypeNotSupported,
    Unassigned(u8),
}

impl Rep {
    /// `None` for 0x00 (succeeded).
    pub fn from_code(code: u8) -> Option<Self> {
        Some(match code {
            0x00 => return None,
            0x01 => Self::GeneralFailure,
            0x02 => Self::NotAllowed,
            0x03 => Self::NetworkUnreachable,
            0x04 => Self::HostUnreachable,
            0x05 => Self::ConnectionRefused,
            0x06 => Self::TtlExpired,
            0x07 => Self::CommandNotSupported,
            0x08 => Self::AddressTypeNotSupported,
            other => Self::Unassigned(other),
        })
    }

    #[cfg(test)]
    pub fn code(self) -> u8 {
        match self {
            Self::GeneralFailure => 0x01,
            Self::NotAllowed => 0x02,
            Self::NetworkUnreachable => 0x03,
            Self::HostUnreachable => 0x04,
            Self::ConnectionRefused => 0x05,
            Self::TtlExpired => 0x06,
            Self::CommandNotSupported => 0x07,
            Self::AddressTypeNotSupported => 0x08,
            Self::Unassigned(code) => code,
        }
    }
}

impl fmt::Display for Rep {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let text = match self {
            Self::GeneralFailure => "general failure",
            Self::NotAllowed => "not allowed by ruleset",
            Self::NetworkUnreachable => "network unreachable",
            Self::HostUnreachable => "host unreachable",
            Self::ConnectionRefused => "connection refused",
            Self::TtlExpired => "TTL expired",
            Self::CommandNotSupported => "command not supported",
            Self::AddressTypeNotSupported => "address type not supported",
            Self::Unassigned(code) => return write!(f, "unassigned code {code:#04x}"),
        };
        f.write_str(text)
    }
}

#[derive(Debug, thiserror::Error)]
pub enum ConnectError {
    #[error("I/O error during {stage}")]
    ProxyIo {
        stage: Stage,
        #[source]
        source: io::Error,
    },
    #[error("proxy protocol violation: {0}")]
    ProxyProtocol(&'static str),
    #[error("proxy accepts none of the offered authentication methods")]
    NoAcceptableMethod,
    #[error("proxy rejected the credentials")]
    AuthRejected,
    #[error("proxy could not connect: {0}")]
    Reply(Rep),
    #[error("timed out during {0}")]
    Timeout(Stage),
}

impl ConnectError {
    pub(crate) fn io(stage: Stage) -> impl FnOnce(io::Error) -> Self {
        move |source| Self::ProxyIo { stage, source }
    }

    pub(crate) fn is_auth_failure(&self) -> bool {
        matches!(self, Self::AuthRejected | Self::NoAcceptableMethod)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rep_codes_round_trip() {
        assert_eq!(Rep::from_code(0), None);
        for code in 1..=255u8 {
            let rep = Rep::from_code(code).expect("non-zero codes are failures");
            assert_eq!(rep.code(), code);
        }
    }
}
