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
    desktop::{Desktop, Geometry},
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
    started: Instant,
    scroll: Mutex<Option<ScrollDevice>>,
}

impl Control {
    pub(crate) fn new(user: Arc<GuestUser>) -> io::Result<Self> {
        Ok(Self {
            desktop: Desktop::new(user)?,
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
        match operation {
            Operation::Ping => {
                return Ok(ping(
                    self.desktop.ready.borrow().is_some(),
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
) -> io::Result<()> {
    let initial = *ready.borrow_and_update();
    if let Some(geometry) = initial {
        write_geometry(&mut writer, geometry).await?;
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

fn ping(gui_ready: bool, uptime_ms: u64) -> Value {
    json!({
        "version": env!("CARGO_PKG_VERSION"),
        "build": option_env!("CCH_GUESTD_BUILD").unwrap_or("dev"),
        "gui_ready": gui_ready,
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
        let response = ping(true, 42);
        assert_eq!(
            response["build"],
            option_env!("CCH_GUESTD_BUILD").unwrap_or("dev")
        );
        assert_eq!(response["version"], env!("CARGO_PKG_VERSION"));
        assert_eq!(response["gui_ready"], true);
        assert_eq!(response["uptime_ms"], 42);
    }
}
