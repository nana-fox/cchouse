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
    fs::{self, File},
    io::{self, Read},
    os::{
        fd::AsRawFd,
        unix::{
            ffi::OsStrExt,
            fs::{FileTypeExt, MetadataExt},
        },
    },
    path::Path,
    sync::LazyLock,
};

#[cfg(target_os = "linux")]
use std::{sync::Arc, time::Duration};

use super::{
    digest::sha256_hex,
    fs_safe::{self, DirSync, Replace, TempName, open_dir},
};
use crate::chromium_meta::parse_status_real_uid;
#[cfg(target_os = "linux")]
use super::user::{GuestUser, Spawn, bounded_output};

/// Maximum size of any managed stock file read during boot refresh.
const MAX_MANAGED_FILE_BYTES: u64 = 1024 * 1024;
#[cfg(target_os = "linux")]
const OPENBOX_RECONFIGURE_TIMEOUT: Duration = Duration::from_secs(2);
#[cfg(target_os = "linux")]
const SYSTEMD_USER_RELOAD_TIMEOUT: Duration = Duration::from_secs(2);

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

const CCH_CHROMIUM_BYTES: &[u8] = include_bytes!("cch-chromium");
// The locked base image still seeds the old helper. Only transform the
// embedded source. The stock refresh checks the on-disk hash before writing.
const PACKAGE_SEED: &str = include_str!("../../../../guest-image/files/cch-desktop-package");
const PACKAGE_PRECHECK: &str = r#"        if recovering and manifest:
            verify_recovery(plan)

        def base_ready(item):
            name, version, arch = item
            return exact(before, item) or (
                recovering and manifest and before.get((name, arch)) == (version, "install ok triggers-pending")
            )

        if not all(base_ready(item) for item in base):"#;
const PACKAGE_TRIGGERS: &str = r#"    # APT does not invoke dpkg for a no-op install, even with pending base triggers.
    if all(exact(before, identity(item)) for item in packages):
        pending = sorted(
            name if arch == "all" else f"{name}:{arch}"
            for name, version, arch in map(identity, plan["manifest"]["base_packages"])
            if before.get((name, arch)) == (version, "install ok triggers-pending")
        )
        if pending:
            set_repo_opt_out()
            divert(True)
            command(["/usr/bin/dpkg", "--triggers-only", *pending])
            return
    if not interrupted:"#;
fn previous_desktop_package() -> String {
    PACKAGE_SEED.replace("        if not all(exact(before, item) for item in base):", PACKAGE_PRECHECK)
        .replace("    if not interrupted:", PACKAGE_TRIGGERS)
}

const PACKAGE_RESUME: &str = r#"        # dpkg can record the target version before clearing the reinstall flag.
        if current == (version, "install reinstreq unpacked") or (
                not interrupted and current == (version, "install reinstreq half-installed")):
            unpack.append(archive)
            recheck_after_unpack = True
            continue
        if not interrupted:
            continue
        # During replacement dpkg still reports the old version until unpack completes.
        if current[0] != version and state in ("half-configured", "unpacked", "half-installed"):
            # Removing Desktop leaves dependencies behind. Only the main package
            # needs an old Desktop version recorded in the job.
            if (current[1] != "install reinstreq " + state
                    or (name == APP and current[0] != plan.get("old_version"))
                    or not current[0]
                    or command(["/usr/bin/dpkg", "--compare-versions", current[0], "lt", version],
                               check=False).returncode != 0):
                raise Unverified()
            unpack.append(archive)
            recheck_after_unpack = True
            continue
        if state in ("config-files", "not-installed"):"#;
const PACKAGE_CHECKPOINT: &str = r#"    if not interrupted:
        # dpkg may have checkpointed its journal before refusing to configure
        # a package that needs reinstalling. The writing marker outlives the job.
        if not unpack:
            return
        job = json.loads(trusted_file(marker(plan).with_suffix(".json"), 512 * 1024))
        if (not isinstance(job, dict) or job.get("job_id") != plan["job_id"]
                or job.get("dirty") is not True or job.get("state") != "running"
                or job.get("kind") not in ("install", "upgrade")
                or job.get("base") != plan["manifest"]["base_disk_id"]):
            raise Unverified()
        target = job.get("target")
        if (not isinstance(target, dict) or target.get("version") != plan["commit"]["version"]
                or target.get("manifest_sha256") != plan["commit"]["manifest_sha256"]):
            raise Unverified()

    # The durable marker"#;
const PACKAGE_UNPACK: &str = r#"        command(["/usr/bin/dpkg", "--unpack", *unpack])
        if recheck_after_unpack:
            # Re-read the database and let offline APT order dependent configurations.
            return"#;
static DESKTOP_PACKAGE: LazyLock<String> = LazyLock::new(|| {
    previous_desktop_package()
        .replace(
            "    if not interrupted:\n        return\n\n    configure, unpack, triggers, missing = [], [], [], []",
            "    recheck_after_unpack = False\n    configure, unpack, triggers, missing = [], [], [], []",
        )
        .replace(r#"        if state in ("config-files", "not-installed"):"#, PACKAGE_RESUME)
        .replace("    # The durable marker", PACKAGE_CHECKPOINT)
        .replace(r#"        command(["/usr/bin/dpkg", "--unpack", *unpack])"#, PACKAGE_UNPACK)
});
const CCH_DESKTOP_SESSION_PROBE_BYTES: &[u8] =
    include_bytes!("../../../../guest-image/files/cch-desktop-session-probe");
const CCH_DESKTOP_MEMORY_CONF_BYTES: &[u8] =
    include_bytes!("../../../../guest-image/files/cch-desktop-memory.conf");
const CCH_SESSION_SLICE_CONF_BYTES: &[u8] =
    include_bytes!("../../../../guest-image/files/cch-session-slice.conf");
const OPENBOX_RC_XML_BYTES: &[u8] =
    include_bytes!("../../../../guest-image/files/openbox-rc.xml");

const SESSION_SLICE_SHA256: &str =
    "21550109710f30b5042fd4d01bf79046594ae258891c564fb64b4f8612c0aabf";
const SESSION_SLICE_STOCK_SHA256: &[&str] = &[SESSION_SLICE_SHA256];

/// Allowlisted stock guest files managed on boot.
static MANAGED_FILES: LazyLock<Vec<ManagedFile>> = LazyLock::new(|| vec![
    ManagedFile {
        rel_path: "usr/local/bin/cch-chromium",
        ownership: Ownership::Root,
        mode: 0o755,
        target_bytes: CCH_CHROMIUM_BYTES,
        known_stock_sha256: &[
            "91dff8aebc5a9a7484235be1239f0aa4f375e25e95aad122567e47f3c7921e93",
            "5c0f796263415e89905df3cec0b581a8ac17342b7308a129b214d30647d2bbee",
            "2f6d4dd5cc57300fbaaa982990a6bda914a1275d2f55f9302ff95537bfede650",
            "1da4851c653b26b0889ce5046f462668042725adc4cec37d812a59dfb2e233dd",
            "4d6b80b964337dd71e371449d4ab8df8d1bf65838d48da805f6a0b694e6e1ce3",
            "0f04da4a52ba96fc168f2953403fec49984b6746642db67da595b15a08ec8029",
            "1c8fc82ab883db8995232ab8ec3503437931eaaa86674f31d814d8d9c66601bb",
            "adb65a51608da58dc75c6fb560f9876f561677580a2f9f6af823510097fe6707",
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
            "871064f1746b11a71506d249d07ba79dafd913f5432941e91e6c80cca8a2cced",
        ],
        post_refresh: PostRefresh::None,
    },
    ManagedFile {
        rel_path: "usr/local/bin/cch-desktop-package",
        ownership: Ownership::Root,
        mode: 0o755,
        target_bytes: DESKTOP_PACKAGE.as_bytes(),
        known_stock_sha256: &[
            "441c7ee003b1406845c1593e31f7f7e7d0b3a03dea29b12fe1424ecf1a497ce9",
            "54a0863bc4a683ca0fa7f24512598f86dfaacf2e9a0be2df01f96ee932d1b40d",
            "10315accb56723249dd165774253ddebcc367cba244b3bfc7e34c133cf4dda28",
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
        target_bytes: include_bytes!("cch-portal-gtk.conf"),
        known_stock_sha256: &[
            SESSION_SLICE_SHA256,
            "ce2fbc616c9aeeb6a33b1b954e3812704128c138120a874d013df8de80386b82",
        ],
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
]);

// Recovery audits systemd units against the pre-interruption snapshot.
// Both boot modes may refresh the helper, but must leave that snapshot valid.
fn boot_files(maintenance: bool, pending: io::Result<bool>) -> &'static [ManagedFile] {
    match pending {
        Ok(true) => MANAGED_FILES
            .iter()
            .find(|entry| entry.rel_path == "usr/local/bin/cch-desktop-package")
            .map_or(&[], std::slice::from_ref),
        Ok(false) if !maintenance => &MANAGED_FILES,
        _ => &[],
    }
}

/// Refreshes stock files before the desktop recovery loop starts.
#[cfg(target_os = "linux")]
pub(super) fn refresh_stock_files(user: &Arc<GuestUser>, maintenance: bool) {
    // SAFETY: geteuid() has no preconditions.
    if unsafe { libc::geteuid() } != 0 {
        return;
    }
    let entries = boot_files(maintenance, super::desktop_apps::package_pending());
    if entries.is_empty() {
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
        entries,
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
    let existing_file = match fs_safe::open_leaf(&parent, &leaf) {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            return Ok(RefreshOutcome::Missing);
        }
        Err(error) => return Err(error),
    };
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
    fs_safe::replace_file(
        &parent,
        &leaf,
        entry.target_bytes,
        &Replace {
            temp: TempName {
                prefix: ".cch-refresh.",
                suffix: ".tmp",
            },
            mode: entry.mode,
            chown_to,
            // The refreshed file is already published; boot must not fail on the directory fsync.
            dir_sync: DirSync::BestEffort,
        },
    )?;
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

#[cfg(test)]
mod tests {
    use std::{
        collections::BTreeSet,
        fs::{self, Permissions},
        os::unix::fs::{MetadataExt, PermissionsExt, symlink},
        path::{Path, PathBuf},
        sync::{
            Arc,
            atomic::{AtomicU64, AtomicUsize, Ordering},
        },
    };

    use super::*;

    static TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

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

    const MANAGED_SOURCES: &[(&str, &str)] = &[
        ("usr/local/bin/cch-chromium", "cch-chromium"),
        (
            "usr/local/bin/cch-desktop-session-probe",
            "cch-desktop-session-probe",
        ),
        (
            "usr/local/bin/cch-desktop-package",
            "cch-desktop-package",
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
            "cch-portal-gtk.conf",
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

    #[test]
    fn managed_manifest_matches_stock_sources_byte_for_byte() {
        let repo_root = Path::new(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap();
        let files_dir = repo_root.join("guest-image/files");

        assert_eq!(MANAGED_FILES.len(), MANAGED_SOURCES.len());
        let mut seen = BTreeSet::new();
        for (entry, (rel_path, source_name)) in MANAGED_FILES.iter().zip(MANAGED_SOURCES) {
            assert_eq!(entry.rel_path, *rel_path);
            assert!(seen.insert((entry.ownership as u8, entry.rel_path)));
            assert_eq!(entry.mode & !0o0777, 0);

            // These overrides ship with guestd independently of the frozen seed.
            let source = if matches!(*source_name, "cch-portal-gtk.conf" | "cch-chromium") {
                Path::new(env!("CARGO_MANIFEST_DIR")).join("src/linux").join(source_name)
            } else {
                files_dir.join(source_name)
            };
            let disk_bytes = fs::read(&source).unwrap();
            let current_hash = sha256_hex(entry.target_bytes);
            if *source_name == "cch-desktop-package" {
                // Maintenance pins its generated bytes to this same digest.
                let upgrade = include_str!("../../../../guest-image/cchbin/cch-upgrade");
                assert_eq!(disk_bytes, PACKAGE_SEED.as_bytes());
                assert!(upgrade.contains(PACKAGE_PRECHECK));
                assert!(upgrade.contains(PACKAGE_TRIGGERS));
                assert!(upgrade.contains(PACKAGE_RESUME));
                assert!(upgrade.contains(PACKAGE_CHECKPOINT));
                assert!(upgrade.contains(PACKAGE_UNPACK));
                assert!(upgrade.contains(&format!("DESKTOP_PACKAGE_SHA256 = \"{current_hash}\"")));
            } else {
                assert_eq!(
                    entry.target_bytes,
                    disk_bytes.as_slice(),
                    "manifest bytes diverged from {}", source.display()
                );
            }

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
        for entry in MANAGED_FILES.iter() {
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
            &MANAGED_FILES,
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
    fn pending_package_defers_unit_changes_until_the_next_normal_boot() {
        for maintenance in [false, true] {
            let root = TempRoot::new("pending-package");
            let helper = root.write_file("usr/local/bin/cch-desktop-package", PACKAGE_SEED.as_bytes(), 0o755);
            let unit = root.write_file(
                "etc/systemd/user/xdg-desktop-portal-gtk.service.d/90-cch-desktop.conf",
                CCH_SESSION_SLICE_CONF_BYTES,
                0o644,
            );
            let boot = |maintenance, pending| {
                refresh_all_with(
                    &root.0,
                    Path::new("home/claude"),
                    boot_files(maintenance, pending),
                    current_ids(),
                    |_, _, work| work(),
                )
            };
            let summary = boot(maintenance, Ok(true));
            assert_eq!(fs::read(&unit).unwrap(), CCH_SESSION_SLICE_CONF_BYTES);
            assert_eq!(fs::read(&helper).unwrap(), DESKTOP_PACKAGE.as_bytes());
            assert_eq!(summary.refreshed, 1);
            assert_eq!(summary.missing, 0);
            assert!(!summary.systemd_user_reload);
            assert_eq!(boot(true, Ok(false)).refreshed, 0);
            assert_eq!(boot(false, Err(io::Error::other("unknown"))).refreshed, 0);
            assert_eq!(fs::read(&unit).unwrap(), CCH_SESSION_SLICE_CONF_BYTES);
            assert!(boot(false, Ok(false)).systemd_user_reload);
            assert_eq!(fs::read(&unit).unwrap(), include_bytes!("cch-portal-gtk.conf"));
        }
    }

    #[test]
    fn gtk_portal_refresh_migrates_only_the_stock_dropin() {
        let root = TempRoot::new("gtk-portal");
        let ids = current_ids();
        let gtk = MANAGED_FILES
            .iter()
            .find(|entry| {
                entry.rel_path == "etc/systemd/user/xdg-desktop-portal-gtk.service.d/90-cch-desktop.conf"
            })
            .unwrap();
        let refresh = || refresh_entry_in_root(&root.0, Path::new("home/claude"), gtk, ids).unwrap();
        let path = root.write_file(gtk.rel_path, CCH_SESSION_SLICE_CONF_BYTES, 0o644);
        assert_eq!(refresh(), RefreshOutcome::Refreshed);
        let config = fs::read_to_string(&path).unwrap();
        assert!(config.lines().any(|line| line == "Slice=session.slice"));
        assert!(config.lines().any(|line| line == "SystemCallFilter=~statx:ENOSYS"));
        assert_eq!(refresh(), RefreshOutcome::UpToDate);
        fs::write(&path, b"[Service]\n# custom\n").unwrap();
        assert_eq!(refresh(), RefreshOutcome::UserModified);
        assert_eq!(fs::read(&path).unwrap(), b"[Service]\n# custom\n");
        fs::remove_file(&path).unwrap();
        assert_eq!(refresh(), RefreshOutcome::Missing);
        assert!(!path.exists());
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
        for managed in MANAGED_FILES.iter() {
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

        // Cross-check EVERY MANAGED_FILES entry that also appears in cch-upgrade managed_files:
        // any file with historical (non-current) stock hashes in refresh.rs OR an entry in
        // cch-upgrade LEGACY must match bidirectionally with exact hash equality.
        assert_eq!(MANAGED_FILES.len(), MANAGED_SOURCES.len());
        let mut checked_legacy = 0usize;
        for (entry, (rel_path, source_name)) in MANAGED_FILES.iter().zip(MANAGED_SOURCES) {
            assert_eq!(entry.rel_path, *rel_path);
            assert!(
                upgrade_src.contains(source_name),
                "managed source {source_name} expected in cch-upgrade"
            );

            // Deduplication check on known_stock_sha256.
            let known_set: BTreeSet<String> =
                entry.known_stock_sha256.iter().map(|s| (*s).to_owned()).collect();
            assert_eq!(
                known_set.len(),
                entry.known_stock_sha256.len(),
                "duplicate hash in known_stock_sha256 for {rel_path}"
            );

            let current_hash = sha256_hex(entry.target_bytes);
            let historical_hashes: BTreeSet<String> = known_set
                .iter()
                .filter(|hash| *hash != &current_hash)
                .cloned()
                .collect();
            let legacy_hashes = legacy_map.get(*source_name);

            if !historical_hashes.is_empty() || legacy_hashes.is_some() {
                checked_legacy += 1;
                let legacy_hashes = legacy_hashes.unwrap_or_else(|| {
                    panic!(
                        "refresh.rs has historical stock hashes for {source_name} ({historical_hashes:?}) missing from cch-upgrade LEGACY"
                    )
                });
                assert_eq!(
                    legacy_hashes, &historical_hashes,
                    "cch-upgrade LEGACY and refresh.rs historical hashes diverged for {source_name}"
                );
            }
        }
        assert!(
            checked_legacy >= 3,
            "expected at least cch-chromium, cch-desktop-session-probe, and openbox-rc.xml in LEGACY cross-check"
        );
    }

    #[test]
    fn desktop_package_helper_refresh_matches_only_known_stock_and_preserves_missing_or_custom() {
        const OLD_HELPER_SHA256: &str =
            "441c7ee003b1406845c1593e31f7f7e7d0b3a03dea29b12fe1424ecf1a497ce9";

        let entry = MANAGED_FILES
            .iter()
            .find(|item| item.rel_path == "usr/local/bin/cch-desktop-package")
            .expect("cch-desktop-package must be registered in MANAGED_FILES");
        assert_eq!(entry.ownership, Ownership::Root);
        assert_eq!(entry.mode, 0o755);
        assert_eq!(entry.post_refresh, PostRefresh::None);
        assert_eq!(
            entry.known_stock_sha256,
            &[
                OLD_HELPER_SHA256,
                sha256_hex(previous_desktop_package().as_bytes()).as_str(),
                sha256_hex(entry.target_bytes).as_str(),
            ]
        );

        let root = TempRoot::new("desktop-package-helper");
        let ids = current_ids();
        let refresh =
            || refresh_entry_in_root(&root.0, Path::new("home/claude"), entry, ids).unwrap();

        // Missing parent directory and missing file must both be skipped without creating anything.
        assert_eq!(refresh(), RefreshOutcome::Missing);
        assert!(!root.0.join("usr").exists());
        root.mkdir("usr/local/bin", 0o755);
        assert_eq!(refresh(), RefreshOutcome::Missing);
        assert!(!root.0.join(entry.rel_path).exists());

        // Unknown-origin / user-modified helper must be preserved untouched.
        let custom = b"#!/usr/bin/python3 -I\n# custom local helper\n";
        let path = root.write_file(entry.rel_path, custom, 0o755);
        assert_eq!(refresh(), RefreshOutcome::UserModified);
        assert_eq!(fs::read(&path).unwrap(), custom);

        assert_eq!(sha256_hex(PACKAGE_SEED.as_bytes()), OLD_HELPER_SHA256);
        for stock in [PACKAGE_SEED, &previous_desktop_package()] {
            fs::write(&path, stock).unwrap();
            assert_eq!(refresh(), RefreshOutcome::Refreshed);
            assert_eq!(fs::read(&path).unwrap(), entry.target_bytes);
            assert_eq!(refresh(), RefreshOutcome::UpToDate);
        }
    }
}
