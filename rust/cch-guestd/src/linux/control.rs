use std::{
    fs, io,
    os::unix::fs::{FileTypeExt, MetadataExt, PermissionsExt, chown},
    path::Path,
    sync::{Arc, Mutex, Weak},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use serde_json::{Value, json};
use tokio::{
    io::{AsyncRead, AsyncWrite, AsyncWriteExt, BufReader, split},
    net::{UnixListener, UnixStream},
    sync::{Semaphore, broadcast, mpsc, watch},
    task::JoinSet,
    time::timeout,
};

use super::{
    appearance::Appearance,
    browser_session,
    chromium_pause::DEFAULT_PAUSE_TTL_SECS,
    clipboard_image::Images,
    desktop::{Desktop, Geometry},
    desktop_apps,
    geo,
    ime::{ImeBridge, ImeState},
    plugins::{Manage, Supervisor, Sync as PluginSync, WebOpen},
    scroll::ScrollDevice,
    state::{self, GuestState},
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
    appearance: Appearance,
    apps: Arc<desktop_apps::Runtime>,
    state: Arc<GuestState>,
    ime: Arc<ImeBridge>,
    started: Instant,
    scroll: Mutex<Option<ScrollDevice>>,
    claude_status_run: Arc<Semaphore>,
    claude_status_slots: Arc<Semaphore>,
    images: Arc<tokio::sync::Mutex<Images>>,
}

impl Control {
    pub(crate) fn new(
        user: Arc<GuestUser>,
        state: Arc<GuestState>,
        maintenance: bool,
    ) -> io::Result<Self> {
        let ime = Arc::new(ImeBridge::new(
            if Path::new("/usr/local/bin/cch-x-session").is_file() {
                std::path::PathBuf::from(format!("/run/user/{}/cch-desktop/ime.sock", user.uid()))
            } else {
                user.home.join(".cache/cchouse-ime/ime.sock")
            },
            user.uid(),
        ));
        let desktop = Desktop::new(user)?;
        let apps = desktop_apps::Runtime::new(
            Arc::clone(&desktop.user),
            state.boot_id().into(),
            maintenance,
            Arc::clone(&state.plugins),
            Arc::clone(&desktop.chromium_pause),
        );
        Ok(Self {
            appearance: Appearance::new(Arc::clone(&desktop.user), desktop.ready.subscribe()),
            desktop,
            apps,
            state,
            ime,
            started: Instant::now(),
            scroll: Mutex::new(ScrollDevice::open().ok()),
            claude_status_run: Arc::new(Semaphore::new(1)),
            claude_status_slots: Arc::new(Semaphore::new(2)),
            images: Arc::default(),
        })
    }

    pub(crate) async fn serve(
        self: Arc<Self>,
        stream: impl AsyncRead + AsyncWrite + Unpin + Send + 'static,
    ) -> io::Result<()> {
        let (reader, writer) = split(stream);
        let (responses, rx) = mpsc::channel(8);
        let desktop = desktop_apps::Connection::new(Arc::clone(&self.apps))?;
        self.appearance.replay();
        let output = write_output(
            writer,
            rx,
            self.desktop.events.subscribe(),
            self.state.plugins.subscribe(),
            self.desktop.ready.subscribe(),
            self.ime.state(),
            Some(DesktopEvents {
                connection: Arc::downgrade(&desktop),
                events: desktop.receiver(),
            }),
        );
        let requests = Self::requests(
            BufReader::new(reader),
            responses,
            (&self.claude_status_run, &self.claude_status_slots),
            &self.state.plugins,
            (Some(desktop), Some(self.desktop.clone())),
            Supervisor::manage,
            |request| {
                let control = Arc::clone(&self);
                async move { control.respond(request).await }
            },
        );
        serve_connection(requests, output).await
    }

    async fn requests<
        R: AsyncRead + Unpin,
        Response: Future<Output = Value> + Send + 'static,
        Directory: Future<Output = Value> + Send + 'static,
    >(
        mut reader: BufReader<R>,
        responses: mpsc::Sender<io::Result<Vec<u8>>>,
        (claude_status_run, claude_status_slots): (&Arc<Semaphore>, &Arc<Semaphore>),
        plugins: &Arc<Supervisor>,
        (desktop, browser): (Option<Arc<desktop_apps::Connection>>, Option<Arc<Desktop>>),
        manage: impl Fn(Arc<Supervisor>, Manage) -> Directory,
        respond: impl Fn(Request) -> Response,
    ) -> io::Result<()> {
        let mut bytes = Vec::new();
        // Dropping the connection's tasks cancels both running and queued status requests.
        let mut status_tasks = JoinSet::new();
        // Slow reads must never hold response slots needed by ping and sync.
        let manage_slots = Arc::new(Semaphore::new(2));
        let mut export_pause = JoinSet::new();
        let mut web_open = JoinSet::new();
        let mut scale_reply: Option<(String, std::pin::Pin<Box<Response>>)> = None;
        let desktop = desktop.map(|connection| {
            let (sender, mut inbox) = mpsc::channel::<DesktopRequest>(4);
            let responses = responses.clone();
            let worker = Arc::clone(&connection);
            tokio::spawn(async move {
                while let Some(request) = inbox.recv().await {
                    if inbox.is_closed() {
                        break;
                    }
                    let (reply, work) = worker
                        .request(&request.id, &request.bytes, request.policy)
                        .await;
                    let sent = responses.send(line(&reply, MAX_LINE)).await;
                    if let Some(work) = work {
                        worker.accepted(work);
                    }
                    if sent.is_err() {
                        break;
                    }
                }
            });
            DesktopLane { sender, connection }
        });
        loop {
            // Poll the scale request in wire order, but keep reading controls while
            // it awaits application. Keep a partial read alive across a reply.
            let has_line = {
                let read = read_line(&mut reader, &mut bytes, MAX_LINE);
                tokio::pin!(read);
                if let Some((_, reply)) = &mut scale_reply {
                    tokio::select! {
                        biased;
                        value = reply => {
                            scale_reply = None;
                            responses.send(line(&value, MAX_LINE)).await.map_err(|_| {
                                io::Error::new(io::ErrorKind::BrokenPipe, "control channel closed")
                            })?;
                            read.await?
                        }
                        result = &mut read => result?,
                    }
                } else {
                    read.await?
                }
            };
            if !has_line {
                break;
            }
            let message: Value =
                serde_json::from_slice(&bytes).map_err(|_| invalid("invalid request JSON"))?;
            let id = message["id"]
                .as_str()
                .ok_or_else(|| invalid("missing request id"))?
                .to_owned();
            if message["op"]
                .as_str()
                .is_some_and(|op| op.starts_with("desktop_"))
                && let Some(lane) = &desktop
            {
                // Keep desktop requests ordered without holding up legacy
                // control operations. Saturation closes the connection and
                // its launch gate rather than dropping a policy update.
                let bytes = if bytes.len() < desktop_apps::MAX_FRAME {
                    bytes.clone()
                } else {
                    Vec::new()
                };
                lane.sender
                    .try_send(DesktopRequest {
                        id,
                        bytes,
                        policy: message["op"] == "desktop_policy",
                    })
                    .map_err(|_| io::Error::other("desktop request queue unavailable"))?;
                continue;
            }
            if message["op"] == "plugin_web_open" {
                while web_open.try_join_next().is_some() {}
                let Some(request) = WebOpen::parse(&bytes) else {
                    responses
                        .send(line(
                            &json!({"id":"","ok":false,"code":"unavailable"}),
                            1024,
                        ))
                        .await
                        .map_err(|_| io::Error::other("control closed"))?;
                    continue;
                };
                if web_open.is_empty()
                    && let Some(browser) = browser.clone()
                {
                    let plugins = plugins.clone();
                    let responses = responses.clone();
                    web_open.spawn(async move {
                        let reply = plugins.open_web(request, browser).await;
                        let _ = responses.send(line(&reply, 1024)).await;
                    });
                } else {
                    let code = if browser.is_none() {
                        "unavailable"
                    } else {
                        "busy"
                    };
                    responses
                        .send(line(&json!({"id":id,"ok":false,"code":code}), 1024))
                        .await
                        .map_err(|_| io::Error::other("control closed"))?;
                }
                continue;
            }
            if message["op"] == "plugin_manage" {
                while status_tasks.try_join_next().is_some() {}
                let code = if let Some(request) = Manage::parse(&bytes, &message) {
                    if let Ok(slot) = manage_slots.clone().try_acquire_owned() {
                        let directory = manage(plugins.clone(), request);
                        let responses = responses.clone();
                        status_tasks.spawn(async move {
                            let _slot = slot;
                            let reply = directory.await;
                            let _ = responses.send(line(&reply, 65535)).await;
                        });
                        continue;
                    }
                    "unavailable"
                } else {
                    "invalid"
                };
                let safe_id = if id.len() <= 20 && id.bytes().all(|b| b.is_ascii_digit()) {
                    &id
                } else {
                    ""
                };
                responses
                    .send(line(&Supervisor::error(safe_id, code), 65535))
                    .await
                    .map_err(|_| {
                        io::Error::new(io::ErrorKind::BrokenPipe, "control channel closed")
                    })?;
                continue;
            }
            if message["op"] == "plugin_sync" {
                let admission = PluginSync::parse(&bytes).and_then(|request| {
                    let sync_slot = plugins.try_sync()?;
                    let response_slot =
                        responses.clone().try_reserve_owned().map_err(|_| "busy")?;
                    Ok((request, sync_slot, response_slot))
                });
                match admission {
                    Ok((request, sync_slot, response_slot)) => {
                        tokio::spawn(plugins.clone().reconcile(request, sync_slot, move |reply| {
                            response_slot.send(line(&reply, MAX_LINE));
                        }));
                    }
                    Err(code) => {
                        responses
                            .send(line(&Supervisor::error(&id, code), MAX_LINE))
                            .await
                            .map_err(|_| {
                                io::Error::new(io::ErrorKind::BrokenPipe, "control channel closed")
                            })?;
                    }
                }
                continue;
            }
            let response = match serde_json::from_value::<Request>(message) {
                Ok(request) if matches!(request.operation, Operation::ClaudeStatus) => {
                    while status_tasks.try_join_next().is_some() {}
                    if let Ok(slot) = Arc::clone(claude_status_slots).try_acquire_owned() {
                        let run = Arc::clone(claude_status_run);
                        let responses = responses.clone();
                        let response = respond(request);
                        status_tasks.spawn(async move {
                            let _slot = slot;
                            let permit = run.acquire().await.expect("status semaphore stays open");
                            let response = response.await;
                            drop(permit);
                            let _ = responses.send(line(&response, MAX_LINE)).await;
                        });
                        continue;
                    }
                    json!({"id": id, "ok": false, "error": "claude_status busy"})
                }
                // A controlled quit can outlast the host's desktop policy deadline.
                // Keep reading frames so a session change can close the launch gate.
                // One pause per connection, cancelled on disconnect (PauseRollback).
                Ok(request)
                    if matches!(request.operation, Operation::ChromiumPause { for_export: true, .. }) =>
                {
                    while export_pause.try_join_next().is_some() {}
                    if export_pause.is_empty() {
                        let responses = responses.clone();
                        let response = respond(request);
                        export_pause.spawn(async move {
                            let _ = responses.send(line(&response.await, MAX_LINE)).await;
                        });
                        continue;
                    }
                    json!({"id": id, "ok": false, "error": "browser_already_paused"})
                }
                Ok(request) if matches!(request.operation, Operation::DisplayScale { .. }) => {
                    let next = (id, Box::pin(respond(request)));
                    let Some((previous, _)) = scale_reply.replace(next) else {
                        continue;
                    };
                    json!({"id": previous, "ok": false, "error": "display_scale superseded"})
                }
                Ok(request) => respond(request).await,
                Err(_) => json!({"id": id, "ok": false, "error": "invalid operation or arguments"}),
            };
            responses
                .send(Ok(line(&response, MAX_LINE)?))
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
                let mut value = ping(
                    self.desktop.ready.borrow().is_some(),
                    self.ime.is_available(),
                    self.started.elapsed().as_millis() as u64,
                    &self.state,
                );
                value["chromium_prepare_poweroff"] = json!(true);
                self.apps.ping(&mut value);
                return Ok(value);
            }
            Operation::ClipboardSet { text } => self.desktop.set(text).await?,
            Operation::PasteText { text } => Arc::clone(&self.desktop).paste(text).await?,
            Operation::OpenUrl { url } => self.desktop.open_url(&url).await?,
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
            Operation::DisplayScale { scale } => self.appearance.scale(scale).await?,
            Operation::ColorScheme { scheme } => self.appearance.set(scheme)?,
            Operation::SyncTime { unix_secs } => {
                return Ok(json!({"adjusted": clock::sync_time(unix_secs)?}));
            }
            Operation::SyncGeo(request) => {
                let timezone = request.timezone;
                let target = timezone.clone();
                let result = tokio::task::spawn_blocking(move || geo::sync_timezone(&target))
                    .await
                    .map_err(|_| io::Error::other("sync_geo task failed"))??;
                return Ok(json!({
                    "timezone": timezone,
                    "changed": result.changed,
                }));
            }
            Operation::DropCaches => state::drop_caches().await?,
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
            Operation::ChromiumPreparePoweroff => {
                self.desktop.prepare_poweroff().await?;
            }
            Operation::ChromiumPause { ttl_secs, for_export } => {
                return self
                    .desktop
                    .chromium_pause
                    .pause(ttl_secs.unwrap_or(DEFAULT_PAUSE_TTL_SECS), for_export)
                    .await;
            }
            Operation::ChromiumResume { lease_token } => {
                self.desktop.chromium_pause.resume(&lease_token).await?;
            }
            Operation::ShareFenceBegin {
                guestd_boot_id,
                tx_id,
                generation,
            } => {
                return self
                    .state
                    .fence_begin(&guestd_boot_id, tx_id, generation)
                    .await;
            }
            Operation::ShareFenceCommit {
                guestd_boot_id,
                tx_id,
                generation,
                expected_shares,
            } => {
                return self
                    .state
                    .fence_commit(&guestd_boot_id, tx_id, generation, expected_shares)
                    .await;
            }
            Operation::SyncBinds(request) => return self.state.sync_binds(request).await,
            Operation::ClipboardImageBegin(request) => {
                self.images.lock().await.begin(request, &self.images);
            }
            Operation::ClipboardImageChunk(request) => self.images.lock().await.chunk(request)?,
            Operation::ClipboardImageCommit(request) => {
                let mut images = self.images.lock().await;
                let (bytes, ttl) = images.commit(&request.transfer_id)?;
                self.desktop.set_image_png(bytes, ttl).await?;
            }
            Operation::ClipboardImageClear(_) => {
                let mut images = self.images.lock().await;
                images.clear();
                self.desktop.clear_image().await?;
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

    async fn open_from_guest(&self, stream: UnixStream) -> io::Result<()> {
        handle_browser_open(stream, &self.desktop.events, async |url| {
            self.desktop.open_url(url).await
        })
        .await
    }
}

/// A generic BROWSER request is opened in the guest once. Only a successful handoff emits a
/// URL-free notice. Older hosts ignore it as an unknown event, without OAuth or extension effects.
async fn handle_browser_open(
    mut stream: UnixStream,
    events: &broadcast::Sender<Value>,
    open: impl AsyncFnOnce(&str) -> io::Result<()>,
) -> io::Result<()> {
    let mut bytes = Vec::new();
    let ok = read_line(
        &mut BufReader::new(&mut stream),
        &mut bytes,
        2 * MAX_URL + 64,
    )
    .await?
        && match serde_json::from_slice::<OpenUrl>(&bytes) {
            Ok(request) => open(&request.url).await.is_ok(),
            Err(_) => false,
        };
    if ok {
        let _ = events.send(json!({"event": "browser_opened"}));
    }
    stream.write_all(&line(&json!({"ok": ok}), MAX_LINE)?).await
}

struct DesktopRequest {
    id: String,
    bytes: Vec<u8>,
    policy: bool,
}

struct DesktopLane {
    sender: mpsc::Sender<DesktopRequest>,
    connection: Arc<desktop_apps::Connection>,
}

impl Drop for DesktopLane {
    fn drop(&mut self) {
        self.connection.disconnect();
    }
}

async fn serve_connection(
    requests: impl Future<Output = io::Result<()>>,
    output: impl Future<Output = io::Result<()>>,
) -> io::Result<()> {
    tokio::pin!(output);
    tokio::select! {
        result = requests => {
            result?;
            output.await
        }
        result = &mut output => result,
    }
}

async fn write_output<W: AsyncWrite + Unpin>(
    mut writer: W,
    mut responses: mpsc::Receiver<io::Result<Vec<u8>>>,
    mut events: broadcast::Receiver<Value>,
    mut plugin_events: broadcast::Receiver<Value>,
    mut ready: watch::Receiver<Option<Geometry>>,
    mut ime_state: watch::Receiver<ImeState>,
    mut desktop: Option<DesktopEvents>,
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
                writer.write_all(&response?).await?;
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
            },
            event = plugin_events.recv() => match event {
                Ok(value) => writer.write_all(&line(&value, MAX_LINE)?).await?,
                Err(broadcast::error::RecvError::Lagged(_)) => {
                    // Dropping a plugin event can hide an instance revocation.
                    // Close this subscriber so the host must ping and resync.
                    return Err(io::Error::other("plugin events lagged"));
                }
                Err(broadcast::error::RecvError::Closed) => return Ok(()),
            },
            event = desktop_event(&mut desktop) => {
                if let Some(value) = event? {
                    writer.write_all(&line(&value, MAX_LINE)?).await?;
                }
            }
        }
    }
}

struct DesktopEvents {
    connection: Weak<desktop_apps::Connection>,
    events: broadcast::Receiver<(String, Value)>,
}

async fn desktop_event(events: &mut Option<DesktopEvents>) -> io::Result<Option<Value>> {
    let Some(events) = events else {
        return std::future::pending().await;
    };
    match events.events.recv().await {
        Ok((token, event)) => {
            let current = events
                .connection
                .upgrade()
                .is_some_and(|connection| connection.matches(&token));
            Ok(current.then_some(event))
        }
        Err(_) => Err(io::Error::other("desktop events unavailable")),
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
    // Probes run concurrently so the worst case stays bounded by the 2 s auth command.
    let (auth, cache, browser) = tokio::join!(
        read_auth_command(user),
        read_guest_json(user, &rate_cache),
        browser_session::probe(user)
    );
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    claude::status(auth, cache, browser, now)
}

async fn read_auth_command(user: &GuestUser) -> Option<Value> {
    let mut command = user
        .command(
            "/usr/local/bin/claude",
            Spawn {
                offline: true,
                ..Spawn::default()
            },
        )
        .ok()?;
    command
        .args(["auth", "status", "--json"])
        .env("CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1");
    let (exit, text) = bounded_output(command, 64 * 1024, Duration::from_secs(2))
        .await
        .ok()?;
    auth_result(exit.code()?, &text)
}

fn auth_result(code: i32, text: &[u8]) -> Option<Value> {
    let auth = serde_json::from_slice(text).ok()?;
    // The managed launcher on existing disks synthesizes a bare false and
    // exits 0 if the binary is absent. That does not establish logout.
    match (code, claude::login_flag(&auth)?) {
        (0, true) | (1, false) => Some(auth),
        // On a successful exit require an explicit logged-out method.
        (0, false) if auth.get("authMethod")?.as_str()? == "none" => Some(auth),
        _ => None,
    }
}

fn ping(gui_ready: bool, ime_bridge: bool, uptime_ms: u64, state: &GuestState) -> Value {
    let mut response = json!({
        "version": env!("CARGO_PKG_VERSION"),
        "build": option_env!("CCH_GUESTD_BUILD").unwrap_or("dev"),
        "gui_ready": gui_ready,
        "ime_bridge": ime_bridge,
        "uptime_ms": uptime_ms,
        "guestd_boot_id": state.boot_id(),
        "cgroup_reap": state.cgroup_reap(),
        "capabilities": state.caps(),
        "claude_status_version": claude::STATUS_VERSION,
    });
    state.plugins.ping(&mut response);
    response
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
    use tokio::{
        io::DuplexStream,
        sync::{Notify, oneshot},
        task::JoinHandle,
    };

    const RESPONSE_TIMEOUT: Duration = Duration::from_secs(1);
    const BLOCKED_CHECK: Duration = Duration::from_millis(50);

    #[tokio::test]
    async fn guest_browser_socket_notifies_once_without_url_only_after_acceptance() {
        for (request, delivered, accepted) in [
            (json!({"url": "https://example.invalid/page"}), true, true),
            (json!({"url": "https://example.invalid/page"}), true, false),
            (json!({"other": "missing URL"}), false, false),
        ] {
            let (events, mut notices) = broadcast::channel(2);
            let (mut client, server) = UnixStream::pair().unwrap();
            client
                .write_all(&line(&request, MAX_LINE).unwrap())
                .await
                .unwrap();
            let mut opened = false;
            handle_browser_open(server, &events, async |url| {
                assert_eq!(url, "https://example.invalid/page");
                assert!(notices.is_empty());
                opened = true;
                if accepted {
                    Ok(())
                } else {
                    Err(io::ErrorKind::PermissionDenied.into())
                }
            })
            .await
            .unwrap();
            assert_eq!(opened, delivered);
            let mut reply = Vec::new();
            assert!(
                read_line(&mut BufReader::new(client), &mut reply, MAX_LINE)
                    .await
                    .unwrap()
            );
            assert_eq!(
                serde_json::from_slice::<Value>(&reply).unwrap(),
                json!({"ok": accepted})
            );
            if accepted {
                assert_eq!(
                    notices.try_recv().unwrap(),
                    json!({"event": "browser_opened"})
                );
            }
            assert!(notices.is_empty());
        }
    }

    struct Connection {
        client: BufReader<DuplexStream>,
        task: JoinHandle<io::Result<()>>,
    }

    impl Connection {
        fn start<Response: Future<Output = Value> + Send + 'static>(
            run: Arc<Semaphore>,
            slots: Arc<Semaphore>,
            respond: impl Fn(Request) -> Response + Send + 'static,
        ) -> Self {
            Self::with_desktop(run, slots, None, respond)
        }

        fn with_desktop<Response: Future<Output = Value> + Send + 'static>(
            run: Arc<Semaphore>,
            slots: Arc<Semaphore>,
            desktop: Option<Arc<desktop_apps::Connection>>,
            respond: impl Fn(Request) -> Response + Send + 'static,
        ) -> Self {
            Self::with_management(run, slots, desktop, Supervisor::manage, respond)
        }

        fn with_management<
            Response: Future<Output = Value> + Send + 'static,
            Directory: Future<Output = Value> + Send + 'static,
        >(
            run: Arc<Semaphore>,
            slots: Arc<Semaphore>,
            desktop: Option<Arc<desktop_apps::Connection>>,
            manage: impl Fn(Arc<Supervisor>, Manage) -> Directory + Send + 'static,
            respond: impl Fn(Request) -> Response + Send + 'static,
        ) -> Self {
            let (client, server) = tokio::io::duplex(512);
            let task = tokio::spawn(async move {
                let (reader, writer) = split(server);
                let (responses, response_rx) = mpsc::channel(8);
                let (_events, event_rx) = broadcast::channel(1);
                let (_ready, ready_rx) = watch::channel(None);
                let (_ime, ime_rx) = watch::channel(ImeState::default());
                let plugins = Arc::new(Supervisor::new(state::tests::BOOT.into(), None));
                serve_connection(
                    Control::requests(
                        BufReader::new(reader),
                        responses,
                        (&run, &slots),
                        &plugins,
                        (desktop, None),
                        manage,
                        respond,
                    ),
                    write_output(
                        writer,
                        response_rx,
                        event_rx,
                        plugins.subscribe(),
                        ready_rx,
                        ime_rx,
                        None,
                    ),
                )
                .await
            });
            Self {
                client: BufReader::new(client),
                task,
            }
        }

        async fn send(&mut self, request: Value) {
            self.client
                .write_all(&line(&request, MAX_LINE).unwrap())
                .await
                .unwrap();
        }

        async fn status(&mut self, id: &str) {
            self.send(json!({"id": id, "op": "claude_status"})).await;
        }

        async fn receive(&mut self) -> Value {
            let mut response = Vec::new();
            assert!(
                timeout(
                    RESPONSE_TIMEOUT,
                    read_line(&mut self.client, &mut response, MAX_LINE)
                )
                .await
                .expect("control response timed out")
                .unwrap()
            );
            serde_json::from_slice(&response).unwrap()
        }

        async fn expect_ok(&mut self, id: &str) {
            assert_eq!(self.receive().await, json!({"id": id, "ok": true}));
        }

        async fn finish(self) -> io::Result<()> {
            drop(self.client);
            timeout(RESPONSE_TIMEOUT, self.task).await.unwrap().unwrap()
        }
    }

    #[tokio::test]
    async fn a_burst_of_display_scales_retains_the_last_request() {
        let mut connection = Connection::start(
            Arc::new(Semaphore::new(1)),
            Arc::new(Semaphore::new(2)),
            |request| async move {
                if matches!(request.operation, Operation::DisplayScale { scale: 2 }) {
                    return std::future::pending().await;
                }
                json!({"id": request.id, "ok": true})
            },
        );
        for i in 0..12 {
            connection
                .send(json!({"id": i.to_string(), "op":"display_scale","scale":2}))
                .await;
        }
        connection
            .send(json!({"id":"last","op":"display_scale","scale":1}))
            .await;
        for i in 0..12 {
            let reply = connection.receive().await;
            assert_eq!(reply["id"], i.to_string());
            assert_eq!(reply["ok"], false);
        }
        connection.expect_ok("last").await;
        connection.finish().await.unwrap();
    }

    #[tokio::test]
    async fn a_slow_color_scheme_helper_does_not_delay_ping() {
        let scratch = state::tests::Scratch::new("color-scheme-lane");
        let helper = scratch.0.join("slow-helper");
        std::fs::write(&helper, "#!/bin/sh\nexec sleep 5\n").unwrap();
        std::fs::set_permissions(&helper, std::fs::Permissions::from_mode(0o755)).unwrap();
        let (_ready, ready_rx) = watch::channel(None);
        let appearance = Arc::new(Appearance::with(
            Arc::new(GuestUser::current(scratch.0.clone())),
            ready_rx,
            helper,
            None,
        ));
        let mut connection = Connection::start(
            Arc::new(Semaphore::new(1)),
            Arc::new(Semaphore::new(2)),
            move |request| {
                let appearance = Arc::clone(&appearance);
                async move {
                    let result = match request.operation {
                        Operation::ColorScheme { scheme } => appearance.set(scheme),
                        Operation::DisplayScale { scale } => appearance.scale(scale).await,
                        _ => Ok(()),
                    };
                    json!({"id": request.id, "ok": result.is_ok()})
                }
            },
        );
        // Each response is due within RESPONSE_TIMEOUT, while the helper is still running.
        connection
            .send(json!({"id":"scale","op":"display_scale","scale":2}))
            .await;
        connection
            .send(json!({"id":"input","op":"ime_reset","generation":1}))
            .await;
        connection.expect_ok("input").await;
        for scheme in ["dark", "light", "dark"] {
            connection
                .send(json!({"id":"scheme","op":"color_scheme","scheme":scheme}))
                .await;
            connection.expect_ok("scheme").await;
            connection.send(json!({"id":"ping","op":"ping"})).await;
            connection.expect_ok("ping").await;
        }
        connection.finish().await.unwrap();
    }

    #[tokio::test]
    async fn export_disconnect_finishes_restore_before_rollback_without_a_lease() {
        use crate::linux::chromium_pause::{ChromiumHost, ChromiumPauseController};

        #[derive(Default)]
        struct Quit {
            signalled: Notify,
            exited: Notify,
            resumed: Notify,
            events: Mutex<Vec<&'static str>>,
        }
        impl ChromiumHost for Arc<Quit> {
            fn resume_wrappers(&self) {
                self.events.lock().unwrap().push("resume");
                self.resumed.notify_one();
            }

            async fn start_export_quit(&self) -> io::Result<bool> {
                self.signalled.notify_one();
                Ok(true)
            }

            async fn finish_export_quit(&self, _: &std::sync::atomic::AtomicBool) -> io::Result<()> {
                self.exited.notified().await;
                self.events.lock().unwrap().push("mark");
                Ok(())
            }

            async fn quiesce(&self, _: bool) -> io::Result<()> {
                unreachable!()
            }

            async fn shutdown_for_poweroff(&self) -> io::Result<()> {
                unreachable!()
            }

            async fn read_version(&self) -> io::Result<Option<String>> {
                panic!("disconnected export must not proceed to issue a lease")
            }
        }

        let quit = Arc::new(Quit::default());
        let controller = ChromiumPauseController::with_host(Arc::clone(&quit));
        let pause = Arc::clone(&controller);
        let mut connection = Connection::start(
            Arc::new(Semaphore::new(1)),
            Arc::new(Semaphore::new(2)),
            move |request| {
                let pause = Arc::clone(&pause);
                async move {
                    let Operation::ChromiumPause { for_export, .. } = request.operation else {
                        unreachable!()
                    };
                    pause.pause(120, for_export).await.unwrap()
                }
            },
        );
        connection.send(json!({"id":"pause","op":"chromium_pause","for_export":true})).await;
        timeout(RESPONSE_TIMEOUT, quit.signalled.notified()).await.unwrap();
        connection.finish().await.unwrap();
        assert!(controller.is_paused(), "wrapper resumed before the marker");
        assert!(controller.pause(120, true).await.is_err());
        quit.exited.notify_one();
        timeout(RESPONSE_TIMEOUT, quit.resumed.notified()).await.unwrap();
        assert_eq!(*quit.events.lock().unwrap(), ["mark", "resume"]);
        assert!(!controller.is_paused());
    }

    #[tokio::test]
    async fn desktop_policy_is_acknowledged_during_export_pause() {
        let scratch = state::tests::Scratch::new("export-policy");
        let user = Arc::new(GuestUser::current(scratch.0.clone()));
        let boot = state::tests::BOOT;
        let plugins = Arc::new(Supervisor::new(boot.into(), None));
        let chromium =
            crate::linux::chromium_pause::ChromiumPauseController::new(Arc::clone(&user));
        let runtime = desktop_apps::Runtime::new(user, boot.into(), true, plugins, chromium);
        runtime.stub_revocation_store();
        let desktop = desktop_apps::Connection::new(runtime).unwrap();
        let started = Arc::new(Notify::new());
        let release = Arc::new(Notify::new());
        let (entered, resume) = (Arc::clone(&started), Arc::clone(&release));
        let mut connection = Connection::with_desktop(
            Arc::new(Semaphore::new(1)),
            Arc::new(Semaphore::new(2)),
            Some(desktop),
            move |request| {
                let (entered, resume) = (Arc::clone(&entered), Arc::clone(&resume));
                async move {
                    assert!(matches!(
                        request.operation,
                        Operation::ChromiumPause { for_export: true, .. }
                    ));
                    entered.notify_one();
                    resume.notified().await;
                    json!({"id": request.id, "ok": true})
                }
            },
        );
        let client = "1".repeat(32);
        connection.send(json!({"id":"hello","op":"desktop_hello","guestd_boot_id":boot,
            "client_session_id":client,"events":[]})).await;
        let hello = connection.receive().await;
        assert_eq!(hello["ok"], true);
        let pause = |id: &str| json!({"id":id,"op":"chromium_pause","for_export":true});
        connection.send(pause("pause")).await;
        timeout(RESPONSE_TIMEOUT, started.notified()).await.unwrap();
        connection.send(json!({"id":"policy","op":"desktop_policy","guestd_boot_id":boot,
            "client_session_id":client,"session_generation":hello["session_generation"],
            "policy_generation":1,"allow_launch":false,"allow_install":false,"revoked":[]})).await;
        let policy = connection.receive().await;
        assert_eq!(policy["id"], "policy");
        assert_eq!(policy["ok"], true, "{policy}");
        assert_eq!(policy["policy_generation"], 1);
        connection.send(pause("second")).await;
        assert_eq!(
            connection.receive().await,
            json!({"id":"second","ok":false,"error":"browser_already_paused"})
        );
        release.notify_one();
        connection.expect_ok("pause").await;
        connection.finish().await.unwrap();
    }

    #[tokio::test]
    async fn a_blocked_desktop_request_does_not_delay_ping() {
        let scratch = state::tests::Scratch::new("desktop-control-lane");
        let user = Arc::new(GuestUser::current(scratch.0.clone()));
        let boot = state::tests::BOOT;
        let plugins = Arc::new(Supervisor::new(boot.into(), None));
        let chromium =
            crate::linux::chromium_pause::ChromiumPauseController::new(Arc::clone(&user));
        let runtime = desktop_apps::Runtime::new(user, boot.into(), true, plugins, chromium);
        let desktop = desktop_apps::Connection::new(runtime.clone()).unwrap();
        let mut connection = Connection::with_desktop(
            Arc::new(Semaphore::new(1)),
            Arc::new(Semaphore::new(2)),
            Some(desktop),
            |request| async move { json!({"id":request.id,"ok":true}) },
        );
        let (locked, acquired) = tokio::sync::oneshot::channel();
        let (release, wait) = std::sync::mpsc::channel();
        let blocker = tokio::task::spawn_blocking(move || {
            let _guard = runtime.test_lock();
            locked.send(()).unwrap();
            let _ = wait.recv();
        });
        acquired.await.unwrap();
        connection
            .send(
                json!({"id":"desktop","op":"desktop_hello","guestd_boot_id":boot,
            "client_session_id":"1".repeat(32),"events":[]}),
            )
            .await;
        connection
            .send(
                json!({"id":"status", "op":"desktop_status", "guestd_boot_id":boot,
                "client_session_id":"1".repeat(32), "session_generation":0}),
            )
            .await;
        connection.send(json!({"id":"probe","op":"ping"})).await;
        connection
            .send(json!({"id":"ime","op":"ime_reset","generation":1}))
            .await;
        connection.expect_ok("probe").await;
        connection.expect_ok("ime").await;
        release.send(()).unwrap();
        blocker.await.unwrap();
        for id in ["desktop", "status"] {
            let response = connection.receive().await;
            assert_eq!(response["id"], id);
            assert_eq!(response["ok"], true);
        }
        connection.finish().await.unwrap();
    }

    #[tokio::test]
    async fn management_accepts_only_read_actions_and_never_echoes_parameters() {
        let mut connection = Connection::start(
            Arc::new(Semaphore::new(1)),
            Arc::new(Semaphore::new(2)),
            |request| async move { json!({"id": request.id, "ok": true}) },
        );
        let request = json!({"id":"1","op":"plugin_manage","plugin_id":"magpie",
            "instance_id":"1".repeat(32),"action":"inspect","body":{}});
        for invalid in [
            request.to_string().replace("inspect", "save"),
            request.to_string().replace("{}", "[]"),
            request
                .to_string()
                .replace("{}", r#"{"secret":true}"#),
            request
                .to_string()
                .replace("\"action\":", "\"action\":\"recheck\",\"action\":"),
            format!("{}{}", " ".repeat(16384), request),
        ] {
            connection
                .client
                .write_all(format!("{invalid}\n").as_bytes())
                .await
                .unwrap();
            assert_eq!(
                connection.receive().await,
                Supervisor::error("1", "invalid")
            );
        }
        connection.send(request).await;
        assert_eq!(
            connection.receive().await,
            Supervisor::error("1", "unavailable")
        );
    }

    #[tokio::test]
    async fn burst_of_management_requests_leaves_control_ping_responsive() {
        let started = Arc::new(Semaphore::new(0));
        let signal = started.clone();
        let mut connection = Connection::with_management(
            Arc::new(Semaphore::new(1)),
            Arc::new(Semaphore::new(2)),
            None,
            move |_, _| {
                signal.add_permits(1);
                std::future::pending::<Value>()
            },
            |request| async move { json!({"id":request.id,"ok":true}) },
        );
        let query = |id: u32| {
            json!({"id":id.to_string(),"op":"plugin_manage","plugin_id":format!("test-{id}"),
                "instance_id":"a".repeat(32),"action":"recheck","body":{}})
        };
        connection.send(query(1)).await;
        connection.send(query(2)).await;
        let _both = timeout(RESPONSE_TIMEOUT, started.acquire_many(2))
            .await
            .unwrap()
            .unwrap();
        // Both slots stay occupied until disconnect. No read can finish.
        for id in 3..=14 {
            connection.send(query(id)).await;
            assert_eq!(
                connection.receive().await,
                Supervisor::error(&id.to_string(), "unavailable")
            );
        }
        connection.send(json!({"id":"ping","op":"ping"})).await;
        connection.expect_ok("ping").await;
        connection.finish().await.unwrap();
    }

    #[tokio::test]
    async fn plugin_sync_uses_strict_decoding_at_the_control_entry_point() {
        let mut connection = Connection::start(
            Arc::new(Semaphore::new(1)),
            Arc::new(Semaphore::new(2)),
            |request| async move { json!({"id": request.id, "ok": true}) },
        );
        let request = json!({
            "id": "sync", "op": "plugin_sync", "guestd_boot_id": state::tests::BOOT,
            "sync_generation": 1, "plugins": [], "stop_ids": ["hello-http"],
        });
        let duplicated = request
            .to_string()
            .replace("\"plugins\":", "\"plugins\":[],\"plugins\":");
        connection
            .client
            .write_all(format!("{duplicated}\n").as_bytes())
            .await
            .unwrap();
        let invalid = connection.receive().await;
        assert_eq!(invalid["code"], "protocol_error");
        connection.send(request).await;
        let accepted = connection.receive().await;
        assert_eq!(accepted["id"], "sync");
        assert_eq!(accepted["ok"], true);
        assert_eq!(accepted["sync_generation"], 1);
        assert_eq!(
            accepted["results"],
            json!([{"id":"hello-http","state":"absent"}])
        );
        connection.send(json!({"id":"ping","op":"ping"})).await;
        connection.expect_ok("ping").await;
        connection.finish().await.unwrap();
    }

    #[tokio::test]
    #[ignore = "requires a disposable Xvfb on :77 and xclip"]
    async fn png_control_upload_reaches_real_xclip_once() {
        let scratch = state::tests::Scratch::new("xvfb");
        let mut user = GuestUser::current(scratch.0.clone());
        user.display = ":77".into();
        let control = Arc::new(
            Control::new(
                Arc::new(user),
                Arc::new(state::tests::state(&scratch.0)),
                true,
            )
            .unwrap(),
        );
        let mut conn = Connection::start(
            Arc::clone(&control.claude_status_run),
            Arc::clone(&control.claude_status_slots),
            move |request| {
                let control = Arc::clone(&control);
                async move { control.respond(request).await }
            },
        );
        let xclip = |target: &'static str| async move {
            timeout(
                Duration::from_secs(3),
                tokio::process::Command::new("/usr/bin/xclip")
                    .args(["-selection", "clipboard", "-o", "-t", target])
                    .env("DISPLAY", ":77")
                    .env_remove("XAUTHORITY")
                    .kill_on_drop(true)
                    .output(),
            )
            .await
            .unwrap()
            .unwrap()
        };
        let mut data = b"\x89PNG\r\n\x1a\n".to_vec();
        for (total, sha) in [
            (
                8,
                "4c4b6a3be1314ab86138bef4314dde022e600960d8689a2c8f8631802d20dab6",
            ),
            (
                787_252,
                "2bd77008c3aa3e79e4c4e1dbde00839d1bb6e2affc9d677c7e6317b41e737f7b",
            ),
        ] {
            data.resize(total, 0);
            conn.send(json!({"id":"b","op":"clipboard_image_begin","transfer_id":"png","total_bytes":total,"sha256":sha})).await;
            conn.expect_ok("b").await;
            conn.send(json!({"id":"c","op":"clipboard_image_chunk","transfer_id":"png","data_base64":"iVBORw0KGgo="})).await;
            conn.expect_ok("c").await;
            if total > 8 {
                conn.send(
                    json!({"id":"d","op":"clipboard_image_chunk","transfer_id":"png",
                    "data_base64":"AAAA".repeat((total - 8) / 3) + "AAA="}),
                )
                .await;
                conn.expect_ok("d").await;
            }
            conn.send(json!({"id":"e","op":"clipboard_image_commit","transfer_id":"png"}))
                .await;
            conn.expect_ok("e").await;
            let targets = xclip("TARGETS").await;
            assert!(targets.status.success());
            assert_eq!(targets.stdout, b"TARGETS\nimage/png\n");
            let png = xclip("image/png").await;
            assert!(
                png.status.success(),
                "{}",
                String::from_utf8_lossy(&png.stderr)
            );
            assert_eq!(png.stdout, data);
            assert!(!xclip("image/png").await.status.success());
        }
        conn.send(json!({"id":"f","op":"clipboard_image_clear"}))
            .await;
        conn.expect_ok("f").await;
        conn.finish().await.unwrap();
    }

    #[test]
    fn launcher_without_a_binary_does_not_report_logout() {
        let no_binary = br#"{"loggedIn":false}"#;
        assert!(auth_result(0, no_binary).is_none());
        assert!(auth_result(0, br#"{"loggedIn":false,"error":"unavailable"}"#).is_none());
        assert!(auth_result(1, no_binary).is_some());
        assert!(auth_result(1, br#"{"loggedIn":true}"#).is_none());
        assert!(auth_result(0, br#"{"loggedIn":false,"authMethod":"none"}"#).is_some());
        assert!(auth_result(0, b"{}").is_none());
    }

    #[tokio::test]
    async fn slow_claude_status_does_not_block_ping_or_interaction() {
        let started = Arc::new(Notify::new());
        let release = Arc::new(Notify::new());
        let (task_started, task_release) = (Arc::clone(&started), Arc::clone(&release));
        let mut connection = Connection::start(
            Arc::new(Semaphore::new(1)),
            Arc::new(Semaphore::new(2)),
            move |request| {
                let (started, release) = (Arc::clone(&task_started), Arc::clone(&task_release));
                async move {
                    match request.operation {
                        Operation::ClaudeStatus => {
                            started.notify_one();
                            release.notified().await;
                        }
                        Operation::Ping | Operation::ImeReset { generation: 1 } => {}
                        _ => panic!("unexpected operation"),
                    }
                    json!({"id": request.id, "ok": true})
                }
            },
        );
        connection.status("status").await;
        timeout(RESPONSE_TIMEOUT, started.notified()).await.unwrap();
        connection.send(json!({"id":"ping","op":"ping"})).await;
        connection
            .send(json!({"id":"reset","op":"ime_reset","generation":1}))
            .await;
        connection.expect_ok("ping").await;
        connection.expect_ok("reset").await;
        release.notify_one();
        connection.expect_ok("status").await;
        connection.finish().await.unwrap();
    }

    #[tokio::test]
    async fn claude_status_has_one_runner_and_one_waiter_across_connections() {
        let run = Arc::new(Semaphore::new(1));
        let slots = Arc::new(Semaphore::new(2));
        let (started, mut starts) = mpsc::unbounded_channel();
        let release_first = Arc::new(Notify::new());
        let respond = {
            let release = Arc::clone(&release_first);
            move |request: Request| {
                let (started, release) = (started.clone(), Arc::clone(&release));
                async move {
                    assert!(matches!(request.operation, Operation::ClaudeStatus));
                    started.send(request.id.clone()).unwrap();
                    if request.id == "first" {
                        release.notified().await;
                    }
                    json!({"id": request.id, "ok": true})
                }
            }
        };
        let mut first = Connection::start(Arc::clone(&run), Arc::clone(&slots), respond.clone());
        let mut other = Connection::start(run, slots, respond);

        first.status("first").await;
        assert_eq!(
            timeout(RESPONSE_TIMEOUT, starts.recv())
                .await
                .unwrap()
                .as_deref(),
            Some("first")
        );
        other.status("waiting").await;
        other.status("excess").await;
        assert_eq!(
            other.receive().await,
            json!({"id":"excess","ok":false,"error":"claude_status busy"})
        );
        assert!(
            timeout(BLOCKED_CHECK, starts.recv()).await.is_err(),
            "waiting status started while first was active"
        );

        release_first.notify_one();
        first.expect_ok("first").await;
        assert_eq!(
            timeout(RESPONSE_TIMEOUT, starts.recv())
                .await
                .unwrap()
                .as_deref(),
            Some("waiting")
        );
        other.expect_ok("waiting").await;
        first.finish().await.unwrap();
        other.finish().await.unwrap();
    }

    #[tokio::test]
    async fn interactions_start_and_finish_in_arrival_order() {
        let (started, mut starts) = mpsc::unbounded_channel();
        let release_preedit = Arc::new(Notify::new());
        let release = Arc::clone(&release_preedit);
        let mut connection = Connection::start(
            Arc::new(Semaphore::new(1)),
            Arc::new(Semaphore::new(2)),
            move |request| {
                let (started, release) = (started.clone(), Arc::clone(&release));
                async move {
                    match request.operation {
                        Operation::ImePreedit { .. } => {
                            started.send("preedit").unwrap();
                            release.notified().await;
                        }
                        Operation::ImeCommit { .. } => started.send("commit").unwrap(),
                        Operation::ImeReset { .. } => started.send("reset").unwrap(),
                        _ => panic!("unexpected operation"),
                    }
                    json!({"id": request.id, "ok": true})
                }
            },
        );
        connection.send(json!({"id":"preedit","op":"ime_preedit","text":"a","cursor_begin":0,"cursor_end":1,"generation":1})).await;
        assert_eq!(
            timeout(RESPONSE_TIMEOUT, starts.recv()).await.unwrap(),
            Some("preedit")
        );
        connection
            .send(json!({"id":"commit","op":"ime_commit","text":"a","generation":1}))
            .await;
        connection
            .send(json!({"id":"reset","op":"ime_reset","generation":1}))
            .await;
        assert!(
            timeout(BLOCKED_CHECK, starts.recv()).await.is_err(),
            "interaction started before preedit finished"
        );

        release_preedit.notify_one();
        connection.expect_ok("preedit").await;
        for id in ["commit", "reset"] {
            assert_eq!(
                timeout(RESPONSE_TIMEOUT, starts.recv()).await.unwrap(),
                Some(id)
            );
            connection.expect_ok(id).await;
        }
        connection.finish().await.unwrap();
    }

    #[tokio::test]
    async fn requests_cancel_running_and_queued_status_on_eof_or_invalid_json() {
        for invalid_json in [false, true] {
            let run = Arc::new(Semaphore::new(1));
            let slots = Arc::new(Semaphore::new(2));
            let started = Arc::new(Notify::new());
            let (guard, dropped) = oneshot::channel::<()>();
            let guard = Arc::new(Mutex::new(Some(guard)));
            let task_started = Arc::clone(&started);
            let mut connection =
                Connection::start(Arc::clone(&run), Arc::clone(&slots), move |request| {
                    let (guard, started) = (Arc::clone(&guard), Arc::clone(&task_started));
                    async move {
                        if matches!(request.operation, Operation::ClaudeStatus) {
                            let _guard = guard
                                .lock()
                                .unwrap()
                                .take()
                                .expect("only one status may start");
                            started.notify_one();
                            std::future::pending::<()>().await;
                        }
                        json!({"id": request.id, "ok": true})
                    }
                });
            connection.status("running").await;
            timeout(RESPONSE_TIMEOUT, started.notified()).await.unwrap();
            connection.status("queued").await;
            connection.send(json!({"id":"ping","op":"ping"})).await;
            connection.expect_ok("ping").await;
            assert_eq!(slots.available_permits(), 0);

            if invalid_json {
                connection.client.write_all(b"invalid\n").await.unwrap();
            } else {
                connection.client.shutdown().await.unwrap();
            }
            let result = timeout(RESPONSE_TIMEOUT, connection.task)
                .await
                .unwrap()
                .unwrap();
            if invalid_json {
                assert_eq!(result.unwrap_err().kind(), io::ErrorKind::InvalidData);
            } else {
                result.unwrap();
            }
            assert!(timeout(RESPONSE_TIMEOUT, dropped).await.unwrap().is_err());
            assert!(
                !timeout(
                    RESPONSE_TIMEOUT,
                    read_line(&mut connection.client, &mut Vec::new(), MAX_LINE)
                )
                .await
                .unwrap()
                .unwrap()
            );
            let _both_slots = timeout(RESPONSE_TIMEOUT, slots.acquire_many(2))
                .await
                .unwrap()
                .unwrap();
            assert_eq!(run.available_permits(), 1);
        }
    }

    #[test]
    fn ping_reports_the_compile_time_build_or_dev() {
        let scratch = state::tests::Scratch::new("ping");
        let state = state::tests::state(&scratch.0);
        let response = ping(true, true, 42, &state);
        assert_eq!(
            response["build"],
            option_env!("CCH_GUESTD_BUILD").unwrap_or("dev")
        );
        assert_eq!(response["version"], env!("CARGO_PKG_VERSION"));
        assert_eq!(response["gui_ready"], true);
        assert_eq!(response["ime_bridge"], true);
        assert_eq!(response["uptime_ms"], 42);
        assert_eq!(response["guestd_boot_id"], state::tests::BOOT);
        assert_eq!(response["cgroup_reap"], false);
        assert_eq!(response["capabilities"], json!(state.caps()));
        assert_eq!(response["claude_status_version"], 2);
    }

    #[tokio::test]
    async fn control_output_sends_initial_ime_state_and_disconnect() {
        let (writer, reader) = tokio::io::duplex(512);
        let (responses, response_rx) = mpsc::channel(1);
        let (_events, event_rx) = broadcast::channel(1);
        let (_plugins, plugin_rx) = broadcast::channel(1);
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
            plugin_rx,
            ready_rx,
            ime_rx,
            None,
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
