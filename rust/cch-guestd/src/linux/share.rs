use std::{
    ffi::{CStr, CString},
    fs, io,
    os::fd::{AsRawFd, FromRawFd, OwnedFd},
    os::unix::ffi::OsStrExt,
    time::Duration,
};

use super::user::GuestUser;

const DIR_FLAGS: libc::c_int =
    libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;

pub(super) async fn mount_on_start(user: &GuestUser) {
    // Older images use nofail for /mnt/share, so systemd may mount it just
    // after starting guestd. Never bind its empty ext4 mount point instead.
    for _ in 0..20 {
        match ensure_mounted(user) {
            Ok(true) => return,
            Ok(false) => tokio::time::sleep(Duration::from_millis(250)).await,
            Err(_) => {
                eprintln!("cch-guestd: could not mount the workspace share alias");
                return;
            }
        }
    }
}

pub(super) fn open_dir(at: libc::c_int, path: &CStr) -> io::Result<OwnedFd> {
    // SAFETY: path is a NUL-terminated string; flags do not require a mode argument.
    let fd = unsafe { libc::openat(at, path.as_ptr(), DIR_FLAGS) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: openat returned a new descriptor.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

pub(super) fn mount_id(fd: &impl AsRawFd) -> io::Result<u64> {
    // SAFETY: zero is a valid initial value for this kernel output struct.
    let mut stat: libc::statx = unsafe { std::mem::zeroed() };
    // SAFETY: AT_EMPTY_PATH asks statx to inspect the open descriptor.
    let rc = unsafe {
        libc::statx(
            fd.as_raw_fd(),
            c"".as_ptr(),
            libc::AT_EMPTY_PATH,
            libc::STATX_MNT_ID,
            &mut stat,
        )
    };
    if rc != 0 {
        return Err(io::Error::last_os_error());
    }
    if stat.stx_mask & libc::STATX_MNT_ID == 0 {
        return Err(io::Error::other("mount identity unavailable"));
    }
    Ok(stat.stx_mnt_id)
}

fn ensure_mounted(user: &GuestUser) -> io::Result<bool> {
    let source = match open_dir(libc::AT_FDCWD, c"/mnt/share") {
        Ok(fd) => fd,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(error) => return Err(error),
    };
    let id = mount_id(&source)?.to_string();
    let mounted = fs::read("/proc/self/mountinfo")?
        .split(|&b| b == b'\n')
        .any(|line| {
            let mut fields = line.split(|&b| b == b' ');
            fields.next() == Some(id.as_bytes())
                && fields.any(|field| field == b"-")
                && fields.next() == Some(b"virtiofs")
        });
    if !mounted {
        return Ok(false);
    }

    let home = CString::new(user.home.as_os_str().as_bytes()).map_err(io::Error::other)?;
    let home = open_dir(libc::AT_FDCWD, &home)?;
    // SAFETY: the home is pinned, and share is a single fixed path component.
    let created = unsafe { libc::mkdirat(home.as_raw_fd(), c"share".as_ptr(), 0o755) } == 0;
    if !created {
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::AlreadyExists {
            return Err(error);
        }
    }
    let target = open_dir(home.as_raw_fd(), c"share")?;
    if mount_id(&target)? != mount_id(&home)? {
        return Ok(true); // The image or a previous guestd already mounted it.
    }
    let target_path = format!("/proc/self/fd/{}", target.as_raw_fd());
    if fs::read_dir(&target_path)?.next().is_some() {
        return Err(io::Error::other("workspace share alias is not empty"));
    }
    // SAFETY: ownership is set on the pinned new directory, without following a symlink.
    if created && unsafe { libc::fchown(target.as_raw_fd(), user.uid(), user.gid()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    let source_path = CString::new(format!("/proc/self/fd/{}", source.as_raw_fd())).unwrap();
    let target_path = CString::new(target_path).unwrap();
    // SAFETY: the procfs paths name the already-open source and target. They stay
    // live through mount(), so a rename or symlink replacement cannot retarget it.
    let rc = unsafe {
        libc::mount(
            source_path.as_ptr(),
            target_path.as_ptr(),
            std::ptr::null(),
            libc::MS_BIND,
            std::ptr::null(),
        )
    };
    if rc != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(true)
}
