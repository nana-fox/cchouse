use std::{io, sync::Arc, time::Duration};

use serde_json::{Value, json};
use tokio::{
    sync::{Mutex, broadcast, oneshot, watch},
    time::{interval, sleep, timeout},
};

use super::{
    chromium_pause::ChromiumPauseController,
    user::{GuestUser, Spawn, bounded_output},
    x11::{Clipboard, Owner},
};
use crate::protocol::{MAX_CLIPBOARD, MAX_LINE, MAX_PASTE, line, validate_url};

const COMMAND: Duration = Duration::from_secs(2);
const WINDOW_POLL: Duration = Duration::from_millis(400);
/// Backoff before each extra xclip attempt; exhausting it waits for the next owner change.
const READ_RETRY: [Duration; 2] = [Duration::from_millis(250), Duration::from_secs(1)];
/// Recheck interval while a backup pause defers a pending read (no fork, no X round trip).
const PAUSE_RECHECK: Duration = Duration::from_secs(1);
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

    pub(crate) async fn set(&self, text: String) -> io::Result<()> {
        if text.len() > MAX_CLIPBOARD {
            return Err(io::Error::other("clipboard text exceeds 1 MiB"));
        }
        let _operation = self.operation.lock().await;
        self.clipboard.set(Some(text), None, None).await?;
        Ok(())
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

    pub(crate) fn open_url(&self, url: &str) -> io::Result<()> {
        if self.chromium_pause.is_paused() {
            return Err(io::Error::other("browser_paused"));
        }
        validate_url(url)?;
        let mut browser = self.user.command("/usr/bin/chromium", Spawn::default())?;
        let mut child = browser.arg(url).spawn()?;
        tokio::spawn(async move {
            let _ = child.wait().await;
        });
        Ok(())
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
        let ready = self.ready.subscribe();
        follow_clipboard(&*self, changes, ready).await;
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
    fn owner(&self) -> impl Future<Output = io::Result<Owner>>;
    fn read(&self) -> impl Future<Output = io::Result<String>>;
    fn emit(&self, text: String);
}

/// Reads the external clipboard once per XFixes change instead of polling xclip.
async fn follow_clipboard(
    host: &impl ClipboardHost,
    mut changes: watch::Receiver<u64>,
    mut ready: watch::Receiver<Option<Geometry>>,
) {
    let mut reader = ClipboardReader::default();
    loop {
        let next = reader.sync(host).await;
        tokio::select! {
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
}

impl Default for ClipboardReader {
    fn default() -> Self {
        Self {
            previous: None,
            dirty: true,
            failures: 0,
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
        let Ok(owner) = host.owner().await else {
            return self.failed();
        };
        if owner.window == 0 || owner.ours.is_some() {
            self.previous = None;
            self.dirty = false;
            return Next::Wait;
        }
        let Ok(text) = host.read().await else {
            return self.failed();
        };
        if host.owner().await.ok() != Some(owner) {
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

        async fn owner(&self) -> io::Result<Owner> {
            self.owner_queries.set(self.owner_queries.get() + 1);
            Ok(self.owner.get())
        }

        async fn read(&self) -> io::Result<String> {
            self.xclip_runs.set(self.xclip_runs.get() + 1);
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
        let follow = follow_clipboard(&host, changes, ready_rx);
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
        let follow = follow_clipboard(&host, changes, ready_rx);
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
}
