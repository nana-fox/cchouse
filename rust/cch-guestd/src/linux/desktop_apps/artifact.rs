#[cfg(test)]
mod tests {
    use super::*;
    use crate::linux::state::tests::Scratch;
    use std::{
        fs::{self, Permissions},
        os::unix::fs::{PermissionsExt, symlink},
    };

    const CONTRACT: &str = include_str!("../../../../../docs/contracts/desktop-app.md");
    const DIGEST: &str = "fd2ee2569423d316e913871ad7b1d56e0a6914813d9196d0209332ef43c99c81";
    const DEB: &str = "97accc7293a3380ffa30e06c1efa796c4e690ed3144ea8cd18b60b55896e9760";

    fn vector() -> &'static str {
        CONTRACT
            .split_once("共同清单夹具")
            .unwrap()
            .1
            .split_once("```json\n")
            .unwrap()
            .1
            .lines()
            .next()
            .unwrap()
    }

    #[test]
    fn both_devices_require_the_exact_top_mount_tag_and_hardening() {
        let app = b"43 20 0:44 / /mnt/cchapps ro,nosuid,nodev,noexec - virtiofs cchapps ro";
        let meta = b"42 20 0:44 / /mnt/cchappmeta ro,nosuid,nodev,noexec - virtiofs cchappmeta ro";
        let matches =
            |bytes, id, path, tag| device_entry(&safe::Mount::parse(bytes).unwrap(), id, path, tag);
        assert!(matches(app, b"43", SHARE, c"cchapps"));
        assert!(matches(meta, b"42", META, c"cchappmeta"));
        assert!(!matches(meta, b"42", SHARE, c"cchapps"));
        for invalid in [
            "42 20 0:44 /subdir /mnt/cchappmeta ro,nosuid,nodev,noexec - virtiofs cchappmeta ro",
            "42 20 0:44 / /mnt/cchappmeta rw,nosuid,nodev,noexec - virtiofs cchappmeta rw",
            "42 20 0:44 / /mnt/cchappmeta ro,nosuid,nodev - virtiofs cchappmeta ro",
            "42 20 0:44 / /mnt/cchappmeta ro,nosuid,nodev,noexec - tmpfs cchappmeta ro",
        ] {
            assert!(!matches(invalid.as_bytes(), b"42", META, c"cchappmeta"));
        }
    }

    #[test]
    fn shared_manifest_and_package_bytes() {
        let version = "1:2.0~rc1-1";
        assert!(parse_manifest(vector().as_bytes(), DIGEST, version, &"a".repeat(64)).is_ok());
        assert!(parse_manifest(vector().as_bytes(), DIGEST, version, &"f".repeat(64)).is_err());
        assert!(
            parse_manifest(vector().as_bytes(), DIGEST, "1:2.0~rc1-2", &"a".repeat(64)).is_err()
        );
        assert!(
            parse_manifest(
                format!("{}\n", vector()).as_bytes(),
                DIGEST,
                version,
                &"a".repeat(64)
            )
            .is_err()
        );
        let stage = Scratch::new("desktop-package-vector");
        let package = stage.0.join(format!("{DEB}.deb"));
        fs::write(&package, b"test deb\n").unwrap();
        assert!(verify_bytes(File::open(&package).unwrap(), 9, DEB).is_ok());
        fs::write(&package, b"test deb\r").unwrap();
        assert!(verify_bytes(File::open(&package).unwrap(), 9, DEB).is_err());
    }

    #[test]
    fn artifact_copy_checks_inode_kind_mount_and_verified_local_bytes() {
        let source = Scratch::new("desktop-package-source");
        let target = Scratch::new("desktop-package-target");
        let package = source.0.join("package.deb");
        fs::write(&package, b"test deb\n").unwrap();
        fs::set_permissions(&package, Permissions::from_mode(0o444)).unwrap();
        symlink("package.deb", source.0.join("alias.deb")).unwrap();
        let source_fd = File::open(&source.0).unwrap();
        let stage = File::open(&target.0).unwrap();
        let mount = mount_id(&source_fd).unwrap();
        assert!(copy_file(&source_fd, mount, &stage, c"alias.deb", 9, DEB).is_err());
        assert!(copy_file(&source_fd, mount + 1, &stage, c"package.deb", 9, DEB).is_err());
        assert!(copy_file(&source_fd, mount, &stage, c"package.deb", 9, DEB).is_ok());
        assert_eq!(
            fs::read(target.0.join("package.deb")).unwrap(),
            b"test deb\n"
        );
    }
}
use std::{
    collections::BTreeSet,
    ffi::{CStr, CString},
    fs::{self, File},
    io::{self, Read, Seek, Write},
    os::{
        fd::AsRawFd,
        unix::{ffi::OsStrExt, fs::MetadataExt},
    },
    path::{Path, PathBuf},
    ptr,
};

use serde::{Deserialize, Serialize};

use super::wire::{APP, hex, version_parts};
use crate::linux::{
    plugins::{
        artifact::{memory_file, sha256},
        fs as safe,
    },
    share::{mount_id, open_dir},
};

const SHARE: &str = "/mnt/cchapps";
const META: &str = "/mnt/cchappmeta";
pub(super) const DATA: &str = "/var/lib/cch-desktop";
const EXT4: u32 = 0xef53;
const VIRTIOFS: u32 = 0x6573_5546;
const MANIFEST_LIMIT: u64 = 262_144;
const MIB: u64 = 1024 * 1024;
const FLAGS: libc::c_ulong = libc::MS_RDONLY | libc::MS_NOSUID | libc::MS_NODEV | libc::MS_NOEXEC;
const BAD_ARTIFACT: &str = "artifact_unverified";

fn invalid() -> io::Error {
    io::Error::other("unverified desktop artifact")
}

pub(super) fn data_root() -> io::Result<File> {
    safe::ensure_dir(
        &safe::root_owned_path(Path::new("/var/lib"))?,
        c"cch-desktop",
        0,
        0,
        0o700,
        false,
    )
}

fn fs_type(file: &File, magic: u32) -> io::Result<bool> {
    let mut stat: libc::statfs = unsafe { std::mem::zeroed() };
    safe::checked(unsafe { libc::fstatfs(file.as_raw_fd(), &mut stat) })?;
    Ok(i128::from(stat.f_type) == i128::from(magic))
}

fn fs_usage(file: &File) -> io::Result<libc::statvfs> {
    let mut stat: libc::statvfs = unsafe { std::mem::zeroed() };
    safe::checked(unsafe { libc::fstatvfs(file.as_raw_fd(), &mut stat) })?;
    Ok(stat)
}

pub(super) fn mount_share() -> io::Result<()> {
    let apps = mount_device(c"cchapps", SHARE);
    let metadata = mount_device(c"cchappmeta", META);
    apps.and(metadata)
}

fn mount_device(tag: &CStr, path: &str) -> io::Result<()> {
    let parent = safe::root_owned_path(Path::new("/mnt"))?;
    let directory = match open_dir(parent.as_raw_fd(), tag) {
        Ok(existing) if mount_id(&existing)? != mount_id(&parent)? => {
            return verify_mount(&existing.into(), tag, path).map(|_| ());
        }
        Ok(existing) => {
            let existing = File::from(existing);
            safe::directory(&existing, 0, 0, 0o755)?;
            existing
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            safe::ensure_dir(&parent, tag, 0, 0, 0o755, true)?
        }
        Err(error) => return Err(error),
    };
    let target = CString::new(safe::path(&directory).as_os_str().as_bytes())?;
    safe::checked(unsafe {
        libc::mount(
            tag.as_ptr(),
            target.as_ptr(),
            c"virtiofs".as_ptr(),
            FLAGS,
            ptr::null(),
        )
    })?;
    verify_mount(&safe::open_absolute(Path::new(path))?, tag, path).map(|_| ())
}

pub(super) fn verified_share() -> io::Result<(File, u64)> {
    let share = safe::open_absolute(Path::new(SHARE))?;
    let id = verify_mount(&share, c"cchapps", SHARE)?;
    Ok((share, id))
}

fn verify_mount(root: &File, tag: &CStr, path: &str) -> io::Result<u64> {
    let id = mount_id(root)?;
    let id_text = id.to_string();
    let table = fs::read("/proc/self/mountinfo")?;
    let flags = libc::ST_RDONLY | libc::ST_NOSUID | libc::ST_NODEV | libc::ST_NOEXEC;
    if safe::mounts(&table)
        .flatten()
        .any(|entry| device_entry(&entry, id_text.as_bytes(), path, tag))
        && fs_type(root, VIRTIOFS)?
        && fs_usage(root)?.f_flag & flags == flags
        && mount_id(root)? == id
    {
        Ok(id)
    } else {
        Err(invalid())
    }
}

fn device_entry(entry: &safe::Mount<'_>, id: &[u8], path: &str, tag: &CStr) -> bool {
    entry.id == id
        && entry.root == b"/"
        && entry.target == path.as_bytes()
        && entry.fs == b"virtiofs"
        && entry.source == tag.to_bytes()
        && entry.hardened()
}

pub(super) fn base_disk() -> io::Result<String> {
    let root = safe::open_absolute(Path::new(META))?;
    let id = verify_mount(&root, c"cchappmeta", META)?;
    let mut entries = fs::read_dir(safe::path(&root))?;
    if entries
        .next()
        .transpose()?
        .is_none_or(|entry| entry.file_name() != "base-disk-id")
        || entries.next().is_some()
    {
        return Err(invalid());
    }
    let file = source_file(&root, id, c"base-disk-id")?;
    let mut bytes = String::new();
    file.take(66).read_to_string(&mut bytes)?;
    let digest = bytes
        .strip_suffix('\n')
        .filter(|value| hex(value, 64))
        .ok_or_else(invalid)?;
    if verify_mount(&safe::open_absolute(Path::new(META))?, c"cchappmeta", META)? != id {
        return Err(invalid());
    }
    Ok(digest.into())
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Manifest {
    version: u32,
    app_id: String,
    app_version: String,
    base_disk_id: String,
    architecture: String,
    pub packages: Vec<Package>,
    pub base_packages: Vec<Identity>,
    pub ext4_peak_bytes: u64,
    pub ext4_peak_inodes: u64,
    apfs_growth_bytes: u64,
    pub keyring_sha256: String,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Package {
    pub name: String,
    pub version: String,
    pub architecture: String,
    pub size: u64,
    pub sha256: String,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Identity {
    pub name: String,
    pub version: String,
    pub architecture: String,
}

fn package_identity(name: &str, version: &str, architecture: &str) -> bool {
    (2..=128).contains(&name.len())
        && name.as_bytes()[0].is_ascii_alphanumeric()
        && name
            .bytes()
            .all(|byte| matches!(byte, b'a'..=b'z' | b'0'..=b'9' | b'+' | b'-' | b'.'))
        && version_parts(version).is_some()
        && matches!(architecture, "arm64" | "all")
}

fn parse_manifest(
    bytes: &[u8],
    digest: &str,
    version: &str,
    disk_id: &str,
) -> io::Result<Manifest> {
    if bytes.is_empty() || bytes.len() as u64 > MANIFEST_LIMIT {
        return Err(invalid());
    }
    let mut input = memory_file()?;
    input.write_all(bytes)?;
    input.rewind()?;
    verify_bytes(input, bytes.len() as u64, digest)?;
    let manifest: Manifest = serde_json::from_slice(bytes).map_err(|_| invalid())?;
    if manifest.version != 1
        || manifest.app_id != APP
        || manifest.app_version != version
        || manifest.base_disk_id != disk_id
        || !hex(disk_id, 64)
        || manifest.architecture != "arm64"
        || !hex(&manifest.keyring_sha256, 64)
        || manifest.ext4_peak_bytes == 0
        || manifest.ext4_peak_inodes == 0
        || manifest.apfs_growth_bytes == 0
        || !(1..=256).contains(&manifest.packages.len())
        || manifest.base_packages.len() > 512
    {
        return Err(invalid());
    }
    let mut names = BTreeSet::new();
    let mut hashes = BTreeSet::new();
    let mut bytes_remaining = 1024 * MIB;
    let mut app = false;
    for package in &manifest.packages {
        let valid = package_identity(&package.name, &package.version, &package.architecture)
            && names.insert(package.name.as_str())
            && hex(&package.sha256, 64)
            && hashes.insert(&package.sha256)
            && (1..=512 * MIB).contains(&package.size);
        if !valid {
            return Err(invalid());
        }
        bytes_remaining = bytes_remaining
            .checked_sub(package.size)
            .ok_or_else(invalid)?;
        app |= package.name == APP && package.version == version && package.architecture == "arm64";
    }
    if !app
        || manifest.base_packages.iter().any(|package| {
            !package_identity(&package.name, &package.version, &package.architecture)
                || !names.insert(package.name.as_str())
        })
    {
        return Err(invalid());
    }
    Ok(manifest)
}

fn source_file(dir: &File, mount: u64, name: &CStr) -> io::Result<File> {
    // O_PATH avoids opening attacker-controlled device nodes or blocking on FIFOs.
    let node = safe::open_node(dir, name)?;
    let metadata = node.metadata()?;
    if !metadata.is_file()
        || metadata.nlink() != 1
        || metadata.mode() & 0o7777 != 0o444
        || mount_id(&node)? != mount
    {
        return Err(invalid());
    }
    File::open(safe::path(&node))
}

fn verify_bytes(file: File, length: u64, digest: &str) -> io::Result<()> {
    if file.metadata()?.len() != length || sha256(file)? != digest {
        return Err(invalid());
    }
    Ok(())
}

fn new_file(dir: &File, name: &CStr) -> io::Result<File> {
    let fd = unsafe {
        libc::openat(
            dir.as_raw_fd(),
            name.as_ptr(),
            libc::O_NOFOLLOW | libc::O_CREAT | libc::O_EXCL | libc::O_RDWR | libc::O_CLOEXEC,
            0o600,
        )
    };
    Ok(safe::owned(fd)?.into())
}

fn copy_file(
    dir: &File,
    mount: u64,
    stage: &File,
    name: &CStr,
    length: u64,
    digest: &str,
) -> io::Result<()> {
    let source = source_file(dir, mount, name)?;
    if source.metadata()?.len() != length {
        return Err(invalid());
    }
    let mut local = new_file(stage, name)?;
    if io::copy(&mut source.take(length + 1), &mut local)? != length {
        return Err(invalid());
    }
    local.sync_all()?;
    local.rewind()?;
    verify_bytes(local, length, digest)
}

pub(super) fn capacity(
    file: &File,
    manifest: &Manifest,
    coexist: (u64, u64),
    staged: (u64, u64),
) -> Result<(), &'static str> {
    if !fs_type(file, EXT4).map_err(|_| BAD_ARTIFACT)? {
        return Err(BAD_ARTIFACT);
    }
    let available = fs_usage(file).map_err(|_| "insufficient_space")?;
    let bytes = manifest
        .ext4_peak_bytes
        .max(1280 * MIB)
        .checked_add(coexist.0)
        .and_then(|peak| peak.checked_sub(staged.0));
    let inodes = manifest
        .ext4_peak_inodes
        .max(5120)
        .checked_add(coexist.1)
        .and_then(|peak| peak.checked_sub(staged.1));
    let free = available.f_frsize.checked_mul(available.f_bavail);
    if matches!((bytes, inodes, free), (Some(bytes), Some(inodes), Some(free)) if bytes <= free && inodes <= available.f_favail)
    {
        Ok(())
    } else {
        Err("insufficient_space")
    }
}

pub(super) fn allocated(path: &Path) -> io::Result<(u64, u64)> {
    let directory = safe::root_owned_path(path)?;
    let mount = mount_id(&directory)?;
    let (mut blocks, mut inodes) = (directory.metadata()?.blocks(), 1_u64);
    for item in fs::read_dir(safe::path(&directory))? {
        let name = CString::new(item?.file_name().as_bytes())?;
        let file = safe::open_node(&directory, &name)?;
        let meta = file.metadata()?;
        if !meta.is_file() || meta.uid() != 0 || mount_id(&file)? != mount {
            return Err(invalid());
        }
        blocks = blocks.checked_add(meta.blocks()).ok_or_else(invalid)?;
        inodes += 1;
    }
    Ok((blocks.checked_mul(512).ok_or_else(invalid)?, inodes))
}

pub(super) fn stage(
    job_id: &str,
    digest: &str,
    version: &str,
    disk: &str,
    coexist: (u64, u64),
) -> Result<(PathBuf, Manifest), &'static str> {
    if !hex(job_id, 32) || !hex(digest, 64) {
        return Err(BAD_ARTIFACT);
    }
    let acquire = || -> io::Result<_> {
        let (share, share_id) = verified_share()?;
        let bundle = File::from(open_dir(share.as_raw_fd(), &CString::new(digest)?)?);
        if bundle.metadata()?.mode() & 0o7777 != 0o555 || mount_id(&bundle)? != share_id {
            return Err(invalid());
        }
        let mut bytes = Vec::new();
        source_file(&bundle, share_id, c"manifest.json")?
            .take(MANIFEST_LIMIT + 1)
            .read_to_end(&mut bytes)?;
        let manifest = parse_manifest(&bytes, digest, version, disk)?;
        let mut expected = BTreeSet::from(["manifest.json".to_owned()]);
        expected.extend(
            manifest
                .packages
                .iter()
                .map(|p| format!("{}.deb", p.sha256)),
        );
        for item in fs::read_dir(safe::path(&bundle))? {
            if !item?
                .file_name()
                .to_str()
                .is_some_and(|name| expected.remove(name))
            {
                return Err(invalid());
            }
        }
        if !expected.is_empty() {
            return Err(invalid());
        }
        let data = data_root()?;
        let staging = safe::ensure_dir(&data, c"staging", 0, 0, 0o700, false)?;
        if mount_id(&staging)? != mount_id(&data)? {
            return Err(invalid());
        }
        Ok((bundle, share_id, bytes.len() as u64, manifest, staging))
    };
    let (bundle, share_id, manifest_length, manifest, staging) =
        acquire().map_err(|_| BAD_ARTIFACT)?;
    capacity(&staging, &manifest, coexist, (0, 0))?;
    let job = CString::new(job_id).map_err(|_| BAD_ARTIFACT)?;
    let mount = mount_id(&staging).map_err(|_| BAD_ARTIFACT)?;
    let local = safe::ensure_dir(&staging, &job, 0, 0, 0o700, true).map_err(|_| BAD_ARTIFACT)?;
    let copy = || -> io::Result<()> {
        if mount_id(&local)? != mount {
            return Err(invalid());
        }
        copy_file(
            &bundle,
            share_id,
            &local,
            c"manifest.json",
            manifest_length,
            digest,
        )?;
        for package in &manifest.packages {
            copy_file(
                &bundle,
                share_id,
                &local,
                &CString::new(format!("{}.deb", package.sha256))?,
                package.size,
                &package.sha256,
            )?;
        }
        if verified_share()?.1 != share_id {
            return Err(invalid());
        }
        local.sync_all()?;
        staging.sync_all()
    };
    if copy().is_err() {
        let _ = safe::remove_tree(&staging, &job, mount);
        return Err(BAD_ARTIFACT);
    }
    Ok((Path::new(DATA).join("staging").join(job_id), manifest))
}

pub(super) fn discard(job: &str) -> io::Result<()> {
    if !hex(job, 32) {
        return Err(invalid());
    }
    let parent = data_root()?;
    let staging = File::from(open_dir(parent.as_raw_fd(), c"staging")?);
    let mount = mount_id(&parent)?;
    if mount_id(&staging)? != mount {
        return Err(invalid());
    }
    safe::directory(&staging, 0, 0, 0o700)?;
    safe::remove_tree(&staging, &CString::new(job)?, mount)?;
    staging.sync_all()
}
