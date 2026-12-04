use std::{
    fs, io,
    os::unix::fs::{FileTypeExt, MetadataExt},
    path::{Path, PathBuf},
    sync::Mutex,
    time::Duration,
};

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::{
    io::{AsyncWriteExt, BufReader},
    net::UnixStream,
    sync::{mpsc, oneshot, watch},
    task::JoinHandle,
    time::{Instant, sleep, timeout_at},
};

use crate::protocol::{IME_FOCUS_CHANGED, MAX_LINE, line, read_line};

const RECONNECT_MIN: Duration = Duration::from_millis(300);
const RECONNECT_MAX: Duration = Duration::from_secs(1);
const REQUEST_TIMEOUT: Duration = Duration::from_secs(2);
const MAX_BRIDGE_LINE: usize = 4096;
const REQUEST_QUEUE: usize = 8;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct ImeState {
    pub available: bool,
    pub active: bool,
    pub password: bool,
    pub generation: u64,
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}

struct PendingRequest {
    message: Value,
    deadline: Instant,
    reply: oneshot::Sender<io::Result<()>>,
}

pub(crate) struct ImeBridge {
    connection: watch::Receiver<Option<mpsc::Sender<PendingRequest>>>,
    state: watch::Receiver<ImeState>,
    request_timeout: Duration,
    task: JoinHandle<()>,
}

impl ImeBridge {
    pub(crate) fn new(socket_path: PathBuf, expected_uid: u32) -> Self {
        Self::with_timings(
            socket_path,
            expected_uid,
            RECONNECT_MIN,
            RECONNECT_MAX,
            REQUEST_TIMEOUT,
        )
    }

    fn with_timings(
        socket_path: PathBuf,
        expected_uid: u32,
        reconnect_min: Duration,
        reconnect_max: Duration,
        request_timeout: Duration,
    ) -> Self {
        let (state_tx, state) = watch::channel(ImeState::default());
        let (connection_tx, connection) = watch::channel(None);
        let task = tokio::spawn(async move {
            let mut backoff = reconnect_min;
            let mut next_id = 1;
            loop {
                if let Ok(stream) = connect_verified(&socket_path, expected_uid).await {
                    backoff = reconnect_min;
                    let (requests, queue) = mpsc::channel(REQUEST_QUEUE);
                    connection_tx.send_replace(Some(requests));
                    publish(
                        &state_tx,
                        ImeState {
                            available: true,
                            ..ImeState::default()
                        },
                    );

                    serve_connection(stream, queue, &state_tx, &mut next_id).await;

                    connection_tx.send_replace(None);
                    publish(&state_tx, ImeState::default());
                }
                sleep(backoff).await;
                backoff = (backoff * 2).min(reconnect_max);
            }
        });
        Self {
            connection,
            state,
            request_timeout,
            task,
        }
    }

    pub(crate) fn is_available(&self) -> bool {
        self.state.borrow().available
    }

    pub(crate) fn state(&self) -> watch::Receiver<ImeState> {
        self.state.clone()
    }

    pub(crate) async fn preedit(
        &self,
        text: &str,
        cursor_begin: u32,
        cursor_end: u32,
        generation: u64,
    ) -> io::Result<()> {
        self.send_request(json!({
            "op": "ime_preedit",
            "text": text,
            "cursor_begin": cursor_begin,
            "cursor_end": cursor_end,
            "generation": generation,
        }))
        .await
    }

    pub(crate) async fn commit(&self, text: &str, generation: u64) -> io::Result<()> {
        self.send_request(json!({"op": "ime_commit", "text": text, "generation": generation}))
            .await
    }

    pub(crate) async fn reset(&self, generation: u64) -> io::Result<()> {
        self.send_request(json!({"op": "ime_reset", "generation": generation}))
            .await
    }

    async fn send_request(&self, message: Value) -> io::Result<()> {
        let sender = self.connection.borrow().clone().ok_or_else(unavailable)?;
        let deadline = Instant::now() + self.request_timeout;
        let (reply, response) = oneshot::channel();
        timeout_at(deadline, async {
            sender
                .send(PendingRequest {
                    message,
                    deadline,
                    reply,
                })
                .await
                .map_err(|_| unavailable())?;
            response.await.map_err(|_| unavailable())?
        })
        .await
        .map_err(|_| timed_out())?
    }
}

impl Drop for ImeBridge {
    fn drop(&mut self) {
        self.task.abort();
    }
}

async fn connect_verified(path: &Path, expected_uid: u32) -> io::Result<UnixStream> {
    validate_socket_path(path, expected_uid)?;
    let stream = UnixStream::connect(path).await?;
    if stream.peer_cred()?.uid() != expected_uid {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "IME bridge peer uid mismatch",
        ));
    }
    Ok(stream)
}

async fn serve_connection(
    stream: UnixStream,
    mut requests: mpsc::Receiver<PendingRequest>,
    state: &watch::Sender<ImeState>,
    next_id: &mut u64,
) {
    let (reader, mut writer) = stream.into_split();
    let inflight: Mutex<Option<(String, oneshot::Sender<io::Result<()>>)>> = Mutex::new(None);

    // Keep reading state and EOF while waiting for the host or a command reply.
    let read = async {
        let mut reader = BufReader::new(reader);
        let mut buffer = Vec::new();
        while matches!(
            read_line(&mut reader, &mut buffer, MAX_BRIDGE_LINE).await,
            Ok(true)
        ) {
            let Ok(value) = serde_json::from_slice::<Value>(&buffer) else {
                continue;
            };
            if value["event"] == "ime_state" {
                if let Ok(mut next) = serde_json::from_value::<ImeState>(value) {
                    if !next.available {
                        next = ImeState::default();
                    } else if !next.active || next.password {
                        next.generation = 0;
                    }
                    publish(state, next);
                }
            } else {
                let mut pending = inflight.lock().expect("IME response lock");
                if pending
                    .as_ref()
                    .is_some_and(|(id, _)| value["id"].as_str() == Some(id))
                {
                    if let Some((_, ack)) = pending.take() {
                        // Only the known focus error may cross the bridge.
                        let reply = if value["ok"].as_bool() == Some(true) {
                            Ok(())
                        } else if value["error"].as_str() == Some(IME_FOCUS_CHANGED) {
                            Err(io::Error::other(IME_FOCUS_CHANGED))
                        } else {
                            Err(io::Error::other("IME bridge request failed"))
                        };
                        let _ = ack.send(reply);
                    }
                }
            }
        }
    };

    let write = async {
        while let Some(mut req) = requests.recv().await {
            if req.reply.is_closed() || req.deadline <= Instant::now() {
                continue;
            }

            let id = next_id.to_string();
            *next_id += 1;
            req.message["id"] = json!(id);
            let Ok(payload) = line(&req.message, MAX_LINE) else {
                let _ = req
                    .reply
                    .send(Err(io::Error::other("invalid IME bridge request")));
                continue;
            };
            let (ack_tx, ack_rx) = oneshot::channel();
            *inflight.lock().expect("IME response lock") = Some((id, ack_tx));
            let result = timeout_at(req.deadline, async {
                writer
                    .write_all(&payload)
                    .await
                    .map_err(|_| unavailable())?;
                ack_rx.await.map_err(|_| unavailable())
            })
            .await
            .unwrap_or_else(|_| Err(timed_out()));

            // Abandon this connection if a frame was only partially written or
            // was never acknowledged. Pending commands do not cross a reconnect.
            let disconnect = result.is_err();
            let _ = req.reply.send(result.and_then(|reply| reply));
            if disconnect {
                break;
            }
        }
    };

    tokio::select! {
        _ = read => {}
        _ = write => {}
    }
}

fn publish(state: &watch::Sender<ImeState>, next: ImeState) {
    state.send_if_modified(|current| {
        if *current == next {
            return false;
        }
        *current = next;
        true
    });
}

fn unavailable() -> io::Error {
    io::Error::new(io::ErrorKind::NotConnected, "IME bridge unavailable")
}

fn timed_out() -> io::Error {
    io::Error::new(io::ErrorKind::TimedOut, "IME bridge request timed out")
}

fn validate_socket_path(socket_path: &Path, expected_uid: u32) -> io::Result<()> {
    let parent = socket_path.parent().ok_or_else(|| {
        io::Error::new(io::ErrorKind::InvalidInput, "IME socket path has no parent")
    })?;
    let unsafe_dir = || {
        io::Error::new(
            io::ErrorKind::PermissionDenied,
            "unsafe IME socket directory",
        )
    };
    if !socket_path.is_absolute() {
        return Err(unsafe_dir());
    }
    let mut ancestors: Vec<_> = parent.ancestors().skip(1).collect();
    while let Some(ancestor) = ancestors.pop() {
        let metadata = fs::symlink_metadata(ancestor)?;
        let sticky_root = metadata.uid() == 0 && metadata.mode() & 0o1000 != 0;
        if !metadata.is_dir()
            || metadata.uid() != 0 && metadata.uid() != expected_uid
            || metadata.mode() & 0o022 != 0 && !sticky_root
        {
            return Err(unsafe_dir());
        }
    }
    let dir = fs::symlink_metadata(parent)?;
    if !dir.is_dir() || dir.uid() != expected_uid || dir.mode() & 0o077 != 0 {
        return Err(unsafe_dir());
    }

    let socket = fs::symlink_metadata(socket_path)?;
    if !socket.file_type().is_socket() || socket.uid() != expected_uid || socket.mode() & 0o077 != 0
    {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "unsafe IME socket",
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        os::unix::fs::{DirBuilderExt, PermissionsExt, symlink},
        sync::atomic::{AtomicU64, Ordering},
    };
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt, BufReader},
        net::UnixListener,
        time::timeout,
    };

    struct TempDir {
        path: PathBuf,
    }

    impl TempDir {
        fn new(tag: &str) -> io::Result<Self> {
            static SEQ: AtomicU64 = AtomicU64::new(1);
            let n = SEQ.fetch_add(1, Ordering::Relaxed);
            // Keep path short so Unix socket sun_path fits within macOS 104-byte limit.
            let path =
                fs::canonicalize("/tmp")?.join(format!("cch-ime-{tag}-{}-{n}", std::process::id()));
            fs::DirBuilder::new().mode(0o700).create(&path)?;
            Ok(Self { path })
        }

        fn uid(&self) -> u32 {
            fs::metadata(&self.path).unwrap().uid()
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.path);
        }
    }

    fn bind_secure_socket(path: &Path) -> io::Result<UnixListener> {
        let listener = UnixListener::bind(path)?;
        fs::set_permissions(path, fs::Permissions::from_mode(0o600))?;
        Ok(listener)
    }

    #[tokio::test]
    async fn connects_receives_ime_state_and_forwards_requests() {
        let tmp = TempDir::new("ok").unwrap();
        let sock_path = tmp.path.join("ime.sock");
        let listener = bind_secure_socket(&sock_path).unwrap();

        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            stream
                .write_all(
                    br#"{"event":"ime_state","available":true,"active":true,"password":false,"generation":37,"x":420,"y":680,"width":2,"height":20}"#,
                )
                .await
                .unwrap();
            stream.write_all(b"\n").await.unwrap();
            stream.flush().await.unwrap();

            let (rd, mut wr) = stream.into_split();
            let mut reader = BufReader::new(rd);
            let mut line_buf = Vec::new();

            // 1. ime_preedit -> ok
            assert!(
                read_line(&mut reader, &mut line_buf, MAX_LINE)
                    .await
                    .unwrap()
            );
            let req1: Value = serde_json::from_slice(&line_buf).unwrap();
            assert_eq!(req1["op"], "ime_preedit");
            assert_eq!(req1["text"], "nihao");
            assert_eq!(req1["cursor_begin"], 0);
            assert_eq!(req1["cursor_end"], 5);
            assert_eq!(req1["generation"], 37);
            wr.write_all(&line(&json!({"id": req1["id"], "ok": true}), MAX_LINE).unwrap())
                .await
                .unwrap();

            // 2. ime_commit -> ok
            assert!(
                read_line(&mut reader, &mut line_buf, MAX_LINE)
                    .await
                    .unwrap()
            );
            let req2: Value = serde_json::from_slice(&line_buf).unwrap();
            assert_eq!(req2["op"], "ime_commit");
            assert_eq!(req2["text"], "你好");
            assert_eq!(req2["generation"], 37);
            wr.write_all(&line(&json!({"id": req2["id"], "ok": true}), MAX_LINE).unwrap())
                .await
                .unwrap();

            for (id, generation, error) in [
                ("3", 36, Some(IME_FOCUS_CHANGED)),
                ("4", 37, None),
                ("5", 37, Some("secret-leak-probe")),
            ] {
                assert!(
                    read_line(&mut reader, &mut line_buf, MAX_LINE)
                        .await
                        .unwrap()
                );
                let req: Value = serde_json::from_slice(&line_buf).unwrap();
                assert_eq!(req["op"], "ime_reset");
                assert_eq!(req["id"], id);
                assert_eq!(req["generation"], generation);
                wr.write_all(
                    &line(
                        &json!({"id": id, "ok": error.is_none(), "error": error}),
                        MAX_LINE,
                    )
                    .unwrap(),
                )
                .await
                .unwrap();
            }

            // Keep socket open until test drops client.
            let mut sink = [0u8; 8];
            let _ = reader.read(&mut sink).await;
        });

        let bridge = ImeBridge::with_timings(
            sock_path,
            tmp.uid(),
            Duration::from_millis(20),
            Duration::from_millis(80),
            Duration::from_secs(1),
        );
        let mut rx = bridge.state();
        timeout(Duration::from_secs(2), async {
            while !rx.borrow().active {
                rx.changed().await.unwrap();
            }
        })
        .await
        .unwrap();

        let state = *rx.borrow();
        assert_eq!(
            state,
            ImeState {
                available: true,
                active: true,
                password: false,
                generation: 37,
                x: 420,
                y: 680,
                width: 2,
                height: 20,
            }
        );
        assert!(bridge.is_available());

        bridge.preedit("nihao", 0, 5, 37).await.unwrap();
        bridge.commit("你好", 37).await.unwrap();
        let err = bridge.reset(36).await.unwrap_err();
        assert_eq!(err.to_string(), IME_FOCUS_CHANGED);
        bridge.reset(37).await.unwrap();
        let err = bridge.reset(37).await.unwrap_err();
        assert_eq!(err.to_string(), "IME bridge request failed");

        drop(bridge);
        timeout(Duration::from_secs(2), server)
            .await
            .expect("dropping the client must close the socket")
            .unwrap();
    }

    #[tokio::test]
    async fn ignores_unmatched_replies_and_disconnects_on_timeout() {
        let tmp = TempDir::new("timeout").unwrap();
        let sock_path = tmp.path.join("ime.sock");
        let listener = bind_secure_socket(&sock_path).unwrap();
        let bridge = ImeBridge::with_timings(
            sock_path,
            tmp.uid(),
            Duration::from_secs(1),
            Duration::from_secs(1),
            Duration::from_millis(100),
        );
        let server = async {
            let (stream, _) = listener.accept().await.unwrap();
            let mut reader = BufReader::new(stream);
            let mut buffer = Vec::new();
            assert!(read_line(&mut reader, &mut buffer, MAX_LINE).await.unwrap());
            reader
                .get_mut()
                .write_all(b"{\"id\":\"77\",\"ok\":true}\n")
                .await
                .unwrap();
            assert!(!read_line(&mut reader, &mut buffer, MAX_LINE).await.unwrap());
        };
        let client = async {
            let mut state = bridge.state();
            state.wait_for(|s| s.available).await.unwrap();
            let error = bridge.commit("text", 1).await.unwrap_err();
            assert_eq!(error.kind(), io::ErrorKind::TimedOut);
            assert_eq!(error.to_string(), "IME bridge request timed out");
            state.wait_for(|s| !s.available).await.unwrap();
        };
        timeout(Duration::from_secs(2), async {
            tokio::join!(server, client)
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn disconnect_resets_state_and_reconnect_restores_availability() {
        let tmp = TempDir::new("reconn").unwrap();
        let sock_path = tmp.path.join("ime.sock");
        let listener = bind_secure_socket(&sock_path).unwrap();

        let bridge = ImeBridge::with_timings(
            sock_path.clone(),
            tmp.uid(),
            Duration::from_millis(20),
            Duration::from_millis(60),
            Duration::from_millis(500),
        );
        let mut rx = bridge.state();

        // First connection: send active state, then close immediately.
        let (mut s1, _) = listener.accept().await.unwrap();
        s1.write_all(
            br#"{"event":"ime_state","available":true,"active":true,"password":false,"generation":38,"x":10,"y":20,"width":2,"height":18}"#,
        )
        .await
        .unwrap();
        s1.write_all(b"\n").await.unwrap();
        s1.flush().await.unwrap();

        timeout(Duration::from_secs(2), async {
            while !rx.borrow().active {
                rx.changed().await.unwrap();
            }
        })
        .await
        .unwrap();

        assert_eq!(rx.borrow().generation, 38);
        drop(s1);

        // Must reset to ImeState::default() (available: false).
        timeout(Duration::from_secs(2), async {
            while rx.borrow().available {
                rx.changed().await.unwrap();
            }
        })
        .await
        .unwrap();
        assert_eq!(*rx.borrow(), ImeState::default());
        assert_eq!(rx.borrow().generation, 0);
        assert!(!bridge.is_available());

        // While disconnected, requests fail immediately with static error.
        let err = bridge.commit("绝不泄露", 38).await.unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::NotConnected);
        assert_eq!(err.to_string(), "IME bridge unavailable");
        assert!(!err.to_string().contains("绝不泄露"));

        // Second connection: reconnect restores available=true and handles commands.
        let (mut s2, _) = timeout(Duration::from_secs(2), listener.accept())
            .await
            .unwrap()
            .unwrap();
        timeout(Duration::from_secs(2), async {
            while !rx.borrow().available {
                rx.changed().await.unwrap();
            }
        })
        .await
        .unwrap();
        assert!(bridge.is_available());
        assert_eq!(rx.borrow().generation, 0);

        s2.write_all(
            b"{\"event\":\"ime_state\",\"available\":true,\"active\":true,\"password\":false,\"generation\":39,\"x\":0,\"y\":0,\"width\":0,\"height\":0}\n",
        )
        .await
        .unwrap();
        timeout(Duration::from_secs(2), rx.wait_for(|state| state.active))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(rx.borrow().generation, 39);

        let (rd, mut wr) = s2.split();
        let mut reader = BufReader::new(rd);
        let (commit_res, server_res) = tokio::join!(bridge.commit("恢复", 39), async {
            let mut buf = Vec::new();
            assert!(read_line(&mut reader, &mut buf, MAX_LINE).await.unwrap());
            let req: Value = serde_json::from_slice(&buf).unwrap();
            assert_eq!(req["op"], "ime_commit");
            assert_eq!(req["text"], "恢复");
            assert_eq!(req["generation"], 39);
            wr.write_all(&line(&json!({"id": req["id"], "ok": true}), MAX_LINE).unwrap())
                .await
                .unwrap();
            wr.flush().await.unwrap();
        });
        commit_res.unwrap();
        let _ = server_res;
    }

    #[tokio::test]
    async fn rejects_symlinks_wrong_uid_and_insecure_permissions() {
        let tmp = TempDir::new("sec").unwrap();
        let uid = tmp.uid();

        // 1. Insecure directory mode (0755)
        let bad_dir = tmp.path.join("bad_dir");
        fs::create_dir(&bad_dir).unwrap();
        fs::set_permissions(&bad_dir, fs::Permissions::from_mode(0o755)).unwrap();
        let bad_dir_sock = bad_dir.join("ime.sock");
        let _l1 = bind_secure_socket(&bad_dir_sock).unwrap();
        assert_eq!(
            validate_socket_path(&bad_dir_sock, uid).unwrap_err().kind(),
            io::ErrorKind::PermissionDenied
        );

        // 2. Symlink directory
        let real_dir = tmp.path.join("real_dir");
        fs::create_dir(&real_dir).unwrap();
        fs::set_permissions(&real_dir, fs::Permissions::from_mode(0o700)).unwrap();
        let real_sock = real_dir.join("ime.sock");
        let _l2 = bind_secure_socket(&real_sock).unwrap();
        let sym_dir = tmp.path.join("sym_dir");
        symlink(&real_dir, &sym_dir).unwrap();
        assert_eq!(
            validate_socket_path(&sym_dir.join("ime.sock"), uid)
                .unwrap_err()
                .kind(),
            io::ErrorKind::PermissionDenied
        );
        let nested = real_dir.join("nested");
        fs::DirBuilder::new().mode(0o700).create(&nested).unwrap();
        let _nested_listener = bind_secure_socket(&nested.join("ime.sock")).unwrap();
        assert_eq!(
            validate_socket_path(&sym_dir.join("nested/ime.sock"), uid)
                .unwrap_err()
                .kind(),
            io::ErrorKind::PermissionDenied
        );

        // 3. Symlink socket
        let sym_sock = real_dir.join("sym.sock");
        symlink(&real_sock, &sym_sock).unwrap();
        assert_eq!(
            validate_socket_path(&sym_sock, uid).unwrap_err().kind(),
            io::ErrorKind::PermissionDenied
        );

        // 4. Regular file instead of socket
        let reg_file = real_dir.join("regular");
        fs::write(&reg_file, b"").unwrap();
        fs::set_permissions(&reg_file, fs::Permissions::from_mode(0o600)).unwrap();
        assert_eq!(
            validate_socket_path(&reg_file, uid).unwrap_err().kind(),
            io::ErrorKind::PermissionDenied
        );

        // 5. Insecure socket permissions (0666 and 0640)
        for mode in [0o666, 0o640] {
            fs::set_permissions(&real_sock, fs::Permissions::from_mode(mode)).unwrap();
            assert_eq!(
                validate_socket_path(&real_sock, uid).unwrap_err().kind(),
                io::ErrorKind::PermissionDenied
            );
        }

        // 6. Wrong uid (uid + 1) even with 0700/0600
        fs::set_permissions(&real_sock, fs::Permissions::from_mode(0o600)).unwrap();
        assert!(validate_socket_path(&real_sock, uid).is_ok());
        assert_eq!(
            validate_socket_path(&real_sock, uid.saturating_add(1))
                .unwrap_err()
                .kind(),
            io::ErrorKind::PermissionDenied
        );

        // Ensure background ImeBridge stays unavailable when pointed at insecure socket.
        fs::set_permissions(&real_sock, fs::Permissions::from_mode(0o666)).unwrap();
        let prod_bridge = ImeBridge::new(real_sock.clone(), uid);
        let bridge = ImeBridge::with_timings(
            real_sock,
            uid,
            Duration::from_millis(15),
            Duration::from_millis(30),
            Duration::from_millis(100),
        );
        sleep(Duration::from_millis(60)).await;
        assert!(!prod_bridge.is_available());
        assert!(!bridge.is_available());
    }
}
