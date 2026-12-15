//! Controlled boot-time refresh of managed stock guest files.
//!
//! Existing guest accounts keep their rootfs across app updates, so `cch-guestd` refreshes
//! allowlisted stock scripts and configuration files on normal boot under strict invariants:
//! - Only files whose current SHA-256 matches a known stock hash (and differs from the target
//!   bytes) are atomically replaced. User-modified files and missing files are left untouched.
//! - Root-owned paths are traversed component-by-component with `O_DIRECTORY | O_NOFOLLOW` and
//!   ownership/mode checks on every directory, then replaced via `openat(O_EXCL)` + `fsync` +
//!   `renameat` inside the pinned parent directory descriptor.
//! - Guest-user home paths (e.g. `~/.config/openbox/rc.xml`) run inside a dedicated single-use
//!   OS thread that permanently drops privileges to the guest user before touching the filesystem,
//!   in addition to `O_NOFOLLOW` traversal and regular-file checks.
//! - Every error is logged and isolated so boot is never aborted or delayed.

use std::{
    ffi::{CStr, CString},
    fs::{self, File, Permissions},
    io::{self, Read, Write},
    os::{
        fd::{AsRawFd, FromRawFd, OwnedFd, RawFd},
        unix::{
            ffi::OsStrExt,
            fs::{FileTypeExt, MetadataExt, PermissionsExt},
        },
    },
    path::Path,
    sync::atomic::{AtomicU64, Ordering},
};

#[cfg(target_os = "linux")]
use std::{sync::Arc, time::Duration};

use crate::chromium_meta::parse_status_real_uid;
#[cfg(target_os = "linux")]
use super::user::{GuestUser, Spawn, bounded_output};

/// Maximum size of any managed stock file read during boot refresh.
const MAX_MANAGED_FILE_BYTES: u64 = 1024 * 1024;
const TEMP_ATTEMPTS: usize = 8;
const DIR_OPEN_FLAGS: libc::c_int =
    libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;
#[cfg(target_os = "linux")]
const OPENBOX_RECONFIGURE_TIMEOUT: Duration = Duration::from_secs(2);
#[cfg(target_os = "linux")]
const SYSTEMD_USER_RELOAD_TIMEOUT: Duration = Duration::from_secs(2);

static TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Ownership {
    Root,
    GuestUser,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum PostRefresh {
    None,
    OpenboxReconfigure,
    SystemdUserReload,
}

#[derive(Clone, Copy, Debug)]
pub(crate) struct ManagedFile {
    /// Relative path under `/` (`Ownership::Root`) or under the guest user's home directory
    /// (`Ownership::GuestUser`).
    pub(crate) rel_path: &'static str,
    pub(crate) ownership: Ownership,
    pub(crate) mode: u32,
    pub(crate) target_bytes: &'static [u8],
    pub(crate) known_stock_sha256: &'static [&'static str],
    pub(crate) post_refresh: PostRefresh,
}

impl ManagedFile {
    fn display_path(&self) -> String {
        match self.ownership {
            Ownership::Root => format!("/{}", self.rel_path),
            Ownership::GuestUser => format!("~/{}", self.rel_path),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct OwnerIds {
    pub(crate) root_uid: u32,
    pub(crate) root_gid: u32,
    pub(crate) user_uid: u32,
    pub(crate) user_gid: u32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum RefreshOutcome {
    UpToDate,
    Refreshed,
    UserModified,
    Missing,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct RefreshSummary {
    pub(crate) up_to_date: usize,
    pub(crate) refreshed: usize,
    pub(crate) user_modified: usize,
    pub(crate) missing: usize,
    pub(crate) errors: usize,
    pub(crate) openbox_reconfigure: bool,
    pub(crate) systemd_user_reload: bool,
}

const CCH_CHROMIUM_BYTES: &[u8] = include_bytes!("../../../../guest-image/files/cch-chromium");
const CCH_DESKTOP_SESSION_PROBE_BYTES: &[u8] =
    include_bytes!("../../../../guest-image/files/cch-desktop-session-probe");
const CCH_DESKTOP_MEMORY_CONF_BYTES: &[u8] =
    include_bytes!("../../../../guest-image/files/cch-desktop-memory.conf");
const CCH_SESSION_SLICE_CONF_BYTES: &[u8] =
    include_bytes!("../../../../guest-image/files/cch-session-slice.conf");
const OPENBOX_RC_XML_BYTES: &[u8] =
    include_bytes!("../../../../guest-image/files/openbox-rc.xml");

const SESSION_SLICE_STOCK_SHA256: &[&str] =
    &["21550109710f30b5042fd4d01bf79046594ae258891c564fb64b4f8612c0aabf"];

/// Allowlisted stock guest files managed on boot.
pub(crate) const MANAGED_FILES: &[ManagedFile] = &[
    ManagedFile {
        rel_path: "usr/local/bin/cch-chromium",
        ownership: Ownership::Root,
        mode: 0o755,
        target_bytes: CCH_CHROMIUM_BYTES,
        known_stock_sha256: &[
            "91dff8aebc5a9a7484235be1239f0aa4f375e25e95aad122567e47f3c7921e93",
            "5c0f796263415e89905df3cec0b581a8ac17342b7308a129b214d30647d2bbee",
            "9caf0ed0958103bf023e0d661ff136800919dc49463aed5f51aeaed75848de76",
        ],
        post_refresh: PostRefresh::None,
    },
    ManagedFile {
        rel_path: "usr/local/bin/cch-desktop-session-probe",
        ownership: Ownership::Root,
        mode: 0o755,
        target_bytes: CCH_DESKTOP_SESSION_PROBE_BYTES,
        known_stock_sha256: &[
            "a5f74e12de248e02f47b47147a990503f4dc97cfef543c81ca0bf15221c31780",
            "96041876fbd68b89d4785339d3cf680acc8d12080b09250a65414734290d7678",
        ],
        post_refresh: PostRefresh::None,
    },
    ManagedFile {
        rel_path: "etc/systemd/user/app.slice.d/90-cch-desktop.conf",
        ownership: Ownership::Root,
        mode: 0o644,
        target_bytes: CCH_DESKTOP_MEMORY_CONF_BYTES,
        known_stock_sha256: &[
            "5694aa15a021026a63e9ca52fb851c9875d08b555a1313d63b7c592f549a1af6",
        ],
        post_refresh: PostRefresh::SystemdUserReload,
    },
    ManagedFile {
        rel_path: "etc/systemd/user/gnome-keyring-daemon.service.d/90-cch-desktop.conf",
        ownership: Ownership::Root,
        mode: 0o644,
        target_bytes: CCH_SESSION_SLICE_CONF_BYTES,
        known_stock_sha256: SESSION_SLICE_STOCK_SHA256,
        post_refresh: PostRefresh::SystemdUserReload,
    },
    ManagedFile {
        rel_path: "etc/systemd/user/xdg-desktop-portal.service.d/90-cch-desktop.conf",
        ownership: Ownership::Root,
        mode: 0o644,
        target_bytes: CCH_SESSION_SLICE_CONF_BYTES,
        known_stock_sha256: SESSION_SLICE_STOCK_SHA256,
        post_refresh: PostRefresh::SystemdUserReload,
    },
    ManagedFile {
        rel_path: "etc/systemd/user/xdg-desktop-portal-gtk.service.d/90-cch-desktop.conf",
        ownership: Ownership::Root,
        mode: 0o644,
        target_bytes: CCH_SESSION_SLICE_CONF_BYTES,
        known_stock_sha256: SESSION_SLICE_STOCK_SHA256,
        post_refresh: PostRefresh::SystemdUserReload,
    },
    ManagedFile {
        rel_path: "etc/systemd/user/xdg-document-portal.service.d/90-cch-desktop.conf",
        ownership: Ownership::Root,
        mode: 0o644,
        target_bytes: CCH_SESSION_SLICE_CONF_BYTES,
        known_stock_sha256: SESSION_SLICE_STOCK_SHA256,
        post_refresh: PostRefresh::SystemdUserReload,
    },
    ManagedFile {
        rel_path: "etc/systemd/user/xdg-permission-store.service.d/90-cch-desktop.conf",
        ownership: Ownership::Root,
        mode: 0o644,
        target_bytes: CCH_SESSION_SLICE_CONF_BYTES,
        known_stock_sha256: SESSION_SLICE_STOCK_SHA256,
        post_refresh: PostRefresh::SystemdUserReload,
    },
    ManagedFile {
        rel_path: ".config/openbox/rc.xml",
        ownership: Ownership::GuestUser,
        mode: 0o644,
        target_bytes: OPENBOX_RC_XML_BYTES,
        known_stock_sha256: &[
            "c79cb7ffb1dd586990647a89e153e0c5530aada7e869fcbf5fc10a1bd4b34bdc",
            "01b499ba32efe861a85b64be6471bee8960a5d1ccc4dd9b96746126d5f7ed1a8",
            "730b648ffdba21b56993a18e59c634b74b09a22f4ecdb12e8e35dc614e2e3a8d",
        ],
        post_refresh: PostRefresh::OpenboxReconfigure,
    },
];

/// Refreshes managed stock guest files on normal boot without ever blocking or aborting startup.
#[cfg(target_os = "linux")]
pub(super) fn refresh_stock_files(user: &Arc<GuestUser>) {
    // SAFETY: geteuid() has no preconditions.
    if unsafe { libc::geteuid() } != 0 {
        return;
    }
    let guest_home_rel = match user.home.strip_prefix("/") {
        Ok(rel) if !rel.as_os_str().is_empty() => rel,
        _ => {
            eprintln!("cch-guestd: warning: invalid guest home for stock file refresh");
            Path::new("")
        }
    };
    let ids = OwnerIds {
        root_uid: 0,
        root_gid: 0,
        user_uid: user.uid(),
        user_gid: user.gid(),
    };
    let summary = refresh_all_with(
        Path::new("/"),
        guest_home_rel,
        MANAGED_FILES,
        ids,
        run_as_guest_user_linux,
    );
    if summary.refreshed > 0 || summary.user_modified > 0 || summary.errors > 0 {
        eprintln!(
            "cch-guestd: stock file refresh complete (refreshed={}, up_to_date={}, user_modified={}, missing={}, errors={})",
            summary.refreshed,
            summary.up_to_date,
            summary.user_modified,
            summary.missing,
            summary.errors
        );
    }
    if summary.openbox_reconfigure {
        let user = Arc::clone(user);
        tokio::spawn(async move {
            reconfigure_openbox(user).await;
        });
    }
    if summary.systemd_user_reload {
        let user = Arc::clone(user);
        tokio::spawn(async move {
            reload_systemd_user(user).await;
        });
    }
}

/// Runs all managed entries under `fs_root`, isolating errors per entry so a failing entry never
/// prevents later entries from being refreshed.
pub(crate) fn refresh_all_with<F>(
    fs_root: &Path,
    guest_home_rel: &Path,
    entries: &[ManagedFile],
    ids: OwnerIds,
    mut run_as_user: F,
) -> RefreshSummary
where
    F: FnMut(u32, u32, Box<dyn FnOnce() -> io::Result<RefreshOutcome> + Send>) -> io::Result<RefreshOutcome>,
{
    let mut summary = RefreshSummary::default();
    for entry in entries {
        let result = match entry.ownership {
            Ownership::Root => refresh_entry_in_root(fs_root, guest_home_rel, entry, ids),
            Ownership::GuestUser => {
                let root = fs_root.to_path_buf();
                let home = guest_home_rel.to_path_buf();
                let entry_copy = *entry;
                run_as_user(
                    ids.user_uid,
                    ids.user_gid,
                    Box::new(move || refresh_entry_in_root(&root, &home, &entry_copy, ids)),
                )
            }
        };
        match result {
            Ok(RefreshOutcome::UpToDate) => {
                summary.up_to_date += 1;
            }
            Ok(RefreshOutcome::Refreshed) => {
                summary.refreshed += 1;
                eprintln!("cch-guestd: refreshed stock file {}", entry.display_path());
                match entry.post_refresh {
                    PostRefresh::None => {}
                    PostRefresh::OpenboxReconfigure => summary.openbox_reconfigure = true,
                    PostRefresh::SystemdUserReload => summary.systemd_user_reload = true,
                }
            }
            Ok(RefreshOutcome::UserModified) => {
                summary.user_modified += 1;
                eprintln!(
                    "cch-guestd: skipped user-modified file {}",
                    entry.display_path()
                );
            }
            Ok(RefreshOutcome::Missing) => {
                summary.missing += 1;
            }
            Err(error) => {
                summary.errors += 1;
                eprintln!(
                    "cch-guestd: warning: could not refresh {}: {error}",
                    entry.display_path()
                );
            }
        }
    }
    summary
}

/// Inspects and conditionally replaces a single managed file pinned to `fs_root`.
pub(crate) fn refresh_entry_in_root(
    fs_root: &Path,
    guest_home_rel: &Path,
    entry: &ManagedFile,
    ids: OwnerIds,
) -> io::Result<RefreshOutcome> {
    if entry.mode & !0o0777 != 0 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "managed file mode must contain only regular permission bits",
        ));
    }
    if entry.target_bytes.len() as u64 > MAX_MANAGED_FILE_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "managed file exceeds maximum size",
        ));
    }

    let Some((parent, leaf)) = open_parent_for_entry(fs_root, guest_home_rel, entry, ids)? else {
        return Ok(RefreshOutcome::Missing);
    };

    // Open target file without following symlinks and without blocking on FIFOs.
    // SAFETY: parent is an open directory fd and leaf is a single NUL-terminated component.
    let existing_fd = unsafe {
        libc::openat(
            parent.as_raw_fd(),
            leaf.as_ptr(),
            libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC,
        )
    };
    if existing_fd < 0 {
        let error = io::Error::last_os_error();
        if error.kind() == io::ErrorKind::NotFound {
            return Ok(RefreshOutcome::Missing);
        }
        return Err(error);
    }

    let existing_file = File::from(owned(existing_fd)?);
    let meta = existing_file.metadata()?;
    if !meta.is_file() || meta.nlink() != 1 {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "refusing non-regular or hardlinked target file",
        ));
    }
    match entry.ownership {
        Ownership::Root => {
            if meta.uid() != ids.root_uid || meta.gid() != ids.root_gid {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "unexpected root target file ownership",
                ));
            }
        }
        Ownership::GuestUser => {
            if meta.uid() != ids.user_uid {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "unexpected guest target file ownership",
                ));
            }
        }
    }
    if meta.len() > MAX_MANAGED_FILE_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "target file exceeds maximum size",
        ));
    }

    let mut existing_bytes = Vec::with_capacity((meta.len() as usize).min(64 * 1024));
    existing_file
        .take(MAX_MANAGED_FILE_BYTES + 1)
        .read_to_end(&mut existing_bytes)?;
    if existing_bytes.len() as u64 > MAX_MANAGED_FILE_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "target file grew beyond maximum size",
        ));
    }

    let existing_sha = sha256_hex(&existing_bytes);
    let target_sha = sha256_hex(entry.target_bytes);
    if existing_sha == target_sha {
        return Ok(RefreshOutcome::UpToDate);
    }
    if !entry
        .known_stock_sha256
        .contains(&existing_sha.as_str())
    {
        return Ok(RefreshOutcome::UserModified);
    }

    // For Root entries running as root, explicitly fchown the staged temp file to root_uid:root_gid.
    // For GuestUser entries, the worker thread has already dropped to user_uid:user_gid.
    // SAFETY: geteuid() has no preconditions.
    let chown_to = match entry.ownership {
        Ownership::Root if unsafe { libc::geteuid() } == 0 => Some((ids.root_uid, ids.root_gid)),
        _ => None,
    };
    atomic_replace_in_dir(&parent, &leaf, entry.target_bytes, entry.mode, chown_to)?;
    Ok(RefreshOutcome::Refreshed)
}

fn open_parent_for_entry(
    fs_root: &Path,
    guest_home_rel: &Path,
    entry: &ManagedFile,
    ids: OwnerIds,
) -> io::Result<Option<(File, CString)>> {
    let rel_components = normal_components(Path::new(entry.rel_path))?;
    let (leaf, parent_components) = rel_components
        .split_last()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "empty managed path"))?;

    let root_c = CString::new(fs_root.as_os_str().as_bytes())
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "invalid root path"))?;
    let mut dir = File::from(open_dir(libc::AT_FDCWD, &root_c)?);
    verify_root_dir(&dir, ids)?;

    match entry.ownership {
        Ownership::Root => {
            for component in parent_components {
                let Some(next) = open_child_dir_if_exists(&dir, component)? else {
                    return Ok(None);
                };
                verify_root_dir(&next, ids)?;
                dir = next;
            }
        }
        Ownership::GuestUser => {
            let home_components = normal_components(guest_home_rel)?;
            let (home_leaf, home_ancestors) = home_components.split_last().ok_or_else(|| {
                io::Error::new(io::ErrorKind::InvalidInput, "empty guest home path")
            })?;
            for ancestor in home_ancestors {
                let Some(next) = open_child_dir_if_exists(&dir, ancestor)? else {
                    return Ok(None);
                };
                verify_root_dir(&next, ids)?;
                dir = next;
            }
            let Some(home_dir) = open_child_dir_if_exists(&dir, home_leaf)? else {
                return Ok(None);
            };
            verify_user_dir(&home_dir, ids)?;
            dir = home_dir;

            for component in parent_components {
                let Some(next) = open_child_dir_if_exists(&dir, component)? else {
                    return Ok(None);
                };
                verify_user_dir(&next, ids)?;
                dir = next;
            }
        }
    }

    Ok(Some((dir, leaf.clone())))
}

fn normal_components(path: &Path) -> io::Result<Vec<CString>> {
    let raw = path.as_os_str().as_bytes();
    if raw.is_empty() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "managed path must not be empty",
        ));
    }
    let mut parts = Vec::new();
    for segment in raw.split(|&byte| byte == b'/') {
        if segment.is_empty() || segment == b"." || segment == b".." {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "managed path must contain only normal relative components",
            ));
        }
        parts.push(CString::new(segment).map_err(|_| {
            io::Error::new(io::ErrorKind::InvalidInput, "NUL byte in path component")
        })?);
    }
    Ok(parts)
}

fn open_child_dir_if_exists(parent: &File, name: &CStr) -> io::Result<Option<File>> {
    match open_dir(parent.as_raw_fd(), name) {
        Ok(fd) => Ok(Some(File::from(fd))),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

fn verify_root_dir(dir: &File, ids: OwnerIds) -> io::Result<()> {
    let meta = dir.metadata()?;
    if !meta.is_dir()
        || meta.uid() != ids.root_uid
        || meta.gid() != ids.root_gid
        || meta.mode() & 0o022 != 0
    {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "unsafe root directory along managed path",
        ));
    }
    Ok(())
}

fn verify_user_dir(dir: &File, ids: OwnerIds) -> io::Result<()> {
    let meta = dir.metadata()?;
    if !meta.is_dir() || meta.uid() != ids.user_uid || meta.mode() & 0o022 != 0 {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "unsafe guest directory along managed path",
        ));
    }
    Ok(())
}

fn atomic_replace_in_dir(
    parent: &File,
    leaf: &CStr,
    content: &[u8],
    mode: u32,
    chown_to: Option<(u32, u32)>,
) -> io::Result<()> {
    let mut created = None;
    for _ in 0..TEMP_ATTEMPTS {
        let seq = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
        let temp_name = CString::new(format!(".cch-refresh.{}.{seq}.tmp", std::process::id()))
            .map_err(io::Error::other)?;
        // SAFETY: parent is an open directory fd, temp_name is NUL-terminated, and mode is
        // passed for O_CREAT.
        let fd = unsafe {
            libc::openat(
                parent.as_raw_fd(),
                temp_name.as_ptr(),
                libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW | libc::O_CLOEXEC,
                0o600,
            )
        };
        if fd >= 0 {
            created = Some((temp_name, owned(fd)?));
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
            "could not allocate unique refresh temp file",
        )
    })?;

    let result = (|| -> io::Result<()> {
        let mut file = File::from(tmp_fd);
        file.write_all(content)?;
        if let Some((uid, gid)) = chown_to {
            // SAFETY: file is an open descriptor owned by this function.
            checked(unsafe { libc::fchown(file.as_raw_fd(), uid, gid) })?;
        }
        // Apply exact mode via fchmod so process umask cannot alter permissions.
        file.set_permissions(Permissions::from_mode(mode))?;
        file.sync_all()?;
        drop(file);
        // SAFETY: parent is an open directory fd and both names are single NUL-terminated
        // components. renameat replaces the directory entry atomically without following symlinks.
        checked(unsafe {
            libc::renameat(
                parent.as_raw_fd(),
                temp_name.as_ptr(),
                parent.as_raw_fd(),
                leaf.as_ptr(),
            )
        })
    })();

    if result.is_err() {
        // SAFETY: clean up the temp file created in parent.
        unsafe {
            libc::unlinkat(parent.as_raw_fd(), temp_name.as_ptr(), 0);
        }
        return result;
    }

    if let Err(error) = parent.sync_all() {
        eprintln!("cch-guestd: warning: could not fsync parent dir after refresh: {error}");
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
    // SAFETY: caller passes a newly created file descriptor.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

fn open_dir(at: libc::c_int, path: &CStr) -> io::Result<OwnedFd> {
    // SAFETY: path is NUL-terminated and flags do not include O_CREAT.
    owned(unsafe { libc::openat(at, path.as_ptr(), DIR_OPEN_FLAGS) })
}

/// Runs `work` inside a dedicated single-use OS thread whose credentials are permanently dropped
/// to `(uid, gid)` via raw Linux `setxid` syscalls, leaving the main daemon thread untouched.
#[cfg(target_os = "linux")]
fn run_as_guest_user_linux<F, T>(uid: u32, gid: u32, work: F) -> io::Result<T>
where
    F: FnOnce() -> io::Result<T> + Send + 'static,
    T: Send + 'static,
{
    // SAFETY: geteuid() and getegid() have no preconditions.
    let (euid, egid) = unsafe { (libc::geteuid(), libc::getegid()) };
    if euid != 0 {
        if euid == uid && egid == gid {
            return work();
        }
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "cannot drop privileges to guest user without root",
        ));
    }
    if uid == 0 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "refusing to run guest-user refresh as root",
        ));
    }
    let handle = std::thread::Builder::new()
        .name("cch-refresh-user".into())
        .spawn(move || {
            drop_thread_privileges_linux(uid, gid)?;
            work()
        })?;
    handle
        .join()
        .map_err(|_| io::Error::other("guest-user refresh worker panicked"))?
}

#[cfg(target_os = "linux")]
fn drop_thread_privileges_linux(uid: u32, gid: u32) -> io::Result<()> {
    // Raw Linux setxid syscalls change credentials for ONLY this single-use OS thread,
    // bypassing libc's multi-threaded __synccall so the main daemon keeps root.
    // SAFETY: syscall numbers and argument types match Linux kernel ABI on x86_64 and aarch64.
    unsafe {
        if libc::prctl(libc::PR_SET_KEEPCAPS, 0, 0, 0, 0) != 0
            || libc::prctl(libc::PR_GET_KEEPCAPS, 0, 0, 0, 0) != 0
        {
            return Err(io::Error::last_os_error());
        }
        if libc::syscall(
            libc::SYS_setgroups,
            0 as libc::size_t,
            std::ptr::null::<libc::gid_t>(),
        ) != 0
        {
            return Err(io::Error::last_os_error());
        }
        if libc::syscall(
            libc::SYS_setresgid,
            gid as libc::gid_t,
            gid as libc::gid_t,
            gid as libc::gid_t,
        ) != 0
        {
            return Err(io::Error::last_os_error());
        }
        if libc::syscall(
            libc::SYS_setresuid,
            uid as libc::uid_t,
            uid as libc::uid_t,
            uid as libc::uid_t,
        ) != 0
        {
            return Err(io::Error::last_os_error());
        }
        if libc::prctl(libc::PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0 {
            return Err(io::Error::last_os_error());
        }
        let (mut ruid, mut euid, mut suid) = (0 as libc::uid_t, 0 as libc::uid_t, 0 as libc::uid_t);
        if libc::getresuid(&mut ruid, &mut euid, &mut suid) != 0
            || [ruid, euid, suid] != [uid; 3]
        {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "failed to verify dropped uid",
            ));
        }
        let (mut rgid, mut egid, mut sgid) = (0 as libc::gid_t, 0 as libc::gid_t, 0 as libc::gid_t);
        if libc::getresgid(&mut rgid, &mut egid, &mut sgid) != 0
            || [rgid, egid, sgid] != [gid; 3]
        {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "failed to verify dropped gid",
            ));
        }
        if libc::getgroups(0, std::ptr::null_mut()) != 0 {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "supplementary groups remained after privilege drop",
            ));
        }
    }
    Ok(())
}

/// Returns true when an `openbox` process owned by `expected_uid` is present under `proc_root`.
pub(crate) fn is_openbox_running_in(proc_root: &Path, expected_uid: u32) -> bool {
    let Ok(entries) = fs::read_dir(proc_root) else {
        return false;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let bytes = name.as_bytes();
        if bytes.is_empty() || !bytes.iter().all(u8::is_ascii_digit) {
            continue;
        }
        let path = entry.path();
        let Ok(comm) = fs::read_to_string(path.join("comm")) else {
            continue;
        };
        if comm.trim() != "openbox" {
            continue;
        }
        let Ok(status) = fs::read_to_string(path.join("status")) else {
            continue;
        };
        if parse_status_real_uid(&status) == Some(expected_uid) {
            return true;
        }
    }
    false
}

#[cfg(target_os = "linux")]
async fn reconfigure_openbox(user: Arc<GuestUser>) {
    if !is_openbox_running_in(Path::new("/proc"), user.uid()) {
        return;
    }
    match user.command("/usr/bin/openbox", Spawn::default()) {
        Ok(mut cmd) => {
            cmd.arg("--reconfigure");
            match bounded_output(cmd, 1024, OPENBOX_RECONFIGURE_TIMEOUT).await {
                Ok((status, _)) if status.success() => {}
                Ok((status, _)) => {
                    eprintln!("cch-guestd: warning: openbox --reconfigure exited with {status}");
                }
                Err(error) => {
                    eprintln!("cch-guestd: warning: openbox --reconfigure failed: {error}");
                }
            }
        }
        Err(error) => {
            eprintln!("cch-guestd: warning: could not prepare openbox --reconfigure: {error}");
        }
    }
}

/// Returns true when `<run_user_root>/<expected_uid>/bus` is a Unix socket owned by `expected_uid`.
pub(crate) fn is_user_bus_ready_in(run_user_root: &Path, expected_uid: u32) -> bool {
    let bus_path = run_user_root.join(expected_uid.to_string()).join("bus");
    let Ok(meta) = fs::symlink_metadata(&bus_path) else {
        return false;
    };
    meta.file_type().is_socket() && meta.uid() == expected_uid
}

#[cfg(target_os = "linux")]
async fn reload_systemd_user(user: Arc<GuestUser>) {
    if !is_user_bus_ready_in(Path::new("/run/user"), user.uid()) {
        return;
    }
    let runtime_dir = format!("/run/user/{}", user.uid());
    let bus = format!("unix:path={runtime_dir}/bus");
    match user.command("/usr/bin/systemctl", Spawn::default()) {
        Ok(mut cmd) => {
            cmd.env("XDG_RUNTIME_DIR", &runtime_dir)
                .env("DBUS_SESSION_BUS_ADDRESS", &bus)
                .args(["--user", "daemon-reload"]);
            match bounded_output(cmd, 1024, SYSTEMD_USER_RELOAD_TIMEOUT).await {
                Ok((status, _)) if status.success() => {}
                Ok((status, _)) => {
                    eprintln!(
                        "cch-guestd: warning: systemctl --user daemon-reload exited with {status}"
                    );
                }
                Err(error) => {
                    eprintln!("cch-guestd: warning: systemctl --user daemon-reload failed: {error}");
                }
            }
        }
        Err(error) => {
            eprintln!(
                "cch-guestd: warning: could not prepare systemctl --user daemon-reload: {error}"
            );
        }
    }
}

/// Pure-Rust FIPS 180-4 SHA-256 returning a lowercase 64-character hex digest.
pub(crate) fn sha256_hex(data: &[u8]) -> String {
    const INIT: [u32; 8] = [
        0x6a09_e667,
        0xbb67_ae85,
        0x3c6e_f372,
        0xa54f_f53a,
        0x510e_527f,
        0x9b05_688c,
        0x1f83_d9ab,
        0x5be0_cd19,
    ];
    const K: [u32; 64] = [
        0x428a_2f98, 0x7137_4491, 0xb5c0_fbcf, 0xe9b5_dba5, 0x3956_c25b, 0x59f1_11f1, 0x923f_82a4,
        0xab1c_5ed5, 0xd807_aa98, 0x1283_5b01, 0x2431_85be, 0x550c_7dc3, 0x72be_5d74, 0x80de_b1fe,
        0x9bdc_06a7, 0xc19b_f174, 0xe49b_69c1, 0xefbe_4786, 0x0fc1_9dc6, 0x240c_a1cc, 0x2de9_2c6f,
        0x4a74_84aa, 0x5cb0_a9dc, 0x76f9_88da, 0x983e_5152, 0xa831_c66d, 0xb003_27c8, 0xbf59_7fc7,
        0xc6e0_0bf3, 0xd5a7_9147, 0x06ca_6351, 0x1429_2967, 0x27b7_0a85, 0x2e1b_2138, 0x4d2c_6dfc,
        0x5338_0d13, 0x650a_7354, 0x766a_0abb, 0x81c2_c92e, 0x9272_2c85, 0xa2bf_e8a1, 0xa81a_664b,
        0xc24b_8b70, 0xc76c_51a3, 0xd192_e819, 0xd699_0624, 0xf40e_3585, 0x106a_a070, 0x19a4_c116,
        0x1e37_6c08, 0x2748_774c, 0x34b0_bcb5, 0x391c_0cb3, 0x4ed8_aa4a, 0x5b9c_ca4f, 0x682e_6ff3,
        0x748f_82ee, 0x78a5_636f, 0x84c8_7814, 0x8cc7_0208, 0x90be_fffa, 0xa450_6ceb, 0xbef9_a3f7,
        0xc671_78f2,
    ];

    fn compress(state: &mut [u32; 8], block: &[u8; 64]) {
        let mut w = [0u32; 64];
        for (i, chunk) in block.chunks_exact(4).enumerate() {
            w[i] = u32::from_be_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }

        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut h] = *state;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let temp1 = h
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);

            h = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }

        state[0] = state[0].wrapping_add(a);
        state[1] = state[1].wrapping_add(b);
        state[2] = state[2].wrapping_add(c);
        state[3] = state[3].wrapping_add(d);
        state[4] = state[4].wrapping_add(e);
        state[5] = state[5].wrapping_add(f);
        state[6] = state[6].wrapping_add(g);
        state[7] = state[7].wrapping_add(h);
    }

    let mut state = INIT;
    let mut chunks = data.chunks_exact(64);
    for chunk in chunks.by_ref() {
        let block: &[u8; 64] = chunk.try_into().expect("64-byte SHA-256 block");
        compress(&mut state, block);
    }

    let rem = chunks.remainder();
    let mut pad = [0u8; 128];
    pad[..rem.len()].copy_from_slice(rem);
    pad[rem.len()] = 0x80;
    let padded_len = if rem.len() < 56 { 64 } else { 128 };
    let bit_len = (data.len() as u64).wrapping_mul(8);
    pad[padded_len - 8..padded_len].copy_from_slice(&bit_len.to_be_bytes());

    let first: &[u8; 64] = pad[..64].try_into().expect("first padded block");
    compress(&mut state, first);
    if padded_len == 128 {
        let second: &[u8; 64] = pad[64..128].try_into().expect("second padded block");
        compress(&mut state, second);
    }

    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(64);
    for word in state {
        for byte in word.to_be_bytes() {
            out.push(HEX[(byte >> 4) as usize] as char);
            out.push(HEX[(byte & 0x0f) as usize] as char);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use std::{
        collections::BTreeSet,
        fs,
        os::unix::fs::{MetadataExt, PermissionsExt, symlink},
        path::{Path, PathBuf},
        sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        },
    };

    use super::*;

    struct TempRoot(PathBuf);

    impl TempRoot {
        fn new(label: &str) -> Self {
            let seq = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
            let raw = std::env::temp_dir().join(format!(
                "cch-guestd-refresh-{label}-{}-{seq}",
                std::process::id()
            ));
            fs::create_dir_all(&raw).unwrap();
            fs::set_permissions(&raw, Permissions::from_mode(0o755)).unwrap();
            // Canonicalize so macOS /var -> /private/var symlink does not fail O_NOFOLLOW on root.
            Self(fs::canonicalize(&raw).unwrap())
        }

        fn mkdir(&self, rel: &str, mode: u32) -> PathBuf {
            let mut current = self.0.clone();
            for part in Path::new(rel).components() {
                current.push(part);
                if !current.exists() {
                    fs::create_dir(&current).unwrap();
                    fs::set_permissions(&current, Permissions::from_mode(mode)).unwrap();
                }
            }
            current
        }

        fn write_file(&self, rel: &str, bytes: &[u8], mode: u32) -> PathBuf {
            let full = self.0.join(rel);
            if let Some(parent) = full.parent() {
                let rel_parent = parent.strip_prefix(&self.0).unwrap();
                if !rel_parent.as_os_str().is_empty() {
                    self.mkdir(rel_parent.to_str().unwrap(), 0o755);
                }
            }
            fs::write(&full, bytes).unwrap();
            fs::set_permissions(&full, Permissions::from_mode(mode)).unwrap();
            full
        }
    }

    impl Drop for TempRoot {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn current_ids() -> OwnerIds {
        // SAFETY: getuid() and getgid() have no preconditions.
        let (uid, gid) = unsafe { (libc::getuid(), libc::getgid()) };
        OwnerIds {
            root_uid: uid,
            root_gid: gid,
            user_uid: uid,
            user_gid: gid,
        }
    }

    #[test]
    fn sha256_matches_fips_180_4_vectors() {
        assert_eq!(
            sha256_hex(b""),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
        assert_eq!(
            sha256_hex(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
        // 56-byte input forces a second padded block (boundary case).
        assert_eq!(
            sha256_hex(b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        );
        // 55-byte input fits in a single 64-byte padded block.
        assert_eq!(
            sha256_hex(&[b'a'; 55]),
            "9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318"
        );
        // Exact 64-byte block.
        assert_eq!(
            sha256_hex(&[b'b'; 64]),
            "a0fab1377f49a759b57f63318262ebe89fabfc990e8e93ceac2984561482b9d4"
        );
        // NIST 1,000,000 'a' vector.
        assert_eq!(
            sha256_hex(&vec![b'a'; 1_000_000]),
            "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"
        );
    }

    #[test]
    fn managed_manifest_matches_repo_guest_image_files_byte_for_byte() {
        let repo_root = Path::new(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap();
        let files_dir = repo_root.join("guest-image/files");
        let expected_sources: &[(&str, &str)] = &[
            ("usr/local/bin/cch-chromium", "cch-chromium"),
            (
                "usr/local/bin/cch-desktop-session-probe",
                "cch-desktop-session-probe",
            ),
            (
                "etc/systemd/user/app.slice.d/90-cch-desktop.conf",
                "cch-desktop-memory.conf",
            ),
            (
                "etc/systemd/user/gnome-keyring-daemon.service.d/90-cch-desktop.conf",
                "cch-session-slice.conf",
            ),
            (
                "etc/systemd/user/xdg-desktop-portal.service.d/90-cch-desktop.conf",
                "cch-session-slice.conf",
            ),
            (
                "etc/systemd/user/xdg-desktop-portal-gtk.service.d/90-cch-desktop.conf",
                "cch-session-slice.conf",
            ),
            (
                "etc/systemd/user/xdg-document-portal.service.d/90-cch-desktop.conf",
                "cch-session-slice.conf",
            ),
            (
                "etc/systemd/user/xdg-permission-store.service.d/90-cch-desktop.conf",
                "cch-session-slice.conf",
            ),
            (".config/openbox/rc.xml", "openbox-rc.xml"),
        ];

        assert_eq!(MANAGED_FILES.len(), expected_sources.len());
        let mut seen = BTreeSet::new();
        for (entry, (rel_path, source_name)) in MANAGED_FILES.iter().zip(expected_sources) {
            assert_eq!(entry.rel_path, *rel_path);
            assert!(seen.insert((entry.ownership as u8, entry.rel_path)));
            assert_eq!(entry.mode & !0o0777, 0);

            let disk_bytes = fs::read(files_dir.join(source_name)).unwrap();
            assert_eq!(
                entry.target_bytes,
                disk_bytes.as_slice(),
                "manifest bytes diverged from guest-image/files/{source_name}"
            );

            let current_hash = sha256_hex(&disk_bytes);
            assert!(
                entry.known_stock_sha256.contains(&current_hash.as_str()),
                "current stock hash {current_hash} missing from known_stock_sha256 for {rel_path}"
            );
            for hash in entry.known_stock_sha256 {
                assert_eq!(hash.len(), 64);
                assert!(
                    hash.bytes()
                        .all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
                );
            }
        }
    }

    #[test]
    fn replaces_matching_historical_stock_hash_atomically_and_sets_exact_mode() {
        let root = TempRoot::new("replace");
        let ids = current_ids();
        let old_stock = b"#!/bin/sh\necho old-stock\n";
        let new_stock = b"#!/bin/sh\necho new-stock\n";
        let old_hash = Box::leak(sha256_hex(old_stock).into_boxed_str());
        let known: &'static [&'static str] = Box::leak(vec![&*old_hash].into_boxed_slice());

        let target = root.write_file("usr/local/bin/cch-chromium", old_stock, 0o600);
        let entry = ManagedFile {
            rel_path: "usr/local/bin/cch-chromium",
            ownership: Ownership::Root,
            mode: 0o755,
            target_bytes: new_stock,
            known_stock_sha256: known,
            post_refresh: PostRefresh::None,
        };

        let outcome = refresh_entry_in_root(&root.0, Path::new("home/claude"), &entry, ids)
            .unwrap();
        assert_eq!(outcome, RefreshOutcome::Refreshed);
        assert_eq!(fs::read(&target).unwrap(), new_stock);
        let meta = fs::symlink_metadata(&target).unwrap();
        assert!(meta.is_file());
        assert_eq!(meta.mode() & 0o7777, 0o755);

        // No leftover temp files in parent directory.
        let entries: Vec<_> = fs::read_dir(target.parent().unwrap())
            .unwrap()
            .map(|e| e.unwrap().file_name())
            .collect();
        assert_eq!(entries.len(), 1);
    }

    #[test]
    fn already_up_to_date_is_fast_noop_preserving_inode_and_mtime() {
        let root = TempRoot::new("noop");
        let ids = current_ids();
        let stock = b"stock-v2\n";
        let target = root.write_file("etc/systemd/user/app.slice.d/90-cch-desktop.conf", stock, 0o644);
        let before = fs::symlink_metadata(&target).unwrap();

        let entry = ManagedFile {
            rel_path: "etc/systemd/user/app.slice.d/90-cch-desktop.conf",
            ownership: Ownership::Root,
            mode: 0o644,
            target_bytes: stock,
            known_stock_sha256: &[],
            post_refresh: PostRefresh::None,
        };

        let outcome = refresh_entry_in_root(&root.0, Path::new("home/claude"), &entry, ids)
            .unwrap();
        assert_eq!(outcome, RefreshOutcome::UpToDate);
        let after = fs::symlink_metadata(&target).unwrap();
        assert_eq!(before.ino(), after.ino());
        assert_eq!(before.mtime(), after.mtime());
        assert_eq!(before.mtime_nsec(), after.mtime_nsec());
    }

    #[test]
    fn user_modified_file_is_skipped_untouched() {
        let root = TempRoot::new("user-mod");
        let ids = current_ids();
        let old_stock = b"stock-v1\n";
        let user_custom = b"user-custom-config\n";
        let new_stock = b"stock-v2\n";
        let old_hash = Box::leak(sha256_hex(old_stock).into_boxed_str());
        let known: &'static [&'static str] = Box::leak(vec![&*old_hash].into_boxed_slice());

        let target = root.write_file("home/claude/.config/openbox/rc.xml", user_custom, 0o644);
        let before = fs::symlink_metadata(&target).unwrap();

        let entry = ManagedFile {
            rel_path: ".config/openbox/rc.xml",
            ownership: Ownership::GuestUser,
            mode: 0o644,
            target_bytes: new_stock,
            known_stock_sha256: known,
            post_refresh: PostRefresh::OpenboxReconfigure,
        };

        let summary = refresh_all_with(
            &root.0,
            Path::new("home/claude"),
            &[entry],
            ids,
            |_, _, work| work(),
        );
        assert_eq!(summary.user_modified, 1);
        assert_eq!(summary.refreshed, 0);
        assert!(!summary.openbox_reconfigure);
        assert_eq!(fs::read(&target).unwrap(), user_custom);
        assert_eq!(fs::symlink_metadata(&target).unwrap().ino(), before.ino());
    }

    #[test]
    fn missing_file_or_missing_parent_dir_is_skipped_without_creating() {
        let root = TempRoot::new("missing");
        let ids = current_ids();
        let entry = ManagedFile {
            rel_path: "etc/systemd/user/app.slice.d/90-cch-desktop.conf",
            ownership: Ownership::Root,
            mode: 0o644,
            target_bytes: b"[Slice]\n",
            known_stock_sha256: &[],
            post_refresh: PostRefresh::None,
        };

        // Missing parent directory
        let outcome = refresh_entry_in_root(&root.0, Path::new("home/claude"), &entry, ids)
            .unwrap();
        assert_eq!(outcome, RefreshOutcome::Missing);
        assert!(!root.0.join("etc").exists());

        // Existing parent directory, missing leaf file
        root.mkdir("etc/systemd/user/app.slice.d", 0o755);
        let outcome = refresh_entry_in_root(&root.0, Path::new("home/claude"), &entry, ids)
            .unwrap();
        assert_eq!(outcome, RefreshOutcome::Missing);
        assert!(
            !root
                .0
                .join("etc/systemd/user/app.slice.d/90-cch-desktop.conf")
                .exists()
        );
    }

    #[test]
    fn refuses_symlink_target_symlink_parent_hardlink_fifo_and_world_writable_dir() {
        let ids = current_ids();
        let old_stock = b"stock-v1\n";
        let new_stock = b"stock-v2\n";
        let old_hash = Box::leak(sha256_hex(old_stock).into_boxed_str());
        let known: &'static [&'static str] = Box::leak(vec![&*old_hash].into_boxed_slice());

        // 1. Symlink at target file
        {
            let root = TempRoot::new("sym-target");
            let decoy = root.write_file("decoy.txt", old_stock, 0o644);
            let bin = root.mkdir("usr/local/bin", 0o755);
            symlink(&decoy, bin.join("cch-chromium")).unwrap();
            let entry = ManagedFile {
                rel_path: "usr/local/bin/cch-chromium",
                ownership: Ownership::Root,
                mode: 0o755,
                target_bytes: new_stock,
                known_stock_sha256: known,
                post_refresh: PostRefresh::None,
            };
            assert!(refresh_entry_in_root(&root.0, Path::new("home/claude"), &entry, ids).is_err());
            assert_eq!(fs::read(&decoy).unwrap(), old_stock);
        }

        // 2. Symlink at parent directory (user home subdir)
        {
            let root = TempRoot::new("sym-parent");
            let decoy_dir = root.mkdir("decoy_dir", 0o755);
            let decoy_file = root.write_file("decoy_dir/rc.xml", old_stock, 0o644);
            let cfg = root.mkdir("home/claude/.config", 0o755);
            symlink(&decoy_dir, cfg.join("openbox")).unwrap();
            let entry = ManagedFile {
                rel_path: ".config/openbox/rc.xml",
                ownership: Ownership::GuestUser,
                mode: 0o644,
                target_bytes: new_stock,
                known_stock_sha256: known,
                post_refresh: PostRefresh::OpenboxReconfigure,
            };
            assert!(refresh_entry_in_root(&root.0, Path::new("home/claude"), &entry, ids).is_err());
            assert_eq!(fs::read(&decoy_file).unwrap(), old_stock);
        }

        // 3. Symlink at /home/claude itself
        {
            let root = TempRoot::new("sym-home");
            let real_home = root.mkdir("elsewhere", 0o755);
            let decoy_file = root.write_file("elsewhere/.config/openbox/rc.xml", old_stock, 0o644);
            let home_parent = root.mkdir("home", 0o755);
            symlink(&real_home, home_parent.join("claude")).unwrap();
            let entry = ManagedFile {
                rel_path: ".config/openbox/rc.xml",
                ownership: Ownership::GuestUser,
                mode: 0o644,
                target_bytes: new_stock,
                known_stock_sha256: known,
                post_refresh: PostRefresh::OpenboxReconfigure,
            };
            assert!(refresh_entry_in_root(&root.0, Path::new("home/claude"), &entry, ids).is_err());
            assert_eq!(fs::read(&decoy_file).unwrap(), old_stock);
        }

        // 4. Hardlinked target (nlink == 2)
        {
            let root = TempRoot::new("hardlink");
            let decoy = root.write_file("decoy.txt", old_stock, 0o644);
            let bin = root.mkdir("usr/local/bin", 0o755);
            fs::hard_link(&decoy, bin.join("cch-chromium")).unwrap();
            let entry = ManagedFile {
                rel_path: "usr/local/bin/cch-chromium",
                ownership: Ownership::Root,
                mode: 0o755,
                target_bytes: new_stock,
                known_stock_sha256: known,
                post_refresh: PostRefresh::None,
            };
            assert!(refresh_entry_in_root(&root.0, Path::new("home/claude"), &entry, ids).is_err());
            assert_eq!(fs::read(&decoy).unwrap(), old_stock);
        }

        // 5. Named pipe (FIFO) does not block and is refused
        {
            let root = TempRoot::new("fifo");
            let bin = root.mkdir("usr/local/bin", 0o755);
            let fifo_path = bin.join("cch-chromium");
            let fifo_c = CString::new(fifo_path.as_os_str().as_bytes()).unwrap();
            // SAFETY: fifo_c is NUL-terminated.
            assert_eq!(unsafe { libc::mkfifo(fifo_c.as_ptr(), 0o644) }, 0);
            let entry = ManagedFile {
                rel_path: "usr/local/bin/cch-chromium",
                ownership: Ownership::Root,
                mode: 0o755,
                target_bytes: new_stock,
                known_stock_sha256: known,
                post_refresh: PostRefresh::None,
            };
            let err = refresh_entry_in_root(&root.0, Path::new("home/claude"), &entry, ids)
                .unwrap_err();
            assert_eq!(err.kind(), io::ErrorKind::PermissionDenied);
        }

        // 6. Group- or world-writable directory along path
        {
            let root = TempRoot::new("writable-dir");
            let target = root.write_file("usr/local/bin/cch-chromium", old_stock, 0o755);
            fs::set_permissions(target.parent().unwrap(), Permissions::from_mode(0o775)).unwrap();
            let entry = ManagedFile {
                rel_path: "usr/local/bin/cch-chromium",
                ownership: Ownership::Root,
                mode: 0o755,
                target_bytes: new_stock,
                known_stock_sha256: known,
                post_refresh: PostRefresh::None,
            };
            let err = refresh_entry_in_root(&root.0, Path::new("home/claude"), &entry, ids)
                .unwrap_err();
            assert_eq!(err.kind(), io::ErrorKind::PermissionDenied);
            assert_eq!(fs::read(&target).unwrap(), old_stock);
        }
    }

    #[test]
    fn guest_user_entries_dispatch_through_privilege_drop_and_set_openbox_reconfigure() {
        let root = TempRoot::new("priv-drop");
        let ids = current_ids();
        let old_rc = b"<openbox_config>old</openbox_config>\n";
        let new_rc = b"<openbox_config>new</openbox_config>\n";
        let old_hash = Box::leak(sha256_hex(old_rc).into_boxed_str());
        let known: &'static [&'static str] = Box::leak(vec![&*old_hash].into_boxed_slice());

        let rc_path = root.write_file("home/claude/.config/openbox/rc.xml", old_rc, 0o644);
        let root_file = root.write_file("usr/local/bin/cch-chromium", old_rc, 0o755);

        let entries = [
            ManagedFile {
                rel_path: "usr/local/bin/cch-chromium",
                ownership: Ownership::Root,
                mode: 0o755,
                target_bytes: new_rc,
                known_stock_sha256: known,
                post_refresh: PostRefresh::None,
            },
            ManagedFile {
                rel_path: ".config/openbox/rc.xml",
                ownership: Ownership::GuestUser,
                mode: 0o644,
                target_bytes: new_rc,
                known_stock_sha256: known,
                post_refresh: PostRefresh::OpenboxReconfigure,
            },
        ];

        let drop_calls = Arc::new(AtomicUsize::new(0));
        let calls_ref = Arc::clone(&drop_calls);
        let summary = refresh_all_with(
            &root.0,
            Path::new("home/claude"),
            &entries,
            ids,
            move |uid, gid, work| {
                assert_eq!(uid, ids.user_uid);
                assert_eq!(gid, ids.user_gid);
                calls_ref.fetch_add(1, Ordering::Relaxed);
                work()
            },
        );

        assert_eq!(drop_calls.load(Ordering::Relaxed), 1);
        assert_eq!(summary.refreshed, 2);
        assert_eq!(summary.errors, 0);
        assert!(summary.openbox_reconfigure);
        assert_eq!(fs::read(&rc_path).unwrap(), new_rc);
        assert_eq!(fs::read(&root_file).unwrap(), new_rc);
    }

    #[test]
    fn failing_entry_is_isolated_and_does_not_block_subsequent_entries() {
        let root = TempRoot::new("nonblocking");
        let ids = current_ids();
        let old_stock = b"stock-old\n";
        let new_stock = b"stock-new\n";
        let old_hash = Box::leak(sha256_hex(old_stock).into_boxed_str());
        let known: &'static [&'static str] = Box::leak(vec![&*old_hash].into_boxed_slice());

        // Entry 1: symlink -> fails with error
        let decoy = root.write_file("decoy.txt", old_stock, 0o644);
        let bin = root.mkdir("usr/local/bin", 0o755);
        symlink(&decoy, bin.join("bad-script")).unwrap();

        // Entry 2: valid stock file -> must still be refreshed despite Entry 1 failing
        let good = root.write_file("usr/local/bin/good-script", old_stock, 0o755);

        // Entry 3: guest user entry whose privilege drop fails -> isolated too
        let rc = root.write_file("home/claude/.config/openbox/rc.xml", old_stock, 0o644);

        let entries = [
            ManagedFile {
                rel_path: "usr/local/bin/bad-script",
                ownership: Ownership::Root,
                mode: 0o755,
                target_bytes: new_stock,
                known_stock_sha256: known,
                post_refresh: PostRefresh::None,
            },
            ManagedFile {
                rel_path: "usr/local/bin/good-script",
                ownership: Ownership::Root,
                mode: 0o755,
                target_bytes: new_stock,
                known_stock_sha256: known,
                post_refresh: PostRefresh::None,
            },
            ManagedFile {
                rel_path: ".config/openbox/rc.xml",
                ownership: Ownership::GuestUser,
                mode: 0o644,
                target_bytes: new_stock,
                known_stock_sha256: known,
                post_refresh: PostRefresh::OpenboxReconfigure,
            },
        ];

        let summary = refresh_all_with(
            &root.0,
            Path::new("home/claude"),
            &entries,
            ids,
            |_, _, _| Err(io::Error::new(io::ErrorKind::PermissionDenied, "simulated drop failure")),
        );

        assert_eq!(summary.errors, 2);
        assert_eq!(summary.refreshed, 1);
        assert!(!summary.openbox_reconfigure);
        assert_eq!(fs::read(&good).unwrap(), new_stock);
        assert_eq!(fs::read(&decoy).unwrap(), old_stock);
        assert_eq!(fs::read(&rc).unwrap(), old_stock);
    }

    #[test]
    fn detects_running_openbox_owned_by_guest_uid_in_proc() {
        let proc_root = TempRoot::new("proc");
        // Unrelated process
        proc_root.write_file("100/comm", b"chromium\n", 0o644);
        proc_root.write_file("100/status", b"Uid:\t1000\t1000\t1000\t1000\n", 0o644);
        // Openbox owned by a different user
        proc_root.write_file("200/comm", b"openbox\n", 0o644);
        proc_root.write_file("200/status", b"Uid:\t2000\t2000\t2000\t2000\n", 0o644);
        assert!(!is_openbox_running_in(&proc_root.0, 1000));

        // Openbox owned by target guest user
        proc_root.write_file("300/comm", b"openbox\n", 0o644);
        proc_root.write_file("300/status", b"Uid:\t1000\t1000\t1000\t1000\n", 0o644);
        assert!(is_openbox_running_in(&proc_root.0, 1000));
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn linux_privilege_drop_refuses_different_uid_when_unprivileged_and_allows_self() {
        // SAFETY: geteuid() and getegid() have no preconditions.
        let (uid, gid) = unsafe { (libc::geteuid(), libc::getegid()) };
        if uid != 0 {
            let err = run_as_guest_user_linux(uid.saturating_add(1), gid, || Ok(())).unwrap_err();
            assert_eq!(err.kind(), io::ErrorKind::PermissionDenied);
            assert!(run_as_guest_user_linux(uid, gid, || Ok(42)).unwrap() == 42);
        }
    }

    #[test]
    fn rejects_invalid_paths_special_mode_bits_and_oversized_files() {
        let root = TempRoot::new("bounds");
        let ids = current_ids();
        let valid_bytes = b"ok\n";

        for bad_path in ["", "/etc/passwd", "../escape", "usr/../etc/foo", "usr/./bin/x"] {
            let entry = ManagedFile {
                rel_path: bad_path,
                ownership: Ownership::Root,
                mode: 0o644,
                target_bytes: valid_bytes,
                known_stock_sha256: &[],
                post_refresh: PostRefresh::None,
            };
            let err = refresh_entry_in_root(&root.0, Path::new("home/claude"), &entry, ids)
                .unwrap_err();
            assert_eq!(err.kind(), io::ErrorKind::InvalidInput);
        }

        // Special mode bits (setuid/setgid/sticky) must be rejected.
        let suid_entry = ManagedFile {
            rel_path: "usr/local/bin/tool",
            ownership: Ownership::Root,
            mode: 0o4755,
            target_bytes: valid_bytes,
            known_stock_sha256: &[],
            post_refresh: PostRefresh::None,
        };
        assert_eq!(
            refresh_entry_in_root(&root.0, Path::new("home/claude"), &suid_entry, ids)
                .unwrap_err()
                .kind(),
            io::ErrorKind::InvalidInput
        );

        // Oversized existing file must be rejected without touching it.
        let big_bytes = vec![b'x'; (MAX_MANAGED_FILE_BYTES + 1) as usize];
        let big_path = root.write_file("usr/local/bin/big", &big_bytes, 0o755);
        let big_entry = ManagedFile {
            rel_path: "usr/local/bin/big",
            ownership: Ownership::Root,
            mode: 0o755,
            target_bytes: valid_bytes,
            known_stock_sha256: &[],
            post_refresh: PostRefresh::None,
        };
        assert_eq!(
            refresh_entry_in_root(&root.0, Path::new("home/claude"), &big_entry, ids)
                .unwrap_err()
                .kind(),
            io::ErrorKind::InvalidData
        );
        assert_eq!(fs::metadata(&big_path).unwrap().len(), MAX_MANAGED_FILE_BYTES + 1);
    }

    #[test]
    fn full_manifest_against_populated_stock_root_is_noop() {
        let root = TempRoot::new("full-manifest");
        let ids = current_ids();
        let mut before_inodes = Vec::new();
        for entry in MANAGED_FILES {
            let rel = match entry.ownership {
                Ownership::Root => entry.rel_path.to_owned(),
                Ownership::GuestUser => format!("home/claude/{}", entry.rel_path),
            };
            let path = root.write_file(&rel, entry.target_bytes, entry.mode);
            before_inodes.push((path.clone(), fs::symlink_metadata(&path).unwrap().ino()));
        }

        let summary = refresh_all_with(
            &root.0,
            Path::new("home/claude"),
            MANAGED_FILES,
            ids,
            |_, _, work| work(),
        );
        assert_eq!(summary.up_to_date, MANAGED_FILES.len());
        assert_eq!(summary.refreshed, 0);
        assert_eq!(summary.user_modified, 0);
        assert_eq!(summary.missing, 0);
        assert_eq!(summary.errors, 0);
        assert!(!summary.openbox_reconfigure);
        assert!(!summary.systemd_user_reload);

        for (path, ino) in before_inodes {
            assert_eq!(fs::symlink_metadata(&path).unwrap().ino(), ino);
        }
    }

    #[test]
    fn systemd_user_dropin_refresh_sets_systemd_user_reload_flag() {
        let root = TempRoot::new("systemd-reload");
        let ids = current_ids();
        let old_conf = b"[Service]\nSlice=old.slice\n";
        let new_conf = b"[Service]\nSlice=session.slice\n";
        let old_hash = Box::leak(sha256_hex(old_conf).into_boxed_str());
        let known: &'static [&'static str] = Box::leak(vec![&*old_hash].into_boxed_slice());

        let dropin_rel = "etc/systemd/user/xdg-desktop-portal.service.d/90-cch-desktop.conf";
        let target = root.write_file(dropin_rel, old_conf, 0o644);
        let entry = ManagedFile {
            rel_path: dropin_rel,
            ownership: Ownership::Root,
            mode: 0o644,
            target_bytes: new_conf,
            known_stock_sha256: known,
            post_refresh: PostRefresh::SystemdUserReload,
        };

        let summary = refresh_all_with(
            &root.0,
            Path::new("home/claude"),
            &[entry],
            ids,
            |_, _, work| work(),
        );
        assert_eq!(summary.refreshed, 1);
        assert_eq!(summary.errors, 0);
        assert!(summary.systemd_user_reload);
        assert!(!summary.openbox_reconfigure);
        assert_eq!(fs::read(&target).unwrap(), new_conf);

        // Second pass is up-to-date and does not request another reload.
        let second = refresh_all_with(
            &root.0,
            Path::new("home/claude"),
            &[entry],
            ids,
            |_, _, work| work(),
        );
        assert_eq!(second.up_to_date, 1);
        assert!(!second.systemd_user_reload);

        // Every /etc/systemd/user/** entry in MANAGED_FILES must trigger SystemdUserReload.
        for managed in MANAGED_FILES {
            if managed.rel_path.starts_with("etc/systemd/user/") {
                assert_eq!(
                    managed.post_refresh,
                    PostRefresh::SystemdUserReload,
                    "systemd user drop-in {} must request SystemdUserReload",
                    managed.rel_path
                );
            }
        }
    }

    #[test]
    fn detects_user_bus_socket_owned_by_guest_uid() {
        use std::os::unix::net::UnixListener;

        let run_root = TempRoot::new("run-user");
        let ids = current_ids();
        let uid_dir = run_root.mkdir(&ids.user_uid.to_string(), 0o700);
        assert!(!is_user_bus_ready_in(&run_root.0, ids.user_uid));

        // Regular file named `bus` must not be accepted as a D-Bus socket.
        let bus_path = uid_dir.join("bus");
        fs::write(&bus_path, b"not-a-socket").unwrap();
        assert!(!is_user_bus_ready_in(&run_root.0, ids.user_uid));
        fs::remove_file(&bus_path).unwrap();

        // Bound Unix socket owned by current UID must be accepted.
        let _listener = UnixListener::bind(&bus_path).unwrap();
        assert!(is_user_bus_ready_in(&run_root.0, ids.user_uid));
        assert!(!is_user_bus_ready_in(
            &run_root.0,
            ids.user_uid.saturating_add(1)
        ));
    }

    #[test]
    fn known_stock_hashes_stay_in_sync_with_cch_upgrade_legacy_table() {
        let repo_root = Path::new(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap();
        let upgrade_src = fs::read_to_string(repo_root.join("guest-image/cchbin/cch-upgrade"))
            .expect("read guest-image/cchbin/cch-upgrade");

        // Extract `LEGACY = { ... }` entries without requiring a Python subprocess.
        let start = upgrade_src
            .find("LEGACY = {")
            .expect("LEGACY table missing from cch-upgrade");
        let rest = &upgrade_src[start..];
        let mut depth = 0usize;
        let mut end = None;
        for (idx, ch) in rest.char_indices() {
            match ch {
                '{' => depth += 1,
                '}' => {
                    depth -= 1;
                    if depth == 0 {
                        end = Some(idx);
                        break;
                    }
                }
                _ => {}
            }
        }
        let body = &rest[..end.expect("unterminated LEGACY dict in cch-upgrade")];

        let mut legacy_map: std::collections::BTreeMap<String, BTreeSet<String>> =
            std::collections::BTreeMap::new();
        let mut current_key: Option<String> = None;
        for line in body.lines().skip(1) {
            let trimmed = line.trim();
            if trimmed.is_empty() || trimmed.starts_with('#') {
                continue;
            }
            if let Some((lhs, rhs)) = trimmed.split_once(':') {
                let key = lhs.trim().trim_matches('"').to_owned();
                let set = legacy_map.entry(key.clone()).or_default();
                for token in rhs.split('"') {
                    if token.len() == 64 && token.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')) {
                        set.insert(token.to_owned());
                    }
                }
                current_key = if rhs.contains(')') { None } else { Some(key) };
            } else if let Some(ref key) = current_key {
                let set = legacy_map.entry(key.clone()).or_default();
                for token in trimmed.split('"') {
                    if token.len() == 64 && token.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')) {
                        set.insert(token.to_owned());
                    }
                }
                if trimmed.contains(')') {
                    current_key = None;
                }
            }
        }

        // Cross-check every managed file whose source appears in cch-upgrade LEGACY.
        let managed_sources: &[(&str, &str)] = &[
            ("usr/local/bin/cch-chromium", "cch-chromium"),
            (".config/openbox/rc.xml", "openbox-rc.xml"),
        ];
        for (rel_path, source_name) in managed_sources {
            let entry = MANAGED_FILES
                .iter()
                .find(|m| m.rel_path == *rel_path)
                .expect("managed entry present");
            let legacy_hashes = legacy_map
                .get(*source_name)
                .unwrap_or_else(|| panic!("missing LEGACY entry for {source_name}"));
            assert!(
                !legacy_hashes.is_empty(),
                "empty LEGACY entry for {source_name}"
            );

            // Deduplication check on known_stock_sha256.
            let known_set: BTreeSet<String> =
                entry.known_stock_sha256.iter().map(|s| (*s).to_owned()).collect();
            assert_eq!(
                known_set.len(),
                entry.known_stock_sha256.len(),
                "duplicate hash in known_stock_sha256 for {rel_path}"
            );

            // Every cch-upgrade LEGACY hash must be recognized by refresh.rs.
            for legacy_hash in legacy_hashes {
                assert!(
                    known_set.contains(legacy_hash),
                    "cch-upgrade LEGACY hash {legacy_hash} for {source_name} missing from refresh.rs known_stock_sha256"
                );
            }

            // Every historical (non-current) hash in refresh.rs must also be in cch-upgrade LEGACY.
            let current_hash = sha256_hex(entry.target_bytes);
            for known_hash in &known_set {
                if known_hash != &current_hash {
                    assert!(
                        legacy_hashes.contains(known_hash),
                        "refresh.rs historical hash {known_hash} for {source_name} missing from cch-upgrade LEGACY"
                    );
                }
            }
        }
    }
}
