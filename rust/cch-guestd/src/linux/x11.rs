//! X11 CLIPBOARD ownership and INCR replies. Reading external selections is
//! delegated to xclip, which handles the requestor side of ICCCM transfers.

use std::{
    collections::HashMap,
    fs::{File, OpenOptions},
    io::{self, Read, Write},
    os::{
        fd::{AsRawFd, FromRawFd, RawFd},
        unix::{
            fs::{MetadataExt, OpenOptionsExt},
            net::UnixStream,
        },
    },
    path::{Path, PathBuf},
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
        mpsc,
    },
    thread,
    time::{Duration, Instant},
};

use tokio::{
    sync::{oneshot, watch},
    time::timeout,
};
use x11rb::{
    connection::Connection,
    protocol::{
        Event,
        xfixes::{ConnectionExt as _, SelectionEventMask},
        xproto::{
            Atom, AtomEnum, BackingStore, ChangeWindowAttributesAux, ConnectionExt,
            CreateWindowAux, EventMask, MapState, PropMode, Property, PropertyNotifyEvent,
            SELECTION_NOTIFY_EVENT, SelectionNotifyEvent, SelectionRequestEvent, Window,
            WindowClass,
        },
    },
    rust_connection::{DefaultStream, RustConnection},
    wrapper::ConnectionExt as _,
};

const X11_WAIT: Duration = Duration::from_secs(2);
const RECONNECT: Duration = Duration::from_millis(300);
const CHUNK: usize = 64 * 1024;
const MAX_TRANSFERS: usize = 16;
/// Per-round caps so a steady event or request stream cannot starve the other, hang-up
/// detection, or INCR expiry; a capped round loops again without blocking.
const MAX_EVENTS: usize = 128;
const MAX_REQUESTS: usize = 16;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) struct Geometry {
    pub(crate) width: u16,
    pub(crate) height: u16,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) struct Owner {
    pub(crate) window: Window,
    pub(crate) ours: Option<u64>,
}

enum Request {
    Owner(oneshot::Sender<io::Result<Owner>>),
    Geometry(oneshot::Sender<io::Result<Geometry>>),
    HasBrowserWindow(oneshot::Sender<io::Result<bool>>),
    Set {
        selection: Option<Selection>,
        expected: Option<Owner>,
        reply: oneshot::Sender<io::Result<Owner>>,
    },
    ClearImage(oneshot::Sender<io::Result<()>>),
}

pub(crate) struct Clipboard {
    tx: Option<mpsc::SyncSender<Request>>,
    wake: Arc<Wake>,
    changes: watch::Receiver<u64>,
    selection_events: watch::Receiver<bool>,
    writes: Arc<AtomicU64>,
}

impl Clipboard {
    pub(crate) fn new(display: String, xauthority: PathBuf, uid: u32) -> io::Result<Self> {
        Self::spawn(move || X11::connect(&display, &xauthority, uid))
    }

    fn spawn(connect: impl FnMut() -> io::Result<X11> + Send + 'static) -> io::Result<Self> {
        let (tx, rx) = mpsc::sync_channel(16);
        let wake = Arc::new(Wake::new()?);
        let (changed, changes) = watch::channel(0);
        let (subscribed, selection_events) = watch::channel(true);
        let thread_wake = Arc::clone(&wake);
        let writes = Arc::new(AtomicU64::new(0));
        let thread_writes = Arc::clone(&writes);
        thread::Builder::new()
            .name("cch-x11-selection".into())
            .spawn(move || {
                run(
                    connect,
                    rx,
                    &thread_wake,
                    &changed,
                    &subscribed,
                    &thread_writes,
                );
            })?;
        Ok(Self {
            tx: Some(tx),
            wake,
            changes,
            selection_events,
            writes,
        })
    }

    /// Bumped on every XFixes CLIPBOARD owner change and after each (re)subscription.
    pub(crate) fn changes(&self) -> watch::Receiver<u64> {
        self.changes.clone()
    }

    /// False while the connected X server cannot report selection changes (no XFixes).
    pub(crate) fn selection_events(&self) -> watch::Receiver<bool> {
        self.selection_events.clone()
    }

    /// Number of CLIPBOARD owner changes this process has issued, counted on the X thread.
    pub(crate) fn write_generation(&self) -> u64 {
        self.writes.load(Ordering::SeqCst)
    }

    fn send(&self, request: Request) -> io::Result<()> {
        self.tx
            .as_ref()
            .ok_or_else(unavailable)?
            .try_send(request)
            .map_err(|_| unavailable())?;
        self.wake.notify();
        Ok(())
    }

    pub(crate) async fn owner(&self) -> io::Result<Owner> {
        let (send, reply) = oneshot::channel();
        self.send(Request::Owner(send))?;
        await_reply(reply).await
    }

    pub(crate) async fn has_browser_window(&self) -> io::Result<bool> {
        let (send, reply) = oneshot::channel();
        self.send(Request::HasBrowserWindow(send))?;
        await_reply(reply).await
    }

    pub(crate) async fn geometry(&self) -> io::Result<Geometry> {
        let (send, reply) = oneshot::channel();
        self.send(Request::Geometry(send))?;
        await_reply(reply).await
    }

    pub(crate) async fn set(
        &self,
        text: Option<String>,
        expected: Option<Owner>,
        consumed: Option<oneshot::Sender<()>>,
    ) -> io::Result<Owner> {
        let selection = text.map(|text| Selection {
            bytes: Arc::from(text.into_bytes()),
            kind: SelectionKind::Text { consumed },
        });
        self.set_selection(selection, expected).await
    }

    pub(super) async fn set_image_png(&self, bytes: Vec<u8>, ttl: Duration) -> io::Result<()> {
        self.set_selection(
            Some(Selection {
                bytes: Arc::from(bytes),
                kind: SelectionKind::Image {
                    expires_at: Instant::now() + ttl,
                },
            }),
            None,
        )
        .await
        .map(drop)
    }

    pub(super) async fn clear_image(&self) -> io::Result<()> {
        let (reply, result) = oneshot::channel();
        self.send(Request::ClearImage(reply))?;
        await_reply(result).await
    }

    async fn set_selection(
        &self,
        selection: Option<Selection>,
        expected: Option<Owner>,
    ) -> io::Result<Owner> {
        let (reply, result) = oneshot::channel();
        self.send(Request::Set {
            selection,
            expected,
            reply,
        })?;
        await_reply(result).await
    }
}

impl Drop for Clipboard {
    fn drop(&mut self) {
        // Disconnect the inbox before waking so the X thread observes the hang-up and exits.
        self.tx = None;
        self.wake.notify();
    }
}

async fn await_reply<T>(reply: oneshot::Receiver<io::Result<T>>) -> io::Result<T> {
    timeout(X11_WAIT, reply)
        .await
        .map_err(|_| unavailable())?
        .map_err(|_| unavailable())?
}

fn is_chromium_class(raw: &[u8]) -> bool {
    raw.split(|&byte| byte == 0)
        .any(|name| name.eq_ignore_ascii_case(b"chromium"))
}

fn is_browser_window_role(raw: &[u8]) -> bool {
    raw.split(|&byte| byte == 0)
        .next()
        .is_some_and(|role| role.eq_ignore_ascii_case(b"browser"))
}

// During a RandR resize Xorg can clear the entire Chromium window to its GTK
// background before Chromium paints. Keep the mapped window's own pixels and
// skip the background clear together. Either hint alone still flashes.
fn browser_resize_attributes(
    is_browser: bool,
    current: BackingStore,
) -> Option<ChangeWindowAttributesAux> {
    if !is_browser || current != BackingStore::NOT_USEFUL {
        return None;
    }
    Some(
        ChangeWindowAttributesAux::new()
            .backing_store(BackingStore::WHEN_MAPPED)
            .background_pixmap(x11rb::NONE),
    )
}

fn pick_chromium_geometry_window(candidates: impl IntoIterator<Item = (Window, bool)>) -> Option<Window> {
    let mut fallback = None;
    for (window, is_browser) in candidates {
        if is_browser {
            return Some(window);
        }
        if fallback.is_none() {
            fallback = Some(window);
        }
    }
    fallback
}

fn unavailable() -> io::Error {
    io::Error::other("X11 clipboard unavailable")
}

/// Non-blocking eventfd that lets async callers interrupt the X thread's poll(2).
struct Wake(File);

impl Wake {
    fn new() -> io::Result<Self> {
        // SAFETY: eventfd takes no pointers; a non-negative return is a fresh fd we own.
        let fd = unsafe { libc::eventfd(0, libc::EFD_CLOEXEC | libc::EFD_NONBLOCK) };
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: fd was just created above and is owned by nothing else.
        Ok(Self(unsafe { File::from_raw_fd(fd) }))
    }

    fn notify(&self) {
        // A saturated counter still leaves the fd readable, so EAGAIN is harmless.
        let _ = (&self.0).write(&1u64.to_ne_bytes());
    }

    fn drain(&self) {
        let mut counter = [0; 8];
        let _ = (&self.0).read(&mut counter);
    }

    fn fd(&self) -> RawFd {
        self.0.as_raw_fd()
    }
}

/// Blocks until `x11` is readable, `wake` is signalled, or `deadline` passes (`None` waits forever).
fn wait(x11: Option<RawFd>, wake: &Wake, deadline: Option<Instant>) -> io::Result<()> {
    let mut fds = [
        libc::pollfd {
            fd: wake.fd(),
            events: libc::POLLIN,
            revents: 0,
        },
        libc::pollfd {
            fd: x11.unwrap_or(-1),
            events: libc::POLLIN,
            revents: 0,
        },
    ];
    let timeout = deadline.map_or(-1, |deadline| {
        let left = deadline.saturating_duration_since(Instant::now());
        // Round up so a sub-millisecond remainder does not spin with a zero timeout.
        i32::try_from(left.as_nanos().div_ceil(1_000_000)).unwrap_or(i32::MAX)
    });
    let count = if x11.is_some() { 2 } else { 1 };
    // SAFETY: fds points to `count` initialized pollfd entries that outlive the call.
    let ready = unsafe { libc::poll(fds.as_mut_ptr(), count, timeout) };
    if ready < 0 {
        let error = io::Error::last_os_error();
        return if error.kind() == io::ErrorKind::Interrupted {
            Ok(())
        } else {
            Err(error)
        };
    }
    if fds[0].revents != 0 {
        wake.drain();
    }
    Ok(())
}

fn bump(changes: &watch::Sender<u64>) {
    changes.send_modify(|count| *count = count.wrapping_add(1));
}

fn run(
    mut connect: impl FnMut() -> io::Result<X11>,
    inbox: mpsc::Receiver<Request>,
    wake: &Wake,
    changes: &watch::Sender<u64>,
    subscribed: &watch::Sender<bool>,
    writes: &AtomicU64,
) {
    let mut x11: Option<X11> = None;
    let mut reconnect = Instant::now();
    loop {
        if x11.is_none() && Instant::now() >= reconnect {
            x11 = connect().ok();
            reconnect = Instant::now() + RECONNECT;
            if let Some(session) = &x11 {
                subscribed.send_if_modified(|current| {
                    let changed = *current != session.selection_events;
                    *current = session.selection_events;
                    changed
                });
                // Owner changes while disconnected were never reported, so force one reread.
                bump(changes);
            }
        }
        let mut busy = true;
        for _ in 0..MAX_REQUESTS {
            match inbox.try_recv() {
                Ok(request) => handle(&mut x11, request, writes),
                Err(mpsc::TryRecvError::Empty) => {
                    busy = false;
                    break;
                }
                Err(mpsc::TryRecvError::Disconnected) => return,
            }
        }
        // Replies read while handling requests may have queued events inside x11rb, where poll(2)
        // cannot see them, so drain and flush before blocking.
        if let Some(session) = &mut x11 {
            match session.dispatch(changes) {
                Ok(more) => busy |= more,
                Err(_) => {
                    x11 = None;
                    continue;
                }
            }
        }
        if busy {
            continue;
        }
        let (fd, deadline) = match &x11 {
            Some(session) => (Some(session.conn.stream().as_raw_fd()), session.deadline()),
            None => (None, Some(reconnect)),
        };
        if wait(fd, wake, deadline).is_err() {
            // poll(2) only fails on resource exhaustion; back off instead of spinning.
            thread::sleep(RECONNECT);
        }
    }
}

/// Event source drained by [`pump`]; split out so queue edge cases are testable without X.
trait EventPump {
    type Event;
    fn next_event(&mut self) -> io::Result<Option<Self::Event>>;
    fn handle_event(&mut self, event: Self::Event) -> io::Result<()>;
    /// Expires INCR transfers and flushes. Flushing may read new events into the queue.
    fn settle(&mut self) -> io::Result<()>;
}

/// Runs one bounded round. Returns `Ok(false)` only after a settle left the queue empty, and
/// `Ok(true)` when the budget ran out with events possibly pending.
fn pump(source: &mut impl EventPump) -> io::Result<bool> {
    for _ in 0..MAX_EVENTS {
        let event = match source.next_event()? {
            Some(event) => event,
            None => {
                source.settle()?;
                match source.next_event()? {
                    Some(event) => event,
                    None => return Ok(false),
                }
            }
        };
        source.handle_event(event)?;
    }
    source.settle()?;
    Ok(true)
}

struct Session<'a> {
    x11: &'a mut X11,
    changes: &'a watch::Sender<u64>,
}

impl EventPump for Session<'_> {
    type Event = Event;

    fn next_event(&mut self) -> io::Result<Option<Event>> {
        self.x11.conn.poll_for_event().map_err(io::Error::other)
    }

    fn handle_event(&mut self, event: Event) -> io::Result<()> {
        self.x11.event(event, self.changes)
    }

    fn settle(&mut self) -> io::Result<()> {
        self.x11.expire()?;
        self.x11.conn.flush().map_err(io::Error::other)
    }
}

fn handle(x11: &mut Option<X11>, request: Request, writes: &AtomicU64) {
    match request {
        Request::Owner(reply) => {
            let _ = reply.send(x11.as_ref().map_or_else(|| Err(unavailable()), X11::owner));
        }
        Request::HasBrowserWindow(reply) => {
            let _ = reply.send(
                x11.as_ref()
                    .map_or_else(|| Err(unavailable()), X11::has_browser_window),
            );
        }
        Request::Geometry(reply) => {
            let _ = reply.send(
                x11.as_ref()
                    .map_or_else(|| Err(unavailable()), X11::geometry),
            );
        }
        Request::Set {
            selection,
            expected,
            reply,
        } => {
            if !reply.is_closed() {
                let image = selection.as_ref().and_then(Selection::expiry).is_some();
                let result = x11.as_mut().map_or_else(
                    || Err(unavailable()),
                    |x| x.set(selection, expected, writes),
                );
                let installed = result.is_ok();
                if reply.send(result).is_err()
                    && image
                    && installed
                    && let Some(x) = x11
                {
                    let _ = x.clear_image();
                }
            }
        }
        Request::ClearImage(reply) => {
            let _ = reply.send(x11.as_mut().map_or(Ok(()), X11::clear_image));
        }
    }
}

struct X11 {
    conn: RustConnection,
    root: Window,
    window: Window,
    wm_check: Atom,
    wm_name: Atom,
    wm_window_role: Atom,
    client_list: Atom,
    clipboard: Atom,
    selection_events: bool,
    targets: Atom,
    utf8: Atom,
    text: Atom,
    image_png: Atom,
    incr: Atom,
    owned: Option<Selection>,
    serial: u64,
    transfers: HashMap<(Window, Atom), Transfer>,
}

struct Selection {
    bytes: Arc<[u8]>,
    kind: SelectionKind,
}

enum SelectionKind {
    Text {
        consumed: Option<oneshot::Sender<()>>,
    },
    Image {
        expires_at: Instant,
    },
}

impl Selection {
    fn expiry(&self) -> Option<Instant> {
        match self.kind {
            SelectionKind::Text { .. } => None,
            SelectionKind::Image { expires_at } => Some(expires_at),
        }
    }
}

struct Transfer {
    bytes: Arc<[u8]>,
    offset: usize,
    target: Atom,
    deadline: Instant,
}

pub(super) fn connect_local(display: &str, xauthority: &Path, uid: u32, required: bool) -> io::Result<(RustConnection, usize)> {
    let local = display.strip_prefix(':').ok_or_else(unavailable)?;
    let (display, screen) = local.split_once('.').unwrap_or((local, "0"));
    let number = display.parse::<u16>().map_err(io::Error::other)?;
    let screen = screen.parse::<usize>().map_err(io::Error::other)?;
    let socket_path = Path::new("/tmp")
        .join(".X11-unix")
        .join(format!("X{number}"));
    let socket = UnixStream::connect(socket_path)?;
    let (stream, (_, hostname)) = DefaultStream::from_unix_stream(socket)?;
    let cookie = cookie(xauthority, uid, display.as_bytes(), &hostname)?.unwrap_or_default();
    if required && cookie.is_empty() { return Err(unavailable()); }
    let name = if cookie.is_empty() {
        Vec::new()
    } else {
        b"MIT-MAGIC-COOKIE-1".to_vec()
    };
    let conn = RustConnection::connect_to_stream_with_auth_info(stream, screen, name, cookie)
        .map_err(io::Error::other)?;
    Ok((conn, screen))
}

impl X11 {
    fn connect(display: &str, xauthority: &Path, uid: u32) -> io::Result<Self> {
        let (conn, screen) = connect_local(display, xauthority, uid, false)?;
        Self::setup(conn, screen)
    }

    /// Creates the selection window and subscribes to CLIPBOARD owner changes on a fresh session.
    fn setup(conn: RustConnection, screen: usize) -> io::Result<Self> {
        let root = conn.setup().roots[screen].root;
        let window = conn.generate_id().map_err(io::Error::other)?;
        conn.create_window(
            x11rb::COPY_DEPTH_FROM_PARENT,
            window,
            root,
            0,
            0,
            1,
            1,
            0,
            WindowClass::INPUT_OUTPUT,
            0,
            &CreateWindowAux::new(),
        )
        .map_err(io::Error::other)?
        .check()
        .map_err(io::Error::other)?;
        let intern = |name| {
            conn.intern_atom(false, name)
                .map_err(io::Error::other)?
                .reply()
                .map(|reply| reply.atom)
                .map_err(io::Error::other)
        };
        let clipboard = intern(b"CLIPBOARD")?;
        // Without XFixes the session still serves geometry, set and paste; the reader polls.
        let selection_events = subscribe(&conn, window, clipboard).is_ok();
        Ok(Self {
            root,
            window,
            wm_check: intern(b"_NET_SUPPORTING_WM_CHECK")?,
            wm_name: intern(b"_NET_WM_NAME")?,
            wm_window_role: intern(b"WM_WINDOW_ROLE")?,
            client_list: intern(b"_NET_CLIENT_LIST")?,
            clipboard,
            selection_events,
            targets: intern(b"TARGETS")?,
            utf8: intern(b"UTF8_STRING")?,
            text: intern(b"TEXT")?,
            image_png: intern(b"image/png")?,
            incr: intern(b"INCR")?,
            conn,
            owned: None,
            serial: 0,
            transfers: HashMap::new(),
        })
    }

    fn is_chromium_window(&self, window: Window) -> bool {
        self.property(window, AtomEnum::WM_CLASS, AtomEnum::STRING, 64)
            .is_ok_and(|class| is_chromium_class(&class.value))
    }

    fn has_browser_window(&self) -> io::Result<bool> {
        // Openbox keeps minimized windows in _NET_CLIENT_LIST. Unlike readiness,
        // session restore needs no visible geometry or changes to resize hints.
        let clients = self.property(self.root, self.client_list, AtomEnum::WINDOW, 1024)?;
        let mut windows = clients.value32().ok_or_else(unavailable)?;
        Ok(windows.any(|window| self.is_chromium_window(window)))
    }

    fn geometry(&self) -> io::Result<Geometry> {
        let manager = self
            .property(self.root, self.wm_check, AtomEnum::WINDOW, 1)?
            .value32()
            .and_then(|mut data| data.next())
            .filter(|&window| window != 0)
            .ok_or_else(unavailable)?;
        if self
            .property(manager, self.wm_check, AtomEnum::WINDOW, 1)?
            .value32()
            .and_then(|mut data| data.next())
            != Some(manager)
            || !self
                .property(manager, self.wm_name, self.utf8, 32)?
                .value
                .eq_ignore_ascii_case(b"Openbox")
        {
            return Err(unavailable());
        }
        let clients = self.property(self.root, self.client_list, AtomEnum::WINDOW, 1024)?;
        let mut candidates = Vec::new();
        for window in clients.value32().ok_or_else(unavailable)? {
            if !self.is_chromium_window(window) {
                continue;
            }
            let Ok(attributes) = self
                .conn
                .get_window_attributes(window)
                .map_err(io::Error::other)?
                .reply()
            else {
                continue;
            };
            if attributes.map_state != MapState::VIEWABLE {
                continue;
            }
            let is_browser = self
                .property(window, self.wm_window_role, AtomEnum::STRING, 64)
                .is_ok_and(|role| is_browser_window_role(&role.value));
            if let Some(hints) = browser_resize_attributes(is_browser, attributes.backing_store)
                && let Ok(cookie) = self.conn.change_window_attributes(window, &hints)
            {
                // The window may close between requests. Readiness must not depend on a rendering hint.
                cookie.ignore_error();
            }
            candidates.push((window, is_browser));
            if is_browser {
                break;
            }
        }
        let target = pick_chromium_geometry_window(candidates).ok_or_else(unavailable)?;
        let layout = self
            .conn
            .get_geometry(target)
            .map_err(io::Error::other)?
            .reply()
            .map_err(io::Error::other)?;
        Ok(Geometry {
            width: layout.width,
            height: layout.height,
        })
    }

    fn property(
        &self,
        window: Window,
        atom: impl Into<Atom>,
        kind: impl Into<Atom>,
        limit: u32,
    ) -> io::Result<x11rb::protocol::xproto::GetPropertyReply> {
        self.conn
            .get_property(false, window, atom, kind, 0, limit)
            .map_err(io::Error::other)?
            .reply()
            .map_err(io::Error::other)
    }

    fn owner(&self) -> io::Result<Owner> {
        let window = self
            .conn
            .get_selection_owner(self.clipboard)
            .map_err(io::Error::other)?
            .reply()
            .map_err(io::Error::other)?
            .owner;
        Ok(Owner {
            window,
            ours: (window == self.window).then_some(self.serial),
        })
    }

    fn set(
        &mut self,
        selection: Option<Selection>,
        expected: Option<Owner>,
        writes: &AtomicU64,
    ) -> io::Result<Owner> {
        self.expire()?;
        let expiry = selection.as_ref().and_then(Selection::expiry);
        if expiry.is_some_and(|deadline| Instant::now() >= deadline) {
            return Err(io::Error::other("clipboard image expired"));
        }
        if self.image_expiry().is_some() {
            if expiry.is_none() && self.owner()?.window == self.window {
                return Err(io::Error::other("clipboard image is active"));
            }
            self.discard_image()?;
        }
        if let Some(expected) = expected
            && self.owner()? != expected
        {
            return Err(io::Error::other(
                "clipboard was changed by another application",
            ));
        }
        self.serial = self.serial.wrapping_add(1);
        let window = if selection.is_some() {
            self.window
        } else {
            x11rb::NONE
        };
        let issued = self
            .conn
            .set_selection_owner(window, self.clipboard, x11rb::CURRENT_TIME)
            .map_err(io::Error::other)?;
        // Count the write once it is on the wire, whether or not anyone awaits the reply.
        writes.fetch_add(1, Ordering::SeqCst);
        issued.check().map_err(io::Error::other)?;
        self.owned = selection;
        let owner = self.owner()?;
        if owner.window != window {
            self.owned = None;
            return Err(io::Error::other("could not take clipboard ownership"));
        }
        Ok(owner)
    }

    /// Handles queued events; `Ok(true)` means the round was capped and must run again soon.
    fn dispatch(&mut self, changes: &watch::Sender<u64>) -> io::Result<bool> {
        pump(&mut Session { x11: self, changes })
    }

    fn expire(&mut self) -> io::Result<()> {
        if self
            .image_expiry()
            .is_some_and(|deadline| Instant::now() >= deadline)
        {
            self.clear_image()?;
        }
        if !self.transfers.is_empty() {
            let expired: Vec<_> = self
                .transfers
                .iter()
                .filter_map(|(&key, transfer)| (Instant::now() >= transfer.deadline).then_some(key))
                .collect();
            for key in expired {
                self.finish(key)?;
            }
        }
        Ok(())
    }

    fn event(&mut self, event: Event, changes: &watch::Sender<u64>) -> io::Result<()> {
        match event {
            Event::SelectionRequest(request) => self.respond(request)?,
            Event::SelectionClear(event) if event.selection == self.clipboard => {
                if self.owner()?.window != self.window {
                    self.discard_image()?;
                    self.owned = None;
                }
            }
            Event::PropertyNotify(event) if event.state == Property::DELETE => {
                self.expire()?;
                self.chunk(event)?;
            }
            // Our own ownership changes are reported too; the reader filters them via `Owner::ours`.
            Event::XfixesSelectionNotify(event) if event.selection == self.clipboard => {
                bump(changes);
            }
            _ => {}
        }
        Ok(())
    }

    fn deadline(&self) -> Option<Instant> {
        self.transfers
            .values()
            .map(|transfer| transfer.deadline)
            .chain(self.image_expiry())
            .min()
    }

    fn respond(&mut self, request: SelectionRequestEvent) -> io::Result<()> {
        self.expire()?;
        let property = if request.property == x11rb::NONE {
            request.target
        } else {
            request.property
        };
        let mut reply = SelectionNotifyEvent {
            response_type: SELECTION_NOTIFY_EVENT,
            sequence: 0,
            time: request.time,
            requestor: request.requestor,
            selection: request.selection,
            target: request.target,
            property: x11rb::NONE,
        };
        let mut consume_image = false;
        if request.selection == self.clipboard
            && let Some(owned) = &self.owned
        {
            let image = owned.expiry().is_some();
            let target = if image { self.image_png } else { self.utf8 };
            if request.target == self.targets
                && !self.transfers.contains_key(&(request.requestor, property))
            {
                let text_targets = [self.targets, self.utf8, self.text];
                let image_targets = [self.targets, self.image_png];
                self.conn
                    .change_property32(
                        PropMode::REPLACE,
                        request.requestor,
                        property,
                        AtomEnum::ATOM,
                        if image {
                            &image_targets[..]
                        } else {
                            &text_targets[..]
                        },
                    )
                    .map_err(io::Error::other)?;
                reply.property = property;
            } else if (request.target == target || (!image && request.target == self.text))
                && !(image
                    && self
                        .transfers
                        .values()
                        .any(|transfer| transfer.target == target))
            {
                let direct = owned.bytes.len() <= CHUNK;
                if self.send_selection(request.requestor, property, target)? {
                    reply.property = property;
                    consume_image = direct && image;
                }
            }
        }
        self.conn
            .send_event(false, request.requestor, EventMask::NO_EVENT, reply)
            .map_err(io::Error::other)?;
        if consume_image {
            self.clear_image()?;
        }
        self.conn.flush().map_err(io::Error::other)
    }

    fn send_selection(&mut self, window: Window, property: Atom, target: Atom) -> io::Result<bool> {
        if self.transfers.contains_key(&(window, property)) {
            return Ok(false);
        }
        let owned = self.owned.as_mut().expect("selection owner checked");
        if owned.bytes.len() <= CHUNK {
            let written = self
                .conn
                .change_property8(PropMode::REPLACE, window, property, target, &owned.bytes)
                .map_err(io::Error::other)?;
            match &mut owned.kind {
                SelectionKind::Text { consumed } => {
                    if let Some(consume) = consumed.take() {
                        let _ = consume.send(());
                    }
                }
                SelectionKind::Image { .. } => {
                    if !property_written(written)? {
                        return Ok(false);
                    }
                }
            }
            return Ok(true);
        }
        if self.transfers.len() >= MAX_TRANSFERS {
            return Ok(false);
        }
        self.conn
            .change_window_attributes(
                window,
                &ChangeWindowAttributesAux::new().event_mask(EventMask::PROPERTY_CHANGE),
            )
            .map_err(io::Error::other)?;
        self.conn
            .change_property32(
                PropMode::REPLACE,
                window,
                property,
                self.incr,
                &[owned.bytes.len() as u32],
            )
            .map_err(io::Error::other)?;
        self.transfers.insert(
            (window, property),
            Transfer {
                bytes: Arc::clone(&owned.bytes),
                offset: 0,
                target,
                deadline: Instant::now() + X11_WAIT,
            },
        );
        Ok(true)
    }

    fn chunk(&mut self, event: PropertyNotifyEvent) -> io::Result<()> {
        let key = (event.window, event.atom);
        let Some(transfer) = self.transfers.get_mut(&key) else {
            return Ok(());
        };
        let end = (transfer.offset + CHUNK).min(transfer.bytes.len());
        let image = transfer.target == self.image_png;
        let written = self
            .conn
            .change_property8(
                PropMode::REPLACE,
                key.0,
                key.1,
                transfer.target,
                &transfer.bytes[transfer.offset..end],
            )
            .map_err(io::Error::other)?;
        let success = if image {
            property_written(written)?
        } else {
            drop(written);
            true
        };
        if !success {
            return self.finish(key);
        }
        if end == transfer.offset {
            self.finish(key)?;
            if image {
                self.clear_image()?;
            }
        } else {
            transfer.offset = end;
            transfer.deadline = Instant::now() + X11_WAIT;
        }
        self.conn.flush().map_err(io::Error::other)
    }

    fn finish(&mut self, key: (Window, Atom)) -> io::Result<()> {
        self.transfers.remove(&key);
        if !self.transfers.keys().any(|(window, _)| *window == key.0) {
            self.conn
                .change_window_attributes(
                    key.0,
                    &ChangeWindowAttributesAux::new().event_mask(EventMask::NO_EVENT),
                )
                .map_err(io::Error::other)?;
            self.conn.flush().map_err(io::Error::other)?;
        }
        Ok(())
    }

    fn image_expiry(&self) -> Option<Instant> {
        self.owned.as_ref().and_then(Selection::expiry)
    }

    fn discard_image(&mut self) -> io::Result<()> {
        if self.image_expiry().is_some() {
            self.owned = None;
            let keys: Vec<_> = self
                .transfers
                .iter()
                .filter_map(|(&key, transfer)| (transfer.target == self.image_png).then_some(key))
                .collect();
            for key in keys {
                self.finish(key)?;
            }
        }
        Ok(())
    }

    fn clear_image(&mut self) -> io::Result<()> {
        if self.image_expiry().is_none() {
            return Ok(());
        }
        self.discard_image()?;
        // Compare and release on the server while no other X client can claim ownership.
        self.conn
            .grab_server()
            .map_err(io::Error::other)?
            .check()
            .map_err(io::Error::other)?;
        let cleared = (|| {
            if self.owner()?.window == self.window {
                self.conn
                    .set_selection_owner(x11rb::NONE, self.clipboard, x11rb::CURRENT_TIME)
                    .map_err(io::Error::other)?
                    .check()
                    .map_err(io::Error::other)?;
            }
            Ok(())
        })();
        let ungrabbed = self
            .conn
            .ungrab_server()
            .map_err(io::Error::other)?
            .check()
            .map_err(io::Error::other);
        cleared.and(ungrabbed)
    }
}

fn property_written(cookie: x11rb::cookie::VoidCookie<'_, RustConnection>) -> io::Result<bool> {
    use x11rb::errors::ReplyError;
    match cookie.check() {
        Ok(()) => Ok(true),
        // The requesting window may vanish mid-transfer. Keep the token until TTL or success.
        Err(ReplyError::X11Error(_)) => Ok(false),
        Err(error) => Err(io::Error::other(error)),
    }
}

fn subscribe(conn: &RustConnection, window: Window, clipboard: Atom) -> io::Result<()> {
    conn.xfixes_query_version(5, 0)
        .map_err(io::Error::other)?
        .reply()
        .map_err(io::Error::other)?;
    conn.xfixes_select_selection_input(
        window,
        clipboard,
        SelectionEventMask::SET_SELECTION_OWNER
            | SelectionEventMask::SELECTION_WINDOW_DESTROY
            | SelectionEventMask::SELECTION_CLIENT_CLOSE,
    )
    .map_err(io::Error::other)?
    .check()
    .map_err(io::Error::other)
}

fn cookie(
    path: &Path,
    guest_uid: u32,
    display: &[u8],
    hostname: &[u8],
) -> io::Result<Option<Vec<u8>>> {
    const LIMIT: u64 = 256 * 1024;
    let file = match OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
    {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error),
    };
    let metadata = file.metadata()?;
    if !metadata.is_file()
        || !matches!(metadata.uid(), 0) && metadata.uid() != guest_uid
        || metadata.len() > LIMIT
    {
        return Err(unavailable());
    }
    let mut buffer = Vec::new();
    file.take(LIMIT + 1).read_to_end(&mut buffer)?;
    if buffer.len() as u64 > LIMIT {
        return Err(unavailable());
    }
    let mut cursor = buffer.as_slice();
    while !cursor.is_empty() {
        let mut family = [0; 2];
        cursor.read_exact(&mut family)?;
        let family = u16::from_be_bytes(family);
        let address = auth_field(&mut cursor)?;
        let number = auth_field(&mut cursor)?;
        let method = auth_field(&mut cursor)?;
        let data = auth_field(&mut cursor)?;
        if (family == 65535 || (family == 256 && address == hostname))
            && (number.is_empty() || number == display)
            && method == b"MIT-MAGIC-COOKIE-1"
            && data.len() == 16
        {
            return Ok(Some(data.to_vec()));
        }
    }
    Ok(None)
}

fn auth_field<'a>(cursor: &mut &'a [u8]) -> io::Result<&'a [u8]> {
    let mut bytes = [0; 2];
    cursor.read_exact(&mut bytes)?;
    let len = usize::from(u16::from_be_bytes(bytes));
    let (field, rest) = cursor.split_at_checked(len).ok_or_else(unavailable)?;
    *cursor = rest;
    Ok(field)
}

#[cfg(test)]
mod tests {
    use std::{
        collections::VecDeque,
        io::{Read, Write},
        sync::{
            Mutex,
            atomic::{AtomicBool, AtomicU16, AtomicU32, AtomicUsize, Ordering},
        },
    };

    use x11rb::{
        protocol::xproto::{Depth, Format, ImageOrder, Screen, Setup},
        x11_utils::Serialize,
    };

    use super::*;

    const XFIXES: u8 = 140;
    const XFIXES_EVENT: u8 = 90;

    /// Minimal in-process X server: answers the handful of requests guestd sends with replies.
    struct FakeServer {
        writer: Arc<Mutex<UnixStream>>,
        requests: Arc<Mutex<Vec<Vec<u8>>>>,
        event_before_owner_reply: Arc<AtomicBool>,
        clipboard: Arc<AtomicU32>,
        owner: Arc<AtomicU32>,
        /// Last request sequence; events must carry it or x11rb mistakes them for a wraparound.
        sequence: Arc<AtomicU16>,
        /// Delay sync replies, holding the X thread inside a void request's `check()`.
        stall_sync: Arc<AtomicBool>,
    }

    impl FakeServer {
        fn start(xfixes: bool) -> (RustConnection, Self) {
            let (client, server) = UnixStream::pair().unwrap();
            let fake = Self {
                writer: Arc::new(Mutex::new(server.try_clone().unwrap())),
                requests: Arc::default(),
                event_before_owner_reply: Arc::default(),
                clipboard: Arc::default(),
                owner: Arc::default(),
                sequence: Arc::default(),
                stall_sync: Arc::default(),
            };
            let writer = Arc::clone(&fake.writer);
            let requests = Arc::clone(&fake.requests);
            let early = Arc::clone(&fake.event_before_owner_reply);
            let clipboard = Arc::clone(&fake.clipboard);
            let owner = Arc::clone(&fake.owner);
            let sequence = Arc::clone(&fake.sequence);
            let stall = Arc::clone(&fake.stall_sync);
            thread::spawn(move || {
                let shared = Shared {
                    writer: &writer,
                    requests: &requests,
                    early: &early,
                    clipboard: &clipboard,
                    owner: &owner,
                    last: &sequence,
                    stall: &stall,
                };
                serve(server, xfixes, &shared);
            });
            let (stream, _) = DefaultStream::from_unix_stream(client).unwrap();
            let conn =
                RustConnection::connect_to_stream_with_auth_info(stream, 0, Vec::new(), Vec::new())
                    .unwrap();
            (conn, fake)
        }

        fn session() -> (X11, Self) {
            Self::session_with(true)
        }

        fn session_with(xfixes: bool) -> (X11, Self) {
            let (conn, fake) = Self::start(xfixes);
            let x11 = X11::setup(conn, 0).unwrap();
            fake.clipboard.store(x11.clipboard, Ordering::SeqCst);
            (x11, fake)
        }

        fn send_owner_events(&self, count: usize) {
            let mut writer = self.writer.lock().unwrap();
            for _ in 0..count {
                writer
                    .write_all(&owner_event(
                        self.clipboard.load(Ordering::SeqCst),
                        self.sequence.load(Ordering::SeqCst),
                    ))
                    .unwrap();
            }
        }

        fn close(&self) {
            let _ = self
                .writer
                .lock()
                .unwrap()
                .shutdown(std::net::Shutdown::Both);
        }

        /// (window, selection, mask) of every XFixes SelectSelectionInput received so far.
        fn subscriptions(&self) -> Vec<(u32, u32, u32)> {
            let word = |r: &[u8], at: usize| u32::from_le_bytes(r[at..at + 4].try_into().unwrap());
            self.requests
                .lock()
                .unwrap()
                .iter()
                .filter(|r| r[0] == XFIXES && r[1] == 2)
                .map(|r| (word(r, 4), word(r, 8), word(r, 12)))
                .collect()
        }
    }

    fn owner_event(selection: Atom, sequence: u16) -> [u8; 32] {
        let mut event = [0; 32];
        event[0] = XFIXES_EVENT;
        event[2..4].copy_from_slice(&sequence.to_le_bytes());
        event[12..16].copy_from_slice(&selection.to_le_bytes());
        event
    }

    fn setup_bytes() -> Vec<u8> {
        let setup = Setup {
            status: 1,
            protocol_major_version: 11,
            protocol_minor_version: 0,
            length: 0,
            release_number: 0,
            resource_id_base: 0x0020_0000,
            resource_id_mask: 0x001f_ffff,
            motion_buffer_size: 0,
            maximum_request_length: u16::MAX,
            image_byte_order: ImageOrder::LSB_FIRST,
            bitmap_format_bit_order: ImageOrder::LSB_FIRST,
            bitmap_format_scanline_unit: 32,
            bitmap_format_scanline_pad: 32,
            min_keycode: 8,
            max_keycode: 255,
            vendor: b"fake".to_vec(),
            pixmap_formats: vec![Format {
                depth: 24,
                bits_per_pixel: 32,
                scanline_pad: 32,
            }],
            roots: vec![Screen {
                root: 1,
                default_colormap: 2,
                white_pixel: 0,
                black_pixel: 0,
                current_input_masks: EventMask::NO_EVENT,
                width_in_pixels: 64,
                height_in_pixels: 64,
                width_in_millimeters: 10,
                height_in_millimeters: 10,
                min_installed_maps: 1,
                max_installed_maps: 1,
                root_visual: 3,
                backing_stores: BackingStore::NOT_USEFUL,
                save_unders: false,
                root_depth: 24,
                allowed_depths: vec![Depth {
                    depth: 24,
                    visuals: Vec::new(),
                }],
            }],
        };
        let mut bytes = setup.serialize();
        let words = u16::try_from((bytes.len() - 8) / 4).unwrap();
        bytes[6..8].copy_from_slice(&words.to_le_bytes());
        bytes
    }

    struct Shared<'a> {
        writer: &'a Mutex<UnixStream>,
        requests: &'a Mutex<Vec<Vec<u8>>>,
        early: &'a AtomicBool,
        clipboard: &'a AtomicU32,
        owner: &'a AtomicU32,
        last: &'a AtomicU16,
        stall: &'a AtomicBool,
    }

    fn serve(mut stream: UnixStream, xfixes: bool, shared: &Shared<'_>) {
        let &Shared {
            writer,
            requests,
            early,
            clipboard,
            owner,
            last,
            stall,
        } = shared;
        let mut hello = [0; 12];
        if stream.read_exact(&mut hello).is_err() {
            return;
        }
        let pad = |n: usize| n.div_ceil(4) * 4;
        let auth = pad(usize::from(u16::from_le_bytes([hello[6], hello[7]])))
            + pad(usize::from(u16::from_le_bytes([hello[8], hello[9]])));
        let mut skip = vec![0; auth];
        if stream.read_exact(&mut skip).is_err() {
            return;
        }
        if writer.lock().unwrap().write_all(&setup_bytes()).is_err() {
            return;
        }
        let mut sequence: u16 = 0;
        loop {
            let mut header = [0; 4];
            if stream.read_exact(&mut header).is_err() {
                return;
            }
            let length = usize::from(u16::from_le_bytes([header[2], header[3]])) * 4;
            let mut request = header.to_vec();
            request.resize(length.max(4), 0);
            if stream.read_exact(&mut request[4..]).is_err() {
                return;
            }
            sequence = sequence.wrapping_add(1);
            last.store(sequence, Ordering::SeqCst);
            let mut reply = [0u8; 32];
            reply[0] = 1;
            reply[2..4].copy_from_slice(&sequence.to_le_bytes());
            let answer = match (request[0], request[1]) {
                // InternAtom: hand out a distinct atom per request.
                (16, _) => {
                    reply[8..12].copy_from_slice(&(100 + u32::from(sequence)).to_le_bytes());
                    true
                }
                // SetSelectionOwner and GetSelectionOwner.
                (22, _) => {
                    owner.store(word(&request, 4), Ordering::SeqCst);
                    false
                }
                (23, _) => {
                    reply[8..12].copy_from_slice(&owner.load(Ordering::SeqCst).to_le_bytes());
                    if early.load(Ordering::SeqCst) {
                        let event = owner_event(clipboard.load(Ordering::SeqCst), sequence);
                        writer.lock().unwrap().write_all(&event).unwrap();
                    }
                    true
                }
                // GetInputFocus, used by x11rb to check void requests.
                (43, _) => {
                    if stall.load(Ordering::SeqCst) {
                        thread::sleep(Duration::from_millis(500));
                    }
                    true
                }
                // QueryExtension: only XFIXES exists.
                (98, _) => {
                    let len = usize::from(u16::from_le_bytes([request[4], request[5]]));
                    if xfixes && &request[8..8 + len] == b"XFIXES" {
                        reply[8] = 1;
                        reply[9] = XFIXES;
                        reply[10] = XFIXES_EVENT;
                        reply[11] = 140;
                    }
                    true
                }
                // XFixes QueryVersion.
                (XFIXES, 0) => {
                    reply[8..12].copy_from_slice(&5u32.to_le_bytes());
                    true
                }
                _ => false,
            };
            requests.lock().unwrap().push(request);
            if answer && writer.lock().unwrap().write_all(&reply).is_err() {
                return;
            }
        }
    }

    fn word(bytes: &[u8], at: usize) -> u32 {
        u32::from_le_bytes(bytes[at..at + 4].try_into().unwrap())
    }

    fn request(x11: &mut X11, target: Atom, property: Atom) {
        x11.respond(SelectionRequestEvent {
            response_type: 30,
            sequence: 0,
            time: 0,
            owner: x11.window,
            requestor: 42,
            selection: x11.clipboard,
            target,
            property,
        })
        .unwrap();
    }

    fn own_image(x11: &mut X11, bytes: &[u8], duration: Duration) {
        let selection = Selection {
            bytes: Arc::from(bytes),
            kind: SelectionKind::Image {
                expires_at: Instant::now() + duration,
            },
        };
        let owner = x11
            .set(Some(selection), None, &AtomicU64::default())
            .unwrap();
        assert_eq!(owner.window, x11.window);
        assert!(owner.ours.is_some());
    }

    fn properties(x11: &X11, server: &FakeServer, property: Atom) -> Vec<(Atom, Vec<u8>)> {
        // A round trip ensures the server processed all preceding writes.
        x11.owner().unwrap();
        server
            .requests
            .lock()
            .unwrap()
            .iter()
            .filter(|r| r[0] == 18 && word(r, 8) == property)
            .map(|r| {
                let size = word(r, 20) as usize * usize::from(r[16] / 8);
                (word(r, 12), r[24..24 + size].to_vec())
            })
            .collect()
    }

    #[test]
    fn image_targets_and_direct_png_are_distinct_requests_and_png_is_single_use() {
        let (mut x11, server) = FakeServer::session();
        let (targets, png) = (x11.targets, x11.image_png);
        let bytes = b"\x89PNG\r\n\x1a\nsmall";
        own_image(&mut x11, bytes, Duration::from_secs(30));
        request(&mut x11, targets, 55);
        let atoms = [targets.to_le_bytes(), png.to_le_bytes()].concat();
        assert_eq!(
            properties(&x11, &server, 55),
            [(AtomEnum::ATOM.into(), atoms)]
        );
        assert!(x11.owned.is_some());
        let utf8 = x11.utf8;
        request(&mut x11, utf8, 56);
        assert!(properties(&x11, &server, 56).is_empty());
        let text = Selection {
            bytes: Arc::from(&b"host text"[..]),
            kind: SelectionKind::Text { consumed: None },
        };
        assert!(x11.set(Some(text), None, &AtomicU64::default()).is_err());
        request(&mut x11, png, 57);
        assert_eq!(properties(&x11, &server, 57), [(png, bytes.to_vec())]);
        assert!(x11.owned.is_none());
        assert_eq!(x11.owner().unwrap().window, 0);
        request(&mut x11, png, 58);
        assert!(properties(&x11, &server, 58).is_empty());
    }

    #[test]
    fn png_incr_uses_the_same_type_until_the_zero_length_terminator() {
        let (mut x11, server) = FakeServer::session();
        let png = x11.image_png;
        let original: Vec<u8> = (0..787_252).map(|i| (i % 251) as u8).collect();
        own_image(&mut x11, &original, Duration::from_secs(30));
        request(&mut x11, png, 55);
        request(&mut x11, png, 56);
        assert!(properties(&x11, &server, 56).is_empty());
        let deleted = Event::PropertyNotify(PropertyNotifyEvent {
            response_type: 28,
            sequence: 0,
            window: 42,
            atom: 55,
            time: 0,
            state: Property::DELETE,
        });
        let (changes, _) = watch::channel(0);
        for _ in original.chunks(CHUNK) {
            x11.event(deleted.clone(), &changes).unwrap();
            assert!(x11.owned.is_some());
        }
        x11.event(deleted, &changes).unwrap();
        assert!(x11.owned.is_none() && x11.transfers.is_empty());
        assert_eq!(x11.owner().unwrap().window, 0);
        let fields = properties(&x11, &server, 55);
        assert_eq!(
            fields[0],
            (x11.incr, (original.len() as u32).to_le_bytes().to_vec())
        );
        assert_eq!(fields.last().unwrap(), &(png, vec![]));
        let mut readback = Vec::new();
        for (target, bytes) in &fields[1..] {
            assert_eq!(*target, png);
            assert!(bytes.len() <= CHUNK);
            readback.extend_from_slice(bytes);
        }
        assert_eq!(readback, original);
    }

    #[test]
    fn expiry_and_clear_release_images_without_releasing_an_external_owner() {
        let (mut x11, server) = FakeServer::session();
        own_image(&mut x11, b"image", Duration::from_secs(30));
        let mut deadline = x11.deadline().unwrap();
        assert!(deadline > Instant::now());
        deadline = Instant::now();
        x11.owned.as_mut().unwrap().kind = SelectionKind::Image {
            expires_at: deadline,
        };
        x11.expire().unwrap();
        assert!(x11.owned.is_none() && x11.deadline().is_none());
        assert_eq!(x11.owner().unwrap().window, 0);
        own_image(&mut x11, b"image", Duration::from_secs(30));
        server.owner.store(42, Ordering::SeqCst);
        x11.clear_image().unwrap();
        assert!(x11.owned.is_none());
        assert_eq!(x11.owner().unwrap().window, 42);
    }

    fn readable(fd: RawFd) -> bool {
        let mut pollfd = libc::pollfd {
            fd,
            events: libc::POLLIN,
            revents: 0,
        };
        // SAFETY: one initialized pollfd that outlives the call.
        unsafe { libc::poll(&mut pollfd, 1, 0) == 1 }
    }

    fn settle(fd: RawFd) {
        let deadline = Instant::now() + Duration::from_secs(2);
        while !readable(fd) && Instant::now() < deadline {
            thread::yield_now();
        }
    }

    #[test]
    fn setup_subscribes_to_clipboard_owner_changes() {
        let (x11, server) = FakeServer::session();
        assert_eq!(
            server.subscriptions(),
            vec![(x11.window, x11.clipboard, 0b111)]
        );
    }

    #[test]
    fn xfixes_events_bump_the_change_counter() {
        let (mut x11, server) = FakeServer::session();
        let (changes, seen) = watch::channel(0);
        server.send_owner_events(1);
        settle(x11.conn.stream().as_raw_fd());
        x11.dispatch(&changes).unwrap();
        assert_eq!(*seen.borrow(), 1);
    }

    #[test]
    fn dispatch_drains_every_queued_event_in_bounded_rounds() {
        let (mut x11, server) = FakeServer::session();
        let (changes, seen) = watch::channel(0);
        server.send_owner_events(200);
        settle(x11.conn.stream().as_raw_fd());
        // A capped round reports more work instead of starving requests and hang-up checks.
        assert!(x11.dispatch(&changes).unwrap());
        assert_eq!(*seen.borrow(), MAX_EVENTS as u64);
        assert!(!x11.dispatch(&changes).unwrap());
        assert_eq!(*seen.borrow(), 200);
        assert!(!readable(x11.conn.stream().as_raw_fd()));
    }

    /// Scripted event source: `settle` may enqueue events, as x11rb's flush does when it must
    /// read while waiting for the socket to become writable.
    #[derive(Default)]
    struct ScriptedPump {
        queue: VecDeque<u32>,
        on_settle: VecDeque<Vec<u32>>,
        endless: bool,
        handled: Vec<u32>,
        settles: usize,
    }

    impl EventPump for ScriptedPump {
        type Event = u32;

        fn next_event(&mut self) -> io::Result<Option<u32>> {
            Ok(self.queue.pop_front().or(self.endless.then_some(0)))
        }

        fn handle_event(&mut self, event: u32) -> io::Result<()> {
            self.handled.push(event);
            Ok(())
        }

        fn settle(&mut self) -> io::Result<()> {
            self.settles += 1;
            if let Some(events) = self.on_settle.pop_front() {
                self.queue.extend(events);
            }
            Ok(())
        }
    }

    #[test]
    fn pump_redrains_events_queued_by_the_final_flush() {
        let mut source = ScriptedPump {
            queue: [1].into(),
            on_settle: [vec![2, 3], vec![4]].into(),
            ..ScriptedPump::default()
        };
        assert!(!pump(&mut source).unwrap());
        assert_eq!(source.handled, [1, 2, 3, 4]);
        assert!(source.queue.is_empty());
        assert_eq!(source.settles, 3);
    }

    #[test]
    fn pump_yields_under_an_endless_stream_after_expiring_transfers() {
        let mut source = ScriptedPump {
            endless: true,
            ..ScriptedPump::default()
        };
        assert!(pump(&mut source).unwrap());
        assert_eq!(source.handled.len(), MAX_EVENTS);
        assert_eq!(source.settles, 1);
    }

    #[test]
    fn missing_xfixes_keeps_the_basic_session() {
        let (x11, server) = FakeServer::session_with(false);
        assert!(!x11.selection_events);
        assert!(server.subscriptions().is_empty());
        assert_eq!(x11.owner().unwrap().window, 0);
    }

    #[tokio::test]
    async fn thread_reports_missing_xfixes_without_reconnecting() {
        let connects = Arc::new(AtomicUsize::new(0));
        let servers = Arc::new(Mutex::new(Vec::new()));
        let clipboard = {
            let connects = Arc::clone(&connects);
            let servers = Arc::clone(&servers);
            Clipboard::spawn(move || {
                connects.fetch_add(1, Ordering::SeqCst);
                let (x11, server) = FakeServer::session_with(false);
                servers.lock().unwrap().push(server);
                Ok(x11)
            })
            .unwrap()
        };
        let mut events = clipboard.selection_events();
        timeout(
            Duration::from_secs(2),
            events.wait_for(|available| !available),
        )
        .await
        .expect("missing XFixes was not reported")
        .unwrap();
        assert!(clipboard.owner().await.is_ok());
        tokio::time::sleep(RECONNECT * 2).await;
        assert!(clipboard.owner().await.is_ok());
        assert_eq!(connects.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn dispatch_handles_events_read_while_waiting_for_a_reply() {
        let (mut x11, server) = FakeServer::session();
        let (changes, seen) = watch::channel(0);
        server
            .event_before_owner_reply
            .store(true, Ordering::SeqCst);
        x11.owner().unwrap();
        // The event now sits in x11rb's queue, invisible to poll(2) on the socket.
        assert!(!readable(x11.conn.stream().as_raw_fd()));
        x11.dispatch(&changes).unwrap();
        assert_eq!(*seen.borrow(), 1);
    }

    #[test]
    fn wait_honours_deadline_and_wake() {
        let wake = Wake::new().unwrap();
        let start = Instant::now();
        wait(None, &wake, Some(start + Duration::from_millis(30))).unwrap();
        assert!(start.elapsed() >= Duration::from_millis(30));

        wake.notify();
        let start = Instant::now();
        wait(None, &wake, None).unwrap();
        assert!(start.elapsed() < Duration::from_secs(1));
        // The wake was consumed, so the next wait blocks until its deadline again.
        let start = Instant::now();
        wait(None, &wake, Some(start + Duration::from_millis(30))).unwrap();
        assert!(start.elapsed() >= Duration::from_millis(30));
    }

    async fn next_change(changes: &mut watch::Receiver<u64>) -> u64 {
        timeout(Duration::from_secs(2), changes.changed())
            .await
            .expect("change counter did not move")
            .unwrap();
        *changes.borrow_and_update()
    }

    #[tokio::test]
    async fn thread_resubscribes_and_marks_dirty_after_reconnect() {
        let servers = Arc::new(Mutex::new(Vec::new()));
        let connects = Arc::new(AtomicUsize::new(0));
        let clipboard = {
            let servers = Arc::clone(&servers);
            let connects = Arc::clone(&connects);
            Clipboard::spawn(move || {
                connects.fetch_add(1, Ordering::SeqCst);
                let (x11, server) = FakeServer::session();
                servers.lock().unwrap().push(server);
                Ok(x11)
            })
            .unwrap()
        };
        let mut changes = clipboard.changes();
        assert_eq!(next_change(&mut changes).await, 1);
        assert!(clipboard.owner().await.is_ok());

        // An XFixes event alone, with no request pending, must wake the blocked thread.
        servers.lock().unwrap()[0].send_owner_events(1);
        assert_eq!(next_change(&mut changes).await, 2);

        servers.lock().unwrap()[0].close();
        assert_eq!(next_change(&mut changes).await, 3);
        assert_eq!(connects.load(Ordering::SeqCst), 2);
        {
            let servers = servers.lock().unwrap();
            assert_eq!(servers[1].subscriptions().len(), 1);
            servers[1].send_owner_events(1);
        }
        assert_eq!(next_change(&mut changes).await, 4);
    }

    #[tokio::test]
    async fn thread_handles_events_queued_by_request_replies() {
        let servers = Arc::new(Mutex::new(Vec::new()));
        let clipboard = {
            let servers = Arc::clone(&servers);
            Clipboard::spawn(move || {
                let (x11, server) = FakeServer::session();
                server
                    .event_before_owner_reply
                    .store(true, Ordering::SeqCst);
                servers.lock().unwrap().push(server);
                Ok(x11)
            })
            .unwrap()
        };
        let mut changes = clipboard.changes();
        assert_eq!(next_change(&mut changes).await, 1);
        // The event arrives with the reply, so only draining after the request can see it.
        assert!(clipboard.owner().await.is_ok());
        assert_eq!(next_change(&mut changes).await, 2);
    }

    #[tokio::test]
    async fn cancelled_set_still_counts_the_issued_write() {
        let servers = Arc::new(Mutex::new(Vec::new()));
        let clipboard = {
            let servers = Arc::clone(&servers);
            Clipboard::spawn(move || {
                let (x11, server) = FakeServer::session();
                servers.lock().unwrap().push(server);
                Ok(x11)
            })
            .unwrap()
        };
        let mut changes = clipboard.changes();
        assert_eq!(next_change(&mut changes).await, 1);
        servers.lock().unwrap()[0]
            .stall_sync
            .store(true, Ordering::SeqCst);
        assert_eq!(clipboard.write_generation(), 0);

        // The RPC is dropped while the X thread still waits for SetSelectionOwner to be checked.
        let set = clipboard.set(Some("world".into()), None, None);
        assert!(timeout(Duration::from_millis(100), set).await.is_err());
        let issued = servers.lock().unwrap()[0]
            .requests
            .lock()
            .unwrap()
            .iter()
            .any(|request| request[0] == 22);
        assert!(issued);
        timeout(Duration::from_secs(2), async {
            while clipboard.write_generation() == 0 {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("issued X11 write was not counted");
        assert_eq!(clipboard.write_generation(), 1);
    }

    #[tokio::test]
    async fn thread_retries_connecting_without_requests() {
        let connects = Arc::new(AtomicUsize::new(0));
        let servers = Arc::new(Mutex::new(Vec::new()));
        let clipboard = {
            let connects = Arc::clone(&connects);
            let servers = Arc::clone(&servers);
            Clipboard::spawn(move || {
                if connects.fetch_add(1, Ordering::SeqCst) == 0 {
                    return Err(unavailable());
                }
                let (x11, server) = FakeServer::session();
                servers.lock().unwrap().push(server);
                Ok(x11)
            })
            .unwrap()
        };
        let mut changes = clipboard.changes();
        assert_eq!(next_change(&mut changes).await, 1);
        assert_eq!(connects.load(Ordering::SeqCst), 2);
    }

    #[test]
    fn resize_preserves_only_browser_pixels_while_mapped() {
        let hints = browser_resize_attributes(true, BackingStore::NOT_USEFUL).unwrap();
        assert_eq!(hints.backing_store, Some(BackingStore::WHEN_MAPPED));
        assert_eq!(hints.background_pixmap, Some(x11rb::NONE));
        assert!(browser_resize_attributes(false, BackingStore::NOT_USEFUL).is_none());
        // The window watcher polls repeatedly. Leave existing backing policies alone.
        assert!(browser_resize_attributes(true, BackingStore::WHEN_MAPPED).is_none());
        assert!(browser_resize_attributes(true, BackingStore::ALWAYS).is_none());
    }

    #[test]
    fn chromium_window_class_matches_instance_or_class_exactly() {
        assert!(is_chromium_class(b"profile\0Chromium\0"));
        assert!(is_chromium_class(b"chromium\0other\0"));
        assert!(!is_chromium_class(b"chromium-helper\0Other\0"));
        assert!(!is_chromium_class(b""));
    }

    #[test]
    fn geometry_window_selection_prefers_browser_role_over_popup() {
        assert!(is_browser_window_role(b"browser"));
        assert!(is_browser_window_role(b"browser\0"));
        assert!(!is_browser_window_role(b"pop-up"));
        assert!(!is_browser_window_role(b""));

        // Floating OAuth pop-up preceding the main browser window must not hijack geometry.
        assert_eq!(
            pick_chromium_geometry_window([(10, false), (20, true), (30, true)]),
            Some(20)
        );
        // Falls back to the first viewable Chromium window if no browser-role window exists.
        assert_eq!(
            pick_chromium_geometry_window([(10, false), (20, false)]),
            Some(10)
        );
        assert_eq!(pick_chromium_geometry_window([]), None);
    }
}
