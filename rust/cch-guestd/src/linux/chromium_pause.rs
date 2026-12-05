use std::{
    fs,
    future::Future,
    io::{self, Read},
    mem,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, MutexGuard},
    time::{Duration, Instant},
};

use serde_json::{Value, json};
use tokio::{sync::Mutex as AsyncMutex, task::JoinHandle, time::sleep};

use super::user::{GuestUser, Spawn, bounded_output};
use crate::{
    chromium_meta::{
        SINGLETON_ARTIFACTS, is_chromium_exe, is_wrapper_cmdline, parse_chromium_major,
        parse_status_real_uid,
    },
    protocol::{MAX_PAUSE_TTL_SECS, MIN_PAUSE_TTL_SECS},
};

pub const DEFAULT_PAUSE_TTL_SECS: u64 = 120;

const TERM_WAIT: Duration = Duration::from_secs(10);
const KILL_WAIT: Duration = Duration::from_secs(2);
const POLL_STEP: Duration = Duration::from_millis(100);
const QUIET_CHECKS: usize = 4;
const QUIET_STEP: Duration = Duration::from_millis(400);

/// Side effects on the guest user's Chromium, split out so the lease state machine is testable.
pub(crate) trait ChromiumHost: Send + Sync + 'static {
    fn resume_wrappers(&self);
    fn quiesce(&self) -> impl Future<Output = io::Result<()>> + Send;
    fn read_version(&self) -> impl Future<Output = io::Result<Option<String>>> + Send;
}

pub(crate) struct GuestChromium {
    user: Arc<GuestUser>,
}

#[derive(Default)]
struct PauseState {
    phase: PausePhase,
    next_gen: u64,
}

#[derive(Default)]
enum PausePhase {
    #[default]
    Idle,
    /// Chromium is being stopped: `open_url` and new pauses are refused, and no TTL runs yet.
    Pausing { generation: u64 },
    /// Chromium is quiet; the host holds `token` until it resumes or the TTL timer does.
    Active {
        token: String,
        generation: u64,
        timer: JoinHandle<()>,
    },
}

pub(crate) struct ChromiumPauseController<H: ChromiumHost = GuestChromium> {
    host: H,
    op_lock: AsyncMutex<()>,
    state: Mutex<PauseState>,
}

impl ChromiumPauseController {
    pub(crate) fn new(user: Arc<GuestUser>) -> Arc<Self> {
        let host = GuestChromium { user };
        // If a previous guestd exited while the cch-chromium loop was SIGSTOP'd, recover it immediately.
        host.resume_wrappers();
        Self::with_host(host)
    }
}

impl<H: ChromiumHost> ChromiumPauseController<H> {
    fn with_host(host: H) -> Arc<Self> {
        Arc::new(Self {
            host,
            op_lock: AsyncMutex::new(()),
            state: Mutex::new(PauseState::default()),
        })
    }

    fn state(&self) -> io::Result<MutexGuard<'_, PauseState>> {
        self.state
            .lock()
            .map_err(|_| io::Error::other("pause state lock poisoned"))
    }

    pub(crate) fn is_paused(&self) -> bool {
        self.state
            .lock()
            .map(|guard| !matches!(guard.phase, PausePhase::Idle))
            .unwrap_or(false)
    }

    /// Bumped whenever a pause starts, including one that later rolls back.
    pub(crate) fn generation(&self) -> u64 {
        self.state.lock().map(|guard| guard.next_gen).unwrap_or(0)
    }

    pub(crate) async fn pause(self: &Arc<Self>, ttl_secs: u64) -> io::Result<Value> {
        if !(MIN_PAUSE_TTL_SECS..=MAX_PAUSE_TTL_SECS).contains(&ttl_secs) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid chromium_pause ttl_secs",
            ));
        }
        self.pause_for(Duration::from_secs(ttl_secs)).await
    }

    async fn pause_for(self: &Arc<Self>, ttl: Duration) -> io::Result<Value> {
        // Refuse while another pause is quiescing instead of queueing behind it.
        if self.is_paused() {
            return Err(io::Error::other("browser_already_paused"));
        }
        let _op = self.op_lock.lock().await;
        let token = generate_lease_token()?;
        let generation = {
            let mut state = self.state()?;
            if !matches!(state.phase, PausePhase::Idle) {
                return Err(io::Error::other("browser_already_paused"));
            }
            state.next_gen = state.next_gen.wrapping_add(1);
            state.phase = PausePhase::Pausing {
                generation: state.next_gen,
            };
            state.next_gen
        };
        // Declared after `_op`, so a failed or dropped request rolls back before the next one runs.
        let mut rollback = PauseRollback {
            controller: self,
            generation,
            armed: true,
        };

        self.host.quiesce().await?;
        let version = self.host.read_version().await?;
        let major = version.as_deref().and_then(parse_chromium_major);

        {
            let mut state = self.state()?;
            // The TTL starts only now, so a slow quiesce cannot eat the host's backup window. Spawning
            // under the state lock keeps the timer from observing `Pausing` and never expiring.
            let timer = self.spawn_ttl_timer(generation, ttl);
            state.phase = PausePhase::Active {
                token: token.clone(),
                generation,
                timer,
            };
        }
        rollback.armed = false;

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
        let outcome = {
            let mut state = self.state()?;
            match &state.phase {
                PausePhase::Active { token, .. } if token == lease_token => {
                    if let PausePhase::Active { timer, .. } = mem::take(&mut state.phase) {
                        timer.abort();
                    }
                    Ok(())
                }
                // No lease left: still recover wrappers a crashed guestd or expired lease left stopped.
                PausePhase::Idle => Err(io::Error::other("lease_expired_or_invalid")),
                // A late or wrong token must never thaw Chromium inside the host's backup window.
                PausePhase::Pausing { .. } | PausePhase::Active { .. } => {
                    return Err(io::Error::other("lease_expired_or_invalid"));
                }
            }
        };
        self.host.resume_wrappers();
        outcome
    }

    fn spawn_ttl_timer(self: &Arc<Self>, generation: u64, ttl: Duration) -> JoinHandle<()> {
        let controller = Arc::clone(self);
        tokio::spawn(async move {
            sleep(ttl).await;
            let expired = match controller.state.lock() {
                Ok(mut state) => {
                    let current = matches!(
                        state.phase,
                        PausePhase::Active { generation: active, .. } if active == generation
                    );
                    if current {
                        state.phase = PausePhase::Idle;
                    }
                    current
                }
                Err(_) => true,
            };
            if expired {
                controller.host.resume_wrappers();
            }
        })
    }

    fn rollback(&self, generation: u64) {
        if let Ok(mut state) = self.state.lock()
            && matches!(
                state.phase,
                PausePhase::Pausing { generation: pausing } if pausing == generation
            )
        {
            state.phase = PausePhase::Idle;
        }
        self.host.resume_wrappers();
    }
}

struct PauseRollback<'a, H: ChromiumHost> {
    controller: &'a ChromiumPauseController<H>,
    generation: u64,
    armed: bool,
}

impl<H: ChromiumHost> Drop for PauseRollback<'_, H> {
    fn drop(&mut self) {
        if self.armed {
            self.controller.rollback(self.generation);
        }
    }
}

impl ChromiumHost for GuestChromium {
    fn resume_wrappers(&self) {
        resume_matching_wrappers(self.user.uid());
    }

    async fn quiesce(&self) -> io::Result<()> {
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

    async fn read_version(&self) -> io::Result<Option<String>> {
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

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    use tokio::{sync::Notify, time::timeout};

    use super::*;

    #[derive(Default)]
    struct Gate {
        entered: Notify,
        release: Notify,
    }

    #[derive(Default)]
    struct FakeHost {
        resumes: AtomicUsize,
        quiesce_delay: Duration,
        gate: Option<Arc<Gate>>,
        fail_quiesce: AtomicBool,
        fail_version: AtomicBool,
    }

    impl ChromiumHost for FakeHost {
        fn resume_wrappers(&self) {
            self.resumes.fetch_add(1, Ordering::SeqCst);
        }

        async fn quiesce(&self) -> io::Result<()> {
            if let Some(gate) = &self.gate {
                gate.entered.notify_one();
                gate.release.notified().await;
            }
            sleep(self.quiesce_delay).await;
            if self.fail_quiesce.load(Ordering::SeqCst) {
                return Err(io::Error::other("chromium processes did not exit"));
            }
            Ok(())
        }

        async fn read_version(&self) -> io::Result<Option<String>> {
            if self.fail_version.load(Ordering::SeqCst) {
                return Err(io::Error::other("dpkg-query failed"));
            }
            Ok(Some("146.0.7680.164-1~deb13u1".to_owned()))
        }
    }

    fn resumes(controller: &ChromiumPauseController<FakeHost>) -> usize {
        controller.host.resumes.load(Ordering::SeqCst)
    }

    fn token(lease: &Value) -> String {
        lease["lease_token"].as_str().unwrap().to_owned()
    }

    #[tokio::test]
    async fn wrong_token_resume_keeps_lease_and_does_not_resume_chromium() {
        let controller = ChromiumPauseController::with_host(FakeHost::default());
        let lease = controller.pause_for(Duration::from_secs(60)).await.unwrap();
        assert_eq!(lease["chromium_version"], "146.0.7680.164-1~deb13u1");
        assert_eq!(lease["chromium_major"], 146);

        let error = controller.resume("wrong-token").await.unwrap_err();
        assert_eq!(error.to_string(), "lease_expired_or_invalid");
        assert_eq!(
            resumes(&controller),
            0,
            "a stale token must not SIGCONT the wrappers"
        );
        assert!(controller.is_paused());

        controller.resume(&token(&lease)).await.unwrap();
        assert_eq!(resumes(&controller), 1);
        assert!(!controller.is_paused());
        assert!(controller.resume(&token(&lease)).await.is_err());
    }

    #[tokio::test]
    async fn pausing_blocks_open_url_and_rejects_concurrent_pause() {
        let gate = Arc::new(Gate::default());
        let controller = ChromiumPauseController::with_host(FakeHost {
            gate: Some(Arc::clone(&gate)),
            ..FakeHost::default()
        });
        let first = tokio::spawn({
            let controller = Arc::clone(&controller);
            async move { controller.pause_for(Duration::from_secs(60)).await }
        });
        gate.entered.notified().await;
        assert!(
            controller.is_paused(),
            "open_url must not start Chromium during quiesce"
        );

        let second = timeout(
            Duration::from_secs(1),
            controller.pause_for(Duration::from_secs(60)),
        )
        .await
        .expect("a concurrent pause must fail instead of queueing behind quiesce");
        assert_eq!(second.unwrap_err().to_string(), "browser_already_paused");

        let stale_resume = tokio::spawn({
            let controller = Arc::clone(&controller);
            async move { controller.resume("stale-token").await }
        });
        gate.release.notify_one();
        let lease = first.await.unwrap().unwrap();
        assert!(lease["lease_token"].is_string());
        let error = stale_resume.await.unwrap().unwrap_err();
        assert_eq!(error.to_string(), "lease_expired_or_invalid");
        assert!(controller.is_paused());
        assert_eq!(resumes(&controller), 0);
    }

    #[tokio::test]
    async fn lease_ttl_starts_after_quiesce_and_version_read() {
        let controller = ChromiumPauseController::with_host(FakeHost {
            quiesce_delay: Duration::from_millis(400),
            ..FakeHost::default()
        });
        let lease = controller
            .pause_for(Duration::from_millis(250))
            .await
            .unwrap();
        assert!(
            controller.is_paused(),
            "quiesce time must not consume the lease TTL"
        );
        assert_eq!(resumes(&controller), 0);

        sleep(Duration::from_millis(500)).await;
        assert!(!controller.is_paused());
        assert_eq!(resumes(&controller), 1);
        let error = controller.resume(&token(&lease)).await.unwrap_err();
        assert_eq!(error.to_string(), "lease_expired_or_invalid");
    }

    #[tokio::test]
    async fn failed_quiesce_or_version_read_rolls_back() {
        for fail_quiesce in [true, false] {
            let host = FakeHost::default();
            host.fail_quiesce.store(fail_quiesce, Ordering::SeqCst);
            host.fail_version.store(!fail_quiesce, Ordering::SeqCst);
            let controller = ChromiumPauseController::with_host(host);

            assert!(controller.pause_for(Duration::from_secs(60)).await.is_err());
            assert!(!controller.is_paused());
            assert_eq!(resumes(&controller), 1);

            controller.host.fail_quiesce.store(false, Ordering::SeqCst);
            controller.host.fail_version.store(false, Ordering::SeqCst);
            let lease = controller.pause_for(Duration::from_secs(60)).await.unwrap();
            controller.resume(&token(&lease)).await.unwrap();
        }
    }

    #[tokio::test]
    async fn cancelled_pause_rolls_back() {
        let gate = Arc::new(Gate::default());
        let controller = ChromiumPauseController::with_host(FakeHost {
            gate: Some(Arc::clone(&gate)),
            ..FakeHost::default()
        });
        let pause = tokio::spawn({
            let controller = Arc::clone(&controller);
            async move { controller.pause_for(Duration::from_secs(60)).await }
        });
        gate.entered.notified().await;
        pause.abort();
        assert!(pause.await.unwrap_err().is_cancelled());

        assert!(
            !controller.is_paused(),
            "a dropped request must not leave Chromium paused"
        );
        assert_eq!(resumes(&controller), 1);
    }

    #[tokio::test]
    async fn pause_ttl_bounds() {
        assert_eq!(MAX_PAUSE_TTL_SECS, 900);
        let controller = ChromiumPauseController::with_host(FakeHost::default());
        for ttl in [MIN_PAUSE_TTL_SECS - 1, MAX_PAUSE_TTL_SECS + 1] {
            let error = controller.pause(ttl).await.unwrap_err();
            assert_eq!(error.kind(), io::ErrorKind::InvalidInput);
        }
        assert!(!controller.is_paused());
        let lease = controller.pause(MAX_PAUSE_TTL_SECS).await.unwrap();
        controller.resume(&token(&lease)).await.unwrap();
    }
}
