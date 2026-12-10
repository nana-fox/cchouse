use std::{
    collections::BTreeSet,
    fs::{self, File, OpenOptions},
    io::{self, Read},
    os::{
        fd::AsRawFd,
        unix::fs::{MetadataExt, OpenOptionsExt},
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
use crate::linux::state::boot_id;

const LIMIT: u64 = 512 * 1024;
const PACKAGE: &str = "/usr/local/bin/cch-desktop-package";
const ENTRY: &str = "/usr/bin/claude-desktop";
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

pub(super) fn settle_old_jobs() -> io::Result<()> {
    if transaction_active()? {
        return Ok(());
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
        if matches!(
            job.state,
            JobState::Running | JobState::Unknown | JobState::Accepted
        ) {
            // systemd-run and the Python worker can outlive guestd, including
            // the interval before the worker takes its transaction lock.
            let unit = format!("cch-desktop-package-{id}.service");
            let active = Command::new("/usr/bin/systemctl")
                .env_clear()
                .args(["show", "--property=ActiveState", "--value", &unit])
                .stderr(Stdio::null())
                .output()?;
            if active.status.success()
                && matches!(
                    active.stdout.as_slice(),
                    b"activating\n" | b"active\n" | b"deactivating\n" | b"reloading\n"
                )
            {
                continue;
            }
        }
        match publish(&mut job) {
            Ok(()) => {
                job.state = JobState::Succeeded;
                job.code = None;
            }
            Err(_) => {
                job.dirty = root.join(format!("{id}.writing")).exists();
                job.code = Some("package_failed".into());
                job.state = JobState::Failed;
            }
        }
        job.persist()?;
        if !job.dirty {
            discard_stage(&job);
        }
    }
    Ok(())
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Installed {
    pub version: String,
    pub manifest_sha256: String,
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
            || record.identities.is_empty()
            || record.peak_bytes == 0
            || record.peak_inodes == 0
    }) {
        return Err(invalid());
    }
    Ok(installed)
}

pub(super) fn dpkg() -> io::Result<Option<String>> {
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
    let fields = line.split('\t').collect::<Vec<_>>();
    match fields.as_slice() {
        ["ii ", "arm64", version] if version_parts(version).is_some() => {
            Ok(Some((*version).into()))
        }
        ["rc " | "un ", "arm64" | "all", _] => Ok(None),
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
        || fs::read(ENTRY)? != b"#!/bin/sh\nexec /usr/local/bin/cch-desktop-client launch \"$@\"\n"
    {
        return Ok(false);
    }
    let actual = Command::new("/usr/bin/dpkg-divert")
        .env_clear()
        .args(["--truename", ENTRY])
        .stderr(Stdio::null())
        .output()?;
    let inverse = fs::metadata(REAL_ENTRY)?;
    let owner = Command::new("/usr/bin/dpkg-divert")
        .env_clear()
        .args(["--listpackage", ENTRY])
        .stderr(Stdio::null())
        .output()?;
    Ok(actual.status.success()
        && owner.status.success()
        && owner.stdout == b"LOCAL\n"
        && actual.stdout == format!("{REAL_ENTRY}\n").as_bytes()
        && inverse.is_file()
        && inverse.uid() == 0
        && inverse.mode() & 0o022 == 0
        && inverse.mode() & 0o111 != 0)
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
    let unit = format!("cch-desktop-package-{}.service", job.job_id);
    let start = Instant::now();
    let run = |remaining: u64| {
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
                "--job",
                &job.job_id,
            ])
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .stdout(Stdio::null())
            .status()
    };
    let mut status = run(540)?;
    if !status.success()
        && root.join(format!("{}.writing", job.job_id)).exists()
        && start.elapsed() < Duration::from_secs(240)
    {
        // A preflight failure cannot start a second transaction. An admitted
        // transaction can retry its exact plan and original assertions once.
        let remaining = 540 - start.elapsed().as_secs();
        status = run(remaining)?;
    }
    if !status.success() {
        job.dirty = root.join(format!("{}.writing", job.job_id)).exists();
        return Err(invalid());
    }
    publish(job)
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
