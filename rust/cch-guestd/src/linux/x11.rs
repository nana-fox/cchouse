//! X11 CLIPBOARD ownership and INCR replies. Reading external selections is
//! delegated to xclip, which handles the requestor side of ICCCM transfers.

use std::{
    collections::HashMap,
    fs::OpenOptions,
    io::{self, Read},
    os::unix::{
        fs::{MetadataExt, OpenOptionsExt},
        net::UnixStream,
    },
    path::{Path, PathBuf},
    sync::{Arc, mpsc},
    thread,
    time::{Duration, Instant},
};

use tokio::{sync::oneshot, time::timeout};
use x11rb::{
    connection::Connection,
    protocol::{
        Event,
        xproto::{
            Atom, AtomEnum, ChangeWindowAttributesAux, ConnectionExt, CreateWindowAux, EventMask,
            MapState, PropMode, Property, PropertyNotifyEvent, SELECTION_NOTIFY_EVENT,
            SelectionNotifyEvent, SelectionRequestEvent, Window, WindowClass,
        },
    },
    rust_connection::{DefaultStream, RustConnection},
    wrapper::ConnectionExt as _,
};

const X11_WAIT: Duration = Duration::from_secs(2);
const POLL: Duration = Duration::from_millis(10);
const CHUNK: usize = 64 * 1024;
const MAX_TRANSFERS: usize = 16;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) struct Geometry {
    pub(crate) width: u16,
    pub(crate) height: u16,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) struct Owner {
    pub(crate) window: Window,
    pub(crate) ours: Option<u64>,
}

enum Request {
    Owner(oneshot::Sender<io::Result<Owner>>),
    Geometry(oneshot::Sender<io::Result<Geometry>>),
    Set {
        text: Option<String>,
        expected: Option<Owner>,
        consumed: Option<oneshot::Sender<()>>,
        reply: oneshot::Sender<io::Result<Owner>>,
    },
}

pub(crate) struct Clipboard {
    tx: mpsc::SyncSender<Request>,
}

impl Clipboard {
    pub(crate) fn new(display: String, xauthority: PathBuf, uid: u32) -> io::Result<Self> {
        let (tx, rx) = mpsc::sync_channel(16);
        thread::Builder::new()
            .name("cch-x11-selection".into())
            .spawn(move || {
                run(&display, &xauthority, uid, rx);
            })?;
        Ok(Self { tx })
    }

    pub(crate) async fn owner(&self) -> io::Result<Owner> {
        let (send, reply) = oneshot::channel();
        self.tx
            .try_send(Request::Owner(send))
            .map_err(|_| unavailable())?;
        await_reply(reply).await
    }

    pub(crate) async fn geometry(&self) -> io::Result<Geometry> {
        let (send, reply) = oneshot::channel();
        self.tx
            .try_send(Request::Geometry(send))
            .map_err(|_| unavailable())?;
        await_reply(reply).await
    }

    pub(crate) async fn set(
        &self,
        text: Option<String>,
        expected: Option<Owner>,
        consumed: Option<oneshot::Sender<()>>,
    ) -> io::Result<Owner> {
        let (reply, result) = oneshot::channel();
        self.tx
            .try_send(Request::Set {
                text,
                expected,
                consumed,
                reply,
            })
            .map_err(|_| unavailable())?;
        await_reply(result).await
    }
}

async fn await_reply<T>(reply: oneshot::Receiver<io::Result<T>>) -> io::Result<T> {
    timeout(X11_WAIT, reply)
        .await
        .map_err(|_| unavailable())?
        .map_err(|_| unavailable())?
}

fn unavailable() -> io::Error {
    io::Error::other("X11 clipboard unavailable")
}

fn run(display: &str, xauthority: &Path, uid: u32, inbox: mpsc::Receiver<Request>) {
    let mut x11 = None;
    let mut reconnect = Instant::now();
    loop {
        if let Some(session) = &mut x11
            && X11::dispatch(session).is_err()
        {
            x11 = None;
        }
        let request = match inbox.recv_timeout(POLL) {
            Ok(request) => request,
            Err(mpsc::RecvTimeoutError::Timeout) => continue,
            Err(mpsc::RecvTimeoutError::Disconnected) => return,
        };
        if x11.is_none() && Instant::now() >= reconnect {
            x11 = X11::connect(display, xauthority, uid).ok();
            reconnect = Instant::now() + Duration::from_millis(300);
        }
        match request {
            Request::Owner(reply) => {
                let _ = reply.send(x11.as_ref().map_or_else(|| Err(unavailable()), X11::owner));
            }
            Request::Geometry(reply) => {
                let _ = reply.send(
                    x11.as_ref()
                        .map_or_else(|| Err(unavailable()), X11::geometry),
                );
            }
            Request::Set {
                text,
                expected,
                consumed,
                reply,
            } => {
                if !reply.is_closed() {
                    let result = x11
                        .as_mut()
                        .map_or_else(|| Err(unavailable()), |x| x.set(text, expected, consumed));
                    let _ = reply.send(result);
                }
            }
        }
    }
}

struct X11 {
    conn: RustConnection,
    root: Window,
    window: Window,
    wm_check: Atom,
    wm_name: Atom,
    client_list: Atom,
    clipboard: Atom,
    targets: Atom,
    utf8: Atom,
    text: Atom,
    incr: Atom,
    owned: Option<Selection>,
    serial: u64,
    transfers: HashMap<(Window, Atom), Transfer>,
}

struct Selection {
    bytes: Arc<[u8]>,
    consumed: Option<oneshot::Sender<()>>,
}

struct Transfer {
    bytes: Arc<[u8]>,
    offset: usize,
    target: Atom,
    deadline: Instant,
}

impl X11 {
    fn connect(display: &str, xauthority: &Path, uid: u32) -> io::Result<Self> {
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
        let name = if cookie.is_empty() {
            Vec::new()
        } else {
            b"MIT-MAGIC-COOKIE-1".to_vec()
        };
        let conn = RustConnection::connect_to_stream_with_auth_info(stream, screen, name, cookie)
            .map_err(io::Error::other)?;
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
        Ok(Self {
            root,
            window,
            wm_check: intern(b"_NET_SUPPORTING_WM_CHECK")?,
            wm_name: intern(b"_NET_WM_NAME")?,
            client_list: intern(b"_NET_CLIENT_LIST")?,
            clipboard: intern(b"CLIPBOARD")?,
            targets: intern(b"TARGETS")?,
            utf8: intern(b"UTF8_STRING")?,
            text: intern(b"TEXT")?,
            incr: intern(b"INCR")?,
            conn,
            owned: None,
            serial: 0,
            transfers: HashMap::new(),
        })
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
        for window in clients.value32().ok_or_else(unavailable)? {
            let Ok(class) = self.property(window, AtomEnum::WM_CLASS, AtomEnum::STRING, 64) else {
                continue;
            };
            if !class
                .value
                .split(|&byte| byte == 0)
                .any(|name| name.eq_ignore_ascii_case(b"chromium"))
            {
                continue;
            }
            let geometry = self
                .conn
                .get_window_attributes(window)
                .map_err(io::Error::other)?
                .reply();
            if !geometry.is_ok_and(|reply| reply.map_state == MapState::VIEWABLE) {
                continue;
            }
            let layout = self
                .conn
                .get_geometry(window)
                .map_err(io::Error::other)?
                .reply()
                .map_err(io::Error::other)?;
            return Ok(Geometry {
                width: layout.width,
                height: layout.height,
            });
        }
        Err(unavailable())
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
        text: Option<String>,
        expected: Option<Owner>,
        consumed: Option<oneshot::Sender<()>>,
    ) -> io::Result<Owner> {
        if let Some(expected) = expected
            && self.owner()? != expected
        {
            return Err(io::Error::other(
                "clipboard was changed by another application",
            ));
        }
        self.serial = self.serial.wrapping_add(1);
        let window = if text.is_some() {
            self.window
        } else {
            x11rb::NONE
        };
        self.conn
            .set_selection_owner(window, self.clipboard, x11rb::CURRENT_TIME)
            .map_err(io::Error::other)?
            .check()
            .map_err(io::Error::other)?;
        self.owned = text.map(|text| Selection {
            bytes: Arc::from(text.into_bytes()),
            consumed,
        });
        let owner = self.owner()?;
        if owner.window != window {
            self.owned = None;
            return Err(io::Error::other("could not take clipboard ownership"));
        }
        Ok(owner)
    }

    fn dispatch(&mut self) -> io::Result<()> {
        for _ in 0..128 {
            let Some(event) = self.conn.poll_for_event().map_err(io::Error::other)? else {
                break;
            };
            match event {
                Event::SelectionRequest(request) => self.respond(request)?,
                Event::SelectionClear(event) if event.selection == self.clipboard => {
                    if self.owner()?.window != self.window {
                        self.owned = None;
                    }
                }
                Event::PropertyNotify(event) if event.state == Property::DELETE => {
                    self.chunk(event)?
                }
                _ => {}
            }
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

    fn respond(&mut self, request: SelectionRequestEvent) -> io::Result<()> {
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
        if request.selection == self.clipboard && self.owned.is_some() {
            if request.target == self.targets {
                self.conn
                    .change_property32(
                        PropMode::REPLACE,
                        request.requestor,
                        property,
                        AtomEnum::ATOM,
                        &[self.targets, self.utf8, self.text],
                    )
                    .map_err(io::Error::other)?;
                reply.property = property;
            } else if (request.target == self.utf8 || request.target == self.text)
                && self.send_selection(request.requestor, property)?
            {
                reply.property = property;
            }
        }
        self.conn
            .send_event(false, request.requestor, EventMask::NO_EVENT, reply)
            .map_err(io::Error::other)?;
        self.conn.flush().map_err(io::Error::other)
    }

    fn send_selection(&mut self, window: Window, property: Atom) -> io::Result<bool> {
        let owned = self.owned.as_mut().expect("selection owner checked");
        if owned.bytes.len() <= CHUNK {
            self.conn
                .change_property8(PropMode::REPLACE, window, property, self.utf8, &owned.bytes)
                .map_err(io::Error::other)?;
            if let Some(consume) = owned.consumed.take() {
                let _ = consume.send(());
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
                target: self.utf8,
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
        self.conn
            .change_property8(
                PropMode::REPLACE,
                key.0,
                key.1,
                transfer.target,
                &transfer.bytes[transfer.offset..end],
            )
            .map_err(io::Error::other)?;
        if end == transfer.offset {
            self.finish(key)?;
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
