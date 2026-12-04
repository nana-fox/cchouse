use std::{
    fs, io,
    os::unix::fs::{FileTypeExt, MetadataExt, PermissionsExt, chown},
    path::Path,
    sync::{Arc, Mutex},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use serde_json::{Value, json};
use tokio::{
    io::{AsyncRead, AsyncWrite, AsyncWriteExt, BufReader, split},
    net::{UnixListener, UnixStream},
    sync::{Semaphore, broadcast, mpsc, watch},
    time::timeout,
};

use super::{
    chromium_pause::DEFAULT_PAUSE_TTL_SECS,
    desktop::{Desktop, Geometry},
    ime::{ImeBridge, ImeState},
    scroll::ScrollDevice,
    user::{GuestUser, Spawn, bounded_output},
};
use crate::{
    claude, clock,
    protocol::{
        MAX_LINE, MAX_URL, OPEN_URL_SOCKET, OpenUrl, Operation, Request, invalid, line, read_line,
    },
};

pub(crate) struct Control {
    desktop: Arc<Desktop>,
    ime: Arc<ImeBridge>,
    started: Instant,
    scroll: Mutex<Option<ScrollDevice>>,
}

impl Control {
    pub(crate) fn new(user: Arc<GuestUser>) -> io::Result<Self> {
        let ime = Arc::new(ImeBridge::new(
            user.home.join(".cache/cchouse-ime/ime.sock"),
            user.uid(),
        ));
        Ok(Self {
            desktop: Desktop::new(user)?,
            ime,
            started: Instant::now(),
            scroll: Mutex::new(ScrollDevice::open().ok()),
        })
    }

    pub(crate) async fn serve(
        self: Arc<Self>,
        stream: impl AsyncRead + AsyncWrite + Unpin + Send + 'static,
    ) -> io::Result<()> {
        let (reader, writer) = split(stream);
        let (responses, rx) = mpsc::channel(8);
        let mut output = tokio::spawn(write_output(
            writer,
            rx,
            self.desktop.events.subscribe(),
            self.desktop.ready.subscribe(),
            self.ime.state(),
        ));
        tokio::select! {
            result = self.requests(BufReader::new(reader), responses) => {
                if result.is_err() { output.abort(); return result; }
                output.await.map_err(io::Error::other)?
            }
            result = &mut output => result.map_err(io::Error::other)?,
        }
    }

    async fn requests<R: AsyncRead + Unpin>(
        &self,
        mut reader: BufReader<R>,
        responses: mpsc::Sender<Vec<u8>>,
    ) -> io::Result<()> {
        let mut bytes = Vec::new();
        while read_line(&mut reader, &mut bytes, MAX_LINE).await? {
            let message: Value =
                serde_json::from_slice(&bytes).map_err(|_| invalid("invalid request JSON"))?;
            let id = message["id"]
                .as_str()
                .ok_or_else(|| invalid("missing request id"))?
                .to_owned();
            let response = match serde_json::from_value::<Request>(message) {
                Ok(request) => self.respond(request).await,
                Err(_) => json!({"id": id, "ok": false, "error": "invalid operation or arguments"}),
            };
            responses
                .send(line(&response, MAX_LINE)?)
                .await
                .map_err(|_| io::Error::new(io::ErrorKind::BrokenPipe, "control channel closed"))?;
        }
        Ok(())
    }

    async fn respond(&self, request: Request) -> Value {
        let mut response = match self.operation(request.operation).await {
            Ok(mut value) => {
                value["ok"] = json!(true);
                value
            }
            Err(error) => json!({"ok": false, "error": error.to_string()}),
        };
        response["id"] = json!(request.id);
        response
    }

    async fn operation(&self, operation: Operation) -> io::Result<Value> {
        operation.validate()?;
        match operation {
            Operation::Ping => {
                return Ok(ping(
                    self.desktop.ready.borrow().is_some(),
                    self.ime.is_available(),
                    self.started.elapsed().as_millis() as u64,
                ));
            }
            Operation::ClipboardSet { text } => self.desktop.set(text).await?,
            Operation::PasteText { text } => Arc::clone(&self.desktop).paste(text).await?,
            Operation::OpenUrl { url } => self.desktop.open_url(&url)?,
            Operation::Scroll { dx, dy } => {
                let mut device = self
                    .scroll
                    .lock()
                    .map_err(|_| invalid("scroll unavailable"))?;
                let wheel = device
                    .as_mut()
                    .ok_or_else(|| invalid("scroll unavailable"))?;
                wheel.scroll(dx, dy)?;
            }
            Operation::DisplayScale { scale } => {
                let mut command = self
                    .desktop
                    .user
                    .command("/usr/local/bin/cch-set-display-scale", Spawn::default())?;
                command.arg(scale.to_string());
                let (status, _) = bounded_output(command, 4096, Duration::from_secs(3))
                    .await
                    .map_err(|_| invalid("display scale helper unavailable"))?;
                if !status.success() {
                    return Err(invalid("could not update display scale"));
                }
            }
            Operation::SyncTime { unix_secs } => {
                return Ok(json!({"adjusted": clock::sync_time(unix_secs)?}));
            }
            Operation::DropCaches => {
                tokio::task::spawn_blocking(|| {
                    // SAFETY: sync() takes no pointer arguments.
                    unsafe { libc::sync() };
                    fs::write("/proc/sys/vm/drop_caches", b"2\n")
                })
                .await
                .map_err(io::Error::other)??;
            }
            Operation::ClaudeStatus => return Ok(claude_status(&self.desktop.user).await),
            Operation::ImePreedit {
                text,
                cursor_begin,
                cursor_end,
                generation,
            } => {
                self.ime
                    .preedit(&text, cursor_begin, cursor_end, generation)
                    .await?;
            }
            Operation::ImeCommit { text, generation } => {
                self.ime.commit(&text, generation).await?;
            }
            Operation::ImeReset { generation } => {
                self.ime.reset(generation).await?;
            }
            Operation::ChromiumPause { ttl_secs } => {
                return self
                    .desktop
                    .chromium_pause
                    .pause(ttl_secs.unwrap_or(DEFAULT_PAUSE_TTL_SECS))
                    .await;
            }
            Operation::ChromiumResume { lease_token } => {
                self.desktop.chromium_pause.resume(&lease_token).await?;
            }
        }
        Ok(json!({}))
    }

    pub(crate) async fn serve_open_url(self: Arc<Self>, listener: UnixListener) -> io::Result<()> {
        let slots = Arc::new(Semaphore::new(8));
        loop {
            let (stream, _) = listener.accept().await?;
            if !stream
                .peer_cred()
                .is_ok_and(|cred| cred.uid() == self.desktop.user.uid())
            {
                continue;
            }
            let Ok(slot) = Arc::clone(&slots).try_acquire_owned() else {
                continue;
            };
            let control = Arc::clone(&self);
            tokio::spawn(async move {
                let _slot = slot;
                let _ = timeout(Duration::from_secs(4), control.open_from_guest(stream)).await;
            });
        }
    }

    async fn open_from_guest(&self, mut stream: UnixStream) -> io::Result<()> {
        let mut bytes = Vec::new();
        let ok = read_line(
            &mut BufReader::new(&mut stream),
            &mut bytes,
            2 * MAX_URL + 64,
        )
        .await?
            && match serde_json::from_slice::<OpenUrl>(&bytes) {
                Ok(request) if self.desktop.open_url(&request.url).is_ok() => {
                    let _ = self
                        .desktop
                        .events
                        .send(json!({"event": "oauth_url", "url": request.url}));
                    true
                }
                _ => false,
            };
        stream.write_all(&line(&json!({"ok": ok}), MAX_LINE)?).await
    }
}

async fn write_output<W: AsyncWrite + Unpin>(
    mut writer: W,
    mut responses: mpsc::Receiver<Vec<u8>>,
    mut events: broadcast::Receiver<Value>,
    mut ready: watch::Receiver<Option<Geometry>>,
    mut ime_state: watch::Receiver<ImeState>,
) -> io::Result<()> {
    let initial = *ready.borrow_and_update();
    if let Some(geometry) = initial {
        write_geometry(&mut writer, geometry).await?;
    }
    let initial_ime = *ime_state.borrow_and_update();
    if initial_ime.available {
        write_ime_state(&mut writer, initial_ime).await?;
    }
    loop {
        tokio::select! {
            biased;
            response = responses.recv() => {
                let Some(response) = response else { return writer.shutdown().await; };
                writer.write_all(&response).await?;
            }
            change = ready.changed() => {
                if change.is_err() { return Ok(()); }
                let geometry = *ready.borrow_and_update();
                if let Some(geometry) = geometry {
                    write_geometry(&mut writer, geometry).await?;
                }
            }
            change = ime_state.changed() => {
                if change.is_err() { return Ok(()); }
                let state = *ime_state.borrow_and_update();
                write_ime_state(&mut writer, state).await?;
            }
            event = events.recv() => match event {
                Ok(value) => writer.write_all(&line(&value, MAX_LINE)?).await?,
                Err(broadcast::error::RecvError::Lagged(_)) => {}
                Err(broadcast::error::RecvError::Closed) => return Ok(()),
            }
        }
    }
}

async fn write_geometry(
    writer: &mut (impl AsyncWrite + Unpin),
    geometry: Geometry,
) -> io::Result<()> {
    writer
        .write_all(&line(
            &json!({"event": "gui_ready", "width": geometry.width, "height": geometry.height}),
            MAX_LINE,
        )?)
        .await
}

async fn write_ime_state(
    writer: &mut (impl AsyncWrite + Unpin),
    state: ImeState,
) -> io::Result<()> {
    let mut event = json!(state);
    event["event"] = json!("ime_state");
    writer.write_all(&line(&event, MAX_LINE)?).await
}

pub(crate) fn bind_open_url(user: &GuestUser) -> io::Result<UnixListener> {
    let socket = Path::new(OPEN_URL_SOCKET);
    let parent = socket.parent().expect("fixed socket directory");
    fs::create_dir_all(parent)?;
    let dir = parent.symlink_metadata()?;
    // SAFETY: geteuid() has no preconditions.
    let uid = unsafe { libc::geteuid() };
    if !dir.is_dir() || dir.uid() != uid || dir.mode() & 0o022 != 0 {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "unsafe guest socket directory",
        ));
    }
    match socket.symlink_metadata() {
        Ok(existing) if existing.file_type().is_socket() && existing.uid() == user.uid() => {
            match std::os::unix::net::UnixStream::connect(socket) {
                Ok(_) => {
                    return Err(io::Error::new(
                        io::ErrorKind::AddrInUse,
                        "browser socket is active",
                    ));
                }
                Err(error) if error.kind() == io::ErrorKind::ConnectionRefused => {
                    fs::remove_file(socket)?
                }
                Err(error) => return Err(error),
            }
        }
        Ok(_) => {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "unsafe browser socket path",
            ));
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => return Err(error),
    }
    let listener = UnixListener::bind(socket)?;
    fs::set_permissions(socket, fs::Permissions::from_mode(0o600))?;
    chown(socket, Some(user.uid()), Some(user.gid()))?;
    Ok(listener)
}

async fn claude_status(user: &GuestUser) -> Value {
    let rate_cache = std::env::var_os("CCH_RATE_CACHE").map_or_else(
        || user.home.join(".claude/cchouse-rate-limits.json"),
        std::path::PathBuf::from,
    );
    let local_json = user.home.join(".claude.json");
    let (auth, fallback, cache) = tokio::join!(
        read_auth_command(user),
        read_guest_json(user, &local_json),
        read_guest_json(user, &rate_cache)
    );
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    claude::status(auth, fallback, cache, now)
}

async fn read_auth_command(user: &GuestUser) -> Option<Value> {
    let mut command = user
        .command(
            "claude",
            Spawn {
                offline: true,
                ..Spawn::default()
            },
        )
        .ok()?;
    command
        .args(["auth", "status", "--json"])
        .env("CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1");
    let (_, text) = bounded_output(command, 64 * 1024, Duration::from_secs(2))
        .await
        .ok()?;
    serde_json::from_slice(&text).ok()
}

fn ping(gui_ready: bool, ime_bridge: bool, uptime_ms: u64) -> Value {
    json!({
        "version": env!("CARGO_PKG_VERSION"),
        "build": option_env!("CCH_GUESTD_BUILD").unwrap_or("dev"),
        "gui_ready": gui_ready,
        "ime_bridge": ime_bridge,
        "uptime_ms": uptime_ms,
    })
}

async fn read_guest_json(user: &GuestUser, path: &Path) -> Option<Value> {
    // Drop to the guest identity before opening any user-controlled path (including symlinks).
    let mut command = user.command("/bin/cat", Spawn::default()).ok()?;
    command.arg("--").arg(path);
    let (status, text) = bounded_output(command, 1024 * 1024, Duration::from_secs(1))
        .await
        .ok()?;
    if !status.success() {
        return None;
    }
    serde_json::from_slice(&text).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ping_reports_the_compile_time_build_or_dev() {
        let response = ping(true, true, 42);
        assert_eq!(
            response["build"],
            option_env!("CCH_GUESTD_BUILD").unwrap_or("dev")
        );
        assert_eq!(response["version"], env!("CARGO_PKG_VERSION"));
        assert_eq!(response["gui_ready"], true);
        assert_eq!(response["ime_bridge"], true);
        assert_eq!(response["uptime_ms"], 42);
    }

    #[tokio::test]
    async fn control_output_sends_initial_ime_state_and_disconnect() {
        let (writer, reader) = tokio::io::duplex(512);
        let (responses, response_rx) = mpsc::channel(1);
        let (_events, event_rx) = broadcast::channel(1);
        let (_ready, ready_rx) = watch::channel(None);
        let initial = ImeState {
            available: true,
            active: true,
            generation: 37,
            x: 420,
            y: 680,
            width: 2,
            height: 20,
            ..ImeState::default()
        };
        let (ime, ime_rx) = watch::channel(initial);
        let output = tokio::spawn(write_output(
            writer,
            response_rx,
            event_rx,
            ready_rx,
            ime_rx,
        ));
        let mut reader = BufReader::new(reader);
        let mut buffer = Vec::new();

        timeout(Duration::from_secs(2), async {
            assert!(read_line(&mut reader, &mut buffer, MAX_LINE).await.unwrap());
            let event: Value = serde_json::from_slice(&buffer).unwrap();
            assert_eq!(event["event"], "ime_state");
            assert_eq!(event["generation"], 37);
            assert!(event.get("id").is_none());
            assert_eq!(serde_json::from_value::<ImeState>(event).unwrap(), initial);

            ime.send_replace(ImeState::default());
            assert!(read_line(&mut reader, &mut buffer, MAX_LINE).await.unwrap());
            let event: Value = serde_json::from_slice(&buffer).unwrap();
            assert_eq!(event["event"], "ime_state");
            assert_eq!(event["generation"], 0);
            assert_eq!(
                serde_json::from_value::<ImeState>(event).unwrap(),
                ImeState::default()
            );

            drop(responses);
            output.await.unwrap().unwrap();
        })
        .await
        .unwrap();
    }
}
