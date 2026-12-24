use std::{
    collections::BTreeSet,
    ffi::CString,
    fs::{self, File, OpenOptions},
    io::{self, Read},
    os::{
        fd::AsRawFd,
        unix::{
            ffi::OsStrExt,
            fs::{MetadataExt, OpenOptionsExt},
        },
    },
    path::{Path, PathBuf},
    process::{Command, Stdio},
    time::{Duration, Instant},
};

use serde::{Deserialize, Serialize, de::DeserializeOwned};
use serde_json::{Value, json};

use super::{
    artifact,
    process::Identity,
    wire::{APP, Kind, hex, version_parts},
};
use crate::linux::{plugins::fs as safe, share::mount_id, state::boot_id};

const LIMIT: u64 = 512 * 1024;
const PACKAGE: &str = "/usr/local/bin/cch-desktop-package";
pub(super) const ENTRY: &str = "/usr/bin/claude-desktop";
pub(super) const ENTRY_WRAPPER: &[u8] =
    b"#!/bin/sh\nexec /usr/local/bin/cch-desktop-client launch \"$@\"\n";
pub(super) const REAL_ENTRY: &str = "/usr/bin/claude-desktop.cch-real";

pub(super) fn invalid() -> io::Error {
    io::Error::other("unverified desktop state")
}

pub(super) fn data() -> io::Result<PathBuf> {
    artifact::data_root()?;
    Ok(PathBuf::from(artifact::DATA))
}

fn jobs() -> io::Result<PathBuf> {
    let data = artifact::data_root()?;
    crate::linux::plugins::fs::ensure_dir(&data, c"jobs", 0, 0, 0o700, false)?;
    Ok(Path::new(artifact::DATA).join("jobs"))
}

pub(super) fn read<T: DeserializeOwned>(path: &Path) -> io::Result<Option<T>> {
    let file = match OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK | libc::O_NOFOLLOW)
        .open(path)
    {
        Ok(file) => file,
        Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(err) => return Err(err),
    };
    let meta = file.metadata()?;
    if !meta.is_file()
        || meta.uid() != 0
        || meta.gid() != 0
        || meta.nlink() != 1
        || meta.mode() & 0o7777 != 0o600
        || meta.len() > LIMIT
    {
        return Err(invalid());
    }
    let mut bytes = Vec::new();
    file.take(LIMIT + 1).read_to_end(&mut bytes)?;
    serde_json::from_slice(&bytes)
        .map(Some)
        .map_err(|_| invalid())
}

pub(super) fn write<T: Serialize>(path: &Path, record: &T) -> io::Result<()> {
    let parent = path.parent().ok_or_else(invalid)?;
    let temp = parent.join(format!(".{}", boot_id()?));
    let result = (|| {
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&temp)?;
        serde_json::to_writer(&mut file, record)?;
        file.sync_all()?;
        fs::rename(&temp, path)?;
        File::open(parent)?.sync_all()
    })();
    if result.is_err() {
        let _ = fs::remove_file(temp);
    }
    result
}

#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Target {
    pub version: String,
    pub manifest_sha256: String,
    pub index_serial: u64,
    pub index_sha256: String,
    pub expires: i64,
}

#[derive(Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum JobState {
    Accepted,
    Running,
    Succeeded,
    Failed,
    Unknown,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Job {
    pub job_id: String,
    pub kind: Kind,
    pub state: JobState,
    pub dirty: bool,
    pub code: Option<String>,
    pub base: Option<String>,
    pub target: Option<Target>,
    pub old: Option<Installed>,
}

impl Job {
    pub fn projection(&self) -> Value {
        let mut reply =
            json!({"app_id":APP, "job_id":self.job_id, "kind":self.kind, "state":self.state});
        if let Some(code) = &self.code {
            reply["code"] = json!(code);
        }
        reply
    }

    pub fn persist(&self) -> io::Result<()> {
        write(&jobs()?.join(format!("{}.json", self.job_id)), self)
    }
}

pub(super) fn job(id: &str) -> io::Result<Option<Job>> {
    if !hex(id, 32) {
        return Err(invalid());
    }
    let record = read::<Job>(&jobs()?.join(format!("{id}.json")))?;
    if record.as_ref().is_some_and(|job| job.job_id != id) {
        return Err(invalid());
    }
    Ok(record)
}

pub(super) fn unsettled() -> io::Result<bool> {
    for item in fs::read_dir(jobs()?)? {
        let name = item?.file_name();
        let Some(id) = name.to_str().and_then(|name| name.strip_suffix(".json")) else {
            continue;
        };
        let job = job(id)?.ok_or_else(invalid)?;
        if job.dirty
            || matches!(
                job.state,
                JobState::Accepted | JobState::Running | JobState::Unknown
            )
        {
            return Ok(true);
        }
    }
    Ok(false)
}

pub(super) fn transaction_active() -> io::Result<bool> {
    let path = data()?.join("transaction.lock");
    let file = match OpenOptions::new()
        .read(true)
        .write(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
    {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(error) => return Err(error),
    };
    if !file.metadata()?.is_file() || file.metadata()?.uid() != 0 {
        return Err(invalid());
    }
    if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0 {
        return Ok(false);
    }
    let error = io::Error::last_os_error();
    if error.kind() == io::ErrorKind::WouldBlock {
        Ok(true)
    } else {
        Err(error)
    }
}

pub(super) fn settle_old_jobs() -> io::Result<Option<Job>> {
    if transaction_active()? {
        return Ok(None);
    }
    let root = jobs()?;
    for item in fs::read_dir(&root)? {
        let name = item?.file_name();
        let Some(id) = name.to_str().and_then(|name| name.strip_suffix(".json")) else {
            continue;
        };
        let mut job = job(id)?.ok_or_else(invalid)?;
        if matches!(job.state, JobState::Succeeded | JobState::Failed) && !job.dirty {
            continue;
        }
        // The worker can outlive guestd, even before taking the native lock.
        if unit_active(id)? {
            return Ok(None);
        }
        match publish(&mut job) {
            Ok(()) => {
                job.state = JobState::Succeeded;
                job.code = None;
            }
            Err(_) => {
                job.dirty = root.join(format!("{id}.writing")).exists();
                if job.dirty {
                    return Ok(Some(job));
                }
                job.code = Some("package_failed".into());
                job.state = JobState::Failed;
            }
        }
        job.persist()?;
        if !job.dirty {
            discard_stage(&job);
        }
    }
    Ok(None)
}

fn unit_active(id: &str) -> io::Result<bool> {
    let active = Command::new("/usr/bin/timeout")
        .env_clear()
        .args([
            "2",
            "/usr/bin/systemctl",
            "show",
            "--property=ActiveState",
            "--value",
            &unit_name(id),
        ])
        .stderr(Stdio::null())
        .output()?;
    if active.status.code() == Some(124) {
        return Err(invalid());
    }
    Ok(active.status.success()
        && matches!(
            active.stdout.as_slice(),
            b"activating\n" | b"active\n" | b"deactivating\n" | b"reloading\n"
        ))
}

fn unit_name(id: &str) -> String {
    format!("cch-desktop-package-{id}.service")
}

pub(super) fn recovery_identities(job: &Job) -> io::Result<BTreeSet<Identity>> {
    let mut identities = job
        .old
        .as_ref()
        .map(|old| old.identities.clone())
        .unwrap_or_default();
    let list = Command::new("/usr/bin/dpkg-query")
        .env_clear()
        .env("LC_ALL", "C")
        .args(["-L", APP])
        .stderr(Stdio::null())
        .output()?;
    if list.status.code() == Some(1) {
        return Ok(identities);
    }
    if !list.status.success() {
        return Err(invalid());
    }
    let paths = recovery_paths(&list.stdout, managed_diversion()?, || {
        verify_empty_install(
            job,
            dpkg_status()?.as_deref(),
            Path::new("/"),
            0,
            &mut identities,
        )
    })?;
    for path in paths {
        let metadata = match path.symlink_metadata() {
            Ok(metadata) => metadata,
            Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
            Err(error) => return Err(error),
        };
        if metadata.is_file() && metadata.uid() == 0 && metadata.mode() & 0o111 != 0 {
            identities.insert(metadata.into());
        }
    }
    Ok(identities)
}

// dpkg has recorded the interrupted unpack, but has not published its file
// list yet. Never infer an empty payload from a missing list alone.
fn verify_empty_install(
    job: &Job,
    status: Option<&str>,
    root: &Path,
    owner: u32,
    identities: &mut BTreeSet<Identity>,
) -> io::Result<()> {
    let target = job.target.as_ref().ok_or_else(invalid)?;
    // db:Status-Abbrev iHR = install reinstreq half-installed.
    if !job.dirty
        || !matches!(job.state, JobState::Running | JobState::Failed)
        || !matches!(job.kind, Kind::Install | Kind::Upgrade)
        || version_parts(&target.version).is_none()
        || !hex(&target.manifest_sha256, 64)
        || status != Some(format!("iHR\tarm64\t{}", target.version).as_str())
    {
        return Err(invalid());
    }
    let root = safe::open_absolute(root)?;
    let mount = mount_id(&root)?;
    let lookup = |path: &str| -> io::Result<Option<File>> {
        let mut node = root.try_clone()?;
        for part in path[1..].split('/') {
            node = match safe::open_node(&node, &CString::new(part)?) {
                Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
                result => result?,
            };
            let meta = node.metadata()?;
            if !meta.is_dir()
                || meta.uid() != owner
                || meta.mode() & 0o022 != 0
                || mount_id(&node)? != mount
            {
                return Err(invalid());
            }
        }
        Ok(Some(node))
    };
    for path in [
        ENTRY,
        REAL_ENTRY,
        "/var/lib/dpkg/info/claude-desktop.list",
        "/var/lib/dpkg/info/claude-desktop:arm64.list",
    ] {
        if lookup(path)?.is_some() {
            return Err(invalid());
        }
    }

    // Directories can be committed before dpkg publishes the file list.
    // Share one budget across both roots and keep the original identities.
    let mut remaining = 4096;
    let deadline = Instant::now() + Duration::from_secs(1);
    for path in ["/usr/lib/claude-desktop", "/opt/Claude Desktop"] {
        if let Some(dir) = lookup(path)? {
            partial_payload(&dir, mount, owner, 8, &mut remaining, deadline, identities)?;
        }
    }
    Ok(())
}

fn partial_payload(
    dir: &File,
    mount: u64,
    owner: u32,
    depth: usize,
    remaining: &mut usize,
    deadline: Instant,
    identities: &mut BTreeSet<Identity>,
) -> io::Result<()> {
    if depth == 0 || Instant::now() >= deadline {
        return Err(invalid());
    }
    for item in fs::read_dir(safe::path(dir))? {
        *remaining = remaining.checked_sub(1).ok_or_else(invalid)?;
        let name = CString::new(item?.file_name().as_bytes())?;
        // O_PATH | O_NOFOLLOW also works for an incomplete mode-0000 file.
        let node = safe::open_node(dir, &name)?;
        let meta = node.metadata()?;
        if meta.uid() != owner || meta.mode() & 0o022 != 0 || mount_id(&node)? != mount {
            return Err(invalid());
        }
        if meta.is_dir() {
            partial_payload(
                &node,
                mount,
                owner,
                depth - 1,
                remaining,
                deadline,
                identities,
            )?;
        } else if !meta.is_file() || meta.nlink() != 1 {
            return Err(invalid());
        } else if meta.mode() & 0o111 != 0 {
            identities.insert(meta.into());
        }
        if Instant::now() >= deadline {
            return Err(invalid());
        }
    }
    Ok(())
}

fn recovery_paths(
    list: &[u8],
    diverted: bool,
    verify_empty: impl FnOnce() -> io::Result<()>,
) -> io::Result<Vec<&Path>> {
    if diverted && list == b"Package 'claude-desktop' does not contain any files (!)\n" {
        verify_empty()?;
        return Ok(Vec::new());
    }
    let destination = format!("locally diverted to: {REAL_ENTRY}");
    let diversion = diversion_description();
    let paths = std::str::from_utf8(list)
        .map_err(|_| invalid())?
        .lines()
        .filter(|path| !diverted || (*path != destination && *path != diversion))
        .map(|path| {
            if !path.starts_with('/') {
                return Err(invalid());
            }
            Ok(Path::new(if path == ENTRY && diverted {
                REAL_ENTRY
            } else {
                path
            }))
        })
        .collect::<io::Result<Vec<_>>>()?;
    if paths.is_empty() {
        return Err(invalid());
    }
    Ok(paths)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn interrupted_install_with_no_package_files() {
        let empty = b"Package 'claude-desktop' does not contain any files (!)\n";
        assert!(recovery_paths(empty, true, || Ok(())).unwrap().is_empty());
        assert!(recovery_paths(empty, true, || Err(invalid())).is_err());
        assert!(recovery_paths(empty, false, || Ok(())).is_err());
        for other in [
            &empty[..empty.len() - 1],
            b"",
            b"locally diverted to: /usr/bin/claude-desktop.cch-real\n",
            b"Package 'another' does not contain any files (!)\n",
            b"Package 'claude-desktop' does not contain any files (!)\n/usr/bin/extra\n",
            b"Package 'claude-desktop' does not contain any files (!)\r\n",
        ] {
            assert!(recovery_paths(other, true, || Ok(())).is_err());
        }
    }

    fn interrupted_install() -> Job {
        serde_json::from_value(json!({
            "job_id": "1".repeat(32), "kind": "install", "state": "running", "dirty": true,
            "target": {"version": "1.0", "manifest_sha256": "2".repeat(64),
                       "index_serial": 1, "index_sha256": "3".repeat(64), "expires": 1}
        }))
        .unwrap()
    }

    #[test]
    fn empty_install_requires_matching_half_installed_target_and_absent_entries() {
        let root = std::env::temp_dir().join(format!("cch-empty-install-{}", std::process::id()));
        fs::create_dir(&root).unwrap();
        let mut job = interrupted_install();
        let owner = root.metadata().unwrap().uid();
        let check = |job: &Job, status: Option<&str>| {
            verify_empty_install(job, status, &root, owner, &mut BTreeSet::new())
        };
        let status = Some("iHR\tarm64\t1.0");
        assert!(check(&job, status).is_ok());
        for wrong in [
            None,
            Some("ii \tarm64\t1.0"),
            Some("iH \tarm64\t1.0"),
            Some("iHR\tamd64\t1.0"),
            Some("iHR\tarm64\t1.1"),
        ] {
            assert!(check(&job, wrong).is_err());
        }
        for name in [
            ENTRY,
            REAL_ENTRY,
            "/usr/lib/claude-desktop",
            "/opt/Claude Desktop",
            "/var/lib/dpkg/info/claude-desktop.list",
        ] {
            let path = root.join(&name[1..]);
            use std::os::unix::fs::DirBuilderExt;
            fs::DirBuilder::new()
                .recursive(true)
                .mode(0o755)
                .create(path.parent().unwrap())
                .unwrap();
            fs::write(&path, b"existing file").unwrap();
            assert!(check(&job, status).is_err());
            fs::remove_file(&path).unwrap();
            std::os::unix::fs::symlink("missing", &path).unwrap();
            assert!(check(&job, status).is_err());
            fs::remove_file(&path).unwrap();
        }
        job.dirty = false;
        assert!(check(&job, status).is_err());
        job.dirty = true;
        job.kind = Kind::Uninstall;
        assert!(check(&job, status).is_err());
        job.kind = Kind::Install;
        job.target = None;
        assert!(check(&job, status).is_err());
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn interrupted_unpack_collects_partial_executables_without_following_links() {
        use std::os::unix::fs::{DirBuilderExt, PermissionsExt};

        let root = std::env::temp_dir().join(format!("cch-unpack-{}", std::process::id()));
        fs::create_dir(&root).unwrap();
        let job = interrupted_install();
        let status = Some("iHR\tarm64\t1.0");
        let owner = root.metadata().unwrap().uid();
        let mkdir = |path: &Path| {
            fs::DirBuilder::new()
                .recursive(true)
                .mode(0o755)
                .create(path)
                .unwrap();
        };
        let app = root.join("usr/lib/claude-desktop");
        mkdir(&app);
        for (name, mode) in [
            ("LICENSES.chromium.html.dpkg-new", 0o644),
            ("chrome-sandbox.dpkg-new", 0o4755),
            ("chrome_100_percent.pak.dpkg-new", 0o000),
        ] {
            let path = app.join(name);
            fs::write(&path, b"partial").unwrap();
            fs::set_permissions(path, fs::Permissions::from_mode(mode)).unwrap();
        }
        let old = Identity::from(root.metadata().unwrap());
        let mut ids = BTreeSet::from([old]);
        let sandbox = Identity::from(app.join("chrome-sandbox.dpkg-new").metadata().unwrap());
        verify_empty_install(&job, status, &root, owner, &mut ids).unwrap();
        assert!(ids == BTreeSet::from([old, sandbox]));

        let nested = root.join("opt/Claude Desktop/sub");
        mkdir(&nested);
        let binary = nested.join("app");
        fs::copy(app.join("chrome-sandbox.dpkg-new"), &binary).unwrap();
        verify_empty_install(&job, status, &root, owner, &mut ids).unwrap();
        assert!(ids.contains(&Identity::from(binary.metadata().unwrap())));
        let link = app.join("link");
        std::os::unix::fs::symlink(&nested, &link).unwrap();
        assert!(verify_empty_install(&job, status, &root, owner, &mut ids).is_err());
        fs::remove_file(link).unwrap();

        let dir = safe::open_absolute(&app).unwrap();
        let mount = mount_id(&dir).unwrap();
        let deadline = Instant::now() + Duration::from_secs(1);
        assert!(partial_payload(&dir, mount, owner, 8, &mut 2, deadline, &mut ids).is_err());
        assert!(partial_payload(&dir, mount, owner, 8, &mut 3, Instant::now(), &mut ids).is_err());
        mkdir(&app.join("sub"));
        assert!(partial_payload(&dir, mount, owner, 1, &mut 4, deadline, &mut ids).is_err());
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn interrupted_recovery_scans_real_dpkg_divert_paths() {
        let recovery_paths = |list, diverted| recovery_paths(list, diverted, || Err(invalid()));
        let listing = b"/.\n/usr/bin/claude-desktop\nlocally diverted to: /usr/bin/claude-desktop.cch-real\n/usr/lib/claude-desktop/app\nlocal diversion of /usr/bin/claude-desktop to /usr/bin/claude-desktop.cch-real\n";
        assert_eq!(
            recovery_paths(listing, true).unwrap(),
            [
                Path::new("/."),
                Path::new(REAL_ENTRY),
                Path::new("/usr/lib/claude-desktop/app")
            ]
        );
        assert!(recovery_paths(listing, false).is_err());
        assert!(recovery_paths(b"locally diverted to: /usr/bin/unrelated\n", true).is_err());
        assert_eq!(
            recovery_paths(b"/usr/bin/claude-desktop\n", false).unwrap(),
            [Path::new(ENTRY)]
        );
    }
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Installed {
    pub version: String,
    pub manifest_sha256: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    keyring_sha256: Option<String>,
    pub identities: BTreeSet<Identity>,
    sandbox: PathBuf,
    pub peak_bytes: u64,
    pub peak_inodes: u64,
}

pub(super) fn installed_record() -> io::Result<Option<Installed>> {
    let installed = read::<Installed>(&data()?.join("installed.json"))?;
    if installed.as_ref().is_some_and(|record| {
        version_parts(&record.version).is_none()
            || !hex(&record.manifest_sha256, 64)
            || record
                .keyring_sha256
                .as_ref()
                .is_some_and(|sha| !hex(sha, 64))
            || record.identities.is_empty()
            || record.peak_bytes == 0
            || record.peak_inodes == 0
    }) {
        return Err(invalid());
    }
    Ok(installed)
}

fn dpkg_status() -> io::Result<Option<String>> {
    let output = Command::new("/usr/bin/dpkg-query")
        .env_clear()
        .env("LC_ALL", "C")
        .args([
            "--show",
            "--showformat=${db:Status-Abbrev}\t${Architecture}\t${Version}\n",
            APP,
        ])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()?;
    if output.status.code() == Some(1) {
        return Ok(None);
    }
    if !output.status.success() {
        return Err(invalid());
    }
    let text = std::str::from_utf8(&output.stdout).map_err(|_| invalid())?;
    let line = text.strip_suffix('\n').ok_or_else(invalid)?;
    Ok(Some(line.to_owned()))
}

pub(super) fn dpkg() -> io::Result<Option<String>> {
    let Some(line) = dpkg_status()? else {
        return Ok(None);
    };
    let fields = line.split('\t').collect::<Vec<_>>();
    match fields.as_slice() {
        ["ii ", "arm64", version] if version_parts(version).is_some() => {
            Ok(Some((*version).into()))
        }
        ["rc " | "rn " | "pn " | "un ", "arm64" | "all", _] => Ok(None),
        _ => Err(invalid()),
    }
}

pub(super) fn installed() -> io::Result<Option<Installed>> {
    let record = installed_record()?;
    match (record, dpkg()?) {
        (None, None) if !Path::new(ENTRY).exists() => Ok(None),
        (Some(record), Some(version))
            if record.version == version && entry_verified()? && sandbox_verified(&record)? =>
        {
            Ok(Some(record))
        }
        _ => Err(invalid()),
    }
}

fn entry_verified() -> io::Result<bool> {
    let meta = fs::symlink_metadata(ENTRY)?;
    if !meta.is_file()
        || meta.uid() != 0
        || meta.gid() != 0
        || meta.mode() & 0o7777 != 0o755
        || fs::read(ENTRY)? != ENTRY_WRAPPER
    {
        return Ok(false);
    }
    let inverse = fs::metadata(REAL_ENTRY)?;
    Ok(managed_diversion()?
        && inverse.is_file()
        && inverse.uid() == 0
        && inverse.mode() & 0o022 == 0
        && inverse.mode() & 0o111 != 0)
}

fn diversion_description() -> String {
    format!("local diversion of {ENTRY} to {REAL_ENTRY}")
}

fn managed_diversion() -> io::Result<bool> {
    let listing = Command::new("/usr/bin/dpkg-divert")
        .env_clear()
        .env("LC_ALL", "C")
        .args(["--list", ENTRY])
        .stderr(Stdio::null())
        .output()?;
    if !listing.status.success() {
        return Err(invalid());
    }
    if listing.stdout.is_empty() {
        return Ok(false);
    }
    if listing.stdout == format!("{}\n", diversion_description()).as_bytes() {
        return Ok(true);
    }
    Err(invalid())
}

fn sandbox_verified(record: &Installed) -> io::Result<bool> {
    let path = &record.sandbox;
    if !path.is_absolute() || path.file_name().is_none_or(|name| name != "chrome-sandbox") {
        return Ok(false);
    }
    let meta = fs::symlink_metadata(path)?;
    let flags = std::ffi::CString::new(std::os::unix::ffi::OsStrExt::as_bytes(path.as_os_str()))?;
    let mut usage: libc::statvfs = unsafe { std::mem::zeroed() };
    if unsafe { libc::statvfs(flags.as_ptr(), &mut usage) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(meta.is_file()
        && meta.uid() == 0
        && meta.gid() == 0
        && meta.mode() & 0o7777 == 0o4755
        && usage.f_flag & (libc::ST_NOSUID | libc::ST_NOEXEC) == 0
        && record.identities.contains(&Identity::from(meta)))
}

pub(super) fn execute(
    job: &mut Job,
    stage: Option<(PathBuf, artifact::Manifest)>,
    permit: &Path,
) -> io::Result<()> {
    let data = data()?;
    let root = jobs()?;
    let stage_path = stage.as_ref().map(|(path, _)| path);
    let manifest = stage.as_ref().map(|(_, manifest)| manifest);
    let plan = json!({
        "job_id": job.job_id,
        "stage": stage_path,
        "manifest": manifest,
        "work": data,
        "old_version": job.old.as_ref().map(|old| &old.version),
        "old_keyring_sha256": job.old.as_ref().and_then(|old| old.keyring_sha256.as_ref()),
        "expires": job.target.as_ref().map(|target| target.expires),
        "permit": permit,
        "commit": match (&job.target, manifest) {
            (Some(target), Some(manifest)) => json!({
                "version":target.version, "manifest_sha256":target.manifest_sha256,
                "peak_bytes":manifest.ext4_peak_bytes, "peak_inodes":manifest.ext4_peak_inodes
            }),
            _ => Value::Null,
        },
    });
    job.dirty = true;
    job.persist()?;
    write(&root.join(format!("{}.plan", job.job_id)), &plan)?;
    let start = Instant::now();
    let mut status = run_worker(&job.job_id, 540, false)?;
    if !status
        && root.join(format!("{}.writing", job.job_id)).exists()
        && start.elapsed() < Duration::from_secs(240)
    {
        status = run_worker(&job.job_id, 540 - start.elapsed().as_secs(), true)?;
    }
    if !status {
        job.dirty = root.join(format!("{}.writing", job.job_id)).exists();
        return Err(invalid());
    }
    publish(job)
}

pub(super) fn recover(job: &mut Job) -> io::Result<()> {
    if !run_worker(&job.job_id, 540, true)? {
        return Err(invalid());
    }
    publish(job)
}

fn run_worker(id: &str, remaining: u64, recovering: bool) -> io::Result<bool> {
    let unit = unit_name(id);
    Command::new("/usr/bin/systemd-run")
        .env_clear()
        .args([
            "--system",
            "--unit",
            &unit,
            "--wait",
            "--collect",
            "--quiet",
            "--service-type=exec",
            &format!("--property=RuntimeMaxSec={remaining}s"),
            "--property=TimeoutStopSec=3s",
            "--property=UMask=0077",
            "--property=StandardOutput=null",
            "--property=StandardError=null",
            PACKAGE,
            if recovering { "--recover" } else { "--job" },
            id,
        ])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .stdout(Stdio::null())
        .status()
        .map(|status| status.success())
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ResultRecord {
    installed: Option<Installed>,
}

fn publish(job: &mut Job) -> io::Result<()> {
    let result = read::<ResultRecord>(&jobs()?.join(format!("{}.result", job.job_id)))?
        .ok_or_else(invalid)?;
    let data = data()?;
    let record = data.join("installed.json");
    match (job.target.as_ref(), result.installed) {
        (Some(target), Some(installed))
            if !installed.identities.is_empty()
                && installed.version == target.version
                && installed.manifest_sha256 == target.manifest_sha256
                && dpkg()?.as_deref() == Some(target.version.as_str())
                && entry_verified()?
                && sandbox_verified(&installed)? =>
        {
            write(&record, &installed)?;
        }
        (None, None) if dpkg()?.is_none() && !Path::new(ENTRY).exists() => {
            match fs::remove_file(record) {
                Ok(()) => File::open(data)?.sync_all()?,
                Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                Err(error) => return Err(error),
            }
        }
        _ => return Err(invalid()),
    }
    job.dirty = false;
    Ok(())
}

pub(super) fn discard_stage(job: &Job) {
    if !job.dirty && job.target.is_some() {
        let _ = artifact::discard(&job.job_id);
    }
}
