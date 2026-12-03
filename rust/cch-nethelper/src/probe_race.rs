use std::{
    future::Future,
    time::{Duration, Instant},
};

use tokio::task::JoinSet;

use crate::{Error, ProbeResult, Result, dns_probe};

pub(crate) async fn race_lookups<S, F, Fut>(
    sources: impl IntoIterator<Item = S>,
    deadline: Instant,
    mut fetch_source: F,
) -> Result<ProbeResult>
where
    S: Copy + Send + 'static,
    F: FnMut(S, Duration) -> Fut,
    Fut: Future<Output = Result<ProbeResult>> + Send + 'static,
{
    let remaining = dns_probe::remaining(deadline).map_err(|_| Error::UpstreamConnect)?;
    let mut tasks = JoinSet::new();
    for source in sources {
        tasks.spawn(fetch_source(source, remaining));
    }

    let deadline_at = tokio::time::Instant::from_std(deadline);
    let mut previous = Error::UpstreamConnect;
    loop {
        let next = match tokio::time::timeout_at(deadline_at, tasks.join_next()).await {
            Ok(Some(joined)) => joined,
            Ok(None) => return Err(previous),
            Err(_) => {
                abort_and_drain(&mut tasks).await;
                return Err(previous);
            }
        };
        let outcome = match next {
            Ok(result) => result,
            Err(_) => Err(Error::Probe),
        };
        match outcome {
            result @ (Ok(_) | Err(Error::ProxyAuth | Error::DnsHijackFakeIp(_))) => {
                abort_and_drain(&mut tasks).await;
                return result;
            }
            Err(error) => {
                // HTTP-level evidence means CONNECT and TLS worked. An explicit TLS
                // failure is likewise more informative than a generic connect failure.
                if matches!(error, Error::Probe) || matches!(previous, Error::UpstreamConnect) {
                    previous = error;
                }
            }
        }
    }
}

async fn abort_and_drain<T: 'static>(tasks: &mut JoinSet<T>) {
    tasks.abort_all();
    while tasks.join_next().await.is_some() {}
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::probe::{LOOKUPS, Lookup};
    use std::{
        net::IpAddr,
        sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        },
    };
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        net::{TcpListener, TcpStream},
    };

    struct DropCounter(Arc<AtomicUsize>);
    impl Drop for DropCounter {
        fn drop(&mut self) {
            self.0.fetch_add(1, Ordering::SeqCst);
        }
    }

    async fn read_json_over_tcp(
        addr: std::net::SocketAddr,
        lookup: Lookup,
        dropped: Arc<AtomicUsize>,
    ) -> Result<ProbeResult> {
        let _guard = DropCounter(dropped);
        let start = Instant::now();
        let mut stream = TcpStream::connect(addr)
            .await
            .map_err(|_| Error::UpstreamConnect)?;
        let mut payload = Vec::new();
        stream
            .read_to_end(&mut payload)
            .await
            .map_err(|_| Error::Probe)?;
        lookup.parse(&payload, start.elapsed().as_millis() as u64)
    }

    async fn assert_peer_closed(mut stream: TcpStream) {
        let mut buf = [0u8; 1];
        let result = tokio::time::timeout(Duration::from_millis(500), stream.read(&mut buf)).await;
        match result {
            Ok(Ok(0)) => {}
            Ok(Err(_)) => {}
            other => panic!("expected loser TCP socket to be closed promptly, got {other:?}"),
        }
    }

    fn run_async<F: Future>(future: F) -> F::Output {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(future)
    }

    #[test]
    fn primary_slow_backup_wins_and_reclaims_loser() {
        run_async(async {
            let primary_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let primary_addr = primary_listener.local_addr().unwrap();
            let backup_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let backup_addr = backup_listener.local_addr().unwrap();

            let primary_server = tokio::spawn(async move {
                let (stream, _) = primary_listener.accept().await.unwrap();
                // Stall primary; assert the client closes the socket once backup wins.
                assert_peer_closed(stream).await;
            });
            let backup_server = tokio::spawn(async move {
                let (mut stream, _) = backup_listener.accept().await.unwrap();
                let body = br#"{"ip":"1.1.1.1","city":"Portland","country":"US","org":"AS1 Synthetic Backup"}"#;
                stream.write_all(body).await.unwrap();
                stream.shutdown().await.unwrap();
            });

            let dropped = Arc::new(AtomicUsize::new(0));
            let start = Instant::now();
            let result = race_lookups(
                LOOKUPS,
                Instant::now() + Duration::from_secs(4),
                |source, _| {
                    let addr = match source {
                        Lookup::IpWho => primary_addr,
                        Lookup::IpInfo => backup_addr,
                    };
                    let dropped = Arc::clone(&dropped);
                    async move { read_json_over_tcp(addr, source, dropped).await }
                },
            )
            .await
            .unwrap();

            assert_eq!(result.ip, "1.1.1.1".parse::<IpAddr>().unwrap());
            assert_eq!(result.location, "Portland, US");
            assert_eq!(result.isp, "AS1 Synthetic Backup");
            assert!(
                start.elapsed() < Duration::from_millis(500),
                "expected fast backup win, took {:?}",
                start.elapsed()
            );
            assert_eq!(
                dropped.load(Ordering::SeqCst),
                2,
                "both winner and aborted loser tasks must be dropped before return"
            );
            primary_server.await.unwrap();
            backup_server.await.unwrap();
        });
    }

    #[test]
    fn primary_broken_backup_succeeds() {
        run_async(async {
            for primary_error in [Error::Probe, Error::TlsHandshake, Error::UpstreamConnect] {
                let mut primary_error = Some(primary_error);
                let backup_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
                let backup_addr = backup_listener.local_addr().unwrap();
                let backup_server = tokio::spawn(async move {
                    let (mut stream, _) = backup_listener.accept().await.unwrap();
                    let body = br#"{"ip":"8.8.8.8","city":"Seattle","country":"US","org":"AS2 Synthetic Backup"}"#;
                    stream.write_all(body).await.unwrap();
                    stream.shutdown().await.unwrap();
                });

                let dropped = Arc::new(AtomicUsize::new(0));
                let result = race_lookups(
                    LOOKUPS,
                    Instant::now() + Duration::from_secs(2),
                    |source, _| {
                        let err = match source {
                            Lookup::IpWho => primary_error.take(),
                            Lookup::IpInfo => None,
                        };
                        let dropped = Arc::clone(&dropped);
                        async move {
                            if let Some(error) = err {
                                let _guard = DropCounter(dropped);
                                return Err(error);
                            }
                            tokio::time::sleep(Duration::from_millis(20)).await;
                            read_json_over_tcp(backup_addr, source, dropped).await
                        }
                    },
                )
                .await
                .unwrap();

                assert_eq!(result.ip, "8.8.8.8".parse::<IpAddr>().unwrap());
                assert_eq!(result.location, "Seattle, US");
                assert_eq!(result.isp, "AS2 Synthetic Backup");
                assert_eq!(dropped.load(Ordering::SeqCst), 2);
                backup_server.await.unwrap();
            }
        });
    }

    #[test]
    fn conflicting_results_takes_first_valid_and_reclaims_loser() {
        run_async(async {
            let primary_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let primary_addr = primary_listener.local_addr().unwrap();
            let backup_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let backup_addr = backup_listener.local_addr().unwrap();

            let primary_server = tokio::spawn(async move {
                let (mut stream, _) = primary_listener.accept().await.unwrap();
                // Slower conflicting source would return a different IP/location/ISP.
                let mut buf = [0u8; 1];
                let closed =
                    tokio::time::timeout(Duration::from_millis(600), stream.read(&mut buf)).await;
                match closed {
                    Ok(Ok(0)) | Ok(Err(_)) => {}
                    _ => {
                        let body = br#"{"success":true,"ip":"8.8.4.4","city":"Tokyo","country":"Japan","country_code":"JP","connection":{"isp":"Conflicting Primary ISP"}}"#;
                        let _ = stream.write_all(body).await;
                        panic!(
                            "slower conflicting source should have been reclaimed before responding"
                        );
                    }
                }
            });
            let backup_server = tokio::spawn(async move {
                let (mut stream, _) = backup_listener.accept().await.unwrap();
                let body = br#"{"ip":"1.1.1.1","city":"Portland","country":"US","org":"Winner Backup ISP"}"#;
                stream.write_all(body).await.unwrap();
                stream.shutdown().await.unwrap();
            });

            let dropped = Arc::new(AtomicUsize::new(0));
            let result = race_lookups(
                LOOKUPS,
                Instant::now() + Duration::from_secs(4),
                |source, _| {
                    let addr = match source {
                        Lookup::IpWho => primary_addr,
                        Lookup::IpInfo => backup_addr,
                    };
                    let dropped = Arc::clone(&dropped);
                    async move { read_json_over_tcp(addr, source, dropped).await }
                },
            )
            .await
            .unwrap();

            assert_eq!(result.ip, "1.1.1.1".parse::<IpAddr>().unwrap());
            assert_eq!(result.location, "Portland, US");
            assert_eq!(result.isp, "Winner Backup ISP");
            assert_eq!(dropped.load(Ordering::SeqCst), 2);
            primary_server.await.unwrap();
            backup_server.await.unwrap();
        });
    }

    #[test]
    fn conflicting_fake_ip_fails_closed_and_reclaims_loser() {
        run_async(async {
            let primary_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let primary_addr = primary_listener.local_addr().unwrap();
            let backup_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let backup_addr = backup_listener.local_addr().unwrap();

            let primary_server = tokio::spawn(async move {
                let (mut stream, _) = primary_listener.accept().await.unwrap();
                let body = br#"{"success":true,"ip":"198.18.0.1","city":"Portland","country":"United States","country_code":"US","connection":{"isp":"Synthetic ISP"}}"#;
                stream.write_all(body).await.unwrap();
                stream.shutdown().await.unwrap();
            });
            let backup_server = tokio::spawn(async move {
                let (stream, _) = backup_listener.accept().await.unwrap();
                assert_peer_closed(stream).await;
            });

            let dropped = Arc::new(AtomicUsize::new(0));
            let start = Instant::now();
            let error = race_lookups(
                LOOKUPS,
                Instant::now() + Duration::from_secs(4),
                |source, _| {
                    let addr = match source {
                        Lookup::IpWho => primary_addr,
                        Lookup::IpInfo => backup_addr,
                    };
                    let dropped = Arc::clone(&dropped);
                    async move { read_json_over_tcp(addr, source, dropped).await }
                },
            )
            .await
            .unwrap_err();

            assert!(
                matches!(error, Error::DnsHijackFakeIp(ip) if ip == "198.18.0.1".parse::<IpAddr>().unwrap()),
                "{error:?}"
            );
            assert!(start.elapsed() < Duration::from_millis(500));
            assert_eq!(dropped.load(Ordering::SeqCst), 2);
            primary_server.await.unwrap();
            backup_server.await.unwrap();
        });
    }

    #[test]
    fn both_sources_fail_preserves_error_priority() {
        run_async(async {
            let cases = [
                (
                    Error::UpstreamConnect,
                    Error::TlsHandshake,
                    "tls_handshake_failed",
                ),
                (
                    Error::TlsHandshake,
                    Error::UpstreamConnect,
                    "tls_handshake_failed",
                ),
                (Error::TlsHandshake, Error::Probe, "exit_lookup_failed"),
                (Error::Probe, Error::TlsHandshake, "exit_lookup_failed"),
                (Error::UpstreamConnect, Error::Probe, "exit_lookup_failed"),
                (Error::Probe, Error::UpstreamConnect, "exit_lookup_failed"),
                (
                    Error::UpstreamConnect,
                    Error::UpstreamConnect,
                    "upstream_connect_failed",
                ),
            ];
            for (first, second, expected_code) in cases {
                let mut first = Some(first);
                let mut second = Some(second);
                let error = race_lookups(
                    LOOKUPS,
                    Instant::now() + Duration::from_secs(2),
                    |source, _| {
                        let (delay, err) = match source {
                            Lookup::IpWho => (Duration::from_millis(5), first.take().unwrap()),
                            Lookup::IpInfo => (Duration::from_millis(20), second.take().unwrap()),
                        };
                        async move {
                            tokio::time::sleep(delay).await;
                            Err(err)
                        }
                    },
                )
                .await
                .unwrap_err();
                assert_eq!(error.code(), expected_code);
            }
        });
    }

    #[test]
    fn unified_deadline_reclaims_both_stalled_sources_and_keeps_informative_error() {
        run_async(async {
            let l1 = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let a1 = l1.local_addr().unwrap();
            let l2 = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let a2 = l2.local_addr().unwrap();

            let s1 = tokio::spawn(async move {
                let (stream, _) = l1.accept().await.unwrap();
                assert_peer_closed(stream).await;
            });
            let s2 = tokio::spawn(async move {
                let (stream, _) = l2.accept().await.unwrap();
                assert_peer_closed(stream).await;
            });

            let dropped = Arc::new(AtomicUsize::new(0));
            let start = Instant::now();
            let error = race_lookups(
                LOOKUPS,
                Instant::now() + Duration::from_millis(200),
                |source, _| {
                    let addr = match source {
                        Lookup::IpWho => a1,
                        Lookup::IpInfo => a2,
                    };
                    let dropped = Arc::clone(&dropped);
                    async move { read_json_over_tcp(addr, source, dropped).await }
                },
            )
            .await
            .unwrap_err();

            assert!(matches!(error, Error::UpstreamConnect), "{error:?}");
            assert!(start.elapsed() < Duration::from_millis(700));
            assert_eq!(dropped.load(Ordering::SeqCst), 2);
            s1.await.unwrap();
            s2.await.unwrap();

            // One source fails with TlsHandshake while the other stalls past the deadline.
            let l3 = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let a3 = l3.local_addr().unwrap();
            let s3 = tokio::spawn(async move {
                let (stream, _) = l3.accept().await.unwrap();
                assert_peer_closed(stream).await;
            });
            let dropped2 = Arc::new(AtomicUsize::new(0));
            let error2 = race_lookups(
                LOOKUPS,
                Instant::now() + Duration::from_millis(200),
                |source, _| {
                    let dropped = Arc::clone(&dropped2);
                    async move {
                        match source {
                            Lookup::IpWho => {
                                let _guard = DropCounter(dropped);
                                Err(Error::TlsHandshake)
                            }
                            Lookup::IpInfo => read_json_over_tcp(a3, source, dropped).await,
                        }
                    }
                },
            )
            .await
            .unwrap_err();

            assert!(matches!(error2, Error::TlsHandshake), "{error2:?}");
            assert_eq!(dropped2.load(Ordering::SeqCst), 2);
            s3.await.unwrap();
        });
    }
}
