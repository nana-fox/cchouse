use std::{
    ffi::CString,
    fs::{self, File},
    io,
    path::{Path, PathBuf},
    process::{Command, Stdio},
};

use nix::unistd::{Group, User, getgrouplist};

use super::{artifact, fs as safe};

pub(super) struct Identity {
    pub uid: u32,
    pub gid: u32,
    pub name: String,
    pub home: PathBuf,
}

impl Identity {
    pub fn trial() -> io::Result<Self> {
        // Not in the cchp-<id> namespace. Never reuse an extension's UID.
        identity("cch-trial", PathBuf::from("/nonexistent"))
    }

    pub fn plugin(id: &str) -> Result<(Self, File), &'static str> {
        let name = format!("cchp-{id}");
        let home = Path::new(artifact::DATA).join(id);
        let identity = identity(&name, home).map_err(|_| "uid_conflict")?;
        let dir = artifact::data_root()
            .and_then(|root| {
                safe::ensure_dir(
                    &root,
                    &CString::new(id)?,
                    identity.uid,
                    identity.gid,
                    0o700,
                    false,
                )
            })
            .map_err(|_| "data_dir_invalid")?;
        Ok((identity, dir))
    }

    pub fn magpie() -> io::Result<(Self, File)> {
        use std::os::{
            fd::AsRawFd,
            unix::fs::{MetadataExt, OpenOptionsExt},
        };
        let user = crate::linux::user::GuestUser::load()?;
        let (uid, gid) = (user.uid(), user.gid());
        if gid == 0 || !user.home.starts_with("/home") || user.home == Path::new("/home") {
            return Err(safe::invalid());
        }
        let root = artifact::data_root()?;
        let base = safe::ensure_dir(&root, c".user", 0, 0, 0o711, false)?;
        let target = safe::path(&base).join("magpie");
        if !target.try_exists()? {
            // Only a complete directory becomes visible. A restart discards an unfinished copy.
            safe::remove_tree(&base, c".stage", crate::linux::share::mount_id(&base)?)?;
            let dir = safe::ensure_dir(&base, c".stage", 0, 0, 0o700, true)?;
            if safe::path(&root).join("magpie").try_exists()? {
                let (old, _) = Self::plugin("magpie").map_err(|_| safe::invalid())?;
                let path = old.home.join(".config/magpie");
                if path.try_exists()? {
                    let src = safe::open_absolute(&path)?;
                    for name in [c"providers.json", c"providers.json.bak"] {
                        let file = match safe::open_node(&src, name) {
                            Err(e) if e.kind() == io::ErrorKind::NotFound => continue,
                            other => other?,
                        };
                        let st = file.metadata()?;
                        if !st.is_file()
                            || st.uid() != old.uid
                            || st.nlink() != 1
                            || st.len() > 8 << 20
                        {
                            return Err(safe::invalid());
                        }
                        let mut dst = File::options()
                            .write(true)
                            .create_new(true)
                            .mode(0o600)
                            .open(safe::path(&dir).join(name.to_str().unwrap()))?;
                        let mut input =
                            io::Read::take(File::open(safe::path(&file))?, st.len() + 1);
                        if io::copy(&mut input, &mut dst)? != st.len() {
                            return Err(safe::invalid());
                        }
                        safe::checked(unsafe { libc::fchown(dst.as_raw_fd(), uid, gid) })?;
                        dst.sync_all()?;
                    }
                }
            }
            safe::checked(unsafe { libc::fchown(dir.as_raw_fd(), uid, gid) })?;
            dir.sync_all()?;
            fs::rename(safe::path(&base).join(".stage"), target)?;
            base.sync_all()?;
        }
        let dir = safe::ensure_dir(&base, c"magpie", uid, gid, 0o700, false)?;
        Ok((
            Self {
                name: user.name,
                uid,
                gid,
                home: user.home,
            },
            dir,
        ))
    }

    pub fn probe() -> io::Result<Self> {
        let user = User::from_name("nobody")?.ok_or_else(safe::invalid)?;
        if user.uid.is_root() || user.gid.as_raw() == 0 {
            return Err(safe::invalid());
        }
        Ok(Self {
            uid: user.uid.as_raw(),
            gid: user.gid.as_raw(),
            name: user.name,
            home: PathBuf::from("/"),
        })
    }
}

fn identity(name: &str, home: PathBuf) -> io::Result<Identity> {
    if name.len() > 32 {
        return Err(safe::invalid());
    }
    if User::from_name(name)?.is_none() {
        let status = Command::new("/usr/sbin/useradd")
            .args(["--system", "--user-group", "--no-create-home", "--home-dir"])
            .arg(&home)
            .args([
                "--shell",
                "/usr/sbin/nologin",
                "--password",
                "!",
                "--",
                name,
            ])
            .env_clear()
            .env("PATH", "/usr/sbin:/usr/bin:/sbin:/bin")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()?;
        if !status.success() {
            return Err(safe::invalid());
        }
    }
    let user = User::from_name(name)?.ok_or_else(safe::invalid)?;
    let group = Group::from_gid(user.gid)?.ok_or_else(safe::invalid)?;
    let groups = getgrouplist(&CString::new(name)?, user.gid)?;
    let config = fs::read_to_string("/etc/login.defs")?;
    let range = system_uid_range(&config)?;
    let uid = user.uid.as_raw();
    let gid = user.gid.as_raw();
    if !range.contains(&uid)
        || uid == 0
        || gid == 0
        || user.name != name
        || user.dir != home
        || user.shell != Path::new("/usr/sbin/nologin")
        || group.name != name
        || groups.as_slice() != [user.gid]
        || !group.mem.is_empty()
        || !unique_account(&fs::read_to_string("/etc/passwd")?, name, uid, gid)
        || !unique_group(&fs::read_to_string("/etc/group")?, name, gid)
        || !password_locked(&fs::read_to_string("/etc/shadow")?, name)
        || (user.passwd.as_bytes() != b"x"
            && !user.passwd.as_bytes().starts_with(b"!")
            && !user.passwd.as_bytes().starts_with(b"*"))
    {
        return Err(safe::invalid());
    }
    Ok(Identity {
        uid,
        gid,
        name: name.into(),
        home,
    })
}

fn system_uid_range(config: &str) -> io::Result<std::ops::RangeInclusive<u32>> {
    let mut min = 101;
    let mut max = None;
    let mut user_min = 1000u32;
    for line in config.lines() {
        let mut fields = line.split('#').next().unwrap_or("").split_whitespace();
        let Some(key) = fields.next() else { continue };
        let parse = || {
            fields
                .clone()
                .next()
                .and_then(|value| value.parse::<u32>().ok())
                .ok_or_else(safe::invalid)
        };
        match key {
            "UID_MIN" => user_min = parse()?,
            "SYS_UID_MIN" => min = parse()?,
            "SYS_UID_MAX" => max = Some(parse()?),
            _ => {}
        }
    }
    let max = max.unwrap_or_else(|| user_min.saturating_sub(1));
    if min == 0 || max < min || max >= user_min {
        return Err(safe::invalid());
    }
    Ok(min..=max)
}

fn unique_account(passwd: &str, name: &str, uid: u32, gid: u32) -> bool {
    let mut matches = 0;
    for row in passwd.lines() {
        let mut fields = row.split(':');
        let (row_name, row_uid, row_gid) = (fields.next(), fields.nth(1), fields.next());
        if row_name != Some(name) && row_uid.and_then(|id| id.parse().ok()) == Some(uid) {
            return false;
        }
        if row_name == Some(name) {
            if row_uid.and_then(|id| id.parse().ok()) != Some(uid)
                || row_gid.and_then(|id| id.parse().ok()) != Some(gid)
            {
                return false;
            }
            matches += 1;
        } else if row_gid.and_then(|id| id.parse().ok()) == Some(gid) {
            return false;
        }
    }
    matches == 1
}

fn unique_group(group: &str, name: &str, gid: u32) -> bool {
    let mut matches = 0;
    for row in group.lines() {
        let mut fields = row.split(':');
        let (row_name, row_gid, members) = (fields.next(), fields.nth(1), fields.next());
        if row_name == Some(name) {
            if row_gid.and_then(|id| id.parse().ok()) != Some(gid) || members != Some("") {
                return false;
            }
            matches += 1;
        } else if row_gid.and_then(|id| id.parse().ok()) == Some(gid)
            || members.is_some_and(|members| members.split(',').any(|member| member == name))
        {
            return false;
        }
    }
    matches == 1
}

fn password_locked(shadow: &str, name: &str) -> bool {
    let mut rows = shadow
        .lines()
        .filter_map(|row| row.strip_prefix(name)?.strip_prefix(':'));
    rows.next()
        .and_then(|row| row.split(':').next())
        .is_some_and(locked)
        && rows.next().is_none()
}

fn locked(password: &str) -> bool {
    password.starts_with(['!', '*'])
}

#[cfg(test)]
mod tests {
    use super::*;

    const NAME: &str = "cchp-hello-http";

    #[test]
    fn dedicated_identity_rejects_sudo_groups_uid_aliases_and_unlocked_passwords() {
        assert!(unique_group("cchp-hello-http:x:431:\n", NAME, 431));
        assert!(!unique_group(
            "cchp-hello-http:x:431:\nsudo:x:27:cchp-hello-http\n",
            NAME,
            431
        ));
        assert!(!unique_group(
            "cchp-hello-http:x:431:\nsudo:x:431:\n",
            NAME,
            431
        ));
        let row = "cchp-hello-http:x:431:431::/var/lib/cch-plugins/hello-http:/usr/sbin/nologin\n";
        assert!(unique_account(row, NAME, 431, 431));
        assert!(!unique_account(
            &format!("{row}nobody:x:431:65534::/:/usr/sbin/nologin\n"),
            NAME,
            431,
            431
        ));
        assert!(!unique_account(
            &format!("{row}nobody:x:65534:431::/:/usr/sbin/nologin\n"),
            NAME,
            431,
            431
        ));
        assert!(password_locked("cchp-hello-http:!:0:0:99999:7:::\n", NAME));
        assert!(!password_locked("cchp-hello-http::0:0:99999:7:::\n", NAME));
        assert!(system_uid_range("UID_MIN 1000").unwrap().contains(&431));
        assert!(!system_uid_range("UID_MIN 1000").unwrap().contains(&1000));
    }
}
