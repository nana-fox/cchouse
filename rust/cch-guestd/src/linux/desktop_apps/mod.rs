mod artifact;
mod local;
mod process;
mod session;
mod store;
mod window;
mod wire;

pub(super) use session::maintenance;
pub(super) const MAX_FRAME: usize = wire::MAX_FRAME;

use std::{
    cmp::Ordering,
    collections::{BTreeMap, BTreeSet},
    fs, io,
    os::{fd::AsRawFd, unix::fs::OpenOptionsExt},
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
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

const STALE: &str = "stale_generation";
const DENIED: &str = "not_allowed";
const UNVERIFIED: &str = "stop_unverified";
const OAUTH_CAPABILITY: u8 = 1;
const APPS_CAPABILITY: u8 = 2;
const REPROBE_DELAYS: [Duration; 5] = [
    Duration::from_secs(5),
    Duration::from_secs(10),
    Duration::from_secs(20),
    Duration::from_secs(40),
    Duration::from_secs(60),
];

pub(super) struct Runtime {
    user: Arc<GuestUser>,
    boot: String,
    maintenance: bool,
    services: Arc<Supervisor>,
    chromium: Arc<ChromiumPauseController>,
    inner: Mutex<Inner>,
    reprobe: Mutex<SessionProbeBackoff>,
    reprobe_seq: AtomicU64,
    events: broadcast::Sender<(String, Value)>,
    event_owner: watch::Sender<Option<String>>,
    capabilities: AtomicU8,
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
    oauth: Option<OAuth>,
    callback_pending: Option<Instant>,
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

struct OAuth {
    key: String,
    until: Instant,
    callback: Option<String>,
}

#[derive(Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Instance {
    id: String,
    version: String,
    groups: BTreeMap<PathBuf, Option<process::Identity>>,
    spawned: BTreeMap<i32, u64>,
    main: Option<(i32, u64)>,
    #[serde(skip)]
    stopping: bool,
    #[serde(skip)]
    stop_unverified: bool,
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
}

struct PackageProbe {
    state: &'static str,
    installed: Option<store::Installed>,
}

impl PackageProbe {
    fn read() -> Self {
        let (state, installed) = match store::installed() {
            Ok(Some(record)) => ("installed", Some(record)),
            Ok(None) => ("absent", None),
            Err(_) if store::unsettled().unwrap_or(false) => ("incomplete", None),
            Err(_) => ("unknown", None),
        };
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
    fn activation(&self) -> String {
        format!("cch-desktop-{}-activate.service", self.id)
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

#[derive(Clone, Copy, PartialEq, Eq, Serialize)]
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
        });
    }
}

pub(super) struct Work(Deferred);

enum Deferred {
    Package(Box<store::Job>, String, u64),
    Stop(String),
    Event(Event, Value),
}

impl Runtime {
    #[cfg(test)]
    pub(crate) fn test_lock(&self) -> impl Drop + '_ {
        self.inner.lock().unwrap()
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
            reprobe: Mutex::new(SessionProbeBackoff::default()),
            reprobe_seq: AtomicU64::new(0),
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
                    }
                    Ok(None) => {}
                    _ => inner.instance_unverified = true,
                }
            }
            let runtime = Arc::clone(&runtime);
            tokio::spawn(async move {
                let _ = tokio::task::spawn_blocking(artifact::mount_share).await;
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

    fn close_policy(&self, inner: &mut Inner) {
        inner.policy.allow_launch = false;
        inner.policy.allow_install = false;
        inner.oauth = None;
        inner.callback_pending = None;
        if let Some(job) = &inner.active_job {
            let _admission_lock = admission_lock().ok();
            let _ = fs::remove_file(permit(job));
        }
    }

    fn refresh(&self, inner: &mut Inner) -> &'static str {
        let token = session::token(&self.user).ok();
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
        let Some(instance) = &mut inner.instance else {
            return Ok(BTreeSet::new());
        };
        let before = instance.clone();
        let pids = self.scan_instance(instance, records)?;
        if *instance != before {
            instance.persist()?;
        }
        Ok(pids)
    }

    fn scan_instance(
        &self,
        instance: &mut Instance,
        records: &BTreeSet<process::Identity>,
    ) -> io::Result<BTreeSet<i32>> {
        let parent = process::slice(self.user.uid());
        let processes = process::scan(records)?;
        for task in &processes {
            if instance.tracks(&task.group) {
                instance.spawned.insert(task.pid, task.start);
            } else if instance.spawned.get(&task.pid) == Some(&task.start)
                && task.group == parent.join(format!("app-com.anthropic.Claude-{}.scope", task.pid))
            {
                let stamp = process::group_identity(&task.group)?;
                instance.groups.insert(task.group.clone(), Some(stamp));
            }
        }
        let mut pids = BTreeSet::new();
        for task in &processes {
            if instance.tracks(&task.group) {
                if !process::under(&task.group, &parent) || !records.contains(&task.identity) {
                    return Err(store::invalid());
                }
                if !process::sandboxed(task.pid).unwrap_or_else(|_| {
                    process::placement(task.pid, task.start).is_ok_and(|value| value.is_none())
                }) {
                    return Err(store::invalid());
                }
                pids.insert(task.pid);
            } else if instance.spawned.get(&task.pid) == Some(&task.start) {
                return Err(store::invalid());
            }
        }
        let lineage = process::lineage(&instance.spawned)?;
        if lineage.len() > 4096 {
            return Err(store::invalid());
        }
        for (&pid, &start) in &lineage {
            if let Some(group) = process::placement(pid, start)?
                && !instance.tracks(&group)
            {
                return Err(store::invalid());
            }
        }
        instance.spawned = lineage;
        Ok(pids)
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
            (Some(instance), _) if instance.stop_unverified => "unknown",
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
        let (original, job, generation, original_focus, tracking) = {
            let Ok(inner) = self.inner.lock() else { return };
            (
                inner.instance.clone(),
                inner.active_job.clone(),
                inner.generation,
                inner.last_focus.clone(),
                inner.link.is_some() || inner.instance.is_some(),
            )
        };
        let token = session::token(&self.user).ok();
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
            });
        }
        let probe = cached.as_ref().expect("platform sampled");
        let mut observed = original.clone();
        let mut pids = observed.as_mut().map_or_else(
            || Ok(BTreeSet::new()),
            |instance| self.scan_instance(instance, &probe.package.identities()),
        );
        let window = if tracking {
            self.sample_window(token.is_some(), &pids)
        } else {
            None
        };
        let stopped = pids.as_ref().is_ok_and(BTreeSet::is_empty)
            && observed.as_ref().is_some_and(|instance| {
                !instance.stopping
                    && instance.spawned.is_empty()
                    && instance
                        .groups
                        .keys()
                        .all(|group| process::populated(group).is_ok_and(|value| !value))
            });
        let mut inner = match self.inner.lock() {
            Ok(inner) => inner,
            Err(_) => return,
        };
        // A request may have installed a new instance, started a package job
        // or already noticed a new session while the probes were in flight.
        if inner.instance != original || inner.active_job != job || inner.generation != generation {
            return;
        }
        let current_focus = inner.last_focus == original_focus;
        self.apply_session(&mut inner, token);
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
            return;
        }
        if pids.is_ok()
            && observed != original
            && let Some(instance) = observed
        {
            // Persist only new lineage, before using it as authority to
            // signal or accept an instance on a subsequent request.
            match instance.persist() {
                Ok(()) => inner.instance = Some(instance),
                Err(error) => pids = Err(error),
            }
        }
        let window = window.unwrap_or_default();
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
            && (snapshot["resource"] != "ready" || snapshot["entries"][0]["run_state"] == "unknown")
        {
            instance.stopping = true;
            let id = instance.id.clone();
            self.close_policy(&mut inner);
            let runtime = Arc::clone(self);
            tokio::task::spawn_blocking(move || {
                let _ = runtime.stop(&id);
            });
        }
        let focus = window.focus(inner.instance.as_ref().map(|instance| instance.id.as_str()));
        if inner.last_state.as_ref() != Some(&snapshot) {
            self.emit(&inner, Event::State, snapshot.clone());
            inner.last_state = Some(snapshot);
        }
        if current_focus && inner.last_focus.as_ref() != Some(&focus) {
            self.emit(&inner, Event::Focus, json!({"focus":focus}));
            inner.last_focus = Some(focus);
        }
        if let Some(until) = inner.callback_pending {
            if until <= Instant::now() {
                inner.callback_pending = None;
            } else if current_focus
                && window.active_app()
                && let Some(instance) = &inner.instance
            {
                self.emit(
                    &inner,
                    Event::Oauth,
                    json!({"app_id":APP, "instance_id":instance.id, "stage":"app_activated"}),
                );
                inner.callback_pending = None;
            }
        }
        if stopped
            && pids.is_ok()
            && let Some(instance) = inner.instance.take()
        {
            inner.last_stopped = Some(instance.id);
            inner.oauth = None;
            let _ = fs::remove_file(instance_record());
        }
    }

    fn proof(&self, inner: &Inner, except_job: Option<&str>) -> Proof {
        if inner.instance_unverified {
            return Proof::Unknown;
        }
        if inner.reconciling {
            return Proof::Busy;
        }
        if inner
            .active_job
            .as_deref()
            .is_some_and(|id| Some(id) != except_job)
        {
            return Proof::Busy;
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
            for group in instance.groups.keys() {
                match process::populated(group) {
                    Ok(true) => return Proof::Busy,
                    Err(_) => return Proof::Unknown,
                    Ok(false) => {}
                }
            }
            match process::lineage(&instance.spawned) {
                Ok(live) if live.is_empty() => {}
                Ok(_) => return Proof::Busy,
                Err(_) => return Proof::Unknown,
            }
        }
        let records = match store::installed_record() {
            Ok(Some(record)) => record.identities,
            Ok(None) if store::dpkg().is_ok_and(|status| status.is_none()) => BTreeSet::new(),
            _ => return Proof::Unknown,
        };
        match process::scan(&records) {
            Ok(found) if found.is_empty() => Proof::Clear,
            Ok(_) => Proof::Busy,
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
                    self.close_policy(&mut inner);
                    if policy_generation <= inner.policy.generation {
                        return Err(STALE);
                    }
                    let revoked = revoked
                        .into_iter()
                        .map(|entry| {
                            let wire::AppId::ClaudeDesktop = entry.app_id;
                            entry.app_version
                        })
                        .collect::<Vec<_>>();
                    let state = store::data().map_err(|_| DENIED)?.join("revoked.json");
                    let prior = store::read::<Vec<String>>(&state).map_err(|_| DENIED)?;
                    if prior.as_ref().is_some_and(|prior| {
                        prior.len() > 256 || prior.iter().any(|old| !revoked_version(&revoked, old))
                    }) {
                        return Err(DENIED);
                    }
                    store::write(&state, &revoked).map_err(|_| DENIED)?;
                    inner.policy = Policy {
                        generation: policy_generation,
                        allow_launch,
                        allow_install,
                        revoked,
                    };
                    if let Some(instance) = &inner.instance
                        && revoked_version(&inner.policy.revoked, &instance.version)
                    {
                        work = Some(Deferred::Stop(instance.id.clone()));
                    }
                    json!({"policy_generation":policy_generation})
                }
                Operation::Launch {
                    app_id: wire::AppId::ClaudeDesktop,
                    policy_generation,
                } => {
                    self.check_launch(&inner, policy_generation)?;
                    let instance = self.launch(&mut inner)?;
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
                        inner.oauth = None;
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
                    let app = target == wire::Target::App;
                    if app {
                        self.check_launch(&inner, policy_generation.ok_or(STALE)?)?;
                        if inner
                            .instance
                            .as_ref()
                            .is_none_or(|instance| Some(&instance.id) != instance_id.as_ref())
                        {
                            return Err("stale_instance");
                        }
                    }
                    let identities = store::installed_record()
                        .ok()
                        .flatten()
                        .map(|record| record.identities)
                        .unwrap_or_default();
                    let pids = self
                        .pids(&mut inner, &identities)
                        .map_err(|_| "no_window")?;
                    let window = window::activate(&self.user, &pids, app)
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
                    inner.oauth = None;
                    inner.callback_pending = None;
                    inner.released = None;
                    inner.lease = Some(Lease {
                        id: lease_id.clone(),
                        purpose,
                        owner: token.into(),
                        generation,
                        last_clear: false,
                    });
                    let until = Instant::now() + Duration::from_secs(9);
                    while (inner.active_job.is_some() || inner.reconciling)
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
        if !session::mime_verified(&self.user) {
            return Err(DENIED);
        }
        Ok(())
    }

    fn check_launch(&self, inner: &Inner, policy: u64) -> Result<(), &'static str> {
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
        self.prerequisites(inner)?;
        let session = session::ready(&self.user).map_err(|_| "keyring_unavailable")?;
        if !session.keyring || Some(&session.token) != inner.session.as_ref() {
            return Err("keyring_unavailable");
        }
        if !session::mime_verified(&self.user) {
            return Err(DENIED);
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
            || revoked_version(&inner.policy.revoked, &record.version)
        {
            return Err(DENIED);
        }
        Ok(())
    }

    fn launch(&self, inner: &mut Inner) -> Result<String, &'static str> {
        let installed = store::installed()
            .map_err(|_| "package_failed")?
            .ok_or(DENIED)?;
        if inner.instance.is_some() {
            let pids = self
                .pids(inner, &installed.identities)
                .map_err(|_| "resource_unverified")?;
            if let Ok(Some(_)) = window::activate(&self.user, &pids, true) {
                return Ok(inner.instance.as_ref().unwrap().id.clone());
            }
        } else if self.proof(inner, None) != Proof::Clear {
            return Err("busy");
        }
        let parent = process::slice(self.user.uid());
        let existed = inner.instance.is_some();
        if !existed {
            inner.instance = Some(Instance {
                id: boot_id().map_err(|_| "unsupported")?,
                version: installed.version,
                groups: BTreeMap::new(),
                spawned: BTreeMap::new(),
                main: None,
                stopping: false,
                stop_unverified: false,
            });
        }
        let instance = inner.instance.as_mut().unwrap();
        let unit = if existed {
            instance.activation()
        } else {
            instance.unit()
        };
        let group = parent.join(&unit);
        if process::populated(&group).unwrap_or(true) {
            return Ok(instance.id.clone());
        }
        instance.groups.insert(group, None);
        instance.persist().map_err(|_| "resource_unverified")?;
        session::start(
            &self.user,
            &unit,
            &["/usr/local/bin/cch-desktop-client", "managed"],
        )
        .map_err(|_| "resource_unverified")?;
        let id = instance.id.clone();
        self.pids(inner, &installed.identities)
            .map_err(|_| "resource_unverified")?;
        Ok(id)
    }

    fn stop(&self, id: &str) -> Result<(), &'static str> {
        let started = Instant::now();
        {
            let mut inner = self.inner.lock().map_err(|_| UNVERIFIED)?;
            if inner.last_stopped.as_deref() == Some(id) {
                return Ok(());
            }
            if inner.stop_inflight.is_some() {
                if inner.stop_inflight.as_deref() != Some(id) {
                    return Err("stale_instance");
                }
                while inner.stop_inflight.as_deref() == Some(id)
                    && started.elapsed() < Duration::from_millis(7700)
                {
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
            if inner
                .instance
                .as_ref()
                .is_none_or(|instance| instance.id != id)
            {
                return Err("stale_instance");
            }
            inner.stop_inflight = Some(id.into());
        }
        let result = self.stop_instance(id, started);
        if let Ok(mut inner) = self.inner.lock() {
            inner.stop_inflight = None;
            if result.is_err()
                && let Some(instance) = &mut inner.instance
            {
                instance.stop_unverified = true;
            }
        }
        result
    }

    fn stop_instance(&self, id: &str, started: Instant) -> Result<(), &'static str> {
        let (mut groups, records) = {
            let mut inner = self.inner.lock().map_err(|_| UNVERIFIED)?;
            let record = store::installed_record()
                .map_err(|_| UNVERIFIED)?
                .ok_or(UNVERIFIED)?;
            let _ = self.pids(&mut inner, &record.identities);
            let instance = inner
                .instance
                .as_mut()
                .filter(|instance| instance.id == id)
                .ok_or("stale_instance")?;
            instance.stopping = true;
            let groups = instance.groups.clone();
            let main = instance.main;
            inner.oauth = None;
            inner.callback_pending = None;
            for task in process::scan(&record.identities).map_err(|_| UNVERIFIED)? {
                if main == Some((task.pid, task.start))
                    && record.identities.contains(&task.identity)
                {
                    let _ = task.signal(libc::SIGTERM);
                }
            }
            (groups, record.identities)
        };
        let mut killed = false;
        while started.elapsed() < Duration::from_millis(7700) {
            let mut inner = self.inner.lock().map_err(|_| UNVERIFIED)?;
            let _ = self.pids(&mut inner, &records);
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
            if groups
                .keys()
                .all(|group| process::populated(group).is_ok_and(|populated| !populated))
                && process::scan(&records).is_ok_and(|matches| matches.is_empty())
            {
                inner.instance = None;
                inner.last_stopped = Some(id.into());
                let _ = fs::remove_file(instance_record());
                return Ok(());
            }
            if !killed && started.elapsed() >= Duration::from_secs(5) {
                killed = true;
                if let Some(instance) = &inner.instance
                    && let Ok(tasks) = process::scan(&records)
                {
                    for task in tasks {
                        if instance.spawned.get(&task.pid) == Some(&task.start)
                            && records.contains(&task.identity)
                        {
                            let _ = task.signal(libc::SIGKILL);
                        }
                    }
                }
                for (group, stamp) in &groups {
                    if let Some(stamp) = stamp {
                        let _ = process::kill_group(group, *stamp);
                    }
                }
            }
            drop(inner);
            std::thread::sleep(Duration::from_millis(100));
        }
        Err(UNVERIFIED)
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
        if let Ok(mut inner) = self.inner.lock() {
            inner.active_job = None;
            if !persisted {
                job.state = store::JobState::Unknown;
                self.close_policy(&mut inner);
            }
            if inner.link.as_ref().is_some_and(|link| link.token == owner) {
                self.emit(&inner, Event::Job, json!({"job":job.projection()}));
            }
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
        let Ok(mut inner) = self.inner.lock() else {
            return false;
        };
        inner.reconciling = false;
        let Ok(Some(mut job)) = candidate else {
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
            .and_then(|identities| process::scan(&identities))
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
        if let Ok(mut inner) = self.inner.lock() {
            inner.active_job = None;
        }
        admitted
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
}
