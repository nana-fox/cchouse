use std::{
    collections::{BTreeMap, BTreeSet},
    ffi::CString,
    fs::{self, File, Permissions},
    io::{self, Read, Seek, Write},
    os::{
        fd::AsRawFd,
        unix::{
            ffi::OsStrExt,
            fs::{MetadataExt, PermissionsExt},
        },
    },
    path::Path,
    process::{Command, Stdio},
    ptr,
};

use super::{
    super::{
        share::{mount_id, open_dir},
        state::boot_id,
    },
    fs as safe,
    wire::{self, Manifest, Spec},
};

pub(super) const DATA: &str = "/var/lib/cch-plugins";
const SHARE: &str = "/mnt/cchplugins";
const MAX_BYTES: u64 = 256 * 1024 * 1024;
const MAX_NODES: usize = 1024;
const MISMATCH: &str = "artifact_mismatch";
const MANIFEST: &str = "manifest_invalid";

pub(super) fn mount_share() -> io::Result<u64> {
    let parent = safe::root_owned_path(Path::new("/mnt"))?;
    // On a restart the existing, verified mount is reused. A foreign mount (including
    // a correctly named tag mounted without all flags) is never covered by another.
    let root = match open_dir(parent.as_raw_fd(), c"cchplugins") {
        Ok(existing) if mount_id(&existing)? != mount_id(&parent)? => {
            return verify_share(&existing.into());
        }
        Ok(existing) => {
            let existing = File::from(existing);
            safe::directory(&existing, 0, 0, 0o755)?;
            existing
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            safe::ensure_dir(&parent, c"cchplugins", 0, 0, 0o755, true)?
        }
        Err(error) => return Err(error),
    };
    let target = CString::new(safe::path(&root).as_os_str().as_bytes())?;
    safe::checked(unsafe {
        libc::mount(
            c"cchplugins".as_ptr(),
            target.as_ptr(),
            c"virtiofs".as_ptr(),
            libc::MS_RDONLY | libc::MS_NOSUID | libc::MS_NODEV | libc::MS_NOEXEC,
            ptr::null(),
        )
    })?;
    verify_share(&safe::open_absolute(Path::new(SHARE))?)
}

fn verify_share(root: &File) -> io::Result<u64> {
    let id = mount_id(root)?;
    let id_string = id.to_string();
    let mounts = fs::read("/proc/self/mountinfo")?;
    if !safe::mounts(&mounts)
        .flatten()
        .any(|entry| share_mount(&entry, id_string.as_bytes()))
    {
        return Err(safe::invalid());
    }
    check_share_fd(root, id)?;
    Ok(id)
}

fn share_mount(entry: &safe::Mount<'_>, id: &[u8]) -> bool {
    entry.id == id
        && entry.target == SHARE.as_bytes()
        && entry.fs == b"virtiofs"
        && entry.source == b"cchplugins"
        && entry.hardened()
}

fn check_share_fd(root: &File, id: u64) -> io::Result<()> {
    let mut stat: libc::statfs = unsafe { std::mem::zeroed() };
    let mut flags: libc::statvfs = unsafe { std::mem::zeroed() };
    safe::checked(unsafe { libc::fstatfs(root.as_raw_fd(), &mut stat) })?;
    safe::checked(unsafe { libc::fstatvfs(root.as_raw_fd(), &mut flags) })?;
    let required = libc::ST_RDONLY | libc::ST_NOSUID | libc::ST_NODEV | libc::ST_NOEXEC;
    if stat.f_type != 0x6573_5546 || flags.f_flag & required != required || mount_id(root)? != id {
        return Err(safe::invalid());
    }
    Ok(())
}

pub(super) fn data_root() -> io::Result<File> {
    let parent = safe::root_owned_path(Path::new("/var/lib"))?;
    safe::ensure_dir(&parent, c"cch-plugins", 0, 0, 0o755, false)
}

#[derive(Default)]
pub(super) struct Store {
    verified: BTreeMap<String, (u64, u64)>,
}

impl Store {
    pub fn prepare(&mut self, mount: u64, spec: &Spec) -> Result<(File, Manifest), &'static str> {
        let parent = store_root().map_err(|_| MISMATCH)?;
        let local = self
            .local_tree(&parent, mount, spec)
            .map_err(|_| MISMATCH)?;
        let manifest_node = safe::open_node(&local, c"plugin.json").map_err(|_| MANIFEST)?;
        regular(&manifest_node, 0o444, Some((0, 0))).map_err(|_| MANIFEST)?;
        let mut bytes = Vec::new();
        File::open(safe::path(&manifest_node))
            .map_err(|_| MANIFEST)?
            .take(16 * 1024 + 1)
            .read_to_end(&mut bytes)
            .map_err(|_| MANIFEST)?;
        let manifest = Manifest::parse(&bytes, spec)?;

        let mut components = spec.entry.split('/').peekable();
        let mut dir = local;
        let mut executable = loop {
            let name = CString::new(components.next().ok_or(MANIFEST)?).map_err(|_| MANIFEST)?;
            if components.peek().is_none() {
                let node = safe::open_node(&dir, &name).map_err(|_| MANIFEST)?;
                regular(&node, 0o555, Some((0, 0))).map_err(|_| MANIFEST)?;
                break File::open(safe::path(&node)).map_err(|_| MANIFEST)?;
            }
            dir = open_dir(dir.as_raw_fd(), &name)
                .map_err(|_| MANIFEST)?
                .into();
        };
        let mut magic = [0; 4];
        executable.read_exact(&mut magic).map_err(|_| MANIFEST)?;
        if &magic != b"\x7fELF" {
            return Err(MANIFEST);
        }
        Ok((executable, manifest))
    }

    fn local_tree(&mut self, parent: &File, mount: u64, spec: &Spec) -> io::Result<File> {
        let name = CString::new(spec.tree_sha256.as_str())?;
        let local_mount = mount_id(parent)?;
        match open_dir(parent.as_raw_fd(), &name) {
            Ok(local) => {
                let local = File::from(local);
                let metadata = local.metadata()?;
                let identity = (metadata.dev(), metadata.ino());
                let trusted = safe::directory(&local, 0, 0, 0o555).is_ok()
                    && mount_id(&local)? == local_mount;
                if trusted
                    && (self.verified.get(&spec.tree_sha256) == Some(&identity)
                        || check_tree(&local, local_mount, spec).is_ok())
                {
                    self.verified.insert(spec.tree_sha256.clone(), identity);
                    return Ok(local);
                }
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) if matches!(error.raw_os_error(), Some(libc::ENOTDIR | libc::ELOOP)) => {}
            Err(error) => return Err(error),
        }
        self.verified.remove(&spec.tree_sha256);
        safe::remove_tree(parent, &name, local_mount)?;
        let share = safe::open_absolute(Path::new(SHARE))?;
        if verify_share(&share)? != mount {
            return Err(safe::invalid());
        }
        let source = open_dir(share.as_raw_fd(), &CString::new(spec.sha256.as_str())?)?.into();
        let local = copy_verified(parent, &source, mount, &name, spec)?;
        let metadata = local.metadata()?;
        self.verified
            .insert(spec.tree_sha256.clone(), (metadata.dev(), metadata.ino()));
        Ok(local)
    }

    pub fn collect(&mut self, keep: &BTreeSet<String>) -> io::Result<()> {
        let parent = store_root()?;
        let mount = mount_id(&parent)?;
        for entry in fs::read_dir(safe::path(&parent))? {
            let name = entry?.file_name();
            let Some(name) = name.to_str() else { continue };
            if (wire::hex(name, 64) || name.strip_prefix(".tmp-").is_some_and(|s| wire::hex(s, 32)))
                && !keep.contains(name)
            {
                self.verified.remove(name);
                safe::remove_tree(&parent, &CString::new(name)?, mount)?;
            }
        }
        Ok(())
    }
}

fn store_root() -> io::Result<File> {
    safe::ensure_dir(&data_root()?, c".store", 0, 0, 0o755, false)
}

fn copy_verified(
    parent: &File,
    source: &File,
    source_mount: u64,
    name: &std::ffi::CStr,
    spec: &Spec,
) -> io::Result<File> {
    if mount_id(source)? != source_mount || source.metadata()?.mode() & 0o7777 != 0o555 {
        return Err(safe::invalid());
    }
    let temporary = CString::new(format!(".tmp-{}", boot_id()?))?;
    let local_mount = mount_id(parent)?;
    let owner = parent.metadata()?;
    let staging = safe::ensure_dir(parent, &temporary, owner.uid(), owner.gid(), 0o700, true)?;
    let result = (|| {
        let mut copied = Tree::default();
        walk(
            source,
            source_mount,
            Some(&staging),
            &spec.entry,
            "",
            &mut copied,
        )?;
        staging.set_permissions(Permissions::from_mode(0o555))?;
        check_tree(&staging, local_mount, spec)?;
        staging.sync_all()?;
        // The parent and destination are both root-owned. Do not overwrite another tree.
        safe::checked(unsafe {
            // The static musl guest build does not export a renameat2 wrapper.
            libc::syscall(
                libc::SYS_renameat2,
                parent.as_raw_fd(),
                temporary.as_ptr(),
                parent.as_raw_fd(),
                name.as_ptr(),
                libc::RENAME_NOREPLACE,
            ) as libc::c_int
        })?;
        parent.sync_all()
    })();
    if result.is_err() {
        let _ = safe::remove_tree(parent, &temporary, local_mount);
    }
    result.map(|()| staging)
}

fn check_tree(local: &File, mount: u64, spec: &Spec) -> io::Result<()> {
    if tree_sha256(local, mount, &spec.entry)? != spec.tree_sha256 {
        return Err(safe::invalid());
    }
    Ok(())
}

#[derive(Default)]
struct Tree {
    nodes: BTreeMap<String, Record>,
    bytes: u64,
    owner: Option<(u32, u32)>,
}

enum Record {
    Dir,
    File {
        mode: u32,
        length: u64,
        digest: String,
    },
}

fn tree_sha256(root: &File, mount: u64, entry: &str) -> io::Result<String> {
    let stat = root.metadata()?;
    let mut tree = Tree {
        owner: Some((stat.uid(), stat.gid())),
        ..Default::default()
    };
    walk(root, mount, None, entry, "", &mut tree)?;
    let names = tree
        .nodes
        .keys()
        .filter(|name| !name.is_ascii())
        .map(String::as_str);
    verify_nfc(names)?;
    let mut records = memory_file()?;
    for (path, record) in tree.nodes {
        match record {
            Record::Dir => writeln!(records, "d\0{path}\x000555\x000\0")?,
            Record::File {
                mode,
                length,
                digest,
            } => {
                writeln!(records, "f\0{path}\0{mode:04o}\0{length}\0{digest}")?;
            }
        }
    }
    records.rewind()?;
    sha256(records)
}

fn walk(
    dir: &File,
    mount: u64,
    copy: Option<&File>,
    entry: &str,
    prefix: &str,
    tree: &mut Tree,
) -> io::Result<()> {
    for item in fs::read_dir(safe::path(dir))? {
        let component = item?.file_name();
        let component = component
            .to_str()
            .filter(|s| wire::artifact_component(s))
            .ok_or_else(safe::invalid)?;
        let path = if prefix.is_empty() {
            component.to_owned()
        } else {
            format!("{prefix}/{component}")
        };
        if tree.nodes.len() >= MAX_NODES || path.len() > 1024 || path.split('/').count() > 8 {
            return Err(safe::invalid());
        }
        let name = CString::new(component)?;
        let node = safe::open_node(dir, &name)?;
        if mount_id(&node)? != mount {
            return Err(safe::invalid());
        }
        let stat = node.metadata()?;
        if stat.is_dir() {
            if stat.mode() & 0o7777 != 0o555
                || tree
                    .owner
                    .is_some_and(|ids| ids != (stat.uid(), stat.gid()))
            {
                return Err(safe::invalid());
            }
            let dest = copy
                .map(|parent| {
                    let owner = parent.metadata()?;
                    safe::ensure_dir(parent, &name, owner.uid(), owner.gid(), 0o700, true)
                })
                .transpose()?;
            tree.nodes.insert(path.clone(), Record::Dir);
            walk(&node, mount, dest.as_ref(), entry, &path, tree)?;
            if let Some(dest) = dest {
                dest.set_permissions(Permissions::from_mode(0o555))?;
                dest.sync_all()?;
            }
        } else {
            let mode = if path == entry { 0o555 } else { 0o444 };
            regular(&node, mode, tree.owner)?;
            let length = stat.len();
            if length > MAX_BYTES - tree.bytes {
                return Err(safe::invalid());
            }
            let file = File::open(safe::path(&node))?;
            let digest = if let Some(dest) = copy {
                let fd = unsafe {
                    libc::openat(
                        dest.as_raw_fd(),
                        name.as_ptr(),
                        libc::O_WRONLY
                            | libc::O_EXCL
                            | libc::O_CREAT
                            | libc::O_NOFOLLOW
                            | libc::O_CLOEXEC,
                        0o600,
                    )
                };
                let mut output = File::from(safe::owned(fd)?);
                if io::copy(&mut file.take(length + 1), &mut output)? != length {
                    return Err(safe::invalid());
                }
                output.set_permissions(Permissions::from_mode(mode))?;
                output.sync_all()?;
                String::new() // The digest is computed from the destination in a separate pass.
            } else {
                sha256(file)?
            };
            tree.bytes += length;
            tree.nodes.insert(
                path,
                Record::File {
                    mode,
                    length,
                    digest,
                },
            );
        }
    }
    Ok(())
}

fn regular(file: &File, mode: u32, owner: Option<(u32, u32)>) -> io::Result<()> {
    let stat = file.metadata()?;
    if !stat.is_file()
        || stat.nlink() != 1
        || stat.mode() & 0o7777 != mode
        || owner.is_some_and(|ids| ids != (stat.uid(), stat.gid()))
    {
        return Err(safe::invalid());
    }
    Ok(())
}

pub(in crate::linux) fn memory_file() -> io::Result<File> {
    let fd = unsafe { libc::memfd_create(c"cch-plugin-tree".as_ptr(), libc::MFD_CLOEXEC) };
    Ok(safe::owned(fd)?.into())
}

// Use the base image's coreutils implementation, as the clipboard path does. No
// filenames or manifest values are passed as arguments to the digest helper.
pub(in crate::linux) fn sha256(file: File) -> io::Result<String> {
    let output = Command::new("/usr/bin/sha256sum")
        .env_clear()
        .stdin(Stdio::from(file))
        .stderr(Stdio::null())
        .output()?;
    let digest = std::str::from_utf8(&output.stdout)
        .ok()
        .and_then(|output| output.strip_suffix("  -\n"))
        .filter(|value| wire::hex(value, 64))
        .ok_or_else(safe::invalid)?;
    if !output.status.success() {
        return Err(safe::invalid());
    }
    Ok(digest.to_owned())
}

fn verify_nfc<'a>(mut names: impl Iterator<Item = &'a str>) -> io::Result<()> {
    let Some(first) = names.next() else {
        return Ok(());
    };
    let mut input = memory_file()?;
    for name in std::iter::once(first).chain(names) {
        writeln!(input, "{name}")?;
    }
    input.rewind()?;
    let status = Command::new("/usr/bin/python3")
        .args(["-I", "-c", "import sys,unicodedata as u; sys.exit(not all(u.is_normalized('NFC', s) for s in sys.stdin.buffer.read().decode('utf-8').split('\\n')))"])
        .env_clear().stdin(Stdio::from(input)).stdout(Stdio::null()).stderr(Stdio::null())
        .status()?;
    if !status.success() {
        return Err(safe::invalid());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::linux::state::tests::Scratch;
    use serde::Deserialize;
    use std::os::unix::fs::symlink;

    #[derive(Deserialize)]
    struct Vector {
        sha256: String,
        entry: String,
        files: BTreeMap<String, String>,
        directories: Vec<String>,
    }

    fn fixture() -> (Scratch, Spec) {
        let vector: Vector = serde_json::from_str(include_str!(
            "../../../../../app/Tests/Fixtures/plugin-tree-sha256.json"
        ))
        .unwrap();
        let root = Scratch::new("hello-http");
        for dir in vector.directories {
            fs::create_dir_all(root.0.join(dir)).unwrap();
        }
        for (path, contents) in vector.files {
            let file = root.0.join(&path);
            fs::create_dir_all(file.parent().unwrap()).unwrap();
            fs::write(&file, contents).unwrap();
            let mode = if path == vector.entry { 0o555 } else { 0o444 };
            fs::set_permissions(&file, Permissions::from_mode(mode)).unwrap();
        }
        permissions(&root.0, 0o555);
        let spec = Spec {
            id: "hello-http".into(),
            version: "0.1.0".into(),
            sha256: "1".repeat(64),
            tree_sha256: vector.sha256,
            entry: vector.entry,
            enabled: true,
        };
        (root, spec)
    }

    fn permissions(root: &Path, mode: u32) {
        fs::set_permissions(root, Permissions::from_mode(mode)).unwrap();
        for item in fs::read_dir(root).unwrap() {
            let item = item.unwrap();
            if item.file_type().unwrap().is_dir() {
                permissions(&item.path(), mode);
            }
        }
    }

    #[test]
    fn tree_sha256_matches_the_shared_contract_vector() {
        let (root, spec) = fixture();
        let dir = File::open(&root.0).unwrap();
        let digest = tree_sha256(&dir, mount_id(&dir).unwrap(), &spec.entry);
        permissions(&root.0, 0o755);
        assert_eq!(digest.unwrap(), spec.tree_sha256);
    }

    #[test]
    fn cold_copy_publishes_only_the_verified_destination() {
        let (source, spec) = fixture();
        let source_root = File::open(&source.0).unwrap();
        let mount = mount_id(&source_root).unwrap();
        let destination = Scratch::new("hello-http-copy");
        let parent = File::open(&destination.0).unwrap();
        let digest = CString::new(spec.tree_sha256.as_str()).unwrap();
        let local = copy_verified(&parent, &source_root, mount, &digest, &spec).unwrap();
        let entry = source.0.join(&spec.entry);
        fs::set_permissions(&entry, Permissions::from_mode(0o755)).unwrap();
        fs::write(&entry, b"hello-http changed\n").unwrap();
        fs::set_permissions(&entry, Permissions::from_mode(0o555)).unwrap();
        assert_eq!(
            tree_sha256(&local, mount_id(&local).unwrap(), &spec.entry).unwrap(),
            spec.tree_sha256
        );
        let cold = Scratch::new("hello-http-cold-copy");
        let cold_root = File::open(&cold.0).unwrap();
        assert!(copy_verified(&cold_root, &source_root, mount, &digest, &spec).is_err());
        assert_eq!(fs::read_dir(&cold.0).unwrap().count(), 0);
        permissions(&source.0, 0o755);
        permissions(&destination.0, 0o755);
    }

    #[test]
    fn tree_scan_rejects_symlinks_and_cross_mounts() {
        let (root, spec) = fixture();
        let dir = File::open(&root.0).unwrap();
        let mount = mount_id(&dir).unwrap();
        assert!(tree_sha256(&dir, mount.wrapping_add(1), &spec.entry).is_err());
        permissions(&root.0, 0o755);
        symlink("plugin.json", root.0.join("alias")).unwrap();
        assert!(tree_sha256(&dir, mount, &spec.entry).is_err());
    }

    #[test]
    fn digest_requires_nfc_and_keeps_original_utf8_spelling() {
        let root = Scratch::new("hello-http-nfc");
        let canonical = root.0.join("caf\u{e9}");
        fs::write(&canonical, b"hello-http\n").unwrap();
        fs::set_permissions(&canonical, Permissions::from_mode(0o444)).unwrap();
        let dir = File::open(&root.0).unwrap();
        let mount = mount_id(&dir).unwrap();
        assert!(tree_sha256(&dir, mount, "bin/hello-http").is_ok());
        fs::rename(canonical, root.0.join("cafe\u{301}")).unwrap();
        assert!(tree_sha256(&dir, mount, "bin/hello-http").is_err());
    }

    #[test]
    fn virtiofs_mount_needs_all_flags_and_the_pinned_mount_id() {
        let line = b"43 20 0:44 / /mnt/cchplugins ro,nosuid,nodev,noexec - virtiofs cchplugins ro";
        assert!(share_mount(&safe::Mount::parse(line).unwrap(), b"43"));
        assert!(!share_mount(&safe::Mount::parse(line).unwrap(), b"42"));
        let weak = b"43 20 0:44 / /mnt/cchplugins ro,nosuid,nodev - virtiofs cchplugins ro";
        assert!(!share_mount(&safe::Mount::parse(weak).unwrap(), b"43"));
        let foreign = b"43 20 0:44 / /mnt/cchplugins ro,nosuid,nodev,noexec - virtiofs cchshare ro";
        assert!(!share_mount(&safe::Mount::parse(foreign).unwrap(), b"43"));
    }
}
