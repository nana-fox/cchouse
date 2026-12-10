use std::{
    fs,
    io::{self, Read, Write},
    net::Shutdown,
    os::fd::AsRawFd,
    os::unix::{
        fs::{FileTypeExt, MetadataExt, PermissionsExt, chown},
        net::UnixStream as SyncStream,
    },
    path::{Path, PathBuf},
    sync::Arc,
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

use super::{APP, Event, OAuth, Runtime, process, session, store};
use crate::protocol::read_line;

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
            let instance = Arc::clone(&instance);
            let result = tokio::task::spawn_blocking(move || instance.shutdown()).await;
            let _ = stream
                .write_all(if result.is_ok_and(|result| result.is_ok()) {
                    b"clear\n"
                } else {
                    b"unknown\n"
                })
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
enum Local {
    Launch,
    Managed,
    Browser { url: String },
    Callback { url: String },
    Receive,
}

async fn serve(runtime: Arc<Runtime>, mut stream: UnixStream) -> io::Result<()> {
    let credentials = stream.peer_cred()?;
    let pid = credentials
        .pid()
        .filter(|pid| *pid > 0)
        .ok_or_else(store::invalid)?;
    if credentials.uid() != runtime.user.uid() {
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
        // Only the already-admitted receiver sees the callback bytes.
        stream.write_all(url.as_bytes()).await?;
        stream.write_all(b"\n").await?;
    } else {
        stream.write_all(b"ok\n").await?;
    }
    stream.shutdown().await
}

impl Runtime {
    fn shutdown(&self) -> Result<(), &'static str> {
        let id = {
            let mut inner = self.inner.lock().map_err(|_| "stop_unverified")?;
            inner.shutdown = true;
            self.close_policy(&mut inner);
            match &inner.instance {
                Some(instance) => instance.id.clone(),
                None if self.proof(&inner, None) == super::Proof::Clear => return Ok(()),
                None => return Err("stop_unverified"),
            }
        };
        self.stop(&id)
    }

    fn local(&self, pid: i32, request: Local) -> io::Result<Option<String>> {
        let mut inner = self.inner.lock().map_err(|_| store::invalid())?;
        self.refresh(&mut inner);
        self.check_launch(&inner, inner.policy.generation)
            .map_err(|_| store::invalid())?;
        let Some(instance) = &inner.instance else {
            return if matches!(request, Local::Launch) {
                self.launch(&mut inner)
                    .map(|_| None)
                    .map_err(|_| store::invalid())
            } else {
                Err(store::invalid())
            };
        };
        let id = instance.id.clone();
        match request {
            Local::Launch => {
                self.launch(&mut inner).map_err(|_| store::invalid())?;
            }
            Local::Managed => {
                let instance = inner.instance.as_mut().ok_or_else(store::invalid)?;
                let group = process::cgroup(pid)?;
                let expected = process::slice(self.user.uid());
                let initial = group == expected.join(instance.unit());
                if !initial && group != expected.join(instance.activation()) {
                    return Err(store::invalid());
                }
                if initial {
                    instance.main = Some((pid, process::start_time(pid)?));
                }
                register(instance, group, pid)?;
            }
            Local::Browser { url } => {
                if !instance.tracks(&process::cgroup(pid)?) {
                    return Err(store::invalid());
                }
                crate::protocol::validate_url(&url).map_err(|_| store::invalid())?;
                if !url.bytes().all(|byte| matches!(byte, b'!'..=b'~')) {
                    return Err(store::invalid());
                }
                browser_open(&self.user, &url)?;
                if let Some(key) = oauth_state(&url, true) {
                    inner.oauth = Some(OAuth {
                        key,
                        until: Instant::now() + Duration::from_secs(180),
                        callback: None,
                    });
                    self.emit(
                        &inner,
                        Event::Oauth,
                        json!({"app_id":APP, "instance_id":id, "stage":"browser_opened"}),
                    );
                }
            }
            Local::Callback { url } => {
                if !browser_ancestor(pid, self.user.uid()) {
                    return Err(store::invalid());
                }
                let key = oauth_state(&url, false).ok_or_else(store::invalid)?;
                let oauth = inner
                    .oauth
                    .as_mut()
                    .filter(|oauth| {
                        oauth.key == key && oauth.until > Instant::now() && oauth.callback.is_none()
                    })
                    .ok_or_else(store::invalid)?;
                oauth.callback = Some(url);
                let instance = inner.instance.as_mut().ok_or_else(store::invalid)?;
                let unit = format!("cch-desktop-{}-oauth.service", instance.id);
                let group = process::slice(self.user.uid()).join(&unit);
                if process::populated(&group)? {
                    return Err(store::invalid());
                }
                instance.groups.insert(group, None);
                instance.persist()?;
                if let Err(error) = session::start(
                    &self.user,
                    &unit,
                    &["/usr/local/bin/cch-desktop-client", "receive"],
                ) {
                    inner.oauth = None;
                    return Err(error);
                }
            }
            Local::Receive => {
                let expected =
                    process::slice(self.user.uid()).join(format!("cch-desktop-{id}-oauth.service"));
                if process::cgroup(pid)? != expected {
                    return Err(store::invalid());
                }
                register(
                    inner.instance.as_mut().ok_or_else(store::invalid)?,
                    expected,
                    pid,
                )?;
                let oauth = inner
                    .oauth
                    .take()
                    .filter(|oauth| oauth.until > Instant::now())
                    .ok_or_else(store::invalid)?;
                let url = oauth.callback.ok_or_else(store::invalid)?;
                inner.callback_pending = Some(Instant::now() + Duration::from_secs(4));
                return Ok(Some(url));
            }
        }
        Ok(None)
    }
}

fn register(instance: &mut super::Instance, group: PathBuf, pid: i32) -> io::Result<()> {
    let stamp = instance.groups.get_mut(&group).ok_or_else(store::invalid)?;
    let identity = process::group_identity(&group)?;
    if stamp.is_some_and(|stamp| stamp != identity) {
        return Err(store::invalid());
    }
    *stamp = Some(identity);
    instance.spawned.insert(pid, process::start_time(pid)?);
    instance.persist()
}

fn oauth_state(raw: &str, outbound: bool) -> Option<String> {
    if raw.len() > 8192 || !raw.bytes().all(|byte| matches!(byte, b'!'..=b'~')) {
        return None;
    }
    let url = Url::parse(raw).ok()?;
    if !url.username().is_empty()
        || url.password().is_some()
        || url.port().is_some()
        || url.fragment().is_some()
        || (outbound
            && (url.scheme() != "https"
                || !matches!(url.host_str(), Some("claude.ai" | "console.anthropic.com"))
                || !url.path().starts_with("/oauth/")))
        || (!outbound && (url.scheme() != "claude" || !raw.starts_with("claude://")))
    {
        return None;
    }
    if !outbound {
        let mut codes = url
            .query_pairs()
            .filter_map(|(name, value)| (name == "code").then_some(value));
        if codes.next().is_none_or(|value| value.is_empty()) || codes.next().is_some() {
            return None;
        }
    }
    let mut values = url
        .query_pairs()
        .filter_map(|(name, value)| (name == "state").then_some(value));
    let state = values.next()?;
    if state.is_empty() || state.len() > 1024 || values.next().is_some() {
        return None;
    }
    Some(state.into_owned())
}

fn browser_ancestor(mut pid: i32, uid: u32) -> bool {
    for _ in 0..12 {
        let path = PathBuf::from(format!("/proc/{pid}"));
        if !fs::metadata(&path).is_ok_and(|meta| meta.uid() == uid) {
            return false;
        }
        if fs::read_link(path.join("exe")).is_ok_and(|path| path.starts_with("/usr/lib/chromium")) {
            return true;
        }
        let Ok(status) = fs::read_to_string(path.join("status")) else {
            return false;
        };
        let Some(parent) = status
            .lines()
            .find_map(|line| line.strip_prefix("PPid:"))
            .and_then(|value| value.trim().parse::<i32>().ok())
        else {
            return false;
        };
        if parent <= 1 {
            return false;
        }
        pid = parent;
    }
    false
}

fn browser_open(user: &crate::linux::user::GuestUser, url: &str) -> io::Result<()> {
    let profile = user.home.join(".config/chromium");
    let path = fs::read_link(profile.join("SingletonSocket"))?;
    let runtime = session::user_runtime(user).join("cch-desktop/tmp");
    if !path.starts_with(&runtime)
        || path
            .file_name()
            .is_none_or(|name| name != "SingletonSocket")
    {
        return Err(store::invalid());
    }
    let parent = path.parent().ok_or_else(store::invalid)?;
    let metadata = parent.symlink_metadata()?;
    if !metadata.is_dir()
        || metadata.uid() != user.uid()
        || metadata.mode() & 0o7777 != 0o700
        || fs::read_link(parent.join("SingletonCookie"))?
            != fs::read_link(profile.join("SingletonCookie"))?
    {
        return Err(store::invalid());
    }
    let mut socket = SyncStream::connect(path)?;
    let mut credentials: libc::ucred = unsafe { std::mem::zeroed() };
    let mut len = size_of::<libc::ucred>() as libc::socklen_t;
    let status = unsafe {
        libc::getsockopt(
            socket.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_PEERCRED,
            (&raw mut credentials).cast(),
            &mut len,
        )
    };
    if status != 0
        || credentials.uid != user.uid()
        || credentials.pid <= 0
        || !fs::read_link(format!("/proc/{}/exe", credentials.pid))
            .is_ok_and(|path| path.starts_with("/usr/lib/chromium"))
    {
        return Err(store::invalid());
    }
    socket.set_read_timeout(Some(Duration::from_millis(500)))?;
    socket.set_write_timeout(Some(Duration::from_millis(500)))?;
    // Chromium's POSIX singleton handshake, over its authenticated path socket.
    let frame = format!("START\0/\0chromium\0{url}");
    socket.write_all(frame.as_bytes())?;
    socket.shutdown(Shutdown::Write)?;
    let mut ack = [0; 3];
    socket.read_exact(&mut ack)?;
    if &ack != b"ACK" {
        return Err(store::invalid());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn oauth_state_requires_a_single_value_and_no_input_controls() {
        assert_eq!(
            oauth_state("https://claude.ai/oauth/authorize?state=fixture", true),
            Some("fixture".into())
        );
        assert_eq!(
            oauth_state("claude://callback?state=fixture&code=sample", false),
            Some("fixture".into())
        );
        assert!(oauth_state("claude://callback?state=one&state=two", false).is_none());
        assert!(
            oauth_state(
                "https://claude.ai.example/oauth/authorize?state=fixture",
                true
            )
            .is_none()
        );
        assert!(oauth_state("claude://callback?state=fixture\n", false).is_none());
    }
}
