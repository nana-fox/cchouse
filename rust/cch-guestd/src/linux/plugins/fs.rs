use std::{
    ffi::{CStr, CString},
    fs::File,
    io,
    os::{
        fd::{AsRawFd, FromRawFd, OwnedFd, RawFd},
        unix::{
            ffi::OsStrExt,
            fs::{MetadataExt, PermissionsExt},
        },
    },
    path::{Component, Path, PathBuf},
    time::{Duration, Instant},
};

use super::super::share::mount_id;
use super::super::share::open_dir;

pub(in crate::linux) fn invalid() -> io::Error {
    io::Error::other("unverified plugin filesystem")
}

pub(in crate::linux) fn checked(value: libc::c_int) -> io::Result<()> {
    if value < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}

pub(in crate::linux) fn owned(fd: RawFd) -> io::Result<OwnedFd> {
    checked(fd)?;
    // SAFETY: the caller passes the return value of an fd-creating syscall.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

pub(in crate::linux) fn path(dir: &impl AsRawFd) -> PathBuf {
    PathBuf::from(format!("/proc/self/fd/{}", dir.as_raw_fd()))
}

pub(in crate::linux) fn open_absolute(path: &Path) -> io::Result<File> {
    if !path.is_absolute() {
        return Err(invalid());
    }
    let mut dir = open_dir(libc::AT_FDCWD, c"/")?;
    for component in path.components().skip(1) {
        let Component::Normal(name) = component else {
            return Err(invalid());
        };
        dir = open_dir(dir.as_raw_fd(), &CString::new(name.as_bytes())?)?;
    }
    Ok(dir.into())
}

pub(in crate::linux) fn directory(dir: &File, uid: u32, gid: u32, mode: u32) -> io::Result<()> {
    let meta = dir.metadata()?;
    if !meta.is_dir() || meta.uid() != uid || meta.gid() != gid || meta.mode() & 0o7777 != mode {
        return Err(invalid());
    }
    Ok(())
}

/// Existing directories are checked without modifying them. Only a just-created
/// directory may have its ownership or permissions set.
pub(in crate::linux) fn ensure_dir(
    parent: &File,
    name: &CStr,
    uid: u32,
    gid: u32,
    mode: u32,
    exclusive: bool,
) -> io::Result<File> {
    let parent = parent.as_raw_fd();
    // SAFETY: parent is an open directory and name is one NUL-terminated component.
    let created = match checked(unsafe { libc::mkdirat(parent, name.as_ptr(), 0o700) }) {
        Ok(()) => true,
        Err(error) if !exclusive && error.kind() == io::ErrorKind::AlreadyExists => false,
        Err(error) => return Err(error),
    };
    let result = (|| {
        let dir = File::from(open_dir(parent, name)?);
        if created {
            checked(unsafe { libc::fchown(dir.as_raw_fd(), uid, gid) })?;
            dir.set_permissions(std::fs::Permissions::from_mode(mode))?;
        }
        directory(&dir, uid, gid, mode)?;
        Ok(dir)
    })();
    if created && result.is_err() {
        unsafe { libc::unlinkat(parent, name.as_ptr(), libc::AT_REMOVEDIR) };
    }
    result
}

pub(in crate::linux) fn root_owned_path(path: &Path) -> io::Result<File> {
    let mut dir = open_absolute(Path::new("/"))?;
    for component in path.components().skip(1) {
        let Component::Normal(component) = component else {
            return Err(invalid());
        };
        dir = open_dir(dir.as_raw_fd(), &CString::new(component.as_bytes())?)?.into();
        let stat = dir.metadata()?;
        if stat.uid() != 0 || stat.gid() != 0 || stat.mode() & 0o022 != 0 {
            return Err(invalid());
        }
    }
    Ok(dir)
}

pub(in crate::linux) fn open_node(parent: &File, name: &CStr) -> io::Result<File> {
    // O_PATH inspects a device, symlink or FIFO without opening it for I/O.
    let fd = unsafe {
        libc::openat(
            parent.as_raw_fd(),
            name.as_ptr(),
            libc::O_PATH | libc::O_NOFOLLOW | libc::O_CLOEXEC,
        )
    };
    Ok(owned(fd)?.into())
}

pub(in crate::linux) fn remove_tree(parent: &File, name: &CStr, mount: u64) -> io::Result<()> {
    let node = match open_node(parent, name) {
        Ok(node) => node,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(error),
    };
    remove_open_tree(
        parent,
        name,
        node,
        mount,
        Instant::now() + Duration::from_secs(30),
    )
}

/// Traverses a tree whose writers have stopped. Use a stack of relative names
/// and reopen ".." from the pinned directory when ascending, so an arbitrary
/// depth costs neither call stack nor one open descriptor per level.
pub(in crate::linux) fn remove_open_tree(
    parent: &File,
    name: &CStr,
    mut node: File,
    mount: u64,
    deadline: Instant,
) -> io::Result<()> {
    same_mount(&node, mount)?;
    if !node.metadata()?.is_dir() {
        return unlink(parent, name, 0);
    }

    let mut names = vec![name.to_owned()];
    'walk: loop {
        before_deadline(deadline)?;
        let stat = node.metadata()?;
        if stat.uid() == unsafe { libc::geteuid() } && stat.mode() & 0o200 == 0 {
            // Staging trees can already have their published 0555 mode when
            // verification fails. Make the pinned directory removable by its owner.
            File::open(path(&node))?.set_permissions(std::fs::Permissions::from_mode(
                (stat.mode() & 0o7777) | 0o200,
            ))?;
        }
        for item in std::fs::read_dir(path(&node))? {
            before_deadline(deadline)?;
            let name = CString::new(item?.file_name().as_bytes())?;
            let child = open_node(&node, &name)?;
            same_mount(&child, mount)?;
            if child.metadata()?.is_dir() {
                names.push(name);
                node = child;
                continue 'walk;
            }
            unlink(&node, &name, 0)?;
        }
        before_deadline(deadline)?;
        let name = names.pop().expect("open directory has a name");
        if names.is_empty() {
            return unlink(parent, &name, libc::AT_REMOVEDIR);
        }
        let parent = open_node(&node, c"..")?;
        same_mount(&parent, mount)?;
        unlink(&parent, &name, libc::AT_REMOVEDIR)?;
        node = parent;
    }
}

fn before_deadline(deadline: Instant) -> io::Result<()> {
    if Instant::now() >= deadline {
        return Err(io::ErrorKind::TimedOut.into());
    }
    Ok(())
}

fn same_mount(node: &File, mount: u64) -> io::Result<()> {
    if mount_id(node)? != mount {
        return Err(invalid());
    }
    Ok(())
}

fn unlink(parent: &File, name: &CStr, flags: libc::c_int) -> io::Result<()> {
    checked(unsafe { libc::unlinkat(parent.as_raw_fd(), name.as_ptr(), flags) })
}

pub(in crate::linux) struct Mount<'a> {
    pub id: &'a [u8],
    pub root: &'a [u8],
    pub target: &'a [u8],
    pub flags: &'a [u8],
    pub fs: &'a [u8],
    pub source: &'a [u8],
    pub super_options: &'a [u8],
    pub propagates: bool,
}

impl<'a> Mount<'a> {
    pub fn parse(line: &'a [u8]) -> Option<Self> {
        let mut fields = line.split(|&byte| byte == b' ');
        let id = fields.next()?;
        let root = fields.nth(2)?;
        let target = fields.next()?;
        let flags = fields.next()?;
        let mut propagates = false;
        loop {
            let optional = fields.next()?;
            if optional == b"-" {
                break;
            }
            propagates |= optional.starts_with(b"shared:") || optional.starts_with(b"master:");
        }
        Some(Self {
            id,
            root,
            target,
            flags,
            fs: fields.next()?,
            source: fields.next()?,
            super_options: fields.next()?,
            propagates,
        })
    }

    pub fn hardened(&self) -> bool {
        [b"ro".as_slice(), b"nosuid", b"nodev", b"noexec"]
            .iter()
            .all(|flag| {
                self.flags
                    .split(|&byte| byte == b',')
                    .any(|value| &value == flag)
            })
    }
}

pub(in crate::linux) fn mounts(bytes: &[u8]) -> impl Iterator<Item = Option<Mount<'_>>> {
    bytes
        .split(|&byte| byte == b'\n')
        .filter(|line| !line.is_empty())
        .map(Mount::parse)
}
