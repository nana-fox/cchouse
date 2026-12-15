//! Safe guest timezone synchronization (`/etc/localtime` and `/etc/timezone`).
//!
//! Security invariants:
//! - Input timezone must pass `protocol::is_valid_iana_timezone` (strict ASCII IANA allowlist).
//! - `/usr/share/zoneinfo/<iana>` is traversed component-by-component with
//!   `O_DIRECTORY | O_NOFOLLOW` and directory ownership/permission checks.
//! - The leaf is opened with `O_NOFOLLOW | O_NONBLOCK`; Debian-style relative symlinks strictly
//!   contained within `/usr/share/zoneinfo` (bounded hops, owned by root) are resolved via
//!   `readlinkat` and re-walked from the pinned `zoneinfo` fd, while any escaping, absolute,
//!   untrusted, or directory symlink is rejected.
//! - The resolved leaf must be a regular file (`S_ISREG`) within `MAX_TZIF_BYTES` starting with
//!   the 4-byte `TZif` magic header.
//! - `/etc` is opened with `O_DIRECTORY | O_NOFOLLOW` and verified before atomically updating
//!   `/etc/localtime` to the relative symlink `../usr/share/zoneinfo/<iana>` (via `symlinkat`,
//!   `renameat`, and `fsync` of `/etc`, matching `timedatectl` and ICU `detectHostTimeZone` so
//!   Chromium reports the exact IANA ID) and atomically writing `/etc/timezone` (`"<iana>\n"`,
//!   `0644`) via temp file, `fsync`, and `renameat`, triggering Chromium's `TimeZoneMonitorLinux`
//!   `inotify` watcher for live hot-reload without restarting Chromium.

use std::{
    ffi::{CStr, CString},
    fs::{File, Permissions},
    io::{self, Read, Write},
    os::{
        fd::{AsRawFd, FromRawFd, OwnedFd, RawFd},
        unix::{
            ffi::OsStrExt,
            fs::{MetadataExt, PermissionsExt},
        },
    },
    path::Path,
    sync::atomic::{AtomicU64, Ordering},
};

#[cfg(target_os = "linux")]
use std::sync::Mutex;

use crate::protocol::{invalid, is_valid_iana_timezone};

const MAX_TZIF_BYTES: u64 = 64 * 1024;
const TZIF_MAGIC: &[u8; 4] = b"TZif";
const MAX_SYMLINK_HOPS: usize = 4;
const MAX_SYMLINK_TARGET_BYTES: usize = 256;
const TEMP_ATTEMPTS: usize = 8;
const DIR_OPEN_FLAGS: libc::c_int =
    libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;

static TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct GeoSyncResult {
    pub(crate) changed: bool,
}

#[cfg(target_os = "linux")]
pub(crate) fn sync_timezone(timezone: &str) -> io::Result<GeoSyncResult> {
    // SAFETY: geteuid() has no preconditions.
    if unsafe { libc::geteuid() } != 0 {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "sync_geo requires root privileges",
        ));
    }
    static GEO_LOCK: Mutex<()> = Mutex::new(());
    let _guard = GEO_LOCK
        .lock()
        .unwrap_or_else(|poison| poison.into_inner());
    sync_timezone_in_root(Path::new("/"), timezone, 0, 0)
}

/// Applies `timezone` under `fs_root` (`<fs_root>/usr/share/zoneinfo/<timezone>` ->
/// `<fs_root>/etc/localtime` & `<fs_root>/etc/timezone`).
pub(crate) fn sync_timezone_in_root(
    fs_root: &Path,
    timezone: &str,
    owner_uid: u32,
    owner_gid: u32,
) -> io::Result<GeoSyncResult> {
    if !is_valid_iana_timezone(timezone) {
        return Err(invalid("invalid IANA timezone"));
    }

    let root_c = CString::new(fs_root.as_os_str().as_bytes())
        .map_err(|_| invalid("invalid root path"))?;
    let root_fd = File::from(open_dir(libc::AT_FDCWD, &root_c)?);
    verify_owned_dir(&root_fd, owner_uid, owner_gid)?;

    let zoneinfo = open_dir_chain(&root_fd, &["usr", "share", "zoneinfo"], owner_uid, owner_gid)?;
    verify_zoneinfo_tzif(&zoneinfo, timezone, owner_uid, owner_gid)?;

    let etc = open_dir_chain(&root_fd, &["etc"], owner_uid, owner_gid)?;

    // SAFETY: geteuid() has no preconditions.
    let chown_to = if unsafe { libc::geteuid() } == 0 {
        Some((owner_uid, owner_gid))
    } else {
        None
    };

    let localtime_target = format!("../usr/share/zoneinfo/{timezone}");
    let localtime_changed = ensure_etc_localtime_symlink(
        &etc,
        &localtime_target,
        owner_uid,
        owner_gid,
        chown_to,
    )?;

    let tz_text = format!("{timezone}\n");
    let timezone_changed = ensure_etc_file(
        &etc,
        c"timezone",
        tz_text.as_bytes(),
        owner_uid,
        owner_gid,
        chown_to,
    )?;

    Ok(GeoSyncResult {
        changed: localtime_changed || timezone_changed,
    })
}

fn verify_zoneinfo_tzif(
    zoneinfo: &File,
    timezone: &str,
    owner_uid: u32,
    owner_gid: u32,
) -> io::Result<()> {
    let mut current_rel = timezone.to_owned();
    for hop in 0..=MAX_SYMLINK_HOPS {
        if !is_valid_iana_timezone(&current_rel) {
            return Err(invalid("invalid IANA timezone"));
        }
        let segments: Vec<&str> = current_rel.split('/').collect();
        let (leaf, parents) = segments
            .split_last()
            .ok_or_else(|| invalid("empty IANA timezone"))?;

        let parent_dir = if parents.is_empty() {
            None
        } else {
            Some(open_dir_chain(zoneinfo, parents, owner_uid, owner_gid)?)
        };
        let parent_fd = parent_dir.as_ref().unwrap_or(zoneinfo).as_raw_fd();
        let leaf_c = CString::new(*leaf).map_err(|_| invalid("invalid timezone component"))?;

        // SAFETY: parent_fd is an open directory descriptor and leaf_c is NUL-terminated.
        let fd = unsafe {
            libc::openat(
                parent_fd,
                leaf_c.as_ptr(),
                libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC,
            )
        };
        if fd >= 0 {
            let file = File::from(owned(fd)?);
            let meta = file.metadata()?;
            if !meta.is_file()
                || meta.uid() != owner_uid
                || meta.gid() != owner_gid
                || meta.mode() & 0o022 != 0
            {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "unsafe zoneinfo file",
                ));
            }
            if meta.len() < TZIF_MAGIC.len() as u64 || meta.len() > MAX_TZIF_BYTES {
                return Err(invalid("zoneinfo file size out of range"));
            }
            let mut bytes = Vec::with_capacity(meta.len() as usize);
            file.take(MAX_TZIF_BYTES + 1).read_to_end(&mut bytes)?;
            if bytes.len() < TZIF_MAGIC.len() || bytes.len() as u64 > MAX_TZIF_BYTES {
                return Err(invalid("zoneinfo file size out of range"));
            }
            if &bytes[..TZIF_MAGIC.len()] != TZIF_MAGIC {
                return Err(invalid("zoneinfo file missing TZif magic header"));
            }
            return Ok(());
        }

        let error = io::Error::last_os_error();
        if error.raw_os_error() == Some(libc::ELOOP) {
            if hop >= MAX_SYMLINK_HOPS {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "too many timezone symlink hops",
                ));
            }
            current_rel = resolve_relative_zoneinfo_symlink(
                parent_fd,
                &leaf_c,
                parents,
                owner_uid,
                owner_gid,
            )?;
            continue;
        }
        return Err(error);
    }

    Err(io::Error::new(
        io::ErrorKind::PermissionDenied,
        "too many timezone symlink hops",
    ))
}

fn resolve_relative_zoneinfo_symlink(
    parent_fd: RawFd,
    leaf_c: &CStr,
    parents: &[&str],
    owner_uid: u32,
    owner_gid: u32,
) -> io::Result<String> {
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    // SAFETY: parent_fd is an open directory fd, leaf_c is NUL-terminated, st is writable.
    checked(unsafe {
        libc::fstatat(
            parent_fd,
            leaf_c.as_ptr(),
            &mut st,
            libc::AT_SYMLINK_NOFOLLOW,
        )
    })?;
    if (st.st_mode & libc::S_IFMT) != libc::S_IFLNK
        || st.st_uid != owner_uid
        || st.st_gid != owner_gid
    {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "unsafe zoneinfo symlink",
        ));
    }

    let mut buf = [0u8; MAX_SYMLINK_TARGET_BYTES + 1];
    // SAFETY: parent_fd is open, leaf_c is NUL-terminated, buf is valid for buf.len() bytes.
    let len = unsafe {
        libc::readlinkat(
            parent_fd,
            leaf_c.as_ptr(),
            buf.as_mut_ptr().cast::<libc::c_char>(),
            buf.len(),
        )
    };
    if len <= 0 {
        return Err(io::Error::last_os_error());
    }
    let len = len as usize;
    if len > MAX_SYMLINK_TARGET_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "zoneinfo symlink target too long",
        ));
    }
    let target = std::str::from_utf8(&buf[..len])
        .map_err(|_| io::Error::new(io::ErrorKind::PermissionDenied, "non-UTF-8 symlink target"))?;
    if target.starts_with('/') {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "absolute zoneinfo symlink rejected",
        ));
    }

    let mut resolved: Vec<String> = parents.iter().map(|s| (*s).to_owned()).collect();
    for part in target.split('/') {
        match part {
            "" | "." => {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "unsafe zoneinfo symlink target",
                ));
            }
            ".." => {
                if resolved.pop().is_none() {
                    return Err(io::Error::new(
                        io::ErrorKind::PermissionDenied,
                        "zoneinfo symlink escapes root",
                    ));
                }
            }
            normal => resolved.push(normal.to_owned()),
        }
    }
    let next_rel = resolved.join("/");
    if !is_valid_iana_timezone(&next_rel) {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "zoneinfo symlink target outside IANA allowlist",
        ));
    }
    Ok(next_rel)
}

/// Ensures `<etc>/localtime` is a root-owned relative symlink pointing to `expected_target`
/// (`../usr/share/zoneinfo/<iana>`). Existing regular files or stale symlinks are atomically
/// replaced via `symlinkat` + `renameat` + `fsync(etc_fd)` without ever following the target.
fn ensure_etc_localtime_symlink(
    etc: &File,
    expected_target: &str,
    owner_uid: u32,
    owner_gid: u32,
    chown_to: Option<(u32, u32)>,
) -> io::Result<bool> {
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    // SAFETY: etc is an open directory fd, "localtime" is NUL-terminated, st is writable.
    let stat_rc = unsafe {
        libc::fstatat(
            etc.as_raw_fd(),
            c"localtime".as_ptr(),
            &mut st,
            libc::AT_SYMLINK_NOFOLLOW,
        )
    };
    if stat_rc == 0 {
        let ftype = st.st_mode & libc::S_IFMT;
        if ftype == libc::S_IFDIR {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "target timezone path is a directory",
            ));
        }
        if ftype == libc::S_IFLNK && st.st_uid == owner_uid && st.st_gid == owner_gid {
            let mut buf = [0u8; MAX_SYMLINK_TARGET_BYTES + 1];
            // SAFETY: etc is open, "localtime" is NUL-terminated, buf is writable for buf.len().
            let len = unsafe {
                libc::readlinkat(
                    etc.as_raw_fd(),
                    c"localtime".as_ptr(),
                    buf.as_mut_ptr().cast::<libc::c_char>(),
                    buf.len(),
                )
            };
            if len > 0
                && (len as usize) <= MAX_SYMLINK_TARGET_BYTES
                && &buf[..len as usize] == expected_target.as_bytes()
            {
                return Ok(false);
            }
        }
    } else {
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::NotFound {
            return Err(error);
        }
    }

    atomic_replace_symlink_in_dir(etc, c"localtime", expected_target, chown_to)?;
    Ok(true)
}

fn atomic_replace_symlink_in_dir(
    dir: &File,
    target_name: &CStr,
    link_target: &str,
    chown_to: Option<(u32, u32)>,
) -> io::Result<()> {
    let target_str = target_name.to_string_lossy();
    let link_target_c = CString::new(link_target).map_err(|_| invalid("invalid symlink target"))?;
    let mut created: Option<CString> = None;
    for _ in 0..TEMP_ATTEMPTS {
        let seq = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
        let candidate = CString::new(format!(
            ".{target_str}.cch-geo.tmp.{}.{seq}",
            std::process::id()
        ))
        .map_err(io::Error::other)?;
        // SAFETY: dir is an open directory fd and both strings are NUL-terminated.
        let rc = unsafe {
            libc::symlinkat(
                link_target_c.as_ptr(),
                dir.as_raw_fd(),
                candidate.as_ptr(),
            )
        };
        if rc == 0 {
            created = Some(candidate);
            break;
        }
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::AlreadyExists {
            return Err(error);
        }
    }
    let temp_name = created.ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::AlreadyExists,
            "could not create unique temp symlink",
        )
    })?;

    let result = (|| -> io::Result<()> {
        if let Some((uid, gid)) = chown_to {
            // SAFETY: dir is an open directory fd and temp_name is NUL-terminated.
            checked(unsafe {
                libc::fchownat(
                    dir.as_raw_fd(),
                    temp_name.as_ptr(),
                    uid,
                    gid,
                    libc::AT_SYMLINK_NOFOLLOW,
                )
            })?;
        }
        // SAFETY: dir is an open directory fd and both names are single NUL-terminated components.
        checked(unsafe {
            libc::renameat(
                dir.as_raw_fd(),
                temp_name.as_ptr(),
                dir.as_raw_fd(),
                target_name.as_ptr(),
            )
        })?;
        dir.sync_all()
    })();

    if result.is_err() {
        // SAFETY: unlink the temp symlink we created inside dir.
        unsafe {
            libc::unlinkat(dir.as_raw_fd(), temp_name.as_ptr(), 0);
        }
    }
    result
}

/// Ensures `<etc>/<name>` is a root-owned `0644` regular file containing `expected_bytes`.
/// Existing symlinks (such as Debian's default `/etc/localtime` symlink) are atomically replaced
/// via `renameat` without ever following the symlink.
fn ensure_etc_file(
    etc: &File,
    name: &CStr,
    expected_bytes: &[u8],
    owner_uid: u32,
    owner_gid: u32,
    chown_to: Option<(u32, u32)>,
) -> io::Result<bool> {
    // SAFETY: etc is an open directory fd and name is NUL-terminated.
    let existing_fd = unsafe {
        libc::openat(
            etc.as_raw_fd(),
            name.as_ptr(),
            libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC,
        )
    };
    if existing_fd >= 0 {
        let file = File::from(owned(existing_fd)?);
        let meta = file.metadata()?;
        if meta.is_dir() {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "target timezone path is a directory",
            ));
        }
        if meta.is_file()
            && meta.uid() == owner_uid
            && meta.gid() == owner_gid
            && meta.nlink() == 1
            && (meta.mode() & 0o7777) == 0o644
            && meta.len() == expected_bytes.len() as u64
        {
            let mut current = Vec::with_capacity(expected_bytes.len() + 1);
            file.take(expected_bytes.len() as u64 + 1)
                .read_to_end(&mut current)?;
            if current == expected_bytes {
                return Ok(false);
            }
        }
    } else {
        let error = io::Error::last_os_error();
        let raw = error.raw_os_error();
        // ENOENT (absent) and ELOOP (existing symlink, e.g. Debian stock /etc/localtime)
        // are safely replaced atomically by renameat without following the target.
        if error.kind() != io::ErrorKind::NotFound && raw != Some(libc::ELOOP) {
            return Err(error);
        }
    }

    atomic_replace_in_dir(etc, name, expected_bytes, 0o644, chown_to)?;
    Ok(true)
}

fn atomic_replace_in_dir(
    dir: &File,
    target_name: &CStr,
    bytes: &[u8],
    mode: u32,
    chown_to: Option<(u32, u32)>,
) -> io::Result<()> {
    let target_str = target_name.to_string_lossy();
    let mut created: Option<(CString, OwnedFd)> = None;
    for _ in 0..TEMP_ATTEMPTS {
        let seq = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
        let candidate = CString::new(format!(
            ".{target_str}.cch-geo.tmp.{}.{seq}",
            std::process::id()
        ))
        .map_err(io::Error::other)?;
        // SAFETY: dir is an open directory fd, candidate is NUL-terminated, mode passed for O_CREAT.
        let fd = unsafe {
            libc::openat(
                dir.as_raw_fd(),
                candidate.as_ptr(),
                libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW | libc::O_CLOEXEC,
                mode as libc::c_uint,
            )
        };
        if fd >= 0 {
            created = Some((candidate, owned(fd)?));
            break;
        }
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::AlreadyExists {
            return Err(error);
        }
    }
    let (temp_name, tmp_fd) = created.ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::AlreadyExists,
            "could not create unique temp file",
        )
    })?;

    let result = (|| -> io::Result<()> {
        let mut file = File::from(tmp_fd);
        if let Some((uid, gid)) = chown_to {
            // SAFETY: file is an open descriptor owned by this function.
            checked(unsafe { libc::fchown(file.as_raw_fd(), uid, gid) })?;
        }
        // Apply mode explicitly via fchmod so process umask cannot alter permissions.
        file.set_permissions(Permissions::from_mode(mode))?;
        file.write_all(bytes)?;
        file.sync_all()?;
        drop(file);
        // SAFETY: dir is an open directory fd and both names are single NUL-terminated components.
        checked(unsafe {
            libc::renameat(
                dir.as_raw_fd(),
                temp_name.as_ptr(),
                dir.as_raw_fd(),
                target_name.as_ptr(),
            )
        })?;
        dir.sync_all()
    })();

    if result.is_err() {
        // SAFETY: unlink the temp file we created inside dir.
        unsafe {
            libc::unlinkat(dir.as_raw_fd(), temp_name.as_ptr(), 0);
        }
    }
    result
}

fn open_dir_chain(
    base: &File,
    components: &[&str],
    owner_uid: u32,
    owner_gid: u32,
) -> io::Result<File> {
    let mut iter = components.iter();
    let first = iter
        .next()
        .ok_or_else(|| invalid("empty directory chain"))?;
    let first_c = CString::new(*first).map_err(|_| invalid("invalid directory component"))?;
    let mut current = File::from(open_dir(base.as_raw_fd(), &first_c)?);
    verify_owned_dir(&current, owner_uid, owner_gid)?;
    for comp in iter {
        let comp_c = CString::new(*comp).map_err(|_| invalid("invalid directory component"))?;
        let next = File::from(open_dir(current.as_raw_fd(), &comp_c)?);
        verify_owned_dir(&next, owner_uid, owner_gid)?;
        current = next;
    }
    Ok(current)
}

fn open_dir(parent_fd: RawFd, name: &CStr) -> io::Result<OwnedFd> {
    // SAFETY: parent_fd is AT_FDCWD or an open directory fd, name is NUL-terminated.
    let fd = unsafe { libc::openat(parent_fd, name.as_ptr(), DIR_OPEN_FLAGS) };
    owned(fd)
}

fn verify_owned_dir(dir: &File, owner_uid: u32, owner_gid: u32) -> io::Result<()> {
    let meta = dir.metadata()?;
    if !meta.is_dir()
        || meta.uid() != owner_uid
        || meta.gid() != owner_gid
        || meta.mode() & 0o022 != 0
    {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "unsafe directory ownership or permissions",
        ));
    }
    Ok(())
}

fn checked(value: libc::c_int) -> io::Result<()> {
    if value < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}

fn owned(fd: RawFd) -> io::Result<OwnedFd> {
    checked(fd)?;
    // SAFETY: caller passes a newly created valid fd.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

#[cfg(test)]
mod tests {
    use std::{
        fs,
        os::unix::fs::{MetadataExt, PermissionsExt, symlink},
        path::PathBuf,
    };

    use super::*;

    struct TempRoot(PathBuf);

    impl TempRoot {
        fn new(label: &str) -> Self {
            let seq = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
            let path = std::env::temp_dir().join(format!(
                "cch-guestd-geo-{label}-{}-{seq}",
                std::process::id()
            ));
            let _ = fs::remove_dir_all(&path);
            fs::create_dir_all(path.join("usr/share/zoneinfo")).unwrap();
            fs::create_dir_all(path.join("etc")).unwrap();
            for rel in ["", "usr", "usr/share", "usr/share/zoneinfo", "etc"] {
                let p = if rel.is_empty() {
                    path.clone()
                } else {
                    path.join(rel)
                };
                fs::set_permissions(&p, Permissions::from_mode(0o755)).unwrap();
            }
            Self(path)
        }

        fn write_zone(&self, rel: &str, bytes: &[u8]) {
            let full = self.0.join("usr/share/zoneinfo").join(rel);
            if let Some(parent) = full.parent() {
                fs::create_dir_all(parent).unwrap();
                let mut cur = self.0.join("usr/share/zoneinfo");
                for comp in Path::new(rel).parent().unwrap().components() {
                    cur.push(comp);
                    fs::set_permissions(&cur, Permissions::from_mode(0o755)).unwrap();
                }
            }
            fs::write(&full, bytes).unwrap();
            fs::set_permissions(&full, Permissions::from_mode(0o644)).unwrap();
        }
    }

    impl Drop for TempRoot {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn current_owner() -> (u32, u32) {
        // SAFETY: getuid() and getgid() have no preconditions.
        unsafe { (libc::getuid(), libc::getgid()) }
    }

    fn mock_tzif(tag: &[u8]) -> Vec<u8> {
        let mut bytes = b"TZif2\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0".to_vec();
        bytes.extend_from_slice(tag);
        bytes
    }

    #[test]
    fn writes_localtime_symlink_and_timezone_atomically_and_is_idempotent() {
        let root = TempRoot::new("basic");
        let (uid, gid) = current_owner();
        let tokyo = mock_tzif(b"JST-9");
        let utc = mock_tzif(b"UTC0");
        root.write_zone("Asia/Tokyo", &tokyo);
        root.write_zone("Etc/UTC", &utc);

        // Simulate Debian stock absolute symlink for /etc/localtime -> /usr/share/zoneinfo/Etc/UTC.
        let localtime = root.0.join("etc/localtime");
        let timezone = root.0.join("etc/timezone");
        symlink("/usr/share/zoneinfo/Etc/UTC", &localtime).unwrap();
        fs::write(&timezone, b"Etc/UTC\n").unwrap();

        let first = sync_timezone_in_root(&root.0, "Asia/Tokyo", uid, gid).unwrap();
        assert!(first.changed);

        let lt_meta = fs::symlink_metadata(&localtime).unwrap();
        assert!(
            lt_meta.file_type().is_symlink(),
            "localtime must be an atomic relative symlink"
        );
        assert_eq!(
            fs::read_link(&localtime).unwrap(),
            PathBuf::from("../usr/share/zoneinfo/Asia/Tokyo")
        );
        assert_eq!(fs::read(&localtime).unwrap(), tokyo);

        let tz_meta = fs::symlink_metadata(&timezone).unwrap();
        assert!(tz_meta.is_file());
        assert_eq!(tz_meta.mode() & 0o7777, 0o644);
        assert_eq!(fs::read(&timezone).unwrap(), b"Asia/Tokyo\n");

        // Second sync with the same timezone is a no-op and preserves inodes.
        let second = sync_timezone_in_root(&root.0, "Asia/Tokyo", uid, gid).unwrap();
        assert!(!second.changed);
        assert_eq!(fs::symlink_metadata(&localtime).unwrap().ino(), lt_meta.ino());
        assert_eq!(fs::symlink_metadata(&timezone).unwrap().ino(), tz_meta.ino());

        // Switching to Etc/UTC replaces symlink target atomically.
        let third = sync_timezone_in_root(&root.0, "Etc/UTC", uid, gid).unwrap();
        assert!(third.changed);
        assert_eq!(
            fs::read_link(&localtime).unwrap(),
            PathBuf::from("../usr/share/zoneinfo/Etc/UTC")
        );
        assert_eq!(fs::read(&localtime).unwrap(), utc);
        assert_eq!(fs::read(&timezone).unwrap(), b"Etc/UTC\n");

        // Replacing an existing regular file /etc/localtime with the relative symlink also works.
        fs::remove_file(&localtime).unwrap();
        fs::write(&localtime, &utc).unwrap();
        let fourth = sync_timezone_in_root(&root.0, "Etc/UTC", uid, gid).unwrap();
        assert!(fourth.changed);
        assert!(fs::symlink_metadata(&localtime).unwrap().file_type().is_symlink());
        assert_eq!(
            fs::read_link(&localtime).unwrap(),
            PathBuf::from("../usr/share/zoneinfo/Etc/UTC")
        );

        // Ensure no temp files remain in /etc.
        let entries: Vec<_> = fs::read_dir(root.0.join("etc"))
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        assert_eq!(entries.len(), 2, "unexpected temp files left in /etc: {entries:?}");
    }

    #[test]
    fn supports_three_segment_iana_timezone() {
        let root = TempRoot::new("three-seg");
        let (uid, gid) = current_owner();
        let ba = mock_tzif(b"ART3");
        root.write_zone("America/Argentina/Buenos_Aires", &ba);

        let result =
            sync_timezone_in_root(&root.0, "America/Argentina/Buenos_Aires", uid, gid).unwrap();
        assert!(result.changed);
        assert_eq!(
            fs::read_link(root.0.join("etc/localtime")).unwrap(),
            PathBuf::from("../usr/share/zoneinfo/America/Argentina/Buenos_Aires")
        );
        assert_eq!(fs::read(root.0.join("etc/localtime")).unwrap(), ba);
        assert_eq!(
            fs::read(root.0.join("etc/timezone")).unwrap(),
            b"America/Argentina/Buenos_Aires\n"
        );
    }

    #[test]
    fn rejects_invalid_tzif_magic_and_oversized_files_without_modifying_etc() {
        let root = TempRoot::new("bad-magic");
        let (uid, gid) = current_owner();
        let original = mock_tzif(b"UTC0");
        root.write_zone("Etc/UTC", &original);
        sync_timezone_in_root(&root.0, "Etc/UTC", uid, gid).unwrap();

        root.write_zone("Asia/BadMagic", b"NOT_A_TZIF_FILE");
        let err = sync_timezone_in_root(&root.0, "Asia/BadMagic", uid, gid).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::InvalidData);

        root.write_zone("Asia/TooShort", b"TZi");
        assert!(sync_timezone_in_root(&root.0, "Asia/TooShort", uid, gid).is_err());

        let mut oversized = mock_tzif(b"BIG");
        oversized.resize(MAX_TZIF_BYTES as usize + 1, b'A');
        root.write_zone("Asia/TooBig", &oversized);
        assert!(sync_timezone_in_root(&root.0, "Asia/TooBig", uid, gid).is_err());

        // Existing /etc/localtime and /etc/timezone remain intact.
        assert_eq!(fs::read(root.0.join("etc/localtime")).unwrap(), original);
        assert_eq!(fs::read(root.0.join("etc/timezone")).unwrap(), b"Etc/UTC\n");
    }

    #[test]
    fn rejects_path_traversal_and_invalid_iana_names() {
        let root = TempRoot::new("traversal");
        let (uid, gid) = current_owner();
        root.write_zone("Etc/UTC", &mock_tzif(b"UTC0"));

        for bad in [
            "",
            "/etc/passwd",
            "../etc/passwd",
            "Asia/../../etc/passwd",
            "Etc/UTC\n",
            "Etc/UTC\0",
            "posix/Etc/UTC",
            "zone.tab",
            "America/Argentina/Buenos_Aires/Extra",
        ] {
            let err = sync_timezone_in_root(&root.0, bad, uid, gid).unwrap_err();
            assert_eq!(err.kind(), io::ErrorKind::InvalidData, "for {bad:?}");
        }
    }

    #[test]
    fn rejects_symlink_escapes_directory_symlinks_and_loops_while_allowing_in_root_aliases() {
        let root = TempRoot::new("symlinks");
        let (uid, gid) = current_owner();
        let outside = TempRoot::new("outside");
        let outside_tzif = outside.0.join("fake_tzif");
        fs::write(&outside_tzif, mock_tzif(b"EVIL")).unwrap();
        fs::set_permissions(&outside_tzif, Permissions::from_mode(0o644)).unwrap();

        let brussels = mock_tzif(b"CET-1");
        let la = mock_tzif(b"PST8PDT");
        root.write_zone("Europe/Brussels", &brussels);
        root.write_zone("America/Los_Angeles", &la);

        // 1. Directory symlink inside zoneinfo -> REJECTED.
        let evil_dir = outside.0.join("dir");
        fs::create_dir(&evil_dir).unwrap();
        fs::set_permissions(&evil_dir, Permissions::from_mode(0o755)).unwrap();
        fs::write(evil_dir.join("Zone"), mock_tzif(b"EVIL")).unwrap();
        symlink(&evil_dir, root.0.join("usr/share/zoneinfo/EvilArea")).unwrap();
        assert!(sync_timezone_in_root(&root.0, "EvilArea/Zone", uid, gid).is_err());

        // 2. Absolute leaf symlink -> REJECTED.
        fs::create_dir_all(root.0.join("usr/share/zoneinfo/Asia")).unwrap();
        fs::set_permissions(
            root.0.join("usr/share/zoneinfo/Asia"),
            Permissions::from_mode(0o755),
        )
        .unwrap();
        symlink(&outside_tzif, root.0.join("usr/share/zoneinfo/Asia/AbsEvil")).unwrap();
        assert!(sync_timezone_in_root(&root.0, "Asia/AbsEvil", uid, gid).is_err());

        // 3. Relative leaf symlink escaping zoneinfo via `..` -> REJECTED.
        symlink(
            "../../../../etc/passwd",
            root.0.join("usr/share/zoneinfo/Asia/RelEscape"),
        )
        .unwrap();
        assert!(sync_timezone_in_root(&root.0, "Asia/RelEscape", uid, gid).is_err());

        // 4. Symlink loop inside zoneinfo -> REJECTED.
        symlink("LoopB", root.0.join("usr/share/zoneinfo/Asia/LoopA")).unwrap();
        symlink("LoopA", root.0.join("usr/share/zoneinfo/Asia/LoopB")).unwrap();
        assert!(sync_timezone_in_root(&root.0, "Asia/LoopA", uid, gid).is_err());

        // 5. Valid Debian-style relative intra-zoneinfo leaf aliases -> ACCEPTED, and
        // /etc/localtime preserves the exact requested IANA ID (matching timedatectl / ICU).
        symlink(
            "Brussels",
            root.0.join("usr/share/zoneinfo/Europe/Amsterdam"),
        )
        .unwrap();
        let ams = sync_timezone_in_root(&root.0, "Europe/Amsterdam", uid, gid).unwrap();
        assert!(ams.changed);
        assert_eq!(
            fs::read_link(root.0.join("etc/localtime")).unwrap(),
            PathBuf::from("../usr/share/zoneinfo/Europe/Amsterdam")
        );
        assert_eq!(fs::read(root.0.join("etc/localtime")).unwrap(), brussels);
        assert_eq!(
            fs::read(root.0.join("etc/timezone")).unwrap(),
            b"Europe/Amsterdam\n"
        );

        fs::create_dir_all(root.0.join("usr/share/zoneinfo/US")).unwrap();
        fs::set_permissions(
            root.0.join("usr/share/zoneinfo/US"),
            Permissions::from_mode(0o755),
        )
        .unwrap();
        symlink(
            "../America/Los_Angeles",
            root.0.join("usr/share/zoneinfo/US/Pacific"),
        )
        .unwrap();
        let pac = sync_timezone_in_root(&root.0, "US/Pacific", uid, gid).unwrap();
        assert!(pac.changed);
        assert_eq!(
            fs::read_link(root.0.join("etc/localtime")).unwrap(),
            PathBuf::from("../usr/share/zoneinfo/US/Pacific")
        );
        assert_eq!(fs::read(root.0.join("etc/localtime")).unwrap(), la);
        assert_eq!(fs::read(root.0.join("etc/timezone")).unwrap(), b"US/Pacific\n");
    }

    #[test]
    fn rejects_symlinked_or_world_writable_etc() {
        let (uid, gid) = current_owner();

        // /etc is a symlink -> REJECTED.
        {
            let root = TempRoot::new("etc-symlink");
            root.write_zone("Etc/UTC", &mock_tzif(b"UTC0"));
            let decoy = root.0.join("decoy-etc");
            fs::create_dir(&decoy).unwrap();
            fs::set_permissions(&decoy, Permissions::from_mode(0o755)).unwrap();
            fs::remove_dir(root.0.join("etc")).unwrap();
            symlink(&decoy, root.0.join("etc")).unwrap();
            assert!(sync_timezone_in_root(&root.0, "Etc/UTC", uid, gid).is_err());
            assert!(!decoy.join("localtime").exists());
            assert!(!decoy.join("timezone").exists());
        }

        // /etc is group/world writable -> REJECTED.
        {
            let root = TempRoot::new("etc-writable");
            root.write_zone("Etc/UTC", &mock_tzif(b"UTC0"));
            fs::set_permissions(root.0.join("etc"), Permissions::from_mode(0o777)).unwrap();
            assert!(sync_timezone_in_root(&root.0, "Etc/UTC", uid, gid).is_err());
        }
    }
}
