mod artifact;
mod local;
mod mime_index;
mod process;
mod session;
mod store;
mod window;
mod wire;

pub(super) use session::maintenance;
pub(super) const MAX_FRAME: usize = wire::MAX_FRAME;

use std::{
    cmp::Ordering,
    collections::{BTreeMap, BTreeSet, VecDeque},
    fs, io,
    os::{fd::AsRawFd, unix::fs::OpenOptionsExt},
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex, MutexGuard,
        atomic::{AtomicBool, AtomicU8, AtomicU64, Ordering as AtomicOrdering},
    },
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::sync::{broadcast, watch};

use crate::linux::{
    chromium_pause::ChromiumPauseController, plugins::Supervisor, state::boot_id, user::GuestUser,
};
use wire::{APP, Event, Kind, Operation, Purpose, Request};

pub(super) fn package_pending() -> io::Result<bool> {
    Ok(store::transaction_active()? || store::unsettled()?)
}

const STALE: &str = "stale_generation";
const DENIED: &str = "not_allowed";
const UNVERIFIED: &str = "stop_unverified";
const OAUTH_CAPABILITY: u8 = 1;
const APPS_CAPABILITY: u8 = 2;
const DEEPLINK_TTL: Duration = Duration::from_secs(60);
const LAUNCH_PRUNE_AGE: Duration = Duration::from_secs(5);
const COLD_START_SELF_HEAL: Duration = Duration::from_secs(10);
const DEEPLINK_DEDUP_WINDOW: Duration = Duration::from_secs(1);
const DEEPLINK_RATE_WINDOW: Duration = Duration::from_secs(10);
const DEEPLINK_RATE_LIMIT: usize = 8;
const DEEPLINK_MAX_INFLIGHT: usize = 4;
const FOCUS_NUDGE_DELAY: Duration = Duration::from_secs(1);
const FOCUS_INTENT_TTL: Duration = Duration::from_secs(10);
const MIME_CACHE_TTL: Duration = Duration::from_secs(30);
const SHUTDOWN_INFLIGHT_WAIT: Duration = Duration::from_millis(3500);
const STOP_LIMIT: Duration = Duration::from_millis(7700);
/// Time left before a stop's deadline at which it escalates to SIGKILL.
const KILL_GRACE: Duration = Duration::from_millis(2700);
const REPROBE_DELAYS: [Duration; 5] = [
    Duration::from_secs(5),
    Duration::from_secs(10),
    Duration::from_secs(20),
    Duration::from_secs(40),
    Duration::from_secs(60),
];

#[cfg(test)]
type StartHook = Arc<dyn Fn(&str, &[&str]) -> io::Result<()> + Send + Sync>;
#[cfg(test)]
type StopUnitHook = Arc<dyn Fn(&str) + Send + Sync>;
#[cfg(test)]
type PopulatedHook = Arc<dyn Fn(&Path) -> io::Result<bool> + Send + Sync>;
#[cfg(test)]
type MimeHook = Arc<dyn Fn() -> bool + Send + Sync>;
#[cfg(test)]
type WindowSampleHook = Arc<dyn Fn(&BTreeSet<i32>) -> io::Result<window::Snapshot> + Send + Sync>;
#[cfg(test)]
type WindowActivateHook =
    Arc<dyn Fn(&BTreeSet<i32>, bool) -> io::Result<Option<window::Snapshot>> + Send + Sync>;
#[cfg(test)]
type LaunchPrereqHook = Arc<dyn Fn(&Inner) -> Result<(), &'static str> + Send + Sync>;
#[cfg(test)]
type LaunchInstalledHook =
    Arc<dyn Fn(&Inner) -> Result<store::Installed, &'static str> + Send + Sync>;
#[cfg(test)]
type ProofClearHook = Arc<dyn Fn() -> Option<Proof> + Send + Sync>;
#[cfg(test)]
type PersistInstanceHook = Arc<dyn Fn(&Instance) -> io::Result<()> + Send + Sync>;
#[cfg(test)]
type PidCgroupHook = Arc<dyn Fn(i32) -> io::Result<PathBuf> + Send + Sync>;
#[cfg(test)]
type PidStartTimeHook = Arc<dyn Fn(i32) -> io::Result<u64> + Send + Sync>;
#[cfg(test)]
type RegisterHook = Arc<dyn Fn(&mut Instance, PathBuf, i32) -> io::Result<()> + Send + Sync>;
#[cfg(test)]
type SessionTokenHook = Arc<dyn Fn() -> io::Result<String> + Send + Sync>;
#[cfg(test)]
type ScanInstanceHook = Arc<dyn Fn(&mut Instance) -> io::Result<BTreeSet<i32>> + Send + Sync>;
#[cfg(test)]
type BrowserOpenHook = Arc<dyn Fn(&str) -> io::Result<()> + Send + Sync>;
#[cfg(test)]
type RevokedStoreHook = Arc<dyn Fn(&[String]) -> Result<(), &'static str> + Send + Sync>;
#[cfg(test)]
type InstalledIdentitiesHook = Arc<dyn Fn() -> BTreeSet<process::Identity> + Send + Sync>;
#[cfg(test)]
type MimeHealHook = Arc<dyn Fn() + Send + Sync>;
#[cfg(test)]
type InstalledRecordHook = Arc<dyn Fn() -> io::Result<Option<store::Installed>> + Send + Sync>;

#[cfg(test)]
#[derive(Default)]
struct TestHooks {
    start: Option<StartHook>,
    stop_unit: Option<StopUnitHook>,
    populated: Option<PopulatedHook>,
    mime_verified: Option<MimeHook>,
    window_sample: Option<WindowSampleHook>,
    window_activate: Option<WindowActivateHook>,
    launch_prereq: Option<LaunchPrereqHook>,
    launch_installed: Option<LaunchInstalledHook>,
    proof_clear: Option<ProofClearHook>,
    persist_instance: Option<PersistInstanceHook>,
    pid_cgroup: Option<PidCgroupHook>,
    pid_start_time: Option<PidStartTimeHook>,
    register: Option<RegisterHook>,
    session_token: Option<SessionTokenHook>,
    scan_instance: Option<ScanInstanceHook>,
    browser_open: Option<BrowserOpenHook>,
    revoked_store: Option<RevokedStoreHook>,
    installed_identities: Option<InstalledIdentitiesHook>,
    mime_heal: Option<MimeHealHook>,
    installed_record: Option<InstalledRecordHook>,
    /// Every instance scan meets a live process whose reads never settle.
    unsettled_scan: bool,
}

pub(super) struct Runtime {
    user: Arc<GuestUser>,
    boot: String,
    maintenance: bool,
    services: Arc<Supervisor>,
    chromium: Arc<ChromiumPauseController>,
    inner: Mutex<Inner>,
    mime_heal_lock: Mutex<()>,
    reprobe: Mutex<SessionProbeBackoff>,
    reprobe_seq: AtomicU64,
    events: broadcast::Sender<(String, Value)>,
    event_owner: watch::Sender<Option<String>>,
    capabilities: AtomicU8,
    #[cfg(test)]
    hooks: Mutex<TestHooks>,
}

#[derive(Default)]
struct SessionProbeBackoff {
    session_token: Option<String>,
    in_flight: bool,
    attempts: usize,
    next_at: Option<Instant>,
}

impl SessionProbeBackoff {
    fn observe(
        &mut self,
        token: Option<&str>,
        base_ready: bool,
        session_ready: bool,
        now: Instant,
    ) -> bool {
        if self.session_token.as_deref() != token {
            self.session_token = token.map(str::to_owned);
            self.attempts = 0;
            self.next_at = None;
        }
        if token.is_none() || !base_ready || session_ready {
            if session_ready {
                self.attempts = 0;
                self.next_at = None;
            }
            return false;
        }
        if self.in_flight {
            return false;
        }
        let Some(&delay) = REPROBE_DELAYS.get(self.attempts) else {
            return false;
        };
        match self.next_at {
            None => {
                // Wait one bounded window before the first re-probe so we do not race
                // the initial probe launched by `cch-x-session` on cold boot.
                self.next_at = Some(now + delay);
                false
            }
            Some(due) if now < due => false,
            Some(_) => {
                self.in_flight = true;
                self.attempts += 1;
                self.next_at = None;
                true
            }
        }
    }

    fn finish(&mut self, now: Instant) {
        self.in_flight = false;
        if let Some(&delay) = REPROBE_DELAYS.get(self.attempts) {
            self.next_at = Some(now + delay);
        }
    }
}

#[derive(Default)]
struct Inner {
    link: Option<Link>,
    session: Option<String>,
    generation: u64,
    policy: Policy,
    lease: Option<Lease>,
    released: Option<String>,
    active_job: Option<String>,
    reconciling: bool,
    instance: Option<Instance>,
    instance_unverified: bool,
    last_stopped: Option<String>,
    stop_inflight: Option<String>,
    shutdown: bool,
    local_available: bool,
    last_state: Option<Value>,
    last_focus: Option<Value>,
    launches: BTreeMap<PathBuf, Launch>,
    launch_epoch: u64,
    unit_seq: u64,
    window_seen: bool,
    pending_deeplinks: VecDeque<PendingDeeplink>,
    deeplink_history: VecDeque<Instant>,
    focus_intent: Option<FocusIntent>,
    mime_cache: Option<MimeCache>,
    last_session_ready: bool,
    mime_heal_pending: bool,
    mime_heal_writing: bool,
    mime_heal_backoff_until: Option<Instant>,
}

impl Inner {
    fn any_in_flight(&self) -> bool {
        self.launches.values().any(|launch| launch.in_flight)
    }

    fn cold_starting(&self, now: Instant, main_group: &Path) -> bool {
        !self.window_seen
            && self.launches.get(main_group).is_some_and(|launch| {
                now.saturating_duration_since(launch.reserved_at) < COLD_START_SELF_HEAL
            })
    }

    fn mime_cached_valid(&self, now: Instant) -> bool {
        self.mime_cache.as_ref().is_some_and(|cache| {
            self.session.is_some()
                && cache.session_generation == self.generation
                && now.saturating_duration_since(cache.verified_at) < MIME_CACHE_TTL
        })
    }

    fn active_deliver_count(&self, now: Instant) -> usize {
        let in_launches = self
            .launches
            .values()
            .filter(|launch| match &launch.kind {
                LaunchKind::Deliver(Some(_)) => {
                    now.saturating_duration_since(launch.reserved_at) < DEEPLINK_TTL
                        || launch.in_flight
                }
                LaunchKind::Deliver(None) => launch.in_flight,
                LaunchKind::Managed => false,
            })
            .count();
        let queued = self
            .pending_deeplinks
            .iter()
            .filter(|item| now.saturating_duration_since(item.queued_at) < DEEPLINK_TTL)
            .count();
        in_launches + queued
    }

    fn expire_deeplinks(&mut self, now: Instant) {
        for launch in self.launches.values_mut() {
            if let LaunchKind::Deliver(slot) = &mut launch.kind
                && slot.is_some()
                && now.saturating_duration_since(launch.reserved_at) >= DEEPLINK_TTL
            {
                *slot = None;
            }
            if now.saturating_duration_since(launch.reserved_at) >= DEEPLINK_DEDUP_WINDOW {
                launch.served = None;
            }
        }
        self.pending_deeplinks
            .retain(|item| now.saturating_duration_since(item.queued_at) < DEEPLINK_TTL);
        while self
            .deeplink_history
            .front()
            .is_some_and(|&ts| now.saturating_duration_since(ts) >= DEEPLINK_RATE_WINDOW)
        {
            self.deeplink_history.pop_front();
        }
    }
}

#[derive(Default)]
struct Policy {
    generation: u64,
    allow_launch: bool,
    allow_install: bool,
    revoked: Vec<String>,
}

struct Link {
    token: String,
    client: String,
    events: Vec<Event>,
}

struct Lease {
    id: String,
    purpose: Purpose,
    owner: String,
    generation: u64,
    last_clear: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum LaunchKind {
    Managed,
    Deliver(Option<String>),
}

#[derive(Clone, Debug)]
struct Launch {
    kind: LaunchKind,
    /// SHA-256 of a link already taken, kept only to fold duplicates (I-11).
    served: Option<String>,
    session_generation: u64,
    reserved_at: Instant,
    in_flight: bool,
}

#[derive(Clone, Debug)]
struct PendingDeeplink {
    url: String,
    queued_at: Instant,
}

#[derive(Clone, Debug)]
struct FocusIntent {
    instance_id: String,
    session_generation: u64,
    served_at: Instant,
    active_at_serve: Option<Value>,
    nudged: bool,
}

#[derive(Clone, Debug)]
struct MimeCache {
    session_generation: u64,
    verified_at: Instant,
}

struct LaunchReservation {
    instance_id: String,
    session_generation: u64,
    unit: String,
    group: PathBuf,
    is_deliver: bool,
}

#[derive(Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Instance {
    id: String,
    version: String,
    // All paths gate quiescence. Only a verified stamp grants ownership.
    groups: BTreeMap<PathBuf, Option<process::Identity>>,
    spawned: BTreeMap<i32, u64>,
    main: Option<(i32, u64)>,
    #[serde(skip)]
    stopping: bool,
    #[serde(skip)]
    stop_unverified: bool,
    /// Verified anchors held in memory that the on-disk record lacks: the
    /// state is reported unknown and the write retried on every observation.
    #[serde(skip)]
    unpersisted: bool,
}

struct PlatformProbe {
    token: Option<String>,
    session: &'static str,
    resource: &'static str,
    device: &'static str,
    base_ready: bool,
    package: PackageProbe,
    at: Instant,
    job: Option<String>,
    reprobe_seq: u64,
    mime_checked_at: Option<Instant>,
}

struct PackageProbe {
    state: &'static str,
    installed: Option<store::Installed>,
}

impl PackageProbe {
    fn read() -> Self {
        // A failed job can still recover. Check settlement after sampling the installation
        // so the host cannot finalize the old version while the job is outstanding.
        let installed = store::installed();
        Self::from_readings(installed, store::unsettled())
    }

    fn from_readings(installed: io::Result<Option<store::Installed>>, unsettled: io::Result<bool>) -> Self {
        let (state, installed) = match installed {
            Ok(Some(record)) => ("installed", Some(record)),
            Ok(None) => ("absent", None),
            Err(_) => ("unknown", None),
        };
        // Keep the verified identities for process scans even when the version is hidden.
        let state = if unsettled.unwrap_or(true) { "incomplete" } else { state };
        Self { state, installed }
    }

    fn identities(&self) -> BTreeSet<process::Identity> {
        self.installed
            .as_ref()
            .map(|record| record.identities.clone())
            .unwrap_or_default()
    }
}

impl Instance {
    fn unit(&self) -> String {
        format!("cch-desktop-{}.service", self.id)
    }
    fn tracks(&self, group: &Path) -> bool {
        self.groups.iter().any(|(parent, stamp)| {
            process::under(group, parent)
                && stamp.is_some_and(|stamp| {
                    process::group_identity(parent).is_ok_and(|observed| observed == stamp)
                })
        })
    }

    fn persist(&self) -> io::Result<()> {
        store::write(&instance_record(), self)
    }
}

fn instance_record() -> PathBuf {
    Path::new(session::RUNTIME).join("instance.json")
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
enum Proof {
    Clear,
    Busy,
    Unknown,
}

pub(super) struct Connection {
    runtime: Arc<Runtime>,
    token: String,
    live: Arc<AtomicBool>,
}

impl Drop for Connection {
    fn drop(&mut self) {
        self.disconnect();
    }
}

impl Connection {
    pub fn disconnect(&self) {
        if !self.live.swap(false, AtomicOrdering::AcqRel) {
            return;
        }
        self.runtime.event_owner.send_if_modified(|owner| {
            if owner.as_deref() != Some(&self.token) {
                return false;
            }
            *owner = None;
            true
        });
        let runtime = Arc::clone(&self.runtime);
        let token = self.token.clone();
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            handle.spawn_blocking(move || {
                if let Ok(mut inner) = runtime.inner.lock()
                    && inner.link.as_ref().is_some_and(|link| link.token == token)
                {
                    runtime.close_policy(&mut inner);
                    inner.link = None;
                }
            });
        }
    }

    pub fn new(runtime: Arc<Runtime>) -> io::Result<Arc<Self>> {
        Ok(Arc::new(Self {
            runtime,
            token: boot_id()?,
            live: Arc::new(AtomicBool::new(true)),
        }))
    }

    pub fn receiver(&self) -> broadcast::Receiver<(String, Value)> {
        self.runtime.events.subscribe()
    }

    pub fn matches(&self, event_token: &str) -> bool {
        self.token == event_token
            && self.runtime.event_owner.borrow().as_deref() == Some(event_token)
    }

    pub async fn request(
        self: &Arc<Self>,
        id: &str,
        bytes: &[u8],
        policy: bool,
    ) -> (Value, Option<Work>) {
        let runtime = Arc::clone(&self.runtime);
        let live = Arc::clone(&self.live);
        let token = self.token.clone();
        let id = id.to_owned();
        let request = wire::parse(bytes);
        tokio::task::spawn_blocking(move || {
            let result = request.and_then(|request| runtime.respond(&token, &live, request));
            match result {
                Ok((reply, work)) => (reply, work.map(Work)),
                Err(code) => {
                    if policy
                        && let Ok(mut inner) = runtime.inner.lock()
                        && inner.link.as_ref().is_some_and(|link| link.token == token)
                    {
                        runtime.close_policy(&mut inner);
                    }
                    let id = if wire::request_id(&id) {
                        id.as_str()
                    } else {
                        ""
                    };
                    (json!({"id":id, "ok":false, "code":code}), None)
                }
            }
        })
        .await
        .unwrap_or_else(|_| (json!({"id":"", "ok":false, "code":"unsupported"}), None))
    }

    pub fn accepted(&self, work: Work) {
        let runtime = Arc::clone(&self.runtime);
        let owner = self.token.clone();
        tokio::task::spawn_blocking(move || match work.0 {
            Deferred::Package(job, lease, policy) => runtime.run_job(*job, &lease, policy, &owner),
            Deferred::Stop(id) => {
                let _ = runtime.stop(&id);
            }
            Deferred::Event(event, payload) => {
                if let Ok(inner) = runtime.inner.lock()
                    && inner.link.as_ref().is_some_and(|link| link.token == owner)
                {
                    runtime.emit(&inner, event, payload);
                }
            }
            Deferred::MimeHeal => runtime.maybe_heal_mime_index(),
        });
    }
}

pub(super) struct Work(Deferred);

enum Deferred {
    Package(Box<store::Job>, String, u64),
    Stop(String),
    Event(Event, Value),
    MimeHeal,
}

impl Runtime {
    #[cfg(test)]
    pub(crate) fn test_lock(&self) -> impl Drop + '_ {
        self.inner.lock().unwrap()
    }
    #[cfg(test)]
    pub(crate) fn stub_revocation_store(&self) {
        self.hooks.lock().unwrap().revoked_store = Some(Arc::new(|_| Ok(())));
    }

    pub fn new(
        user: Arc<GuestUser>,
        boot: String,
        maintenance: bool,
        services: Arc<Supervisor>,
        chromium: Arc<ChromiumPauseController>,
    ) -> Arc<Self> {
        let (events, _) = broadcast::channel(32);
        let runtime = Arc::new(Self {
            user,
            boot,
            maintenance,
            services,
            chromium,
            events,
            event_owner: watch::channel(None).0,
            capabilities: AtomicU8::new(0),
            inner: Mutex::new(Inner::default()),
            mime_heal_lock: Mutex::new(()),
            reprobe: Mutex::new(SessionProbeBackoff::default()),
            reprobe_seq: AtomicU64::new(0),
            #[cfg(test)]
            hooks: Mutex::new(TestHooks::default()),
        });
        if Path::new(session::SEED).is_file() {
            let worker = Arc::clone(&runtime);
            tokio::spawn(async move {
                loop {
                    let active = Arc::clone(&worker);
                    let attempted =
                        tokio::task::spawn_blocking(move || active.reconcile_packages())
                            .await
                            .unwrap_or(false);
                    tokio::time::sleep(Duration::from_secs(if attempted { 30 } else { 2 })).await;
                }
            });
        }
        if !maintenance {
            if Path::new(session::SEED).is_file() {
                if local::listen(&runtime).is_ok() {
                    runtime
                        .capabilities
                        .store(OAUTH_CAPABILITY, AtomicOrdering::Release);
                }
                let mut inner = runtime.inner.lock().expect("new desktop state");
                match store::read::<Instance>(&instance_record()) {
                    Ok(Some(instance))
                        if wire::hex(&instance.id, 32)
                            && wire::version_parts(&instance.version).is_some()
                            && instance.groups.keys().all(|group| {
                                process::under(group, &process::slice(runtime.user.uid()))
                                    && group.parent()
                                        == Some(process::slice(runtime.user.uid()).as_path())
                            }) =>
                    {
                        inner.instance = Some(instance);
                        inner.window_seen = true;
                    }
                    Ok(None) => {}
                    _ => inner.instance_unverified = true,
                }
                inner.mime_heal_pending = true;
            }
            let runtime = Arc::clone(&runtime);
            tokio::spawn(async move {
                let _ = tokio::task::spawn_blocking(artifact::mount_share).await;
                if Path::new(session::SEED).is_file() {
                    let active = Arc::clone(&runtime);
                    let _ =
                        tokio::task::spawn_blocking(move || active.maybe_heal_mime_index()).await;
                }
                let mut probe = None;
                loop {
                    let active = Arc::clone(&runtime);
                    let result = tokio::task::spawn_blocking(move || {
                        active.tick(&mut probe);
                        probe
                    })
                    .await;
                    let Ok(next) = result else { break };
                    probe = next;
                    tokio::time::sleep(Duration::from_millis(350)).await;
                }
            });
        }
        runtime
    }

    pub(super) async fn shutdown_chromium(&self) -> io::Result<()> {
        self.chromium.shutdown_for_poweroff().await
    }

    pub fn ping(&self, response: &mut Value) {
        let Some(caps) = response["capabilities"].as_array_mut() else {
            return;
        };
        caps.push(json!("desktop_control_v1"));
        let available = self.capabilities.load(AtomicOrdering::Acquire);
        if available & OAUTH_CAPABILITY != 0 {
            caps.push(json!("desktop_oauth_v1"));
        }
        if available & APPS_CAPABILITY != 0 {
            caps.push(json!("desktop_apps_v1"));
        }
    }

    fn emit(&self, inner: &Inner, event: Event, mut payload: Value) {
        if let Some(link) = &inner.link
            && link.events.contains(&event)
        {
            self.context(inner, &mut payload);
            payload["event"] = json!(event);
            let _ = self.events.send((link.token.clone(), payload));
        }
    }

    fn context(&self, inner: &Inner, value: &mut Value) {
        value["guestd_boot_id"] = json!(self.boot);
        value["client_session_id"] = json!(
            inner
                .link
                .as_ref()
                .map(|link| link.client.as_str())
                .unwrap_or_default()
        );
        value["session_generation"] = json!(if inner.session.is_some() {
            inner.generation
        } else {
            0
        });
    }

    fn clear_deeplink_delivery(&self, inner: &mut Inner) {
        for launch in inner.launches.values_mut() {
            if let LaunchKind::Deliver(slot) = &mut launch.kind {
                *slot = None;
            }
            launch.served = None;
        }
        inner.pending_deeplinks.clear();
        inner.focus_intent = None;
    }

    fn close_policy(&self, inner: &mut Inner) {
        inner.policy.allow_launch = false;
        inner.policy.allow_install = false;
        self.clear_deeplink_delivery(inner);
        if let Some(job) = &inner.active_job {
            let _admission_lock = admission_lock().ok();
            let _ = fs::remove_file(permit(job));
        }
    }

    fn start_unit(&self, unit: &str, body: &[&str]) -> io::Result<()> {
        #[cfg(test)]
        if let Some(hook) = self.hooks.lock().ok().and_then(|h| h.start.clone()) {
            return hook(unit, body);
        }
        session::start(&self.user, unit, body)
    }

    fn stop_unit(&self, unit: &str) {
        #[cfg(test)]
        if let Some(hook) = self.hooks.lock().ok().and_then(|h| h.stop_unit.clone()) {
            hook(unit);
            return;
        }
        session::stop_unit(&self.user, unit);
    }

    fn group_populated(&self, group: &Path) -> io::Result<bool> {
        #[cfg(test)]
        if let Some(hook) = self.hooks.lock().ok().and_then(|h| h.populated.clone()) {
            return hook(group);
        }
        process::populated(group)
    }

    fn probe_mime_verified(&self) -> bool {
        #[cfg(test)]
        if let Some(hook) = self.hooks.lock().ok().and_then(|h| h.mime_verified.clone()) {
            return hook();
        }
        session::mime_verified(&self.user)
    }

    fn refresh_mime_cache_if_needed(&self) {
        let (generation, session, job) = {
            let Ok(inner) = self.inner.lock() else { return };
            if inner.shutdown || inner.session.is_none() || inner.mime_cached_valid(Instant::now())
            {
                return;
            }
            (
                inner.generation,
                inner.session.clone(),
                inner.active_job.clone(),
            )
        };
        let ok = self.probe_mime_verified();
        let Ok(mut inner) = self.inner.lock() else {
            return;
        };
        if inner.generation == generation && inner.session == session && inner.active_job == job {
            if ok {
                inner.mime_cache = Some(MimeCache {
                    session_generation: generation,
                    verified_at: Instant::now(),
                });
            } else {
                inner.mime_cache = None;
            }
        }
    }

    fn mime_heal_gate_open_locked(inner: &Inner) -> bool {
        !inner.shutdown
            && inner.active_job.is_none()
            && inner.lease.is_none()
            && !inner.reconciling
            && !inner.mime_heal_writing
    }

    fn transaction_inactive(&self) -> bool {
        #[cfg(test)]
        if self
            .hooks
            .lock()
            .ok()
            .is_some_and(|h| h.mime_heal.is_some())
        {
            return true;
        }
        store::transaction_active().is_ok_and(|active| !active)
    }

    fn rearm_mime_heal_pending(&self, backoff: Option<Duration>) {
        if let Ok(mut inner) = self.inner.lock()
            && !inner.shutdown
        {
            inner.mime_heal_pending = true;
            if let Some(delay) = backoff {
                inner.mime_heal_backoff_until = Some(Instant::now() + delay);
            }
        }
    }

    fn spawn_mime_heal(self: &Arc<Self>) {
        let runtime = Arc::clone(self);
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            handle.spawn_blocking(move || runtime.maybe_heal_mime_index());
        } else {
            runtime.maybe_heal_mime_index();
        }
    }

    /// I-16..I-19: Runs mimeinfo.cache hot-heal strictly outside `inner` lock.
    fn maybe_heal_mime_index(&self) {
        let Ok(_heal_guard) = self.mime_heal_lock.lock() else {
            return;
        };
        let gate_ok = self
            .inner
            .lock()
            .is_ok_and(|inner| Self::mime_heal_gate_open_locked(&inner));
        if !gate_ok {
            self.rearm_mime_heal_pending(None);
            return;
        }
        let gate = RuntimeWriteGate { runtime: self };
        #[cfg(test)]
        if let Some(hook) = self.hooks.lock().ok().and_then(|h| h.mime_heal.clone()) {
            let Some(_write_guard) = mime_index::WriteGate::begin_write(&gate) else {
                self.rearm_mime_heal_pending(None);
                return;
            };
            if let Ok(mut inner) = self.inner.lock() {
                inner.mime_heal_pending = false;
                inner.mime_heal_backoff_until = None;
            }
            hook();
            return;
        }
        if !self.transaction_inactive() {
            self.rearm_mime_heal_pending(Some(Duration::from_secs(2)));
            return;
        }
        let installed = match store::installed() {
            Ok(Some(_)) => true,
            Ok(None) => false,
            Err(_) => {
                // Transient package state read error: never revoke mimeinfo.cache; retry later.
                self.rearm_mime_heal_pending(Some(Duration::from_secs(2)));
                return;
            }
        };
        if let Ok(mut inner) = self.inner.lock() {
            if !Self::mime_heal_gate_open_locked(&inner) {
                if !inner.shutdown {
                    inner.mime_heal_pending = true;
                }
                return;
            }
            inner.mime_heal_pending = false;
            inner.mime_heal_backoff_until = None;
        }
        let report = mime_index::reconcile_system(installed, &gate);
        if report.sys_action == Some(mime_index::CacheAction::GateBlocked)
            || report.local_action == Some(mime_index::CacheAction::GateBlocked)
        {
            self.rearm_mime_heal_pending(None);
        }
    }

    fn activate_window(
        &self,
        pids: &BTreeSet<i32>,
        app: bool,
    ) -> io::Result<Option<window::Snapshot>> {
        #[cfg(test)]
        if let Some(hook) = self
            .hooks
            .lock()
            .ok()
            .and_then(|h| h.window_activate.clone())
        {
            return hook(pids, app);
        }
        window::activate(&self.user, pids, app)
    }

    fn persist_instance(&self, instance: &Instance) -> io::Result<()> {
        #[cfg(test)]
        if let Some(hook) = self
            .hooks
            .lock()
            .ok()
            .and_then(|h| h.persist_instance.clone())
        {
            return hook(instance);
        }
        instance.persist()
    }

    fn pid_cgroup(&self, pid: i32) -> io::Result<PathBuf> {
        #[cfg(test)]
        if let Some(hook) = self.hooks.lock().ok().and_then(|h| h.pid_cgroup.clone()) {
            return hook(pid);
        }
        process::cgroup(pid)
    }

    fn pid_start_time(&self, pid: i32) -> io::Result<u64> {
        #[cfg(test)]
        if let Some(hook) = self
            .hooks
            .lock()
            .ok()
            .and_then(|h| h.pid_start_time.clone())
        {
            return hook(pid);
        }
        process::start_time(pid)
    }

    fn register_process(
        &self,
        instance: &mut Instance,
        group: PathBuf,
        pid: i32,
    ) -> io::Result<()> {
        #[cfg(test)]
        if let Some(hook) = self.hooks.lock().ok().and_then(|h| h.register.clone()) {
            return hook(instance, group, pid);
        }
        local::register(instance, group, pid)
    }

    fn open_browser(&self, url: &str) -> io::Result<()> {
        #[cfg(test)]
        if let Some(hook) = self.hooks.lock().ok().and_then(|h| h.browser_open.clone()) {
            return hook(url);
        }
        crate::linux::desktop::open_via_singleton(&self.user, url)
    }

    fn instance_tracks(&self, instance: &Instance, group: &Path) -> bool {
        #[cfg(test)]
        if self.hooks.lock().ok().is_some_and(|h| h.register.is_some()) {
            return instance
                .groups
                .iter()
                .any(|(parent, stamp)| process::under(group, parent) && stamp.is_some());
        }
        instance.tracks(group)
    }

    fn installed_identities(&self) -> BTreeSet<process::Identity> {
        #[cfg(test)]
        if let Some(hook) = self
            .hooks
            .lock()
            .ok()
            .and_then(|h| h.installed_identities.clone())
        {
            return hook();
        }
        store::installed_record()
            .ok()
            .flatten()
            .map(|record| record.identities)
            .unwrap_or_default()
    }

    fn read_session_token(&self) -> Option<String> {
        #[cfg(test)]
        if let Some(hook) = self.hooks.lock().ok().and_then(|h| h.session_token.clone()) {
            return hook().ok();
        }
        session::token(&self.user).ok()
    }

    fn refresh(&self, inner: &mut Inner) -> &'static str {
        let token = self.read_session_token();
        let readiness = self.session_state(token.is_some());
        self.apply_session(inner, token);
        readiness
    }

    fn session_state(&self, has_token: bool) -> &'static str {
        if self.maintenance || !Path::new(session::SEED).is_file() {
            return "legacy";
        }
        let ready = session::ready(&self.user).ok();
        match ready {
            Some(ready) if ready.keyring => "ready",
            Some(_) => "keyring_unavailable",
            None if has_token && session::base_ready(&self.user).is_ok() => {
                if Path::new("/usr/bin/gnome-keyring-daemon").exists() {
                    "keyring_unavailable"
                } else {
                    "ready"
                }
            }
            None => "starting",
        }
    }

    fn apply_session(&self, inner: &mut Inner, token: Option<String>) {
        if inner.session != token {
            self.close_policy(inner);
            inner.generation = inner.generation.saturating_add(1).min(wire::MAX_SERIAL);
            inner.session = token;
            inner.last_focus = None;
            inner.mime_cache = None;
            inner.last_session_ready = false;
            if inner.session.is_some() {
                inner.mime_heal_pending = true;
                inner.mime_heal_backoff_until = None;
            }
        }
    }

    fn device(&self) -> &'static str {
        if self.maintenance {
            return "missing";
        }
        if artifact::verified_share().is_ok() && artifact::base_disk().is_ok() {
            "ready"
        } else if ["/mnt/cchapps", "/mnt/cchappmeta"].iter().all(|path| {
            crate::linux::plugins::fs::open_absolute(Path::new(path)).is_ok_and(|file| {
                let mount = crate::linux::share::mount_id(&file).ok();
                crate::linux::plugins::fs::open_absolute(Path::new("/mnt"))
                    .is_ok_and(|parent| mount == crate::linux::share::mount_id(&parent).ok())
            })
        }) {
            "missing"
        } else {
            "unverified"
        }
    }

    fn prerequisites(&self, inner: &Inner) -> Result<(), &'static str> {
        if self.maintenance || !inner.local_available || inner.shutdown {
            return Err("unsupported");
        }
        match self.device() {
            "ready" => {}
            "missing" => return Err("needs_restart"),
            _ => return Err("artifact_unverified"),
        }
        if session::resource(&self.user) != "ready" || !session::shutdown_ready() {
            return Err("resource_unverified");
        }
        if !self.services.desktop_isolation() {
            return Err("resource_unverified");
        }
        session::base_ready(&self.user).map_err(|_| "resource_unverified")?;
        if inner.session.is_none() || session::token(&self.user).ok() != inner.session {
            return Err(STALE);
        }
        window::sample(&self.user, &BTreeSet::new()).map_err(|_| "resource_unverified")?;
        Ok(())
    }

    fn pids(
        &self,
        inner: &mut Inner,
        records: &BTreeSet<process::Identity>,
    ) -> io::Result<BTreeSet<i32>> {
        let Some(current) = &inner.instance else {
            return Ok(BTreeSet::new());
        };
        // Under the disposition lock: immediate re-verification only.
        let mut staged = current.clone();
        let pids = self.scan_instance(&mut staged, records, &mut process::Budget::locked());
        let before = inner.instance.clone();
        let written = self.keep_observation(inner, &before, staged, pids.is_ok());
        let pids = pids?;
        written?;
        Ok(pids)
    }

    /// Re-verify the running instance under the lock before acting for it.
    fn verify_instance(
        &self,
        inner: &mut Inner,
        records: &BTreeSet<process::Identity>,
    ) -> Result<(), &'static str> {
        self.pids(inner, records).map(|_| ()).map_err(|error| {
            let (stage, class) = process::attribution(&error);
            eprintln!("cch-guestd: desktop request refused: stage={stage} class={class}");
            "resource_unverified"
        })
    }

    fn scan_instance(
        &self,
        instance: &mut Instance,
        records: &BTreeSet<process::Identity>,
        budget: &mut process::Budget,
    ) -> io::Result<BTreeSet<i32>> {
        #[cfg(test)]
        if self.hooks.lock().is_ok_and(|h| h.unsettled_scan) {
            return Err(budget.exhaust());
        }
        #[cfg(test)]
        if let Some(hook) = self.hooks.lock().ok().and_then(|h| h.scan_instance.clone()) {
            return hook(instance);
        }
        let parent = process::slice(self.user.uid());
        let processes = process::scan(records, budget)?;
        for task in &processes {
            if instance.tracks(&task.group) {
                instance.spawned.insert(task.pid, task.start);
            } else if instance.spawned.get(&task.pid) == Some(&task.start)
                && task.group == parent.join(format!("app-com.anthropic.Claude-{}.scope", task.pid))
            {
                let stamp = match process::group_identity(&task.group) {
                    Ok(stamp) => stamp,
                    // Its scope went with it; the escape check below still sees
                    // a live process left outside the tracked groups.
                    Err(_) if task.departed()? => continue,
                    Err(error) => return Err(error),
                };
                instance.groups.insert(task.group.clone(), Some(stamp));
            }
        }
        let mut pids = BTreeSet::new();
        for task in &processes {
            if instance.tracks(&task.group) {
                if !process::under(&task.group, &parent) || !records.contains(&task.identity) {
                    return Err(process::violation("outside"));
                }
                match task.sandboxed(budget)? {
                    Some(true) => {
                        pids.insert(task.pid);
                    }
                    Some(false) => return Err(process::violation("unsandboxed")),
                    None => {}
                }
            } else if instance.spawned.get(&task.pid) == Some(&task.start) && !task.departed()? {
                return Err(process::violation("outside"));
            }
        }
        let lineage = process::lineage(&instance.spawned, budget)?;
        if lineage.len() > 4096 {
            return Err(process::violation("outside"));
        }
        for (&pid, &start) in &lineage {
            if let Some(group) = process::placement(pid, start, budget)?
                && !instance.tracks(&group)
            {
                return Err(process::violation("outside"));
            }
        }
        instance.spawned = lineage;
        Ok(pids)
    }

    /// Lock-free: let processes caught between reads finish leaving (bounded
    /// by one shared budget), so the locked re-verification that follows
    /// commits on settled facts. Every decision re-verifies under the lock.
    /// A failed scan can only add paths to check for occupancy, never new
    /// process or group ownership. Never called on the serial
    /// control lane, where a wait would delay a later policy or stop.
    fn settle(&self, deadline: Option<Instant>) {
        let records = self.installed_identities();
        let instance = self
            .inner
            .lock()
            .ok()
            .and_then(|inner| inner.instance.clone());
        let mut budget = match deadline {
            Some(deadline) => process::Budget::until(deadline),
            None => process::Budget::new(),
        };
        match instance.clone() {
            Some(mut observed) => {
                let verified = self.scan_instance(&mut observed, &records, &mut budget).is_ok();
                if let Ok(mut inner) = self.inner.lock() {
                    let _ = self.keep_observation(&mut inner, &instance, observed, verified);
                }
            }
            None => {
                let _ = process::scan(&records, &mut budget);
            }
        }
    }

    fn snapshot(&self, inner: &mut Inner) -> (Value, window::Snapshot) {
        let session = self.refresh(inner);
        let resource = session::resource(&self.user);
        let device = self.device();
        let package = PackageProbe::read();
        let pids = self.pids(inner, &package.identities());
        let window = self
            .sample_window(inner.session.is_some(), &pids)
            .unwrap_or_default();
        (
            Self::projection(inner, session, resource, device, &package, &pids, &window),
            window,
        )
    }

    fn sample_window(
        &self,
        has_token: bool,
        pids: &io::Result<BTreeSet<i32>>,
    ) -> Option<window::Snapshot> {
        if !has_token {
            return None;
        }
        let pids = pids.as_ref().ok()?;
        #[cfg(test)]
        if let Some(hook) = self.hooks.lock().ok().and_then(|h| h.window_sample.clone()) {
            return hook(pids).ok();
        }
        window::sample(&self.user, pids).ok()
    }

    fn projection(
        inner: &Inner,
        session: &'static str,
        resource: &'static str,
        device: &'static str,
        package: &PackageProbe,
        pids: &io::Result<BTreeSet<i32>>,
        window: &window::Snapshot,
    ) -> Value {
        let install_state = if inner.active_job.is_some() {
            "incomplete"
        } else {
            package.state
        };
        let run_state = match (&inner.instance, &pids) {
            _ if inner.instance_unverified => "unknown",
            (Some(instance), _) if instance.stop_unverified || instance.unpersisted => "unknown",
            (None, _) => "stopped",
            (_, Err(_)) => "unknown",
            (Some(instance), _) if instance.stopping => "stopping",
            (_, Ok(pids)) if pids.is_empty() => "starting",
            _ => "running",
        };
        let mut entry = json!({"app_id":APP, "install_state":install_state, "run_state":run_state,
                               "has_window":window.has_window});
        if install_state == "installed"
            && let Some(record) = &package.installed
        {
            entry["app_version"] = json!(record.version);
            entry["manifest_sha256"] = json!(record.manifest_sha256);
        }
        if let Some(instance) = &inner.instance {
            entry["instance_id"] = json!(instance.id);
            if instance.stop_unverified {
                entry["code"] = json!(UNVERIFIED);
            }
        }
        json!({"policy_generation":inner.policy.generation, "device":device,
            "session":session, "resource":resource, "entries":[entry]})
    }

    fn tick(self: &Arc<Self>, cached: &mut Option<PlatformProbe>) {
        let now_before = Instant::now();
        let (original, job, generation, original_focus, tracking, launch_epoch_before, need_mime) = {
            let Ok(inner) = self.inner.lock() else { return };
            (
                inner.instance.clone(),
                inner.active_job.clone(),
                inner.generation,
                inner.last_focus.clone(),
                inner.link.is_some() || inner.instance.is_some(),
                inner.launch_epoch,
                !inner.shutdown
                    && inner.session.is_some()
                    && !inner.mime_cached_valid(now_before),
            )
        };
        let token = self.read_session_token();
        let reprobe_seq = self.reprobe_seq.load(AtomicOrdering::Acquire);
        // Package state and the underlying device/resource checks change much
        // less often than the EWMH focus. Never sample either with inner held.
        if cached.as_ref().is_none_or(|probe| {
            probe.at.elapsed() >= Duration::from_secs(2)
                || probe.token != token
                || probe.job != job
                || probe.reprobe_seq != reprobe_seq
        }) {
            let device = self.device();
            let resource = session::resource(&self.user);
            *cached = Some(PlatformProbe {
                session: self.session_state(token.is_some()),
                base_ready: token.is_some()
                    && device == "ready"
                    && resource == "ready"
                    && session::base_ready(&self.user).is_ok()
                    && session::shutdown_ready()
                    && self.services.desktop_isolation()
                    && window::sample(&self.user, &BTreeSet::new()).is_ok(),
                token: token.clone(),
                resource,
                device,
                package: PackageProbe::read(),
                at: Instant::now(),
                job: job.clone(),
                reprobe_seq,
                mime_checked_at: None,
            });
        }
        let probe = cached.as_mut().expect("platform sampled");
        // I-15: refresh mime_verified cache strictly outside inner lock.
        let mime_probe_result = if token.is_some()
            && need_mime
            && probe
                .mime_checked_at
                .is_none_or(|at| at.elapsed() >= Duration::from_secs(2))
        {
            let ok = self.probe_mime_verified();
            let checked_at = Instant::now();
            probe.mime_checked_at = Some(checked_at);
            Some((ok, checked_at))
        } else {
            None
        };
        let mut observed = original.clone();
        let mut pids = observed.as_mut().map_or_else(
            || Ok(BTreeSet::new()),
            |instance| {
                self.scan_instance(
                    instance,
                    &probe.package.identities(),
                    &mut process::Budget::new(),
                )
            },
        );
        let window = if tracking {
            self.sample_window(token.is_some(), &pids)
        } else {
            None
        };

        let mut pending_starts: Vec<LaunchReservation> = Vec::new();
        let mut focus_nudge: Option<(BTreeSet<i32>, String, u64)> = None;
        let mut trigger_mime_heal = false;
        {
            let mut inner = match self.inner.lock() {
                Ok(inner) => inner,
                Err(_) => return,
            };
            if let Some((ok, checked_at)) = mime_probe_result
                && inner.generation == generation
                && inner.session == token
                && inner.active_job == job
            {
                if ok {
                    inner.mime_cache = Some(MimeCache {
                        session_generation: generation,
                        verified_at: checked_at,
                    });
                } else {
                    inner.mime_cache = None;
                }
            }
            // A request may have installed a new instance, started a package job
            // or already noticed a new session while the probes were in flight.
            // A failed observation is only acted on if nothing was launched
            // since: new processes may not have been registered yet.
            if inner.active_job != job
                || inner.generation != generation
                || (pids.is_err() && inner.launch_epoch != launch_epoch_before)
            {
                return;
            }
            // A concurrent stop invalidates the tick, but a newly discovered
            // scope must still gate proof for that same instance.
            let stale = inner.instance != original;
            if pids.is_err()
                && let Some(failed) = observed.take()
            {
                let _ = self.keep_observation(&mut inner, &original, failed, false);
            }
            if stale {
                return;
            }
            let current_focus = inner.last_focus == original_focus;
            self.apply_session(&mut inner, token);
            let now_ready = probe.session == "ready";
            if now_ready && !inner.last_session_ready {
                inner.mime_heal_pending = true;
                inner.mime_heal_backoff_until = None;
            }
            inner.last_session_ready = now_ready;
            let allow_mime_heal = {
                #[cfg(test)]
                {
                    !self.maintenance
                        || self
                            .hooks
                            .lock()
                            .ok()
                            .is_some_and(|h| h.mime_heal.is_some())
                }
                #[cfg(not(test))]
                {
                    !self.maintenance
                }
            };
            if allow_mime_heal
                && inner.mime_heal_pending
                && inner
                    .mime_heal_backoff_until
                    .is_none_or(|until| Instant::now() >= until)
                && Self::mime_heal_gate_open_locked(&inner)
            {
                inner.mime_heal_pending = false;
                trigger_mime_heal = true;
            }
            let mut capabilities = 0;
            if inner.local_available {
                capabilities |= OAUTH_CAPABILITY;
                if !inner.shutdown && probe.base_ready {
                    capabilities |= APPS_CAPABILITY;
                }
            }
            self.capabilities
                .store(capabilities, AtomicOrdering::Release);
            if !self.maintenance
                && !inner.shutdown
                && Path::new("/usr/bin/gnome-keyring-daemon").is_file()
                && Path::new("/usr/local/bin/cch-desktop-session-probe").is_file()
            {
                let should_reprobe = self
                    .reprobe
                    .lock()
                    .map(|mut backoff| {
                        backoff.observe(
                            probe.token.as_deref(),
                            probe.base_ready,
                            probe.session == "ready",
                            Instant::now(),
                        )
                    })
                    .unwrap_or(false);
                if should_reprobe {
                    if let Ok(handle) = tokio::runtime::Handle::try_current() {
                        let runtime = Arc::clone(self);
                        handle.spawn_blocking(move || {
                            if session::mime_verified(&runtime.user) {
                                session::probe_dependencies(&runtime.user);
                            }
                            if let Ok(mut backoff) = runtime.reprobe.lock() {
                                backoff.finish(Instant::now());
                            }
                            runtime.reprobe_seq.fetch_add(1, AtomicOrdering::Release);
                        });
                    } else if let Ok(mut backoff) = self.reprobe.lock() {
                        backoff.finish(Instant::now());
                    }
                }
            }
            if inner.link.is_none() && inner.instance.is_none() {
                drop(inner);
                if trigger_mime_heal {
                    self.spawn_mime_heal();
                }
                return;
            }
            if inner.instance == original
                && let Some(instance) = observed
            {
                // New lineage is kept even if it cannot be written: dropping it
                // would leave stale anchors. Unwritten, it fails this tick.
                if let Err(error) = self.keep_observation(&mut inner, &original, instance, true) {
                    pids = Err(error);
                }
            }
            let now_locked = Instant::now();
            // I-7: safe pruning of finished/failed non-main launch entries after 5s.
            self.prune_launches(&mut inner, now_locked);

            let window = window.unwrap_or_default();
            if inner.instance.is_some() && window.has_window {
                inner.window_seen = true;
            }

            let snapshot = Self::projection(
                &inner,
                probe.session,
                probe.resource,
                probe.device,
                &probe.package,
                &pids,
                &window,
            );
            if let Some(instance) = &mut inner.instance
                && !instance.stopping
                && (snapshot["resource"] != "ready"
                    || snapshot["entries"][0]["run_state"] == "unknown")
            {
                let (stage, class) = match &pids {
                    _ if snapshot["resource"] != "ready" => ("resource", "unverified"),
                    Err(error) => process::attribution(error),
                    Ok(_) => ("instance", "unverified"),
                };
                // Fixed codes only: no PID, path, command line or URL.
                eprintln!("cch-guestd: desktop instance protected: stage={stage} class={class}");
                instance.stopping = true;
                let id = instance.id.clone();
                self.close_policy(&mut inner);
                let runtime = Arc::clone(self);
                tokio::task::spawn_blocking(move || {
                    let _ = runtime.stop(&id);
                });
            }
            let focus =
                window.focus(inner.instance.as_ref().map(|instance| instance.id.as_str()));
            if inner.last_state.as_ref() != Some(&snapshot) {
                self.emit(&inner, Event::State, snapshot.clone());
                inner.last_state = Some(snapshot);
            }
            if current_focus && inner.last_focus.as_ref() != Some(&focus) {
                self.emit(&inner, Event::Focus, json!({"focus":focus}));
                inner.last_focus = Some(focus.clone());
            }

            // I-13: focus recovery intent evaluated on tick; X11 activate runs lock-free.
            if let Some(intent) = inner.focus_intent.as_ref() {
                let valid = inner.instance.as_ref().is_some_and(|instance| {
                    instance.id == intent.instance_id && !instance.stopping
                }) && inner.generation == intent.session_generation
                    && !inner.shutdown
                    && inner.lease.is_none()
                    && inner.active_job.is_none()
                    && inner.policy.allow_launch;
                let clear = !valid
                    || window.active_app()
                    || now_locked.saturating_duration_since(intent.served_at) >= FOCUS_INTENT_TTL;
                if clear {
                    inner.focus_intent = None;
                } else if let Some(intent) = inner.focus_intent.as_mut() {
                    if intent.active_at_serve.is_none() {
                        intent.active_at_serve = Some(focus.clone());
                    }
                    if window.has_window
                        && !intent.nudged
                        && now_locked.saturating_duration_since(intent.served_at)
                            >= FOCUS_NUDGE_DELAY
                        && intent.active_at_serve.as_ref() == Some(&focus)
                        && let Ok(live_pids) = &pids
                    {
                        intent.nudged = true;
                        focus_nudge = Some((
                            live_pids.clone(),
                            intent.instance_id.clone(),
                            intent.session_generation,
                        ));
                    }
                }
            }

            // I-8: once window_seen becomes true, reserve queued cold-start deeplinks
            // so their unique -link-<seq> units start outside inner lock.
            if inner.window_seen && !inner.pending_deeplinks.is_empty() {
                let can_flush = inner.policy.allow_launch
                    && !inner.shutdown
                    && inner.lease.is_none()
                    && inner.active_job.is_none()
                    && inner.link.as_ref().is_some_and(|link| {
                        self.event_owner.borrow().as_deref() == Some(&link.token)
                    })
                    && inner.instance.as_ref().is_some_and(|instance| {
                        !instance.stopping
                            && !revoked_version(&inner.policy.revoked, &instance.version)
                    });
                if !can_flush {
                    inner.pending_deeplinks.clear();
                } else {
                    while let Some(item) = inner.pending_deeplinks.pop_front() {
                        if now_locked.saturating_duration_since(item.queued_at) >= DEEPLINK_TTL {
                            continue;
                        }
                        let Some(instance_id) =
                            inner.instance.as_ref().map(|instance| instance.id.clone())
                        else {
                            break;
                        };
                        inner.unit_seq = inner.unit_seq.saturating_add(1);
                        let unit =
                            format!("cch-desktop-{instance_id}-link-{}.service", inner.unit_seq);
                        if let Ok(reservation) = self.reserve_launch(
                            &mut inner,
                            unit,
                            LaunchKind::Deliver(Some(item.url)),
                            false,
                            now_locked,
                        ) {
                            pending_starts.push(reservation);
                        }
                    }
                }
            }

            // I-6 & I-8: verify launch_epoch, !any_in_flight, live group population,
            // and 10s cold-start self-heal upper bound under lock before removing instance.
            let can_remove_instance = if let Some(instance) = &inner.instance {
                pids.as_ref().is_ok_and(BTreeSet::is_empty)
                    && !instance.stopping
                    && instance.spawned.is_empty()
                    && inner.launch_epoch == launch_epoch_before
                    && !inner.any_in_flight()
                    && instance
                        .groups
                        .keys()
                        .all(|group| self.group_populated(group).is_ok_and(|value| !value))
                    && {
                        if inner.window_seen || instance.main.is_some() {
                            true
                        } else {
                            let main_group =
                                process::slice(self.user.uid()).join(instance.unit());
                            inner.launches.get(&main_group).is_none_or(|launch| {
                                now_locked.saturating_duration_since(launch.reserved_at)
                                    >= COLD_START_SELF_HEAL
                            })
                        }
                    }
            } else {
                false
            };
            if can_remove_instance && let Some(instance) = inner.instance.take() {
                inner.last_stopped = Some(instance.id);
                inner.launches.clear();
                inner.pending_deeplinks.clear();
                inner.focus_intent = None;
                inner.window_seen = false;
                let _ = fs::remove_file(instance_record());
            }
        }

        // I-19: run session-ready / post-package mime_index hot-heal outside inner lock.
        if trigger_mime_heal {
            self.spawn_mime_heal();
        }

        // Start any queued cold-start deeplinks outside inner lock.
        for reservation in pending_starts {
            let _ = self.execute_reservation(reservation);
        }

        // I-13: focus recovery X11 activate outside inner lock via spawn_blocking.
        if let Some((nudge_pids, instance_id, intent_gen)) = focus_nudge {
            let runtime = Arc::clone(self);
            let run_nudge = move || {
                // Re-verify focus_intent before invoking X11 activate in case host
                // Operation::Activate or Local::Browser cancelled it while lock was dropped.
                let still_valid = runtime.inner.lock().is_ok_and(|inner| {
                    inner.focus_intent.as_ref().is_some_and(|intent| {
                        intent.instance_id == instance_id
                            && intent.session_generation == intent_gen
                    }) && inner
                        .instance
                        .as_ref()
                        .is_some_and(|instance| instance.id == instance_id && !instance.stopping)
                        && inner.generation == intent_gen
                        && !inner.shutdown
                        && inner.lease.is_none()
                        && inner.active_job.is_none()
                        && inner.policy.allow_launch
                });
                if !still_valid {
                    return;
                }
                if let Ok(Some(snapshot)) = runtime.activate_window(&nudge_pids, true)
                    && let Ok(mut inner) = runtime.inner.lock()
                    && inner
                        .instance
                        .as_ref()
                        .is_some_and(|instance| instance.id == instance_id)
                    && inner.generation == intent_gen
                    && inner.focus_intent.is_some()
                {
                    let focus = snapshot.focus(Some(&instance_id));
                    if inner.last_focus.as_ref() != Some(&focus) {
                        runtime.emit(&inner, Event::Focus, json!({"focus": focus}));
                        inner.last_focus = Some(focus);
                    }
                    if snapshot.active_app() {
                        inner.focus_intent = None;
                    }
                }
            };
            if let Ok(handle) = tokio::runtime::Handle::try_current() {
                handle.spawn_blocking(run_nudge);
            } else {
                run_nudge();
            }
        }
    }

    fn proof(&self, inner: &Inner, except_job: Option<&str>) -> Proof {
        if inner.instance_unverified {
            return Proof::Unknown;
        }
        if inner.reconciling || inner.mime_heal_writing {
            return Proof::Busy;
        }
        // I-5: any in-flight systemd-run launch must report Busy.
        if inner.any_in_flight() {
            return Proof::Busy;
        }
        if inner
            .active_job
            .as_deref()
            .is_some_and(|id| Some(id) != except_job)
        {
            return Proof::Busy;
        }
        if let Some(instance) = &inner.instance {
            for group in instance.groups.keys() {
                match self.group_populated(group) {
                    Ok(true) => return Proof::Busy,
                    Err(_) => return Proof::Unknown,
                    Ok(false) => {}
                }
            }
        }
        #[cfg(test)]
        if let Some(hook) = self.hooks.lock().ok().and_then(|h| h.proof_clear.clone())
            && let Some(proof) = hook()
        {
            return proof;
        }
        match store::transaction_active() {
            Ok(true) => return Proof::Busy,
            Err(_) => return Proof::Unknown,
            Ok(false) => {}
        }
        if except_job.is_none() && store::unsettled().unwrap_or(true) {
            return Proof::Unknown;
        }
        if let Some(instance) = &inner.instance {
            match process::lineage(&instance.spawned, &mut process::Budget::locked()) {
                Ok(live) if live.is_empty() => {}
                Ok(_) => return Proof::Busy,
                // Still under observation: never clear, retried by the caller.
                Err(error) if process::is_unsettled(&error) => return Proof::Busy,
                Err(_) => return Proof::Unknown,
            }
        }
        let records = match store::installed_record() {
            Ok(Some(record)) => record.identities,
            Ok(None) if store::dpkg().is_ok_and(|status| status.is_none()) => BTreeSet::new(),
            _ => return Proof::Unknown,
        };
        // Locked: an exit not settled by the caller's prior `settle` is Unknown.
        match process::scan(&records, &mut process::Budget::locked()) {
            Ok(found) if found.is_empty() => Proof::Clear,
            Ok(_) => Proof::Busy,
            Err(error) if process::is_unsettled(&error) => Proof::Busy,
            Err(_) => Proof::Unknown,
        }
    }

    fn respond(
        self: &Arc<Self>,
        token: &str,
        live: &AtomicBool,
        request: Request,
    ) -> Result<(Value, Option<Deferred>), &'static str> {
        if request.guestd_boot_id != self.boot {
            return Err(STALE);
        }
        // I-15: pre-refresh mime_verified cache strictly outside inner lock for launch/package ops.
        if matches!(request.op, Operation::Launch { .. } | Operation::Package { .. }) {
            self.refresh_mime_cache_if_needed();
        }
        let mut inner = self.inner.lock().map_err(|_| "unsupported")?;
        if !live.load(AtomicOrdering::Acquire) {
            return Err(STALE);
        }
        self.refresh(&mut inner);
        let generation = inner
            .session
            .as_ref()
            .map(|_| inner.generation)
            .unwrap_or_default();
        let mut work = None;
        let mut response = if let Operation::Hello { events } = request.op {
            if inner.link.as_ref().is_some_and(|link| link.token == token) {
                return Err(STALE);
            }
            self.close_policy(&mut inner);
            inner.policy = Policy::default();
            inner.released = None;
            let events = events
                .into_iter()
                .filter(|event| *event != Event::Oauth || inner.local_available)
                .collect::<Vec<_>>();
            inner.link = Some(Link {
                token: token.into(),
                client: request.client_session_id,
                events: events.clone(),
            });
            self.event_owner.send_if_modified(|owner| {
                *owner = live.load(AtomicOrdering::Acquire).then(|| token.to_owned());
                true
            });
            json!({"events":events})
        } else {
            if inner
                .link
                .as_ref()
                .is_none_or(|link| link.token != token || link.client != request.client_session_id)
            {
                return Err(STALE);
            }
            let actual = request.session_generation.ok_or(STALE)?;
            if actual != generation && !matches!(request.op, Operation::Status { .. }) {
                return Err(STALE);
            }
            match request.op {
                Operation::Hello { .. } => unreachable!(),
                Operation::Status { job_id, lease_id } => {
                    let (mut value, window) = self.snapshot(&mut inner);
                    value["focus"] =
                        window.focus(inner.instance.as_ref().map(|instance| instance.id.as_str()));
                    if let Some(id) = job_id {
                        let mut job = store::job(&id)
                            .map_err(|_| "package_failed")?
                            .ok_or("invalid_request")?;
                        if inner.active_job.as_deref() != Some(&id)
                            && matches!(
                                job.state,
                                store::JobState::Accepted | store::JobState::Running
                            )
                        {
                            job.state = store::JobState::Unknown;
                        }
                        value["job"] = job.projection();
                    }
                    if let Some(id) = lease_id {
                        let lease = matching_lease(&inner, token, &id, generation)?;
                        let proof = self.proof(&inner, None);
                        value["quiescence"] = quiescence(lease, proof);
                        inner.lease.as_mut().expect("lease matched").last_clear =
                            proof == Proof::Clear;
                    }
                    value
                }
                Operation::Policy {
                    policy_generation,
                    allow_launch,
                    allow_install,
                    revoked,
                } => {
                    if policy_generation <= inner.policy.generation {
                        self.close_policy(&mut inner);
                        return Err(STALE);
                    }
                    let revoked = revoked
                        .into_iter()
                        .map(|entry| {
                            let wire::AppId::ClaudeDesktop = entry.app_id;
                            entry.app_version
                        })
                        .collect::<Vec<_>>();
                    if let Err(code) = self.persist_revoked(&revoked) {
                        self.close_policy(&mut inner);
                        return Err(code);
                    }
                    inner.policy = Policy {
                        generation: policy_generation,
                        allow_launch,
                        allow_install,
                        revoked,
                    };
                    let instance_revoked = inner.instance.as_ref().is_some_and(|instance| {
                        revoked_version(&inner.policy.revoked, &instance.version)
                    });
                    // I-9: only clear pending deeplink delivery & focus_intent when
                    // allow_launch is false or the running instance version is revoked.
                    if !allow_launch || instance_revoked {
                        self.clear_deeplink_delivery(&mut inner);
                    }
                    if !allow_install && let Some(job) = &inner.active_job {
                        let _admission_lock = admission_lock().ok();
                        let _ = fs::remove_file(permit(job));
                    }
                    if instance_revoked && let Some(instance) = &inner.instance {
                        work = Some(Deferred::Stop(instance.id.clone()));
                    }
                    json!({"policy_generation":policy_generation})
                }
                Operation::Launch {
                    app_id: wire::AppId::ClaudeDesktop,
                    policy_generation,
                } => {
                    let (next_inner, instance) =
                        self.launch_managed(inner, policy_generation, Some((token, live)))?;
                    inner = next_inner;
                    json!({"instance_id":instance, "state":"starting"})
                }
                Operation::Exit {
                    app_id: wire::AppId::ClaudeDesktop,
                    instance_id,
                } => {
                    if let Some(instance) = &mut inner.instance
                        && instance.id == instance_id
                    {
                        if !instance.stopping || instance.stop_unverified {
                            work = Some(Deferred::Stop(instance_id));
                        }
                        instance.stopping = true;
                        instance.stop_unverified = false;
                        self.clear_deeplink_delivery(&mut inner);
                        json!({"state":"stopping"})
                    } else if inner.last_stopped.as_deref() == Some(&instance_id) {
                        json!({"state":"stopped"})
                    } else {
                        return Err("stale_instance");
                    }
                }
                Operation::Activate {
                    focus_id,
                    target,
                    app_id: _,
                    instance_id,
                    policy_generation,
                } => {
                    if generation == 0 {
                        return Err(STALE);
                    }
                    // I-13: host Operation::Activate (any target) immediately cancels focus_intent.
                    inner.focus_intent = None;
                    let app = target == wire::Target::App;
                    if app {
                        // I-14: lightweight gate (no check_launch / mime_verified / keyring / dpkg).
                        self.check_activate_app(
                            &inner,
                            instance_id.as_deref(),
                            policy_generation.ok_or(STALE)?,
                        )?;
                    }
                    let identities = self.installed_identities();
                    let pids = self
                        .pids(&mut inner, &identities)
                        .map_err(|_| "no_window")?;
                    let window = self
                        .activate_window(&pids, app)
                        .map_err(|_| "no_window")?
                        .ok_or("no_window")?;
                    let focus =
                        window.focus(inner.instance.as_ref().map(|instance| instance.id.as_str()));
                    inner.last_focus = Some(focus.clone());
                    work = Some(Deferred::Event(
                        Event::Focus,
                        json!({"focus_id":focus_id, "focus":focus}),
                    ));
                    json!({"focus_id":focus_id, "focus":focus})
                }
                Operation::Quiesce { lease_id, purpose } => {
                    if inner
                        .lease
                        .as_ref()
                        .is_some_and(|lease| lease.id != lease_id || lease.purpose != purpose)
                    {
                        return Err("busy");
                    }
                    self.clear_deeplink_delivery(&mut inner);
                    inner.released = None;
                    inner.lease = Some(Lease {
                        id: lease_id.clone(),
                        purpose,
                        owner: token.into(),
                        generation,
                        last_clear: false,
                    });
                    let until = Instant::now() + Duration::from_secs(9);
                    while (inner.active_job.is_some()
                        || inner.reconciling
                        || inner.any_in_flight()
                        || inner.mime_heal_writing)
                        && Instant::now() < until
                    {
                        drop(inner);
                        std::thread::sleep(Duration::from_millis(50));
                        inner = self.inner.lock().map_err(|_| UNVERIFIED)?;
                    }
                    let current_generation = inner.session.as_ref().map_or(0, |_| inner.generation);
                    if !live.load(AtomicOrdering::Acquire)
                        || inner.link.as_ref().is_none_or(|link| link.token != token)
                        || current_generation != generation
                    {
                        return Err(STALE);
                    }
                    let lease = matching_lease(&inner, token, &lease_id, generation)?;
                    let proof = self.proof(&inner, None);
                    let result = quiescence(lease, proof);
                    inner.lease.as_mut().expect("lease matched").last_clear = proof == Proof::Clear;
                    work = Some(Deferred::Event(
                        Event::Quiesced,
                        json!({"quiescence":result}),
                    ));
                    json!({"quiescence":result})
                }
                Operation::Release { lease_id } => {
                    if inner.released.as_ref() != Some(&lease_id) {
                        let lease = matching_lease(&inner, token, &lease_id, generation)?;
                        if lease.purpose == Purpose::Package && store::unsettled().unwrap_or(true) {
                            return Err("busy");
                        }
                        inner.lease = None;
                        inner.released = Some(lease_id.clone());
                        if inner.mime_heal_pending && Self::mime_heal_gate_open_locked(&inner) {
                            inner.mime_cache = None;
                            inner.mime_heal_backoff_until = None;
                            work = Some(Deferred::MimeHeal);
                        }
                    }
                    json!({"lease_id":lease_id})
                }
                Operation::Package {
                    job_id,
                    lease_id,
                    kind,
                    app_id: wire::AppId::ClaudeDesktop,
                    policy_generation,
                    app_version,
                    manifest_sha256,
                    index_serial,
                    index_payload_sha256,
                    expires_at,
                } => {
                    let target = app_version.map(|version| store::Target {
                        version,
                        manifest_sha256: manifest_sha256.unwrap_or_default(),
                        index_serial: index_serial.unwrap_or_default(),
                        index_sha256: index_payload_sha256.unwrap_or_default(),
                        expires: expires_at
                            .as_deref()
                            .and_then(wire::expiration)
                            .unwrap_or_default(),
                    });
                    let lease = matching_lease(&inner, token, &lease_id, generation)?;
                    if lease.purpose != Purpose::Package {
                        return Err(DENIED);
                    }
                    if let Some(old) = store::job(&job_id).map_err(|_| "package_failed")? {
                        if old.kind != kind || old.target != target {
                            return Err("invalid_request");
                        }
                        json!({"job":old.projection()})
                    } else {
                        if !lease.last_clear || self.proof(&inner, None) != Proof::Clear {
                            return Err(UNVERIFIED);
                        }
                        let old = store::installed().map_err(|_| "package_failed")?;
                        match (kind, &target, &old) {
                            (Kind::Install, Some(_), None) | (Kind::Uninstall, None, Some(_)) => {}
                            (Kind::Upgrade, Some(new), Some(old))
                                if compare(&new.version, &old.version)
                                    == Some(Ordering::Greater) => {}
                            _ => return Err(DENIED),
                        }
                        let base = if let Some(target) = &target {
                            self.check_install(
                                &inner,
                                policy_generation.unwrap_or_default(),
                                target,
                            )?;
                            Some(artifact::base_disk().map_err(|_| "artifact_unverified")?)
                        } else {
                            None
                        };
                        let job = store::Job {
                            job_id: job_id.clone(),
                            kind,
                            state: store::JobState::Accepted,
                            dirty: false,
                            code: None,
                            target,
                            base,
                            old,
                        };
                        job.persist().map_err(|_| "package_failed")?;
                        inner.active_job = Some(job_id);
                        let response = json!({"job":job.projection()});
                        work = Some(Deferred::Package(
                            Box::new(job),
                            lease_id,
                            policy_generation.unwrap_or_default(),
                        ));
                        response
                    }
                }
            }
        };
        self.context(&inner, &mut response);
        response["id"] = json!(request.id);
        response["ok"] = json!(true);
        Ok((response, work))
    }

    fn persist_revoked(&self, revoked: &[String]) -> Result<(), &'static str> {
        #[cfg(test)]
        if let Some(hook) = self.hooks.lock().ok().and_then(|h| h.revoked_store.clone()) {
            return hook(revoked);
        }
        let state = store::data().map_err(|_| DENIED)?.join("revoked.json");
        let prior = store::read::<Vec<String>>(&state).map_err(|_| DENIED)?;
        if prior.as_ref().is_some_and(|prior| {
            prior.len() > 256 || prior.iter().any(|old| !revoked_version(revoked, old))
        }) {
            return Err(DENIED);
        }
        store::write(&state, &revoked).map_err(|_| DENIED)
    }

    fn check_install(
        &self,
        inner: &Inner,
        policy: u64,
        target: &store::Target,
    ) -> Result<(), &'static str> {
        if inner.policy.generation != policy {
            return Err(STALE);
        }
        if !inner.policy.allow_install || revoked_version(&inner.policy.revoked, &target.version) {
            return Err(DENIED);
        }
        if now().is_none_or(|time| time >= target.expires) {
            return Err("authorization_expired");
        }
        self.prerequisites(inner)?;
        if !inner.mime_cached_valid(Instant::now()) {
            return Err(DENIED);
        }
        Ok(())
    }

    fn check_activate_app(
        &self,
        inner: &Inner,
        instance_id: Option<&str>,
        policy: u64,
    ) -> Result<(), &'static str> {
        if inner.policy.generation != policy {
            return Err(STALE);
        }
        if inner
            .link
            .as_ref()
            .is_none_or(|link| self.event_owner.borrow().as_deref() != Some(&link.token))
        {
            return Err(STALE);
        }
        if inner.shutdown || inner.lease.is_some() || inner.active_job.is_some() {
            return Err(DENIED);
        }
        let Some(instance) = &inner.instance else {
            return Err("stale_instance");
        };
        if Some(instance.id.as_str()) != instance_id {
            return Err("stale_instance");
        }
        if instance.stopping || revoked_version(&inner.policy.revoked, &instance.version) {
            return Err(DENIED);
        }
        Ok(())
    }

    fn check_launch_prerequisites(&self, inner: &Inner) -> Result<(), &'static str> {
        #[cfg(test)]
        if let Some(hook) = self.hooks.lock().ok().and_then(|h| h.launch_prereq.clone()) {
            return hook(inner);
        }
        self.prerequisites(inner)?;
        let session = session::ready(&self.user).map_err(|_| "keyring_unavailable")?;
        if !session.keyring || Some(&session.token) != inner.session.as_ref() {
            return Err("keyring_unavailable");
        }
        Ok(())
    }

    fn check_launch_installed(&self, inner: &Inner) -> Result<store::Installed, &'static str> {
        #[cfg(test)]
        if let Some(hook) = self
            .hooks
            .lock()
            .ok()
            .and_then(|h| h.launch_installed.clone())
        {
            return hook(inner);
        }
        if store::unsettled().unwrap_or(true) {
            return Err("package_failed");
        }
        let record = store::installed()
            .map_err(|_| "package_failed")?
            .ok_or(DENIED)?;
        let ledger =
            store::read::<Vec<String>>(&store::data().map_err(|_| DENIED)?.join("revoked.json"))
                .map_err(|_| DENIED)?
                .ok_or(DENIED)?;
        if ledger.len() > 256
            || ledger.iter().any(|v| wire::version_parts(v).is_none())
            || revoked_version(&ledger, &record.version)
        {
            return Err(DENIED);
        }
        let _ = inner;
        Ok(record)
    }

    fn check_launch(
        &self,
        inner: &Inner,
        policy: u64,
    ) -> Result<store::Installed, &'static str> {
        if inner.policy.generation != policy {
            return Err(STALE);
        }
        if !inner.policy.allow_launch
            || inner
                .link
                .as_ref()
                .is_none_or(|link| self.event_owner.borrow().as_deref() != Some(&link.token))
            || inner.lease.is_some()
            || inner.active_job.is_some()
            || inner
                .instance
                .as_ref()
                .is_some_and(|instance| instance.stopping)
            || inner.shutdown
        {
            return Err(DENIED);
        }
        self.check_launch_prerequisites(inner)?;
        // I-15: read cached mime verification only; never spawn subprocess under inner lock.
        if !inner.mime_cached_valid(Instant::now()) {
            return Err(DENIED);
        }
        let record = self.check_launch_installed(inner)?;
        if revoked_version(&inner.policy.revoked, &record.version)
            || inner
                .instance
                .as_ref()
                .is_some_and(|instance| revoked_version(&inner.policy.revoked, &instance.version))
        {
            return Err(DENIED);
        }
        Ok(record)
    }

    fn create_cold_instance(
        &self,
        inner: &mut Inner,
        version: String,
    ) -> Result<String, &'static str> {
        let instance = Instance {
            id: boot_id().map_err(|_| "unsupported")?,
            version,
            groups: BTreeMap::new(),
            spawned: BTreeMap::new(),
            main: None,
            stopping: false,
            stop_unverified: false,
            unpersisted: false,
        };
        let unit = instance.unit();
        inner.instance = Some(instance);
        inner.window_seen = false;
        inner.unit_seq = 0;
        inner.launches.clear();
        inner.pending_deeplinks.clear();
        inner.focus_intent = None;
        Ok(unit)
    }

    fn reserve_launch(
        &self,
        inner: &mut Inner,
        unit: String,
        kind: LaunchKind,
        created_instance: bool,
        now: Instant,
    ) -> Result<LaunchReservation, &'static str> {
        let group = process::slice(self.user.uid()).join(&unit);
        let is_deliver = matches!(kind, LaunchKind::Deliver(_));
        let session_generation = inner.generation;
        let instance_id = {
            let instance = inner.instance.as_mut().ok_or("stale_instance")?;
            instance.groups.insert(group.clone(), None);
            if self.persist_instance(instance).is_err() {
                instance.groups.remove(&group);
                if created_instance {
                    inner.instance = None;
                    inner.window_seen = false;
                }
                return Err("resource_unverified");
            }
            instance.id.clone()
        };
        inner.launches.insert(
            group.clone(),
            Launch {
                kind,
                served: None,
                session_generation,
                reserved_at: now,
                in_flight: true,
            },
        );
        inner.launch_epoch = inner.launch_epoch.wrapping_add(1);
        Ok(LaunchReservation {
            instance_id,
            session_generation,
            unit,
            group,
            is_deliver,
        })
    }

    fn execute_reservation(
        &self,
        reservation: LaunchReservation,
    ) -> Result<String, &'static str> {
        let already_frozen = {
            let mut inner = self.inner.lock().map_err(|_| "resource_unverified")?;
            let frozen = self.reservation_frozen(&inner, &reservation);
            if frozen {
                self.finish_reservation_locked(&mut inner, &reservation, false, true);
            }
            frozen
        };
        if already_frozen {
            return Err(DENIED);
        }

        let body: [&str; 2] = if reservation.is_deliver {
            ["/usr/local/bin/cch-desktop-client", "receive"]
        } else {
            ["/usr/local/bin/cch-desktop-client", "managed"]
        };
        // I-5: run systemd-run strictly outside inner lock.
        let start_result = self.start_unit(&reservation.unit, &body);

        let should_stop = {
            let mut inner = self.inner.lock().map_err(|_| "resource_unverified")?;
            let frozen = self.reservation_frozen(&inner, &reservation);
            self.finish_reservation_locked(&mut inner, &reservation, start_result.is_ok(), frozen);
            frozen
        };
        if should_stop {
            self.stop_unit(&reservation.unit);
        }
        start_result.map_err(|_| "resource_unverified")?;
        if should_stop {
            return Err(DENIED);
        }
        Ok(reservation.instance_id)
    }

    fn reservation_frozen(&self, inner: &Inner, reservation: &LaunchReservation) -> bool {
        inner.shutdown
            || inner.lease.is_some()
            || inner.active_job.is_some()
            || !inner.policy.allow_launch
            || inner.generation != reservation.session_generation
            || inner.instance.as_ref().is_none_or(|instance| {
                instance.id != reservation.instance_id
                    || instance.stopping
                    || revoked_version(&inner.policy.revoked, &instance.version)
            })
    }

    fn finish_reservation_locked(
        &self,
        inner: &mut Inner,
        reservation: &LaunchReservation,
        start_ok: bool,
        frozen: bool,
    ) {
        if let Some(launch) = inner.launches.get_mut(&reservation.group) {
            launch.in_flight = false;
            if !start_ok || frozen {
                if let LaunchKind::Deliver(slot) = &mut launch.kind {
                    *slot = None;
                }
                launch.served = None;
            }
        }
        inner.launch_epoch = inner.launch_epoch.wrapping_add(1);
    }

    fn prune_launches(&self, inner: &mut Inner, now: Instant) {
        inner.expire_deeplinks(now);
        let main_group = inner
            .instance
            .as_ref()
            .map(|instance| process::slice(self.user.uid()).join(instance.unit()));
        let mut stale = Vec::new();
        for (group, launch) in &inner.launches {
            if main_group.as_ref() == Some(group) {
                continue;
            }
            if launch.in_flight {
                continue;
            }
            if matches!(launch.kind, LaunchKind::Deliver(Some(_))) {
                continue;
            }
            if now.saturating_duration_since(launch.reserved_at) < LAUNCH_PRUNE_AGE {
                continue;
            }
            if self.group_populated(group).is_ok_and(|populated| !populated) {
                stale.push(group.clone());
            }
        }
        if stale.is_empty() {
            return;
        }
        let mut groups_changed = false;
        for group in stale {
            inner.launches.remove(&group);
            if let Some(instance) = &mut inner.instance
                && instance.groups.remove(&group).is_some()
            {
                groups_changed = true;
            }
        }
        if groups_changed
            && let Some(instance) = &inner.instance
        {
            let _ = self.persist_instance(instance);
        }
    }

    fn launch_managed<'a>(
        &'a self,
        mut inner: MutexGuard<'a, Inner>,
        policy_generation: u64,
        owner_check: Option<(&str, &AtomicBool)>,
    ) -> Result<(MutexGuard<'a, Inner>, String), &'static str> {
        let installed = self.check_launch(&inner, policy_generation)?;
        if let Some(instance) = &inner.instance {
            let main_group = process::slice(self.user.uid()).join(instance.unit());
            if inner.cold_starting(Instant::now(), &main_group) {
                // I-8: cold start in progress -> fold and return existing instance_id without starting any unit.
                let id = instance.id.clone();
                return Ok((inner, id));
            }
            let instance_id = instance.id.clone();
            let generation = inner.generation;
            let pids = self
                .pids(&mut inner, &installed.identities)
                .map_err(|_| "resource_unverified")?;
            drop(inner);
            let activated = self.activate_window(&pids, true);
            inner = self.inner.lock().map_err(|_| "resource_unverified")?;
            if let Some((token, live)) = owner_check
                && (!live.load(AtomicOrdering::Acquire)
                    || inner.link.as_ref().is_none_or(|link| link.token != token))
            {
                return Err(STALE);
            }
            if let Ok(Some(snapshot)) = activated {
                if inner
                    .instance
                    .as_ref()
                    .is_some_and(|inst| inst.id == instance_id)
                    && inner.generation == generation
                {
                    inner.focus_intent = None;
                    let focus = snapshot.focus(Some(&instance_id));
                    if inner.last_focus.as_ref() != Some(&focus) {
                        self.emit(&inner, Event::Focus, json!({"focus": focus}));
                        inner.last_focus = Some(focus);
                    }
                    return Ok((inner, instance_id));
                }
                return Err("stale_instance");
            }
            let installed = self.check_launch(&inner, policy_generation)?;
            let reservation = if let Some((instance_id, main_group)) =
                inner.instance.as_ref().map(|instance| {
                    (
                        instance.id.clone(),
                        process::slice(self.user.uid()).join(instance.unit()),
                    )
                })
            {
                if inner.cold_starting(Instant::now(), &main_group) {
                    return Ok((inner, instance_id));
                }
                inner.unit_seq = inner.unit_seq.saturating_add(1);
                let unit = format!("cch-desktop-{instance_id}-act-{}.service", inner.unit_seq);
                self.reserve_launch(&mut inner, unit, LaunchKind::Managed, false, Instant::now())?
            } else {
                if self.proof(&inner, None) != Proof::Clear {
                    return Err("busy");
                }
                let unit = self.create_cold_instance(&mut inner, installed.version)?;
                self.reserve_launch(&mut inner, unit, LaunchKind::Managed, true, Instant::now())?
            };
            drop(inner);
            let id = self.execute_reservation(reservation)?;
            inner = self.inner.lock().map_err(|_| "resource_unverified")?;
            if let Some((token, live)) = owner_check
                && (!live.load(AtomicOrdering::Acquire)
                    || inner.link.as_ref().is_none_or(|link| link.token != token))
            {
                return Err(STALE);
            }
            return Ok((inner, id));
        }
        if self.proof(&inner, None) != Proof::Clear {
            return Err("busy");
        }
        let unit = self.create_cold_instance(&mut inner, installed.version)?;
        let reservation =
            self.reserve_launch(&mut inner, unit, LaunchKind::Managed, true, Instant::now())?;
        drop(inner);
        let id = self.execute_reservation(reservation)?;
        inner = self.inner.lock().map_err(|_| "resource_unverified")?;
        if let Some((token, live)) = owner_check
            && (!live.load(AtomicOrdering::Acquire)
                || inner.link.as_ref().is_none_or(|link| link.token != token))
        {
            return Err(STALE);
        }
        Ok((inner, id))
    }

    fn stop(&self, id: &str) -> Result<(), &'static str> {
        self.stop_until(id, Instant::now() + STOP_LIMIT)
    }

    /// Stop within an absolute deadline shared with the caller's own waits.
    pub(super) fn stop_until(&self, id: &str, deadline: Instant) -> Result<(), &'static str> {
        let (main, groups) = {
            let mut inner = self.inner.lock().map_err(|_| UNVERIFIED)?;
            if inner.last_stopped.as_deref() == Some(id) {
                return Ok(());
            }
            if inner.stop_inflight.is_some() {
                if inner.stop_inflight.as_deref() != Some(id) {
                    return Err("stale_instance");
                }
                while inner.stop_inflight.as_deref() == Some(id) && Instant::now() < deadline {
                    drop(inner);
                    std::thread::sleep(Duration::from_millis(50));
                    inner = self.inner.lock().map_err(|_| UNVERIFIED)?;
                }
                return if inner.last_stopped.as_deref() == Some(id) {
                    Ok(())
                } else {
                    Err(UNVERIFIED)
                };
            }
            let instance = inner
                .instance
                .as_mut()
                .filter(|instance| instance.id == id)
                .ok_or("stale_instance")?;
            instance.stopping = true;
            let main = instance.main;
            let groups = instance.groups.clone();
            inner.stop_inflight = Some(id.into());
            self.clear_deeplink_delivery(&mut inner);
            (main, groups)
        };
        // Send TERM before any package lookup, process scan or record write.
        if let Some((pid, start)) = main {
            let _ = process::signal_exact(pid, start, libc::SIGTERM);
        }
        let result = self.stop_instance(id, deadline, main, groups);
        if let Ok(mut inner) = self.inner.lock() {
            inner.stop_inflight = None;
            if result.is_err()
                && let Some(instance) = &mut inner.instance
                && instance.id == id
            {
                instance.stop_unverified = true;
            }
        }
        result
    }

    fn installed_for_stop(&self) -> io::Result<Option<store::Installed>> {
        #[cfg(test)]
        if let Some(hook) = self
            .hooks
            .lock()
            .ok()
            .and_then(|h| h.installed_record.clone())
        {
            return hook();
        }
        store::installed_record()
    }

    fn stop_instance(
        &self,
        id: &str,
        deadline: Instant,
        main: Option<(i32, u64)>,
        mut groups: BTreeMap<PathBuf, Option<process::Identity>>,
    ) -> Result<(), &'static str> {
        // Observations of the graceful phase end at the escalation point, so
        // a process that keeps a read pending cannot delay SIGKILL; those
        // after it share the stop's absolute deadline.
        let escalate_at = deadline
            .checked_sub(KILL_GRACE)
            .unwrap_or_else(Instant::now);
        let mut grace = process::Budget::until(escalate_at);
        let mut last = process::Budget::until(deadline);
        // Only the proof needs the package record. The loop below verifies
        // and retains descendants without a separate scan under the lock.
        let records = self
            .installed_for_stop()
            .ok()
            .flatten()
            .map(|record| record.identities);
        let mut killed = false;
        while Instant::now() < deadline {
            let before = {
                let inner = self.inner.lock().map_err(|_| UNVERIFIED)?;
                if let Some(instance) = &inner.instance {
                    if instance.id != id {
                        return Err("stale_instance");
                    }
                    groups.extend(
                        instance
                            .groups
                            .iter()
                            .map(|(group, stamp)| (group.clone(), *stamp)),
                    );
                }
                inner.instance.clone()
            };
            // A stop is proven only by a successful re-verification of the
            // instance, including its descendant anchors: an unverifiable or
            // escaped descendant keeps the record, so no package change or
            // export can follow.
            let budget = if killed { &mut last } else { &mut grace };
            let mut observed = before.clone();
            let verified = match (&mut observed, &records) {
                (_, None) => Err(()),
                (Some(instance), Some(records)) => self
                    .scan_instance(instance, records, &mut *budget)
                    .map(|pids| pids.is_empty() && instance.spawned.is_empty())
                    .map_err(|_| ()),
                (None, Some(_)) => Ok(true),
            };
            // A scope discovered by this scan can outlive its last known
            // process. Check it now, even if no PID or anchor remains.
            let new_groups = observed
                .iter()
                .flat_map(|instance| instance.groups.keys())
                .filter(|group| !groups.contains_key(*group));
            let quiet = verified == Ok(true)
                && groups
                    .keys()
                    .chain(new_groups)
                    .all(|group| self.group_populated(group).is_ok_and(|populated| !populated))
                && records.as_ref().is_some_and(|records| {
                    process::scan(records, &mut *budget).is_ok_and(|matches| matches.is_empty())
                });
            let mut inner = self.inner.lock().map_err(|_| UNVERIFIED)?;
            if inner
                .instance
                .as_ref()
                .is_some_and(|instance| instance.id != id)
            {
                return Err("stale_instance");
            }
            // Commit only if the lock-free observation still holds: the
            // instance is unchanged, no launch started meanwhile, and it was
            // completed within the stop's deadline (a late empty scan proves
            // nothing about the 8 second limit).
            if quiet
                && Instant::now() < deadline
                && !inner.any_in_flight()
                && inner.instance == before
            {
                inner.instance = None;
                inner.last_stopped = Some(id.into());
                inner.launches.clear();
                inner.pending_deeplinks.clear();
                inner.focus_intent = None;
                inner.window_seen = false;
                let _ = fs::remove_file(instance_record());
                return Ok(());
            }
            if let Some(observed) = observed {
                let _ = self.keep_observation(&mut inner, &before, observed, verified.is_ok());
            }
            // Escalate using committed anchors only, including any groups
            // adopted on this very iteration.
            let escalation = (!killed && Instant::now() >= escalate_at).then(|| {
                if let Some(instance) = &inner.instance {
                    groups.extend(instance.groups.clone());
                    instance.spawned.clone()
                } else {
                    BTreeMap::new()
                }
            });
            drop(inner);
            if let Some(spawned) = escalation {
                killed = true;
                for (&pid, &start) in main.iter().map(|(pid, start)| (pid, start)).chain(&spawned) {
                    let _ = process::signal_exact(pid, start, libc::SIGKILL);
                }
                for (group, stamp) in &groups {
                    if let Some(stamp) = stamp {
                        let _ = process::kill_group(group, *stamp);
                    }
                }
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        Err(UNVERIFIED)
    }

    /// Adopt a successful re-verification (new descendants, scope groups)
    /// while the record is unchanged since its snapshot. The verified anchors
    /// replace the record in memory even when the write fails: the old ones
    /// could no longer see a child that later loses its parent, so nothing
    /// could then be proven stopped. An unwritten record is reported unknown
    /// and written again on the next observation.
    fn keep_observation(
        &self,
        inner: &mut Inner,
        before: &Option<Instance>,
        mut observed: Instance,
        verified: bool,
    ) -> io::Result<()> {
        if !verified {
            // A migration can be seen before an unrelated check fails. If
            // the process then exits, its scope may stay busy across retries.
            // Merge only new paths into the same instance, never the staged
            // PIDs or stamps. None blocks proof but cannot authorize a kill.
            let Some(original) = before else { return Ok(()) };
            let Some(current) = inner.instance.as_mut().filter(|i| i.id == original.id) else {
                return Ok(());
            };
            let count = current.groups.len();
            for group in observed.groups.into_keys() {
                if !original.groups.contains_key(&group) {
                    current.groups.entry(group).or_insert(None);
                }
            }
            if current.groups.len() == count {
                return Ok(());
            }
            observed = current.clone();
        } else if inner.instance != *before
            || (before.as_ref() == Some(&observed) && !observed.unpersisted)
        {
            return Ok(());
        }
        let written = self.persist_instance(&observed);
        observed.unpersisted = written.is_err();
        inner.instance = Some(observed);
        written
    }

    fn run_job(&self, mut job: store::Job, lease_id: &str, policy: u64, owner: &str) {
        let permit = permit(&job.job_id);
        let run = || -> Result<Option<(PathBuf, artifact::Manifest)>, &'static str> {
            if let Some(target) = &job.target {
                let base = artifact::base_disk().map_err(|_| "artifact_unverified")?;
                if Some(&base) != job.base.as_ref() {
                    return Err("artifact_unverified");
                }
                let coexist = job
                    .old
                    .as_ref()
                    .map_or((0, 0), |old| (old.peak_bytes, old.peak_inodes));
                artifact::stage(
                    &job.job_id,
                    &target.manifest_sha256,
                    &target.version,
                    &base,
                    coexist,
                )
                .map(Some)
            } else {
                Ok(None)
            }
        };
        let result = run().and_then(|stage| {
            if job.target.is_some() {
                self.refresh_mime_cache_if_needed();
            }
            self.settle(None);
            {
                let inner = self.inner.lock().map_err(|_| "package_failed")?;
                if inner
                    .lease
                    .as_ref()
                    .is_none_or(|lease| lease.id != lease_id)
                    || self.proof(&inner, Some(&job.job_id)) != Proof::Clear
                {
                    return Err(UNVERIFIED);
                }
                if let Some(target) = &job.target {
                    if self.event_owner.borrow().as_deref() != Some(owner) {
                        return Err(STALE);
                    }
                    self.check_install(&inner, policy, target)?;
                    let root = artifact::data_root().map_err(|_| "artifact_unverified")?;
                    if let Some((path, manifest)) = &stage {
                        let coexist = job
                            .old
                            .as_ref()
                            .map_or((0, 0), |old| (old.peak_bytes, old.peak_inodes));
                        let allocated =
                            artifact::allocated(path).map_err(|_| "artifact_unverified")?;
                        artifact::capacity(&root, manifest, coexist, allocated)?;
                    }
                    let pid = i32::try_from(std::process::id()).map_err(|_| "package_failed")?;
                    let start = process::start_time(pid).map_err(|_| "package_failed")?;
                    let _admission_lock = admission_lock().map_err(|_| "package_failed")?;
                    store::write(
                        &permit,
                        &json!({"job_id":job.job_id, "pid":pid, "start":start}),
                    )
                    .map_err(|_| "package_failed")?;
                }
                job.state = store::JobState::Running;
                job.persist().map_err(|_| "package_failed")?;
                if inner.link.as_ref().is_some_and(|link| link.token == owner) {
                    self.emit(&inner, Event::Job, json!({"job":job.projection()}));
                }
            }
            store::execute(&mut job, stage, &permit).map_err(|_| "package_failed")?;
            if job.target.is_some() {
                if !session::mime_verified(&self.user) {
                    job.dirty = true;
                    return Err("package_failed");
                }
                session::probe_dependencies(&self.user);
            }
            Ok(())
        });
        let _ = fs::remove_file(permit);
        job.state = if result.is_ok() {
            store::JobState::Succeeded
        } else {
            store::JobState::Failed
        };
        job.code = result.err().map(str::to_owned);
        let persisted = job.persist().is_ok();
        if persisted {
            store::discard_stage(&job);
        }
        let job_succeeded = result.is_ok() && persisted;
        if let Ok(mut inner) = self.inner.lock() {
            inner.active_job = None;
            // I-15: invalidate mime_verified cache immediately on package job completion.
            inner.mime_cache = None;
            if job_succeeded {
                inner.mime_heal_pending = true;
                inner.mime_heal_backoff_until = None;
            }
            if !persisted {
                job.state = store::JobState::Unknown;
                self.close_policy(&mut inner);
            }
            if inner.link.as_ref().is_some_and(|link| link.token == owner) {
                self.emit(&inner, Event::Job, json!({"job":job.projection()}));
            }
        }
        if job_succeeded && !self.maintenance {
            self.maybe_heal_mime_index();
        }
    }

    fn reconcile_packages(&self) -> bool {
        if !store::unsettled().unwrap_or(false) {
            return false;
        }
        {
            let Ok(mut inner) = self.inner.lock() else {
                return false;
            };
            if inner.active_job.is_some()
                || inner.reconciling
                || inner.shutdown
                || inner
                    .lease
                    .as_ref()
                    .is_some_and(|lease| lease.purpose == Purpose::Backup)
            {
                return false;
            }
            inner.reconciling = true;
        }
        let candidate = store::settle_old_jobs();
        let settled_now = matches!(candidate, Ok(None)) && !store::unsettled().unwrap_or(true);
        let Ok(mut inner) = self.inner.lock() else {
            return false;
        };
        inner.reconciling = false;
        let Ok(Some(mut job)) = candidate else {
            if settled_now {
                inner.mime_cache = None;
                inner.mime_heal_pending = true;
                inner.mime_heal_backoff_until = None;
            }
            drop(inner);
            if settled_now && !self.maintenance {
                self.maybe_heal_mime_index();
            }
            return false;
        };
        if inner.instance.is_some()
            || inner.instance_unverified
            || inner.shutdown
            || inner
                .lease
                .as_ref()
                .is_some_and(|lease| lease.purpose == Purpose::Backup)
        {
            return false;
        }
        inner.active_job = Some(job.job_id.clone());
        drop(inner);

        let admitted = store::recovery_identities(&job)
            .and_then(|identities| process::scan(&identities, &mut process::Budget::new()))
            .is_ok_and(|found| found.is_empty());
        if admitted {
            job.state = store::JobState::Running;
            job.code = None;
            let result = job.persist().and_then(|()| store::recover(&mut job));
            job.state = if result.is_ok() {
                store::JobState::Succeeded
            } else {
                store::JobState::Failed
            };
            job.code = result.err().map(|_| "package_failed".into());
            if job.persist().is_ok() {
                store::discard_stage(&job);
            }
            if !job.dirty && job.target.is_some() && !self.maintenance {
                session::probe_dependencies(&self.user);
            }
        }
        let recovered_ok = admitted && job.state == store::JobState::Succeeded;
        if let Ok(mut inner) = self.inner.lock() {
            inner.active_job = None;
            // I-15: invalidate mime_verified cache immediately on package job completion.
            inner.mime_cache = None;
            if recovered_ok {
                inner.mime_heal_pending = true;
                inner.mime_heal_backoff_until = None;
            }
        }
        if recovered_ok && !self.maintenance {
            self.maybe_heal_mime_index();
        }
        admitted
    }
}

struct RuntimeWriteGate<'a> {
    runtime: &'a Runtime,
}

impl mime_index::WriteGate for RuntimeWriteGate<'_> {
    fn is_open(&self) -> bool {
        self.runtime
            .inner
            .lock()
            .is_ok_and(|inner| Runtime::mime_heal_gate_open_locked(&inner))
            && self.runtime.transaction_inactive()
    }

    fn begin_write(&self) -> Option<mime_index::WriteGuard<'_>> {
        let mut inner = self.runtime.inner.lock().ok()?;
        if !Runtime::mime_heal_gate_open_locked(&inner) || !self.runtime.transaction_inactive() {
            return None;
        }
        inner.mime_heal_writing = true;
        drop(inner);
        let runtime = self.runtime;
        Some(mime_index::WriteGuard::new(move || {
            if let Ok(mut inner) = runtime.inner.lock() {
                inner.mime_heal_writing = false;
            }
        }))
    }
}

fn permit(job: &str) -> PathBuf {
    Path::new(session::RUNTIME)
        .join("admission")
        .join(format!("permit-{job}"))
}

fn admission_lock() -> io::Result<fs::File> {
    let path = Path::new(session::RUNTIME).join("admission/admission.lock");
    let file = fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .mode(0o600)
        .read(true)
        .write(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)?;
    if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(file)
}

fn matching_lease<'a>(
    inner: &'a Inner,
    token: &str,
    id: &str,
    generation: u64,
) -> Result<&'a Lease, &'static str> {
    inner
        .lease
        .as_ref()
        .filter(|lease| lease.id == id && lease.owner == token && lease.generation == generation)
        .ok_or(STALE)
}

fn quiescence(lease: &Lease, state: Proof) -> Value {
    json!({"lease_id":lease.id, "purpose":lease.purpose, "state":state})
}

fn compare(a: &str, b: &str) -> Option<Ordering> {
    Some(wire::version_parts(a)?.compare(wire::version_parts(b)?))
}

fn revoked_version(ledger: &[String], target: &str) -> bool {
    ledger
        .iter()
        .any(|version| compare(version, target) == Some(Ordering::Equal))
}

fn now() -> Option<i64> {
    let seconds =
        i64::try_from(SystemTime::now().duration_since(UNIX_EPOCH).ok()?.as_secs()).ok()?;
    // The image and directory formats postdate 2025. Reject an uninitialized RTC.
    (seconds >= 1_735_689_600).then_some(seconds)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn connection_ids() -> (String, String, String) {
        ("1".repeat(32), "2".repeat(32), "4".repeat(32))
    }

    #[test]
    fn a_lease_requires_the_original_connection_and_session_generation() {
        let (_, client, lease) = connection_ids();
        let inner = Inner {
            lease: Some(Lease {
                id: lease.clone(),
                purpose: Purpose::Backup,
                owner: client.clone(),
                generation: 7,
                last_clear: true,
            }),
            ..Inner::default()
        };
        assert!(matching_lease(&inner, &client, &lease, 7).is_ok());
        assert!(matching_lease(&inner, &client, &lease, 8).is_err());
        assert!(matching_lease(&inner, &"a".repeat(32), &lease, 7).is_err());
    }

    #[test]
    fn revocation_compares_debian_version_equivalence_and_order() {
        let order = ["1:2.0~rc1-1", "1:2.0-1", "1:2.0-1+b1", "2:1.0-1"];
        for pair in order.windows(2) {
            assert_eq!(compare(pair[0], pair[1]), Some(Ordering::Less));
        }
        assert!(revoked_version(&["01:02.0-01".into()], "1:2.0-1"));
    }

    #[tokio::test]
    async fn ping_keeps_desktop_capabilities_during_state_contention() {
        let (boot, _, _) = connection_ids();
        let user = Arc::new(GuestUser::current(PathBuf::from("/nonexistent")));
        let chromium = ChromiumPauseController::new(Arc::clone(&user));
        let runtime = Runtime::new(
            user,
            boot.clone(),
            true,
            Arc::new(Supervisor::new(boot, None)),
            chromium,
        );
        runtime
            .capabilities
            .store(OAUTH_CAPABILITY | APPS_CAPABILITY, AtomicOrdering::Release);
        let expected = json!(["desktop_control_v1", "desktop_oauth_v1", "desktop_apps_v1"]);
        let _busy = runtime.inner.lock().unwrap();
        let mut response = json!({"capabilities":[]});
        runtime.ping(&mut response);
        assert_eq!(response["capabilities"], expected);
    }

    #[tokio::test]
    async fn oauth_uses_the_frozen_typed_projection_and_rejects_old_connection() {
        let (boot, client, _) = connection_ids();
        let user = Arc::new(GuestUser::current(PathBuf::from("/nonexistent")));
        let chromium = ChromiumPauseController::new(Arc::clone(&user));
        let runtime = Runtime::new(
            user,
            boot.clone(),
            true,
            Arc::new(Supervisor::new(boot, None)),
            chromium,
        );
        let old = Connection::new(runtime.clone()).unwrap();
        let new = Connection::new(runtime.clone()).unwrap();
        let mut events = new.receiver();
        let payload = json!({"app_id":APP, "instance_id":"3".repeat(32), "stage":"browser_opened"});
        {
            let mut inner = runtime.inner.lock().unwrap();
            inner.session = Some("session".into());
            inner.generation = 7;
            inner.link = Some(Link {
                token: old.token.clone(),
                client: client.clone(),
                events: vec![],
            });
            runtime.emit(&inner, Event::Oauth, payload.clone());
            assert!(events.try_recv().is_err());
            inner.link.as_mut().unwrap().events = vec![Event::Oauth];
            runtime.emit(&inner, Event::Oauth, payload);
            inner.link.as_mut().unwrap().token = new.token.clone();
        }
        let (token, event) = events.try_recv().unwrap();
        assert!(!new.matches(&token));
        assert!(!old.matches(&token));
        let raw = wire::vector("oauth");
        assert_eq!(event, serde_json::from_str::<Value>(raw).unwrap());
    }

    #[test]
    fn session_reprobe_backoff_is_rate_limited_bounded_and_resets_on_recovery_or_new_session() {
        let mut backoff = SessionProbeBackoff::default();
        let t0 = Instant::now();

        // Not base_ready -> never arms or triggers.
        assert!(!backoff.observe(Some("tok1"), false, false, t0));
        assert!(!backoff.observe(Some("tok1"), false, false, t0 + Duration::from_secs(60)));

        // First base_ready observation with missing session.json arms the initial 5s delay.
        assert!(!backoff.observe(Some("tok1"), true, false, t0));
        assert!(!backoff.observe(Some("tok1"), true, false, t0 + Duration::from_secs(4)));

        // After 5s, attempt 1 triggers and blocks concurrent probes while in flight.
        let t1 = t0 + REPROBE_DELAYS[0];
        assert!(backoff.observe(Some("tok1"), true, false, t1));
        assert!(!backoff.observe(Some("tok1"), true, false, t1 + Duration::from_secs(100)));

        // Finishing attempt 1 arms attempt 2 after REPROBE_DELAYS[1] (10s).
        let mut cursor = t1 + Duration::from_secs(1);
        backoff.finish(cursor);
        for &delay in &REPROBE_DELAYS[1..] {
            assert!(!backoff.observe(Some("tok1"), true, false, cursor + delay - Duration::from_secs(1)));
            cursor += delay;
            assert!(backoff.observe(Some("tok1"), true, false, cursor));
            backoff.finish(cursor);
        }

        // Budget exhausted for tok1 -> stops probing even much later.
        assert!(!backoff.observe(Some("tok1"), true, false, cursor + Duration::from_secs(600)));

        // Recovery resets budget so a later failure in the same session can self-heal again.
        let t_recover = cursor + Duration::from_secs(601);
        assert!(!backoff.observe(Some("tok1"), true, true, t_recover));
        assert!(!backoff.observe(Some("tok1"), true, false, t_recover + Duration::from_secs(1)));
        assert!(backoff.observe(
            Some("tok1"),
            true,
            false,
            t_recover + Duration::from_secs(1) + REPROBE_DELAYS[0]
        ));
        backoff.finish(t_recover + Duration::from_secs(10));

        // New session token resets attempt budget cleanly.
        let t_new = t_recover + Duration::from_secs(11);
        assert!(!backoff.observe(Some("tok2"), true, false, t_new));
        assert!(backoff.observe(Some("tok2"), true, false, t_new + REPROBE_DELAYS[0]));
    }

    fn fake_installed(version: &str) -> store::Installed {
        serde_json::from_value(json!({
            "version": version,
            "manifest_sha256": "a".repeat(64),
            "identities": [],
            "sandbox": "/usr/lib/claude-desktop/chrome-sandbox",
            "peak_bytes": 1024,
            "peak_inodes": 16,
        }))
        .unwrap()
    }

    fn fake_identity(ino: u64) -> process::Identity {
        serde_json::from_value(json!({"dev": 1, "ino": ino})).unwrap()
    }

    #[test]
    fn package_probe_only_exposes_settled_installations_and_keeps_process_identities() {
        let mut record = fake_installed("1.0.0-1");
        record.identities.insert(fake_identity(42));
        for pending in [Some(false), Some(true), None] {
            for (installed, settled_state) in [
                (Ok(Some(record.clone())), "installed"),
                (Ok(None), "absent"),
                (Err(store::invalid()), "unknown"),
            ] {
                let probe = PackageProbe::from_readings(installed, pending.ok_or_else(store::invalid));
                let snapshot = Runtime::projection(
                    &Inner::default(),
                    "ready",
                    "ready",
                    "ready",
                    &probe,
                    &Ok(BTreeSet::new()),
                    &window::Snapshot::default(),
                );
                let entry = &snapshot["entries"][0];
                let expected = if pending == Some(false) { settled_state } else { "incomplete" };
                assert_eq!(entry["install_state"], expected, "{pending:?}, {settled_state}");
                assert_eq!(probe.identities().contains(&fake_identity(42)), settled_state == "installed");
                if expected == "installed" {
                    assert_eq!(entry["app_version"], record.version);
                    assert_eq!(entry["manifest_sha256"], record.manifest_sha256);
                } else {
                    assert!(entry.get("app_version").is_none());
                    assert!(entry.get("manifest_sha256").is_none());
                }
            }
        }
    }

    type StartedUnits = Arc<Mutex<Vec<(String, Vec<String>)>>>;

    struct Harness {
        runtime: Arc<Runtime>,
        conn: Arc<Connection>,
        boot: String,
        client: String,
        started_units: StartedUnits,
        stopped_units: Arc<Mutex<Vec<String>>>,
        populated_groups: Arc<Mutex<BTreeSet<PathBuf>>>,
        pid_cgroups: Arc<Mutex<BTreeMap<i32, PathBuf>>>,
        mime_ok: Arc<AtomicBool>,
        mime_calls: Arc<AtomicU64>,
        window_snapshot: Arc<Mutex<window::Snapshot>>,
        window_activate_result: Arc<Mutex<Option<window::Snapshot>>>,
        window_activate_calls: Arc<AtomicU64>,
        session_token: Arc<Mutex<Option<String>>>,
        live_pids: Arc<Mutex<BTreeSet<i32>>>,
    }

    impl Harness {
        fn new() -> Self {
            let (boot, client, _) = connection_ids();
            let user = Arc::new(GuestUser::current(PathBuf::from("/nonexistent")));
            let chromium = ChromiumPauseController::new(Arc::clone(&user));
            let runtime = Runtime::new(
                user,
                boot.clone(),
                true,
                Arc::new(Supervisor::new(boot.clone(), None)),
                chromium,
            );
            let conn = Connection::new(Arc::clone(&runtime)).unwrap();

            let started_units: StartedUnits = Arc::default();
            let stopped_units: Arc<Mutex<Vec<String>>> = Arc::default();
            let populated_groups: Arc<Mutex<BTreeSet<PathBuf>>> = Arc::default();
            let pid_cgroups: Arc<Mutex<BTreeMap<i32, PathBuf>>> = Arc::default();
            let mime_ok = Arc::new(AtomicBool::new(true));
            let mime_calls = Arc::new(AtomicU64::new(0));
            let window_snapshot = Arc::new(Mutex::new(window::Snapshot::test_none(false)));
            let window_activate_result: Arc<Mutex<Option<window::Snapshot>>> =
                Arc::new(Mutex::new(None));
            let window_activate_calls = Arc::new(AtomicU64::new(0));
            let session_token = Arc::new(Mutex::new(Some("sess-1".to_owned())));
            let live_pids: Arc<Mutex<BTreeSet<i32>>> = Arc::default();

            {
                let mut hooks = runtime.hooks.lock().unwrap();
                let started = Arc::clone(&started_units);
                hooks.start = Some(Arc::new(move |unit, body| {
                    started.lock().unwrap().push((
                        unit.to_owned(),
                        body.iter().map(|s| (*s).to_owned()).collect(),
                    ));
                    Ok(())
                }));
                let stopped = Arc::clone(&stopped_units);
                hooks.stop_unit = Some(Arc::new(move |unit| {
                    stopped.lock().unwrap().push(unit.to_owned());
                }));
                let populated = Arc::clone(&populated_groups);
                hooks.populated = Some(Arc::new(move |group| {
                    Ok(populated.lock().unwrap().contains(group))
                }));
                let m_ok = Arc::clone(&mime_ok);
                let m_calls = Arc::clone(&mime_calls);
                hooks.mime_verified = Some(Arc::new(move || {
                    m_calls.fetch_add(1, AtomicOrdering::SeqCst);
                    m_ok.load(AtomicOrdering::SeqCst)
                }));
                let snap = Arc::clone(&window_snapshot);
                hooks.window_sample = Some(Arc::new(move |_| {
                    let s = snap.lock().unwrap();
                    Ok(if s.active_app() {
                        window::Snapshot::test_app()
                    } else if s.focus(None)["target"] == "browser" {
                        if s.has_window {
                            window::Snapshot::test_browser_with_app_window()
                        } else {
                            window::Snapshot::test_browser()
                        }
                    } else {
                        window::Snapshot::test_none(s.has_window)
                    })
                }));
                let act_res = Arc::clone(&window_activate_result);
                let act_calls = Arc::clone(&window_activate_calls);
                hooks.window_activate = Some(Arc::new(move |_, _| {
                    act_calls.fetch_add(1, AtomicOrdering::SeqCst);
                    let guard = act_res.lock().unwrap();
                    Ok(guard.as_ref().map(|s| {
                        if s.active_app() {
                            window::Snapshot::test_app()
                        } else if s.focus(None)["target"] == "browser" {
                            if s.has_window {
                                window::Snapshot::test_browser_with_app_window()
                            } else {
                                window::Snapshot::test_browser()
                            }
                        } else {
                            window::Snapshot::test_none(s.has_window)
                        }
                    }))
                }));
                hooks.launch_prereq = Some(Arc::new(|inner| {
                    if inner.session.is_none() {
                        Err(STALE)
                    } else {
                        Ok(())
                    }
                }));
                hooks.launch_installed = Some(Arc::new(|_| Ok(fake_installed("1.0.0-1"))));
                hooks.proof_clear = Some(Arc::new(|| Some(Proof::Clear)));
                hooks.persist_instance = Some(Arc::new(|_| Ok(())));
                let cgroups = Arc::clone(&pid_cgroups);
                hooks.pid_cgroup = Some(Arc::new(move |pid| {
                    cgroups
                        .lock()
                        .unwrap()
                        .get(&pid)
                        .cloned()
                        .ok_or_else(store::invalid)
                }));
                hooks.pid_start_time = Some(Arc::new(|pid| Ok(u64::try_from(pid).unwrap_or(1))));
                hooks.register = Some(Arc::new(|instance, group, pid| {
                    let stamp = instance.groups.get_mut(&group).ok_or_else(store::invalid)?;
                    let id = fake_identity(100);
                    if stamp.is_some_and(|existing| existing != id) {
                        return Err(store::invalid());
                    }
                    *stamp = Some(id);
                    instance
                        .spawned
                        .insert(pid, u64::try_from(pid).unwrap_or(1));
                    Ok(())
                }));
                let tok = Arc::clone(&session_token);
                hooks.session_token = Some(Arc::new(move || {
                    tok.lock().unwrap().clone().ok_or_else(store::invalid)
                }));
                let lp = Arc::clone(&live_pids);
                hooks.scan_instance = Some(Arc::new(move |_| Ok(lp.lock().unwrap().clone())));
                hooks.browser_open = Some(Arc::new(|_| Ok(())));
                hooks.revoked_store = Some(Arc::new(|_| Ok(())));
                hooks.installed_identities = Some(Arc::new(BTreeSet::new));
            }

            {
                let mut inner = runtime.inner.lock().unwrap();
                inner.local_available = true;
                inner.session = Some("sess-1".into());
                inner.generation = 1;
                inner.policy = Policy {
                    generation: 1,
                    allow_launch: true,
                    allow_install: true,
                    revoked: vec![],
                };
                inner.link = Some(Link {
                    token: conn.token.clone(),
                    client: client.clone(),
                    events: vec![
                        Event::State,
                        Event::Focus,
                        Event::Job,
                        Event::Quiesced,
                        Event::Oauth,
                    ],
                });
                inner.mime_cache = Some(MimeCache {
                    session_generation: 1,
                    verified_at: Instant::now(),
                });
            }
            runtime.event_owner.send_replace(Some(conn.token.clone()));

            Self {
                runtime,
                conn,
                boot,
                client,
                started_units,
                stopped_units,
                populated_groups,
                pid_cgroups,
                mime_ok,
                mime_calls,
                window_snapshot,
                window_activate_result,
                window_activate_calls,
                session_token,
                live_pids,
            }
        }

        fn probe(&self) -> Option<PlatformProbe> {
            Some(PlatformProbe {
                token: self.session_token.lock().unwrap().clone(),
                session: "ready",
                resource: "ready",
                device: "ready",
                base_ready: true,
                package: PackageProbe {
                    state: "installed",
                    installed: Some(fake_installed("1.0.0-1")),
                },
                at: Instant::now(),
                job: None,
                reprobe_seq: 0,
                mime_checked_at: None,
            })
        }

        fn group_for(&self, unit: &str) -> PathBuf {
            process::slice(self.runtime.user.uid()).join(unit)
        }
    }

    // I-1 & I-2: protocol-agnostic portal/open/browser deeplink entry & exact raw byte delivery.
    #[tokio::test]
    async fn deeplink_accepts_portal_callback_open_and_browser_claude_url_byte_for_byte() {
        let h = Harness::new();
        let corpus = [
            "claude://login/google-auth?code=abc&hop_nonce=xyz",
            "claude://claude.ai/magic-link#part1:part2",
            "claude://claude.ai/sso-callback?code=c&state=s",
            "claude://claude.ai/mcp-auth-callback/sdk?state=s&code=c",
            "claude://claude.ai/new?q=hello&surface=chat",
            "claude://code/new?source=desktop_action",
        ];

        // Cold start directly via Callback from arbitrary non-Chromium (Portal) PID.
        h.runtime
            .local(
                99_001,
                local::Local::Callback {
                    url: corpus[0].into(),
                },
            )
            .unwrap();
        let (first_unit, first_body) = h.started_units.lock().unwrap().last().unwrap().clone();
        assert_eq!(
            first_body,
            vec!["/usr/local/bin/cch-desktop-client", "receive"]
        );
        let main_group = h.group_for(&first_unit);
        h.pid_cgroups.lock().unwrap().insert(500, main_group);
        let delivered = h.runtime.local(500, local::Local::Receive).unwrap();
        assert_eq!(delivered.as_deref(), Some(corpus[0]));
        assert_eq!(
            h.runtime.inner.lock().unwrap().instance.as_ref().unwrap().main,
            Some((500, 500))
        );

        // Mark window_seen = true so subsequent deeplinks spawn unique -link-<seq> units immediately.
        h.runtime.inner.lock().unwrap().window_seen = true;

        // Exercise Open, Browser(claude://...), and Callback across the rest of the golden corpus.
        for (idx, raw) in corpus.iter().enumerate().skip(1) {
            let op = match idx % 3 {
                0 => local::Local::Callback {
                    url: (*raw).to_owned(),
                },
                1 => local::Local::Open {
                    url: (*raw).to_owned(),
                },
                _ => local::Local::Browser {
                    url: (*raw).to_owned(),
                },
            };
            h.runtime.local(99_000 + idx as i32, op).unwrap();
            let (unit, _) = h.started_units.lock().unwrap().last().unwrap().clone();
            let group = h.group_for(&unit);
            let pid = 500 + idx as i32;
            h.pid_cgroups.lock().unwrap().insert(pid, group);
            let got = h.runtime.local(pid, local::Local::Receive).unwrap();
            assert_eq!(got.as_deref(), Some(*raw), "must deliver exact bytes for {raw}");
        }
    }

    // I-3: exact cgroup binding, one-shot consumption, and 60s TTL.
    #[tokio::test]
    async fn receive_enforces_exact_cgroup_one_shot_and_60s_ttl() {
        let h = Harness::new();
        let raw = "claude://claude.ai/magic-link#one-shot:token";
        h.runtime
            .local(
                10,
                local::Local::Callback {
                    url: raw.into(),
                },
            )
            .unwrap();
        let (unit, _) = h.started_units.lock().unwrap().last().unwrap().clone();
        let right_group = h.group_for(&unit);
        let wrong_group = h.group_for("cch-desktop-other.service");

        h.pid_cgroups.lock().unwrap().insert(101, wrong_group);
        assert!(h.runtime.local(101, local::Local::Receive).is_err());

        h.pid_cgroups.lock().unwrap().insert(102, right_group.clone());
        assert_eq!(
            h.runtime.local(102, local::Local::Receive).unwrap().as_deref(),
            Some(raw)
        );
        // Duplicate Receive on the same cgroup must be rejected.
        assert!(h.runtime.local(102, local::Local::Receive).is_err());

        // Expired record (> 60s) must be rejected.
        h.runtime.inner.lock().unwrap().window_seen = true;
        h.runtime
            .local(
                10,
                local::Local::Callback {
                    url: "claude://claude.ai/new?q=expired".into(),
                },
            )
            .unwrap();
        let (unit2, _) = h.started_units.lock().unwrap().last().unwrap().clone();
        let group2 = h.group_for(&unit2);
        {
            let mut inner = h.runtime.inner.lock().unwrap();
            inner.launches.get_mut(&group2).unwrap().reserved_at =
                Instant::now() - Duration::from_secs(61);
        }
        h.pid_cgroups.lock().unwrap().insert(103, group2);
        assert!(h.runtime.local(103, local::Local::Receive).is_err());
    }

    // I-4: Receive & Managed kind separation and full running gate under lock.
    #[tokio::test]
    async fn receive_and_managed_enforce_kind_separation_and_all_runtime_gates() {
        let h = Harness::new();
        // Cold start Managed -> Receive on Managed cgroup must fail.
        h.runtime.local(1, local::Local::Launch).unwrap();
        let (main_unit, _) = h.started_units.lock().unwrap().last().unwrap().clone();
        let main_group = h.group_for(&main_unit);
        h.pid_cgroups.lock().unwrap().insert(200, main_group.clone());
        assert!(h.runtime.local(200, local::Local::Receive).is_err());
        assert!(h.runtime.local(200, local::Local::Managed).is_ok());

        // Window seen -> Deliver cgroup -> Managed on Deliver cgroup must fail.
        h.runtime.inner.lock().unwrap().window_seen = true;
        let setup_deliver = |h: &Harness, url: &str, pid: i32| -> PathBuf {
            h.runtime
                .local(1, local::Local::Callback { url: url.into() })
                .unwrap();
            let (unit, _) = h.started_units.lock().unwrap().last().unwrap().clone();
            let group = h.group_for(&unit);
            h.pid_cgroups.lock().unwrap().insert(pid, group.clone());
            group
        };
        let _g1 = setup_deliver(&h, "claude://claude.ai/new?q=1", 201);
        assert!(h.runtime.local(201, local::Local::Managed).is_err());
        assert!(h.runtime.local(201, local::Local::Receive).is_ok());

        // Gate 1: Quiesce (lease) blocks both Receive and Managed.
        let _g2 = setup_deliver(&h, "claude://claude.ai/new?q=2", 202);
        {
            let mut inner = h.runtime.inner.lock().unwrap();
            inner.lease = Some(Lease {
                id: "4".repeat(32),
                purpose: Purpose::Backup,
                owner: h.conn.token.clone(),
                generation: 1,
                last_clear: false,
            });
        }
        assert!(h.runtime.local(202, local::Local::Receive).is_err());
        assert!(h.runtime.local(200, local::Local::Managed).is_err());
        h.runtime.inner.lock().unwrap().lease = None;

        // Gate 2: Exit (stopping) blocks both Receive and Managed.
        let _g3 = setup_deliver(&h, "claude://claude.ai/new?q=3", 203);
        h.runtime
            .inner
            .lock()
            .unwrap()
            .instance
            .as_mut()
            .unwrap()
            .stopping = true;
        assert!(h.runtime.local(203, local::Local::Receive).is_err());
        assert!(h.runtime.local(200, local::Local::Managed).is_err());
        h.runtime
            .inner
            .lock()
            .unwrap()
            .instance
            .as_mut()
            .unwrap()
            .stopping = false;

        // Gate 3: shutdown blocks both Receive and Managed.
        let _g4 = setup_deliver(&h, "claude://claude.ai/new?q=4", 204);
        h.runtime.inner.lock().unwrap().shutdown = true;
        assert!(h.runtime.local(204, local::Local::Receive).is_err());
        assert!(h.runtime.local(200, local::Local::Managed).is_err());
        h.runtime.inner.lock().unwrap().shutdown = false;

        // Gate 4: session generation change blocks both Receive and Managed.
        let _g5 = setup_deliver(&h, "claude://claude.ai/new?q=5", 205);
        *h.session_token.lock().unwrap() = Some("sess-2".into());
        assert!(h.runtime.local(205, local::Local::Receive).is_err());
        assert!(h.runtime.local(200, local::Local::Managed).is_err());
    }

    // I-5: deterministic barrier test for lock-free systemd-run, proof() == Busy, quiesce wait & cancel.
    #[tokio::test]
    async fn inflight_start_keeps_proof_busy_waits_in_quiesce_and_cancels_on_freeze() {
        let h = Harness::new();
        let (entered_tx, entered_rx) = std::sync::mpsc::channel::<String>();
        let (release_tx, release_rx) = std::sync::mpsc::channel::<()>();
        let release_rx = Arc::new(Mutex::new(release_rx));
        let entered_tx = Arc::new(Mutex::new(entered_tx));

        h.runtime.hooks.lock().unwrap().start = Some(Arc::new(move |unit, _| {
            entered_tx.lock().unwrap().send(unit.to_owned()).unwrap();
            release_rx.lock().unwrap().recv().unwrap();
            Ok(())
        }));

        let rt_launch = Arc::clone(&h.runtime);
        let launch_handle = std::thread::spawn(move || {
            rt_launch.local(
                1,
                local::Local::Callback {
                    url: "claude://claude.ai/sso-callback?code=c&state=s".into(),
                },
            )
        });

        // Wait deterministically until systemd-run is executing outside inner lock.
        let unit = entered_rx.recv_timeout(Duration::from_secs(2)).unwrap();

        // inner lock MUST be acquirable while start is blocked, and proof() MUST return Busy!
        {
            let inner = h.runtime.inner.lock().unwrap();
            assert!(inner.any_in_flight());
            assert_eq!(h.runtime.proof(&inner, None), Proof::Busy);
        }

        // Start Operation::Quiesce concurrently; it must wait while in_flight == true.
        let quiesce_conn = Arc::clone(&h.conn);
        let quiesce_payload = serde_json::to_vec(&json!({
            "id": "q1",
            "guestd_boot_id": h.boot,
            "client_session_id": h.client,
            "session_generation": 1,
            "op": "desktop_quiesce",
            "lease_id": "4".repeat(32),
            "purpose": "backup",
        }))
        .unwrap();
        let quiesce_task = tokio::spawn(async move {
            quiesce_conn.request("q1", &quiesce_payload, false).await
        });

        // Wait until Quiesce has recorded the lease and entered the wait loop.
        let deadline = Instant::now() + Duration::from_secs(2);
        loop {
            if h.runtime.inner.lock().unwrap().lease.is_some() {
                break;
            }
            assert!(Instant::now() < deadline, "quiesce did not register lease");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        // Quiesce must STILL be waiting (not settled with Clear) while start is in flight.
        assert!(!quiesce_task.is_finished());

        // Release start -> commit detects freeze, clears URL, retains group, stops unit outside lock.
        release_tx.send(()).unwrap();
        assert!(launch_handle.join().unwrap().is_err());

        let (reply, _) = quiesce_task.await.unwrap();
        assert_eq!(reply["ok"], true);
        assert_eq!(reply["quiescence"]["state"], "clear");
        assert_eq!(
            h.stopped_units.lock().unwrap().as_slice(),
            std::slice::from_ref(&unit)
        );

        let group = h.group_for(&unit);
        let inner = h.runtime.inner.lock().unwrap();
        assert!(inner.instance.as_ref().unwrap().groups.contains_key(&group));
        let launch = inner.launches.get(&group).unwrap();
        assert!(!launch.in_flight);
        assert_eq!(launch.kind, LaunchKind::Deliver(None));
    }

    // I-5: shutdown() waits up to 3.5s for in-flight launch before taking proof.
    #[tokio::test]
    async fn shutdown_waits_for_inflight_start_before_proof() {
        let h = Harness::new();
        let (entered_tx, entered_rx) = std::sync::mpsc::channel::<String>();
        let (release_tx, release_rx) = std::sync::mpsc::channel::<()>();
        let release_rx = Arc::new(Mutex::new(release_rx));
        let entered_tx = Arc::new(Mutex::new(entered_tx));

        h.runtime.hooks.lock().unwrap().start = Some(Arc::new(move |unit, _| {
            entered_tx.lock().unwrap().send(unit.to_owned()).unwrap();
            release_rx.lock().unwrap().recv().unwrap();
            Ok(())
        }));

        let rt_launch = Arc::clone(&h.runtime);
        let launch_handle = std::thread::spawn(move || rt_launch.local(1, local::Local::Launch));
        let _unit = entered_rx.recv_timeout(Duration::from_secs(2)).unwrap();

        // Clear instance BEFORE invoking shutdown so shutdown hits the `None` proof branch
        // and genuinely blocks waiting for `in_flight` to drain.
        h.runtime.inner.lock().unwrap().instance = None;
        let rt_shutdown = Arc::clone(&h.runtime);
        let shutdown_handle = std::thread::spawn(move || rt_shutdown.shutdown());

        let deadline = Instant::now() + Duration::from_secs(2);
        loop {
            if h.runtime.inner.lock().unwrap().shutdown {
                break;
            }
            assert!(Instant::now() < deadline);
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        // Shutdown must still be waiting while the in-flight launch has not completed.
        tokio::time::sleep(Duration::from_millis(120)).await;
        assert!(
            !shutdown_handle.is_finished(),
            "shutdown must wait while a launch is still in flight"
        );

        release_tx.send(()).unwrap();
        let _ = launch_handle.join().unwrap();
        assert_eq!(shutdown_handle.join().unwrap(), Ok(()));
    }

    // I-6: tick() never removes a cold-starting instance while start is in flight,
    // even if reserved_at is older than the 10s cold-start self-heal threshold.
    #[tokio::test]
    async fn tick_never_removes_cold_starting_instance_while_start_is_in_flight() {
        let h = Harness::new();
        let (entered_tx, entered_rx) = std::sync::mpsc::channel::<()>();
        let (release_tx, release_rx) = std::sync::mpsc::channel::<()>();
        let release_rx = Arc::new(Mutex::new(release_rx));
        let entered_tx = Arc::new(Mutex::new(entered_tx));

        h.runtime.hooks.lock().unwrap().start = Some(Arc::new(move |_, _| {
            entered_tx.lock().unwrap().send(()).unwrap();
            release_rx.lock().unwrap().recv().unwrap();
            Ok(())
        }));

        let rt_launch = Arc::clone(&h.runtime);
        let launch_handle = std::thread::spawn(move || rt_launch.local(1, local::Local::Launch));
        entered_rx.recv_timeout(Duration::from_secs(2)).unwrap();

        // Backdate reserved_at past COLD_START_SELF_HEAL (10s) so that only `!any_in_flight`
        // prevents tick() from removing the instance.
        {
            let mut inner = h.runtime.inner.lock().unwrap();
            let main_group = h.group_for(&inner.instance.as_ref().unwrap().unit());
            inner.launches.get_mut(&main_group).unwrap().reserved_at =
                Instant::now() - Duration::from_secs(11);
        }

        let mut probe = h.probe();
        h.runtime.tick(&mut probe);
        assert!(
            h.runtime.inner.lock().unwrap().instance.is_some(),
            "tick must never drop instance while start is in flight"
        );

        release_tx.send(()).unwrap();
        launch_handle.join().unwrap().unwrap();
        assert!(h.runtime.inner.lock().unwrap().instance.is_some());
    }

    // I-7: failed/timed-out start retains group & launch, reports Busy if late process populates, prunes >= 5s.
    #[tokio::test]
    async fn failed_launch_retains_tracking_reports_busy_on_late_process_and_prunes_after_5s() {
        let h = Harness::new();
        h.runtime.local(1, local::Local::Launch).unwrap();
        h.runtime.inner.lock().unwrap().window_seen = true;

        // Fail next start (simulating systemd-run timeout).
        let failed_unit = Arc::new(Mutex::new(String::new()));
        let fu = Arc::clone(&failed_unit);
        h.runtime.hooks.lock().unwrap().start = Some(Arc::new(move |unit, _| {
            *fu.lock().unwrap() = unit.to_owned();
            Err(io::Error::other("timeout"))
        }));

        assert!(
            h.runtime
                .local(
                    1,
                    local::Local::Callback {
                        url: "claude://claude.ai/new?q=timeout".into(),
                    }
                )
                .is_err()
        );
        let unit = failed_unit.lock().unwrap().clone();
        let group = h.group_for(&unit);

        // URL cleared, group & launch retained.
        {
            let inner = h.runtime.inner.lock().unwrap();
            assert!(inner.instance.as_ref().unwrap().groups.contains_key(&group));
            let launch = inner.launches.get(&group).unwrap();
            assert!(!launch.in_flight);
            assert_eq!(launch.kind, LaunchKind::Deliver(None));
        }

        // Before 5s: prune_launches keeps it even when unpopulated.
        {
            let mut inner = h.runtime.inner.lock().unwrap();
            h.runtime
                .prune_launches(&mut inner, Instant::now() + Duration::from_secs(4));
            assert!(inner.launches.contains_key(&group));
            assert!(inner.instance.as_ref().unwrap().groups.contains_key(&group));
        }

        // Late-arriving process makes group populated -> proof() MUST return Busy and prune skips it.
        h.populated_groups.lock().unwrap().insert(group.clone());
        {
            let mut inner = h.runtime.inner.lock().unwrap();
            assert_eq!(h.runtime.proof(&inner, None), Proof::Busy);
            h.runtime
                .prune_launches(&mut inner, Instant::now() + Duration::from_secs(6));
            assert!(inner.launches.contains_key(&group));
            assert!(inner.instance.as_ref().unwrap().groups.contains_key(&group));
        }

        // Once unpopulated and >= 5s old -> safely pruned from both launches and instance.groups.
        h.populated_groups.lock().unwrap().remove(&group);
        {
            let mut inner = h.runtime.inner.lock().unwrap();
            h.runtime
                .prune_launches(&mut inner, Instant::now() + Duration::from_secs(6));
            assert!(!inner.launches.contains_key(&group));
            assert!(!inner.instance.as_ref().unwrap().groups.contains_key(&group));
            // Main unit is never pruned by prune_launches.
            let main_group = h.group_for(&inner.instance.as_ref().unwrap().unit());
            assert!(inner.launches.contains_key(&main_group));
        }
    }

    // I-8: cold-start folding, queued secondary deeplinks flushed on window_seen, unique units, 10s self-heal.
    #[tokio::test]
    async fn cold_start_folds_launch_queues_secondary_deeplinks_uses_unique_units_and_self_heals_after_10s() {
        let h = Harness::new();
        h.runtime.local(1, local::Local::Launch).unwrap();
        let first_id = h.runtime.inner.lock().unwrap().instance.as_ref().unwrap().id.clone();
        assert_eq!(h.started_units.lock().unwrap().len(), 1);

        // Duplicate Launch while !window_seen folds without starting a second unit.
        let launch_payload = serde_json::to_vec(&json!({
            "id": "l2",
            "guestd_boot_id": h.boot,
            "client_session_id": h.client,
            "session_generation": 1,
            "op": "desktop_launch",
            "app_id": "claude-desktop",
            "policy_generation": 1,
        }))
        .unwrap();
        let (reply, _) = h.conn.request("l2", &launch_payload, false).await;
        assert_eq!(reply["ok"], true);
        assert_eq!(reply["instance_id"], first_id);
        assert_eq!(h.started_units.lock().unwrap().len(), 1);

        // Secondary Callback while !window_seen is queued without starting a unit.
        h.runtime
            .local(
                1,
                local::Local::Callback {
                    url: "claude://claude.ai/new?q=queued".into(),
                },
            )
            .unwrap();
        assert_eq!(h.started_units.lock().unwrap().len(), 1);
        assert_eq!(h.runtime.inner.lock().unwrap().pending_deeplinks.len(), 1);

        // tick observes window.has_window == true -> sets window_seen and flushes queued deeplink.
        *h.window_snapshot.lock().unwrap() = window::Snapshot::test_app();
        h.live_pids.lock().unwrap().insert(42);
        let mut probe = h.probe();
        h.runtime.tick(&mut probe);
        assert!(h.runtime.inner.lock().unwrap().window_seen);
        assert!(h.runtime.inner.lock().unwrap().pending_deeplinks.is_empty());
        assert_eq!(h.started_units.lock().unwrap().len(), 2);
        let (link_unit, _) = h.started_units.lock().unwrap()[1].clone();
        assert!(link_unit.contains("-link-1.service"), "got {link_unit}");

        // Windowless resident state (Cmd+W): activate returns None -> Launch starts unique -act-<seq> units.
        *h.window_activate_result.lock().unwrap() = None;
        h.runtime.local(1, local::Local::Launch).unwrap();
        h.runtime.local(1, local::Local::Launch).unwrap();
        let units: Vec<String> = h
            .started_units
            .lock()
            .unwrap()
            .iter()
            .map(|(u, _)| u.clone())
            .collect();
        assert!(units[2].contains("-act-2.service"), "got {}", units[2]);
        assert!(units[3].contains("-act-3.service"), "got {}", units[3]);

        // Self-heal upper bound: cold-starting instance (!window_seen && main.is_none()) removed after 10s.
        let h2 = Harness::new();
        h2.runtime.local(1, local::Local::Launch).unwrap();
        let main_group = {
            let inner = h2.runtime.inner.lock().unwrap();
            h2.group_for(&inner.instance.as_ref().unwrap().unit())
        };
        let mut probe2 = h2.probe();
        // Before 10s -> kept.
        h2.runtime.tick(&mut probe2);
        assert!(h2.runtime.inner.lock().unwrap().instance.is_some());
        // After 10s -> self-healed (removed).
        h2.runtime
            .inner
            .lock()
            .unwrap()
            .launches
            .get_mut(&main_group)
            .unwrap()
            .reserved_at = Instant::now() - Duration::from_secs(11);
        h2.runtime.tick(&mut probe2);
        assert!(h2.runtime.inner.lock().unwrap().instance.is_none());
    }

    // I-9: Policy refresh with allow_launch == true preserves pending deeplinks; allow_launch == false clears.
    #[tokio::test]
    async fn policy_refresh_preserves_pending_deeplinks_when_allowed_and_clears_when_disallowed() {
        let h = Harness::new();
        h.runtime
            .local(
                1,
                local::Local::Callback {
                    url: "claude://claude.ai/new?q=first".into(),
                },
            )
            .unwrap();
        h.runtime
            .local(
                1,
                local::Local::Callback {
                    url: "claude://claude.ai/new?q=second".into(),
                },
            )
            .unwrap();
        let instance_id = h.runtime.inner.lock().unwrap().instance.as_ref().unwrap().id.clone();
        h.runtime.inner.lock().unwrap().focus_intent = Some(FocusIntent {
            instance_id: instance_id.clone(),
            session_generation: 1,
            served_at: Instant::now(),
            active_at_serve: Some(json!({"target": "browser"})),
            nudged: false,
        });

        // Policy generation +1 with allow_launch = true preserves pending deeplinks & focus_intent.
        let allow_frame = serde_json::to_vec(&json!({
            "id": "p2",
            "guestd_boot_id": h.boot,
            "client_session_id": h.client,
            "session_generation": 1,
            "op": "desktop_policy",
            "policy_generation": 2,
            "allow_launch": true,
            "allow_install": true,
            "revoked": [],
        }))
        .unwrap();
        let (reply, _) = h.conn.request("p2", &allow_frame, true).await;
        assert_eq!(reply["ok"], true);
        {
            let inner = h.runtime.inner.lock().unwrap();
            assert_eq!(inner.pending_deeplinks.len(), 1);
            assert!(inner.focus_intent.is_some());
            assert!(inner.launches.values().any(|l| matches!(l.kind, LaunchKind::Deliver(Some(_)))));
        }

        // Policy generation +2 with allow_launch = false clears pending deeplinks & focus_intent.
        let deny_frame = serde_json::to_vec(&json!({
            "id": "p3",
            "guestd_boot_id": h.boot,
            "client_session_id": h.client,
            "session_generation": 1,
            "op": "desktop_policy",
            "policy_generation": 3,
            "allow_launch": false,
            "allow_install": false,
            "revoked": [],
        }))
        .unwrap();
        let (reply, _) = h.conn.request("p3", &deny_frame, true).await;
        assert_eq!(reply["ok"], true);
        {
            let inner = h.runtime.inner.lock().unwrap();
            assert!(inner.pending_deeplinks.is_empty());
            assert!(inner.focus_intent.is_none());
            assert!(inner.launches.values().all(|l| !matches!(l.kind, LaunchKind::Deliver(Some(_)))));
        }
    }

    // I-10: serialized Instance never contains any claude:// URL.
    #[tokio::test]
    async fn instance_serialization_never_contains_deeplink_url() {
        let h = Harness::new();
        h.runtime
            .local(
                1,
                local::Local::Callback {
                    url: "claude://login/google-auth?code=secret_code&hop_nonce=secret_nonce".into(),
                },
            )
            .unwrap();
        h.runtime
            .local(
                1,
                local::Local::Callback {
                    url: "claude://claude.ai/magic-link#secret_frag".into(),
                },
            )
            .unwrap();
        let serialized = serde_json::to_string(
            h.runtime.inner.lock().unwrap().instance.as_ref().unwrap(),
        )
        .unwrap();
        assert!(!serialized.contains("claude://"));
        assert!(!serialized.contains("secret_code"));
        assert!(!serialized.contains("secret_frag"));
    }

    // I-11: bounded queue (<= 4), 10s rate limit (<= 8), and 1s exact-URL dedup.
    #[tokio::test]
    async fn deeplink_queue_bound_rate_limit_and_1s_dedup() {
        let h = Harness::new();
        // 1. Exact duplicate within 1s folds and returns Ok without starting a new unit.
        h.runtime
            .local(
                1,
                local::Local::Callback {
                    url: "claude://claude.ai/new?q=dup".into(),
                },
            )
            .unwrap();
        assert_eq!(h.started_units.lock().unwrap().len(), 1);
        h.runtime
            .local(
                1,
                local::Local::Callback {
                    url: "claude://claude.ai/new?q=dup".into(),
                },
            )
            .unwrap();
        assert_eq!(h.started_units.lock().unwrap().len(), 1);
        assert_eq!(h.runtime.inner.lock().unwrap().deeplink_history.len(), 1);

        // 2. Bounded in-flight + queued Deliver total <= 4.
        for i in 2..=4 {
            h.runtime
                .local(
                    1,
                    local::Local::Callback {
                        url: format!("claude://claude.ai/new?q={i}"),
                    },
                )
                .unwrap();
        }
        assert!(
            h.runtime
                .local(
                    1,
                    local::Local::Callback {
                        url: "claude://claude.ai/new?q=5".into(),
                    }
                )
                .is_err()
        );

        // 3. Sliding 10s rate limit <= 8 (consume queued items so queue stays < 4).
        {
            let mut inner = h.runtime.inner.lock().unwrap();
            inner.window_seen = true;
            inner.pending_deeplinks.clear();
            for launch in inner.launches.values_mut() {
                if let LaunchKind::Deliver(slot) = &mut launch.kind {
                    *slot = None;
                }
            }
        }
        // History currently has 4 accepted entries; 4 more succeed (total 8), 9th fails.
        for i in 5..=8 {
            h.runtime
                .local(
                    1,
                    local::Local::Callback {
                        url: format!("claude://claude.ai/new?q={i}"),
                    },
                )
                .unwrap();
            let (unit, _) = h.started_units.lock().unwrap().last().unwrap().clone();
            let group = h.group_for(&unit);
            let pid = 600 + i;
            h.pid_cgroups.lock().unwrap().insert(pid, group);
            h.runtime.local(pid, local::Local::Receive).unwrap();
        }
        assert!(
            h.runtime
                .local(
                    1,
                    local::Local::Callback {
                        url: "claude://claude.ai/new?q=9".into(),
                    }
                )
                .is_err()
        );
    }

    fn open_link(h: &Harness, url: &str) -> io::Result<Option<String>> {
        h.runtime.local(1, local::Local::Open { url: url.into() })
    }

    /// Receive as `pid` inside the most recently started unit.
    fn receive_last(h: &Harness, pid: i32) -> io::Result<Option<String>> {
        let (unit, _) = h.started_units.lock().unwrap().last().unwrap().clone();
        h.pid_cgroups
            .lock()
            .unwrap()
            .insert(pid, h.group_for(&unit));
        h.runtime.local(pid, local::Local::Receive)
    }

    fn warm_harness() -> Harness {
        let h = Harness::new();
        h.runtime.local(1, local::Local::Launch).unwrap();
        h.runtime.inner.lock().unwrap().window_seen = true;
        h
    }

    /// Every started unit receives its link before its start returns.
    fn receive_during_start(
        h: &Harness,
        after: impl Fn(&Runtime, usize) -> io::Result<()> + Send + Sync + 'static,
    ) {
        let runtime = Arc::downgrade(&h.runtime);
        let started = Arc::clone(&h.started_units);
        let cgroups = Arc::clone(&h.pid_cgroups);
        h.runtime.hooks.lock().unwrap().start = Some(Arc::new(move |unit, _| {
            let runtime = runtime.upgrade().unwrap();
            let count = {
                let mut started = started.lock().unwrap();
                started.push((unit.to_owned(), vec![]));
                started.len()
            };
            let pid = 700 + i32::try_from(count).unwrap();
            let group = process::slice(runtime.user.uid()).join(unit);
            cgroups.lock().unwrap().insert(pid, group);
            assert!(runtime.local(pid, local::Local::Receive).unwrap().is_some());
            after(&runtime, count)
        }));
    }

    // I-11: a link already taken by its receiver still folds exact duplicates within 1s.
    #[tokio::test]
    async fn received_deeplink_folds_exact_duplicate_within_1s() {
        let raw = "claude://claude.ai/new?q=taken";
        let h = warm_harness();
        open_link(&h, raw).unwrap();
        assert_eq!(receive_last(&h, 601).unwrap().as_deref(), Some(raw));
        assert_eq!(open_link(&h, raw).unwrap(), None);
        assert_eq!(h.started_units.lock().unwrap().len(), 2);
        assert_eq!(h.runtime.inner.lock().unwrap().deeplink_history.len(), 1);
        assert!(h.runtime.local(601, local::Local::Receive).is_err());

        // Any byte difference is another link, even if the URLs are equivalent.
        for (pid, other) in [
            (602, "claude://claude.ai/new?q=takeN"),
            (603, "claude://claude.ai/new?q=%74aken"),
        ] {
            open_link(&h, other).unwrap();
            assert_eq!(receive_last(&h, pid).unwrap().as_deref(), Some(other));
        }
        assert_eq!(h.started_units.lock().unwrap().len(), 4);

        // Cold start: the duplicate must not be queued behind the first window.
        let h = Harness::new();
        open_link(&h, raw).unwrap();
        assert_eq!(receive_last(&h, 604).unwrap().as_deref(), Some(raw));
        open_link(&h, raw).unwrap();
        assert_eq!(h.started_units.lock().unwrap().len(), 1);
        assert!(h.runtime.inner.lock().unwrap().pending_deeplinks.is_empty());
    }

    #[tokio::test]
    async fn received_deeplink_is_delivered_again_after_the_window() {
        let raw = "claude://claude.ai/new?q=later";
        let h = warm_harness();
        open_link(&h, raw).unwrap();
        assert_eq!(receive_last(&h, 601).unwrap().as_deref(), Some(raw));
        for launch in h.runtime.inner.lock().unwrap().launches.values_mut() {
            launch.reserved_at = Instant::now() - DEEPLINK_DEDUP_WINDOW;
        }
        open_link(&h, raw).unwrap();
        assert_eq!(h.started_units.lock().unwrap().len(), 3);
        assert_eq!(receive_last(&h, 602).unwrap().as_deref(), Some(raw));
        assert_eq!(h.runtime.inner.lock().unwrap().deeplink_history.len(), 2);
    }

    #[tokio::test]
    async fn duplicate_deeplinks_racing_receive_and_start_deliver_once() {
        // Deterministic: taken while its start is still in flight.
        let raw = "claude://claude.ai/new?q=race";
        let h = warm_harness();
        receive_during_start(&h, move |runtime, count| {
            // Only the first start repeats the link, so a regression cannot recurse.
            if count == 2 {
                runtime.local(1, local::Local::Open { url: raw.into() })?;
            }
            Ok(())
        });
        open_link(&h, raw).unwrap();
        assert_eq!(h.started_units.lock().unwrap().len(), 2);

        // Concurrent requests around that receive.
        let h = warm_harness();
        receive_during_start(&h, |_, _| Ok(()));
        let barrier = std::sync::Barrier::new(4);
        std::thread::scope(|scope| {
            for _ in 0..4 {
                scope.spawn(|| {
                    barrier.wait();
                    open_link(&h, raw).unwrap();
                });
            }
        });
        assert_eq!(h.started_units.lock().unwrap().len(), 2);
        assert_eq!(h.runtime.inner.lock().unwrap().deeplink_history.len(), 1);
    }

    #[tokio::test]
    async fn received_deeplink_does_not_fold_across_revocation_session_instance_or_failure() {
        let raw = "claude://claude.ai/new?q=again";

        // Permission withdrawn: refused, not folded. Granted again: delivered.
        let h = warm_harness();
        open_link(&h, raw).unwrap();
        receive_last(&h, 601).unwrap();
        for (generation, allow) in [(2, false), (3, true)] {
            let frame = serde_json::to_vec(&json!({
                "id": "p",
                "guestd_boot_id": h.boot,
                "client_session_id": h.client,
                "session_generation": 1,
                "op": "desktop_policy",
                "policy_generation": generation,
                "allow_launch": allow,
                "allow_install": allow,
                "revoked": [],
            }))
            .unwrap();
            let (reply, _) = h.conn.request("p", &frame, true).await;
            assert_eq!(reply["ok"], true);
            assert_eq!(open_link(&h, raw).is_ok(), allow);
        }
        assert_eq!(h.started_units.lock().unwrap().len(), 3);
        assert_eq!(receive_last(&h, 602).unwrap().as_deref(), Some(raw));

        // New session.
        *h.session_token.lock().unwrap() = Some("sess-2".into());
        assert!(open_link(&h, raw).is_err());
        h.runtime.inner.lock().unwrap().policy.allow_launch = true;
        open_link(&h, raw).unwrap();
        assert_eq!(h.started_units.lock().unwrap().len(), 4);
        assert_eq!(receive_last(&h, 603).unwrap().as_deref(), Some(raw));

        // New instance once the exited one is removed.
        let old = {
            let mut inner = h.runtime.inner.lock().unwrap();
            let instance = inner.instance.as_mut().unwrap();
            instance.spawned.clear();
            instance.id.clone()
        };
        let mut probe = h.probe();
        h.runtime.tick(&mut probe);
        assert!(h.runtime.inner.lock().unwrap().instance.is_none());
        open_link(&h, raw).unwrap();
        assert_ne!(
            h.runtime
                .inner
                .lock()
                .unwrap()
                .instance
                .as_ref()
                .unwrap()
                .id,
            old
        );
        assert_eq!(receive_last(&h, 604).unwrap().as_deref(), Some(raw));

        // A start reported as failed stays retryable even if its link was taken.
        let h = warm_harness();
        receive_during_start(&h, |_, count| {
            if count == 2 {
                Err(io::Error::other("timeout"))
            } else {
                Ok(())
            }
        });
        assert!(open_link(&h, raw).is_err());
        open_link(&h, raw).unwrap();
        assert_eq!(h.started_units.lock().unwrap().len(), 3);
    }

    // I-10 & I-11: only a digest outlives the receive, and only for the dedup window.
    #[tokio::test]
    async fn received_deeplink_fingerprint_is_opaque_and_short_lived() {
        let raw = "claude://claude.ai/magic-link#secret_frag";
        let h = warm_harness();
        open_link(&h, raw).unwrap();
        receive_last(&h, 601).unwrap();
        let mut inner = h.runtime.inner.lock().unwrap();
        assert_eq!(
            inner
                .launches
                .values()
                .filter(|l| l.served.is_some())
                .count(),
            1
        );
        assert!(!format!("{:?}", inner.launches).contains("secret_frag"));
        inner.expire_deeplinks(Instant::now() + DEEPLINK_DEDUP_WINDOW);
        assert!(inner.launches.values().all(|l| l.served.is_none()));
        drop(inner);

        // Taken only after the window: nothing is kept.
        let late = "claude://claude.ai/new?q=late";
        open_link(&h, late).unwrap();
        for launch in h.runtime.inner.lock().unwrap().launches.values_mut() {
            launch.reserved_at = Instant::now() - DEEPLINK_DEDUP_WINDOW;
        }
        assert_eq!(receive_last(&h, 602).unwrap().as_deref(), Some(late));
        let inner = h.runtime.inner.lock().unwrap();
        assert!(inner.launches.values().all(|l| l.served.is_none()));
    }

    // I-12: complete browser + deeplink + receive + tick flow never emits Event::Oauth.
    #[tokio::test]
    async fn full_deeplink_and_browser_flow_never_emits_desktop_oauth() {
        let h = Harness::new();
        let mut events = h.conn.receiver();

        h.runtime.local(1, local::Local::Launch).unwrap();
        let (main_unit, _) = h.started_units.lock().unwrap().last().unwrap().clone();
        let main_group = h.group_for(&main_unit);
        h.pid_cgroups.lock().unwrap().insert(300, main_group);
        h.runtime.local(300, local::Local::Managed).unwrap();
        h.runtime.inner.lock().unwrap().window_seen = true;

        // Browser outbound OAuth URL must NOT emit Event::Oauth.
        *h.window_activate_result.lock().unwrap() = Some(window::Snapshot::test_browser());
        h.runtime
            .local(
                300,
                local::Local::Browser {
                    url: "https://claude.ai/oauth/authorize?state=abc".into(),
                },
            )
            .unwrap();

        // Callback + Receive + tick with active app must NOT emit Event::Oauth.
        h.runtime
            .local(
                1,
                local::Local::Callback {
                    url: "claude://claude.ai/sso-callback?code=c&state=abc".into(),
                },
            )
            .unwrap();
        let (link_unit, _) = h.started_units.lock().unwrap().last().unwrap().clone();
        h.pid_cgroups.lock().unwrap().insert(301, h.group_for(&link_unit));
        h.runtime.local(301, local::Local::Receive).unwrap();
        *h.window_snapshot.lock().unwrap() = window::Snapshot::test_app();
        h.live_pids.lock().unwrap().insert(300);
        let mut probe = h.probe();
        h.runtime.tick(&mut probe);

        while let Ok((_, event)) = events.try_recv() {
            assert_ne!(event["event"], "desktop_oauth", "must never emit desktop_oauth");
        }
    }

    // I-13: focus recovery intent via tick (self-focus 0 calls, 1s delayed 1 call, cancel on Activate/Browser).
    #[tokio::test]
    async fn focus_recovery_self_focus_delayed_nudge_and_cancellation() {
        // Case A: app self-focuses -> activate called 0 times and intent cleared.
        let h = Harness::new();
        h.runtime
            .local(
                1,
                local::Local::Callback {
                    url: "claude://claude.ai/new?q=self".into(),
                },
            )
            .unwrap();
        let (unit, _) = h.started_units.lock().unwrap().last().unwrap().clone();
        h.pid_cgroups.lock().unwrap().insert(400, h.group_for(&unit));
        h.runtime.inner.lock().unwrap().last_focus = Some(json!({"target": "browser"}));
        h.runtime.local(400, local::Local::Receive).unwrap();
        assert!(h.runtime.inner.lock().unwrap().focus_intent.is_some());

        *h.window_snapshot.lock().unwrap() = window::Snapshot::test_app();
        h.live_pids.lock().unwrap().insert(400);
        let mut probe = h.probe();
        h.runtime.tick(&mut probe);
        assert!(h.runtime.inner.lock().unwrap().focus_intent.is_none());
        assert_eq!(h.window_activate_calls.load(AtomicOrdering::SeqCst), 0);

        // Case B: still unfocused on browser after 1s -> activate called exactly once.
        let h = Harness::new();
        let nudged = Arc::new(tokio::sync::Notify::new());
        let nudged_sig = Arc::clone(&nudged);
        let act_calls = Arc::clone(&h.window_activate_calls);
        h.runtime.hooks.lock().unwrap().window_activate = Some(Arc::new(move |_, app| {
            assert!(app);
            act_calls.fetch_add(1, AtomicOrdering::SeqCst);
            nudged_sig.notify_one();
            Ok(Some(window::Snapshot::test_app()))
        }));
        h.runtime
            .local(
                1,
                local::Local::Callback {
                    url: "claude://claude.ai/new?q=delayed".into(),
                },
            )
            .unwrap();
        let (unit, _) = h.started_units.lock().unwrap().last().unwrap().clone();
        h.pid_cgroups.lock().unwrap().insert(401, h.group_for(&unit));
        h.runtime.inner.lock().unwrap().last_focus = Some(json!({"target": "browser"}));
        h.runtime.local(401, local::Local::Receive).unwrap();
        h.runtime
            .inner
            .lock()
            .unwrap()
            .focus_intent
            .as_mut()
            .unwrap()
            .served_at = Instant::now() - Duration::from_millis(1200);

        *h.window_snapshot.lock().unwrap() = window::Snapshot::test_browser_with_app_window();
        h.live_pids.lock().unwrap().insert(401);
        let mut probe = h.probe();
        h.runtime.tick(&mut probe);
        tokio::time::timeout(Duration::from_secs(2), nudged.notified())
            .await
            .expect("focus nudge did not run");
        // Second tick must NOT re-nudge.
        h.runtime.tick(&mut probe);
        tokio::task::yield_now().await;
        assert_eq!(h.window_activate_calls.load(AtomicOrdering::SeqCst), 1);

        // Case C: host Operation::Activate immediately cancels focus_intent.
        let h = Harness::new();
        h.runtime
            .local(
                1,
                local::Local::Callback {
                    url: "claude://claude.ai/new?q=cancel1".into(),
                },
            )
            .unwrap();
        let (unit, _) = h.started_units.lock().unwrap().last().unwrap().clone();
        h.pid_cgroups.lock().unwrap().insert(402, h.group_for(&unit));
        h.runtime.local(402, local::Local::Receive).unwrap();
        assert!(h.runtime.inner.lock().unwrap().focus_intent.is_some());

        *h.window_activate_result.lock().unwrap() = Some(window::Snapshot::test_browser());
        let act_frame = serde_json::to_vec(&json!({
            "id": "a1",
            "guestd_boot_id": h.boot,
            "client_session_id": h.client,
            "session_generation": 1,
            "op": "desktop_activate",
            "focus_id": "5".repeat(32),
            "target": "browser",
        }))
        .unwrap();
        let (reply, _) = h.conn.request("a1", &act_frame, false).await;
        assert_eq!(reply["ok"], true);
        assert!(h.runtime.inner.lock().unwrap().focus_intent.is_none());

        // Case D: Local::Browser immediately cancels focus_intent.
        h.runtime.inner.lock().unwrap().window_seen = true;
        h.runtime
            .local(
                1,
                local::Local::Callback {
                    url: "claude://claude.ai/new?q=cancel2".into(),
                },
            )
            .unwrap();
        let (unit2, _) = h.started_units.lock().unwrap().last().unwrap().clone();
        h.pid_cgroups.lock().unwrap().insert(403, h.group_for(&unit2));
        h.runtime.local(403, local::Local::Receive).unwrap();
        assert!(h.runtime.inner.lock().unwrap().focus_intent.is_some());
        h.runtime
            .local(
                402,
                local::Local::Browser {
                    url: "https://claude.ai/chats".into(),
                },
            )
            .unwrap();
        assert!(h.runtime.inner.lock().unwrap().focus_intent.is_none());
    }

    // I-14: Operation::Activate(App) succeeds when mime_cache is absent and rejects lease/stopping/revoked.
    #[tokio::test]
    async fn activate_app_uses_lightweight_gate_without_mime_cache_and_rejects_blocked_states() {
        let h = Harness::new();
        h.runtime.local(1, local::Local::Launch).unwrap();
        let instance_id = h.runtime.inner.lock().unwrap().instance.as_ref().unwrap().id.clone();

        // Remove mime cache AND make mime_verified fail if ever called!
        h.runtime.inner.lock().unwrap().mime_cache = None;
        h.mime_ok.store(false, AtomicOrdering::SeqCst);
        *h.window_activate_result.lock().unwrap() = Some(window::Snapshot::test_app());

        let req = |id: &str| {
            serde_json::to_vec(&json!({
                "id": id,
                "guestd_boot_id": h.boot,
                "client_session_id": h.client,
                "session_generation": 1,
                "op": "desktop_activate",
                "focus_id": "6".repeat(32),
                "target": "app",
                "app_id": "claude-desktop",
                "instance_id": instance_id,
                "policy_generation": 1,
            }))
            .unwrap()
        };

        let (ok_reply, _) = h.conn.request("act1", &req("act1"), false).await;
        assert_eq!(ok_reply["ok"], true);
        assert_eq!(h.mime_calls.load(AtomicOrdering::SeqCst), 0);

        // Rejected during lease.
        h.runtime.inner.lock().unwrap().lease = Some(Lease {
            id: "7".repeat(32),
            purpose: Purpose::Backup,
            owner: h.conn.token.clone(),
            generation: 1,
            last_clear: false,
        });
        let (lease_reply, _) = h.conn.request("act2", &req("act2"), false).await;
        assert_eq!(lease_reply["ok"], false);
        assert_eq!(lease_reply["code"], DENIED);
        h.runtime.inner.lock().unwrap().lease = None;

        // Rejected while stopping.
        h.runtime
            .inner
            .lock()
            .unwrap()
            .instance
            .as_mut()
            .unwrap()
            .stopping = true;
        let (stop_reply, _) = h.conn.request("act3", &req("act3"), false).await;
        assert_eq!(stop_reply["ok"], false);
        assert_eq!(stop_reply["code"], DENIED);
        h.runtime
            .inner
            .lock()
            .unwrap()
            .instance
            .as_mut()
            .unwrap()
            .stopping = false;

        // Rejected when installed version is revoked.
        h.runtime.inner.lock().unwrap().policy.revoked = vec!["1.0.0-1".into()];
        let (rev_reply, _) = h.conn.request("act4", &req("act4"), false).await;
        assert_eq!(rev_reply["ok"], false);
        assert_eq!(rev_reply["code"], DENIED);
    }

    // I-15: mime_verified is cached outside lock; check_launch runs zero subprocesses; negative not cached.
    #[tokio::test]
    async fn mime_verified_cached_outside_lock_zero_subprocesses_under_check_launch_and_invalidated() {
        let h = Harness::new();
        h.runtime.inner.lock().unwrap().mime_cache = None;

        // Holding inner lock: check_launch reads cache only -> 0 subprocess calls.
        {
            let inner = h.runtime.inner.lock().unwrap();
            assert_eq!(h.runtime.check_launch(&inner, 1).err(), Some(DENIED));
        }
        assert_eq!(h.mime_calls.load(AtomicOrdering::SeqCst), 0);

        // tick refreshes cache outside lock (positive cached).
        let mut probe = h.probe();
        h.runtime.tick(&mut probe);
        assert_eq!(h.mime_calls.load(AtomicOrdering::SeqCst), 1);
        {
            let inner = h.runtime.inner.lock().unwrap();
            assert!(h.runtime.check_launch(&inner, 1).is_ok());
        }
        assert_eq!(h.mime_calls.load(AtomicOrdering::SeqCst), 1);

        // Second tick while cache valid -> 0 additional subprocess calls.
        h.runtime.tick(&mut probe);
        assert_eq!(h.mime_calls.load(AtomicOrdering::SeqCst), 1);

        // Expired cache (> 30s) is not valid.
        h.runtime
            .inner
            .lock()
            .unwrap()
            .mime_cache
            .as_mut()
            .unwrap()
            .verified_at = Instant::now() - Duration::from_secs(31);
        {
            let inner = h.runtime.inner.lock().unwrap();
            assert_eq!(h.runtime.check_launch(&inner, 1).err(), Some(DENIED));
        }
        assert_eq!(h.mime_calls.load(AtomicOrdering::SeqCst), 1);

        // Negative result is NEVER cached.
        h.mime_ok.store(false, AtomicOrdering::SeqCst);
        probe.as_mut().unwrap().mime_checked_at = Some(Instant::now() - Duration::from_secs(3));
        h.runtime.tick(&mut probe);
        assert_eq!(h.mime_calls.load(AtomicOrdering::SeqCst), 2);
        assert!(h.runtime.inner.lock().unwrap().mime_cache.is_none());

        // Session generation change invalidates cached positive result immediately.
        h.mime_ok.store(true, AtomicOrdering::SeqCst);
        probe.as_mut().unwrap().mime_checked_at = Some(Instant::now() - Duration::from_secs(3));
        h.runtime.tick(&mut probe);
        assert!(h.runtime.inner.lock().unwrap().mime_cache.is_some());
        {
            let mut inner = h.runtime.inner.lock().unwrap();
            h.runtime.apply_session(&mut inner, Some("sess-new".into()));
            assert!(inner.mime_cache.is_none());
        }
    }

    // P1-1: restored windowless instance (empty launches, window_seen=false, live pids, no window)
    // must not permanently fold Launch or queue Callback.
    #[tokio::test]
    async fn restored_windowless_instance_launches_act_and_link_units_without_folding() {
        let h = Harness::new();
        let id = "9".repeat(32);
        let main_unit = format!("cch-desktop-{id}.service");
        let main_group = h.group_for(&main_unit);
        {
            let mut inner = h.runtime.inner.lock().unwrap();
            inner.instance = Some(Instance {
                id: id.clone(),
                version: "1.0.0-1".into(),
                groups: BTreeMap::from([(main_group.clone(), Some(fake_identity(100)))]),
                spawned: BTreeMap::from([(777, 777)]),
                main: Some((777, 777)),
                stopping: false,
                stop_unverified: false,
                unpersisted: false,
            });
            // Simulate a restored instance with empty in-memory launches and window_seen=false.
            inner.launches.clear();
            inner.window_seen = false;
        }
        h.live_pids.lock().unwrap().insert(777);
        *h.window_activate_result.lock().unwrap() = None;

        // Launch must spawn a unique -act-<seq> unit rather than folding.
        h.runtime.local(1, local::Local::Launch).unwrap();
        let (act_unit, act_body) = h.started_units.lock().unwrap().last().unwrap().clone();
        assert!(
            act_unit.starts_with(&format!("cch-desktop-{id}-act-")),
            "expected -act- unit, got {act_unit}"
        );
        assert_eq!(
            act_body,
            vec!["/usr/local/bin/cch-desktop-client", "managed"]
        );

        // Callback must spawn a unique -link-<seq> unit immediately rather than queuing.
        h.runtime
            .local(
                1,
                local::Local::Callback {
                    url: "claude://claude.ai/new?q=restored".into(),
                },
            )
            .unwrap();
        assert!(h.runtime.inner.lock().unwrap().pending_deeplinks.is_empty());
        let (link_unit, link_body) = h.started_units.lock().unwrap().last().unwrap().clone();
        assert!(
            link_unit.starts_with(&format!("cch-desktop-{id}-link-")),
            "expected -link- unit, got {link_unit}"
        );
        assert_eq!(
            link_body,
            vec!["/usr/local/bin/cch-desktop-client", "receive"]
        );
    }

    // P2-8: Local::Managed only sets instance.main when it is None.
    fn launched(h: &Harness) -> String {
        h.runtime.local(1, local::Local::Launch).unwrap();
        let inner = h.runtime.inner.lock().unwrap();
        inner.instance.as_ref().unwrap().id.clone()
    }

    type Gate = Arc<Mutex<std::sync::mpsc::Receiver<()>>>;

    /// A scan that blocks (as a lock-free wait on an exiting process would)
    /// until released, then fails as unsettled.
    fn blocking_failed_scan(
        h: &Harness,
    ) -> (std::sync::mpsc::Receiver<()>, std::sync::mpsc::Sender<()>) {
        let (entered_tx, entered_rx) = std::sync::mpsc::channel::<()>();
        let (release_tx, release_rx) = std::sync::mpsc::channel::<()>();
        let entered_tx = Arc::new(Mutex::new(entered_tx));
        let release_rx: Gate = Arc::new(Mutex::new(release_rx));
        h.runtime.hooks.lock().unwrap().scan_instance = Some(Arc::new(move |_| {
            let _ = entered_tx.lock().unwrap().send(());
            let _ = release_rx
                .lock()
                .unwrap()
                .recv_timeout(Duration::from_secs(5));
            Err(io::ErrorKind::NotFound.into())
        }));
        (entered_rx, release_tx)
    }

    #[tokio::test]
    async fn revocation_is_not_blocked_by_an_observation_and_stale_failures_are_discarded() {
        for relaunched in [true, false] {
            let h = Harness::new();
            launched(&h);
            let (entered, release) = blocking_failed_scan(&h);
            let runtime = Arc::clone(&h.runtime);
            let mut probe = h.probe();
            let ticking = tokio::task::spawn_blocking(move || runtime.tick(&mut probe));
            entered.recv_timeout(Duration::from_secs(2)).unwrap();
            // Revoke while the observation is still in flight.
            let started = Instant::now();
            {
                let mut inner = h.runtime.inner.lock().unwrap();
                h.runtime.close_policy(&mut inner);
                if relaunched {
                    inner.launch_epoch = inner.launch_epoch.wrapping_add(1);
                }
            }
            assert!(started.elapsed() < Duration::from_millis(100));
            release.send(()).unwrap();
            ticking.await.unwrap();
            let inner = h.runtime.inner.lock().unwrap();
            assert!(
                !inner.policy.allow_launch,
                "an observation never reopens policy"
            );
            let stopping = inner
                .instance
                .as_ref()
                .is_some_and(|instance| instance.stopping);
            // A failure observed before a launch is stale and discarded; an
            // unchanged one keeps the existing protection.
            assert_eq!(stopping, !relaunched, "relaunched={relaunched}");
        }
    }

    #[tokio::test]
    async fn a_renderer_exiting_during_admission_fails_only_its_own_request() {
        let h = Harness::new();
        let id = launched(&h);
        let (main_unit, _) = h.started_units.lock().unwrap().last().unwrap().clone();
        h.pid_cgroups
            .lock()
            .unwrap()
            .insert(803, h.group_for(&main_unit));
        let before = h.runtime.inner.lock().unwrap().instance.clone();
        let register = h.runtime.hooks.lock().unwrap().register.take();
        h.runtime.hooks.lock().unwrap().register =
            Some(Arc::new(|_, _, _| Err(io::ErrorKind::NotFound.into())));
        assert!(h.runtime.local(803, local::Local::Managed).is_err());
        h.runtime.hooks.lock().unwrap().register = register;
        {
            let inner = h.runtime.inner.lock().unwrap();
            assert!(inner.instance.as_ref().is_some_and(|instance| {
                instance.id == id && !instance.stopping && !instance.stop_unverified
            }));
            assert_eq!(
                inner.instance.as_ref().map(|i| &i.spawned),
                before.as_ref().map(|i| &i.spawned)
            );
        }
        let mut probe = h.probe();
        h.runtime.tick(&mut probe);
        assert!(
            h.runtime
                .inner
                .lock()
                .unwrap()
                .instance
                .as_ref()
                .is_some_and(|instance| !instance.stopping)
        );
        h.runtime
            .local(
                2,
                local::Local::Callback {
                    url: "claude://login/callback?code=x".into(),
                },
            )
            .unwrap();
    }

    #[tokio::test]
    async fn stop_keeps_the_record_while_descendants_cannot_be_reverified() {
        let h = Harness::new();
        let id = launched(&h);
        h.runtime.hooks.lock().unwrap().installed_record =
            Some(Arc::new(|| Ok(Some(fake_installed("1.0.0-1")))));
        // A known child migrated out and exec'd an unmanaged program: invisible
        // to the identity scan, only lineage verification can see it.
        h.runtime.hooks.lock().unwrap().scan_instance =
            Some(Arc::new(|_| Err(process::violation("outside"))));
        h.runtime
            .inner
            .lock()
            .unwrap()
            .instance
            .as_mut()
            .unwrap()
            .spawned
            .insert(4242, 7);
        let runtime = Arc::clone(&h.runtime);
        let stop_id = id.clone();
        let started = Instant::now();
        let result = tokio::task::spawn_blocking(move || runtime.stop(&stop_id))
            .await
            .unwrap();
        let elapsed = started.elapsed();
        assert_eq!(result, Err(UNVERIFIED));
        // Never past the existing stop limit, however many scans ran.
        assert!(
            elapsed < STOP_LIMIT + Duration::from_millis(400),
            "{elapsed:?}"
        );
        let inner = h.runtime.inner.lock().unwrap();
        let instance = inner.instance.as_ref().expect("record kept");
        assert!(instance.stop_unverified && instance.spawned.contains_key(&4242));
        assert_ne!(inner.last_stopped.as_deref(), Some(id.as_str()));
    }

    #[tokio::test]
    async fn failed_scan_scope_blocks_stop_retries_and_proof_without_granting_ownership() {
        let h = Harness::new();
        let id = launched(&h);
        {
            let mut inner = h.runtime.inner.lock().unwrap();
            inner.launches.clear();
            inner.instance.as_mut().unwrap().spawned.insert(4243, 9);
        }
        h.runtime.hooks.lock().unwrap().installed_record =
            Some(Arc::new(|| Ok(Some(fake_installed("1.0.0-1")))));
        let scope = h.group_for("app-com.anthropic.Claude-4243.scope");
        h.populated_groups.lock().unwrap().insert(scope.clone());
        let observed = scope.clone();
        let first = AtomicBool::new(true);
        h.runtime.hooks.lock().unwrap().scan_instance = Some(Arc::new(move |instance| {
            if first.swap(false, AtomicOrdering::SeqCst) {
                // A known child migrates before another task fails verification.
                assert_eq!(instance.spawned.get(&4243), Some(&9));
                instance
                    .groups
                    .insert(observed.clone(), Some(fake_identity(101)));
                instance.spawned.insert(4244, 10);
                return Err(process::violation("outside"));
            }
            // The child exited. No known executable remains in its busy scope.
            assert!(!instance.spawned.contains_key(&4244));
            instance.spawned.clear();
            Ok(BTreeSet::new())
        }));
        let stop = || {
            h.runtime
                .stop_until(&id, Instant::now() + Duration::from_millis(400))
        };
        let disk = Arc::new(Mutex::new(Vec::new()));
        let saved = Arc::clone(&disk);
        h.runtime.hooks.lock().unwrap().persist_instance = Some(Arc::new(move |instance| {
            *saved.lock().unwrap() = serde_json::to_vec(instance)?;
            Ok(())
        }));
        for _ in 0..2 {
            assert_eq!(stop(), Err(UNVERIFIED));
            let mut inner = h.runtime.inner.lock().unwrap();
            let instance = inner.instance.as_ref().expect("record kept");
            assert!(instance.stop_unverified);
            assert!(matches!(instance.groups.get(&scope), Some(None)));
            assert!(!h.runtime.instance_tracks(instance, &scope));
            assert_eq!(h.runtime.proof(&inner, None), Proof::Busy);
            assert_ne!(inner.last_stopped.as_deref(), Some(id.as_str()));
            // Retry from the actual serialized record, without transient flags.
            let restored: Instance = serde_json::from_slice(&disk.lock().unwrap()).unwrap();
            assert!(!h.runtime.instance_tracks(&restored, &scope));
            inner.instance = Some(restored);
            assert_eq!(h.runtime.proof(&inner, None), Proof::Busy);
        }
        h.populated_groups.lock().unwrap().remove(&scope);
        if unsafe { libc::geteuid() } == 0 {
            assert_eq!(stop(), Ok(()));
        }
    }

    #[tokio::test]
    async fn failed_tick_retains_only_scope_paths_for_the_same_stopping_instance() {
        for replaced in [false, true] {
            let h = Harness::new();
            launched(&h);
            let scope = h.group_for("app-com.anthropic.Claude-4243.scope");
            let observed = scope.clone();
            let weak = Arc::downgrade(&h.runtime);
            h.runtime.hooks.lock().unwrap().scan_instance = Some(Arc::new(move |staged| {
                staged
                    .groups
                    .insert(observed.clone(), Some(fake_identity(101)));
                staged.spawned.insert(4244, 10);
                let runtime = weak.upgrade().unwrap();
                let mut inner = runtime.inner.lock().unwrap();
                let current = inner.instance.as_mut().unwrap();
                current.stopping = true;
                current.spawned.insert(4245, 11);
                if replaced {
                    current.id = "5".repeat(32);
                }
                Err(process::violation("outside"))
            }));
            h.runtime.tick(&mut h.probe());
            let inner = h.runtime.inner.lock().unwrap();
            let current = inner.instance.as_ref().unwrap();
            assert!(current.stopping);
            assert_eq!(current.spawned, BTreeMap::from([(4245, 11)]));
            assert_eq!(current.groups.contains_key(&scope), !replaced);
            assert!(!h.runtime.instance_tracks(current, &scope));
        }
    }

    #[tokio::test]
    async fn a_package_read_beyond_the_stop_deadline_keeps_the_record() {
        let h = Harness::new();
        let id = launched(&h);
        h.runtime.inner.lock().unwrap().launches.clear();
        h.runtime.hooks.lock().unwrap().installed_record = Some(Arc::new(|| {
            std::thread::sleep(Duration::from_millis(200));
            Ok(Some(fake_installed("1.0.0-1")))
        }));
        let deadline = Instant::now() + Duration::from_millis(100);
        assert_eq!(h.runtime.stop_until(&id, deadline), Err(UNVERIFIED));
        assert!(Instant::now() >= deadline);
        let inner = h.runtime.inner.lock().unwrap();
        assert!(inner.instance.as_ref().unwrap().stop_unverified);
        assert_ne!(inner.last_stopped.as_deref(), Some(id.as_str()));
    }

    #[tokio::test]
    async fn failed_status_scan_keeps_scope_guard_when_the_first_write_fails() {
        let h = Harness::new();
        launched(&h);
        let scope = h.group_for("app-com.anthropic.Claude-4243.scope");
        h.populated_groups.lock().unwrap().insert(scope.clone());
        let observed = scope.clone();
        h.runtime.hooks.lock().unwrap().scan_instance = Some(Arc::new(move |instance| {
            instance
                .groups
                .insert(observed.clone(), Some(fake_identity(101)));
            Err(process::violation("outside"))
        }));
        h.runtime.hooks.lock().unwrap().persist_instance =
            Some(Arc::new(|_| Err(io::ErrorKind::StorageFull.into())));
        {
            let mut inner = h.runtime.inner.lock().unwrap();
            assert!(h.runtime.pids(&mut inner, &BTreeSet::new()).is_err());
            assert!(inner.instance.as_ref().unwrap().unpersisted);
            assert_eq!(h.runtime.proof(&inner, None), Proof::Busy);
        }
        h.runtime.hooks.lock().unwrap().persist_instance = Some(Arc::new(|_| Ok(())));
        h.runtime.hooks.lock().unwrap().scan_instance = Some(Arc::new(|_| Ok(BTreeSet::new())));
        h.runtime.settle(None);
        let inner = h.runtime.inner.lock().unwrap();
        let instance = inner.instance.as_ref().unwrap();
        assert!(!instance.unpersisted);
        assert!(matches!(instance.groups.get(&scope), Some(None)));
        assert_eq!(h.runtime.proof(&inner, None), Proof::Busy);
    }

    #[tokio::test]
    async fn stop_checks_a_populated_scope_discovered_during_the_first_scan() {
        let h = Harness::new();
        let id = launched(&h);
        h.runtime.inner.lock().unwrap().launches.clear();
        h.runtime.hooks.lock().unwrap().installed_record =
            Some(Arc::new(|| Ok(Some(fake_installed("1.0.0-1")))));
        let scope = h.group_for("app-com.anthropic.Claude-4243.scope");
        h.populated_groups.lock().unwrap().insert(scope.clone());
        let observed = scope.clone();
        // The migrating process exits during verification, but its newly
        // discovered scope is still populated.
        h.runtime.hooks.lock().unwrap().scan_instance = Some(Arc::new(move |instance| {
            instance
                .groups
                .insert(observed.clone(), Some(fake_identity(101)));
            instance.spawned.clear();
            Ok(BTreeSet::new())
        }));
        let result = h
            .runtime
            .stop_until(&id, Instant::now() + Duration::from_millis(400));
        assert_eq!(result, Err(UNVERIFIED));
        let inner = h.runtime.inner.lock().unwrap();
        let instance = inner.instance.as_ref().expect("record kept");
        assert!(instance.groups.contains_key(&scope));
        assert_ne!(inner.last_stopped.as_deref(), Some(id.as_str()));
    }

    #[tokio::test]
    async fn stop_clears_only_after_lineage_is_reverified_empty() {
        if unsafe { libc::geteuid() } != 0 {
            return;
        }
        let h = Harness::new();
        let id = launched(&h);
        h.runtime.hooks.lock().unwrap().installed_record =
            Some(Arc::new(|| Ok(Some(fake_installed("1.0.0-1")))));
        // The descendant anchor is confirmed gone by a successful re-verification.
        h.runtime.hooks.lock().unwrap().scan_instance = Some(Arc::new(|instance| {
            instance.spawned.clear();
            Ok(BTreeSet::new())
        }));
        h.runtime
            .inner
            .lock()
            .unwrap()
            .instance
            .as_mut()
            .unwrap()
            .spawned
            .insert(4242, 7);
        h.runtime.inner.lock().unwrap().launches.clear();
        let runtime = Arc::clone(&h.runtime);
        let stop_id = id.clone();
        let result = tokio::task::spawn_blocking(move || runtime.stop(&stop_id))
            .await
            .unwrap();
        assert_eq!(result, Ok(()));
        assert!(h.runtime.inner.lock().unwrap().instance.is_none());
    }

    /// Exit status of `child` within `limit`, else kill it and report `None`.
    fn exited_within(
        child: &mut std::process::Child,
        limit: Duration,
    ) -> Option<std::process::ExitStatus> {
        let until = Instant::now() + limit;
        loop {
            if let Some(status) = child.try_wait().unwrap() {
                return Some(status);
            }
            if Instant::now() >= until {
                let _ = child.kill();
                child.wait().unwrap();
                return None;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    #[tokio::test]
    async fn stop_signals_main_before_reading_the_package_or_scanning() {
        use std::os::unix::process::ExitStatusExt;
        let h = Harness::new();
        let id = launched(&h);
        let (reading, package) = std::sync::mpsc::channel();
        let (resume, proceed) = std::sync::mpsc::channel();
        let proceed = Mutex::new(proceed);
        h.runtime.hooks.lock().unwrap().installed_record = Some(Arc::new(move || {
            reading.send(()).unwrap();
            proceed
                .lock()
                .unwrap()
                .recv_timeout(Duration::from_secs(5))
                .unwrap();
            Ok(Some(fake_installed("1.0.0-1")))
        }));
        let (scanning, release) = blocking_failed_scan(&h);
        let mut child = std::process::Command::new("/bin/sleep")
            .arg("30")
            .spawn()
            .unwrap();
        let pid = i32::try_from(child.id()).unwrap();
        let start = process::start_time(pid).unwrap();
        h.runtime.inner.lock().unwrap().instance.as_mut().unwrap().main = Some((pid, start));
        let runtime = Arc::clone(&h.runtime);
        let stopping = tokio::task::spawn_blocking(move || {
            runtime.stop_until(&id, Instant::now() + Duration::from_secs(2))
        });

        package.recv_timeout(Duration::from_secs(2)).unwrap();
        let status = exited_within(&mut child, Duration::from_secs(1));
        let stopping_during_read = h.runtime.inner.try_lock().is_ok_and(|inner| {
            inner.instance.as_ref().is_some_and(|instance| instance.stopping)
        });
        resume.send(()).unwrap();
        scanning.recv_timeout(Duration::from_secs(2)).unwrap();
        let unlocked_during_scan = h.runtime.inner.try_lock().is_ok();
        release.send(()).unwrap();
        drop(release);
        assert_eq!(stopping.await.unwrap(), Err(UNVERIFIED));
        assert_eq!(status.and_then(|status| status.signal()), Some(libc::SIGTERM));
        assert!(stopping_during_read && unlocked_during_scan);
        assert!(h.runtime.inner.lock().unwrap().instance.is_some());
    }

    #[tokio::test]
    async fn stop_terminates_the_recorded_main_even_when_no_scan_can_succeed() {
        use std::os::unix::process::ExitStatusExt;
        for record in [false, true] {
            let h = Harness::new();
            let id = launched(&h);
            h.runtime.hooks.lock().unwrap().installed_record = Some(Arc::new(move || {
                if record {
                    Ok(Some(fake_installed("1.0.0-1")))
                } else {
                    Err(io::ErrorKind::PermissionDenied.into())
                }
            }));
            h.runtime.hooks.lock().unwrap().scan_instance =
                Some(Arc::new(|_| Err(process::violation("outside"))));
            let mut child = std::process::Command::new("/bin/sleep")
                .arg("30")
                .spawn()
                .unwrap();
            let pid = i32::try_from(child.id()).unwrap();
            let start = process::start_time(pid).unwrap();
            h.runtime.inner.lock().unwrap().instance.as_mut().unwrap().main = Some((pid, start));
            let runtime = Arc::clone(&h.runtime);
            let stop_id = id.clone();
            let started = Instant::now();
            let result = tokio::task::spawn_blocking(move || {
                runtime.stop_until(&stop_id, Instant::now() + Duration::from_millis(500))
            })
            .await
            .unwrap();
            let elapsed = started.elapsed();
            let status = exited_within(&mut child, Duration::from_secs(1));
            assert_eq!(
                status.and_then(|status| status.signal()),
                Some(libc::SIGTERM),
                "record={record}"
            );
            // Driven to exit, yet nothing proven: the record stays.
            assert_eq!(result, Err(UNVERIFIED));
            assert!(elapsed < Duration::from_millis(900), "{elapsed:?}");
            let inner = h.runtime.inner.lock().unwrap();
            assert!(
                inner
                    .instance
                    .as_ref()
                    .is_some_and(|instance| instance.id == id)
            );
        }
    }

    #[tokio::test]
    async fn stop_keeps_descendants_seen_by_a_verified_observation() {
        let h = Harness::new();
        let id = launched(&h);
        h.runtime.hooks.lock().unwrap().installed_record =
            Some(Arc::new(|| Ok(Some(fake_installed("1.0.0-1")))));
        // The first observation fails, the second verifies
        // a running instance with a new child, then that child is lost from
        // view (its parent exited, it moved out and exec'd something else).
        let calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        h.runtime.hooks.lock().unwrap().scan_instance = Some(Arc::new(move |instance| {
            match calls.fetch_add(1, AtomicOrdering::SeqCst) {
                1 => {
                    instance.spawned.insert(4243, 9);
                    Ok(BTreeSet::from([1]))
                }
                _ => Err(process::violation("outside")),
            }
        }));
        let runtime = Arc::clone(&h.runtime);
        let stop_id = id.clone();
        let result = tokio::task::spawn_blocking(move || {
            runtime.stop_until(&stop_id, Instant::now() + Duration::from_millis(400))
        })
        .await
        .unwrap();
        assert_eq!(result, Err(UNVERIFIED));
        let inner = h.runtime.inner.lock().unwrap();
        let instance = inner.instance.as_ref().expect("record kept");
        assert_eq!(instance.spawned.get(&4243), Some(&9));
    }

    /// The observation that would have proven a stop if only the old anchors
    /// were kept: the child 4243 is visible only through its own anchor once
    /// its parent exited and it moved out and exec'd something unmanaged.
    fn migrating_child(instance: &mut Instance) -> io::Result<BTreeSet<i32>> {
        if instance.spawned.contains_key(&4243) {
            return Err(process::violation("outside"));
        }
        instance.spawned.clear();
        Ok(BTreeSet::new())
    }

    #[tokio::test]
    async fn stop_never_proves_clear_when_new_descendants_cannot_be_written() {
        use std::os::unix::process::ExitStatusExt;
        let h = Harness::new();
        let id = launched(&h);
        h.runtime.hooks.lock().unwrap().installed_record =
            Some(Arc::new(|| Ok(Some(fake_installed("1.0.0-1")))));
        h.runtime.hooks.lock().unwrap().persist_instance =
            Some(Arc::new(|_| Err(io::ErrorKind::StorageFull.into())));
        h.runtime.hooks.lock().unwrap().populated = Some(Arc::new(|_| Ok(false)));
        h.runtime.inner.lock().unwrap().launches.clear();
        // The first observation fails, the second verifies a
        // new unmanaged child (whose write fails); then the parent exits and
        // the child migrates out.
        let calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        h.runtime.hooks.lock().unwrap().scan_instance = Some(Arc::new(move |instance| {
            match calls.fetch_add(1, AtomicOrdering::SeqCst) {
                0 => Err(io::ErrorKind::NotFound.into()),
                1 => {
                    instance.spawned.insert(4243, 9);
                    Ok(BTreeSet::from([1]))
                }
                _ => migrating_child(instance),
            }
        }));
        let mut child = std::process::Command::new("/bin/sleep")
            .arg("30")
            .spawn()
            .unwrap();
        let pid = i32::try_from(child.id()).unwrap();
        let start = process::start_time(pid).unwrap();
        h.runtime.inner.lock().unwrap().instance.as_mut().unwrap().main = Some((pid, start));
        let runtime = Arc::clone(&h.runtime);
        let stop_id = id.clone();
        let result = tokio::task::spawn_blocking(move || {
            runtime.stop_until(&stop_id, Instant::now() + Duration::from_millis(600))
        })
        .await
        .unwrap();
        let status = exited_within(&mut child, Duration::from_secs(1));
        // The known main process is still driven to exit.
        assert_eq!(status.and_then(|status| status.signal()), Some(libc::SIGTERM));
        assert_eq!(result, Err(UNVERIFIED), "no stop proof from stale anchors");
        let inner = h.runtime.inner.lock().unwrap();
        let instance = inner.instance.as_ref().expect("record kept");
        assert_eq!(instance.spawned.get(&4243), Some(&9));
        assert!(instance.unpersisted);
        assert_ne!(inner.last_stopped.as_deref(), Some(id.as_str()));
    }

    #[tokio::test]
    async fn tick_keeps_verified_descendants_whose_write_failed_and_reports_unknown() {
        let h = Harness::new();
        launched(&h);
        h.runtime.hooks.lock().unwrap().persist_instance =
            Some(Arc::new(|_| Err(io::ErrorKind::StorageFull.into())));
        let calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        h.runtime.hooks.lock().unwrap().scan_instance = Some(Arc::new(move |instance| {
            if calls.fetch_add(1, AtomicOrdering::SeqCst) == 0 {
                instance.spawned.insert(4243, 9);
                return Ok(BTreeSet::from([1]));
            }
            migrating_child(instance)
        }));
        let mut probe = h.probe();
        h.runtime.tick(&mut probe);
        {
            let inner = h.runtime.inner.lock().unwrap();
            let instance = inner.instance.as_ref().expect("instance");
            assert_eq!(instance.spawned.get(&4243), Some(&9));
            assert!(instance.unpersisted);
        }
        // Later observations keep seeing the migrated child through its anchor.
        h.runtime.tick(&mut probe);
        let inner = h.runtime.inner.lock().unwrap();
        assert!(
            inner
                .instance
                .as_ref()
                .is_some_and(|instance| instance.spawned.contains_key(&4243))
        );
    }

    #[tokio::test]
    async fn shutdown_and_stop_share_one_outer_deadline() {
        let h = Harness::new();
        launched(&h);
        h.runtime.hooks.lock().unwrap().installed_record =
            Some(Arc::new(|| Ok(Some(fake_installed("1.0.0-1")))));
        h.runtime.hooks.lock().unwrap().scan_instance =
            Some(Arc::new(|_| Err(process::violation("outside"))));
        for launch in h.runtime.inner.lock().unwrap().launches.values_mut() {
            launch.in_flight = true;
        }
        let runtime = Arc::clone(&h.runtime);
        let started = Instant::now();
        let result = tokio::task::spawn_blocking(move || runtime.shutdown())
            .await
            .unwrap();
        let elapsed = started.elapsed();
        assert_eq!(result, Err(UNVERIFIED));
        // Not the in-flight drain plus a full stop on top of it.
        assert!(
            elapsed < STOP_LIMIT + Duration::from_millis(400),
            "{elapsed:?}"
        );
    }

    #[tokio::test]
    async fn a_local_request_is_refused_if_its_connection_changes_while_it_waits() {
        for (during_mime, change) in [(true, true), (false, true), (false, false)] {
            let h = Harness::new();
            launched(&h);
            let original = {
                let mut inner = h.runtime.inner.lock().unwrap();
                inner.mime_cache = None;
                inner.link.as_ref().map(|link| link.token.clone())
            };
            assert!(original.is_some(), "the request is made under a connection");
            // A new connection takes over with the same session generation
            // while the request waits (MIME probe or lock-free settle).
            let weak = Arc::downgrade(&h.runtime);
            let reconnect = move || {
                if let Some(runtime) = weak.upgrade().filter(|_| change)
                    && let Ok(mut inner) = runtime.inner.try_lock()
                    && let Some(link) = inner.link.as_mut()
                {
                    // It owns the event stream and a policy of the same generation.
                    link.token = "second".into();
                    runtime.event_owner.send_replace(Some("second".into()));
                }
            };
            let wait = Arc::new(reconnect);
            let (mime, scan) = (Arc::clone(&wait), wait);
            h.runtime.hooks.lock().unwrap().mime_verified = Some(Arc::new(move || {
                if during_mime {
                    mime();
                }
                true
            }));
            h.runtime.hooks.lock().unwrap().scan_instance = Some(Arc::new(move |_| {
                if !during_mime {
                    scan();
                }
                Ok(BTreeSet::new())
            }));
            let result = h.runtime.local(
                2,
                local::Local::Callback {
                    url: "claude://login/callback?code=x".into(),
                },
            );
            // Same request, same state, but the connection unchanged: delivered.
            assert_eq!(result.is_err(), change, "during_mime={during_mime} {result:?}");
            let token = h.runtime.inner.lock().unwrap().link.as_ref().map(|link| link.token.clone());
            let expected = if change { Some("second".into()) } else { original };
            assert_eq!(token, expected, "the wait really happened");
        }
    }

    /// A new connection takes over with the same session and policy
    /// generation (it owns the event stream), as a reconnect would.
    fn reconnect(runtime: &Runtime) {
        if let Ok(mut inner) = runtime.inner.try_lock()
            && let Some(link) = inner.link.as_mut()
        {
            link.token = "second".into();
            runtime.event_owner.send_replace(Some("second".into()));
        }
    }

    #[tokio::test]
    async fn browser_and_admission_requests_stay_bound_to_their_connection() {
        // (request, where the reconnect happens)
        for (browser, during) in [
            (true, Some("mime")),
            (true, Some("open")),
            (true, None),
            (false, Some("mime")),
            (false, None),
        ] {
            let h = Harness::new();
            h.runtime.local(1, local::Local::Launch).unwrap();
            let (main_unit, _) = h.started_units.lock().unwrap().last().unwrap().clone();
            let main_group = h.group_for(&main_unit);
            h.pid_cgroups.lock().unwrap().insert(300, main_group.clone());
            h.pid_cgroups.lock().unwrap().insert(302, main_group);
            h.runtime.local(300, local::Local::Managed).unwrap();
            *h.window_activate_result.lock().unwrap() = Some(window::Snapshot::test_browser());
            h.runtime.inner.lock().unwrap().mime_cache = None;
            let opened = Arc::new(AtomicBool::new(false));
            let activated = Arc::new(AtomicBool::new(false));
            {
                let mut hooks = h.runtime.hooks.lock().unwrap();
                let weak = Arc::downgrade(&h.runtime);
                hooks.mime_verified = Some(Arc::new(move || {
                    if during == Some("mime")
                        && let Some(runtime) = weak.upgrade()
                    {
                        reconnect(&runtime);
                    }
                    true
                }));
                let weak = Arc::downgrade(&h.runtime);
                let flag = Arc::clone(&opened);
                let activation = Arc::clone(&activated);
                hooks.window_activate = Some(Arc::new(move |_, _| {
                    activation.store(true, AtomicOrdering::SeqCst);
                    Ok(Some(window::Snapshot::test_browser()))
                }));
                hooks.browser_open = Some(Arc::new(move |_| {
                    flag.store(true, AtomicOrdering::SeqCst);
                    if during == Some("open")
                        && let Some(runtime) = weak.upgrade()
                    {
                        reconnect(&runtime);
                    }
                    Ok(())
                }));
            }
            let case = format!("browser={browser} during={during:?}");
            if browser {
                let result = h.runtime.local(
                    300,
                    local::Local::Browser {
                        url: "https://claude.ai/oauth/authorize?state=abc".into(),
                    },
                );
                let inner = h.runtime.inner.lock().unwrap();
                match during {
                    // The old request never opens a browser for the new connection.
                    Some("mime") => {
                        assert!(result.is_err(), "{case}");
                        assert!(!opened.load(AtomicOrdering::SeqCst), "{case}");
                    }
                    // Opened before the takeover: the guest focus is neither
                    // moved nor reported for the new connection.
                    Some(_) => {
                        assert!(result.is_ok(), "{case} {result:?}");
                        assert!(!activated.load(AtomicOrdering::SeqCst), "{case}");
                        assert!(inner.last_focus.is_none(), "{case}");
                    }
                    None => {
                        assert!(result.is_ok(), "{case} {result:?}");
                        assert!(activated.load(AtomicOrdering::SeqCst), "{case}");
                        assert!(inner.last_focus.is_some(), "{case}");
                    }
                }
            } else {
                let result = h.runtime.local(302, local::Local::Managed);
                let inner = h.runtime.inner.lock().unwrap();
                let admitted = inner
                    .instance
                    .as_ref()
                    .is_some_and(|instance| instance.spawned.contains_key(&302));
                assert_eq!(result.is_ok(), during.is_none(), "{case} {result:?}");
                assert_eq!(admitted, during.is_none(), "{case}");
            }
        }
    }

    /// A main process that ignores SIGTERM, as an app stuck saving would.
    fn stubborn_main(h: &Harness) -> std::process::Child {
        let child = std::process::Command::new("/bin/sh")
            .args(["-c", "trap '' TERM; exec sleep 30"])
            .spawn()
            .unwrap();
        let pid = i32::try_from(child.id()).unwrap();
        let until = Instant::now() + Duration::from_secs(5);
        while fs::read_to_string(format!("/proc/{pid}/comm")).ok().as_deref() != Some("sleep\n") {
            assert!(Instant::now() < until, "no exec");
            std::thread::sleep(Duration::from_millis(5));
        }
        let start = process::start_time(pid).unwrap();
        h.runtime.inner.lock().unwrap().instance.as_mut().unwrap().main = Some((pid, start));
        child
    }

    #[tokio::test]
    async fn a_pending_observation_never_delays_escalation_past_the_graceful_phase() {
        use std::os::unix::process::ExitStatusExt;
        let h = Harness::new();
        let id = launched(&h);
        h.runtime.hooks.lock().unwrap().installed_record =
            Some(Arc::new(|| Ok(Some(fake_installed("1.0.0-1")))));
        h.runtime.hooks.lock().unwrap().unsettled_scan = true;
        let mut child = stubborn_main(&h);
        let runtime = Arc::clone(&h.runtime);
        let started = Instant::now();
        // Escalation point 1 s in; the deadline 2.7 s after it.
        let deadline = started + KILL_GRACE + Duration::from_secs(1);
        let stopping =
            tokio::task::spawn_blocking(move || runtime.stop_until(&id, deadline));
        let status = exited_within(&mut child, Duration::from_secs(5));
        let killed_after = started.elapsed();
        assert_eq!(stopping.await.unwrap(), Err(UNVERIFIED));
        assert_eq!(status.and_then(|status| status.signal()), Some(libc::SIGKILL));
        assert!(
            killed_after < Duration::from_millis(1600),
            "escalated only after {killed_after:?}"
        );
    }

    #[tokio::test]
    async fn an_empty_scan_finishing_after_the_deadline_never_clears_the_record() {
        if unsafe { libc::geteuid() } != 0 {
            return;
        }
        let h = Harness::new();
        let id = launched(&h);
        h.runtime.hooks.lock().unwrap().installed_record =
            Some(Arc::new(|| Ok(Some(fake_installed("1.0.0-1")))));
        h.runtime.hooks.lock().unwrap().populated = Some(Arc::new(|_| Ok(false)));
        h.runtime.inner.lock().unwrap().launches.clear();
        let calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        h.runtime.hooks.lock().unwrap().scan_instance = Some(Arc::new(move |instance| {
            if calls.fetch_add(1, AtomicOrdering::SeqCst) == 0 {
                return Err(io::ErrorKind::NotFound.into());
            }
            // A pending read held the observation past the stop's deadline.
            std::thread::sleep(Duration::from_millis(500));
            instance.spawned.clear();
            Ok(BTreeSet::new())
        }));
        let runtime = Arc::clone(&h.runtime);
        let stop_id = id.clone();
        let result = tokio::task::spawn_blocking(move || {
            runtime.stop_until(&stop_id, Instant::now() + Duration::from_millis(300))
        })
        .await
        .unwrap();
        assert_eq!(result, Err(UNVERIFIED));
        let inner = h.runtime.inner.lock().unwrap();
        assert!(inner.instance.as_ref().is_some_and(|instance| instance.id == id));
        assert_ne!(inner.last_stopped.as_deref(), Some(id.as_str()));
    }

    #[tokio::test]
    async fn managed_does_not_overwrite_existing_main_pid() {
        let h = Harness::new();
        h.runtime.local(1, local::Local::Launch).unwrap();
        let (main_unit, _) = h.started_units.lock().unwrap().last().unwrap().clone();
        let main_group = h.group_for(&main_unit);
        h.pid_cgroups.lock().unwrap().insert(801, main_group.clone());
        h.pid_cgroups.lock().unwrap().insert(802, main_group);

        h.runtime.local(801, local::Local::Managed).unwrap();
        assert_eq!(
            h.runtime.inner.lock().unwrap().instance.as_ref().unwrap().main,
            Some((801, 801))
        );
        h.runtime.local(802, local::Local::Managed).unwrap();
        assert_eq!(
            h.runtime.inner.lock().unwrap().instance.as_ref().unwrap().main,
            Some((801, 801))
        );
    }

    // I-17 / I-19: Runtime gate blocks mime heal during lease/active_job/shutdown, runs outside
    // inner lock, and triggers on session ready, session_generation advance, and lease release.
    #[tokio::test]
    async fn mime_heal_respects_runtime_gates_runs_outside_lock_and_triggers_on_session_and_release()
    {
        let h = Harness::new();
        let heal_calls = Arc::new(AtomicU64::new(0));
        let lock_was_free = Arc::new(AtomicBool::new(true));
        {
            let calls = Arc::clone(&heal_calls);
            let free = Arc::clone(&lock_was_free);
            let rt = Arc::clone(&h.runtime);
            h.runtime.hooks.lock().unwrap().mime_heal = Some(Arc::new(move || {
                // Verify inner lock is NOT held while mime_index work runs.
                if rt.inner.try_lock().is_err() {
                    free.store(false, AtomicOrdering::SeqCst);
                }
                calls.fetch_add(1, AtomicOrdering::SeqCst);
            }));
        }

        // Gate 1: lease blocks direct heal.
        h.runtime.inner.lock().unwrap().lease = Some(Lease {
            id: "8".repeat(32),
            purpose: Purpose::Backup,
            owner: h.conn.token.clone(),
            generation: 1,
            last_clear: true,
        });
        h.runtime.inner.lock().unwrap().mime_heal_pending = true;
        h.runtime.maybe_heal_mime_index();
        assert_eq!(heal_calls.load(AtomicOrdering::SeqCst), 0);
        assert!(h.runtime.inner.lock().unwrap().mime_heal_pending);

        // Releasing lease with mime_heal_pending returns Deferred::MimeHeal and triggers heal.
        let release_frame = serde_json::to_vec(&json!({
            "id": "rel1",
            "guestd_boot_id": h.boot,
            "client_session_id": h.client,
            "session_generation": 1,
            "op": "desktop_release",
            "lease_id": "8".repeat(32),
        }))
        .unwrap();
        let (reply, work) = h.conn.request("rel1", &release_frame, false).await;
        assert_eq!(reply["ok"], true);
        assert!(work.is_some());
        h.conn.accepted(work.unwrap());
        tokio::time::timeout(Duration::from_secs(2), async {
            while heal_calls.load(AtomicOrdering::SeqCst) < 1 {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("mime heal should run after lease release");
        assert!(lock_was_free.load(AtomicOrdering::SeqCst));

        // Gate 2: active_job blocks direct heal.
        h.runtime.inner.lock().unwrap().active_job = Some("a".repeat(32));
        h.runtime.maybe_heal_mime_index();
        assert_eq!(heal_calls.load(AtomicOrdering::SeqCst), 1);
        h.runtime.inner.lock().unwrap().active_job = None;

        // Gate 3: shutdown blocks direct heal.
        h.runtime.inner.lock().unwrap().shutdown = true;
        h.runtime.maybe_heal_mime_index();
        assert_eq!(heal_calls.load(AtomicOrdering::SeqCst), 1);
        h.runtime.inner.lock().unwrap().shutdown = false;

        // Trigger 3a: session transitions from non-ready -> ready on tick.
        h.runtime.inner.lock().unwrap().last_session_ready = false;
        h.runtime.inner.lock().unwrap().mime_heal_pending = false;
        let mut probe = h.probe();
        probe.as_mut().unwrap().session = "starting";
        h.runtime.tick(&mut probe);
        tokio::time::sleep(Duration::from_millis(30)).await;
        assert_eq!(heal_calls.load(AtomicOrdering::SeqCst), 1);

        probe.as_mut().unwrap().session = "ready";
        h.runtime.tick(&mut probe);
        tokio::time::timeout(Duration::from_secs(2), async {
            while heal_calls.load(AtomicOrdering::SeqCst) < 2 {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("mime heal should run when session becomes ready");

        // Staying ready on subsequent tick does NOT re-trigger unnecessarily.
        h.runtime.tick(&mut probe);
        tokio::time::sleep(Duration::from_millis(30)).await;
        assert_eq!(heal_calls.load(AtomicOrdering::SeqCst), 2);

        // Trigger 3b: session_generation advances on new session token.
        *h.session_token.lock().unwrap() = Some("sess-2".into());
        probe.as_mut().unwrap().token = Some("sess-2".into());
        h.runtime.tick(&mut probe);
        tokio::time::timeout(Duration::from_secs(2), async {
            while heal_calls.load(AtomicOrdering::SeqCst) < 3 {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("mime heal should run when session_generation advances");
        assert!(lock_was_free.load(AtomicOrdering::SeqCst));
    }

    // P1-2 & P2-5: Quiesce waits for in-flight mime_heal_writing, proof() reports Busy until
    // WriteGuard drops, and blocked gate re-arms mime_heal_pending so triggers are never lost.
    #[tokio::test]
    async fn quiesce_and_proof_wait_for_inflight_mime_heal_write_and_blocked_gate_rearms() {
        let h = Harness::new();
        let (entered_tx, entered_rx) = std::sync::mpsc::channel::<()>();
        let (release_tx, release_rx) = std::sync::mpsc::channel::<()>();
        let release_rx = Arc::new(Mutex::new(release_rx));
        {
            let entered_tx = Mutex::new(Some(entered_tx));
            let release_rx = Arc::clone(&release_rx);
            h.runtime.hooks.lock().unwrap().mime_heal = Some(Arc::new(move || {
                if let Some(tx) = entered_tx.lock().unwrap().take() {
                    let _ = tx.send(());
                }
                let _ = release_rx
                    .lock()
                    .unwrap()
                    .recv_timeout(Duration::from_secs(5));
            }));
        }

        // Start mime heal on a worker thread so it blocks inside the RAII WriteGuard section.
        let rt_heal = Arc::clone(&h.runtime);
        let heal_thread = std::thread::spawn(move || {
            rt_heal.maybe_heal_mime_index();
        });
        entered_rx
            .recv_timeout(Duration::from_secs(2))
            .expect("mime heal hook should enter write section");

        // While write is in flight, proof() MUST return Busy and mime_heal_writing MUST be true.
        {
            let inner = h.runtime.inner.lock().unwrap();
            assert!(inner.mime_heal_writing);
            assert_eq!(h.runtime.proof(&inner, None), Proof::Busy);
        }

        // Start Operation::Quiesce concurrently; it must NOT return Clear while write is in flight.
        let quiesce_done = Arc::new(AtomicBool::new(false));
        let quiesce_frame = serde_json::to_vec(&json!({
            "id": "q-mime-1",
            "guestd_boot_id": h.boot,
            "client_session_id": h.client,
            "session_generation": 1,
            "op": "desktop_quiesce",
            "lease_id": "9".repeat(32),
            "purpose": "backup",
        }))
        .unwrap();
        let conn = Arc::clone(&h.conn);
        let done_flag = Arc::clone(&quiesce_done);
        let quiesce_task = tokio::spawn(async move {
            let (reply, _work) = conn.request("q-mime-1", &quiesce_frame, false).await;
            done_flag.store(true, AtomicOrdering::SeqCst);
            reply
        });

        // Wait until Quiesce has installed the lease, then verify it stays blocked in its wait loop.
        tokio::time::timeout(Duration::from_secs(2), async {
            while h.runtime.inner.lock().unwrap().lease.is_none() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("quiesce should install lease");
        tokio::time::sleep(Duration::from_millis(150)).await;
        assert!(
            !quiesce_done.load(AtomicOrdering::SeqCst),
            "quiesce must not return Clear while mime_heal_writing is active"
        );
        {
            let inner = h.runtime.inner.lock().unwrap();
            assert_eq!(h.runtime.proof(&inner, None), Proof::Busy);
        }

        // Release the blocked mime heal write; WriteGuard drops and Quiesce completes with Clear.
        release_tx.send(()).unwrap();
        heal_thread.join().unwrap();
        let reply = tokio::time::timeout(Duration::from_secs(2), quiesce_task)
            .await
            .expect("quiesce should finish promptly after write completes")
            .unwrap();
        assert_eq!(reply["ok"], true);
        assert_eq!(reply["quiescence"]["state"], "clear");
        {
            let inner = h.runtime.inner.lock().unwrap();
            assert!(!inner.mime_heal_writing);
            assert_eq!(h.runtime.proof(&inner, None), Proof::Clear);
        }

        // P2-5: Even if mime_heal_pending was cleared before a lease arrived, maybe_heal_mime_index
        // re-arms mime_heal_pending = true when blocked by the first gate.
        h.runtime.inner.lock().unwrap().mime_heal_pending = false;
        h.runtime.maybe_heal_mime_index();
        assert!(h.runtime.inner.lock().unwrap().mime_heal_pending);
    }
}
