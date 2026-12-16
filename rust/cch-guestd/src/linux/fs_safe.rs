//! Descriptor-relative file primitives shared by every module that writes guest files.
//!
//! Every name is a single component resolved against an already verified, pinned directory
//! descriptor and opened with `O_NOFOLLOW`. Replacements are staged in a fresh `O_EXCL` temp
//! entry beside the target and published with one `renameat`, so readers see either the old or
//! the new entry and a symlink planted at the target is replaced rather than followed.
//! Callers keep their own ownership, mode and overwrite checks; these helpers only perform them.

use std::{
    ffi::{CStr, CString},
    fs::{File, Permissions},
    io::{self, Write},
    os::{
        fd::{AsRawFd, FromRawFd, OwnedFd, RawFd},
        unix::fs::PermissionsExt,
    },
    sync::atomic::{AtomicU64, Ordering},
};

/// A directory component that is never a symlink.
pub(crate) const DIR_OPEN_FLAGS: libc::c_int =
    libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;
/// An existing leaf read without following a symlink or blocking on a FIFO.
const LEAF_READ_FLAGS: libc::c_int =
    libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC;
const TEMP_ATTEMPTS: usize = 8;

static TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

pub(crate) fn checked(value: libc::c_int) -> io::Result<()> {
    if value < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}

pub(crate) fn owned(fd: RawFd) -> io::Result<OwnedFd> {
    checked(fd)?;
    // SAFETY: the caller passes the return value of an fd-creating syscall.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

pub(crate) fn open_dir(at: RawFd, name: &CStr) -> io::Result<OwnedFd> {
    // SAFETY: at is AT_FDCWD or an open directory, name is NUL-terminated and the flags do not
    // include O_CREAT.
    owned(unsafe { libc::openat(at, name.as_ptr(), DIR_OPEN_FLAGS) })
}

/// Opens an existing leaf for reading. A symlink fails with `ELOOP` and a missing entry with
/// `NotFound`, so each caller decides which of those it may replace.
pub(crate) fn open_leaf(dir: &File, name: &CStr) -> io::Result<File> {
    // SAFETY: dir is an open directory and name is one NUL-terminated component.
    owned(unsafe { libc::openat(dir.as_raw_fd(), name.as_ptr(), LEAF_READ_FLAGS) }).map(File::from)
}

/// How a temp entry beside the target is named: `{prefix}{pid}.{seq}{suffix}`.
#[derive(Clone, Copy)]
pub(crate) struct TempName<'a> {
    pub(crate) prefix: &'a str,
    pub(crate) suffix: &'a str,
}

/// Whether a failed `fsync` of the directory after the rename fails the replacement.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum DirSync {
    Required,
    /// The new entry is already published; a failed directory `fsync` is only logged.
    BestEffort,
}

pub(crate) struct Replace<'a> {
    pub(crate) temp: TempName<'a>,
    /// Exact permission bits, applied with `fchmod` so the process umask cannot alter them.
    pub(crate) mode: u32,
    /// Explicit owner for the staged file; `None` keeps the creating thread's credentials.
    pub(crate) chown_to: Option<(u32, u32)>,
    pub(crate) dir_sync: DirSync,
}

/// Atomically replaces (or creates) the regular file `name` in `dir` with `bytes`.
/// The staged file stays `0600` until its content is complete and synced.
pub(crate) fn replace_file(
    dir: &File,
    name: &CStr,
    bytes: &[u8],
    options: &Replace<'_>,
) -> io::Result<()> {
    let (temp, file) = create_unique(options.temp, "temp file", |candidate| {
        // SAFETY: dir is an open directory, candidate is NUL-terminated and a mode is passed for
        // O_CREAT.
        let fd = unsafe {
            libc::openat(
                dir.as_raw_fd(),
                candidate.as_ptr(),
                libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW | libc::O_CLOEXEC,
                0o600 as libc::c_uint,
            )
        };
        owned(fd).map(File::from)
    })?;
    let staged = (|| {
        let mut file = file;
        file.write_all(bytes)?;
        if let Some((uid, gid)) = options.chown_to {
            // SAFETY: file is an open descriptor owned by this function.
            checked(unsafe { libc::fchown(file.as_raw_fd(), uid, gid) })?;
        }
        file.set_permissions(Permissions::from_mode(options.mode))?;
        file.sync_all()
    })();
    publish(dir, &temp, name, staged, options.dir_sync)
}

/// Atomically replaces (or creates) `name` in `dir` as a symlink to `target`, never following an
/// existing entry.
pub(crate) fn replace_symlink(
    dir: &File,
    name: &CStr,
    target: &CStr,
    temp: TempName<'_>,
    chown_to: Option<(u32, u32)>,
) -> io::Result<()> {
    let (temp, ()) = create_unique(temp, "temp symlink", |candidate| {
        // SAFETY: dir is an open directory and both strings are NUL-terminated.
        checked(unsafe { libc::symlinkat(target.as_ptr(), dir.as_raw_fd(), candidate.as_ptr()) })
    })?;
    let staged = match chown_to {
        // SAFETY: dir is an open directory and temp is one NUL-terminated component.
        Some((uid, gid)) => checked(unsafe {
            libc::fchownat(
                dir.as_raw_fd(),
                temp.as_ptr(),
                uid,
                gid,
                libc::AT_SYMLINK_NOFOLLOW,
            )
        }),
        None => Ok(()),
    };
    publish(dir, &temp, name, staged, DirSync::Required)
}

/// Renames `from` to `to` inside `dir` only if `to` does not exist yet (`RENAME_NOREPLACE`).
#[cfg(target_os = "linux")]
pub(crate) fn rename_noreplace(dir: &File, from: &CStr, to: &CStr) -> io::Result<()> {
    // SAFETY: dir is an open directory and both names are single NUL-terminated components.
    checked(unsafe {
        // The static musl guest build does not export a renameat2 wrapper.
        libc::syscall(
            libc::SYS_renameat2,
            dir.as_raw_fd(),
            from.as_ptr(),
            dir.as_raw_fd(),
            to.as_ptr(),
            libc::RENAME_NOREPLACE,
        ) as libc::c_int
    })
}

fn create_unique<T>(
    temp: TempName<'_>,
    what: &str,
    mut create: impl FnMut(&CStr) -> io::Result<T>,
) -> io::Result<(CString, T)> {
    for _ in 0..TEMP_ATTEMPTS {
        let seq = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
        let candidate = CString::new(format!(
            "{}{}.{seq}{}",
            temp.prefix,
            std::process::id(),
            temp.suffix
        ))
        .map_err(io::Error::other)?;
        match create(&candidate) {
            Ok(value) => return Ok((candidate, value)),
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
            Err(error) => return Err(error),
        }
    }
    Err(io::Error::new(
        io::ErrorKind::AlreadyExists,
        format!("could not create unique {what}"),
    ))
}

/// Renames a staged temp entry over `name`, removing the temp entry if staging or the rename
/// failed.
fn publish(
    dir: &File,
    temp: &CStr,
    name: &CStr,
    staged: io::Result<()>,
    dir_sync: DirSync,
) -> io::Result<()> {
    let renamed = staged.and_then(|()| {
        // SAFETY: dir is an open directory and both names are single NUL-terminated components.
        // renameat replaces the directory entry atomically without following symlinks.
        checked(unsafe {
            libc::renameat(
                dir.as_raw_fd(),
                temp.as_ptr(),
                dir.as_raw_fd(),
                name.as_ptr(),
            )
        })
    });
    if let Err(error) = renamed {
        // SAFETY: unlink the temp entry this module created inside dir.
        unsafe { libc::unlinkat(dir.as_raw_fd(), temp.as_ptr(), 0) };
        return Err(error);
    }
    match (dir.sync_all(), dir_sync) {
        (Err(error), DirSync::Required) => Err(error),
        (Err(error), DirSync::BestEffort) => {
            eprintln!("cch-guestd: warning: could not fsync parent dir after replace: {error}");
            Ok(())
        }
        (Ok(()), _) => Ok(()),
    }
}

#[cfg(test)]
mod tests {
    use std::{
        fs,
        os::unix::fs::{MetadataExt, symlink},
        path::PathBuf,
    };

    use super::*;

    static DIR_COUNTER: AtomicU64 = AtomicU64::new(0);

    struct Scratch(PathBuf, File);

    impl Scratch {
        fn new(label: &str) -> Self {
            let seq = DIR_COUNTER.fetch_add(1, Ordering::Relaxed);
            let path = std::env::temp_dir().join(format!(
                "cch-guestd-fs-safe-{label}-{}-{seq}",
                std::process::id()
            ));
            let _ = fs::remove_dir_all(&path);
            fs::create_dir_all(&path).unwrap();
            let dir = File::open(&path).unwrap();
            Self(path, dir)
        }

        fn names(&self) -> Vec<String> {
            let mut names: Vec<_> = fs::read_dir(&self.0)
                .unwrap()
                .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
                .collect();
            names.sort();
            names
        }
    }

    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    const TEMP: TempName<'static> = TempName {
        prefix: ".target.test.",
        suffix: ".tmp",
    };

    fn replace(mode: u32) -> Replace<'static> {
        Replace {
            temp: TEMP,
            mode,
            chown_to: None,
            dir_sync: DirSync::Required,
        }
    }

    #[test]
    fn replace_file_swaps_a_planted_symlink_without_following_it() {
        let scratch = Scratch::new("symlink");
        let outside = scratch.0.join("outside");
        fs::write(&outside, b"keep").unwrap();
        symlink(&outside, scratch.0.join("target")).unwrap();

        assert_eq!(
            open_leaf(&scratch.1, c"target").unwrap_err().raw_os_error(),
            Some(libc::ELOOP)
        );
        replace_file(&scratch.1, c"target", b"new", &replace(0o640)).unwrap();

        let meta = fs::symlink_metadata(scratch.0.join("target")).unwrap();
        assert!(meta.is_file());
        assert_eq!(meta.mode() & 0o7777, 0o640);
        assert_eq!(fs::read(scratch.0.join("target")).unwrap(), b"new");
        assert_eq!(fs::read(&outside).unwrap(), b"keep");
        assert_eq!(scratch.names(), ["outside", "target"]);
    }

    #[test]
    fn replace_file_applies_the_exact_mode_and_overwrites_in_place() {
        let scratch = Scratch::new("mode");
        fs::write(scratch.0.join("target"), b"old").unwrap();
        // fchmod applies bits the default umask would clear on creation.
        replace_file(&scratch.1, c"target", b"new", &replace(0o666)).unwrap();
        let meta = fs::metadata(scratch.0.join("target")).unwrap();
        assert_eq!(meta.mode() & 0o7777, 0o666);
        assert_eq!(fs::read(scratch.0.join("target")).unwrap(), b"new");
        assert_eq!(scratch.names(), ["target"]);
    }

    #[test]
    fn failed_replacements_remove_their_temp_entry_and_keep_the_target() {
        let scratch = Scratch::new("failure");
        fs::create_dir(scratch.0.join("target")).unwrap();
        fs::write(scratch.0.join("target/child"), b"keep").unwrap();

        // renameat cannot replace a non-empty directory with a file or symlink.
        assert!(replace_file(&scratch.1, c"target", b"new", &replace(0o644)).is_err());
        assert!(replace_symlink(&scratch.1, c"target", c"elsewhere", TEMP, None).is_err());
        assert_eq!(scratch.names(), ["target"]);
        assert_eq!(fs::read(scratch.0.join("target/child")).unwrap(), b"keep");

        // SAFETY: geteuid() has no preconditions.
        if unsafe { libc::geteuid() } != 0 {
            // An unprivileged chown to root fails after staging and before anything is published.
            let options = Replace {
                chown_to: Some((0, 0)),
                ..replace(0o644)
            };
            assert!(replace_file(&scratch.1, c"fresh", b"new", &options).is_err());
            assert_eq!(scratch.names(), ["target"]);
        }
    }

    #[test]
    fn replace_symlink_swaps_an_existing_entry_atomically() {
        let scratch = Scratch::new("link");
        fs::write(scratch.0.join("target"), b"regular").unwrap();
        replace_symlink(&scratch.1, c"target", c"../zoneinfo/UTC", TEMP, None).unwrap();
        assert_eq!(
            fs::read_link(scratch.0.join("target")).unwrap(),
            PathBuf::from("../zoneinfo/UTC")
        );
        replace_symlink(&scratch.1, c"target", c"../zoneinfo/Asia/Tokyo", TEMP, None).unwrap();
        assert_eq!(
            fs::read_link(scratch.0.join("target")).unwrap(),
            PathBuf::from("../zoneinfo/Asia/Tokyo")
        );
        assert_eq!(scratch.names(), ["target"]);
    }

    #[test]
    fn open_dir_refuses_symlinked_components() {
        let scratch = Scratch::new("dir");
        fs::create_dir(scratch.0.join("real")).unwrap();
        symlink(scratch.0.join("real"), scratch.0.join("link")).unwrap();
        assert!(open_dir(scratch.1.as_raw_fd(), c"real").is_ok());
        assert!(open_dir(scratch.1.as_raw_fd(), c"link").is_err());
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn rename_noreplace_never_overwrites_an_existing_tree() {
        let scratch = Scratch::new("noreplace");
        fs::create_dir(scratch.0.join("staged")).unwrap();
        fs::create_dir(scratch.0.join("published")).unwrap();
        fs::write(scratch.0.join("published/marker"), b"old").unwrap();

        let error = rename_noreplace(&scratch.1, c"staged", c"published").unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::AlreadyExists);
        assert_eq!(
            fs::read(scratch.0.join("published/marker")).unwrap(),
            b"old"
        );

        fs::remove_dir_all(scratch.0.join("published")).unwrap();
        rename_noreplace(&scratch.1, c"staged", c"published").unwrap();
        assert_eq!(scratch.names(), ["published"]);
    }
}
