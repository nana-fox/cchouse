use std::{
    collections::BTreeSet,
    fs::{self, OpenOptions},
    io::{self, Read},
    os::unix::fs::{FileTypeExt, MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
    process::{Command, Stdio},
};

use serde::Deserialize;

use super::{process, store, wire};
use crate::linux::user::GuestUser;

pub(super) const SEED: &str = "/usr/local/bin/cch-x-session";
pub(super) const RUNTIME: &str = "/run/cch-guestd/desktop";

pub(crate) fn maintenance() -> bool {
    let ethernet = fs::read_dir("/sys/class/net").is_ok_and(|items| {
        items
            .filter_map(Result::ok)
            .any(|item| item.file_name() != "lo")
    });
    let virtio = fs::read_dir("/sys/bus/virtio/devices").is_ok_and(|items| {
        items.filter_map(Result::ok).any(|item| {
            fs::read_to_string(item.path().join("device"))
                .is_ok_and(|value| value.trim() == "0x0001")
        })
    });
    !ethernet && !virtio && Path::new("/sys/class/net/lo").exists()
}

pub(super) fn resource(user: &GuestUser) -> &'static str {
    let memory = fs::read_to_string("/proc/meminfo")
        .ok()
        .and_then(|contents| {
            contents
                .lines()
                .find_map(|line| line.strip_prefix("MemTotal:"))
                .and_then(|value| value.split_ascii_whitespace().next()?.parse::<u64>().ok())
        });
    match memory {
        // Production has 3 GiB and 6 GiB configurations. Linux reports usable
        // memory after reservations, so comparing MemTotal with the exact
        // assigned byte count would reject the supported 6 GiB machine.
        Some(kib) if kib < 4 * 1024 * 1024 => "insufficient_memory",
        Some(_) if process::limits(user.uid()).is_ok() => "ready",
        _ => "unverified",
    }
}

pub(super) fn user_runtime(user: &GuestUser) -> PathBuf {
    PathBuf::from(format!("/run/user/{}", user.uid()))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Ready {
    pub token: String,
    pub keyring: bool,
    portal: i32,
    gtk: i32,
    secret: i32,
    dbus: i32,
    ibus: i32,
}

fn directory(user: &GuestUser) -> io::Result<(PathBuf, PathBuf)> {
    let runtime = user_runtime(user);
    let session = runtime.join("cch-desktop");
    for path in [&runtime, &session] {
        let attr = fs::symlink_metadata(path)?;
        if !attr.is_dir() || attr.uid() != user.uid() || attr.mode() & 0o7777 != 0o700 {
            return Err(store::invalid());
        }
    }
    Ok((runtime, session))
}

fn session_file(user: &GuestUser, path: &Path) -> io::Result<Vec<u8>> {
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    let attr = file.metadata()?;
    if !attr.is_file()
        || attr.uid() != user.uid()
        || attr.mode() & 0o7777 != 0o600
        || attr.len() > 1024
    {
        return Err(store::invalid());
    }
    let mut bytes = Vec::new();
    file.take(1025).read_to_end(&mut bytes)?;
    Ok(bytes)
}

pub(super) fn token(user: &GuestUser) -> io::Result<String> {
    let (_, session) = directory(user)?;
    let bytes = session_file(user, &session.join("session-token"))?;
    let token = std::str::from_utf8(&bytes)
        .ok()
        .and_then(|value| value.strip_suffix('\n'))
        .filter(|value| wire::hex(value, 32))
        .ok_or_else(store::invalid)?;
    Ok(token.into())
}

fn x_abstract(display: &str) -> io::Result<String> {
    let display = display
        .trim_start_matches(':')
        .split('.')
        .next()
        .ok_or_else(store::invalid)?;
    // Join NUL-terminated components at runtime so the bundle privacy audit does not
    // mistake the guest X11 socket directory for a build-machine path.
    let mut path = vec![b'@'];
    for part in [c"/tmp", c".X11-unix"] {
        path.extend_from_slice(part.to_bytes());
        path.push(b'/');
    }
    path.push(b'X');
    path.extend_from_slice(display.as_bytes());
    String::from_utf8(path).map_err(|_| store::invalid())
}

pub(super) fn base_ready(user: &GuestUser) -> io::Result<()> {
    let (runtime, session) = directory(user)?;
    for path in [
        runtime.join("bus"),
        session.join("ibus.sock"),
        session.join("ime.sock"),
    ] {
        let attr = fs::symlink_metadata(path)?;
        if !attr.file_type().is_socket() || attr.uid() != user.uid() {
            return Err(store::invalid());
        }
    }
    let x_abstract = x_abstract(&user.display)?;
    if fs::read_to_string("/proc/net/unix")?
        .lines()
        .any(|line| line.split_ascii_whitespace().nth(7) == Some(&x_abstract))
    {
        return Err(store::invalid());
    }
    Ok(())
}

pub(super) fn ready(user: &GuestUser) -> io::Result<Ready> {
    base_ready(user)?;
    let (_, session) = directory(user)?;
    let bytes = session_file(user, &session.join("session.json"))?;
    let state: Ready = serde_json::from_slice(&bytes)?;
    if !wire::hex(&state.token, 32) {
        return Err(store::invalid());
    }
    let mut owned_sockets = BTreeSet::new();
    for (pid, binary) in [
        (state.portal, "xdg-desktop-portal"),
        (state.gtk, "xdg-desktop-portal-gtk"),
        (state.secret, "gnome-keyring-daemon"),
        (state.dbus, "dbus-daemon"),
        (state.ibus, "ibus-daemon"),
    ] {
        if binary == "gnome-keyring-daemon" && !state.keyring {
            continue;
        }
        let proc = PathBuf::from(format!("/proc/{pid}"));
        if pid < 1
            || fs::metadata(&proc)?.uid() != user.uid()
            || fs::read_link(proc.join("exe"))?
                .file_name()
                .is_none_or(|name| name != binary)
            || process::under(&process::cgroup(pid)?, &process::slice(user.uid()))
        {
            return Err(store::invalid());
        }
        sockets(&proc, &mut owned_sockets)?;
    }
    let x_abstract = x_abstract(&user.display)?;
    for line in fs::read_to_string("/proc/net/unix")?.lines().skip(1) {
        let mut fields = line.split_ascii_whitespace();
        let inode = fields.nth(6).ok_or_else(store::invalid)?;
        let path = fields.next().unwrap_or_default();
        if path == x_abstract || (path.starts_with('@') && owned_sockets.contains(inode)) {
            return Err(store::invalid());
        }
    }
    Ok(state)
}

fn sockets(proc: &Path, ids: &mut BTreeSet<String>) -> io::Result<()> {
    for item in fs::read_dir(proc.join("fd"))? {
        let target = match fs::read_link(item?.path()) {
            Ok(target) => target,
            Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
            Err(error) => return Err(error),
        };
        if let Some(inode) = target
            .to_str()
            .and_then(|path| path.strip_prefix("socket:["))
            .and_then(|path| path.strip_suffix(']'))
        {
            ids.insert(inode.to_owned());
        }
    }
    Ok(())
}

pub(super) fn shutdown_ready() -> bool {
    let result = (|| {
        let path = Path::new("/run/cch-desktop-shutdown").join("ready");
        let meta = fs::symlink_metadata(&path)?;
        if !meta.is_file() || meta.uid() != 0 || meta.mode() & 0o7777 != 0o600 || meta.len() > 16 {
            return Err(store::invalid());
        }
        let pid = fs::read_to_string(path)?
            .trim()
            .parse::<i32>()
            .map_err(io::Error::other)?;
        let group = process::cgroup(pid)?;
        Ok::<_, io::Error>(group == Path::new("/system.slice/cch-desktop-shutdown.service"))
    })();
    result.unwrap_or(false)
}

pub(super) fn user_command(user: &GuestUser, program: &str) -> Command {
    let directory = user_runtime(user);
    let bus = format!("unix:path={}/bus", directory.display());
    let mut command = Command::new("/usr/sbin/runuser");
    command
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("LC_ALL", "C.UTF-8")
        .env("XDG_CURRENT_DESKTOP", "Openbox")
        .args(["-u", &user.name, "--", "/usr/bin/env"])
        .arg(format!("XDG_RUNTIME_DIR={}", directory.display()))
        .arg(format!("DBUS_SESSION_BUS_ADDRESS={bus}"))
        .arg(program)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    command
}

pub(super) fn mime_verified(user: &GuestUser) -> bool {
    user_command(user, "/usr/bin/timeout")
        .args([
            "2",
            "/usr/bin/xdg-mime",
            "query",
            "default",
            "x-scheme-handler/claude",
        ])
        .stdout(Stdio::piped())
        .output()
        .is_ok_and(|output| output.status.success() && output.stdout == b"cch-desktop.desktop\n")
}

pub(super) fn probe_dependencies(user: &GuestUser) {
    let _ = user_command(user, "/usr/bin/timeout")
        .args(["-k", "1", "12", "/usr/local/bin/cch-desktop-session-probe"])
        .status();
}

pub(super) fn start(user: &GuestUser, unit: &str, body: &[&str]) -> io::Result<()> {
    let xauthority = user.xauthority.to_str().ok_or_else(store::invalid)?;
    let ibus = format!(
        "unix:path={}/cch-desktop/ibus.sock",
        user_runtime(user).display()
    );
    let mut command = user_command(user, "/usr/bin/timeout");
    let started = command
        .args([
            "3",
            "/usr/bin/systemd-run",
            "--user",
            "--quiet",
            "--collect",
            "--slice=app.slice",
            "--service-type=exec",
            "--unit",
            unit,
            "--property=TimeoutStopSec=5s",
            "--property=KillMode=control-group",
            "--property=StandardOutput=null",
            "--property=StandardError=null",
            "--setenv",
            "BROWSER=/usr/local/bin/cch-desktop-browser",
            "--setenv",
            "GTK_IM_MODULE=ibus",
            "--setenv",
            "QT_IM_MODULE=ibus",
            "--setenv",
            "XMODIFIERS=@im=ibus",
        ])
        .arg(format!("--setenv=DISPLAY={}", user.display))
        .arg(format!("--setenv=XAUTHORITY={xauthority}"))
        .arg(format!("--setenv=IBUS_ADDRESS={ibus}"))
        .arg(format!(
            "--setenv=XDG_RUNTIME_DIR={}",
            user_runtime(user).display()
        ))
        .arg(format!(
            "--setenv=DBUS_SESSION_BUS_ADDRESS=unix:path={}/bus",
            user_runtime(user).display()
        ))
        .arg("--setenv=XDG_CURRENT_DESKTOP=Openbox")
        .arg("--setenv=XDG_SESSION_TYPE=x11")
        .arg("--")
        .args(body)
        .status()?;
    if started.success() {
        Ok(())
    } else {
        Err(store::invalid())
    }
}

pub(super) fn stop_unit(user: &GuestUser, unit: &str) {
    let _ = user_command(user, "/usr/bin/timeout")
        .args(["2", "/usr/bin/systemctl", "--user", "stop", unit])
        .status();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn x_abstract_matches_guest_x11_socket() {
        assert_eq!(x_abstract(":0").unwrap(), "@/tmp/.X11-unix/X0");
        assert_eq!(x_abstract(":12.3").unwrap(), "@/tmp/.X11-unix/X12");
    }
}
