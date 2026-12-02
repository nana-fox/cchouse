use crate::Error;

/// Classify fresh lines from Xray's private stdout/stderr pipe for a failed probe.
/// A SOCKS5 reply alone cannot expose a remote protocol's handshake failure.
pub fn classify_xray(log: &str) -> Option<Error> {
    let mut connection_error = None;
    for line in log.lines().rev() {
        let line = line.to_ascii_lowercase();
        if line.contains("transport/internet/reality: reality: received real certificate")
            || line.contains("tls: failed to verify certificate")
            || line.contains("remote error: tls:")
            || line.contains("tls: handshake failure")
            || line.contains("x509: certificate")
        {
            return Some(Error::TlsHandshake);
        }
        if (line.contains("proxy/socks:")
            && [
                "username/password authentication failed",
                "invalid username or password",
                "no matching auth method",
                "failed to authenticate",
            ]
            .iter()
            .any(|cause| line.contains(cause)))
            || (line.contains("proxy/http:") && line.contains("407 proxy authentication required"))
        {
            return Some(Error::ProxyAuth);
        }
        if [
            "connection refused",
            "network is unreachable",
            "no route to host",
            "i/o timeout",
            "failed to set ip_bound_if",
        ]
        .iter()
        .any(|cause| line.contains(cause))
        {
            connection_error = Some(Error::UpstreamConnect);
        }
    }
    connection_error
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn classifies_warning_and_nested_handshake_evidence() {
        assert!(matches!(
            classify_xray(
                "[Warning] transport/internet/reality: REALITY: received real certificate (potential MITM or redirection)\n[Warning] i/o timeout"
            ),
            Some(Error::TlsHandshake)
        ));
        assert!(matches!(
            classify_xray("[Info] proxy/socks: invalid username or password"),
            Some(Error::ProxyAuth)
        ));
        assert!(matches!(
            classify_xray("[Warning] dial tcp: connection refused"),
            Some(Error::UpstreamConnect)
        ));
        assert!(classify_xray("[Warning] Xray started").is_none());
    }
}
