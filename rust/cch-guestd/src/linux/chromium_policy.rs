use std::{
    ffi::CString,
    fs::{File, Permissions},
    io::{self, Read, Write},
    os::{
        fd::AsRawFd,
        unix::fs::{MetadataExt, PermissionsExt},
    },
    path::Path,
    sync::atomic::{AtomicU64, Ordering},
};

use super::plugins::fs::{checked, ensure_dir, open_absolute, owned};
use crate::chromium_meta::MANAGED_POLICY_CONTENT;

const POLICY_DIR: &str = "/etc/chromium";
const POLICY_FILE: &std::ffi::CStr = c"cchouse.json";
const TEMP_ATTEMPTS: usize = 8;
static TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

/// Idempotently ensures `/etc/chromium/policies/managed/cchouse.json` matches the curated managed
/// policy on normal boot, atomically replacing the file whenever its content or mode differs.
/// Degrades cleanly (logging only) if not root, if `/etc/chromium` is absent, or if any symlink or
/// ownership safety check fails.
pub(super) fn ensure_managed_policy() {
    // SAFETY: geteuid() has no preconditions.
    if unsafe { libc::geteuid() } != 0 {
        return;
    }
    if let Err(error) = ensure_managed_policy_at(Path::new(POLICY_DIR), 0, 0) {
        eprintln!("cch-guestd: could not ensure Chromium managed policy: {error}");
    }
}

fn ensure_managed_policy_at(etc_chromium: &Path, owner_uid: u32, owner_gid: u32) -> io::Result<()> {
    let etc = open_absolute(etc_chromium)?;
    let etc_meta = etc.metadata()?;
    if !etc_meta.is_dir()
        || etc_meta.uid() != owner_uid
        || etc_meta.gid() != owner_gid
        || etc_meta.mode() & 0o022 != 0
    {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "unsafe Chromium configuration directory",
        ));
    }

    let policies = ensure_dir(&etc, c"policies", owner_uid, owner_gid, 0o755, false)?;
    let managed = ensure_dir(&policies, c"managed", owner_uid, owner_gid, 0o755, false)?;

    // Check existing policy file without following symlinks.
    // SAFETY: managed is an open directory fd and POLICY_FILE is NUL-terminated.
    let existing = unsafe {
        libc::openat(
            managed.as_raw_fd(),
            POLICY_FILE.as_ptr(),
            libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC,
        )
    };
    if existing >= 0 {
        let file = File::from(owned(existing)?);
        let meta = file.metadata()?;
        if !meta.is_file()
            || meta.uid() != owner_uid
            || meta.gid() != owner_gid
            || meta.nlink() != 1
        {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "unsafe Chromium managed policy file",
            ));
        }
        if meta.mode() & 0o7777 == 0o644 && meta.len() == MANAGED_POLICY_CONTENT.len() as u64 {
            let mut bytes = Vec::with_capacity(MANAGED_POLICY_CONTENT.len() + 1);
            file.take(MANAGED_POLICY_CONTENT.len() as u64 + 1)
                .read_to_end(&mut bytes)?;
            if bytes == MANAGED_POLICY_CONTENT {
                return Ok(());
            }
        }
    } else {
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::NotFound {
            return Err(error);
        }
    }

    let mut created = None;
    for _ in 0..TEMP_ATTEMPTS {
        let seq = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
        let temp_name = CString::new(format!(".cchouse.json.tmp.{}.{seq}", std::process::id()))
            .map_err(io::Error::other)?;
        // SAFETY: managed is an open directory fd, temp_name is NUL-terminated, and mode is provided
        // for O_CREAT.
        let fd = unsafe {
            libc::openat(
                managed.as_raw_fd(),
                temp_name.as_ptr(),
                libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW | libc::O_CLOEXEC,
                0o644,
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
            "could not allocate unique Chromium policy temp file",
        )
    })?;

    let result = (|| -> io::Result<()> {
        let mut file = File::from(tmp_fd);
        // SAFETY: file is an open descriptor owned by this function.
        checked(unsafe { libc::fchown(file.as_raw_fd(), owner_uid, owner_gid) })?;
        // Apply 0644 explicitly via fchmod so process umask cannot hide the policy from the guest user.
        file.set_permissions(Permissions::from_mode(0o644))?;
        file.write_all(MANAGED_POLICY_CONTENT)?;
        file.sync_all()?;
        drop(file);
        // SAFETY: managed is an open directory fd and both names are single NUL-terminated components.
        checked(unsafe {
            libc::renameat(
                managed.as_raw_fd(),
                temp_name.as_ptr(),
                managed.as_raw_fd(),
                POLICY_FILE.as_ptr(),
            )
        })?;
        managed.sync_all()
    })();

    if result.is_err() {
        // SAFETY: clean up the temp file we just created in managed.
        unsafe {
            libc::unlinkat(managed.as_raw_fd(), temp_name.as_ptr(), 0);
        }
    }
    result
}

#[cfg(test)]
mod tests {
    use std::{
        fs,
        os::unix::fs::{MetadataExt, PermissionsExt, symlink},
        path::PathBuf,
    };

    use super::*;

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(label: &str) -> Self {
            let seq = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
            let path = std::env::temp_dir().join(format!(
                "cch-guestd-policy-{label}-{}-{seq}",
                std::process::id()
            ));
            fs::create_dir_all(&path).unwrap();
            fs::set_permissions(&path, Permissions::from_mode(0o755)).unwrap();
            Self(path)
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn current_owner() -> (u32, u32) {
        // SAFETY: getuid() and getgid() have no preconditions.
        unsafe { (libc::getuid(), libc::getgid()) }
    }

    #[test]
    fn creates_managed_policy_atomically_with_expected_permissions_and_is_idempotent() {
        let root = TempDir::new("fresh");
        let etc_chromium = root.0.join("chromium");
        fs::create_dir(&etc_chromium).unwrap();
        fs::set_permissions(&etc_chromium, Permissions::from_mode(0o755)).unwrap();
        let (uid, gid) = current_owner();

        ensure_managed_policy_at(&etc_chromium, uid, gid).unwrap();

        let policies = etc_chromium.join("policies");
        let managed = policies.join("managed");
        let target = managed.join("cchouse.json");

        assert_eq!(
            fs::symlink_metadata(&policies).unwrap().mode() & 0o7777,
            0o755
        );
        assert_eq!(
            fs::symlink_metadata(&managed).unwrap().mode() & 0o7777,
            0o755
        );
        let first_meta = fs::symlink_metadata(&target).unwrap();
        assert!(first_meta.is_file());
        assert_eq!(first_meta.mode() & 0o7777, 0o644);
        assert_eq!(fs::read(&target).unwrap(), MANAGED_POLICY_CONTENT);

        // Second call is a no-op and preserves the existing file inode.
        ensure_managed_policy_at(&etc_chromium, uid, gid).unwrap();
        let second_meta = fs::symlink_metadata(&target).unwrap();
        assert_eq!(second_meta.ino(), first_meta.ino());
        assert_eq!(fs::read(&target).unwrap(), MANAGED_POLICY_CONTENT);
    }

    #[test]
    fn repairs_stale_policy_content_or_restrictive_permissions() {
        let root = TempDir::new("repair");
        let etc_chromium = root.0.join("chromium");
        let managed = etc_chromium.join("policies/managed");
        fs::create_dir_all(&managed).unwrap();
        fs::set_permissions(&etc_chromium, Permissions::from_mode(0o755)).unwrap();
        fs::set_permissions(etc_chromium.join("policies"), Permissions::from_mode(0o755)).unwrap();
        fs::set_permissions(&managed, Permissions::from_mode(0o755)).unwrap();
        let target = managed.join("cchouse.json");
        fs::write(&target, b"{}").unwrap();
        fs::set_permissions(&target, Permissions::from_mode(0o600)).unwrap();
        let (uid, gid) = current_owner();

        ensure_managed_policy_at(&etc_chromium, uid, gid).unwrap();

        let meta = fs::symlink_metadata(&target).unwrap();
        assert_eq!(meta.mode() & 0o7777, 0o644);
        assert_eq!(fs::read(&target).unwrap(), MANAGED_POLICY_CONTENT);
    }

    #[test]
    fn atomically_upgrades_legacy_v0135_policy_when_content_differs() {
        let root = TempDir::new("upgrade-v0135");
        let etc_chromium = root.0.join("chromium");
        let managed = etc_chromium.join("policies/managed");
        fs::create_dir_all(&managed).unwrap();
        fs::set_permissions(&etc_chromium, Permissions::from_mode(0o755)).unwrap();
        fs::set_permissions(etc_chromium.join("policies"), Permissions::from_mode(0o755)).unwrap();
        fs::set_permissions(&managed, Permissions::from_mode(0o755)).unwrap();
        let target = managed.join("cchouse.json");
        let legacy_v0135 = b"{\"BrowserSignin\":0}\n";
        fs::write(&target, legacy_v0135).unwrap();
        fs::set_permissions(&target, Permissions::from_mode(0o644)).unwrap();
        let (uid, gid) = current_owner();

        ensure_managed_policy_at(&etc_chromium, uid, gid).unwrap();

        let upgraded = fs::symlink_metadata(&target).unwrap();
        assert_eq!(upgraded.mode() & 0o7777, 0o644);
        assert_eq!(fs::read(&target).unwrap(), MANAGED_POLICY_CONTENT);
        // No leftover temp files in managed directory.
        let entries: Vec<_> = fs::read_dir(&managed).unwrap().collect();
        assert_eq!(entries.len(), 1);
    }

    #[test]
    fn missing_etc_chromium_returns_not_found_without_creating_it() {
        let root = TempDir::new("missing");
        let etc_chromium = root.0.join("chromium");
        let (uid, gid) = current_owner();

        let err = ensure_managed_policy_at(&etc_chromium, uid, gid).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::NotFound);
        assert!(!etc_chromium.exists());
    }

    #[test]
    fn rejects_symlinks_at_every_component_and_target_file() {
        let (uid, gid) = current_owner();

        // 1. etc_chromium is a symlink
        {
            let root = TempDir::new("sym-etc");
            let decoy = root.0.join("decoy");
            fs::create_dir(&decoy).unwrap();
            let etc_chromium = root.0.join("chromium");
            symlink(&decoy, &etc_chromium).unwrap();
            assert!(ensure_managed_policy_at(&etc_chromium, uid, gid).is_err());
            assert!(!decoy.join("policies").exists());
        }

        // 2. policies is a symlink
        {
            let root = TempDir::new("sym-policies");
            let decoy = root.0.join("decoy");
            fs::create_dir(&decoy).unwrap();
            let etc_chromium = root.0.join("chromium");
            fs::create_dir(&etc_chromium).unwrap();
            fs::set_permissions(&etc_chromium, Permissions::from_mode(0o755)).unwrap();
            symlink(&decoy, etc_chromium.join("policies")).unwrap();
            assert!(ensure_managed_policy_at(&etc_chromium, uid, gid).is_err());
            assert!(!decoy.join("managed").exists());
        }

        // 3. managed is a symlink
        {
            let root = TempDir::new("sym-managed");
            let decoy = root.0.join("decoy");
            fs::create_dir(&decoy).unwrap();
            let etc_chromium = root.0.join("chromium");
            let policies = etc_chromium.join("policies");
            fs::create_dir_all(&policies).unwrap();
            fs::set_permissions(&etc_chromium, Permissions::from_mode(0o755)).unwrap();
            fs::set_permissions(&policies, Permissions::from_mode(0o755)).unwrap();
            symlink(&decoy, policies.join("managed")).unwrap();
            assert!(ensure_managed_policy_at(&etc_chromium, uid, gid).is_err());
            assert!(!decoy.join("cchouse.json").exists());
        }

        // 4. cchouse.json is a symlink
        {
            let root = TempDir::new("sym-file");
            let decoy = root.0.join("decoy.txt");
            fs::write(&decoy, b"untouched").unwrap();
            let etc_chromium = root.0.join("chromium");
            let managed = etc_chromium.join("policies/managed");
            fs::create_dir_all(&managed).unwrap();
            fs::set_permissions(&etc_chromium, Permissions::from_mode(0o755)).unwrap();
            fs::set_permissions(etc_chromium.join("policies"), Permissions::from_mode(0o755))
                .unwrap();
            fs::set_permissions(&managed, Permissions::from_mode(0o755)).unwrap();
            symlink(&decoy, managed.join("cchouse.json")).unwrap();
            assert!(ensure_managed_policy_at(&etc_chromium, uid, gid).is_err());
            assert_eq!(fs::read(&decoy).unwrap(), b"untouched");
        }
    }

    #[test]
    fn rejects_group_or_world_writable_directories_and_hardlinked_target() {
        let (uid, gid) = current_owner();

        // Group/world-writable etc_chromium
        {
            let root = TempDir::new("writable-etc");
            let etc_chromium = root.0.join("chromium");
            fs::create_dir(&etc_chromium).unwrap();
            fs::set_permissions(&etc_chromium, Permissions::from_mode(0o775)).unwrap();
            assert!(ensure_managed_policy_at(&etc_chromium, uid, gid).is_err());
        }

        // Hardlinked target file (nlink == 2)
        {
            let root = TempDir::new("hardlink");
            let etc_chromium = root.0.join("chromium");
            let managed = etc_chromium.join("policies/managed");
            fs::create_dir_all(&managed).unwrap();
            fs::set_permissions(&etc_chromium, Permissions::from_mode(0o755)).unwrap();
            fs::set_permissions(etc_chromium.join("policies"), Permissions::from_mode(0o755))
                .unwrap();
            fs::set_permissions(&managed, Permissions::from_mode(0o755)).unwrap();
            let decoy = root.0.join("decoy.json");
            fs::write(&decoy, b"orig").unwrap();
            fs::hard_link(&decoy, managed.join("cchouse.json")).unwrap();
            assert!(ensure_managed_policy_at(&etc_chromium, uid, gid).is_err());
            assert_eq!(fs::read(&decoy).unwrap(), b"orig");
        }
    }
}
