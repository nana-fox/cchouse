use std::{io, sync::Arc, time::Duration};

use serde_json::{Value, json};
use tokio::{
    sync::{Mutex, broadcast, oneshot, watch},
    time::{interval, timeout},
};

use super::{
    chromium_pause::ChromiumPauseController,
    user::{GuestUser, Spawn, bounded_output},
    x11::Clipboard,
};
use crate::protocol::{MAX_CLIPBOARD, MAX_LINE, MAX_PASTE, line, validate_url};

const COMMAND: Duration = Duration::from_secs(2);
const WINDOW_POLL: Duration = Duration::from_millis(400);
const CLIPBOARD_POLL: Duration = Duration::from_millis(300);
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
        let mut ticker = interval(CLIPBOARD_POLL);
        ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let mut previous = None;
        loop {
            ticker.tick().await;
            if self.ready.borrow().is_none() {
                previous = None;
                continue;
            }
            let Ok(_operation) = self.operation.try_lock() else {
                continue;
            };
            let Ok(owner) = self.clipboard.owner().await else {
                continue;
            };
            if owner.window == 0 || owner.ours.is_some() {
                previous = None;
                continue;
            }
            let Ok(text) = self.read_clipboard().await else {
                continue;
            };
            if self.clipboard.owner().await.ok() != Some(owner) {
                continue;
            }
            if previous.as_ref().is_some_and(|(last_owner, last_text)| {
                *last_owner == owner.window && *last_text == text
            }) {
                continue;
            }
            let event = json!({"event": "clipboard_changed", "text": text});
            if line(&event, MAX_LINE).is_ok() {
                let _ = self.events.send(event);
            }
            previous = Some((owner.window, text));
        }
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
