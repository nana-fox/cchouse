use std::{collections::BTreeSet, fs, io, os::unix::fs::MetadataExt};

use serde_json::{Value, json};
use x11rb::{
    connection::Connection,
    protocol::xproto::{Atom, AtomEnum, ClientMessageEvent, ConnectionExt, EventMask, Window},
    rust_connection::RustConnection,
};

use super::store::invalid;
use crate::linux::{user::GuestUser, x11};

#[derive(Clone, Copy, PartialEq, Eq)]
enum Target {
    Browser,
    App,
}

#[derive(Default)]
pub(super) struct Snapshot {
    active: Option<Target>,
    pub has_window: bool,
}

impl Snapshot {
    pub(super) fn focus(&self, instance: Option<&str>) -> Value {
        match (self.active, instance) {
            (Some(Target::Browser), _) => json!({"target":"browser"}),
            (Some(Target::App), Some(id)) => {
                json!({"target":"app", "app_id":super::wire::APP, "instance_id":id})
            }
            _ => json!({"target":"none"}),
        }
    }

    pub(super) fn active_app(&self) -> bool {
        self.active == Some(Target::App)
    }

    #[cfg(test)]
    pub(super) fn test_browser() -> Self {
        Self {
            active: Some(Target::Browser),
            has_window: false,
        }
    }

    #[cfg(test)]
    pub(super) fn test_browser_with_app_window() -> Self {
        Self {
            active: Some(Target::Browser),
            has_window: true,
        }
    }

    #[cfg(test)]
    pub(super) fn test_app() -> Self {
        Self {
            active: Some(Target::App),
            has_window: true,
        }
    }

    #[cfg(test)]
    pub(super) fn test_none(has_window: bool) -> Self {
        Self {
            active: None,
            has_window,
        }
    }
}

pub(super) fn sample(user: &GuestUser, pids: &BTreeSet<i32>) -> io::Result<Snapshot> {
    let (conn, screen) = x11::connect_local(&user.display, &user.xauthority, user.uid(), true)?;
    let root = conn.setup().roots.get(screen).ok_or_else(invalid)?.root;
    let windows = Windows::new(&conn, root, user, pids)?;
    windows.sample()
}

pub(super) fn activate(
    user: &GuestUser,
    pids: &BTreeSet<i32>,
    app: bool,
) -> io::Result<Option<Snapshot>> {
    let (conn, screen) = x11::connect_local(&user.display, &user.xauthority, user.uid(), true)?;
    let root = conn.setup().roots.get(screen).ok_or_else(invalid)?.root;
    let windows = Windows::new(&conn, root, user, pids)?;
    let target = if app { Target::App } else { Target::Browser };
    let Some(window) = windows
        .clients
        .iter()
        .rev()
        .copied()
        .find(|&window| windows.owner(window) == Some(target))
    else {
        return Ok(None);
    };
    if windows.active()? != window {
        conn.send_event(
            false,
            root,
            EventMask::SUBSTRUCTURE_NOTIFY | EventMask::SUBSTRUCTURE_REDIRECT,
            ClientMessageEvent::new(32, window, windows.active, [2, 0, 0, 0, 0]),
        )
        .map_err(io::Error::other)?
        .check()
        .map_err(io::Error::other)?;
        for _ in 0..15 {
            if windows.active()? == window {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(12));
        }
    }
    windows.sample().map(Some)
}

struct Windows<'a> {
    conn: &'a RustConnection,
    root: Window,
    active: Atom,
    pid: Atom,
    clients: Vec<Window>,
    user: &'a GuestUser,
    pids: &'a BTreeSet<i32>,
}

impl<'a> Windows<'a> {
    fn new(
        conn: &'a RustConnection,
        root: Window,
        user: &'a GuestUser,
        pids: &'a BTreeSet<i32>,
    ) -> io::Result<Self> {
        let atom = |name| -> io::Result<Atom> {
            Ok(conn
                .intern_atom(true, name)
                .map_err(io::Error::other)?
                .reply()
                .map_err(io::Error::other)?
                .atom)
        };
        let clients = conn
            .get_property(
                false,
                root,
                atom(b"_NET_CLIENT_LIST_STACKING")?,
                AtomEnum::WINDOW,
                0,
                256,
            )
            .map_err(io::Error::other)?
            .reply()
            .map_err(io::Error::other)?
            .value32()
            .into_iter()
            .flatten()
            .collect();
        Ok(Self {
            conn,
            root,
            active: atom(b"_NET_ACTIVE_WINDOW")?,
            pid: atom(b"_NET_WM_PID")?,
            clients,
            user,
            pids,
        })
    }

    fn active(&self) -> io::Result<Window> {
        Ok(self
            .conn
            .get_property(false, self.root, self.active, AtomEnum::WINDOW, 0, 1)
            .map_err(io::Error::other)?
            .reply()
            .map_err(io::Error::other)?
            .value32()
            .and_then(|mut items| items.next())
            .unwrap_or_default())
    }

    fn sample(&self) -> io::Result<Snapshot> {
        let active = self.active()?;
        Ok(Snapshot {
            active: self
                .clients
                .contains(&active)
                .then(|| self.owner(active))
                .flatten(),
            has_window: self
                .clients
                .iter()
                .any(|&window| self.owner(window) == Some(Target::App)),
        })
    }

    fn owner(&self, mut window: Window) -> Option<Target> {
        // Walk only within this authenticated session's actual EWMH client list.
        // A modal child's PID can be absent, but its transient chain cannot
        // cross to an unrecognized or destroyed XID.
        for _ in 0..8 {
            if !self.clients.contains(&window) {
                return None;
            }
            let properties = self
                .conn
                .get_property(false, window, AtomEnum::WM_CLASS, AtomEnum::STRING, 0, 64)
                .ok()?
                .reply()
                .ok()?;
            let pid = self
                .conn
                .get_property(false, window, self.pid, AtomEnum::CARDINAL, 0, 1)
                .ok()?
                .reply()
                .ok()?
                .value32()
                .and_then(|mut items| items.next())
                .and_then(|n| i32::try_from(n).ok());
            if let Some(pid) = pid {
                if self.pids.contains(&pid) {
                    return Some(Target::App);
                }
                let class = properties.value.split(|&byte| byte == 0).nth(1);
                let process = format!("/proc/{pid}/exe");
                if class.is_some_and(|class| class.eq_ignore_ascii_case(b"Chromium"))
                    && fs::metadata(format!("/proc/{pid}"))
                        .is_ok_and(|meta| meta.uid() == self.user.uid())
                    && fs::read_link(process)
                        .is_ok_and(|path| path.starts_with("/usr/lib/chromium"))
                {
                    return Some(Target::Browser);
                }
            }
            window = self
                .conn
                .get_property(
                    false,
                    window,
                    AtomEnum::WM_TRANSIENT_FOR,
                    AtomEnum::WINDOW,
                    0,
                    1,
                )
                .ok()?
                .reply()
                .ok()?
                .value32()?
                .next()?;
        }
        None
    }
}
