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
                let mut fatal = None;
                while let Some(ready) = tasks.try_join_next() {
                    if let Ok(Err(error @ (Error::ProxyAuth | Error::DnsHijackFakeIp(_)))) = ready
                        && (fatal.is_none() || matches!(error, Error::DnsHijackFakeIp(_)))
                    {
                        fatal = Some(error);
                    }
                }
                abort_and_drain(&mut tasks).await;
                return Err(fatal.unwrap_or(previous));
            }
        };
        let outcome = match next {
            Ok(result) => result,
            Err(_) => Err(Error::Probe),
        };
        match outcome {
            Ok(mut merged) => {
                let mut fatal = None;
                while let Some(ready) = tasks.try_join_next() {
                    match ready {
                        Ok(Err(error @ (Error::ProxyAuth | Error::DnsHijackFakeIp(_)))) => {
                            if fatal.is_none() || matches!(error, Error::DnsHijackFakeIp(_)) {
                                fatal = Some(error);
                            }
                        }
                        Ok(Ok(second)) if fatal.is_none() => {
                            merged = crate::probe::merge_dual_probe_results(merged, &second);
                        }
                        _ => {}
                    }
                }
                abort_and_drain(&mut tasks).await;
                if let Some(error) = fatal {
                    return Err(error);
                }
                return Ok(merged);
            }
            result @ Err(Error::ProxyAuth | Error::DnsHijackFakeIp(_)) => {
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
        pin::Pin,
        sync::{
            Arc, Mutex,
            atomic::{AtomicUsize, Ordering},
        },
        task::{Context, Poll, Waker},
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

    struct GateState {
        open: bool,
        waker: Option<Waker>,
    }

    #[derive(Clone)]
    struct Gate(Arc<Mutex<GateState>>);

    impl Gate {
        fn new() -> Self {
            Self(Arc::new(Mutex::new(GateState {
                open: false,
                waker: None,
            })))
        }

        fn open(&self) {
            let waker = {
                let mut state = self.0.lock().unwrap();
                state.open = true;
                state.waker.take()
            };
            if let Some(waker) = waker {
                waker.wake();
            }
        }

        fn wait(&self) -> impl Future<Output = ()> + '_ {
            std::future::poll_fn(|cx| {
                let mut state = self.0.lock().unwrap();
                if state.open {
                    Poll::Ready(())
                } else {
                    state.waker = Some(cx.waker().clone());
                    Poll::Pending
                }
            })
        }
    }

    struct OpenOnDrop(Gate);
    impl Drop for OpenOnDrop {
        fn drop(&mut self) {
            self.0.open();
        }
    }

    fn poll_once<F: Future>(future: Pin<&mut F>) -> Poll<F::Output> {
        let waker = Waker::noop();
        let mut cx = Context::from_waker(waker);
        future.poll(&mut cx)
    }

    async fn wait_for_ready_submission(gate: &Gate, done: &Gate) {
        gate.open();
        done.wait().await;
        tokio::task::yield_now().await;
    }

    const PRIMARY_PUBLIC_JSON: &[u8] = br#"{"success":true,"ip":"8.8.4.4","city":"Tokyo","country":"Japan","country_code":"JP","connection":{"isp":"Conflicting Primary ISP"}}"#;
    const BACKUP_PUBLIC_JSON: &[u8] =
        br#"{"ip":"1.1.1.1","city":"Portland","country":"US","org":"Winner Backup ISP"}"#;
    const PRIMARY_FAKE_IP_JSON: &[u8] = br#"{"success":true,"ip":"198.18.0.1","city":"Portland","country":"United States","country_code":"US","connection":{"isp":"Synthetic ISP"}}"#;
    const BACKUP_FAKE_IP_JSON: &[u8] =
        br#"{"ip":"198.18.0.1","city":"Portland","country":"US","org":"Synthetic ISP"}"#;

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

    enum ReleaseOrder {
        Simultaneous,
        PrimaryThenBackup,
        BackupThenPrimary,
        PrimaryOnly,
        BackupOnly,
    }

    async fn run_scripted_race(
        primary_payload: &'static [u8],
        backup_payload: &'static [u8],
        order: ReleaseOrder,
    ) -> (Result<ProbeResult>, usize, usize) {
        let primary_gate = Gate::new();
        let backup_gate = Gate::new();
        let primary_done = Gate::new();
        let backup_done = Gate::new();
        let submitted = Arc::new(AtomicUsize::new(0));
        let dropped = Arc::new(AtomicUsize::new(0));

        let mut race = std::pin::pin!(race_lookups(
            LOOKUPS,
            Instant::now() + Duration::from_secs(4),
            |source, _| {
                let (gate, done, payload) = match source {
                    Lookup::IpWho => (primary_gate.clone(), primary_done.clone(), primary_payload),
                    Lookup::IpInfo => (backup_gate.clone(), backup_done.clone(), backup_payload),
                };
                let submitted = Arc::clone(&submitted);
                let dropped = Arc::clone(&dropped);
                async move {
                    let _drop_guard = DropCounter(dropped);
                    let _done_guard = OpenOnDrop(done);
                    gate.wait().await;
                    submitted.fetch_add(1, Ordering::SeqCst);
                    source.parse(payload, 10)
                }
            },
        ));

        assert!(
            poll_once(race.as_mut()).is_pending(),
            "race should park while both scripted sources wait on gates"
        );

        match order {
            ReleaseOrder::Simultaneous => {
                primary_gate.open();
                backup_gate.open();
                primary_done.wait().await;
                backup_done.wait().await;
                tokio::task::yield_now().await;
            }
            ReleaseOrder::PrimaryThenBackup => {
                wait_for_ready_submission(&primary_gate, &primary_done).await;
                wait_for_ready_submission(&backup_gate, &backup_done).await;
            }
            ReleaseOrder::BackupThenPrimary => {
                wait_for_ready_submission(&backup_gate, &backup_done).await;
                wait_for_ready_submission(&primary_gate, &primary_done).await;
            }
            ReleaseOrder::PrimaryOnly => {
                wait_for_ready_submission(&primary_gate, &primary_done).await;
            }
            ReleaseOrder::BackupOnly => {
                wait_for_ready_submission(&backup_gate, &backup_done).await;
            }
        }

        let outcome = race.await;
        (
            outcome,
            submitted.load(Ordering::SeqCst),
            dropped.load(Ordering::SeqCst),
        )
    }

    #[test]
    fn conflicting_public_ips_both_ready_picks_first_and_drains_loser() {
        run_async(async {
            // (a1) Both conflicting public IPs are released simultaneously and both submit.
            let (outcome, submitted, dropped) = run_scripted_race(
                PRIMARY_PUBLIC_JSON,
                BACKUP_PUBLIC_JSON,
                ReleaseOrder::Simultaneous,
            )
            .await;
            let result = outcome.unwrap();
            assert_eq!(submitted, 2, "both sources must submit their results");
            assert_eq!(dropped, 2, "both tasks must be drained and dropped");
            let is_primary = result.ip == "8.8.4.4".parse::<IpAddr>().unwrap()
                && result.location == "Tokyo, JP"
                && result.isp == "Conflicting Primary ISP";
            let is_backup = result.ip == "1.1.1.1".parse::<IpAddr>().unwrap()
                && result.location == "Portland, US"
                && result.isp == "Winner Backup ISP";
            assert!(
                is_primary ^ is_backup,
                "winner must match one complete source without mixing fields: {result:?}"
            );

            // (a2) Backup submits first, primary submits second; both ready before arbitration.
            let (outcome, submitted, dropped) = run_scripted_race(
                PRIMARY_PUBLIC_JSON,
                BACKUP_PUBLIC_JSON,
                ReleaseOrder::BackupThenPrimary,
            )
            .await;
            let result = outcome.unwrap();
            assert_eq!(submitted, 2);
            assert_eq!(dropped, 2);
            assert_eq!(result.ip, "1.1.1.1".parse::<IpAddr>().unwrap());
            assert_eq!(result.location, "Portland, US");
            assert_eq!(result.isp, "Winner Backup ISP");

            // (a3) Primary submits first, backup submits second; both ready before arbitration.
            let (outcome, submitted, dropped) = run_scripted_race(
                PRIMARY_PUBLIC_JSON,
                BACKUP_PUBLIC_JSON,
                ReleaseOrder::PrimaryThenBackup,
            )
            .await;
            let result = outcome.unwrap();
            assert_eq!(submitted, 2);
            assert_eq!(dropped, 2);
            assert_eq!(result.ip, "8.8.4.4".parse::<IpAddr>().unwrap());
            assert_eq!(result.location, "Tokyo, JP");
            assert_eq!(result.isp, "Conflicting Primary ISP");
        });
    }

    #[test]
    fn conflicting_valid_ip_first_reserved_ip_second_fails_closed_when_both_ready() {
        run_async(async {
            // (b1) Backup valid IP submits first, primary reserved IP submits second; both ready
            // before arbitration -> observed DnsHijackFakeIp overrides same-round OK.
            let (outcome, submitted, dropped) = run_scripted_race(
                PRIMARY_FAKE_IP_JSON,
                BACKUP_PUBLIC_JSON,
                ReleaseOrder::BackupThenPrimary,
            )
            .await;
            let error = outcome.unwrap_err();
            assert_eq!(submitted, 2);
            assert_eq!(dropped, 2);
            assert!(
                matches!(error, Error::DnsHijackFakeIp(ip) if ip == "198.18.0.1".parse::<IpAddr>().unwrap()),
                "{error:?}"
            );

            // (b2) Primary valid IP submits first, backup reserved IP submits second; both ready
            // before arbitration -> observed DnsHijackFakeIp overrides same-round OK.
            let (outcome, submitted, dropped) = run_scripted_race(
                PRIMARY_PUBLIC_JSON,
                BACKUP_FAKE_IP_JSON,
                ReleaseOrder::PrimaryThenBackup,
            )
            .await;
            let error = outcome.unwrap_err();
            assert_eq!(submitted, 2);
            assert_eq!(dropped, 2);
            assert!(
                matches!(error, Error::DnsHijackFakeIp(ip) if ip == "198.18.0.1".parse::<IpAddr>().unwrap()),
                "{error:?}"
            );

            // (b3) Valid IP submits while reserved-IP peer is still in flight; peer is aborted
            // without observing a hijack.
            let (outcome, submitted, dropped) = run_scripted_race(
                PRIMARY_FAKE_IP_JSON,
                BACKUP_PUBLIC_JSON,
                ReleaseOrder::BackupOnly,
            )
            .await;
            let result = outcome.unwrap();
            assert_eq!(submitted, 1);
            assert_eq!(dropped, 2);
            assert_eq!(result.ip, "1.1.1.1".parse::<IpAddr>().unwrap());
        });
    }

    #[test]
    fn proxy_auth_ready_alongside_valid_ip_overrides_ok() {
        run_async(async {
            let ok_gate = Gate::new();
            let auth_gate = Gate::new();
            let ok_done = Gate::new();
            let auth_done = Gate::new();
            let dropped = Arc::new(AtomicUsize::new(0));

            let mut race = std::pin::pin!(race_lookups(
                LOOKUPS,
                Instant::now() + Duration::from_secs(4),
                |source, _| {
                    let ok_gate = ok_gate.clone();
                    let auth_gate = auth_gate.clone();
                    let ok_done = ok_done.clone();
                    let auth_done = auth_done.clone();
                    let dropped = Arc::clone(&dropped);
                    async move {
                        let _drop_guard = DropCounter(dropped);
                        match source {
                            Lookup::IpWho => {
                                let _done = OpenOnDrop(ok_done);
                                ok_gate.wait().await;
                                source.parse(PRIMARY_PUBLIC_JSON, 10)
                            }
                            Lookup::IpInfo => {
                                let _done = OpenOnDrop(auth_done);
                                auth_gate.wait().await;
                                Err(Error::ProxyAuth)
                            }
                        }
                    }
                },
            ));

            assert!(poll_once(race.as_mut()).is_pending());
            wait_for_ready_submission(&ok_gate, &ok_done).await;
            wait_for_ready_submission(&auth_gate, &auth_done).await;

            let error = race.await.unwrap_err();
            assert!(matches!(error, Error::ProxyAuth), "{error:?}");
            assert_eq!(dropped.load(Ordering::SeqCst), 2);
        });
    }

    #[test]
    fn conflicting_reserved_ip_first_valid_ip_second_fails_closed_and_drains_loser() {
        run_async(async {
            // (c1) Primary reserved IP submits first, backup valid IP submits second.
            let (outcome, submitted, dropped) = run_scripted_race(
                PRIMARY_FAKE_IP_JSON,
                BACKUP_PUBLIC_JSON,
                ReleaseOrder::PrimaryThenBackup,
            )
            .await;
            let error = outcome.unwrap_err();
            assert_eq!(submitted, 2);
            assert_eq!(dropped, 2);
            assert!(
                matches!(error, Error::DnsHijackFakeIp(ip) if ip == "198.18.0.1".parse::<IpAddr>().unwrap()),
                "{error:?}"
            );

            // (c2) Backup reserved IP submits first, primary valid IP submits second.
            let (outcome, submitted, dropped) = run_scripted_race(
                PRIMARY_PUBLIC_JSON,
                BACKUP_FAKE_IP_JSON,
                ReleaseOrder::BackupThenPrimary,
            )
            .await;
            let error = outcome.unwrap_err();
            assert_eq!(submitted, 2);
            assert_eq!(dropped, 2);
            assert!(
                matches!(error, Error::DnsHijackFakeIp(ip) if ip == "198.18.0.1".parse::<IpAddr>().unwrap()),
                "{error:?}"
            );

            // (c3) Reserved IP submits while valid-IP peer is still in flight; peer is aborted.
            let (outcome, submitted, dropped) = run_scripted_race(
                PRIMARY_FAKE_IP_JSON,
                BACKUP_PUBLIC_JSON,
                ReleaseOrder::PrimaryOnly,
            )
            .await;
            let error = outcome.unwrap_err();
            assert_eq!(submitted, 1);
            assert_eq!(dropped, 2);
            assert!(
                matches!(error, Error::DnsHijackFakeIp(ip) if ip == "198.18.0.1".parse::<IpAddr>().unwrap()),
                "{error:?}"
            );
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

    #[test]
    fn dual_ready_same_ip_reconciles_timezone_by_selected_country() {
        run_async(async {
            // Primary has valid JP country_code but missing timezone; backup has matching JP + Asia/Tokyo.
            const PRIMARY_NO_TZ: &[u8] = br#"{"success":true,"ip":"8.8.4.4","city":"Tokyo","country":"Japan","country_code":"JP","connection":{"isp":"Primary JP ISP"}}"#;
            const BACKUP_WITH_TZ: &[u8] = br#"{"ip":"8.8.4.4","city":"Tokyo","country":"JP","org":"Backup JP ISP","timezone":"Asia/Tokyo"}"#;
            let (outcome, submitted, dropped) = run_scripted_race(
                PRIMARY_NO_TZ,
                BACKUP_WITH_TZ,
                ReleaseOrder::PrimaryThenBackup,
            )
            .await;
            let result = outcome.unwrap();
            assert_eq!(submitted, 2);
            assert_eq!(dropped, 2);
            assert_eq!(result.isp, "Primary JP ISP");
            assert_eq!(result.country_code.as_deref(), Some("JP"));
            assert_eq!(result.timezone.as_deref(), Some("Asia/Tokyo"));

            // Primary has JP + Asia/Tokyo; backup reports US + America/Los_Angeles for same IP.
            // Selected primary's JP country keeps Asia/Tokyo.
            const PRIMARY_JP_TZ: &[u8] = br#"{"success":true,"ip":"8.8.4.4","city":"Tokyo","country":"Japan","country_code":"JP","connection":{"isp":"Primary JP ISP"},"timezone":{"id":"Asia/Tokyo"}}"#;
            const BACKUP_US_TZ: &[u8] = br#"{"ip":"8.8.4.4","city":"Portland","country":"US","org":"Backup US ISP","timezone":"America/Los_Angeles"}"#;
            let (outcome, _, _) = run_scripted_race(
                PRIMARY_JP_TZ,
                BACKUP_US_TZ,
                ReleaseOrder::PrimaryThenBackup,
            )
            .await;
            let result = outcome.unwrap();
            assert_eq!(result.country_code.as_deref(), Some("JP"));
            assert_eq!(result.timezone.as_deref(), Some("Asia/Tokyo"));
        });
    }
}
