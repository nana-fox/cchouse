use std::{
    ffi::CStr,
    fs::File,
    io::{self, Read},
    os::unix::fs::MetadataExt,
    path::Path,
};

use super::{
    fs_safe::{self, DirSync, Replace, TempName},
    plugins::fs::{ensure_dir, open_absolute},
};
use crate::chromium_meta::MANAGED_POLICY_CONTENT;

const POLICY_DIR: &str = "/etc/chromium";
const POLICY_FILE: &CStr = c"cchouse.json";
const START_PAGE: &[u8] = include_bytes!("start.html");
const HOME_POLICY: &[u8] = br#"{
  "HomepageLocation": "file:///etc/chromium/cchouse-start.html",
  "HomepageIsNewTabPage": false,
  "ShowHomeButton": true
}
"#;

/// Install the local page before publishing the new launcher. These defaults
/// are independent of the managed policy and never write profile preferences.
pub(super) fn ensure_start_page() {
    // SAFETY: geteuid() has no preconditions.
    if unsafe { libc::geteuid() } != 0 {
        return;
    }
    if let Err(error) = ensure_start_page_at(Path::new(POLICY_DIR), 0, 0) {
        eprintln!("cch-guestd: could not ensure Chromium start page: {error}");
    }
}

fn ensure_start_page_at(path: &Path, uid: u32, gid: u32) -> io::Result<()> {
    let etc = configuration_dir(path, uid, gid)?;
    let page = ensure_file(&etc, c"cchouse-start.html", START_PAGE, uid, gid);
    let policies = ensure_dir(&etc, c"policies", uid, gid, 0o755, false)?;
    let recommended = ensure_dir(&policies, c"recommended", uid, gid, 0o755, false)?;
    // Withdraw our recommendation if an earlier boot installed the page
    // but this boot could not repair it.
    let content = if page.is_ok() { HOME_POLICY } else { b"{}\n" };
    ensure_file(&recommended, POLICY_FILE, content, uid, gid)?;
    page
}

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

fn configuration_dir(etc_chromium: &Path, owner_uid: u32, owner_gid: u32) -> io::Result<File> {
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

    Ok(etc)
}

fn ensure_managed_policy_at(etc_chromium: &Path, owner_uid: u32, owner_gid: u32) -> io::Result<()> {
    let etc = configuration_dir(etc_chromium, owner_uid, owner_gid)?;
    let policies = ensure_dir(&etc, c"policies", owner_uid, owner_gid, 0o755, false)?;
    let managed = ensure_dir(&policies, c"managed", owner_uid, owner_gid, 0o755, false)?;

    ensure_file(
        &managed,
        POLICY_FILE,
        MANAGED_POLICY_CONTENT,
        owner_uid,
        owner_gid,
    )
}

fn ensure_file(
    dir: &File,
    name: &CStr,
    content: &[u8],
    owner_uid: u32,
    owner_gid: u32,
) -> io::Result<()> {
    // Check existing file without following symlinks.
    match fs_safe::open_leaf(dir, name) {
        Ok(file) => {
            let meta = file.metadata()?;
            if !meta.is_file()
                || meta.uid() != owner_uid
                || meta.gid() != owner_gid
                || meta.nlink() != 1
            {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "unsafe Chromium configuration file",
                ));
            }
            if meta.mode() & 0o7777 == 0o644 && meta.len() == content.len() as u64 {
                let mut bytes = Vec::with_capacity(content.len() + 1);
                file.take(content.len() as u64 + 1)
                    .read_to_end(&mut bytes)?;
                if bytes == content {
                    return Ok(());
                }
            }
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => return Err(error),
    }

    // The owner is set explicitly and 0644 applied via fchmod so process umask cannot hide the
    // file from the guest user.
    fs_safe::replace_file(
        dir,
        name,
        content,
        &Replace {
            temp: TempName {
                prefix: ".cchouse.json.tmp.",
                suffix: "",
            },
            mode: 0o644,
            chown_to: Some((owner_uid, owner_gid)),
            dir_sync: DirSync::Required,
        },
    )
}

#[cfg(test)]
mod tests {
    use std::{
        fs::{self, Permissions},
        os::unix::fs::{MetadataExt, PermissionsExt, symlink},
        path::PathBuf,
        sync::atomic::{AtomicU64, Ordering},
    };

    use super::*;

    static TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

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
    fn start_page_and_recommended_home_are_independent_of_managed_settings() {
        let root = TempDir::new("home");
        let (uid, gid) = current_owner();
        let etc = &root.0;
        let page = etc.join("cchouse-start.html");
        let home = etc.join("policies/recommended/cchouse.json");
        let managed = etc.join("policies/managed/cchouse.json");
        ensure_managed_policy_at(etc, uid, gid).unwrap();
        fs::remove_file(&managed).unwrap();
        symlink(&page, &managed).unwrap();
        assert!(ensure_managed_policy_at(etc, uid, gid).is_err());
        ensure_start_page_at(etc, uid, gid).unwrap();
        assert_eq!(fs::read(&page).unwrap(), START_PAGE);
        let policy: serde_json::Value = serde_json::from_slice(&fs::read(&home).unwrap()).unwrap();
        assert_eq!(
            policy,
            serde_json::json!({
                "HomepageLocation": "file:///etc/chromium/cchouse-start.html",
                "HomepageIsNewTabPage": false,
                "ShowHomeButton": true
            })
        );
        for path in [&page, &home] {
            let before = fs::metadata(path).unwrap();
            assert_eq!(before.mode() & 0o7777, 0o644);
            ensure_start_page_at(etc, uid, gid).unwrap();
            assert_eq!(fs::metadata(path).unwrap().ino(), before.ino());
            fs::write(path, b"stale").unwrap();
            ensure_start_page_at(etc, uid, gid).unwrap();
        }
        assert_eq!(fs::read(&page).unwrap(), START_PAGE);
        assert_eq!(fs::read(&home).unwrap(), HOME_POLICY);
        assert!(managed.is_symlink());

        let decoy = etc.join("decoy");
        fs::write(&decoy, b"untouched").unwrap();
        fs::remove_file(&page).unwrap();
        symlink(&decoy, &page).unwrap();
        assert!(ensure_start_page_at(etc, uid, gid).is_err());
        assert_eq!(fs::read(&home).unwrap(), b"{}\n");
        fs::remove_file(&page).unwrap();
        fs::remove_file(&home).unwrap();
        fs::hard_link(&decoy, &home).unwrap();
        assert!(ensure_start_page_at(etc, uid, gid).is_err());
        assert_eq!(fs::read(&page).unwrap(), START_PAGE);
        assert_eq!(fs::read(&decoy).unwrap(), b"untouched");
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
