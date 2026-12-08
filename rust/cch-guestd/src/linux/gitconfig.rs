//! Publishes Git's ownership exceptions for the managed VirtioFS workspace paths.

use std::{
    collections::BTreeSet,
    ffi::{CStr, CString, OsStr},
    fs::{self, DirBuilder, File, OpenOptions, Permissions},
    io::{self, Read, Write},
    os::{
        fd::{AsRawFd, FromRawFd},
        unix::{
            ffi::OsStrExt,
            fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt},
        },
    },
    path::{Path, PathBuf},
};

use super::{share::open_dir, state::SHARE_ROOT};
use crate::protocol::{RESERVED_SHARE, is_share_name};

const SYSTEM_GITCONFIG: &str = "/etc/gitconfig";
const RUNTIME_DIR: &str = "/run/cch-guestd";
const RUNTIME_GITCONFIG: &str = "/run/cch-guestd/gitconfig";
const SYSTEM_CONFIG_LIMIT: usize = 64 * 1024;
const CONFIG_MODE: u32 = 0o644;

fn quote(value: &str) -> String {
    format!("\"{}\"", value.replace('\\', "\\\\").replace('"', "\\\""))
}

pub(super) fn render_safe_gitconfig(
    guest_home: &Path,
    shares: &BTreeSet<String>,
    same_path_hosts: &BTreeSet<String>,
) -> String {
    let home_share = guest_home
        .to_str()
        .filter(|home| guest_home.is_absolute() && !home.chars().any(char::is_control))
        .map(|_| guest_home.join("share"));
    let mut directories = BTreeSet::new();
    for root in [Some(Path::new(SHARE_ROOT)), home_share.as_deref()]
        .into_iter()
        .flatten()
    {
        let root = root.to_str().expect("UTF-8 share root");
        if root.split('/').any(|part| part == RESERVED_SHARE) {
            continue;
        }
        directories.insert(format!("{root}/*"));
        for name in shares.iter().filter(|name| is_share_name(name)) {
            directories.insert(format!("{root}/{name}"));
            directories.insert(format!("{root}/{name}/*"));
        }
    }
    for path in same_path_hosts {
        if Path::new(path).is_absolute()
            && path
                .split('/')
                .skip(1)
                .all(|part| !matches!(part, "" | "." | ".." | RESERVED_SHARE))
        {
            // A literal final '*' would grant trust to its entire parent in Git.
            if !path.ends_with("/*") {
                directories.insert(path.clone());
            }
            directories.insert(format!("{path}/*"));
        }
    }

    let mut config = String::from("[safe]\n");
    for directory in directories {
        if !directory.contains(['\n', '\r', '\0']) {
            config.push_str("\tdirectory = ");
            config.push_str(&quote(&directory));
            config.push('\n');
        }
    }
    config
}

pub(super) fn sync(
    guest_home: &Path,
    shares: &BTreeSet<String>,
    same_path_hosts: &BTreeSet<String>,
) -> io::Result<()> {
    if unsafe { libc::geteuid() } != 0 {
        return Ok(());
    }
    let runtime = Path::new(RUNTIME_GITCONFIG);
    debug_assert_eq!(runtime.parent(), Some(Path::new(RUNTIME_DIR)));
    sync_at(
        Path::new(SYSTEM_GITCONFIG),
        runtime,
        guest_home,
        shares,
        same_path_hosts,
    )
}

fn sync_at(
    etc_gitconfig: &Path,
    runtime_gitconfig: &Path,
    guest_home: &Path,
    shares: &BTreeSet<String>,
    same_path_hosts: &BTreeSet<String>,
) -> io::Result<()> {
    let (etc_parent, etc_path) = open_parent(etc_gitconfig, false)?;
    let include_path = runtime_gitconfig
        .to_str()
        .filter(|path| !path.chars().any(char::is_control))
        .ok_or_else(|| io::Error::other("invalid Git include path"))?;
    let include_path = if include_path == RUNTIME_GITCONFIG {
        include_path.to_owned()
    } else {
        quote(include_path)
    };
    let path_line = format!("\tpath = {include_path}");
    let appendix = format!("\n\n[include]\n{path_line}\n");
    let mut etc = Vec::new();
    let mut etc_mode = None;
    if let Some(file) = open_config(&etc_path)? {
        etc_mode = Some(file.metadata()?.permissions().mode() & 0o7777);
        file.take((SYSTEM_CONFIG_LIMIT + appendix.len() + 1) as u64)
            .read_to_end(&mut etc)?;
        // The size limit applies to the original config, before our own appendix.
        let original = etc.strip_suffix(appendix.as_bytes()).unwrap_or(&etc);
        if original.len() > SYSTEM_CONFIG_LIMIT {
            return Err(io::Error::other("system Git config exceeds 64 KiB"));
        }
    }
    let has_include = etc
        .split(|&byte| byte == b'\n')
        .zip(etc.split(|&byte| byte == b'\n').skip(1))
        .any(|(section, value)| section == b"[include]" && value == path_line.as_bytes());
    if !has_include {
        let appendix = if etc.is_empty() {
            appendix.trim_start()
        } else {
            &appendix
        };
        etc.extend_from_slice(appendix.as_bytes());
    }

    let (runtime_parent, runtime_path) = open_parent(runtime_gitconfig, true)?;
    let rendered = render_safe_gitconfig(guest_home, shares, same_path_hosts);
    let mut previous = Vec::new();
    let mut runtime_mode = None;
    if let Some(file) = open_config(&runtime_path)? {
        runtime_mode = Some(file.metadata()?.permissions().mode() & 0o7777);
        file.take((rendered.len() + 1) as u64)
            .read_to_end(&mut previous)?;
    }
    if previous != rendered.as_bytes() || runtime_mode != Some(CONFIG_MODE) {
        atomic_write(&runtime_path, rendered.as_bytes())?;
        runtime_parent.sync_all()?;
    }
    if !has_include || etc_mode != Some(CONFIG_MODE) {
        atomic_write(&etc_path, &etc)?;
        etc_parent.sync_all()?;
    }
    Ok(())
}

/// Pins the config parent and only writes inside directories the daemon owns.
fn open_parent(path: &Path, create: bool) -> io::Result<(File, PathBuf)> {
    let invalid_path = || io::Error::other("invalid Git config path");
    let parent = path.parent().ok_or_else(invalid_path)?;
    let name = path.file_name().ok_or_else(invalid_path)?;
    if create {
        match DirBuilder::new().mode(0o700).create(parent) {
            Ok(()) => (),
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => (),
            Err(error) => return Err(error),
        }
    }
    let parent_c = CString::new(parent.as_os_str().as_bytes())?;
    let dir = File::from(open_dir(libc::AT_FDCWD, &parent_c)?);
    let metadata = dir.metadata()?;
    if metadata.uid() != unsafe { libc::geteuid() } || metadata.mode() & 0o022 != 0 {
        return Err(io::Error::other("unsafe Git config parent permissions"));
    }
    if create && metadata.mode() & 0o7777 != 0o755 {
        dir.set_permissions(Permissions::from_mode(0o755))?;
    }
    let pinned = PathBuf::from(format!("/proc/self/fd/{}", dir.as_raw_fd())).join(name);
    Ok((dir, pinned))
}

fn open_config(path: &Path) -> io::Result<Option<File>> {
    match fs::symlink_metadata(path) {
        Ok(metadata) if metadata.is_file() => (),
        Ok(_) => return Err(io::Error::other("Git config must be a regular file")),
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error),
    }
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    if !file.metadata()?.is_file() {
        return Err(io::Error::other("Git config must be a regular file"));
    }
    Ok(Some(file))
}

fn atomic_write(path: &Path, content: &[u8]) -> io::Result<()> {
    let template = path.with_file_name(".cch-gitconfig-XXXXXX");
    let mut template = CString::new(template.as_os_str().as_bytes())?.into_bytes_with_nul();
    // SAFETY: the template is writable, NUL-terminated and ends in six Xs.
    let fd = unsafe { libc::mkostemp(template.as_mut_ptr().cast(), libc::O_CLOEXEC) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: mkostemp returned a new descriptor and retained the NUL terminator.
    let mut file = unsafe { File::from_raw_fd(fd) };
    let name = CStr::from_bytes_with_nul(&template).expect("mkostemp path");
    let temporary = Path::new(OsStr::from_bytes(name.to_bytes()));
    let result = (|| {
        file.write_all(content)?;
        file.set_permissions(Permissions::from_mode(CONFIG_MODE))?;
        file.sync_all()?;
        fs::rename(temporary, path)
    })();
    if result.is_err() {
        let _ = fs::remove_file(temporary);
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::linux::state::tests::Scratch;
    use std::{
        os::unix::{fs::symlink, process::CommandExt},
        process::{Command, Output},
    };

    fn set(values: &[&str]) -> BTreeSet<String> {
        values.iter().map(|value| (*value).into()).collect()
    }

    #[test]
    fn renders_managed_paths_and_quotes_config_values() {
        let home = Path::new("/home/user");
        let shares = set(&[
            "repo",
            "quo\"te\\path",
            RESERVED_SHARE,
            "bad/name",
            "line\n",
        ]);
        let hosts = set(&[
            "/Users/example/repo",
            "/Users/example/__cchouse_transfer__/repo",
            "/Volumes/data/in\rvalid",
            "/Volumes/data/in\0valid",
            "/Volumes/literal/*",
            "/",
            "*",
        ]);
        let config = render_safe_gitconfig(home, &shares, &hosts);
        assert_eq!(
            config,
            concat!(
                "[safe]\n",
                "\tdirectory = \"/Users/example/repo\"\n",
                "\tdirectory = \"/Users/example/repo/*\"\n",
                "\tdirectory = \"/Volumes/literal/*/*\"\n",
                "\tdirectory = \"/home/user/share/*\"\n",
                "\tdirectory = \"/home/user/share/quo\\\"te\\\\path\"\n",
                "\tdirectory = \"/home/user/share/quo\\\"te\\\\path/*\"\n",
                "\tdirectory = \"/home/user/share/repo\"\n",
                "\tdirectory = \"/home/user/share/repo/*\"\n",
                "\tdirectory = \"/mnt/share/*\"\n",
                "\tdirectory = \"/mnt/share/quo\\\"te\\\\path\"\n",
                "\tdirectory = \"/mnt/share/quo\\\"te\\\\path/*\"\n",
                "\tdirectory = \"/mnt/share/repo\"\n",
                "\tdirectory = \"/mnt/share/repo/*\"\n",
            ),
        );
        for home in [
            Path::new("relative"),
            Path::new("/home/bad\tname"),
            Path::new(OsStr::from_bytes(b"/home/\xff")),
        ] {
            assert_eq!(
                render_safe_gitconfig(home, &set(&[]), &set(&[])),
                "[safe]\n\tdirectory = \"/mnt/share/*\"\n"
            );
        }
    }

    #[test]
    fn sync_preserves_config_and_permissions_under_umask_077() {
        // Isolate the process-wide umask from the other tests and their child processes.
        const CHILD: &str = "CCH_TEST_GITCONFIG_UMASK";
        if std::env::var_os(CHILD).is_none() {
            let mut command = Command::new(std::env::current_exe().unwrap());
            command.env(CHILD, "1").args([
                "--exact",
                "linux::gitconfig::tests::sync_preserves_config_and_permissions_under_umask_077",
            ]);
            // SAFETY: umask is async-signal-safe and changes only the child's mask.
            unsafe {
                command.pre_exec(|| {
                    libc::umask(0o077);
                    Ok(())
                });
            }
            assert!(command.status().unwrap().success());
            return;
        }

        let scratch = Scratch::new("gitconfig-modes");
        let etc = scratch.0.join("gitconfig");
        let runtime = scratch.0.join("run/gitconfig");
        let home = Path::new("/home/user");
        let existing = "[core]\n\teditor = example";
        fs::write(&etc, existing).unwrap();
        let update = || sync_at(&etc, &runtime, home, &set(&["repo"]), &set(&[])).unwrap();
        update();
        let run = runtime.parent().unwrap();
        let stage = run.join("stage");
        fs::create_dir(&stage).unwrap();
        let etc_inode = fs::metadata(&etc).unwrap().ino();
        let runtime_inode = fs::metadata(&runtime).unwrap().ino();
        update();

        let include = format!("[include]\n\tpath = {}\n", quote(runtime.to_str().unwrap()));
        assert_eq!(
            fs::read_to_string(&etc).unwrap(),
            format!("{existing}\n\n{include}")
        );
        assert_eq!(fs::metadata(&etc).unwrap().ino(), etc_inode);
        assert_eq!(fs::metadata(&runtime).unwrap().ino(), runtime_inode);
        for (path, mode) in [
            (etc.as_path(), 0o644),
            (runtime.as_path(), 0o644),
            (run, 0o755),
            (stage.as_path(), 0o700),
        ] {
            assert_eq!(fs::metadata(path).unwrap().mode() & 0o7777, mode);
        }
    }

    #[test]
    fn sync_refuses_symlinked_configs_and_parents() {
        let scratch = Scratch::new("gitconfig-symlink");
        let target = scratch.0.join("target");
        fs::write(&target, b"unchanged").unwrap();
        let etc = scratch.0.join("gitconfig");
        let run = scratch.0.join("run");
        let runtime = run.join("gitconfig");
        fs::create_dir(&run).unwrap();
        let sync = |etc: &Path, runtime: &Path| {
            sync_at(etc, runtime, Path::new("/home/user"), &set(&[]), &set(&[]))
        };

        symlink(&target, &etc).unwrap();
        assert!(sync(&etc, &runtime).is_err());
        assert!(!runtime.exists());
        fs::remove_file(&etc).unwrap();

        symlink(&target, &runtime).unwrap();
        assert!(sync(&etc, &runtime).is_err());
        assert!(!etc.exists());
        assert_eq!(fs::read(&target).unwrap(), b"unchanged");
        assert!(fs::symlink_metadata(&runtime).unwrap().is_symlink());
        fs::remove_file(&runtime).unwrap();

        let alias = scratch.0.join("alias");
        symlink(&run, &alias).unwrap();
        assert!(sync(&alias.join("gitconfig"), &runtime).is_err());
        assert!(sync(&etc, &alias.join("gitconfig")).is_err());
        assert!(!runtime.exists());
    }

    #[test]
    fn sync_bounds_the_existing_system_config() {
        let scratch = Scratch::new("gitconfig-size");
        let etc = scratch.0.join("gitconfig");
        let runtime = scratch.0.join("run/gitconfig");
        let sync = || {
            sync_at(
                &etc,
                &runtime,
                Path::new("/home/user"),
                &set(&[]),
                &set(&[]),
            )
        };
        let mut original = vec![b'#'; SYSTEM_CONFIG_LIMIT + 1];
        fs::write(&etc, &original).unwrap();
        assert!(sync().is_err());
        assert!(!runtime.exists());
        assert_eq!(fs::read(&etc).unwrap(), original);

        original.pop();
        fs::write(&etc, &original).unwrap();
        sync().unwrap();
        let with_include = fs::read(&etc).unwrap();
        assert!(with_include.starts_with(&original));
        sync().unwrap();
        assert_eq!(fs::read(&etc).unwrap(), with_include);
    }

    #[test]
    fn git_trusts_the_main_repo_and_linked_worktree_until_detached() {
        let scratch = Scratch::new("gitconfig-worktree");
        let etc = scratch.0.join("gitconfig");
        let runtime = scratch.0.join("run/gitconfig");
        let home = Path::new("/home/user");
        let main = scratch.0.join("repo \"with quotes\"");
        let linked = scratch.0.join("separate/worktree\\linked");
        let nested = main.join("sub/deep/repo");
        fs::create_dir_all(linked.parent().unwrap()).unwrap();
        let git = |cwd: &Path, mismatch: bool, args: &[&str]| -> Output {
            Command::new("/usr/bin/git")
                .env_clear()
                .env("PATH", "/usr/bin:/bin")
                .env("LC_ALL", "C")
                .env(
                    "GIT_TEST_ASSUME_DIFFERENT_OWNER",
                    if mismatch { "1" } else { "0" },
                )
                .env("GIT_CONFIG_SYSTEM", &etc)
                .env("GIT_CONFIG_GLOBAL", "/dev/null")
                .current_dir(cwd)
                .args(args)
                .output()
                .unwrap()
        };
        let checked = |output: Output| {
            assert!(
                output.status.success(),
                "{}",
                String::from_utf8_lossy(&output.stderr)
            );
            output.stdout
        };
        checked(git(&scratch.0, false, &["init", main.to_str().unwrap()]));
        checked(git(
            &main,
            false,
            &[
                "-c",
                "user.name=example",
                "-c",
                "user.email=example@example.com",
                "commit",
                "--allow-empty",
                "-m",
                "initial",
            ],
        ));
        checked(git(
            &main,
            false,
            &["worktree", "add", "--detach", linked.to_str().unwrap()],
        ));
        checked(git(&main, false, &["init", nested.to_str().unwrap()]));
        let version = String::from_utf8(checked(git(&scratch.0, false, &["--version"]))).unwrap();
        let mut numbers = version.strip_prefix("git version ").unwrap().split('.');
        let mut next = || numbers.next().unwrap().parse::<u32>().unwrap();
        let supports_descendants = (next(), next()) >= (2, 46);

        let rev_parse = ["rev-parse", "--is-inside-work-tree"];
        let assert_dubious = |path: &Path| {
            let output = git(path, true, &rev_parse);
            assert_eq!(output.status.code(), Some(128));
            assert!(String::from_utf8_lossy(&output.stderr).contains("dubious ownership"));
        };
        for path in [&main, &linked, &nested] {
            assert_dubious(path);
        }

        let same_path = set(&[main.to_str().unwrap(), linked.to_str().unwrap()]);
        sync_at(&etc, &runtime, home, &set(&[RESERVED_SHARE]), &same_path).unwrap();
        let config = [
            "config",
            "--system",
            "--includes",
            "--get-all",
            "safe.directory",
        ];
        let values = String::from_utf8(checked(git(&scratch.0, false, &config))).unwrap();
        assert!(!values.contains(RESERVED_SHARE));
        for path in [&main, &linked] {
            let path_value = path.to_str().unwrap();
            assert!(values.lines().any(|value| value == path_value));
            assert!(
                values
                    .lines()
                    .any(|value| value == format!("{path_value}/*"))
            );
            assert_eq!(checked(git(path, true, &rev_parse)), b"true\n");
        }
        if supports_descendants {
            assert_eq!(checked(git(&nested, true, &rev_parse)), b"true\n");
        }

        sync_at(&etc, &runtime, home, &set(&[]), &set(&[])).unwrap();
        let values = checked(git(&scratch.0, false, &config));
        assert_eq!(values, b"/home/user/share/*\n/mnt/share/*\n");
        for path in [&main, &linked, &nested] {
            assert_dubious(path);
        }
    }
}
