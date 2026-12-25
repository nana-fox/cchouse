use std::{
    collections::BTreeSet,
    fs,
    future::Future,
    io::{self, Read},
    mem,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex, MutexGuard,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};

use serde_json::{Value, json};
use tokio::{sync::Mutex as AsyncMutex, task::JoinHandle, time::sleep};

use super::user::{GuestUser, Spawn, bounded_output};
use crate::{
    chromium_meta::{
        SINGLETON_ARTIFACTS, is_chromium_exe, is_chromium_main_cmdline, is_wrapper_cmdline,
        parse_chromium_major, parse_status_real_uid,
    },
    protocol::{MAX_PAUSE_TTL_SECS, MIN_PAUSE_TTL_SECS},
};

pub const DEFAULT_PAUSE_TTL_SECS: u64 = 120;

const POWEROFF_MARK_WAIT: Duration = Duration::from_millis(150);
const TERM_WAIT: Duration = Duration::from_secs(10);
const STRAGGLER_TERM_WAIT: Duration = Duration::from_millis(500);
const KILL_WAIT: Duration = Duration::from_secs(2);
// Include the helper TERM window in the existing 4.5s escalation budget now
// that rewritten helper titles are recognized and those helpers may still be alive.
const SHUTDOWN_TERM_WAIT: Duration = Duration::from_secs(4);
const SHUTDOWN_STRAGGLER_TERM_WAIT: Duration = Duration::from_millis(500);
const SHUTDOWN_KILL_WAIT: Duration = Duration::from_secs(1);
const ORPHAN_GRACE: Duration = Duration::from_millis(500);
const POLL_STEP: Duration = Duration::from_millis(100);
const QUIET_CHECKS: usize = 4;
const QUIET_STEP: Duration = Duration::from_millis(400);
/// Chromium's CommandStorageManager batches session commands every 2500ms; give a live browser
/// main one batch to persist recently opened or closed tabs before a pause.
const SESSION_FLUSH_WINDOW: Duration = Duration::from_millis(2600);

const PAUSE_TERMINATE_BUDGET: TerminateBudget = TerminateBudget {
    session_flush: SESSION_FLUSH_WINDOW,
    term_wait: TERM_WAIT,
    straggler_term_wait: STRAGGLER_TERM_WAIT,
    kill_wait: KILL_WAIT,
    orphan_grace: ORPHAN_GRACE,
    poll_step: POLL_STEP,
};

const SHUTDOWN_TERMINATE_BUDGET: TerminateBudget = TerminateBudget {
    // Chromium also receives logind's shutdown event directly. A wait here is already too late.
    session_flush: Duration::ZERO,
    term_wait: SHUTDOWN_TERM_WAIT,
    straggler_term_wait: SHUTDOWN_STRAGGLER_TERM_WAIT,
    kill_wait: SHUTDOWN_KILL_WAIT,
    orphan_grace: ORPHAN_GRACE,
    poll_step: POLL_STEP,
};

/// Side effects on the guest user's Chromium, split out so the lease state machine is testable.
pub(crate) trait ChromiumHost: Send + Sync + 'static {
    fn resume_wrappers(&self);
    /// Stop wrappers and signal the main process. True means a marker is pending.
    fn start_export_quit(&self) -> impl Future<Output = io::Result<bool>> + Send;
    fn finish_export_quit(&self, shutting_down: &AtomicBool) -> impl Future<Output = io::Result<()>> + Send;
    fn quiesce(&self, for_export: bool) -> impl Future<Output = io::Result<()>> + Send;
    fn shutdown_for_poweroff(&self) -> impl Future<Output = io::Result<()>> + Send;
    fn read_version(&self) -> impl Future<Output = io::Result<Option<String>>> + Send;
}

pub(crate) struct GuestChromium {
    user: Arc<GuestUser>,
    poweroff_restore_pending: AtomicBool,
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
    shutting_down: AtomicBool,
}

impl ChromiumPauseController {
    pub(crate) fn new(user: Arc<GuestUser>) -> Arc<Self> {
        let host = GuestChromium {
            user,
            poweroff_restore_pending: AtomicBool::new(false),
        };
        // If a previous guestd exited while the cch-chromium loop was SIGSTOP'd, recover it immediately.
        host.resume_wrappers();
        Self::with_host(host)
    }

    /// Must run before ACPI. Once logind signals SessionEnding, Chromium can exit
    /// without waiting for the network process to commit pending cookies.
    pub(crate) async fn prepare_poweroff(&self, window_open: bool) -> io::Result<()> {
        let _op = self.op_lock.try_lock().map_err(|_| io::Error::other("browser busy"))?;
        if self.is_paused() || self.shutting_down.swap(true, Ordering::AcqRel) {
            return Err(io::Error::other("browser busy"));
        }
        let deadline = Instant::now() + Duration::from_millis(2800);
        self.host.stop_restore_wrappers()?;
        let ops = LinuxProcessOps { uid: self.host.user.uid() };
        if signal_for_poweroff(&ops, window_open).await? {
            // Older disks have no logind inhibitor. Finish here whenever possible,
            // leaving only slow exits to the inhibitor on newer disks.
            // Never turn a user-initiated last-window close or a wrapper
            // restart in progress into a request to reopen the old session.
            self.host.poweroff_restore_pending.store(window_open, Ordering::Release);
            // The host starts this request when it revokes network access.
            // Keep room for the marker and reply inside its 2.6 + 0.5 s limit.
            self.host.wait_for_exit(deadline.saturating_duration_since(Instant::now())).await?;
            if take_restore(&self.host.poweroff_restore_pending, Ok(BrowserExit::Unforced))? {
                self.host.mark_restore(POWEROFF_MARK_WAIT).await;
            }
        }
        Ok(())
    }
}

impl<H: ChromiumHost> ChromiumPauseController<H> {
    pub(super) fn with_host(host: H) -> Arc<Self> {
        Arc::new(Self {
            host,
            op_lock: AsyncMutex::new(()),
            state: Mutex::new(PauseState::default()),
            shutting_down: AtomicBool::new(false),
        })
    }

    fn state(&self) -> io::Result<MutexGuard<'_, PauseState>> {
        self.state
            .lock()
            .map_err(|_| io::Error::other("pause state lock poisoned"))
    }

    pub(crate) fn is_paused(&self) -> bool {
        if self.shutting_down.load(Ordering::Acquire) {
            return true;
        }
        self.state
            .lock()
            .map(|guard| !matches!(guard.phase, PausePhase::Idle))
            .unwrap_or(false)
    }

    /// Stops `cch-chromium` wrappers and gracefully shuts down Chromium for VM ACPI poweroff with
    /// a bounded wait that fits inside systemd-logind's 8s shutdown inhibitor delay.
    pub(crate) async fn shutdown_for_poweroff(&self) -> io::Result<()> {
        self.shutting_down.store(true, Ordering::Release);
        if let Ok(mut state) = self.state.lock()
            && let PausePhase::Active { timer, .. } = mem::take(&mut state.phase)
        {
            timer.abort();
        }
        self.host.shutdown_for_poweroff().await
    }

    /// Bumped whenever a pause starts, including one that later rolls back.
    pub(crate) fn generation(&self) -> u64 {
        self.state.lock().map(|guard| guard.next_gen).unwrap_or(0)
    }

    pub(crate) async fn pause(self: &Arc<Self>, ttl_secs: u64, for_export: bool) -> io::Result<Value> {
        if !(MIN_PAUSE_TTL_SECS..=MAX_PAUSE_TTL_SECS).contains(&ttl_secs) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid chromium_pause ttl_secs",
            ));
        }
        self.pause_for(Duration::from_secs(ttl_secs), for_export).await
    }

    async fn pause_for(self: &Arc<Self>, ttl: Duration, for_export: bool) -> io::Result<Value> {
        // Refuse while another pause is quiescing or shutdown is underway instead of queueing.
        if self.is_paused() {
            return Err(io::Error::other("browser_already_paused"));
        }
        let _op = self.op_lock.lock().await;
        let token = generate_lease_token()?;
        let generation = {
            let mut state = self.state()?;
            if self.shutting_down.load(Ordering::Acquire)
                || !matches!(state.phase, PausePhase::Idle)
            {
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
            controller: Arc::clone(self),
            generation,
            armed: true,
        };

        if for_export && self.host.start_export_quit().await.map_err(|_| export_refused())? {
            // After HUP the browser may exit even if the channel disappears.
            // Keep the rollback guard in the bounded exit/marker task. Dropping
            // the handle then rolls back *after* that task, never issuing a lease.
            rollback = tokio::spawn(async move {
                let controller = &rollback.controller;
                controller.host.finish_export_quit(&controller.shutting_down).await?;
                Ok::<_, io::Error>(rollback)
            })
            .await
            .map_err(io::Error::other)?
            .map_err(|_| export_refused())?;
        }
        if let Err(error) = self.host.quiesce(for_export).await {
            if for_export {
                // Only acknowledge a refused export before a lease exists. Drop
                // the rollback guard first so the wrapper is free to run again.
                drop(rollback);
                return Err(export_refused());
            }
            return Err(error);
        }
        let version = self.host.read_version().await?;
        let major = version.as_deref().and_then(parse_chromium_major);

        {
            let mut state = self.state()?;
            if self.shutting_down.load(Ordering::Acquire) {
                return Err(io::Error::other("browser_already_paused"));
            }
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
        if self.shutting_down.load(Ordering::Acquire) {
            return Err(io::Error::other("lease_expired_or_invalid"));
        }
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
        if !self.shutting_down.load(Ordering::Acquire) {
            self.host.resume_wrappers();
        }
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
            if expired && !controller.shutting_down.load(Ordering::Acquire) {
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
            // On disconnect the request's operation lock may already be gone.
            // Keep admission closed until the wrappers have been resumed.
            if !self.shutting_down.load(Ordering::Acquire) {
                self.host.resume_wrappers();
            }
            state.phase = PausePhase::Idle;
        }
    }
}

fn export_refused() -> io::Error {
    io::Error::other("chromium_export_refused")
}

struct PauseRollback<H: ChromiumHost> {
    controller: Arc<ChromiumPauseController<H>>,
    generation: u64,
    armed: bool,
}

impl<H: ChromiumHost> Drop for PauseRollback<H> {
    fn drop(&mut self) {
        if self.armed {
            self.controller.rollback(self.generation);
        }
    }
}

impl GuestChromium {
    fn stop_restore_wrappers(&self) -> io::Result<()> {
        let uid = self.user.uid();
        let wrappers = find_wrapper_pids(uid);
        // A disk refresh does not upgrade a wrapper that was already running.
        if !can_restore(&wrappers) {
            return Err(io::Error::other("controlled browser restore unavailable"));
        }
        for pid in wrappers {
            if !send_signal(pid, libc::SIGSTOP) {
                return Err(io::Error::other("chromium wrapper exited"));
            }
        }
        Ok(())
    }

    async fn wait_for_exit(&self, wait: Duration) -> io::Result<()> {
        let deadline = Instant::now() + wait;
        while !find_chromium_processes(self.user.uid()).is_empty() {
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return Err(io::Error::other("chromium quit timed out"));
            }
            sleep(remaining.min(Duration::from_millis(20))).await;
        }
        Ok(())
    }

    async fn mark_restore(&self, wait: Duration) {
        // Created unprivileged, outside Chromium and the logical backup.
        // Missing the marker costs tabs, not the cookie flush.
        if let Ok(mut mark) = self.user.command("/usr/bin/mkdir", Spawn::default()) {
            mark.args(["-m", "700", ".cch-restore-session"]);
            if bounded_output(mark, 256, wait).await.is_ok_and(|(status, _)| status.success()) {
                return;
            }
        }
        eprintln!("cch-guestd: could not mark Chromium session for restore");
    }
}

// The first completed exit check consumes the request, including on failed
// shutdown cleanup. A retry after SIGKILL must not certify an ordinary quit.
fn take_restore(pending: &AtomicBool, exit: io::Result<BrowserExit>) -> io::Result<bool> {
    let requested = pending.swap(false, Ordering::AcqRel);
    Ok(exit? == BrowserExit::Unforced && requested)
}

fn take_export_restore(
    pending: &AtomicBool,
    shutting_down: bool,
    exit: io::Result<()>,
) -> io::Result<bool> {
    // Once shutdown has begun, the inhibitor owns the pending marker.
    // It can distinguish a graceful exit from its own SIGKILL.
    if shutting_down {
        return exit.map(|()| false);
    }
    take_restore(pending, exit.map(|()| BrowserExit::Unforced))
}

fn can_restore(wrappers: &[i32]) -> bool {
    !wrappers.is_empty() && wrappers.iter().all(|pid| {
        fs::read(format!("/proc/{pid}/cmdline")).is_ok_and(|cmd| supports_restore(&cmd))
    })
}

fn supports_restore(cmdline: &[u8]) -> bool {
    is_wrapper_cmdline(cmdline) && cmdline.split(|&b| b == 0).nth(2) == Some(b"--controlled-restore")
}

async fn signal_for_poweroff(ops: &impl ProcessOps, window_open: bool) -> io::Result<bool> {
    let first = signal_main(ops);
    if window_open || matches!(first, Ok(true)) {
        return first;
    }
    // The user may have closed the last window just as the wrapper launched
    // about:blank. Give that process one chance to install its HUP handler.
    // Otherwise logind can turn this into SessionEnded and reopen the closed
    // session. The wrapper is stopped, and we never retry a delivered signal.
    sleep(Duration::from_millis(500)).await;
    signal_main(ops)
}

/// A normal quit flushes NetworkService. Never send HUP to helpers, or
/// arrange a restore when there was no browser to close.
fn signal_main(ops: &impl ProcessOps) -> io::Result<bool> {
    let procs = ops.list();
    if procs.is_empty() {
        return Ok(false);
    }
    let mut mains = procs.iter().filter(|proc| proc.is_main);
    let Some(main) = mains.next() else {
        return Err(io::Error::other("missing chromium main"));
    };
    if mains.next().is_some() {
        return Err(io::Error::other("ambiguous chromium main"));
    }
    if !ops.signal(main.pid, libc::SIGHUP) {
        return Err(io::Error::other("chromium main already exited"));
    }
    Ok(true)
}

impl ChromiumHost for GuestChromium {
    fn resume_wrappers(&self) {
        resume_matching_wrappers(self.user.uid());
    }

    async fn start_export_quit(&self) -> io::Result<bool> {
        let uid = self.user.uid();
        stop_matching_wrappers(uid);
        if find_chromium_processes(uid).is_empty() {
            return Ok(false);
        }
        sleep(SESSION_FLUSH_WINDOW).await;
        let restore = can_restore(&find_wrapper_pids(uid));
        if !signal_main(&LinuxProcessOps { uid })? {
            return Ok(false);
        }
        // Older wrappers cannot consume a marker. Still require a clean exit.
        if restore {
            self.poweroff_restore_pending.store(true, Ordering::Release);
        } else {
            self.wait_for_exit(TERM_WAIT).await?;
        }
        Ok(restore)
    }

    async fn finish_export_quit(&self, shutting_down: &AtomicBool) -> io::Result<()> {
        let exit = self.wait_for_exit(TERM_WAIT).await;
        if take_export_restore(
            &self.poweroff_restore_pending,
            shutting_down.load(Ordering::Acquire),
            exit,
        )? {
            self.mark_restore(Duration::from_secs(1)).await;
        }
        Ok(())
    }

    async fn quiesce(&self, for_export: bool) -> io::Result<()> {
        let uid = self.user.uid();
        if !for_export {
            stop_matching_wrappers(uid);
            terminate_chromium_processes(uid, PAUSE_TERMINATE_BUDGET).await?;
        }

        for _ in 0..QUIET_CHECKS {
            sleep(QUIET_STEP).await;
            stop_matching_wrappers(uid);
            let stray = find_chromium_processes(uid);
            if !stray.is_empty() {
                // A respawn during an active lease cannot have accepted browser input.
                terminate_chromium_processes(
                    uid,
                    TerminateBudget {
                        session_flush: Duration::ZERO,
                        ..PAUSE_TERMINATE_BUDGET
                    },
                )
                .await?;
                sleep(QUIET_STEP).await;
                if !find_chromium_processes(uid).is_empty() {
                    return Err(io::Error::other("chromium respawned during quiesce"));
                }
            }
        }

        clean_singleton_artifacts(&self.user.home, uid)?;
        sync_filesystem().await
    }

    async fn shutdown_for_poweroff(&self) -> io::Result<()> {
        let uid = self.user.uid();
        stop_matching_wrappers(uid);
        let exit = terminate_chromium_processes(uid, SHUTDOWN_TERMINATE_BUDGET).await;
        stop_matching_wrappers(uid);
        if take_restore(&self.poweroff_restore_pending, exit)? {
            self.mark_restore(POWEROFF_MARK_WAIT).await;
        }
        sync_filesystem().await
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

fn send_signal(pid: i32, signal: libc::c_int) -> bool {
    // SAFETY: pid > 0 targets one specific PID, never a process group or all processes.
    pid > 0 && unsafe { libc::kill(pid, signal) == 0 }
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

async fn sync_filesystem() -> io::Result<()> {
    tokio::task::spawn_blocking(|| {
        // SAFETY: sync() takes no arguments and flushes dirty ext4 buffers before backup or poweroff.
        unsafe { libc::sync() };
    })
    .await
    .map_err(io::Error::other)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct ChromiumPid {
    pid: i32,
    is_main: bool,
}

#[derive(Clone, Copy, Debug)]
struct TerminateBudget {
    /// Wait this long for a live browser main to persist session state before SIGTERM.
    session_flush: Duration,
    term_wait: Duration,
    straggler_term_wait: Duration,
    kill_wait: Duration,
    orphan_grace: Duration,
    poll_step: Duration,
}

trait ProcessOps {
    fn list(&self) -> Vec<ChromiumPid>;
    fn signal(&self, pid: i32, signal: libc::c_int) -> bool;
}

fn catches_hup(status: &str) -> bool {
    status.lines().find_map(|line| line.strip_prefix("SigCgt:"))
        .and_then(|mask| u64::from_str_radix(mask.trim(), 16).ok())
        .is_some_and(|mask| mask & 1 != 0)
}

struct LinuxProcessOps {
    uid: u32,
}

impl ProcessOps for LinuxProcessOps {
    fn list(&self) -> Vec<ChromiumPid> {
        find_chromium_processes(self.uid)
    }

    fn signal(&self, pid: i32, signal: libc::c_int) -> bool {
        // Chromium resets its one-shot handler even when a user cancels
        // quitting. A second HUP would kill the browser without saving.
        if signal == libc::SIGHUP && !fs::read_to_string(format!("/proc/{pid}/status"))
            .is_ok_and(|status| catches_hup(&status))
        {
            return false;
        }
        send_signal(pid, signal)
    }
}

#[derive(Debug, Eq, PartialEq)]
enum BrowserExit {
    Unforced,
    Killed,
}

async fn terminate_chromium_processes(uid: u32, budget: TerminateBudget) -> io::Result<BrowserExit> {
    let ops = LinuxProcessOps { uid };
    terminate_chromium_processes_with(&ops, budget).await
}

async fn terminate_chromium_processes_with<O: ProcessOps>(
    ops: &O,
    budget: TerminateBudget,
) -> io::Result<BrowserExit> {
    let mut initial = ops.list();
    if initial.is_empty() {
        return Ok(BrowserExit::Unforced);
    }
    let started = Instant::now();
    while !budget.session_flush.is_zero() && initial.iter().any(|proc| proc.is_main) {
        let remaining = budget.session_flush.saturating_sub(started.elapsed());
        if remaining.is_zero() {
            break;
        }
        sleep(budget.poll_step.min(remaining)).await;
        // Never signal PIDs observed before the wait.
        initial = ops.list();
        if initial.is_empty() {
            return Ok(BrowserExit::Unforced);
        }
    }

    let mut termed_pids = BTreeSet::new();
    let mains: Vec<i32> = initial
        .iter()
        .filter(|proc| proc.is_main)
        .map(|proc| proc.pid)
        .collect();
    let mut stragglers_termed = false;

    if !mains.is_empty() {
        // Best effort: after HUP the signal thread may already be gone.
        // logind also requests shutdown; keep the hard kill deadline below.
        for pid in mains {
            ops.signal(pid, libc::SIGTERM);
            termed_pids.insert(pid);
        }
    } else {
        // No browser main process exists (orphaned helpers only): signal helpers directly.
        for proc in &initial {
            ops.signal(proc.pid, libc::SIGTERM);
            termed_pids.insert(proc.pid);
        }
        stragglers_termed = true;
    }

    let term_deadline = Instant::now() + budget.term_wait;
    let mut orphan_since: Option<Instant> = None;
    loop {
        let remaining = ops.list();
        if remaining.is_empty() {
            return Ok(BrowserExit::Unforced);
        }
        let now = Instant::now();
        let mut has_main = false;
        for proc in &remaining {
            if proc.is_main {
                has_main = true;
                if termed_pids.insert(proc.pid) {
                    ops.signal(proc.pid, libc::SIGTERM);
                }
            }
        }
        if !stragglers_termed {
            if !has_main {
                let since = *orphan_since.get_or_insert(now);
                if now.saturating_duration_since(since) >= budget.orphan_grace {
                    for proc in &remaining {
                        if termed_pids.insert(proc.pid) {
                            ops.signal(proc.pid, libc::SIGTERM);
                        }
                    }
                    stragglers_termed = true;
                }
            } else {
                orphan_since = None;
            }
        }
        if now >= term_deadline {
            break;
        }
        sleep(budget.poll_step.min(term_deadline.saturating_duration_since(now))).await;
    }

    let remaining = ops.list();
    if remaining.is_empty() {
        return Ok(BrowserExit::Unforced);
    }

    // Timeout escalation: give untargeted helper stragglers a brief SIGTERM window before SIGKILL.
    if !stragglers_termed && !budget.straggler_term_wait.is_zero() {
        let mut escalated = false;
        for proc in &remaining {
            if termed_pids.insert(proc.pid) {
                ops.signal(proc.pid, libc::SIGTERM);
                escalated = true;
            }
        }
        if escalated {
            let straggler_deadline = Instant::now() + budget.straggler_term_wait;
            loop {
                if ops.list().is_empty() {
                    return Ok(BrowserExit::Unforced);
                }
                let now = Instant::now();
                if now >= straggler_deadline {
                    break;
                }
                sleep(
                    budget
                        .poll_step
                        .min(straggler_deadline.saturating_duration_since(now)),
                )
                .await;
            }
        }
    }

    let remaining = ops.list();
    if remaining.is_empty() {
        return Ok(BrowserExit::Unforced);
    }
    for proc in remaining {
        ops.signal(proc.pid, libc::SIGKILL);
    }

    let kill_deadline = Instant::now() + budget.kill_wait;
    loop {
        if ops.list().is_empty() {
            return Ok(BrowserExit::Killed);
        }
        let now = Instant::now();
        if now >= kill_deadline {
            return Err(io::Error::other("chromium processes did not exit"));
        }
        sleep(budget.poll_step.min(kill_deadline.saturating_duration_since(now))).await;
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

fn find_chromium_processes(target_uid: u32) -> Vec<ChromiumPid> {
    let mut pids = Vec::new();
    for (pid, dir) in proc_entries_for_uid(target_uid) {
        let Ok(exe) = fs::read_link(dir.join("exe")) else {
            continue;
        };
        if !is_chromium_exe(&exe) {
            continue;
        }
        let is_main = fs::read(dir.join("cmdline"))
            .is_ok_and(|cmdline| is_chromium_main_cmdline(&cmdline));
        pids.push(ChromiumPid { pid, is_main });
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

    #[test]
    fn never_send_hup_without_a_live_handler() {
        assert!(catches_hup("State: S\nSigCgt:\t00000001418144ff\n"));
        assert!(!catches_hup("SigCgt:\t00000001418144fe"));
        assert!(!catches_hup("SigCgt: invalid"));
        assert!(!catches_hup("SigIgn: 1"));
    }

    #[test]
    fn controlled_restore_is_consumed_once_even_without_a_shutdown_listener() {
        let pending = AtomicBool::new(false);
        let normal = || take_restore(&pending, Ok(BrowserExit::Unforced)).unwrap();
        assert!(!normal());
        pending.store(true, Ordering::Release);
        assert!(normal()); // preparation finished before ACPI
        assert!(!normal()); // later inhibitor
        pending.store(true, Ordering::Release);
        // Preparation timed out, leaving cleanup to the inhibitor.
        assert!(normal());
        pending.store(true, Ordering::Release);
        assert!(!take_restore(&pending, Ok(BrowserExit::Killed)).unwrap());
        assert!(!normal());
        pending.store(true, Ordering::Release);
        assert!(take_restore(&pending, Err(io::Error::other("still alive"))).is_err());
        assert!(!normal());
    }

    #[test]
    fn shutdown_takes_over_export_after_disconnect_and_never_marks_a_kill() {
        let pending = AtomicBool::new(true);
        // Both waiters see the process disappear. Only the shutdown path
        // knows whether it had to send SIGKILL.
        for (exit, expected) in [(BrowserExit::Killed, false), (BrowserExit::Unforced, true)] {
            pending.store(true, Ordering::Release);
            assert!(!take_export_restore(&pending, true, Ok(())).unwrap());
            assert_eq!(take_restore(&pending, Ok(exit)).unwrap(), expected);
            assert!(!take_export_restore(&pending, true, Ok(())).unwrap());
        }
        pending.store(true, Ordering::Release);
        assert!(take_export_restore(&pending, false, Ok(())).unwrap());
        assert!(!take_restore(&pending, Ok(BrowserExit::Unforced)).unwrap());
        pending.store(true, Ordering::Release);
        assert!(take_export_restore(&pending, false, Err(io::Error::other("timeout"))).is_err());
        assert!(!take_restore(&pending, Ok(BrowserExit::Unforced)).unwrap());
    }

    #[derive(Default)]
    struct Gate {
        entered: Notify,
        release: Notify,
    }

    #[derive(Default)]
    struct FakeHost {
        exporting: AtomicBool,
        resumes: AtomicUsize,
        shutdowns: AtomicUsize,
        quiesce_delay: Duration,
        gate: Option<Arc<Gate>>,
        fail_quiesce: AtomicBool,
        fail_version: AtomicBool,
    }

    impl ChromiumHost for FakeHost {
        fn resume_wrappers(&self) {
            self.resumes.fetch_add(1, Ordering::SeqCst);
        }

        async fn start_export_quit(&self) -> io::Result<bool> {
            Ok(false)
        }

        async fn finish_export_quit(&self, _: &AtomicBool) -> io::Result<()> {
            unreachable!()
        }

        async fn quiesce(&self, for_export: bool) -> io::Result<()> {
            self.exporting.store(for_export, Ordering::SeqCst);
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

        async fn shutdown_for_poweroff(&self) -> io::Result<()> {
            self.shutdowns.fetch_add(1, Ordering::SeqCst);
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
        let lease = controller.pause_for(Duration::from_secs(60), false).await.unwrap();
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
            async move { controller.pause_for(Duration::from_secs(60), false).await }
        });
        gate.entered.notified().await;
        assert!(
            controller.is_paused(),
            "open_url must not start Chromium during quiesce"
        );

        let second = timeout(
            Duration::from_secs(1),
            controller.pause_for(Duration::from_secs(60), false),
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
            .pause_for(Duration::from_millis(250), false)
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

            assert!(controller.pause_for(Duration::from_secs(60), false).await.is_err());
            assert!(!controller.is_paused());
            assert_eq!(resumes(&controller), 1);

            controller.host.fail_quiesce.store(false, Ordering::SeqCst);
            controller.host.fail_version.store(false, Ordering::SeqCst);
            let lease = controller.pause_for(Duration::from_secs(60), false).await.unwrap();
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
            async move { controller.pause_for(Duration::from_secs(60), false).await }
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
    async fn export_uses_clean_quit_and_rolls_back_without_issuing_a_lease_on_failure() {
        let controller = ChromiumPauseController::with_host(FakeHost::default());
        controller.host.fail_quiesce.store(true, Ordering::SeqCst);
        let error = controller.pause(120, true).await.unwrap_err();
        assert_eq!(error.to_string(), "chromium_export_refused");
        assert!(controller.host.exporting.load(Ordering::SeqCst));
        assert!(!controller.is_paused());
        assert_eq!(resumes(&controller), 1);

        controller.host.fail_quiesce.store(false, Ordering::SeqCst);
        let lease = controller.pause(120, false).await.unwrap();
        assert!(!controller.host.exporting.load(Ordering::SeqCst));
        controller.resume(&token(&lease)).await.unwrap();
        assert_eq!(resumes(&controller), 2);
    }

    #[tokio::test]
    async fn pause_ttl_bounds() {
        assert_eq!(MAX_PAUSE_TTL_SECS, 900);
        let controller = ChromiumPauseController::with_host(FakeHost::default());
        for ttl in [MIN_PAUSE_TTL_SECS - 1, MAX_PAUSE_TTL_SECS + 1] {
            let error = controller.pause(ttl, false).await.unwrap_err();
            assert_eq!(error.kind(), io::ErrorKind::InvalidInput);
        }
        assert!(!controller.is_paused());
        let lease = controller.pause(MAX_PAUSE_TTL_SECS, false).await.unwrap();
        controller.resume(&token(&lease)).await.unwrap();
    }

    #[tokio::test]
    async fn poweroff_shutdown_keeps_paused_blocks_new_leases_and_never_resumes_wrappers() {
        let controller = ChromiumPauseController::with_host(FakeHost::default());
        let lease = controller
            .pause_for(Duration::from_millis(80), false)
            .await
            .unwrap();
        controller.shutdown_for_poweroff().await.unwrap();
        assert_eq!(controller.host.shutdowns.load(Ordering::SeqCst), 1);
        assert!(controller.is_paused());
        assert!(controller.pause_for(Duration::from_secs(60), false).await.is_err());
        assert!(controller.resume(&token(&lease)).await.is_err());
        sleep(Duration::from_millis(150)).await;
        assert_eq!(
            resumes(&controller),
            0,
            "expired backup lease TTL must not SIGCONT wrappers during VM poweroff"
        );
    }

    type SignalHandler = Box<dyn Fn(&mut Vec<ChromiumPid>, i32, libc::c_int) + Send + Sync>;

    struct FakeProcessTable {
        procs: Mutex<Vec<ChromiumPid>>,
        signals: Mutex<Vec<(i32, libc::c_int)>>,
        on_signal: SignalHandler,
    }

    impl FakeProcessTable {
        fn new(
            procs: Vec<ChromiumPid>,
            on_signal: impl Fn(&mut Vec<ChromiumPid>, i32, libc::c_int) + Send + Sync + 'static,
        ) -> Self {
            Self {
                procs: Mutex::new(procs),
                signals: Mutex::new(Vec::new()),
                on_signal: Box::new(on_signal),
            }
        }

        fn signals(&self) -> Vec<(i32, libc::c_int)> {
            self.signals.lock().unwrap().clone()
        }
    }

    impl ProcessOps for FakeProcessTable {
        fn list(&self) -> Vec<ChromiumPid> {
            self.procs.lock().unwrap().clone()
        }

        fn signal(&self, pid: i32, signal: libc::c_int) -> bool {
            self.signals.lock().unwrap().push((pid, signal));
            let mut procs = self.procs.lock().unwrap();
            (self.on_signal)(&mut procs, pid, signal);
            true
        }
    }

    #[tokio::test]
    async fn poweroff_rechecks_a_starting_blank_browser_without_repeating_a_delivered_hup() {
        let table = FakeProcessTable::new(vec![], |_, _, _| {});
        let quit = signal_for_poweroff(&table, false);
        tokio::pin!(quit);
        tokio::select! {
            _ = &mut quit => panic!("missed a wrapper restart"),
            () = tokio::task::yield_now() => {}
        }
        table.procs.lock().unwrap().push(ChromiumPid { pid: 21, is_main: true });
        assert!(quit.await.unwrap());
        assert_eq!(table.signals(), [(21, libc::SIGHUP)]);

        let ready = FakeProcessTable::new(vec![ChromiumPid { pid: 22, is_main: true }], |_, _, _| {});
        assert!(signal_for_poweroff(&ready, false).await.unwrap());
        assert_eq!(ready.signals(), [(22, libc::SIGHUP)]);
    }

    #[test]
    fn controlled_quit_requires_new_wrapper_and_a_single_main() {
        let old = b"/bin/sh\0/usr/local/bin/cch-chromium\0";
        assert!(!supports_restore(old));
        assert!(supports_restore(b"/bin/sh\0/usr/local/bin/cch-chromium\0--controlled-restore\0"));
        let main = ChromiumPid { pid: 10, is_main: true };
        let helper = ChromiumPid { pid: 11, is_main: false };
        let table = FakeProcessTable::new(vec![helper, main], |procs, _, _| procs.clear());
        assert!(signal_main(&table).unwrap());
        assert_eq!(table.signals(), [(10, libc::SIGHUP)]);
        assert!(!signal_main(&table).unwrap());
        for procs in [vec![helper], vec![main, main]] {
            let ambiguous = FakeProcessTable::new(procs, |_, _, _| {});
            assert!(signal_main(&ambiguous).is_err());
            assert!(ambiguous.signals().is_empty());
        }
    }

    const FAST_BUDGET: TerminateBudget = TerminateBudget {
        session_flush: Duration::ZERO,
        term_wait: Duration::from_millis(120),
        straggler_term_wait: Duration::from_millis(60),
        kill_wait: Duration::from_millis(100),
        orphan_grace: Duration::from_millis(40),
        poll_step: Duration::from_millis(10),
    };

    #[tokio::test]
    async fn browser_first_sigterm_targets_only_main_process_and_lets_helpers_flush() {
        let table = FakeProcessTable::new(
            vec![
                ChromiumPid {
                    pid: 100,
                    is_main: true,
                },
                ChromiumPid {
                    pid: 101,
                    is_main: false,
                },
                ChromiumPid {
                    pid: 102,
                    is_main: false,
                },
            ],
            |procs, pid, sig| {
                if pid == 100 && sig == libc::SIGTERM {
                    // Browser main cleanly flushes NetworkService and exits with its helpers.
                    procs.clear();
                }
            },
        );
        terminate_chromium_processes_with(&table, FAST_BUDGET)
            .await
            .unwrap();
        assert_eq!(table.signals(), vec![(100, libc::SIGTERM)]);
    }

    #[tokio::test]
    async fn orphaned_helper_escalates_sigterm_after_main_exits_and_grace_expires() {
        let table = FakeProcessTable::new(
            vec![
                ChromiumPid {
                    pid: 200,
                    is_main: true,
                },
                ChromiumPid {
                    pid: 201,
                    is_main: false,
                },
            ],
            |procs, pid, sig| {
                if sig == libc::SIGTERM {
                    procs.retain(|p| p.pid != pid);
                }
            },
        );
        terminate_chromium_processes_with(&table, FAST_BUDGET)
            .await
            .unwrap();
        assert_eq!(
            table.signals(),
            vec![(200, libc::SIGTERM), (201, libc::SIGTERM)]
        );
    }

    #[tokio::test]
    async fn hung_processes_escalate_to_straggler_sigterm_then_sigkill_on_timeout() {
        let table = FakeProcessTable::new(
            vec![
                ChromiumPid {
                    pid: 300,
                    is_main: true,
                },
                ChromiumPid {
                    pid: 301,
                    is_main: false,
                },
            ],
            |procs, pid, sig| {
                if sig == libc::SIGKILL {
                    procs.retain(|p| p.pid != pid);
                }
            },
        );
        let exit = terminate_chromium_processes_with(&table, FAST_BUDGET).await.unwrap();
        assert_eq!(exit, BrowserExit::Killed);
        assert_eq!(
            table.signals(),
            vec![
                (300, libc::SIGTERM),
                (301, libc::SIGTERM),
                (300, libc::SIGKILL),
                (301, libc::SIGKILL),
            ]
        );
    }

    #[tokio::test]
    async fn helper_only_stragglers_receive_sigterm_immediately() {
        let table = FakeProcessTable::new(
            vec![
                ChromiumPid {
                    pid: 401,
                    is_main: false,
                },
                ChromiumPid {
                    pid: 402,
                    is_main: false,
                },
            ],
            |procs, pid, sig| {
                if sig == libc::SIGTERM {
                    procs.retain(|p| p.pid != pid);
                }
            },
        );
        terminate_chromium_processes_with(&table, FAST_BUDGET)
            .await
            .unwrap();
        assert_eq!(
            table.signals(),
            vec![(401, libc::SIGTERM), (402, libc::SIGTERM)]
        );
    }

    #[test]
    fn shutdown_budget_fits_inside_logind_inhibit_delay() {
        let worst_case = SHUTDOWN_TERMINATE_BUDGET.term_wait
            + SHUTDOWN_TERMINATE_BUDGET.straggler_term_wait
            + SHUTDOWN_TERMINATE_BUDGET.kill_wait;
        assert!(
            worst_case <= Duration::from_secs(6),
            "shutdown budget {worst_case:?} must leave headroom inside logind's 8s delay"
        );
        assert_eq!(SHUTDOWN_TERMINATE_BUDGET.session_flush, Duration::ZERO);
        assert_eq!(PAUSE_TERMINATE_BUDGET.session_flush, SESSION_FLUSH_WINDOW);
    }

    const FLUSH_BUDGET: TerminateBudget = TerminateBudget {
        session_flush: Duration::from_millis(200),
        term_wait: Duration::from_millis(250),
        ..FAST_BUDGET
    };

    #[tokio::test]
    async fn live_main_gets_flush_window_then_only_reenumerated_pids_are_termed() {
        let table = FakeProcessTable::new(
            vec![ChromiumPid {
                pid: 500,
                is_main: true,
            }],
            |procs, pid, sig| {
                if sig == libc::SIGTERM {
                    procs.retain(|p| p.pid != pid);
                }
            },
        );
        let started = Instant::now();
        let restart_main = async {
            *table.procs.lock().unwrap() = vec![ChromiumPid {
                pid: 510,
                is_main: true,
            }];
        };
        let (result, ()) = tokio::join!(biased; terminate_chromium_processes_with(&table, FLUSH_BUDGET), restart_main);
        result.unwrap();
        assert!(started.elapsed() >= FLUSH_BUDGET.session_flush);
        assert_eq!(table.signals(), vec![(510, libc::SIGTERM)]);
    }

    #[tokio::test]
    async fn no_main_process_skips_flush_window() {
        let table = FakeProcessTable::new(
            vec![ChromiumPid {
                pid: 600,
                is_main: false,
            }],
            |procs, pid, sig| {
                if sig == libc::SIGTERM {
                    procs.retain(|p| p.pid != pid);
                }
            },
        );
        tokio::select! {
            biased;
            result = terminate_chromium_processes_with(&table, FLUSH_BUDGET) => assert_eq!(result.unwrap(), BrowserExit::Unforced),
            () = std::future::ready(()) => panic!("unexpected flush wait without browser main"),
        }
        assert_eq!(table.signals(), vec![(600, libc::SIGTERM)]);
    }
}
