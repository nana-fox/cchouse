use std::{
    fs,
    io::{self, Read, Write},
    net::Shutdown,
    os::{
        fd::AsRawFd,
        unix::{
            fs::{FileTypeExt, MetadataExt},
            net::UnixStream as SyncUnixStream,
        },
    },
    path::{Component, Path, PathBuf},
    sync::Arc,
    time::Duration,
};

use serde_json::{Value, json};
use tokio::{
    process::Command,
    sync::{Mutex, broadcast, oneshot, watch},
    time::{interval, sleep, timeout},
};

use super::{
    chromium_pause::ChromiumPauseController,
    user::{GuestUser, Spawn, bounded_output},
    x11::{Clipboard, Owner},
};
use crate::{
    chromium_meta::{
        CHROMIUM_APIKEYS_PATH, CHROMIUM_BINARY, CHROMIUM_DESKTOP_ID, CHROMIUM_FALLBACK_ARGS,
        CHROMIUM_WRAPPER_PATH, is_chromium_exe, load_chromium_apikeys,
    },
    protocol::{MAX_CLIPBOARD, MAX_LINE, MAX_PASTE, line, validate_url},
};

const COMMAND: Duration = Duration::from_secs(2);
const WINDOW_POLL: Duration = Duration::from_millis(400);
/// Backoff before each extra xclip attempt; exhausting it waits for the next owner change.
const READ_RETRY: [Duration; 2] = [Duration::from_millis(250), Duration::from_secs(1)];
/// Recheck interval while a backup pause defers a pending read (no fork, no X round trip).
const PAUSE_RECHECK: Duration = Duration::from_secs(1);
/// Legacy poll used only when the X server lacks XFixes selection events.
const CLIPBOARD_FALLBACK_POLL: Duration = Duration::from_millis(300);
const PASTE_WAIT: Duration = Duration::from_millis(750);

pub(crate) use super::x11::Geometry;

pub(crate) struct Desktop {
    pub(crate) user: Arc<GuestUser>,
    pub(crate) chromium_pause: Arc<ChromiumPauseController>,
    clipboard: Clipboard,
    operation: Mutex<()>,
    pub(crate) events: broadcast::Sender<Value>,
    pub(crate) ready: watch::Sender<Option<Geometry>>,
}

impl Desktop {
    pub(crate) fn new(user: Arc<GuestUser>) -> io::Result<Arc<Self>> {
        let chromium_pause = ChromiumPauseController::new(Arc::clone(&user));
        let clipboard = Clipboard::new(user.display.clone(), user.xauthority.clone(), user.uid())?;
        let (events, _) = broadcast::channel(16);
        let (ready, _) = watch::channel(None);
        let desktop = Arc::new(Self {
            user,
            chromium_pause,
            clipboard,
            operation: Mutex::new(()),
            events,
            ready,
        });
        tokio::spawn(Arc::clone(&desktop).watch_windows());
        tokio::spawn(Arc::clone(&desktop).watch_clipboard());
        Ok(desktop)
    }

    pub(crate) async fn prepare_poweroff(&self) -> io::Result<()> {
        // The 400 ms readiness cache may still describe a window the user
        // already closed. Probe now, without holding up the cookie flush.
        let window_open = matches!(
            timeout(Duration::from_millis(120), self.clipboard.has_browser_window()).await,
            Ok(Ok(true))
        );
        self.chromium_pause.prepare_poweroff(window_open).await
    }

    pub(crate) async fn set(&self, text: String) -> io::Result<()> {
        if text.len() > MAX_CLIPBOARD {
            return Err(io::Error::other("clipboard text exceeds 1 MiB"));
        }
        let _operation = self.operation.lock().await;
        self.clipboard.set(Some(text), None, None).await?;
        Ok(())
    }

    pub(super) async fn set_image_png(&self, bytes: Vec<u8>, ttl: Duration) -> io::Result<()> {
        let _operation = self.operation.lock().await;
        self.clipboard.set_image_png(bytes, ttl).await
    }

    pub(super) async fn clear_image(&self) -> io::Result<()> {
        let _operation = self.operation.lock().await;
        self.clipboard.clear_image().await
    }

    pub(crate) async fn paste(self: Arc<Self>, text: String) -> io::Result<()> {
        if text.len() > MAX_PASTE {
            return Err(io::Error::other("paste text exceeds 64 KiB"));
        }
        // A disconnected host must not cancel the save/restore transaction.
        tokio::spawn(async move { self.paste_and_restore(text).await })
            .await
            .map_err(io::Error::other)?
    }

    async fn paste_and_restore(&self, text: String) -> io::Result<()> {
        let _operation = self.operation.lock().await;
        let old_owner = self.clipboard.owner().await?;
        let previous = if old_owner.window == 0 {
            None
        } else {
            // Refuse to overwrite an existing clipboard we cannot restore as UTF-8.
            Some(self.read_clipboard().await?)
        };
        let (used, consumed) = oneshot::channel();
        let paste_owner = self
            .clipboard
            .set(Some(text), Some(old_owner), Some(used))
            .await?;
        let paste = async {
            let mut keys = self.user.command("/usr/bin/xdotool", Spawn::default())?;
            keys.args(["key", "--clearmodifiers", "ctrl+v"]);
            let (exit, _) = bounded_output(keys, 1024, COMMAND).await?;
            if !exit.success() {
                return Err(io::Error::other("could not send Ctrl+V"));
            }
            timeout(PASTE_WAIT, consumed)
                .await
                .map_err(|_| io::Error::other("focused app did not request paste"))?
                .map_err(|_| io::Error::other("paste selection was replaced"))?;
            Ok(())
        }
        .await;

        // A guest copy during paste takes precedence over restoring the saved selection.
        if self.clipboard.owner().await? == paste_owner {
            self.clipboard
                .set(previous, Some(paste_owner), None)
                .await?;
        }
        paste
    }

    pub(crate) async fn open_url(&self, url: &str) -> io::Result<()> {
        self.open_in_browser(url, true).await
    }

    pub(crate) async fn open_in_browser(&self, url: &str, allow_argv: bool) -> io::Result<()> {
        let user = Arc::clone(&self.user);
        let target = url.to_owned();
        open_url_with(
            || self.chromium_pause.is_paused(),
            url,
            async move {
                tokio::task::spawn_blocking(move || open_via_singleton(&user, &target))
                    .await
                    .map_err(io::Error::other)?
            },
            || {
                if !allow_argv {
                    return Err(io::Error::other("browser unavailable"));
                }
                let mut browser = build_chromium_fallback_command(&self.user, url)?;
                let mut child = browser.spawn()?;
                tokio::spawn(async move {
                    let _ = child.wait().await;
                });
                Ok(())
            },
        )
        .await
    }

    async fn read_clipboard(&self) -> io::Result<String> {
        let mut read = self.user.command("/usr/bin/xclip", Spawn::default())?;
        read.args(["-selection", "clipboard", "-out", "-target", "UTF8_STRING"]);
        let (exit, output) = bounded_output(read, MAX_CLIPBOARD, COMMAND).await?;
        if !exit.success() {
            return Err(io::Error::other("clipboard has no restorable UTF-8 text"));
        }
        String::from_utf8(output).map_err(|_| io::Error::other("clipboard is not UTF-8"))
    }

    async fn watch_clipboard(self: Arc<Self>) {
        let changes = self.clipboard.changes();
        let selection_events = self.clipboard.selection_events();
        let ready = self.ready.subscribe();
        follow_clipboard(&*self, changes, selection_events, ready).await;
    }

    async fn watch_windows(self: Arc<Self>) {
        let mut ticker = interval(WINDOW_POLL);
        ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        loop {
            ticker.tick().await;
            let geometry = self.clipboard.geometry().await.ok();
            self.ready.send_if_modified(|previous| {
                let was_ready = previous.is_some();
                *previous = geometry;
                was_ready != geometry.is_some()
            });
        }
    }
}

impl ClipboardHost for Desktop {
    fn operation(&self) -> &Mutex<()> {
        &self.operation
    }

    fn ready(&self) -> bool {
        self.ready.borrow().is_some()
    }

    fn paused(&self) -> bool {
        self.chromium_pause.is_paused()
    }

    fn pause_generation(&self) -> u64 {
        self.chromium_pause.generation()
    }

    fn writes(&self) -> u64 {
        // Counted by the X thread when it issues the owner change, so a cancelled RPC still counts.
        self.clipboard.write_generation()
    }

    async fn owner(&self) -> io::Result<Owner> {
        self.clipboard.owner().await
    }

    async fn read(&self) -> io::Result<String> {
        self.read_clipboard().await
    }

    fn emit(&self, text: String) {
        let event = json!({"event": "clipboard_changed", "text": text});
        if line(&event, MAX_LINE).is_ok() {
            let _ = self.events.send(event);
        }
    }
}

/// What the guest clipboard reader needs, split out so its edge cases run without X or xclip.
trait ClipboardHost {
    fn operation(&self) -> &Mutex<()>;
    fn ready(&self) -> bool;
    fn paused(&self) -> bool;
    fn pause_generation(&self) -> u64;
    fn writes(&self) -> u64;
    fn owner(&self) -> impl Future<Output = io::Result<Owner>>;
    fn read(&self) -> impl Future<Output = io::Result<String>>;
    fn emit(&self, text: String);
}

/// Keeps the reader dirty with its retry budget intact when a pause is active now, or one started
/// since `generation` was sampled (even if it already rolled back); the latter rereads at once.
fn interrupted(host: &impl ClipboardHost, generation: u64) -> Option<Next> {
    if host.paused() {
        Some(Next::Retry(PAUSE_RECHECK))
    } else if host.pause_generation() != generation {
        Some(Next::Retry(Duration::ZERO))
    } else {
        None
    }
}

/// Reads the external clipboard once per XFixes change instead of polling xclip. Without XFixes
/// (`selection_events` false) it degrades to the legacy fixed-interval poll.
async fn follow_clipboard(
    host: &impl ClipboardHost,
    mut changes: watch::Receiver<u64>,
    mut selection_events: watch::Receiver<bool>,
    mut ready: watch::Receiver<Option<Geometry>>,
) {
    let mut reader = ClipboardReader::default();
    loop {
        let next = reader.sync(host).await;
        let polling = !*selection_events.borrow_and_update();
        tokio::select! {
            changed = selection_events.changed() => {
                if changed.is_err() {
                    return;
                }
                reader.mark_dirty();
            }
            () = sleep(CLIPBOARD_FALLBACK_POLL), if polling => reader.mark_dirty(),
            changed = changes.changed() => {
                if changed.is_err() {
                    return;
                }
                reader.mark_dirty();
            }
            changed = ready.changed() => {
                if changed.is_err() {
                    return;
                }
                // Becoming ready must catch up on a selection that predates the GUI.
                reader.mark_dirty();
            }
            // A paste holds the lock across its own owner changes; retry once it is released.
            _ = host.operation().lock(), if next == Next::Busy => {}
            _ = sleep(next.delay()), if next.delay() != Duration::MAX => {}
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Next {
    /// Nothing pending, or retries exhausted: wait for the next owner or readiness change.
    Wait,
    /// The operation lock is held; retry when it is released.
    Busy,
    Retry(Duration),
}

impl Next {
    fn delay(self) -> Duration {
        match self {
            Self::Retry(delay) => delay,
            Self::Wait | Self::Busy => Duration::MAX,
        }
    }
}

struct ClipboardReader {
    previous: Option<(u32, String)>,
    dirty: bool,
    failures: usize,
    writes: u64,
}

impl Default for ClipboardReader {
    fn default() -> Self {
        Self {
            previous: None,
            dirty: true,
            failures: 0,
            writes: 0,
        }
    }
}

impl ClipboardReader {
    fn mark_dirty(&mut self) {
        self.dirty = true;
        self.failures = 0;
    }

    async fn sync(&mut self, host: &impl ClipboardHost) -> Next {
        if !host.ready() {
            self.previous = None;
            return Next::Wait;
        }
        if !self.dirty {
            return Next::Wait;
        }
        // Chromium is stopped or gone during a backup; xclip would only time out. Stay dirty.
        if host.paused() {
            return Next::Retry(PAUSE_RECHECK);
        }
        let Ok(_operation) = host.operation().try_lock() else {
            return Next::Busy;
        };
        self.forget_if_written(host);
        // Every await result is judged only after the pause check: a pause that began (or began
        // and rolled back) meanwhile voids it without spending retries or publishing.
        let generation = host.pause_generation();
        let owner = host.owner().await;
        if let Some(next) = interrupted(host, generation) {
            return next;
        }
        let Ok(owner) = owner else {
            return self.failed();
        };
        if owner.window == 0 || owner.ours.is_some() {
            self.previous = None;
            self.dirty = false;
            return Next::Wait;
        }
        let text = host.read().await;
        if let Some(next) = interrupted(host, generation) {
            return next;
        }
        let Ok(text) = text else {
            return self.failed();
        };
        let current = host.owner().await;
        if let Some(next) = interrupted(host, generation) {
            return next;
        }
        if current.ok() != Some(owner) {
            return self.failed();
        }
        self.dirty = false;
        self.failures = 0;
        if self
            .previous
            .as_ref()
            .is_some_and(|(last_owner, last_text)| {
                *last_owner == owner.window && *last_text == text
            })
        {
            return Next::Wait;
        }
        host.emit(text.clone());
        self.previous = Some((owner.window, text));
        Next::Wait
    }

    /// Our own X11 write since the last read invalidates dedup even if no notification showed it.
    fn forget_if_written(&mut self, host: &impl ClipboardHost) {
        let writes = host.writes();
        if writes != self.writes {
            self.writes = writes;
            self.previous = None;
        }
    }

    fn failed(&mut self) -> Next {
        match READ_RETRY.get(self.failures) {
            Some(&delay) => {
                self.failures += 1;
                Next::Retry(delay)
            }
            // Keep the dirty mark: the next owner change resets the budget and reads again.
            None => {
                self.failures = 0;
                Next::Wait
            }
        }
    }
}

/// Hands a validated URL to a running Chromium instance over its verified `SingletonSocket`,
/// accepting sockets under either `$XDG_RUNTIME_DIR/cch-desktop/tmp` or `/tmp`.
pub(crate) fn open_via_singleton(user: &GuestUser, url: &str) -> io::Result<()> {
    let profile = user.home.join(".config/chromium");
    let allowed_roots = [
        PathBuf::from(format!("/run/user/{}/cch-desktop/tmp", user.uid())),
        PathBuf::from("/tmp"),
    ];
    open_via_singleton_with(&profile, &allowed_roots, user.uid(), url, |pid| {
        fs::read_link(format!("/proc/{pid}/exe")).is_ok_and(|exe| is_chromium_exe(&exe))
    })
}

fn invalid_singleton() -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, "unverified Chromium singleton")
}

fn open_via_singleton_with(
    profile: &Path,
    allowed_roots: &[PathBuf],
    expected_uid: u32,
    url: &str,
    verify_peer_exe: impl Fn(i32) -> bool,
) -> io::Result<()> {
    validate_url(url)?;
    if url.bytes().any(|byte| byte == 0) {
        return Err(invalid_singleton());
    }
    let profile_meta = profile.symlink_metadata()?;
    if !profile_meta.is_dir() || profile_meta.uid() != expected_uid {
        return Err(invalid_singleton());
    }
    let path = fs::read_link(profile.join("SingletonSocket"))?;
    if !path.is_absolute()
        || !path
            .components()
            .all(|component| matches!(component, Component::RootDir | Component::Normal(_)))
        || path
            .file_name()
            .is_none_or(|name| name != "SingletonSocket")
    {
        return Err(invalid_singleton());
    }
    let parent = path.parent().ok_or_else(invalid_singleton)?;
    if !allowed_roots
        .iter()
        .any(|root| parent.parent() == Some(root.as_path()))
    {
        return Err(invalid_singleton());
    }
    let parent_meta = parent.symlink_metadata()?;
    if !parent_meta.is_dir()
        || parent_meta.uid() != expected_uid
        || parent_meta.mode() & 0o7777 != 0o700
    {
        return Err(invalid_singleton());
    }
    let parent_cookie = fs::read_link(parent.join("SingletonCookie"))?;
    let profile_cookie = fs::read_link(profile.join("SingletonCookie"))?;
    if parent_cookie.as_os_str().is_empty() || parent_cookie != profile_cookie {
        return Err(invalid_singleton());
    }
    let socket_meta = path.symlink_metadata()?;
    if !socket_meta.file_type().is_socket() || socket_meta.uid() != expected_uid {
        return Err(invalid_singleton());
    }
    let mut socket = SyncUnixStream::connect(&path)?;
    // SAFETY: zeroed ucred is a valid output buffer for SO_PEERCRED.
    let mut credentials: libc::ucred = unsafe { std::mem::zeroed() };
    let mut len = size_of::<libc::ucred>() as libc::socklen_t;
    // SAFETY: socket fd is open and len matches size_of::<libc::ucred>().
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
        || credentials.uid != expected_uid
        || credentials.pid <= 0
        || !verify_peer_exe(credentials.pid)
    {
        return Err(invalid_singleton());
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
        return Err(invalid_singleton());
    }
    Ok(())
}

async fn open_url_with<S>(
    is_paused: impl Fn() -> bool,
    url: &str,
    try_singleton: S,
    cold_spawn: impl FnOnce() -> io::Result<()>,
) -> io::Result<()>
where
    S: Future<Output = io::Result<()>>,
{
    if is_paused() {
        return Err(io::Error::other("browser_paused"));
    }
    validate_url(url)?;
    if try_singleton.await.is_ok() {
        return Ok(());
    }
    if is_paused() {
        return Err(io::Error::other("browser_paused"));
    }
    cold_spawn()
}

fn build_chromium_fallback_command(user: &GuestUser, url: &str) -> io::Result<Command> {
    let mut browser = user.command(CHROMIUM_BINARY, Spawn::default())?;
    browser
        .env("CHROME_DESKTOP", CHROMIUM_DESKTOP_ID)
        .env("CHROME_WRAPPER", CHROMIUM_WRAPPER_PATH);
    for (key, value) in load_chromium_apikeys(Path::new(CHROMIUM_APIKEYS_PATH)) {
        browser.env(key, value);
    }
    browser.args(CHROMIUM_FALLBACK_ARGS).arg(url);
    Ok(browser)
}

#[cfg(test)]
mod tests {
    use std::{
        cell::{Cell, RefCell},
        collections::VecDeque,
    };

    use super::*;

    const CHROMIUM: Owner = Owner {
        window: 7,
        ours: None,
    };
    const OURS: Owner = Owner {
        window: 9,
        ours: Some(1),
    };

    struct FakeHost {
        operation: Mutex<()>,
        ready: Cell<bool>,
        paused: Cell<bool>,
        /// Pause the browser while the next owner query or xclip run is in flight.
        pause_during_owner: Cell<bool>,
        pause_during_read: Cell<bool>,
        /// Start and immediately roll back a pause while the next xclip run is in flight.
        blip_pause_during_read: Cell<bool>,
        pause_generation: Cell<u64>,
        /// Fail the next owner query.
        owner_fails: Cell<bool>,
        writes: Cell<u64>,
        owner: Cell<Owner>,
        /// Owner reported right after the next xclip run, simulating a copy during the read.
        owner_after_read: Cell<Option<Owner>>,
        reads: RefCell<VecDeque<io::Result<String>>>,
        xclip_runs: Cell<usize>,
        owner_queries: Cell<usize>,
        emitted: RefCell<Vec<String>>,
    }

    impl FakeHost {
        fn new() -> Self {
            Self {
                operation: Mutex::new(()),
                ready: Cell::new(true),
                paused: Cell::new(false),
                pause_during_owner: Cell::new(false),
                pause_during_read: Cell::new(false),
                blip_pause_during_read: Cell::new(false),
                pause_generation: Cell::new(0),
                owner_fails: Cell::new(false),
                writes: Cell::new(0),
                owner: Cell::new(CHROMIUM),
                owner_after_read: Cell::new(None),
                reads: RefCell::default(),
                xclip_runs: Cell::new(0),
                owner_queries: Cell::new(0),
                emitted: RefCell::default(),
            }
        }

        fn copy(&self, owner: Owner, text: &str) {
            self.owner.set(owner);
            self.reads.borrow_mut().push_back(Ok(text.into()));
        }

        fn fail_reads(&self, count: usize) {
            for _ in 0..count {
                self.reads
                    .borrow_mut()
                    .push_front(Err(io::Error::other("xclip timed out")));
            }
        }

        fn pause(&self) {
            self.paused.set(true);
            self.pause_generation.set(self.pause_generation.get() + 1);
        }

        fn emitted(&self) -> Vec<String> {
            self.emitted.borrow().clone()
        }
    }

    impl ClipboardHost for FakeHost {
        fn operation(&self) -> &Mutex<()> {
            &self.operation
        }

        fn ready(&self) -> bool {
            self.ready.get()
        }

        fn paused(&self) -> bool {
            self.paused.get()
        }

        fn pause_generation(&self) -> u64 {
            self.pause_generation.get()
        }

        fn writes(&self) -> u64 {
            self.writes.get()
        }

        async fn owner(&self) -> io::Result<Owner> {
            self.owner_queries.set(self.owner_queries.get() + 1);
            if self.pause_during_owner.take() {
                self.pause();
            }
            if self.owner_fails.take() {
                return Err(io::Error::other("X11 clipboard unavailable"));
            }
            Ok(self.owner.get())
        }

        async fn read(&self) -> io::Result<String> {
            self.xclip_runs.set(self.xclip_runs.get() + 1);
            if self.pause_during_read.take() {
                self.pause();
            }
            if self.blip_pause_during_read.take() {
                self.pause_generation.set(self.pause_generation.get() + 1);
            }
            if let Some(owner) = self.owner_after_read.take() {
                self.owner.set(owner);
            }
            self.reads
                .borrow_mut()
                .pop_front()
                .unwrap_or_else(|| Err(io::Error::other("no clipboard")))
        }

        fn emit(&self, text: String) {
            self.emitted.borrow_mut().push(text);
        }
    }

    #[tokio::test]
    async fn emits_once_per_change_and_dedups_same_owner_and_text() {
        let host = FakeHost::new();
        let mut reader = ClipboardReader::default();
        host.copy(CHROMIUM, "a");
        assert_eq!(reader.sync(&host).await, Next::Wait);
        // No new owner change: no xclip at all.
        assert_eq!(reader.sync(&host).await, Next::Wait);
        assert_eq!(host.xclip_runs.get(), 1);

        host.copy(CHROMIUM, "a");
        reader.mark_dirty();
        reader.sync(&host).await;
        host.copy(CHROMIUM, "b");
        reader.mark_dirty();
        reader.sync(&host).await;
        assert_eq!(host.emitted(), ["a", "b"]);
    }

    #[tokio::test]
    async fn our_own_selection_is_never_read_and_resets_dedup() {
        let host = FakeHost::new();
        let mut reader = ClipboardReader::default();
        host.copy(CHROMIUM, "a");
        reader.sync(&host).await;

        host.owner.set(OURS);
        reader.mark_dirty();
        assert_eq!(reader.sync(&host).await, Next::Wait);
        assert_eq!(host.xclip_runs.get(), 1);

        // After the host overwrote the clipboard, copying the same text again must sync again.
        host.copy(CHROMIUM, "a");
        reader.mark_dirty();
        reader.sync(&host).await;
        assert_eq!(host.emitted(), ["a", "a"]);
    }

    #[tokio::test]
    async fn change_during_paste_lock_is_read_after_release() {
        let host = FakeHost::new();
        let mut reader = ClipboardReader::default();
        let operation = host.operation.lock().await;
        host.copy(CHROMIUM, "copied during paste");
        assert_eq!(reader.sync(&host).await, Next::Busy);
        assert_eq!(reader.sync(&host).await, Next::Busy);
        assert_eq!(host.xclip_runs.get(), 0);
        drop(operation);
        assert_eq!(reader.sync(&host).await, Next::Wait);
        assert_eq!(host.emitted(), ["copied during paste"]);
    }

    #[tokio::test]
    async fn failed_xclip_retries_with_bounded_backoff_and_stays_dirty() {
        let host = FakeHost::new();
        let mut reader = ClipboardReader::default();
        host.copy(CHROMIUM, "late");
        host.fail_reads(3);
        assert_eq!(reader.sync(&host).await, Next::Retry(READ_RETRY[0]));
        assert_eq!(reader.sync(&host).await, Next::Retry(READ_RETRY[1]));
        assert_eq!(reader.sync(&host).await, Next::Wait);
        assert_eq!(host.xclip_runs.get(), 3);
        assert!(host.emitted().is_empty());

        // The next owner change reads the still-dirty clipboard with a fresh budget.
        reader.mark_dirty();
        reader.sync(&host).await;
        assert_eq!(host.emitted(), ["late"]);
    }

    #[tokio::test]
    async fn owner_change_during_read_discards_stale_text() {
        let host = FakeHost::new();
        let mut reader = ClipboardReader::default();
        host.copy(CHROMIUM, "stale");
        host.owner_after_read.set(Some(Owner {
            window: 8,
            ours: None,
        }));
        assert!(matches!(reader.sync(&host).await, Next::Retry(_)));
        assert!(host.emitted().is_empty());
        host.reads.borrow_mut().push_back(Ok("fresh".into()));
        reader.sync(&host).await;
        assert_eq!(host.emitted(), ["fresh"]);
    }

    #[tokio::test]
    async fn backup_pause_never_runs_xclip_and_reads_after_resume() {
        let host = FakeHost::new();
        let mut reader = ClipboardReader::default();
        host.copy(CHROMIUM, "before backup");
        host.paused.set(true);
        for _ in 0..10 {
            reader.mark_dirty();
            assert_eq!(reader.sync(&host).await, Next::Retry(PAUSE_RECHECK));
        }
        assert_eq!(host.xclip_runs.get(), 0);
        assert_eq!(host.owner_queries.get(), 0);
        host.paused.set(false);
        reader.sync(&host).await;
        assert_eq!(host.emitted(), ["before backup"]);
    }

    #[tokio::test]
    async fn becoming_ready_rereads_and_forgets_previous_text() {
        let host = FakeHost::new();
        let mut reader = ClipboardReader::default();
        host.ready.set(false);
        host.copy(CHROMIUM, "a");
        assert_eq!(reader.sync(&host).await, Next::Wait);
        assert_eq!(host.xclip_runs.get(), 0);
        host.ready.set(true);
        reader.mark_dirty();
        reader.sync(&host).await;

        host.ready.set(false);
        reader.sync(&host).await;
        host.ready.set(true);
        host.copy(CHROMIUM, "a");
        reader.mark_dirty();
        reader.sync(&host).await;
        assert_eq!(host.emitted(), ["a", "a"]);
    }

    fn selection_events(available: bool) -> watch::Receiver<bool> {
        let (sender, receiver) = watch::channel(available);
        // Leak the sender so the channel stays open for the whole test.
        std::mem::forget(sender);
        receiver
    }

    #[tokio::test]
    async fn pause_starting_during_owner_query_never_runs_xclip() {
        let host = FakeHost::new();
        let mut reader = ClipboardReader::default();
        host.copy(CHROMIUM, "a");
        host.pause_during_owner.set(true);
        assert_eq!(reader.sync(&host).await, Next::Retry(PAUSE_RECHECK));
        assert_eq!(host.xclip_runs.get(), 0);
        host.paused.set(false);
        reader.sync(&host).await;
        assert_eq!(host.emitted(), ["a"]);
    }

    #[tokio::test]
    async fn read_straddling_pause_start_is_not_published() {
        let host = FakeHost::new();
        let mut reader = ClipboardReader::default();
        host.copy(CHROMIUM, "read before pause");
        host.pause_during_read.set(true);
        assert_eq!(reader.sync(&host).await, Next::Retry(PAUSE_RECHECK));
        assert!(host.emitted().is_empty());
        // Neither the pause nor the discarded read consumed the retry budget.
        assert_eq!(reader.failures, 0);
        assert_eq!(reader.sync(&host).await, Next::Retry(PAUSE_RECHECK));
        assert_eq!(host.xclip_runs.get(), 1);
        host.paused.set(false);
        host.reads.borrow_mut().push_back(Ok("after resume".into()));
        reader.sync(&host).await;
        assert_eq!(host.emitted(), ["after resume"]);
    }

    #[tokio::test]
    async fn failures_during_a_pause_keep_budget_and_rolled_back_pause_voids_read() {
        let host = FakeHost::new();
        let mut reader = ClipboardReader::default();
        let paused = Next::Retry(PAUSE_RECHECK);

        host.owner_fails.set(true);
        host.pause_during_owner.set(true);
        assert_eq!(reader.sync(&host).await, paused);
        assert_eq!(reader.failures, 0);
        host.paused.set(false);

        host.fail_reads(1);
        host.pause_during_read.set(true);
        assert_eq!(reader.sync(&host).await, paused);
        assert_eq!(reader.failures, 0);
        host.paused.set(false);

        host.copy(CHROMIUM, "owner changed during pause");
        host.owner_after_read.set(Some(Owner {
            window: 8,
            ours: None,
        }));
        host.pause_during_read.set(true);
        assert_eq!(reader.sync(&host).await, paused);
        assert_eq!(reader.failures, 0);
        host.paused.set(false);
        host.owner.set(CHROMIUM);

        // A pause that starts and rolls back mid-read leaves no paused state behind, but the read
        // still straddled it and must not be published; reread right away instead.
        host.copy(CHROMIUM, "stale");
        host.blip_pause_during_read.set(true);
        assert_eq!(reader.sync(&host).await, Next::Retry(Duration::ZERO));
        assert_eq!(reader.failures, 0);
        assert!(host.emitted().is_empty());

        host.reads.borrow_mut().clear();
        host.copy(CHROMIUM, "fresh");
        reader.sync(&host).await;
        assert_eq!(host.emitted(), ["fresh"]);
    }

    #[tokio::test]
    async fn coalesced_host_write_does_not_swallow_identical_recopy() {
        let host = FakeHost::new();
        let mut reader = ClipboardReader::default();
        host.copy(CHROMIUM, "hello");
        reader.sync(&host).await;
        // host_set("world") then A re-copies "hello"; both notifications coalesce and the
        // reader never observes our owner in between.
        host.writes.set(host.writes.get() + 1);
        host.copy(CHROMIUM, "hello");
        reader.mark_dirty();
        reader.sync(&host).await;
        assert_eq!(host.emitted(), ["hello", "hello"]);
    }

    #[tokio::test]
    async fn without_xfixes_the_follower_falls_back_to_polling() {
        let host = FakeHost::new();
        let (_changed, changes) = watch::channel(0u64);
        let (_ready, ready_rx) = watch::channel(Some(Geometry {
            width: 1,
            height: 1,
        }));
        host.copy(CHROMIUM, "initial");
        let follow = follow_clipboard(&host, changes, selection_events(false), ready_rx);
        let drive = async {
            until(&host, 1).await;
            host.copy(CHROMIUM, "polled");
            // No XFixes notification ever arrives; only the fallback poll can pick it up.
            until(&host, 2).await;
        };
        tokio::select! {
            () = follow => panic!("follower stopped early"),
            () = drive => {}
        }
        assert_eq!(host.emitted(), ["initial", "polled"]);
    }

    async fn until(host: &FakeHost, emitted: usize) {
        timeout(Duration::from_secs(2), async {
            while host.emitted.borrow().len() < emitted {
                tokio::task::yield_now().await;
            }
        })
        .await
        .expect("clipboard event was not emitted");
    }

    #[tokio::test]
    async fn follower_reads_only_on_changes_and_after_lock_release() {
        let host = FakeHost::new();
        let (changed, changes) = watch::channel(0u64);
        let (ready, ready_rx) = watch::channel(Some(Geometry {
            width: 1,
            height: 1,
        }));
        // Startup reads once even before any XFixes event.
        host.copy(CHROMIUM, "initial");
        let follow = follow_clipboard(&host, changes, selection_events(true), ready_rx);
        let drive = async {
            until(&host, 1).await;
            sleep(Duration::from_millis(50)).await;
            assert_eq!(host.xclip_runs.get(), 1);

            let operation = host.operation.lock().await;
            host.copy(CHROMIUM, "during paste");
            changed.send_modify(|count| *count += 1);
            sleep(Duration::from_millis(50)).await;
            assert_eq!(host.xclip_runs.get(), 1);
            drop(operation);
            until(&host, 2).await;

            host.paused.set(true);
            host.copy(CHROMIUM, "during backup");
            for _ in 0..5 {
                changed.send_modify(|count| *count += 1);
                tokio::task::yield_now().await;
            }
            sleep(Duration::from_millis(50)).await;
            assert_eq!(host.xclip_runs.get(), 2);
            host.paused.set(false);
            until(&host, 3).await;
            drop(ready);
        };
        tokio::select! {
            () = follow => panic!("follower stopped early"),
            () = drive => {}
        }
        assert_eq!(host.emitted(), ["initial", "during paste", "during backup"]);
    }

    #[tokio::test]
    async fn follower_catches_up_when_gui_becomes_ready() {
        let host = FakeHost::new();
        host.ready.set(false);
        let (changed, changes) = watch::channel(0u64);
        let (ready, ready_rx) = watch::channel(None);
        host.copy(CHROMIUM, "copied before ready");
        let follow = follow_clipboard(&host, changes, selection_events(true), ready_rx);
        let drive = async {
            changed.send_modify(|count| *count += 1);
            sleep(Duration::from_millis(50)).await;
            assert_eq!(host.xclip_runs.get(), 0);
            host.ready.set(true);
            ready.send_replace(Some(Geometry {
                width: 1,
                height: 1,
            }));
            until(&host, 1).await;
        };
        tokio::select! {
            () = follow => panic!("follower stopped early"),
            () = drive => {}
        }
        assert_eq!(host.emitted(), ["copied before ready"]);
    }

    struct SingletonFixture {
        base: PathBuf,
        profile: PathBuf,
        root: PathBuf,
        socket_dir: PathBuf,
        socket_path: PathBuf,
    }

    impl SingletonFixture {
        fn new(label: &str) -> Self {
            use std::os::unix::fs::{PermissionsExt, symlink};
            static SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
            let seq = SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            let base = std::env::temp_dir().join(format!(
                "cch-guestd-singleton-{label}-{}-{seq}",
                std::process::id()
            ));
            let profile = base.join("profile");
            let root = base.join("allowed-tmp");
            let socket_dir = root.join(".org.chromium.Chromium.abc123");
            fs::create_dir_all(&profile).unwrap();
            fs::create_dir_all(&socket_dir).unwrap();
            fs::set_permissions(&socket_dir, fs::Permissions::from_mode(0o700)).unwrap();
            let socket_path = socket_dir.join("SingletonSocket");
            symlink(&socket_path, profile.join("SingletonSocket")).unwrap();
            symlink("cookie-12345", socket_dir.join("SingletonCookie")).unwrap();
            symlink("cookie-12345", profile.join("SingletonCookie")).unwrap();
            Self {
                base,
                profile,
                root,
                socket_dir,
                socket_path,
            }
        }
    }

    impl Drop for SingletonFixture {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.base);
        }
    }

    fn current_uid() -> u32 {
        // SAFETY: getuid() has no preconditions.
        unsafe { libc::getuid() }
    }

    #[test]
    fn singleton_handoff_succeeds_for_either_allowed_root_and_sends_start_frame() {
        use std::os::unix::net::UnixListener as SyncUnixListener;

        let fixture = SingletonFixture::new("ok");
        let listener = SyncUnixListener::bind(&fixture.socket_path).unwrap();
        let server = std::thread::spawn(move || {
            let (mut peer, _) = listener.accept().unwrap();
            let mut received = Vec::new();
            peer.read_to_end(&mut received).unwrap();
            peer.write_all(b"ACK").unwrap();
            received
        });

        let allowed = [fixture.base.join("other-runtime-tmp"), fixture.root.clone()];
        let url = "https://example.com/auth?code=123";
        open_via_singleton_with(&fixture.profile, &allowed, current_uid(), url, |_| true)
            .unwrap();

        let received = server.join().unwrap();
        assert_eq!(received, format!("START\0/\0chromium\0{url}").into_bytes());
    }

    #[test]
    fn singleton_handoff_rejects_untrusted_root_bad_perms_mismatched_cookie_and_bad_peer() {
        use std::os::unix::{
            fs::{PermissionsExt, symlink},
            net::UnixListener as SyncUnixListener,
        };

        let url = "https://example.com/test";
        let uid = current_uid();

        // Wrong allowed root
        {
            let fixture = SingletonFixture::new("wrong-root");
            let _listener = SyncUnixListener::bind(&fixture.socket_path).unwrap();
            let err = open_via_singleton_with(
                &fixture.profile,
                &[fixture.base.join("different-root")],
                uid,
                url,
                |_| true,
            )
            .unwrap_err();
            assert_eq!(err.kind(), io::ErrorKind::InvalidData);
        }

        // Permissive socket directory (0755 instead of 0700)
        {
            let fixture = SingletonFixture::new("bad-mode");
            let _listener = SyncUnixListener::bind(&fixture.socket_path).unwrap();
            fs::set_permissions(&fixture.socket_dir, fs::Permissions::from_mode(0o755)).unwrap();
            assert!(
                open_via_singleton_with(
                    &fixture.profile,
                    std::slice::from_ref(&fixture.root),
                    uid,
                    url,
                    |_| true,
                )
                .is_err()
            );
        }

        // Mismatched SingletonCookie
        {
            let fixture = SingletonFixture::new("bad-cookie");
            let _listener = SyncUnixListener::bind(&fixture.socket_path).unwrap();
            fs::remove_file(fixture.profile.join("SingletonCookie")).unwrap();
            symlink("wrong-cookie", fixture.profile.join("SingletonCookie")).unwrap();
            assert!(
                open_via_singleton_with(
                    &fixture.profile,
                    std::slice::from_ref(&fixture.root),
                    uid,
                    url,
                    |_| true,
                )
                .is_err()
            );
        }

        // Peer executable check rejects non-Chromium peer
        {
            let fixture = SingletonFixture::new("bad-peer");
            let listener = SyncUnixListener::bind(&fixture.socket_path).unwrap();
            let server = std::thread::spawn(move || {
                let _ = listener.accept();
            });
            assert!(
                open_via_singleton_with(
                    &fixture.profile,
                    std::slice::from_ref(&fixture.root),
                    uid,
                    url,
                    |_| false,
                )
                .is_err()
            );
            let _ = server.join();
        }

        // Non-ACK response rejected
        {
            let fixture = SingletonFixture::new("bad-ack");
            let listener = SyncUnixListener::bind(&fixture.socket_path).unwrap();
            let server = std::thread::spawn(move || {
                let (mut peer, _) = listener.accept().unwrap();
                let mut buf = Vec::new();
                let _ = peer.read_to_end(&mut buf);
                let _ = peer.write_all(b"ERR");
            });
            assert!(
                open_via_singleton_with(
                    &fixture.profile,
                    std::slice::from_ref(&fixture.root),
                    uid,
                    url,
                    |_| true,
                )
                .is_err()
            );
            let _ = server.join();
        }
    }

    #[test]
    fn fallback_command_includes_basic_password_store_and_hardening_flags() {
        let user = GuestUser::current(PathBuf::from("/nonexistent"));
        let url = "https://example.com/fallback";
        let command = build_chromium_fallback_command(&user, url).unwrap();
        let std_cmd = command.as_std();
        assert_eq!(std_cmd.get_program(), CHROMIUM_BINARY);
        let envs: Vec<(&str, Option<&str>)> = std_cmd
            .get_envs()
            .map(|(k, v)| (k.to_str().unwrap(), v.and_then(|val| val.to_str())))
            .collect();
        assert!(envs.contains(&("CHROME_DESKTOP", Some(CHROMIUM_DESKTOP_ID))));
        assert!(envs.contains(&("CHROME_WRAPPER", Some(CHROMIUM_WRAPPER_PATH))));
        let args: Vec<&str> = std_cmd
            .get_args()
            .map(|arg| arg.to_str().unwrap())
            .collect();
        assert!(args.contains(&"--password-store=basic"));
        assert!(args.contains(&"--no-first-run"));
        assert!(args.contains(&"--disable-sync"));
        assert!(!args.contains(&"--disable-dev-shm-usage"));
        assert!(!args.contains(&"--disable-background-networking"));
        assert!(!args.contains(&"--disable-component-update"));
        assert!(!args.contains(&"--lang=zh-CN"));
        assert!(!args.iter().any(|arg| {
            arg.starts_with("--use-gl")
                || arg.starts_with("--use-angle")
                || *arg == "--enable-unsafe-swiftshader"
                || *arg == "--disable-gpu-rasterization"
        }));
        assert_eq!(args.last().copied(), Some(url));
    }

    #[tokio::test]
    async fn open_url_prefers_singleton_handoff_and_respects_pause_before_fallback() {
        let fallback_calls = Cell::new(0usize);
        open_url_with(
            || false,
            "https://example.com/ok",
            async { Ok(()) },
            || {
                fallback_calls.set(fallback_calls.get() + 1);
                Ok(())
            },
        )
        .await
        .unwrap();
        assert_eq!(fallback_calls.get(), 0);

        // Falls back to safe cold spawn only when singleton handoff fails.
        open_url_with(
            || false,
            "https://example.com/cold",
            async { Err(io::Error::new(io::ErrorKind::NotFound, "no socket")) },
            || {
                fallback_calls.set(fallback_calls.get() + 1);
                Ok(())
            },
        )
        .await
        .unwrap();
        assert_eq!(fallback_calls.get(), 1);

        // If browser becomes paused while singleton handoff fails, never cold-spawn.
        let paused = Cell::new(false);
        let err = open_url_with(
            || paused.get(),
            "https://example.com/raced",
            async {
                paused.set(true);
                Err(io::Error::new(io::ErrorKind::ConnectionRefused, "stopping"))
            },
            || {
                fallback_calls.set(fallback_calls.get() + 1);
                Ok(())
            },
        )
        .await
        .unwrap_err();
        assert_eq!(err.to_string(), "browser_paused");
        assert_eq!(fallback_calls.get(), 1);
    }
}
