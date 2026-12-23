use std::{
    collections::BTreeSet,
    fmt, fs,
    future::Future,
    io,
    os::unix::{
        fs::{FileTypeExt, MetadataExt, PermissionsExt, chown},
        net::UnixStream as SyncStream,
    },
    path::{Path, PathBuf},
    sync::{Arc, MutexGuard},
    time::{Duration, Instant},
};

use serde::Deserialize;
use serde_json::json;
use tokio::{
    io::{AsyncWriteExt, BufReader},
    net::{UnixListener, UnixStream},
    sync::Semaphore,
    time::timeout,
};
use url::Url;

use super::{
    DEEPLINK_DEDUP_WINDOW, DEEPLINK_MAX_INFLIGHT, DEEPLINK_RATE_LIMIT, DEEPLINK_TTL, Event,
    FocusIntent, Launch, LaunchKind, PendingDeeplink, Runtime, SHUTDOWN_INFLIGHT_WAIT, STOP_LIMIT,
    process, session, store, window,
};
use crate::{linux::digest::sha256_hex, protocol::read_line};

pub(super) fn listen(runtime: &Arc<Runtime>) -> io::Result<()> {
    let path = Path::new(session::RUNTIME);
    fs::create_dir_all(path)?;
    let parent = path
        .parent()
        .ok_or_else(store::invalid)?
        .symlink_metadata()?;
    let metadata = path.symlink_metadata()?;
    if !metadata.is_dir()
        || metadata.uid() != 0
        || !parent.is_dir()
        || parent.uid() != 0
        || parent.mode() & 0o022 != 0
    {
        return Err(store::invalid());
    }
    let gid = runtime.user.gid();
    chown(path, Some(0), Some(gid))?;
    fs::set_permissions(path, fs::Permissions::from_mode(0o710))?;
    let admission = path.join("admission");
    match fs::create_dir(&admission) {
        Ok(()) => fs::set_permissions(&admission, fs::Permissions::from_mode(0o700))?,
        Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
        Err(error) => return Err(error),
    }
    let attrs = admission.symlink_metadata()?;
    if !attrs.is_dir() || attrs.uid() != 0 || attrs.mode() & 0o7777 != 0o700 {
        return Err(store::invalid());
    }
    let shutdown = bind(path.join("shutdown.sock"), 0, 0o600)?;
    let activation = bind(path.join("activation.sock"), gid, 0o660)?;
    let instance = Arc::clone(runtime);
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = shutdown.accept().await {
            if !stream.peer_cred().is_ok_and(|peer| peer.uid() == 0) {
                continue;
            }
            let mut reader = BufReader::new(&mut stream);
            let mut bytes = Vec::new();
            if !timeout(
                Duration::from_millis(250),
                read_line(&mut reader, &mut bytes, 16),
            )
            .await
            .is_ok_and(|read| read.is_ok_and(|received| received))
                || bytes != b"stop"
            {
                continue;
            }
            let desktop_instance = Arc::clone(&instance);
            let chromium_instance = Arc::clone(&instance);
            let clear = run_parallel_shutdown(
                async move {
                    tokio::task::spawn_blocking(move || desktop_instance.shutdown())
                        .await
                        .map_err(|_| "stop_unverified")?
                },
                async move { chromium_instance.shutdown_chromium().await },
            )
            .await;
            let _ = stream
                .write_all(if clear { b"clear\n" } else { b"unknown\n" })
                .await;
        }
    });
    let instance = Arc::clone(runtime);
    tokio::spawn(async move {
        let slots = Arc::new(Semaphore::new(8));
        while let Ok((stream, _)) = activation.accept().await {
            let Ok(slot) = Arc::clone(&slots).try_acquire_owned() else {
                continue;
            };
            let instance = Arc::clone(&instance);
            tokio::spawn(async move {
                let _slot = slot;
                let _ = timeout(Duration::from_secs(5), serve(instance, stream)).await;
            });
        }
    });
    runtime
        .inner
        .lock()
        .map_err(|_| store::invalid())?
        .local_available = true;
    Ok(())
}

fn bind(path: PathBuf, gid: u32, mode: u32) -> io::Result<UnixListener> {
    match fs::symlink_metadata(&path) {
        Ok(meta) if meta.uid() == 0 && meta.file_type().is_socket() => {
            match SyncStream::connect(&path) {
                Err(error) if error.kind() == io::ErrorKind::ConnectionRefused => {
                    fs::remove_file(&path)?
                }
                _ => return Err(store::invalid()),
            }
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        _ => return Err(store::invalid()),
    }
    let listener = UnixListener::bind(&path)?;
    // Both endpoints are protected by a root-owned parent.
    chown(&path, Some(0), Some(gid))?;
    fs::set_permissions(path, fs::Permissions::from_mode(mode))?;
    Ok(listener)
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub(super) enum Local {
    Launch,
    Managed,
    Browser { url: String },
    Callback { url: String },
    Open { url: String },
    Receive,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum DeeplinkReject {
    EmptyOrTooLong,
    InvalidScheme,
    InvalidChars,
    InvalidUrl,
    MissingHost,
    DisallowedAuthority,
    RateLimited,
    QueueFull,
    NotAllowed,
    Busy,
}

impl DeeplinkReject {
    fn code(self) -> &'static str {
        match self {
            Self::EmptyOrTooLong => "length",
            Self::InvalidScheme => "scheme",
            Self::InvalidChars => "chars",
            Self::InvalidUrl => "parse",
            Self::MissingHost => "host",
            Self::DisallowedAuthority => "authority",
            Self::RateLimited => "rate_limited",
            Self::QueueFull => "queue_full",
            Self::NotAllowed => "not_allowed",
            Self::Busy => "busy",
        }
    }
}

fn log_deeplink_reject(reason: DeeplinkReject) {
    // I-10: emit fixed reason code only; never log URL bytes.
    eprintln!("cch-guestd: desktop deeplink rejected: {}", reason.code());
}

pub(super) fn validate_deeplink(raw: &str) -> Result<(), DeeplinkReject> {
    if raw.is_empty() || raw.len() > 8192 {
        return Err(DeeplinkReject::EmptyOrTooLong);
    }
    if !raw.starts_with("claude://") {
        return Err(DeeplinkReject::InvalidScheme);
    }
    if !raw.bytes().all(|byte| matches!(byte, 0x21..=0x7E)) {
        return Err(DeeplinkReject::InvalidChars);
    }
    let url = Url::parse(raw).map_err(|_| DeeplinkReject::InvalidUrl)?;
    if url.scheme() != "claude" {
        return Err(DeeplinkReject::InvalidScheme);
    }
    if url.host_str().is_none_or(str::is_empty) {
        return Err(DeeplinkReject::MissingHost);
    }
    if !url.username().is_empty() || url.password().is_some() || url.port().is_some() {
        return Err(DeeplinkReject::DisallowedAuthority);
    }
    let rest = &raw["claude://".len()..];
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    if authority.is_empty() || authority.contains('@') || authority.contains(':') {
        return Err(DeeplinkReject::DisallowedAuthority);
    }
    Ok(())
}

pub(super) async fn serve(runtime: Arc<Runtime>, stream: UnixStream) -> io::Result<()> {
    let expected_uid = runtime.user.uid();
    serve_for_uid(runtime, stream, expected_uid).await
}

async fn serve_for_uid(
    runtime: Arc<Runtime>,
    mut stream: UnixStream,
    expected_uid: u32,
) -> io::Result<()> {
    let credentials = stream.peer_cred()?;
    let pid = credentials
        .pid()
        .filter(|pid| *pid > 0)
        .ok_or_else(store::invalid)?;
    if credentials.uid() != expected_uid {
        return Err(store::invalid());
    }
    let fd = process::pidfd(pid)?;
    let mut reader = BufReader::new(&mut stream);
    let mut bytes = Vec::new();
    if !read_line(&mut reader, &mut bytes, 12 * 1024).await? {
        return Err(store::invalid());
    }
    let request = serde_json::from_slice::<Local>(&bytes)?;
    let result = tokio::task::spawn_blocking(move || {
        if !process::alive(&fd)? {
            return Err(store::invalid());
        }
        runtime.local(pid, request)
    })
    .await
    .map_err(io::Error::other)??;
    if let Some(url) = result {
        // Only the already-admitted receiver sees the deep-link bytes.
        stream.write_all(url.as_bytes()).await?;
        stream.write_all(b"\n").await?;
    } else {
        stream.write_all(b"ok\n").await?;
    }
    stream.shutdown().await
}

impl Runtime {
    pub(super) fn shutdown(&self) -> Result<(), &'static str> {
        // One outer deadline for the in-flight drain, the settle and the stop.
        let limit = Instant::now() + STOP_LIMIT;
        let id = {
            let mut inner = self.inner.lock().map_err(|_| "stop_unverified")?;
            inner.shutdown = true;
            self.close_policy(&mut inner);
            // I-5: wait up to 3.5s for in-flight systemd-run launches to drain before proof.
            let deadline = Instant::now() + SHUTDOWN_INFLIGHT_WAIT;
            while inner.any_in_flight() && Instant::now() < deadline {
                drop(inner);
                std::thread::sleep(Duration::from_millis(25));
                inner = self.inner.lock().map_err(|_| "stop_unverified")?;
            }
            if inner.instance.is_none() {
                drop(inner);
                self.settle(Some(deadline));
                inner = self.inner.lock().map_err(|_| "stop_unverified")?;
            }
            match &inner.instance {
                Some(instance) => instance.id.clone(),
                None if self.proof(&inner, None) == super::Proof::Clear => return Ok(()),
                None => return Err("stop_unverified"),
            }
        };
        self.stop_until(&id, limit)
    }

    pub(super) fn local(&self, pid: i32, request: Local) -> io::Result<Option<String>> {
        match request {
            Local::Launch => {
                let key = self.request_key()?;
                self.refresh_mime_cache_if_needed();
                let mut inner = self.settled_lock(&key)?;
                self.refresh(&mut inner);
                let policy = inner.policy.generation;
                self.launch_managed(inner, policy, None)
                    .map(|_| None)
                    .map_err(|_| store::invalid())
            }
            Local::Callback { url } | Local::Open { url } => self.deliver_deeplink(url),
            Local::Browser { url } if url.starts_with("claude://") => self.deliver_deeplink(url),
            Local::Browser { url } => {
                let key = self.request_key()?;
                self.refresh_mime_cache_if_needed();
                let (id, generation) = {
                    let mut inner = self.keyed_lock(&key)?;
                    self.refresh(&mut inner);
                    let installed = self
                        .check_launch(&inner, inner.policy.generation)
                        .map_err(|_| store::invalid())?;
                    self.verify_instance(&mut inner, &installed.identities)
                        .map_err(|_| store::invalid())?;
                    let id = {
                        let instance = inner.instance.as_ref().ok_or_else(store::invalid)?;
                        let group = self.pid_cgroup(pid)?;
                        if !self.instance_tracks(instance, &group) {
                            return Err(store::invalid());
                        }
                        instance.id.clone()
                    };
                    crate::protocol::validate_url(&url).map_err(|_| store::invalid())?;
                    if !url.bytes().all(|byte| matches!(byte, b'!'..=b'~')) {
                        return Err(store::invalid());
                    }
                    // I-13: Local::Browser immediately cancels any pending focus recovery intent.
                    inner.focus_intent = None;
                    (id, inner.generation)
                };
                self.open_browser(&url).map_err(|_| store::invalid())?;
                // The browser is open: the request succeeded. One outlived by a
                // new connection only skips moving the guest focus that
                // connection now owns.
                let current = self.keyed_lock(&key).is_ok_and(|inner| {
                    inner.instance.as_ref().is_some_and(|inst| inst.id == id)
                        && inner.generation == generation
                });
                if !current {
                    return Ok(None);
                }
                // Best-effort raise/focus Chromium so Openbox focus does not stay stuck on the
                // desktop app if the browser window is already mapped.
                let activation = self.activate_window(&BTreeSet::new(), false);
                // Report focus only for the connection the request was made under.
                if let Ok(inner) = self.keyed_lock(&key).as_mut()
                    && inner.instance.as_ref().is_some_and(|inst| inst.id == id)
                    && inner.generation == generation
                {
                    self.apply_browser_activation(inner, &id, activation);
                }
                Ok(None)
            }
            Local::Managed => {
                let key = self.request_key()?;
                self.refresh_mime_cache_if_needed();
                let mut inner = self.keyed_lock(&key)?;
                self.refresh(&mut inner);
                self.check_launch(&inner, inner.policy.generation)
                    .map_err(|_| store::invalid())?;
                let group = self.pid_cgroup(pid)?;
                let generation = inner.generation;
                // I-4: exact cgroup match in launches with Managed kind (not interchangeable with Deliver).
                let admitted = inner.launches.get(&group).is_some_and(|launch| {
                    launch.session_generation == generation
                        && matches!(launch.kind, LaunchKind::Managed)
                });
                if !admitted {
                    return Err(store::invalid());
                }
                let expected_main = {
                    let instance = inner.instance.as_ref().ok_or_else(store::invalid)?;
                    process::slice(self.user.uid()).join(instance.unit())
                };
                let instance = inner.instance.as_mut().ok_or_else(store::invalid)?;
                *instance = self.admit(instance, &expected_main, group, pid)?;
                Ok(None)
            }
            Local::Receive => {
                let key = self.request_key()?;
                self.refresh_mime_cache_if_needed();
                let mut inner = self.keyed_lock(&key)?;
                self.refresh(&mut inner);
                let installed = self
                    .check_launch(&inner, inner.policy.generation)
                    .map_err(|_| store::invalid())?;
                self.verify_instance(&mut inner, &installed.identities)
                    .map_err(|_| store::invalid())?;
                let now = Instant::now();
                let group = self.pid_cgroup(pid)?;
                let generation = inner.generation;
                // I-3 & I-4: exact cgroup match in launches, Deliver kind, unconsumed URL, within 60s TTL.
                let admitted = inner.launches.get(&group).is_some_and(|launch| {
                    launch.session_generation == generation
                        && now.saturating_duration_since(launch.reserved_at) < DEEPLINK_TTL
                        && matches!(launch.kind, LaunchKind::Deliver(Some(_)))
                });
                if !admitted {
                    return Err(store::invalid());
                }
                let (instance_id, expected_main) = {
                    let instance = inner.instance.as_ref().ok_or_else(store::invalid)?;
                    (
                        instance.id.clone(),
                        process::slice(self.user.uid()).join(instance.unit()),
                    )
                };
                {
                    let instance = inner.instance.as_mut().ok_or_else(store::invalid)?;
                    *instance = self.admit(instance, &expected_main, group.clone(), pid)?;
                }
                let url = match inner.launches.get_mut(&group) {
                    Some(Launch {
                        kind: LaunchKind::Deliver(slot),
                        served,
                        reserved_at,
                        ..
                    }) => {
                        let url = slot.take().ok_or_else(store::invalid)?;
                        // I-11: swap the link for its digest under the same lock.
                        if now.saturating_duration_since(*reserved_at) < DEEPLINK_DEDUP_WINDOW {
                            *served = Some(sha256_hex(url.as_bytes()));
                        }
                        url
                    }
                    _ => return Err(store::invalid()),
                };
                // I-13: record focus recovery intent; evaluated on tick without blocking activation.sock.
                inner.focus_intent = Some(FocusIntent {
                    instance_id,
                    session_generation: generation,
                    served_at: now,
                    active_at_serve: inner.last_focus.clone(),
                    nudged: false,
                });
                Ok(Some(url))
            }
        }
    }

    /// Stage a caller's admission: every fact is read, the record verified and
    /// persisted before it replaces the live instance. A caller that exits
    /// meanwhile fails only its own request.
    fn admit(
        &self,
        instance: &super::Instance,
        expected_main: &Path,
        group: PathBuf,
        pid: i32,
    ) -> io::Result<super::Instance> {
        let mut staged = instance.clone();
        if group == expected_main && staged.main.is_none() {
            staged.main = Some((pid, self.pid_start_time(pid)?));
        }
        self.register_process(&mut staged, group, pid)?;
        Ok(staged)
    }

    /// What a local request acts for: session, connection, policy and
    /// instance, taken before any wait of the request.
    fn request_key(&self) -> io::Result<RequestKey> {
        let inner = self.inner.lock().map_err(|_| store::invalid())?;
        Ok(RequestKey::of(&inner))
    }

    /// Let racing exits settle without the lock, then lock again only if the
    /// request still targets the same session, connection, policy and
    /// instance it was made under: a wait never lets an old request act under
    /// newer permissions (a new connection may reset the same generation).
    fn settled_lock(&self, key: &RequestKey) -> io::Result<MutexGuard<'_, super::Inner>> {
        self.settle(None);
        self.keyed_lock(key)
    }

    /// Lock only if the request still targets what it was made under.
    fn keyed_lock(&self, key: &RequestKey) -> io::Result<MutexGuard<'_, super::Inner>> {
        let inner = self.inner.lock().map_err(|_| store::invalid())?;
        if !key.holds(&RequestKey::of(&inner)) {
            return Err(store::invalid());
        }
        Ok(inner)
    }

    fn deliver_deeplink(&self, url: String) -> io::Result<Option<String>> {
        if let Err(reason) = validate_deeplink(&url) {
            log_deeplink_reject(reason);
            return Err(store::invalid());
        }
        let digest = sha256_hex(url.as_bytes());
        let key = self.request_key()?;
        self.refresh_mime_cache_if_needed();
        let reservation = {
            let mut inner = self.settled_lock(&key)?;
            self.refresh(&mut inner);
            let installed = match self.check_launch(&inner, inner.policy.generation) {
                Ok(record) => record,
                Err(_) => {
                    log_deeplink_reject(DeeplinkReject::NotAllowed);
                    return Err(store::invalid());
                }
            };
            let now = Instant::now();
            inner.expire_deeplinks(now);

            // I-11: fold exact duplicate URLs in-flight, queued or already taken within 1s.
            let duplicate = inner.launches.values().any(|launch| {
                now.saturating_duration_since(launch.reserved_at) < DEEPLINK_DEDUP_WINDOW
                    && (matches!(&launch.kind, LaunchKind::Deliver(Some(existing)) if existing == &url)
                        || launch.served.as_ref() == Some(&digest))
            }) || inner.pending_deeplinks.iter().any(|item| {
                now.saturating_duration_since(item.queued_at) < DEEPLINK_DEDUP_WINDOW
                    && item.url == url
            });
            if duplicate {
                return Ok(None);
            }

            // I-11: sliding 10s window rate limit (max 8 deliveries).
            if inner.deeplink_history.len() >= DEEPLINK_RATE_LIMIT {
                log_deeplink_reject(DeeplinkReject::RateLimited);
                return Err(store::invalid());
            }

            // I-11: bounded in-flight + queued Deliver total (max 4).
            if inner.active_deliver_count(now) >= DEEPLINK_MAX_INFLIGHT {
                log_deeplink_reject(DeeplinkReject::QueueFull);
                return Err(store::invalid());
            }

            if self
                .verify_instance(&mut inner, &installed.identities)
                .is_err()
            {
                log_deeplink_reject(DeeplinkReject::NotAllowed);
                return Err(store::invalid());
            }
            let cold_starting = inner.instance.as_ref().is_some_and(|instance| {
                let main_group = process::slice(self.user.uid()).join(instance.unit());
                inner.cold_starting(now, &main_group)
            });
            if inner.instance.is_none() {
                // I-8: cold start directly with URL on the main unit cch-desktop-<id>.service.
                if self.proof(&inner, None) != super::Proof::Clear {
                    log_deeplink_reject(DeeplinkReject::Busy);
                    return Err(store::invalid());
                }
                let unit = self
                    .create_cold_instance(&mut inner, installed.version)
                    .map_err(|_| store::invalid())?;
                inner.deeplink_history.push_back(now);
                self.reserve_launch(&mut inner, unit, LaunchKind::Deliver(Some(url)), true, now)
                    .map_err(|_| store::invalid())?
            } else if cold_starting {
                // I-8: cold start still in progress -> enqueue without starting a new unit.
                inner.deeplink_history.push_back(now);
                inner
                    .pending_deeplinks
                    .push_back(PendingDeeplink { url, queued_at: now });
                return Ok(None);
            } else {
                // I-8: instance has seen a window -> start a unique -link-<seq> unit.
                let instance_id = inner
                    .instance
                    .as_ref()
                    .ok_or_else(store::invalid)?
                    .id
                    .clone();
                inner.unit_seq = inner.unit_seq.saturating_add(1);
                let unit = format!("cch-desktop-{instance_id}-link-{}.service", inner.unit_seq);
                inner.deeplink_history.push_back(now);
                self.reserve_launch(&mut inner, unit, LaunchKind::Deliver(Some(url)), false, now)
                    .map_err(|_| store::invalid())?
            }
        };
        // I-5: execute systemd-run strictly outside inner lock.
        self.execute_reservation(reservation)
            .map_err(|_| store::invalid())?;
        Ok(None)
    }

    fn apply_browser_activation(
        &self,
        inner: &mut super::Inner,
        instance_id: &str,
        activation: io::Result<Option<window::Snapshot>>,
    ) {
        if let Ok(Some(snapshot)) = activation {
            let focus = snapshot.focus(Some(instance_id));
            if focus["target"] == "browser" && inner.last_focus.as_ref() != Some(&focus) {
                self.emit(inner, Event::Focus, json!({"focus": focus}));
                inner.last_focus = Some(focus);
            }
        }
    }
}

struct RequestKey {
    generation: u64,
    session: Option<String>,
    link: Option<String>,
    policy: u64,
    allow_launch: bool,
    instance: Option<String>,
}

impl RequestKey {
    fn of(inner: &super::Inner) -> Self {
        Self {
            generation: inner.generation,
            session: inner.session.clone(),
            link: inner.link.as_ref().map(|link| link.token.clone()),
            policy: inner.policy.generation,
            allow_launch: inner.policy.allow_launch,
            instance: inner.instance.as_ref().map(|instance| instance.id.clone()),
        }
    }

    /// Unchanged, except that an instance may have appeared meanwhile (a
    /// concurrent launch); a replaced or removed one never matches.
    fn holds(&self, now: &Self) -> bool {
        let fixed = |key: &Self| {
            (
                key.generation,
                key.session.clone(),
                key.link.clone(),
                key.policy,
                key.allow_launch,
            )
        };
        fixed(self) == fixed(now) && (self.instance.is_none() || self.instance == now.instance)
    }
}

pub(super) fn register(instance: &mut super::Instance, group: PathBuf, pid: i32) -> io::Result<()> {
    // Read every fact first: a caller that exits during admission fails only
    // its own request and leaves the instance unchanged.
    let start = process::start_time(pid)?;
    let identity = process::group_identity(&group)?;
    let stamp = instance.groups.get_mut(&group).ok_or_else(store::invalid)?;
    if stamp.is_some_and(|stamp| stamp != identity) {
        return Err(store::invalid());
    }
    *stamp = Some(identity);
    instance.spawned.insert(pid, start);
    instance.persist()
}

async fn run_parallel_shutdown<D, C, E1, E2>(desktop: D, chromium: C) -> bool
where
    D: Future<Output = Result<(), E1>>,
    C: Future<Output = Result<(), E2>>,
    E2: fmt::Display,
{
    let (desktop_result, chromium_result) = tokio::join!(desktop, chromium);
    if let Err(error) = &chromium_result {
        eprintln!("cch-guestd: chromium poweroff shutdown failed: {error}");
    }
    desktop_result.is_ok() && chromium_result.is_ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validate_deeplink_accepts_golden_corpus_and_rejects_malformed_inputs() {
        let accepted = [
            "claude://login/google-auth?code=abc&hop_nonce=xyz",
            "claude://claude.ai/magic-link#part1:part2",
            "claude://claude.ai/sso-callback?code=c&state=s",
            "claude://claude.ai/mcp-auth-callback/sdk?state=s&code=c",
            "claude://claude.ai/new?q=hello&surface=chat",
            "claude://code/new?source=desktop_action",
        ];
        for raw in accepted {
            assert_eq!(validate_deeplink(raw), Ok(()), "must accept {raw}");
        }
        let overlong = format!("claude://claude.ai/{}", "a".repeat(8192));
        let rejected = [
            "",
            "claude://claude.ai/new?q=hello world",
            "claude://claude.ai/new\n",
            "claude://claude.ai/new\r",
            "claude://claude.ai/new\0",
            "claude://claude.ai/new\x1b",
            overlong.as_str(),
            "claude:foo",
            "claude:///path",
            "claude://user@host/p",
            "claude://user:pass@host/p",
            "claude://@host/p",
            "claude://host:8080/p",
            "claude://host:/p",
            "https://claude.ai/oauth/authorize?state=x",
            "-claude://claude.ai/new",
        ];
        for raw in rejected {
            assert!(validate_deeplink(raw).is_err(), "must reject {raw:?}");
        }
    }

    #[tokio::test]
    async fn parallel_shutdown_runs_desktop_and_chromium_concurrently() {
        let started = Instant::now();
        let clear = run_parallel_shutdown(
            async {
                tokio::time::sleep(Duration::from_millis(200)).await;
                Ok::<(), &'static str>(())
            },
            async {
                tokio::time::sleep(Duration::from_millis(200)).await;
                Ok::<(), io::Error>(())
            },
        )
        .await;
        assert!(clear);
        assert!(
            started.elapsed() < Duration::from_millis(350),
            "desktop and chromium shutdown must run in parallel, took {:?}",
            started.elapsed()
        );
    }

    #[tokio::test]
    async fn parallel_shutdown_still_stops_chromium_when_desktop_is_absent_and_reports_errors() {
        let chromium_ran = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let flag = Arc::clone(&chromium_ran);
        let clear = run_parallel_shutdown(
            async { Ok::<(), &'static str>(()) },
            async move {
                flag.store(true, std::sync::atomic::Ordering::SeqCst);
                Ok::<(), io::Error>(())
            },
        )
        .await;
        assert!(clear);
        assert!(chromium_ran.load(std::sync::atomic::Ordering::SeqCst));

        // Failure in either arm still lets the other finish and reports unverified (false).
        let chromium_finished = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let flag = Arc::clone(&chromium_finished);
        let clear = run_parallel_shutdown(
            async { Err::<(), &'static str>("stop_unverified") },
            async move {
                tokio::time::sleep(Duration::from_millis(20)).await;
                flag.store(true, std::sync::atomic::Ordering::SeqCst);
                Ok::<(), io::Error>(())
            },
        )
        .await;
        assert!(!clear);
        assert!(chromium_finished.load(std::sync::atomic::Ordering::SeqCst));

        let clear = run_parallel_shutdown(
            async { Ok::<(), &'static str>(()) },
            async { Err::<(), io::Error>(io::Error::other("chromium processes did not exit")) },
        )
        .await;
        assert!(!clear);
    }

    #[tokio::test]
    async fn browser_activation_is_best_effort_and_emits_focus_when_mapped() {
        use super::super::{ChromiumPauseController, Connection, GuestUser, Link, Supervisor};

        let boot = "1".repeat(32);
        let client = "2".repeat(32);
        let user = Arc::new(GuestUser::current(PathBuf::from("/nonexistent")));
        let chromium = ChromiumPauseController::new(Arc::clone(&user));
        let runtime = Runtime::new(
            user,
            boot.clone(),
            true,
            Arc::new(Supervisor::new(boot, None)),
            chromium,
        );
        let conn = Connection::new(Arc::clone(&runtime)).unwrap();
        let mut events = conn.receiver();

        let mut inner = runtime.inner.lock().unwrap();
        inner.session = Some("sess".into());
        inner.generation = 1;
        inner.link = Some(Link {
            token: "tok".into(),
            client,
            events: vec![Event::Focus],
        });

        // Unmapped or failing X11 activation is non-fatal and emits nothing.
        runtime.apply_browser_activation(&mut inner, "inst", Ok(None));
        runtime.apply_browser_activation(
            &mut inner,
            "inst",
            Err(io::Error::other("x11 unavailable")),
        );
        assert!(inner.last_focus.is_none());
        assert!(events.try_recv().is_err());

        // Mapped browser activation updates last_focus and emits Event::Focus once.
        runtime.apply_browser_activation(&mut inner, "inst", Ok(Some(window::Snapshot::test_browser())));
        assert_eq!(inner.last_focus, Some(json!({"target": "browser"})));
        let (_, event) = events.try_recv().unwrap();
        assert_eq!(event["event"], "desktop_focus");
        assert_eq!(event["focus"], json!({"target": "browser"}));

        // Duplicate activation does not re-emit focus.
        runtime.apply_browser_activation(&mut inner, "inst", Ok(Some(window::Snapshot::test_browser())));
        assert!(events.try_recv().is_err());
    }

    #[tokio::test]
    async fn serve_rejects_non_guest_uid_peer_connection() {
        use super::super::{ChromiumPauseController, GuestUser, Supervisor};

        let boot = "1".repeat(32);
        let user = Arc::new(GuestUser::current(PathBuf::from("/nonexistent")));
        let chromium = ChromiumPauseController::new(Arc::clone(&user));
        let runtime = Runtime::new(
            user,
            boot.clone(),
            true,
            Arc::new(Supervisor::new(boot, None)),
            chromium,
        );
        let (server, mut client) = UnixStream::pair().unwrap();
        let _ = client
            .write_all(b"{\"op\":\"callback\",\"url\":\"claude://claude.ai/new\"}\n")
            .await;
        // Pass an expected UID distinct from the current peer's SO_PEERCRED UID.
        let wrong_uid = unsafe { libc::geteuid() }.wrapping_add(1);
        assert!(serve_for_uid(runtime, server, wrong_uid).await.is_err());
    }
}
