use std::{
    fs,
    io::{self, Read},
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

use serde_json::{Value, json};
use tokio::{sync::Mutex as AsyncMutex, task::JoinHandle, time::sleep};

use super::user::{GuestUser, Spawn, bounded_output};
use crate::chromium_meta::{
    SINGLETON_ARTIFACTS, is_chromium_exe, is_wrapper_cmdline, parse_chromium_major,
    parse_status_real_uid,
};

pub const MIN_PAUSE_TTL_SECS: u64 = 10;
pub const MAX_PAUSE_TTL_SECS: u64 = 600;
pub const DEFAULT_PAUSE_TTL_SECS: u64 = 120;

const TERM_WAIT: Duration = Duration::from_secs(10);
const KILL_WAIT: Duration = Duration::from_secs(2);
const POLL_STEP: Duration = Duration::from_millis(100);
const QUIET_CHECKS: usize = 4;
const QUIET_STEP: Duration = Duration::from_millis(400);

#[derive(Default)]
struct PauseState {
    lease: Option<ActiveLease>,
    next_gen: u64,
}

struct ActiveLease {
    token: String,
    generation: u64,
    timer: JoinHandle<()>,
}

pub(crate) struct ChromiumPauseController {
    user: Arc<GuestUser>,
    op_lock: AsyncMutex<()>,
    state: Arc<Mutex<PauseState>>,
}

impl ChromiumPauseController {
    pub(crate) fn new(user: Arc<GuestUser>) -> Arc<Self> {
        let uid = user.uid();
        // If a previous guestd exited while the cch-chromium loop was SIGSTOP'd, recover it immediately.
        resume_matching_wrappers(uid);
        Arc::new(Self {
            user,
            op_lock: AsyncMutex::new(()),
            state: Arc::new(Mutex::new(PauseState::default())),
        })
    }

    pub(crate) fn is_paused(&self) -> bool {
        self.state
            .lock()
            .map(|guard| guard.lease.is_some())
            .unwrap_or(false)
    }

    pub(crate) async fn pause(self: &Arc<Self>, ttl_secs: u64) -> io::Result<Value> {
        if !(MIN_PAUSE_TTL_SECS..=MAX_PAUSE_TTL_SECS).contains(&ttl_secs) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid chromium_pause ttl_secs",
            ));
        }

        let _op = self.op_lock.lock().await;
        let generation = {
            let mut state = self
                .state
                .lock()
                .map_err(|_| io::Error::other("pause state lock poisoned"))?;
            if state.lease.is_some() {
                return Err(io::Error::other("browser_already_paused"));
            }
            state.next_gen = state.next_gen.wrapping_add(1);
            state.next_gen
        };

        let token = generate_lease_token()?;
        let lease_timer = self.spawn_ttl_timer(generation, ttl_secs);
        {
            let mut state = self
                .state
                .lock()
                .map_err(|_| io::Error::other("pause state lock poisoned"))?;
            state.lease = Some(ActiveLease {
                token: token.clone(),
                generation,
                timer: lease_timer,
            });
        }

        if let Err(error) = self.quiesce_chromium().await {
            self.rollback_lease(generation);
            return Err(error);
        }

        let version = match self.read_chromium_version().await {
            Ok(v) => v,
            Err(error) => {
                self.rollback_lease(generation);
                return Err(error);
            }
        };
        let major = version.as_deref().and_then(parse_chromium_major);

        Ok(json!({
            "lease_token": token,
            "chromium_version": version,
            "chromium_major": major,
        }))
    }

    pub(crate) async fn resume(&self, lease_token: &str) -> io::Result<()> {
        if lease_token.is_empty() || lease_token.len() > 128 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid lease_token",
            ));
        }

        let _op = self.op_lock.lock().await;
        let matched = {
            let mut state = self
                .state
                .lock()
                .map_err(|_| io::Error::other("pause state lock poisoned"))?;
            match state.lease.as_ref() {
                Some(active) if active.token == lease_token => {
                    let removed = state.lease.take().expect("lease just checked");
                    removed.timer.abort();
                    true
                }
                _ => false,
            }
        };

        resume_matching_wrappers(self.user.uid());

        if matched {
            Ok(())
        } else {
            Err(io::Error::other("lease_expired_or_invalid"))
        }
    }

    fn spawn_ttl_timer(self: &Arc<Self>, generation: u64, ttl_secs: u64) -> JoinHandle<()> {
        let controller = Arc::clone(self);
        tokio::spawn(async move {
            sleep(Duration::from_secs(ttl_secs)).await;
            let cleared = {
                let Ok(mut state) = controller.state.lock() else {
                    resume_matching_wrappers(controller.user.uid());
                    return;
                };
                if state
                    .lease
                    .as_ref()
                    .is_some_and(|active| active.generation == generation)
                {
                    state.lease = None;
                    true
                } else {
                    false
                }
            };
            if cleared {
                resume_matching_wrappers(controller.user.uid());
            }
        })
    }

    fn rollback_lease(&self, generation: u64) {
        if let Ok(mut state) = self.state.lock()
            && state
                .lease
                .as_ref()
                .is_some_and(|active| active.generation == generation)
            && let Some(active) = state.lease.take()
        {
            active.timer.abort();
        }
        resume_matching_wrappers(self.user.uid());
    }

    async fn quiesce_chromium(&self) -> io::Result<()> {
        let uid = self.user.uid();
        stop_matching_wrappers(uid);
        terminate_chromium_processes(uid).await?;

        for _ in 0..QUIET_CHECKS {
            sleep(QUIET_STEP).await;
            stop_matching_wrappers(uid);
            let stray = find_chromium_pids(uid);
            if !stray.is_empty() {
                terminate_chromium_processes(uid).await?;
                sleep(QUIET_STEP).await;
                if !find_chromium_pids(uid).is_empty() {
                    return Err(io::Error::other("chromium respawned during quiesce"));
                }
            }
        }

        clean_singleton_artifacts(&self.user.home, uid)?;
        tokio::task::spawn_blocking(|| {
            // SAFETY: sync() takes no arguments and flushes filesystem buffers before host backup reads files.
            unsafe { libc::sync() };
        })
        .await
        .map_err(io::Error::other)?;
        Ok(())
    }

    async fn read_chromium_version(&self) -> io::Result<Option<String>> {
        let mut command = self
            .user
            .command("/usr/bin/dpkg-query", Spawn::default())?;
        command.args(["-W", "-f=${Version}\n", "chromium"]);
        let Ok((status, output)) = bounded_output(command, 4096, Duration::from_secs(3)).await else {
            return Ok(None);
        };
        if !status.success() {
            return Ok(None);
        }
        let version = String::from_utf8_lossy(&output).trim().to_owned();
        Ok((!version.is_empty()).then_some(version))
    }
}

fn generate_lease_token() -> io::Result<String> {
    let mut bytes = [0u8; 16];
    let mut file = fs::File::open("/dev/urandom")?;
    file.read_exact(&mut bytes)?;
    let mut token = String::with_capacity(32);
    for b in bytes {
        use std::fmt::Write;
        let _ = write!(&mut token, "{b:02x}");
    }
    Ok(token)
}

fn send_signal(pid: i32, signal: libc::c_int) {
    if pid > 0 {
        // SAFETY: pid > 0 targets one specific PID, never a process group or all processes.
        unsafe {
            let _ = libc::kill(pid, signal);
        }
    }
}

fn stop_matching_wrappers(uid: u32) {
    for pid in find_wrapper_pids(uid) {
        send_signal(pid, libc::SIGSTOP);
    }
}

fn resume_matching_wrappers(uid: u32) {
    for pid in find_wrapper_pids(uid) {
        send_signal(pid, libc::SIGCONT);
    }
}

async fn terminate_chromium_processes(uid: u32) -> io::Result<()> {
    let initial = find_chromium_pids(uid);
    if initial.is_empty() {
        return Ok(());
    }
    for pid in initial {
        send_signal(pid, libc::SIGTERM);
    }
    let term_deadline = Instant::now() + TERM_WAIT;
    loop {
        let remaining = find_chromium_pids(uid);
        if remaining.is_empty() {
            return Ok(());
        }
        if Instant::now() >= term_deadline {
            for pid in remaining {
                send_signal(pid, libc::SIGKILL);
            }
            break;
        }
        sleep(POLL_STEP).await;
    }

    let kill_deadline = Instant::now() + KILL_WAIT;
    loop {
        if find_chromium_pids(uid).is_empty() {
            return Ok(());
        }
        if Instant::now() >= kill_deadline {
            return Err(io::Error::other("chromium processes did not exit"));
        }
        sleep(POLL_STEP).await;
    }
}

fn proc_entries_for_uid(target_uid: u32) -> Vec<(i32, PathBuf)> {
    let Ok(entries) = fs::read_dir("/proc") else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        if name_str.is_empty() || !name_str.bytes().all(|b| b.is_ascii_digit()) {
            continue;
        }
        let Ok(pid) = name_str.parse::<i32>() else {
            continue;
        };
        if pid <= 0 {
            continue;
        }
        let dir = entry.path();
        let Ok(status) = fs::read_to_string(dir.join("status")) else {
            continue;
        };
        if parse_status_real_uid(&status) == Some(target_uid) {
            out.push((pid, dir));
        }
    }
    out
}

fn find_wrapper_pids(target_uid: u32) -> Vec<i32> {
    let mut pids = Vec::new();
    for (pid, dir) in proc_entries_for_uid(target_uid) {
        let Ok(cmdline) = fs::read(dir.join("cmdline")) else {
            continue;
        };
        if is_wrapper_cmdline(&cmdline) {
            pids.push(pid);
        }
    }
    pids
}

fn find_chromium_pids(target_uid: u32) -> Vec<i32> {
    let mut pids = Vec::new();
    for (pid, dir) in proc_entries_for_uid(target_uid) {
        let Ok(exe) = fs::read_link(dir.join("exe")) else {
            continue;
        };
        if is_chromium_exe(&exe) {
            pids.push(pid);
        }
    }
    pids
}

fn clean_singleton_artifacts(home: &Path, uid: u32) -> io::Result<()> {
    let config_dir = home.join(".config");
    let chromium_dir = config_dir.join("chromium");
    for dir in [&config_dir, &chromium_dir] {
        match fs::symlink_metadata(dir) {
            Ok(meta) => {
                if !meta.file_type().is_dir() || meta.uid() != uid {
                    return Err(io::Error::new(
                        io::ErrorKind::PermissionDenied,
                        "unsafe chromium profile directory",
                    ));
                }
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
            Err(error) => return Err(error),
        }
    }

    for name in SINGLETON_ARTIFACTS {
        let target = chromium_dir.join(name);
        match fs::remove_file(&target) {
            Ok(()) => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
    }
    Ok(())
}
