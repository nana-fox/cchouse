//! Same-path mounts live under two private, daemon-owned tmpfs anchors. Only a
//! hardened mount of a committed cchshare directory can become an OPEN2 root.

use std::{
    collections::{BTreeMap, BTreeSet},
    ffi::{CStr, CString},
    fs, io,
    os::{
        fd::{AsRawFd, FromRawFd, OwnedFd},
        unix::ffi::OsStrExt,
    },
    path::{Path, PathBuf},
    ptr,
};

use serde::Serialize;

use super::{
    share::open_dir,
    state::{directory_stat, open_share},
};
use crate::protocol::{BindSpec, MAX_SHARES, invalid, is_share_name};

const ANCHORS: [&str; 2] = ["/Users", "/Volumes"];
const STAGE: &str = "/run/cch-guestd/stage";
const TMPFS_SOURCE: &CStr = c"cch-guestd-binds";

pub(super) fn available() -> bool {
    // The guest service runs as root. Actual mounts and readbacks must still succeed.
    unsafe { libc::geteuid() == 0 }
}

pub(super) fn validate(binds: &[BindSpec]) -> io::Result<()> {
    if binds.len() > MAX_SHARES {
        return Err(invalid("too many same-path binds"));
    }
    let mut names = BTreeSet::new();
    let mut paths = BTreeSet::new();
    for spec in binds {
        if !is_share_name(&spec.share_name) || !names.insert(&spec.share_name) {
            return Err(invalid("invalid, reserved or duplicate bind share name"));
        }
        let (anchor, components) = split_path(&spec.host_path)?;
        if anchor == "/Users" && components.len() < 2 {
            return Err(invalid("a same-path bind cannot cover a home directory"));
        }
        if !paths.insert(Path::new(&spec.host_path)) {
            return Err(invalid("duplicate same-path target"));
        }
    }
    for path in &paths {
        if path
            .ancestors()
            .skip(1)
            .any(|parent| paths.contains(parent))
        {
            return Err(invalid("same-path targets overlap"));
        }
    }
    Ok(())
}

fn split_path(path: &str) -> io::Result<(&str, Vec<&str>)> {
    for anchor in ANCHORS {
        if let Some(tail) = path
            .strip_prefix(anchor)
            .and_then(|tail| tail.strip_prefix('/'))
        {
            let components: Vec<_> = tail.split('/').collect();
            if path.len() < libc::PATH_MAX as usize
                && components.iter().all(|part| is_share_name(part))
            {
                return Ok((anchor, components));
            }
        }
    }
    Err(invalid("invalid same-path target"))
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
struct Identity {
    device: (u32, u32),
    ino: u64,
    birth: (i64, u32),
    mount: u64,
}

impl Identity {
    fn read(fd: &OwnedFd) -> io::Result<Self> {
        let stat = statx(
            fd.as_raw_fd(),
            c"",
            libc::AT_EMPTY_PATH,
            libc::STATX_BTIME | libc::STATX_INO,
        )?;
        Ok(Self {
            device: (stat.stx_dev_major, stat.stx_dev_minor),
            ino: stat.stx_ino,
            birth: (stat.stx_btime.tv_sec, stat.stx_btime.tv_nsec),
            mount: stat.stx_mnt_id,
        })
    }

    fn same_object(self, other: Self) -> bool {
        self.device == other.device && self.ino == other.ino && self.birth == other.birth
    }
}

#[derive(Clone)]
pub(super) struct VerifiedBind {
    pub(super) host_path: String,
    identity: Identity,
    read_only: bool,
}

impl VerifiedBind {
    pub(super) fn open(&self, guest_ino: u64) -> io::Result<OwnedFd> {
        let fd = open_absolute(Path::new(&self.host_path))?;
        if self.identity.ino != guest_ino || Identity::read(&fd)? != self.identity {
            return Err(invalid("same-path mount identity changed"));
        }
        verify_flags(&fd, self.read_only)?;
        Ok(fd)
    }

    #[cfg(test)]
    pub(super) fn fixture(path: &Path) -> Self {
        Self {
            host_path: path.to_str().unwrap().into(),
            identity: Identity::read(&open_absolute(path).unwrap()).unwrap(),
            read_only: false,
        }
    }
}

struct Source {
    fd: OwnedFd,
    identity: Identity,
}

#[derive(Serialize)]
pub(super) struct BindResult {
    share_name: String,
    host_path: String,
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
}

pub(super) fn reconcile(
    shares_root: &Path,
    shares: &BTreeMap<String, Option<u64>>,
    binds: Vec<BindSpec>,
) -> io::Result<(Vec<BindResult>, BTreeMap<String, VerifiedBind>)> {
    let mut table = mountinfo()?;
    let desired: BTreeMap<_, _> = binds
        .iter()
        .map(|spec| (Path::new(&spec.host_path), spec))
        .collect();
    let sources: BTreeMap<_, _> = binds
        .iter()
        .map(|spec| {
            let name = &spec.share_name;
            let source = shares
                .get(name)
                .copied()
                .flatten()
                .ok_or_else(|| invalid("share is not committed"))
                .and_then(|ino| {
                    let fd = open_share(shares_root, name, Some(ino))?;
                    let identity = Identity::read(&fd)?;
                    if !table.iter().any(|entry| {
                        entry.id == identity.mount
                            && entry.cchshare()
                            && entry.target == shares_root
                            && entry.root == b"/"
                    }) {
                        return Err(invalid("share is outside the cchshare mount"));
                    }
                    Ok(Source { fd, identity })
                });
            (name.as_str(), source)
        })
        .collect();

    if !binds.is_empty() {
        for path in ANCHORS {
            ensure_tmpfs(Path::new(path), 0o755, c"size=4m,mode=0755,uid=0,gid=0")?;
        }
        table = mountinfo()?;
    }

    let mut existing: Vec<_> = table
        .iter()
        .filter(|entry| entry.managed())
        .cloned()
        .collect();
    // Descendants must be detached before a parent can be removed or republished.
    existing.sort_by_key(|entry| std::cmp::Reverse(entry.target.as_os_str().len()));
    let mut active = BTreeMap::new();
    let mut failed = BTreeMap::new();
    for entry in existing {
        let spec = desired.get(entry.target.as_path()).copied();
        let action = (|| {
            let target = Target::open(&entry.target, false)?;
            let visible = target.mount_id();
            if !entry.reachable(&table, target.mount, &visible) {
                return Err(invalid("managed bind is obscured by another mount"));
            }
            if let Some(spec) = spec
                && let Ok(source) = &sources[spec.share_name.as_str()]
                && let Ok(bind) = verified(&target, &entry, spec, source)
            {
                active.insert(spec.share_name.clone(), bind);
                return Ok(());
            }
            detach(&target.proc_path())?;
            remove_dirs(&entry.target);
            table.retain(|item| item.id != entry.id);
            Ok(())
        })();
        if let Err(error) = action {
            if let Some(spec) = spec {
                // Multiple entries at one path are never admitted if any could not be removed.
                active.remove(&spec.share_name);
                failed.insert(spec.share_name.as_str(), error);
            } else {
                return Err(error);
            }
        }
    }

    let mut results = Vec::with_capacity(binds.len());
    for spec in &binds {
        let name = spec.share_name.as_str();
        let result = if let Some(error) = failed.get(name) {
            Err(error.to_string())
        } else if active.contains_key(name) {
            Ok(())
        } else {
            let installed = match &sources[name] {
                Ok(source) => install(spec, source),
                Err(error) => Err(io::Error::other(error.to_string())),
            };
            installed
                .map(|bind| {
                    active.insert(spec.share_name.clone(), bind);
                })
                .map_err(|error| error.to_string())
        };
        results.push(BindResult {
            share_name: spec.share_name.clone(),
            host_path: spec.host_path.clone(),
            ok: result.is_ok(),
            error: result.err(),
        });
    }
    Ok((results, active))
}

fn install(spec: &BindSpec, source: &Source) -> io::Result<VerifiedBind> {
    let path = Path::new(&spec.host_path);
    let result = (|| {
        let target = Target::open(path, true)?;
        target.empty_dir()?;
        publish_verified(
            || match publish_detached(source, &target, spec.read_only) {
                Err(error) if error.raw_os_error() == Some(libc::ENOSYS) => {
                    publish_staged(source, &target, spec.read_only)
                }
                result => result,
            },
            || {
                let id = target.mount_id()?;
                let entry = mountinfo()?
                    .into_iter()
                    .find(|entry| entry.id == id && entry.target == path)
                    .ok_or_else(|| invalid("published bind is missing from mountinfo"))?;
                verified(&target, &entry, spec, source)
            },
            || detach(&target.proc_path()),
        )
    })();
    if result.is_err() {
        remove_dirs(path);
    }
    result
}

fn publish_verified<T>(
    publish: impl FnOnce() -> io::Result<()>,
    verify: impl FnOnce() -> io::Result<T>,
    rollback: impl FnOnce() -> io::Result<()>,
) -> io::Result<T> {
    publish()?;
    verify().or_else(|error| {
        rollback().map_err(|_| io::Error::other("could not roll back published same-path bind"))?;
        Err(error)
    })
}

fn verified(
    target: &Target,
    entry: &MountInfo,
    spec: &BindSpec,
    source: &Source,
) -> io::Result<VerifiedBind> {
    let dir = target.open_leaf()?;
    let identity = Identity::read(&dir)?;
    if Identity::read(&source.fd)? != source.identity
        || !entry.matches(
            &spec.share_name,
            spec.read_only,
            source.identity,
            identity,
            target.mount,
        )
    {
        return Err(invalid(
            "same-path mount attributes or identity are unverified",
        ));
    }
    Ok(VerifiedBind {
        host_path: spec.host_path.clone(),
        identity,
        read_only: spec.read_only,
    })
}

struct Target {
    parent: OwnedFd,
    leaf: CString,
    mount: u64,
}

impl Target {
    fn open(path: &Path, create: bool) -> io::Result<Self> {
        let (anchor, mut components) =
            split_path(path.to_str().ok_or_else(|| invalid("invalid mount path"))?)?;
        let leaf = CString::new(components.pop().expect("target has a leaf"))?;
        let mut parent = open_absolute(Path::new(anchor))?;
        let mount = verify_tmpfs(Path::new(anchor), &parent, 0o755)?;
        for part in components {
            let part = CString::new(part)?;
            let dir = if create {
                owned_dir(&parent, &part, 0o755)?
            } else {
                open_dir(parent.as_raw_fd(), &part)?
            };
            verify_dir(&dir, None)?;
            if fd_mount_id(&dir)? != mount {
                return Err(invalid("same-path parent crosses another mount"));
            }
            parent = dir;
        }
        Ok(Self {
            parent,
            leaf,
            mount,
        })
    }

    fn proc_path(&self) -> CString {
        proc_child(&self.parent, &self.leaf)
    }

    fn mount_id(&self) -> io::Result<u64> {
        self.leaf_stat().map(|stat| stat.stx_mnt_id)
    }

    fn leaf_stat(&self) -> io::Result<libc::statx> {
        statx(self.parent.as_raw_fd(), &self.leaf, 0, libc::STATX_TYPE)
    }

    fn open_leaf(&self) -> io::Result<OwnedFd> {
        open_dir(self.parent.as_raw_fd(), &self.leaf)
    }

    fn empty_dir(&self) -> io::Result<()> {
        let dir = owned_dir(&self.parent, &self.leaf, 0o755)?;
        verify_dir(&dir, None)?;
        if fd_mount_id(&dir)? != self.mount || !is_empty(&dir)? {
            return Err(invalid(
                "same-path target is not an empty managed directory",
            ));
        }
        Ok(())
    }
}

fn open_absolute(path: &Path) -> io::Result<OwnedFd> {
    let mut dir = open_dir(libc::AT_FDCWD, c"/")?;
    for part in path
        .strip_prefix("/")
        .map_err(io::Error::other)?
        .components()
    {
        let std::path::Component::Normal(part) = part else {
            return Err(invalid("invalid absolute directory"));
        };
        dir = open_dir(dir.as_raw_fd(), &CString::new(part.as_bytes())?)?;
    }
    Ok(dir)
}

fn owned_dir(parent: &OwnedFd, name: &CStr, mode: libc::mode_t) -> io::Result<OwnedFd> {
    // SAFETY: name is a single component relative to an open directory.
    let created = unsafe { libc::mkdirat(parent.as_raw_fd(), name.as_ptr(), mode) } == 0;
    if !created {
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::AlreadyExists {
            return Err(error);
        }
    }
    let dir = open_dir(parent.as_raw_fd(), name)?;
    verify_dir(&dir, None)?;
    if created {
        // SAFETY: dir pins the newly created root-owned directory.
        syscall_result(unsafe { libc::fchown(dir.as_raw_fd(), 0, 0) }.into())?;
        syscall_result(unsafe { libc::fchmod(dir.as_raw_fd(), mode) }.into())?;
    }
    Ok(dir)
}

fn verify_dir(dir: &OwnedFd, mode: Option<libc::mode_t>) -> io::Result<()> {
    let stat = directory_stat(dir)?;
    if stat.st_mode & libc::S_IFMT != libc::S_IFDIR
        || stat.st_uid != 0
        || stat.st_mode & 0o022 != 0
        || mode.is_some_and(|mode| stat.st_gid != 0 || stat.st_mode & 0o7777 != mode)
    {
        return Err(invalid("unsafe same-path directory"));
    }
    Ok(())
}

fn is_empty(dir: &OwnedFd) -> io::Result<bool> {
    Ok(fs::read_dir(format!("/proc/self/fd/{}", dir.as_raw_fd()))?
        .next()
        .is_none())
}

fn remove_dirs(path: &Path) {
    for path in path.ancestors() {
        let Ok(target) = Target::open(path, false) else {
            break;
        };
        if target.mount_id().ok() != Some(target.mount) {
            break;
        }
        // SAFETY: parent is still inside the private anchor. unlinkat only removes an empty dir.
        if unsafe {
            libc::unlinkat(
                target.parent.as_raw_fd(),
                target.leaf.as_ptr(),
                libc::AT_REMOVEDIR,
            )
        } != 0
        {
            break;
        }
    }
}

fn ensure_tmpfs(path: &Path, mode: libc::mode_t, data: &CStr) -> io::Result<OwnedFd> {
    let parent = open_absolute(path.parent().expect("absolute path has a parent"))?;
    verify_dir(&parent, None)?;
    let leaf = CString::new(path.file_name().expect("fixed path has a leaf").as_bytes())?;
    let dir = owned_dir(&parent, &leaf, mode)?;
    if fd_mount_id(&dir)? != fd_mount_id(&parent)? {
        verify_tmpfs(path, &dir, mode)?;
        return Ok(dir);
    }
    verify_dir(&dir, Some(mode))?;
    if !is_empty(&dir)? {
        return Err(invalid("same-path anchor would hide existing files"));
    }
    let target = proc_child(&parent, &leaf);
    mount(
        Some(TMPFS_SOURCE),
        &target,
        Some(c"tmpfs"),
        libc::MS_NOSUID | libc::MS_NODEV | libc::MS_NOEXEC,
        Some(data),
    )?;
    let private = (|| {
        mount(None, &target, None, libc::MS_PRIVATE, None)?;
        let mounted = open_dir(parent.as_raw_fd(), &leaf)?;
        verify_tmpfs(path, &mounted, mode)?;
        Ok(mounted)
    })();
    if private.is_err() {
        detach(&target)?;
    }
    private
}

fn verify_tmpfs(path: &Path, dir: &OwnedFd, mode: libc::mode_t) -> io::Result<u64> {
    verify_dir(dir, Some(mode))?;
    let id = fd_mount_id(dir)?;
    if !mountinfo()?.iter().any(|entry| {
        entry.id == id
            && entry.target == path
            && entry.root == b"/"
            && entry.fstype == b"tmpfs"
            && entry.source == TMPFS_SOURCE.to_bytes()
            && entry.private
            && ["nosuid", "nodev", "noexec"]
                .iter()
                .all(|opt| entry.has(opt))
    }) {
        return Err(invalid("same-path anchor is not a private managed mount"));
    }
    Ok(id)
}

// UAPI flags from linux/mount.h, also usable on the legacy path when libc has no wrappers.
const OPEN_TREE_CLONE: libc::c_uint = 1;
const MOVE_MOUNT_F_EMPTY_PATH: libc::c_uint = 4;
const MOUNT_ATTR_RDONLY: u64 = 1;
const MOUNT_ATTR_NOSUID: u64 = 2;
const MOUNT_ATTR_NODEV: u64 = 4;

#[repr(C)]
struct MountAttr {
    set: u64,
    clear: u64,
    propagation: u64,
    userns_fd: u64,
}

fn publish_detached(source: &Source, target: &Target, read_only: bool) -> io::Result<()> {
    // SAFETY: source.fd is live and the empty C string selects that fd.
    let fd = syscall_result(unsafe {
        libc::syscall(
            libc::SYS_open_tree,
            source.fd.as_raw_fd(),
            c"".as_ptr(),
            libc::AT_EMPTY_PATH
                | libc::AT_NO_AUTOMOUNT
                | libc::AT_SYMLINK_NOFOLLOW
                | libc::O_CLOEXEC
                | OPEN_TREE_CLONE as libc::c_int,
        )
    })?;
    // SAFETY: a successful open_tree returned a new descriptor.
    let tree = unsafe { OwnedFd::from_raw_fd(fd as libc::c_int) };
    let attrs = MountAttr {
        set: MOUNT_ATTR_NOSUID | MOUNT_ATTR_NODEV | if read_only { MOUNT_ATTR_RDONLY } else { 0 },
        clear: 0,
        propagation: libc::MS_PRIVATE,
        userns_fd: 0,
    };
    // SAFETY: MountAttr mirrors the fixed-width Linux UAPI structure and all arguments live.
    syscall_result(unsafe {
        libc::syscall(
            libc::SYS_mount_setattr,
            tree.as_raw_fd(),
            c"".as_ptr(),
            libc::AT_EMPTY_PATH,
            &attrs,
            std::mem::size_of::<MountAttr>(),
        )
    })?;
    verify_flags(&tree, read_only)?;
    // SAFETY: attach only this hardened tree to the leaf beneath the open private parent.
    syscall_result(unsafe {
        libc::syscall(
            libc::SYS_move_mount,
            tree.as_raw_fd(),
            c"".as_ptr(),
            target.parent.as_raw_fd(),
            target.leaf.as_ptr(),
            MOVE_MOUNT_F_EMPTY_PATH,
        )
    })?;
    Ok(())
}

fn publish_staged(source: &Source, target: &Target, read_only: bool) -> io::Result<()> {
    let stage = ensure_tmpfs(Path::new(STAGE), 0o700, c"size=4m,mode=0700,uid=0,gid=0")?;
    let leaf = c"bind";
    let staging = proc_child(&stage, leaf);
    let staging_path = Path::new(STAGE).join("bind");
    let table = mountinfo()?;
    let mut previous = table.iter().filter(|entry| entry.target == staging_path);
    if let Some(entry) = previous.next() {
        let visible = statx(stage.as_raw_fd(), leaf, 0, 0).map(|stat| stat.stx_mnt_id);
        if previous.next().is_some() || !entry.reachable(&table, fd_mount_id(&stage)?, &visible) {
            return Err(invalid("staging slot is obscured by another mount"));
        }
        // A restart can leave a bind in our fixed, private scratch slot.
        detach(&staging)?;
    }
    drop(owned_dir(&stage, leaf, 0o700)?);
    let result = (|| {
        mount(
            Some(&proc_fd(&source.fd)),
            &staging,
            None,
            libc::MS_BIND,
            None,
        )?;
        let hardened = (|| {
            mount(
                None,
                &staging,
                None,
                libc::MS_REMOUNT
                    | libc::MS_BIND
                    | libc::MS_NOSUID
                    | libc::MS_NODEV
                    | if read_only { libc::MS_RDONLY } else { 0 },
                None,
            )?;
            mount(None, &staging, None, libc::MS_PRIVATE, None)?;
            let dir = open_dir(stage.as_raw_fd(), leaf)?;
            verify_flags(&dir, read_only)?;
            let id = fd_mount_id(&dir)?;
            if !mountinfo()?
                .iter()
                .any(|entry| entry.id == id && entry.private)
            {
                return Err(invalid("staged bind is not private"));
            }
            mount(
                Some(&staging),
                &target.proc_path(),
                None,
                libc::MS_MOVE,
                None,
            )
        })();
        if hardened.is_err() {
            detach(&staging)?;
        }
        hardened
    })();
    // SAFETY: remove the fixed empty leaf left after a move or a failed attempt.
    unsafe { libc::unlinkat(stage.as_raw_fd(), leaf.as_ptr(), libc::AT_REMOVEDIR) };
    result
}

fn verify_flags(fd: &OwnedFd, read_only: bool) -> io::Result<()> {
    let mut stat: libc::statvfs = unsafe { std::mem::zeroed() };
    // SAFETY: stat is writable and fd is live even before the mount is attached.
    syscall_result(unsafe { libc::fstatvfs(fd.as_raw_fd(), &mut stat) }.into())?;
    let required = libc::ST_NOSUID | libc::ST_NODEV;
    if stat.f_flag & required != required || (stat.f_flag & libc::ST_RDONLY != 0) != read_only {
        return Err(invalid("mount did not retain the required hardening flags"));
    }
    Ok(())
}

fn proc_fd(fd: &OwnedFd) -> CString {
    CString::new(format!("/proc/self/fd/{}", fd.as_raw_fd())).unwrap()
}

fn proc_child(fd: &OwnedFd, leaf: &CStr) -> CString {
    let mut path = proc_fd(fd).into_bytes();
    path.push(b'/');
    path.extend(leaf.to_bytes());
    CString::new(path).expect("fd path and component contain no NUL")
}

fn syscall_result(rc: libc::c_long) -> io::Result<libc::c_long> {
    if rc < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(rc)
    }
}

fn mount(
    source: Option<&CStr>,
    target: &CStr,
    kind: Option<&CStr>,
    flags: libc::c_ulong,
    data: Option<&CStr>,
) -> io::Result<()> {
    let arg = |value: Option<&CStr>| value.map_or(ptr::null(), CStr::as_ptr);
    // SAFETY: all non-null arguments are live C strings.
    syscall_result(
        unsafe {
            libc::mount(
                arg(source),
                target.as_ptr(),
                arg(kind),
                flags,
                arg(data).cast(),
            )
        }
        .into(),
    )
    .map(drop)
}

fn detach(target: &CStr) -> io::Result<()> {
    // SAFETY: target is a live C string inside the verified private anchor.
    syscall_result(unsafe { libc::umount2(target.as_ptr(), libc::MNT_DETACH) }.into()).map(drop)
}

fn statx(
    dir: libc::c_int,
    path: &CStr,
    flags: libc::c_int,
    fields: libc::c_uint,
) -> io::Result<libc::statx> {
    let fields = fields | libc::STATX_MNT_ID;
    let mut stat: libc::statx = unsafe { std::mem::zeroed() };
    // SAFETY: path is a C string and stat is a writable kernel output structure.
    syscall_result(
        unsafe {
            libc::statx(
                dir,
                path.as_ptr(),
                flags | libc::AT_SYMLINK_NOFOLLOW | libc::AT_NO_AUTOMOUNT,
                fields | libc::STATX_BASIC_STATS,
                &mut stat,
            )
        }
        .into(),
    )?;
    if stat.stx_mask & fields != fields {
        return Err(invalid("same-path mount identity is unavailable"));
    }
    Ok(stat)
}

fn fd_mount_id(dir: &OwnedFd) -> io::Result<u64> {
    statx(dir.as_raw_fd(), c"", libc::AT_EMPTY_PATH, 0).map(|stat| stat.stx_mnt_id)
}

#[derive(Clone, Debug)]
struct MountInfo {
    id: u64,
    parent: u64,
    root: Vec<u8>,
    target: PathBuf,
    options: Vec<u8>,
    private: bool,
    fstype: Vec<u8>,
    source: Vec<u8>,
}

impl MountInfo {
    fn parse(line: &[u8]) -> io::Result<Self> {
        let bad = || invalid("invalid mountinfo record");
        let mut fields = line.split(|&byte| byte == b' ');
        let number = |value: &[u8]| {
            std::str::from_utf8(value)
                .ok()
                .and_then(|s| s.parse().ok())
                .ok_or_else(bad)
        };
        let id = number(fields.next().ok_or_else(bad)?)?;
        let parent = number(fields.next().ok_or_else(bad)?)?;
        fields.next().ok_or_else(bad)?; // major:minor
        let root = unescape(fields.next().ok_or_else(bad)?)?;
        let target = PathBuf::from(std::ffi::OsStr::from_bytes(&unescape(
            fields.next().ok_or_else(bad)?,
        )?));
        let options = fields.next().ok_or_else(bad)?.to_vec();
        let mut private = true;
        loop {
            match fields.next().ok_or_else(bad)? {
                b"-" => break,
                field => {
                    private &= !(field == b"unbindable"
                        || field.starts_with(b"shared:")
                        || field.starts_with(b"master:")
                        || field.starts_with(b"propagate_from:"))
                }
            }
        }
        let fstype = fields.next().ok_or_else(bad)?.to_vec();
        let source = unescape(fields.next().ok_or_else(bad)?)?;
        Ok(Self {
            id,
            parent,
            root,
            target,
            options,
            private,
            fstype,
            source,
        })
    }

    fn has(&self, option: &str) -> bool {
        self.options
            .split(|&b| b == b',')
            .any(|value| value == option.as_bytes())
    }

    fn cchshare(&self) -> bool {
        self.fstype == b"virtiofs" && self.source == b"cchshare"
    }

    fn managed(&self) -> bool {
        self.cchshare()
            && ANCHORS
                .iter()
                .any(|path| self.target.starts_with(path) && self.target != Path::new(path))
    }

    fn deleted(&self) -> bool {
        self.root.ends_with(b"//deleted")
    }

    fn reachable(&self, table: &[Self], parent: u64, visible: &io::Result<u64>) -> bool {
        if self.parent != parent {
            return false;
        }
        match visible {
            Ok(id) => *id == self.id,
            // A deleted FUSE node can fail statx before umount gets to the mountpoint.
            // Only try the path if the verified parent leads to a single mount there.
            Err(error) => {
                self.deleted()
                    && error.kind() == io::ErrorKind::NotFound
                    && table.iter().filter(|m| m.target == self.target).count() == 1
            }
        }
    }

    fn matches(
        &self,
        name: &str,
        ro: bool,
        source: Identity,
        target: Identity,
        parent: u64,
    ) -> bool {
        self.cchshare()
            && self.id == target.mount
            && self.parent == parent
            && self.root.strip_prefix(b"/") == Some(name.as_bytes())
            && self.private
            && self.has("nosuid")
            && self.has("nodev")
            && self.has(if ro { "ro" } else { "rw" })
            && !self.has(if ro { "rw" } else { "ro" })
            && source.same_object(target)
    }
}

fn unescape(field: &[u8]) -> io::Result<Vec<u8>> {
    let mut decoded = Vec::with_capacity(field.len());
    let mut remaining = field;
    while let Some((&byte, rest)) = remaining.split_first() {
        if byte == b'\\' {
            let escaped = rest
                .get(..3)
                .ok_or_else(|| invalid("invalid mountinfo escape"))?;
            decoded.push(match escaped {
                b"040" => b' ',
                b"011" => b'\t',
                b"012" => b'\n',
                b"134" => b'\\',
                _ => return Err(invalid("invalid mountinfo escape")),
            });
            remaining = &rest[3..];
        } else {
            decoded.push(byte);
            remaining = rest;
        }
    }
    Ok(decoded)
}

fn mountinfo() -> io::Result<Vec<MountInfo>> {
    fs::read("/proc/self/mountinfo")?
        .split(|&b| b == b'\n')
        .filter(|line| !line.is_empty())
        .map(MountInfo::parse)
        .collect()
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;

    use super::*;

    fn spec(name: &str, path: &str) -> BindSpec {
        BindSpec {
            share_name: name.into(),
            host_path: path.into(),
            read_only: true,
        }
    }

    #[test]
    fn validates_normalized_paths_and_disjoint_targets() {
        for path in [
            "/",
            "/Users",
            "/Users/example",
            "/Volumes",
            "/etc/passwd",
            "/home/example/repo",
            "/Users/example/../repo",
            "/Users/example/./repo",
            "/Users//example/repo",
            "/Users/example/repo/",
            "/Users/example/re\0po",
            "Users/example/repo",
            "/Users/example/__cchouse_transfer__",
            "/Volumes/__cchouse_transfer__/repo",
            "/Volumes/Data/repo/__cchouse_transfer__",
        ] {
            assert!(validate(&[spec("repo", path)]).is_err(), "{path:?}");
        }
        assert!(validate(&[spec("repo", &format!("/Users/example/{}", "é".repeat(128)))]).is_err());
        assert!(
            validate(&[spec(
                "repo",
                &format!(
                    "/Users/example{}",
                    format!("/{}", "x".repeat(255)).repeat(16)
                )
            )])
            .is_err()
        );
        assert!(validate(&[spec("__cchouse_transfer__", "/Users/example/repo")]).is_err());
        assert!(
            validate(&[
                spec("repo", "/Users/example/repo"),
                spec("repo", "/Users/example/wt-a")
            ])
            .is_err()
        );
        assert!(
            validate(&[
                spec("repo", "/Users/example/repo"),
                spec("wt", "/Users/example/repo")
            ])
            .is_err()
        );
        assert!(
            validate(&[
                spec("repo", "/Users/example/repo"),
                spec("wt", "/Users/example/repo/sub")
            ])
            .is_err()
        );
        assert!(
            validate(&[
                spec("volume", "/Volumes/Data"),
                spec("proj", "/Volumes/Data/proj")
            ])
            .is_err()
        );
        assert!(
            validate(&[
                spec("repo", "/Users/example/repo"),
                spec("wt", "/Users/example/wt-a"),
                spec("repo2", "/Users/example/repo2"),
                spec("vol", "/Volumes/Data/proj"),
                spec("other", "/Volumes/Other"),
            ])
            .is_ok()
        );
        assert!(validate(&[]).is_ok());
        let many = (0..=MAX_SHARES)
            .map(|i| spec(&format!("p{i}"), &format!("/Volumes/p{i}")))
            .collect::<Vec<_>>();
        assert!(validate(&many).is_err());
    }

    #[test]
    fn mountinfo_only_reuses_the_visible_hardened_mount_of_the_same_object() {
        let entry = |root, opts, propagation| {
            MountInfo::parse(format!("43 10 0:42 {root} /Users/example/my\\040repo {opts} {propagation}- virtiofs cchshare rw").as_bytes()).unwrap()
        };
        let source = Identity {
            device: (0, 42),
            ino: 11,
            birth: (123, 12),
            mount: 42,
        };
        let target = Identity {
            mount: 43,
            ..source
        };
        let good = entry("/projA", "ro,nosuid,nodev", "");
        assert_eq!(good.target, Path::new("/Users/example/my repo"));
        assert!(good.managed());
        assert!(good.matches("projA", true, source, target, 10));
        assert!(!good.matches("projA", false, source, target, 10));
        assert!(!good.matches(
            "projA",
            true,
            source,
            Identity {
                mount: 44,
                ..target
            },
            10
        ));
        assert!(!good.matches("projA", true, source, Identity { ino: 17, ..target }, 10));
        assert!(!good.matches(
            "projA",
            true,
            source,
            Identity {
                birth: (123, 13),
                ..target
            },
            10
        ));
        assert!(!good.matches(
            "projA",
            true,
            source,
            Identity {
                device: (0, 51),
                ..target
            },
            10
        ));
        for (root, opts, propagation) in [
            ("/projA//deleted", "ro,nosuid,nodev", ""),
            ("/projA", "ro,nosuid", ""),
            ("/projA", "ro,nodev", ""),
            ("/projA", "rw,nosuid,nodev", ""),
            ("/projA", "ro,nosuid,nodev", "shared:4 "),
            ("/projA", "ro,nosuid,nodev", "master:2 "),
            ("/other", "ro,nosuid,nodev", ""),
        ] {
            let stale = entry(root, opts, propagation);
            assert!(stale.reachable(std::slice::from_ref(&stale), 10, &Ok(43)));
            assert!(!stale.matches("projA", true, source, target, 10));
        }
        let deleted = entry("/projA//deleted", "ro,nosuid,nodev", "");
        assert!(deleted.deleted());
        let missing = Err(io::Error::from_raw_os_error(libc::ENOENT));
        assert!(deleted.reachable(std::slice::from_ref(&deleted), 10, &missing));
        assert!(!deleted.reachable(&[deleted.clone(), good], 10, &missing));
        assert!(!deleted.reachable(std::slice::from_ref(&deleted), 10, &Ok(44)));
        assert!(!deleted.reachable(std::slice::from_ref(&deleted), 13, &missing));
    }

    #[test]
    fn publication_failure_never_commits_and_failed_readback_rolls_back() {
        let exposed = Cell::new(false);
        for fail_before in 0..4 {
            let result: io::Result<()> = publish_verified(
                || {
                    for step in 0..4 {
                        assert!(!exposed.get());
                        if step == fail_before {
                            return Err(io::Error::other("injected mounting failure"));
                        }
                    }
                    exposed.set(true);
                    Ok(())
                },
                || panic!("pre-publication failure reached verification"),
                || panic!("pre-publication failure reached target rollback"),
            );
            assert!(result.is_err());
            assert!(!exposed.get());
        }
        let result = publish_verified(
            || {
                exposed.set(true);
                Ok(())
            },
            || {
                assert!(exposed.get());
                Err::<(), _>(io::Error::other("injected readback failure"))
            },
            || {
                assert!(exposed.replace(false));
                Ok(())
            },
        );
        assert!(result.is_err());
        assert!(!exposed.get());
    }

    #[test]
    #[ignore = "requires a disposable Linux mount namespace with CAP_SYS_ADMIN"]
    fn real_kernel_publishes_and_rolls_back_both_mount_apis() {
        use crate::linux::state::tests::Scratch;
        let scratch = Scratch::new("mount-source");
        fs::write(scratch.0.join("marker"), b"same object").unwrap();
        let fd = open_absolute(&scratch.0).unwrap();
        let source = Source {
            identity: Identity::read(&fd).unwrap(),
            fd,
        };
        fs::create_dir_all("/run/cch-guestd").unwrap();
        let anchor = Path::new("/Users");
        drop(ensure_tmpfs(anchor, 0o755, c"size=4m,mode=0755,uid=0,gid=0").unwrap());
        let path = Path::new("/Users/example/repo");
        let target = Target::open(path, true).unwrap();
        for publish in [publish_detached, publish_staged] {
            for ro in [true, false] {
                target.empty_dir().unwrap();
                let result = publish_verified(
                    || publish(&source, &target, ro),
                    || {
                        let dir = target.open_leaf()?;
                        let identity = Identity::read(&dir)?;
                        assert!(identity.same_object(source.identity));
                        assert_ne!(identity.mount, source.identity.mount);
                        verify_flags(&dir, ro)?;
                        let table = mountinfo()?;
                        let entry = table
                            .iter()
                            .find(|entry| entry.id == identity.mount)
                            .unwrap();
                        assert!(entry.private);
                        assert_eq!(entry.target, path);
                        assert_eq!(entry.parent, target.mount);
                        assert_eq!(fs::read(path.join("marker"))?, b"same object");
                        if ro {
                            assert_eq!(
                                fs::write(path.join("cannot-write"), b"")
                                    .unwrap_err()
                                    .raw_os_error(),
                                Some(libc::EROFS)
                            );
                        }
                        Err::<(), _>(io::Error::other("injected verification failure"))
                    },
                    || detach(&target.proc_path()),
                );
                assert_eq!(
                    result.unwrap_err().to_string(),
                    "injected verification failure"
                );
                assert!(is_empty(&target.open_leaf().unwrap()).unwrap());
            }
        }
        remove_dirs(path);
        detach(c"/Users").unwrap();
        detach(c"/run/cch-guestd/stage").unwrap();
    }
}
