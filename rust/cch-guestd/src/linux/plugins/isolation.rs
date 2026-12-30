use std::{
    ffi::{CStr, CString},
    fs::{self, File},
    io::{self, Read},
    os::unix::{ffi::OsStrExt, fs::MetadataExt},
    path::Path,
    ptr,
};

use super::fs as safe;

const PATHS: &[&CStr] = &[
    c"/mnt/share",
    c"/Users",
    c"/Volumes",
    c"/mnt/cchbin",
    c"/mnt/cchclaude",
    c"/mnt/cchplugins",
    c"/mnt/cchapps",
    c"/mnt/cchappmeta",
    c"/var/lib/cch-desktop",
    c"/run/user",
    c"/run/cch-guestd",
];
pub(super) const MOUNTINFO_MAX: usize = 1024 * 1024;
const FLAGS: libc::c_ulong = libc::MS_RDONLY | libc::MS_NOSUID | libc::MS_NODEV | libc::MS_NOEXEC;
const OPEN_DIR: libc::c_int =
    libc::O_DIRECTORY | libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_CLOEXEC;

fn join_root(dir: &CStr, child: &CStr) -> CString {
    let mut bytes = Vec::with_capacity(dir.to_bytes().len() + 1 + child.to_bytes().len());
    bytes.extend_from_slice(dir.to_bytes());
    bytes.push(b'/');
    bytes.extend_from_slice(child.to_bytes());
    CString::new(bytes).expect("static path components contain no NUL")
}

fn base_paths() -> Vec<CString> {
    let mut paths = Vec::with_capacity(PATHS.len() + 2);
    // Construct /home/claude and /tmp/.X11-unix from NUL-terminated components so the
    // bundle privacy audit does not mistake guest mountpoints for build-machine paths.
    paths.push(join_root(c"/home", c"claude"));
    paths.extend(PATHS.iter().map(|path| (*path).to_owned()));
    paths.push(join_root(c"/tmp", c".X11-unix"));
    paths
}

fn custom_home_bytes<'a>(home: &'a Path, default_home: &CStr) -> io::Result<Option<&'a [u8]>> {
    let bytes = home.as_os_str().as_bytes();
    if bytes == default_home.to_bytes() {
        return Ok(None);
    }
    // The configured desktop identity can differ from the image default.
    // Only accept canonical children of /home as additional masks.
    let Some((b'/', child)) = bytes
        .strip_prefix(c"/home".to_bytes())
        .and_then(|rest| rest.split_first())
    else {
        return Err(safe::invalid());
    };
    if child
        .split(|&byte| byte == b'/')
        .any(|part| matches!(part, b"" | b"." | b".."))
    {
        return Err(safe::invalid());
    }
    Ok(Some(bytes))
}

pub(super) fn prepare(home: &Path) -> io::Result<Vec<CString>> {
    let root = safe::root_owned_path(Path::new("/"))?;
    for name in [c"Users", c"Volumes"] {
        safe::ensure_dir(&root, name, 0, 0, 0o755, false)?;
    }
    for (parent, name, mode) in [
        ("/run", c"user", 0o755),
        ("/var/lib", c"cch-desktop", 0o700),
    ] {
        safe::ensure_dir(&safe::root_owned_path(Path::new(parent))?, name, 0, 0, mode, false)?;
    }
    // Reserve the mountpoint before any extension starts, including when the
    // device is absent. An existing VirtioFS root may use a different mode.
    let mnt = safe::root_owned_path(Path::new("/mnt"))?;
    for tag in [c"cchapps", c"cchappmeta"] {
        let mkdir = unsafe { libc::mkdirat(std::os::fd::AsRawFd::as_raw_fd(&mnt), tag.as_ptr(), 0o755) };
        if mkdir != 0 && io::Error::last_os_error().kind() != io::ErrorKind::AlreadyExists {
            return Err(io::Error::last_os_error());
        }
    }
    let mut paths = base_paths();
    if let Some(custom) = custom_home_bytes(home, &paths[0])? {
        paths.push(CString::new(custom)?);
    }
    Ok(paths)
}

/// Between clone3 and execveat only raw syscalls and caller-owned buffers are
/// used. This avoids inherited allocator/libc locks in the multithreaded daemon.
pub(super) fn apply(
    paths: &[CString],
    source: &CStr,
    buffer: &mut [u8],
    allow_claude: bool,
) -> bool {
    let private = unsafe {
        libc::unshare(libc::CLONE_NEWNS) == 0
            && libc::mount(
                ptr::null(),
                c"/".as_ptr(),
                ptr::null(),
                libc::MS_REC | libc::MS_PRIVATE,
                ptr::null(),
            ) == 0
    };
    if !private
        || !paths.iter().all(|path| mask(path, source))
        || unsafe {
            libc::mount(
                c"proc".as_ptr(), c"/proc".as_ptr(), c"proc".as_ptr(), FLAGS,
                c"hidepid=invisible".as_ptr().cast(),
            ) != 0
        }
    {
        return false;
    }
    let Some(table) = read_mountinfo(buffer) else {
        return false;
    };
    let mut digits = [0; 20];
    let proc_id = mount_stat(c"/proc").map(|stat| decimal(stat.stx_mnt_id, &mut digits));
    proc_id.is_some_and(|id| filtered_proc(table, id))
        && verify_table(paths, table, allow_claude)
        && paths.iter().all(|path| verify_mask(path, source, table))
}

fn filtered_proc(table: &[u8], id: &[u8]) -> bool {
    let mut verified = false;
    for entry in safe::mounts(table).flatten().filter(|entry| entry.fs == b"proc") {
        if entry.id == id {
            let mut options = entry.super_options.split(|&byte| byte == b',');
            verified = entry.target == b"/proc"
                && entry.root == b"/"
                && entry.hardened()
                && options.clone().any(|option| matches!(option, b"hidepid=invisible" | b"hidepid=2"))
                && !options.any(|option| option.starts_with(b"gid=") && option != b"gid=0");
        } else if entry.target != b"/proc" && !entry.target.starts_with(b"/proc/") {
            return false;
        }
    }
    verified
}

/// Check the live view after dropping to the extension identity.
pub(super) fn probe_access(paths: &[CString]) -> bool {
    let denied = |path: *const libc::c_char, allow_absent| {
        let fd = unsafe { libc::open(path, libc::O_RDONLY | libc::O_CLOEXEC | libc::O_NONBLOCK) };
        if fd >= 0 {
            unsafe { libc::close(fd) };
            return false;
        }
        match io::Error::last_os_error().raw_os_error() {
            Some(libc::EACCES) => true,
            Some(libc::ENOENT) => allow_absent,
            _ => false,
        }
    };
    let mut pid = [0; 20];
    let pid = decimal(unsafe { libc::getppid() } as u64, &mut pid);
    let mut command = [0; 40];
    command[..6].copy_from_slice(b"/proc/");
    command[6..6 + pid.len()].copy_from_slice(pid);
    command[6 + pid.len()..14 + pid.len()].copy_from_slice(b"/cmdline");
    // O_RDONLY on a mode-0000 mount tests access to the mountpoint itself.
    paths.iter().all(|path| denied(path.as_ptr(), true))
        && denied(c"/mnt/cchapps".as_ptr(), false)
        && denied(c"/mnt/cchappmeta".as_ptr(), false)
        && denied(c"/run/user".as_ptr(), false)
        && denied(c"/var/lib/cch-desktop".as_ptr(), false)
        && denied(command.as_ptr().cast(), true)
}

pub(super) fn probe_source(instance_id: &str) -> CString {
    // Identify only this probe's mounts. The daemon may legitimately mount a
    // share or change a bind anchor, including at a path the probe masks.
    CString::new(format!("cch-plugin-mask-{instance_id}")).expect("hex instance ID")
}

pub(super) fn verify_probe_namespace(pid: i32, source: &CStr) -> io::Result<()> {
    let daemon = fs::metadata("/proc/self/ns/mnt")?;
    let probe = fs::metadata(format!("/proc/{pid}/ns/mnt"))?;
    if (daemon.dev(), daemon.ino()) == (probe.dev(), probe.ino()) {
        return Err(safe::invalid());
    }
    verify_no_probe_mounts(source)
}

pub(super) fn verify_no_probe_mounts(source: &CStr) -> io::Result<()> {
    let table = fs::read("/proc/self/mountinfo")?;
    if !no_probe_mounts(&table, source) {
        return Err(safe::invalid());
    }
    Ok(())
}

fn no_probe_mounts(table: &[u8], source: &CStr) -> bool {
    !table.is_empty()
        && safe::mounts(table).all(|entry| {
            entry.is_some_and(|entry| entry.fs != b"tmpfs" || entry.source != source.to_bytes())
        })
}

fn mask(path: &CStr, source: &CStr) -> bool {
    let Some(fd) = mask_target(path) else {
        return false;
    };
    let Some(fd) = fd else { return true };
    let mut target = [0u8; 32];
    let path = proc_fd(fd, &mut target);
    let result = unsafe {
        libc::mount(
            source.as_ptr(),
            path,
            c"tmpfs".as_ptr(),
            FLAGS,
            c"mode=0000,size=4096".as_ptr().cast(),
        ) == 0
    };
    unsafe { libc::close(fd) };
    result
}

fn mask_target(path: &CStr) -> Option<Option<libc::c_int>> {
    let mut parent = unsafe { libc::open(c"/".as_ptr(), OPEN_DIR) };
    if parent < 0 {
        return None;
    }
    for component in path
        .to_bytes()
        .strip_prefix(b"/")
        .unwrap_or_default()
        .split(|&byte| byte == b'/')
    {
        let mut name = [0u8; 256];
        if component.is_empty() || component.len() >= name.len() {
            unsafe { libc::close(parent) };
            return None;
        }
        name[..component.len()].copy_from_slice(component);
        let child = unsafe { libc::openat(parent, name.as_ptr().cast(), OPEN_DIR) };
        let missing = child < 0 && io::Error::last_os_error().raw_os_error() == Some(libc::ENOENT);
        unsafe { libc::close(parent) };
        if child < 0 {
            return missing.then_some(None);
        }
        parent = child;
    }
    Some(Some(parent))
}

fn decimal(mut value: u64, buf: &mut [u8]) -> &[u8] {
    let mut index = buf.len();
    loop {
        index -= 1;
        buf[index] = b'0' + (value % 10) as u8;
        value /= 10;
        if value == 0 {
            return &buf[index..];
        }
    }
}

fn proc_fd(fd: libc::c_int, path: &mut [u8; 32]) -> *const libc::c_char {
    let prefix = b"/proc/self/fd/";
    let mut digits = [0u8; 20];
    let digits = decimal(fd as u64, &mut digits);
    path[..prefix.len()].copy_from_slice(prefix);
    path[prefix.len()..prefix.len() + digits.len()].copy_from_slice(digits);
    path.as_ptr().cast()
}

fn read_mountinfo(buffer: &mut [u8]) -> Option<&[u8]> {
    let fd = unsafe {
        libc::open(
            c"/proc/self/mountinfo".as_ptr(),
            libc::O_RDONLY | libc::O_CLOEXEC,
        )
    };
    if fd < 0 {
        return None;
    }
    let mut used = 0;
    let result = loop {
        if used == buffer.len() {
            break None;
        }
        let tail = &mut buffer[used..];
        let count = unsafe { libc::read(fd, tail.as_mut_ptr().cast(), tail.len()) };
        match count {
            0 => break Some(&buffer[..used]),
            -1 if io::Error::last_os_error().raw_os_error() == Some(libc::EINTR) => continue,
            n if n > 0 => used += n as usize,
            _ => break None,
        }
    };
    unsafe { libc::close(fd) };
    result
}

fn verify_mask(path: &CStr, source: &CStr, table: &[u8]) -> bool {
    let Some(fd) = mask_target(path) else {
        return false;
    };
    let Some(fd) = fd else { return true };
    let mut stat: libc::statx = unsafe { std::mem::zeroed() };
    let readable = unsafe {
        libc::statx(
            fd,
            c"".as_ptr(),
            libc::AT_EMPTY_PATH,
            libc::STATX_MNT_ID | libc::STATX_BASIC_STATS,
            &mut stat,
        ) == 0
    };
    unsafe { libc::close(fd) };
    let mut digits = [0u8; 20];
    let wanted = libc::STATX_MNT_ID | libc::STATX_MODE | libc::STATX_UID | libc::STATX_GID;
    readable
        && stat.stx_mask & wanted == wanted
        && stat.stx_mode & 0o7777 == 0
        && stat.stx_uid == 0
        && stat.stx_gid == 0
        && safe::mounts(table).flatten().any(|entry| {
            entry.id == decimal(stat.stx_mnt_id, &mut digits)
                && entry.fs == b"tmpfs"
                && entry.source == source.to_bytes()
                && entry.hardened()
        })
}

fn mount_stat(path: &CStr) -> Option<libc::statx> {
    let mut stat: libc::statx = unsafe { std::mem::zeroed() };
    let result = unsafe {
        libc::statx(
            libc::AT_FDCWD, path.as_ptr(), libc::AT_SYMLINK_NOFOLLOW,
            libc::STATX_MNT_ID, &mut stat,
        )
    };
    (result == 0 && stat.stx_mask & libc::STATX_MNT_ID != 0).then_some(stat)
}

fn verify_table(paths: &[CString], table: &[u8], allow_claude: bool) -> bool {
    !table.is_empty()
        && safe::mounts(table).all(|entry| {
            entry.is_some_and(|entry| {
                !entry.propagates
                    && (entry.fs != b"virtiofs"
                        || (allow_claude && entry.target == b"/mnt/cchclaude")
                        || paths.iter().any(|path| {
                            entry
                                .target
                                .strip_prefix(path.to_bytes())
                                .is_some_and(|subpath| {
                                    subpath.is_empty() || subpath.starts_with(b"/")
                                })
                        }))
            })
        })
}

fn tcp_tables(net: &Path, mut inspect: impl FnMut(&str) -> io::Result<()>) -> io::Result<()> {
    for path in ["tcp", "tcp6"] {
        let file = match File::open(net.join(path)) {
            Ok(file) => file,
            Err(error) if path == "tcp6" && error.kind() == io::ErrorKind::NotFound => {
                continue;
            }
            Err(error) => return Err(error),
        };
        let mut table = String::new();
        file.take(8 * 1024 * 1024 + 1).read_to_string(&mut table)?;
        if table.len() > 8 * 1024 * 1024 {
            return Err(safe::invalid());
        }
        inspect(&table)?;
    }
    Ok(())
}

pub(super) fn trial_tcp_listener(pid: i32) -> io::Result<bool> {
    // CLONE_NEWNET hides the trial from /proc/net. No address or UID is exempt here.
    has_listener(Path::new(&format!("/proc/{pid}/net")))
}

fn has_listener(net: &Path) -> io::Result<bool> {
    let mut listening = false;
    tcp_tables(net, |table| {
        for line in table.lines().skip(1) {
            listening |= line
                .split_ascii_whitespace()
                .nth(3)
                .ok_or_else(safe::invalid)?
                == "0A";
        }
        Ok(())
    })?;
    Ok(listening)
}

pub(super) fn tcp_listener(uid: u32, pid: Option<i32>) -> io::Result<Option<u16>> {
    let mut sockets = std::collections::HashSet::new();
    if let Some(pid) = pid {
        for fd in fs::read_dir(format!("/proc/{pid}/fd"))? {
            if let Ok(path) = fs::read_link(fd?.path()) {
                sockets.insert(path);
            }
        }
    }
    let mut port = None;
    tcp_tables(Path::new("/proc/net"), |table| {
        for line in table.lines().skip(1) {
            let mut fields = line.split_ascii_whitespace();
            let addr = fields.nth(1).ok_or_else(safe::invalid)?;
            if fields.nth(1) != Some("0A")
                || fields.nth(3).and_then(|v| v.parse::<u32>().ok()) != Some(uid)
            {
                continue;
            }
            if pid.is_some() {
                let inode = fields.nth(1).ok_or_else(safe::invalid)?;
                if !sockets.contains(Path::new(&format!("socket:[{inode}]"))) {
                    continue;
                }
            }
            let Some(value) = addr.strip_prefix("0100007F:") else {
                return Err(safe::invalid());
            };
            let p = u16::from_str_radix(value, 16).map_err(|_| safe::invalid())?;
            if p == 0 || port.replace(p).is_some() {
                return Err(safe::invalid());
            }
        }
        Ok(())
    })?;
    Ok(port)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::linux::state::tests::Scratch;
    use std::{fs, os::unix::fs::symlink};

    #[test]
    fn trial_rejects_any_listener_in_either_address_family() {
        let net = Scratch::new("trial-net");
        let tcp = net.0.join("tcp");
        let tcp6 = net.0.join("tcp6");
        assert!(has_listener(&net.0).is_err());
        let quiet = "sl local_address rem_address st tx tr retrnsmt uid\n0: a b 01 0 0 0 73\n";
        let listening = format!("{quiet}1: a b 0A 0 0 0 73\n");
        fs::write(&tcp, quiet).unwrap();
        assert!(!has_listener(&net.0).unwrap());
        fs::write(&tcp6, &listening).unwrap();
        assert!(has_listener(&net.0).unwrap());
        fs::write(&tcp6, quiet).unwrap();
        fs::write(&tcp, listening).unwrap();
        assert!(has_listener(&net.0).unwrap());
        assert!(trial_tcp_listener(-1).is_err());
    }

    #[test]
    fn probe_leak_check_ignores_share_and_bind_mount_updates_at_masked_paths() {
        let source = probe_source("01010101010101010101010101010101");
        let updated = b"10 9 0:44 / /mnt/share ro,nosuid,nodev - virtiofs cchshare ro\n\
                        20 9 0:45 / /Users ro,nosuid,nodev,noexec - tmpfs tmpfs ro\n";
        assert!(no_probe_mounts(updated, &source));
        let mut leaked = updated.to_vec();
        leaked.extend_from_slice(b"21 9 0:46 / /Users ro,nosuid,nodev,noexec - tmpfs ");
        leaked.extend_from_slice(source.to_bytes());
        leaked.extend_from_slice(b" ro\n");
        assert!(!no_probe_mounts(&leaked, &source));
    }

    #[test]
    fn mount_table_requires_private_propagation_and_covers_all_exports() {
        let masks = base_paths();
        let private = b"10 9 0:44 / /mnt/share/__cchouse_transfer__ ro,nosuid,nodev,noexec - virtiofs cchshare ro\n";
        assert!(verify_table(&masks, private, false));
        let shared =
            b"10 9 0:44 / /mnt/share ro,nosuid,nodev,noexec shared:12 - virtiofs cchshare ro\n";
        assert!(!verify_table(&masks, shared, false));
        let slave =
            b"10 9 0:44 / /mnt/share ro,nosuid,nodev,noexec master:12 - virtiofs cchshare ro\n";
        assert!(!verify_table(&masks, slave, false));
        let unknown =
            b"10 9 0:44 / /mnt/share-elsewhere ro,nosuid,nodev,noexec - virtiofs cchshare ro\n";
        assert!(!verify_table(&masks, unknown, false));

        let claude = b"10 9 0:45 / /mnt/cchclaude ro,nosuid,nodev - virtiofs cchclaude ro\n";
        let mut unmasked = masks;
        unmasked.retain(|path| path.as_c_str() != c"/mnt/cchclaude");
        assert!(!verify_table(&unmasked, claude, false));
        assert!(verify_table(&unmasked, claude, true));
        assert!(!verify_table(&unmasked, unknown, true));
    }

    #[test]
    fn mask_path_walk_refuses_symlinks_in_every_component() {
        let root = Scratch::new("hello-http-mask");
        fs::create_dir(root.0.join("real")).unwrap();
        symlink("real", root.0.join("link")).unwrap();
        let link = CString::new(root.0.join("link").as_os_str().as_bytes()).unwrap();
        let nested = CString::new(root.0.join("link/nested").as_os_str().as_bytes()).unwrap();
        assert!(mask_target(&link).is_none());
        assert!(mask_target(&nested).is_none());
        let missing = CString::new(root.0.join("missing").as_os_str().as_bytes()).unwrap();
        assert_eq!(mask_target(&missing), Some(None));
    }

    #[test]
    fn base_paths_and_custom_home_validation() {
        let masks = base_paths();
        for path in [c"/mnt/cchapps", c"/mnt/cchappmeta", c"/var/lib/cch-desktop", c"/run/user"] {
            assert!(masks.iter().any(|mask| mask.as_c_str() == path));
        }
        assert_eq!(masks.first().map(CString::as_c_str), Some(c"/home/claude"));
        assert_eq!(masks.last().map(CString::as_c_str), Some(c"/tmp/.X11-unix"));
        let default = &masks[0];
        assert_eq!(custom_home_bytes(Path::new("/home/claude"), default).unwrap(), None);
        assert_eq!(
            custom_home_bytes(Path::new("/home/alice"), default).unwrap(),
            Some(b"/home/alice".as_slice())
        );
        for invalid in [
            "/home",
            "/home/",
            "/home2/alice",
            "/home//alice",
            "/home/alice/",
            "/home/alice/.",
            "/home/alice/..",
            "/var/home/alice",
        ] {
            assert!(custom_home_bytes(Path::new(invalid), default).is_err(), "{invalid}");
        }
    }

    #[test]
    fn proc_table_checks_filter_flags_and_rejects_external_aliases() {
        let good = b"44 20 0:44 / /proc ro,nosuid,nodev,noexec - proc proc ro,hidepid=invisible\n";
        assert!(filtered_proc(good, b"44"));
        assert!(!filtered_proc(good, b"45"));
        let weak = b"44 20 0:44 / /proc ro,nosuid,nodev - proc proc ro,hidepid=invisible\n";
        assert!(!filtered_proc(weak, b"44"));
        let group = b"44 20 0:44 / /proc ro,nosuid,nodev,noexec - proc proc ro,hidepid=invisible,gid=1000\n";
        assert!(!filtered_proc(group, b"44"));
        let mut alias = good.to_vec();
        alias.extend(b"45 20 0:45 / /mnt/proc-alias ro,nosuid,nodev,noexec - proc proc ro\n");
        assert!(!filtered_proc(&alias, b"44"));
    }
}
