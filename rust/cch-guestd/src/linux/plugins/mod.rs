pub(super) mod artifact;
mod forward;
pub(super) mod fs;
mod group;
mod identity;
mod isolation;
mod launch;
mod manage;
mod trial;
pub(super) use manage::Request as Manage;
#[cfg(test)]
mod tests;
mod wire;

use std::{
    collections::{BTreeMap, BTreeSet},
    ffi::CString,
    fs::File,
    io,
    path::PathBuf,
    sync::{Arc, Mutex, OnceLock},
    time::Duration,
};

use serde_json::{Value, json};
use tokio::{
    sync::{Notify, OwnedSemaphorePermit, Semaphore, broadcast, watch},
    task::{JoinHandle, JoinSet},
    time::{Instant, sleep, timeout, timeout_at},
};

use super::state::boot_id;
use forward::Endpoint;
use group::{Group, SweepState};
use identity::Identity;
use launch::{Child, Program};
use wire::{Handshake, MAX_LEDGER, Manifest, Spec};
pub(super) use wire::{Sync, Trial};

const STOP: Duration = Duration::from_secs(5);
const TERM: Duration = Duration::from_secs(3);
const PROBE: Duration = Duration::from_secs(3);
const PROBE_CLEANUP: Duration = Duration::from_secs(2);
const STARTUP: Duration = Duration::from_secs(3);
const RETRY: [u64; 5] = [1, 2, 4, 8, 16];
const STOP_TIMEOUT: &str = "stop_timeout";

pub(super) struct Supervisor {
    boot: String,
    base: Option<PathBuf>,
    availability: watch::Sender<Availability>,
    inner: Mutex<Inner>,
    events: broadcast::Sender<Value>,
    sync_slot: Arc<Semaphore>,
    trial_slot: Arc<Semaphore>,
    forward_slots: Arc<Semaphore>,
    disk_slot: Arc<Semaphore>,
    store: Arc<Mutex<artifact::Store>>,
    collect: Notify,
}

#[derive(Clone)]
struct Availability {
    sweep: SweepState,
    pending: bool,
    platform: Option<Arc<Platform>>,
}

struct Platform {
    plugins: PathBuf,
    mount: u64,
    masks: Vec<CString>,
}

#[derive(Default)]
struct Inner {
    generation: u64,
    forward_ready: Option<bool>,
    ledger: BTreeMap<String, Slot>,
    pending_events: Option<Vec<Value>>,
}

struct Slot {
    desired: Option<Spec>,
    status: Status,
    instance: Option<Arc<Instance>>,
    worker: Option<JoinHandle<()>>,
}

struct Instance {
    id: String,
    started_generation: u64,
    group: Group,
    endpoint: Arc<Endpoint>,
    child: OnceLock<Child>,
    management: Option<manage::Channel>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Status {
    Starting,
    Running,
    Stopped,
    Failed(&'static str),
    Absent,
}

impl Status {
    fn result(self, id: &str, instance: Option<&str>) -> Value {
        let state = match self {
            Self::Starting => "starting",
            Self::Running => "running",
            Self::Stopped => "stopped",
            Self::Failed(_) => "failed",
            Self::Absent => "absent",
        };
        let mut result = json!({"id": id, "state": state});
        if let Some(instance) = instance {
            result["instance_id"] = json!(instance);
        }
        if let Self::Failed(code) = self {
            result["code"] = json!(code);
        }
        result
    }
}

impl Supervisor {
    pub fn new(boot: String, base: Option<PathBuf>) -> Self {
        let pending = base.is_some();
        let sweep = if pending {
            SweepState::Sweeping
        } else {
            SweepState::Unknown
        };
        Self {
            boot,
            base,
            availability: watch::channel(Availability {
                sweep,
                pending,
                platform: None,
            })
            .0,
            inner: Mutex::default(),
            events: broadcast::channel(512).0,
            sync_slot: Arc::new(Semaphore::new(1)),
            trial_slot: Arc::new(Semaphore::new(1)),
            forward_slots: Arc::new(Semaphore::new(256)),
            disk_slot: Arc::new(Semaphore::new(1)),
            store: Arc::default(),
            collect: Notify::new(),
        }
    }

    pub fn start(self: &Arc<Self>, home: PathBuf) {
        if self.base.is_some() {
            let plugins = self.clone();
            tokio::spawn(async move { plugins.initialize(home).await });
            let plugins = self.clone();
            tokio::spawn(async move { plugins.collect_loop().await });
        }
        tokio::spawn(forward::run(self.clone()));
    }

    pub fn subscribe(&self) -> broadcast::Receiver<Value> {
        self.events.subscribe()
    }

    /// Desktop MIME argv is private only after pre-upgrade instances were
    /// swept. New extensions always pass the filtered procfs check at exec.
    pub(super) fn desktop_isolation(&self) -> bool {
        if self.base.is_some() {
            return self.availability.borrow().sweep == SweepState::Clean;
        }
        let groups = "/sys/fs/cgroup/system.slice/cch-guestd.service/plugins/cgroup.events";
        match std::fs::read_to_string(groups) {
            Ok(value) => value.lines().any(|line| line == "populated 0"),
            Err(error) => error.kind() == io::ErrorKind::NotFound,
        }
    }

    pub fn ping(&self, response: &mut Value) {
        let support = self.availability.borrow();
        response["plugin_sweep_state"] = json!(support.sweep.as_str());
        response["plugin_sync_generation"] = json!(self.inner.lock().unwrap().generation);
        if support.platform.is_some() {
            response["capabilities"]
                .as_array_mut()
                .expect("ping capabilities")
                .extend([
                    json!("plugin_host"),
                    json!("plugin_manage_v1"),
                    json!("plugin_console"),
                    json!("plugin_trial_v1"),
                ]);
        }
    }

    pub fn try_sync(&self) -> Result<OwnedSemaphorePermit, &'static str> {
        self.sync_slot
            .clone()
            .try_acquire_owned()
            .map_err(|_| "busy")
    }

    pub fn error(id: &str, code: &'static str) -> Value {
        json!({"id": id, "ok": false, "error": code, "code": code})
    }

    /// Once accepted, reconciliation lives independently of the requesting
    /// control connection. A later generation can recover a lost acknowledgement.
    pub async fn reconcile(
        self: Arc<Self>,
        request: Sync,
        _permit: OwnedSemaphorePermit,
        send: impl FnOnce(Value),
    ) {
        if request.guestd_boot_id != self.boot {
            send(Self::error(&request.id, "stale_instance"));
            return;
        }
        if request.sync_generation <= self.inner.lock().unwrap().generation {
            send(Self::error(&request.id, "stale_generation"));
            return;
        }
        let mut availability = self.availability.subscribe();
        if !request.plugins.is_empty() || availability.borrow().pending {
            let _ = timeout(
                group::SWEEP + PROBE,
                availability.wait_for(|state| !state.pending),
            )
            .await;
        }
        let platform = availability.borrow().platform.clone();
        let desired: BTreeMap<_, _> = request
            .plugins
            .iter()
            .filter(|item| item.enabled)
            .map(|item| (item.id.clone(), item.clone()))
            .collect();
        let queries: BTreeSet<_> = request
            .plugins
            .iter()
            .map(|item| item.id.as_str())
            .chain(request.stop_ids.iter().map(String::as_str))
            .collect();

        let mut stopping = JoinSet::new();
        {
            let mut inner = self.inner.lock().unwrap();
            let new_count = desired
                .keys()
                .filter(|id| !inner.ledger.contains_key(*id))
                .count();
            if platform.is_some() && inner.ledger.len() + new_count > MAX_LEDGER {
                send(Self::error(&request.id, wire::PROTOCOL_ERROR));
                return;
            }
            inner.generation = request.sync_generation;
            inner.pending_events = Some(Vec::new());
            for (id, slot) in &mut inner.ledger {
                if desired.get(id) == slot.desired.as_ref()
                    && slot.status != Status::Failed(STOP_TIMEOUT)
                {
                    continue;
                }
                if let Some(instance) = &slot.instance {
                    instance.revoke();
                }
                let worker = slot.worker.take();
                if let Some(worker) = &worker {
                    worker.abort();
                }
                let id = id.clone();
                let instance = slot.instance.clone();
                stopping.spawn(async move {
                    if let Some(worker) = worker {
                        let _ = worker.await;
                    }
                    let stopped = match &instance {
                        Some(instance) => instance.stop(TERM, STOP).await.is_ok(),
                        None => true,
                    };
                    (id, instance, stopped)
                });
            }
        }
        while let Some(outcome) = stopping.join_next().await {
            let Ok((id, instance, stopped)) = outcome else {
                continue;
            };
            let mut inner = self.inner.lock().unwrap();
            let slot = inner.ledger.get_mut(&id).unwrap();
            if stopped {
                slot.desired = None;
                slot.instance = None;
                slot.status = Status::Stopped;
                self.event(
                    &mut inner,
                    &id,
                    Status::Stopped,
                    instance.as_ref().map(|value| value.id.as_str()),
                );
            } else {
                slot.status = Status::Failed(STOP_TIMEOUT);
                self.event(
                    &mut inner,
                    &id,
                    Status::Failed(STOP_TIMEOUT),
                    instance.as_ref().map(|value| value.id.as_str()),
                );
            }
        }
        let mut inner = self.inner.lock().unwrap();
        if let Some(platform) = &platform {
            for (id, spec) in &desired {
                if inner.ledger.get(id).is_some_and(|slot| {
                    slot.desired.as_ref() == Some(spec) || slot.instance.is_some()
                }) {
                    continue;
                }
                let worker = tokio::spawn(self.clone().run_plugin(
                    spec.clone(),
                    platform.clone(),
                    request.sync_generation,
                ));
                inner.ledger.insert(
                    id.clone(),
                    Slot {
                        desired: Some(spec.clone()),
                        status: Status::Starting,
                        instance: None,
                        worker: Some(worker),
                    },
                );
                self.event(&mut inner, id, Status::Starting, None);
            }
        }
        let mut ids = queries;
        ids.extend(inner.ledger.keys().map(String::as_str));
        let results: Vec<_> = ids
            .into_iter()
            .map(|id| {
                if let Some(slot) = inner.ledger.get(id) {
                    slot.status
                        .result(id, slot.instance.as_ref().map(|value| value.id.as_str()))
                } else if desired.contains_key(id) {
                    Status::Failed("unsupported").result(id, None)
                } else {
                    Status::Absent.result(id, None)
                }
            })
            .collect();
        // The control writer drains the response queue before polling plugin
        // events. Queue the response on the current-thread runtime before
        // releasing any events from this generation.
        send(json!({
            "id": request.id, "ok": true, "guestd_boot_id": self.boot,
            "sync_generation": inner.generation,
            "forward_ready": inner.forward_ready.unwrap_or(false),
            "plugin_sweep_state": self.availability.borrow().sweep.as_str(),
            "results": results,
        }));
        for event in inner.pending_events.take().unwrap() {
            let _ = self.events.send(event);
        }
        self.collect.notify_one();
    }

    fn event(&self, inner: &mut Inner, id: &str, status: Status, instance: Option<&str>) {
        let mut event = status.result(id, instance);
        event["event"] = json!("plugin_state");
        event["guestd_boot_id"] = json!(self.boot);
        event["sync_generation"] = json!(inner.generation);
        if let Some(pending) = &mut inner.pending_events {
            pending.push(event);
        } else {
            let _ = self.events.send(event);
        }
    }

    fn status(&self, id: &str, status: Status) {
        let mut inner = self.inner.lock().unwrap();
        let slot = inner.ledger.get_mut(id).unwrap();
        let instance = slot.instance.as_ref().map(|value| value.id.clone());
        slot.status = status;
        self.event(&mut inner, id, status, instance.as_deref());
    }

    fn forward_ready(&self, ready: bool) {
        let mut inner = self.inner.lock().unwrap();
        if inner.forward_ready.replace(ready) == Some(ready) {
            return;
        }
        if !ready {
            // Listener failure invalidates the host's forwarding epoch. Shut
            // down outstanding channels but keep the plugin and health probes.
            for slot in inner.ledger.values() {
                if let Some(instance) = &slot.instance {
                    instance.endpoint.close_forwarding();
                    if let Some(channel) = &instance.management {
                        channel.invalidate(false);
                    }
                }
            }
        }
        let _ = self
            .events
            .send(json!({"event": "plugin_forward", "guestd_boot_id": self.boot, "ready": ready}));
    }

    fn admit<T>(
        &self,
        hello: &Handshake,
        accept: impl FnOnce(&Arc<Instance>, OwnedSemaphorePermit) -> Result<T, &'static str>,
    ) -> Result<T, &'static str> {
        if hello.guestd_boot_id != self.boot {
            return Err("stale_instance");
        }
        let inner = self.inner.lock().unwrap();
        if hello.sync_generation > inner.generation {
            return Err("stale_generation");
        }
        let slot = inner.ledger.get(&hello.plugin_id).ok_or("not_running")?;
        let instance = slot.instance.as_ref().ok_or("not_running")?;
        if instance.id != hello.instance_id {
            return Err("stale_instance");
        }
        if hello.sync_generation < instance.started_generation {
            return Err("stale_generation");
        }
        if slot.status != Status::Running || !instance.alive() || inner.forward_ready != Some(true)
        {
            return Err("not_running");
        }
        let permit = self
            .forward_slots
            .clone()
            .try_acquire_owned()
            .map_err(|_| "busy")?;
        accept(instance, permit)
    }

    async fn initialize(self: Arc<Self>, home: PathBuf) {
        let base = self.base.clone().unwrap();
        let sweep_base = base.clone();
        let (sweep, plugins) = match timeout(
            group::SWEEP,
            tokio::task::spawn_blocking(move || group::sweep(&sweep_base)),
        )
        .await
        {
            Ok(Ok(result)) => result,
            Ok(Err(_)) => (SweepState::Unknown, None),
            Err(_) => (SweepState::Residual, None),
        };
        self.availability.send_replace(Availability {
            sweep,
            pending: plugins.is_some(),
            platform: None,
        });
        if let Some(plugins) = plugins {
            let platform = self.probe(base, plugins, home).await.ok().map(Arc::new);
            self.availability.send_replace(Availability {
                sweep,
                pending: false,
                platform,
            });
        }
    }

    async fn probe(&self, base: PathBuf, plugins: PathBuf, home: PathBuf) -> io::Result<Platform> {
        let deadline = Instant::now() + PROBE;
        let mut instance = None;
        let result = timeout_at(deadline, async {
            let platform = tokio::task::spawn_blocking(move || {
                group::enable(&base, &plugins)?;
                let masks = isolation::prepare(&home)?;
                let mount = artifact::mount_share()?;
                forward::probe_peer_pidfd()?;
                Ok::<_, io::Error>(Platform {
                    plugins,
                    mount,
                    masks,
                })
            })
            .await
            .map_err(io::Error::other)??;
            let nobody = Identity::probe()?;
            let socket_id = boot_id()?;
            let mask_source = isolation::probe_source(&socket_id);
            let endpoint = Endpoint::create(&socket_id, nobody.uid, nobody.gid)?;
            let group = match Group::create(&platform.plugins, &format!("probe-{}", self.boot)) {
                Ok(group) => group,
                Err(error) => {
                    let _ = endpoint.remove((Instant::now() + PROBE_CLEANUP).into_std());
                    return Err(error);
                }
            };
            let active = instance.insert(Arc::new(Instance {
                id: socket_id,
                started_generation: 0,
                group,
                endpoint,
                child: OnceLock::new(),
                management: None,
            }));
            active.group.limits(&wire::Resources::default())?;
            let args = [
                "-c".into(),
                "setsid -f /bin/sleep 30; exec /bin/sleep 30".into(),
            ];
            let home = File::open("/")?;
            let executable = File::open("/bin/sh")?;
            let (child, startup) = launch::start(
                &active.group,
                Program {
                    management: None,
                    id: "cch-plugin-probe",
                    executable: &executable,
                    args: &args,
                    home: &home,
                    socket: active
                        .endpoint
                        .socket_path()
                        .to_str()
                        .ok_or_else(fs::invalid)?,
                    identity: &nobody,
                    masks: &platform.masks,
                    console: false,
                    mask_source: &mask_source,
                },
            )?;
            let child = active.child.get_or_init(|| child);
            startup.confirm().await.map_err(io::Error::other)?;
            let status = std::fs::read_to_string(format!("/proc/{}/status", child.pid))?;
            if !active.group.contains(child.pid) || !probe_status(&status, nobody.uid, nobody.gid) {
                return Err(fs::invalid());
            }
            loop {
                if !child.alive() {
                    return Err(fs::invalid());
                }
                let detached = active.group.pids()?.into_iter().any(|pid| {
                    pid != child.pid
                        && active.group.contains(pid)
                        && unsafe { libc::getsid(pid) } == pid
                        && std::fs::read_to_string(format!("/proc/{pid}/comm"))
                            .is_ok_and(|comm| comm.trim() == "sleep")
                });
                if detached {
                    break;
                }
                sleep(Duration::from_millis(10)).await;
            }
            isolation::verify_probe_namespace(child.pid, &mask_source)?;
            active
                .stop(
                    Duration::ZERO,
                    deadline.saturating_duration_since(Instant::now()),
                )
                .await?;
            instance = None;
            isolation::verify_no_probe_mounts(&mask_source)?;
            Ok(platform)
        })
        .await;
        if let Some(instance) = instance {
            let _ = instance.stop(Duration::ZERO, PROBE_CLEANUP).await;
        }
        result.map_err(io::Error::other)?
    }

    async fn collect_loop(self: Arc<Self>) {
        loop {
            self.collect.notified().await;
            if self.availability.borrow().platform.is_none() {
                continue;
            }
            let permit = self
                .disk_slot
                .clone()
                .acquire_owned()
                .await
                .expect("disk slot stays open");
            let keep = self
                .inner
                .lock()
                .unwrap()
                .ledger
                .values()
                .filter_map(|slot| slot.desired.as_ref().map(|spec| spec.tree_sha256.clone()))
                .collect();
            let store = self.store.clone();
            let _ = tokio::task::spawn_blocking(move || {
                let _permit = permit;
                store.lock().unwrap().collect(&keep)
            })
            .await;
        }
    }

    async fn prepare(
        &self,
        spec: &Spec,
        mount: u64,
    ) -> Result<(File, Manifest, Identity, File), &'static str> {
        let permit = self
            .disk_slot
            .clone()
            .acquire_owned()
            .await
            .expect("disk slot stays open");
        let store = self.store.clone();
        let spec = spec.clone();
        tokio::task::spawn_blocking(move || {
            let _permit = permit;
            let (executable, manifest) = store.lock().unwrap().prepare(mount, &spec)?;
            let (identity, home) = if spec.console {
                if spec.id != "magpie"
                    || !manifest.args.iter().any(|x| x == "--cch-console")
                    || !manifest.args.iter().any(|x| x == "--cch-manage-v1")
                {
                    return Err("manifest_invalid");
                }
                Identity::magpie().map_err(|_| "data_dir_invalid")?
            } else {
                Identity::plugin(&spec.id)?
            };
            Ok((executable, manifest, identity, home))
        })
        .await
        .map_err(|_| "spawn_failed")?
    }

    async fn run_plugin(self: Arc<Self>, spec: Spec, platform: Arc<Platform>, mut generation: u64) {
        for attempt in 0..=RETRY.len() {
            let outcome = self.run_instance(&spec, &platform, generation).await;
            let failure = match outcome {
                Ok(code) | Err(code) => code,
            };
            let instance = self.inner.lock().unwrap().ledger[&spec.id].instance.clone();
            if let Some(instance) = &instance {
                // Close forwarding before publishing any failed state, even
                // when the process tree takes the full stop deadline to exit.
                instance.revoke();
            }
            self.status(&spec.id, Status::Failed(failure));
            if let Some(instance) = instance {
                if instance.stop(TERM, STOP).await.is_err() {
                    self.status(&spec.id, Status::Failed(STOP_TIMEOUT));
                    return;
                }
                let mut inner = self.inner.lock().unwrap();
                inner.ledger.get_mut(&spec.id).unwrap().instance = None;
                self.event(&mut inner, &spec.id, Status::Stopped, Some(&instance.id));
                self.event(&mut inner, &spec.id, Status::Failed(failure), None);
            }
            let Some(seconds) = RETRY.get(attempt) else {
                return;
            };
            if outcome.is_err() {
                return;
            }
            sleep(Duration::from_secs(*seconds)).await;
            generation = self.inner.lock().unwrap().generation;
            self.status(&spec.id, Status::Starting);
        }
    }

    // Ok contains a runtime failure eligible for retry. Err contains an
    // artifact, setup or launch failure which needs a change to the desired item.
    async fn run_instance(
        &self,
        spec: &Spec,
        platform: &Platform,
        generation: u64,
    ) -> Result<&'static str, &'static str> {
        let (executable, manifest, identity, home) = self.prepare(spec, platform.mount).await?;
        let id = boot_id().map_err(|_| "spawn_failed")?;
        let endpoint =
            Endpoint::create(&id, identity.uid, identity.gid).map_err(|_| "endpoint_unverified")?;
        let group = match Group::create(&platform.plugins, &format!("{}-{id}", spec.id)) {
            Ok(group) => group,
            Err(_) => {
                let _ = endpoint.remove((Instant::now() + STOP).into_std());
                return Err("spawn_failed");
            }
        };
        let (management, plugin_fd) = manage::Channel::open(&manifest.args);
        let instance = Arc::new(Instance {
            management,
            id,
            started_generation: generation,
            endpoint,
            group,
            child: OnceLock::new(),
        });
        self.inner
            .lock()
            .unwrap()
            .ledger
            .get_mut(&spec.id)
            .unwrap()
            .instance = Some(instance.clone());
        self.status(&spec.id, Status::Starting);
        instance
            .group
            .limits(&manifest.resources)
            .map_err(|_| "spawn_failed")?;
        let mut masks = platform.masks.clone();
        if spec.console {
            masks.retain(|p| {
                p.as_c_str() != c"/mnt/cchclaude"
                    && p.as_bytes() != identity.home.as_os_str().as_encoded_bytes()
            });
            for child in ["share", ".config/chromium", ".cache/chromium"] {
                masks.push(
                    CString::new(identity.home.join(child).as_os_str().as_encoded_bytes())
                        .map_err(|_| "data_dir_invalid")?,
                );
            }
        }
        let (child, startup) = launch::start(
            &instance.group,
            Program {
                management: plugin_fd,
                id: &spec.id,
                executable: &executable,
                args: &manifest.args,
                home: &home,
                socket: instance
                    .endpoint
                    .socket_path()
                    .to_str()
                    .ok_or("spawn_failed")?,
                identity: &identity,
                masks: &masks,
                console: spec.console,
                mask_source: c"tmpfs",
            },
        )
        .map_err(|_| "spawn_failed")?;
        let child = instance.child.get_or_init(|| child);
        timeout(STARTUP, startup.confirm())
            .await
            .map_err(|_| "spawn_failed")??;
        let failure = tokio::select! {
            biased;
            _ = child.exited() => "unhealthy",
            code = self.monitor(spec, &instance, &manifest) => code,
        };
        if failure == "unhealthy" {
            Ok(failure)
        } else {
            Err(failure)
        }
    }

    async fn monitor(&self, spec: &Spec, instance: &Instance, manifest: &Manifest) -> &'static str {
        let mut failures = 0;
        let mut running = false;
        let id = &spec.id;
        let console = spec.console;
        let mut checks = tokio::time::interval(Duration::from_millis(manifest.health.interval_ms));
        checks.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            checks.tick().await;
            let uid = instance.endpoint.uid;
            let pid = console.then(|| instance.child.get().unwrap().pid);
            let Ok(Ok(port)) =
                tokio::task::spawn_blocking(move || isolation::tcp_listener(uid, pid)).await
            else {
                return "endpoint_unverified";
            };
            if port.is_some() != console && (running || port.is_some()) {
                return "endpoint_unverified";
            }
            match forward::healthy(instance, &manifest.health.path).await {
                Ok(true) if !console || port.is_some() => {
                    failures = 0;
                    if !running {
                        self.status(id, Status::Running);
                        running = true;
                    }
                }
                Err("endpoint_unverified") => return "endpoint_unverified",
                _ => {
                    failures += 1;
                    if failures >= 3 {
                        return "unhealthy";
                    }
                }
            }
        }
    }
}

impl Instance {
    fn revoke(&self) {
        self.endpoint.revoke();
        if let Some(channel) = &self.management {
            channel.invalidate(true);
        }
    }

    fn alive(&self) -> bool {
        self.child.get().is_some_and(Child::alive)
    }

    async fn stop(&self, grace: Duration, budget: Duration) -> io::Result<()> {
        let started = Instant::now();
        let deadline = started + budget;
        self.revoke();
        timeout_at(deadline, async {
            if !grace.is_zero() {
                let _ = self.group.term();
            }
            if grace.is_zero()
                || self
                    .group
                    .wait_empty(deadline.min(started + grace))
                    .await
                    .is_err()
            {
                self.group.kill()?;
                self.group.wait_empty(deadline).await?;
            }
            if let Some(child) = self.child.get() {
                while child.reap().is_err() {
                    sleep(Duration::from_millis(10)).await;
                }
            }
            self.endpoint.await_drained().await;
            let endpoint = self.endpoint.clone();
            tokio::task::spawn_blocking(move || endpoint.remove(deadline.into_std()))
                .await
                .map_err(io::Error::other)??;
            self.group.remove()
        })
        .await
        .map_err(io::Error::other)?
    }
}

fn probe_status(status: &str, uid: u32, gid: u32) -> bool {
    let field = |key| {
        status
            .lines()
            .find_map(|line| line.strip_prefix(key))
            .map(str::trim)
    };
    group::ids(status, uid, gid)
        && field("NoNewPrivs:") == Some("1")
        && field("Groups:") == Some("")
        && ["CapInh:", "CapBnd:", "CapEff:", "CapPrm:", "CapAmb:"]
            .into_iter()
            .all(|key| {
                field(key).is_some_and(|value| {
                    !value.is_empty() && value.bytes().all(|byte| byte == b'0')
                })
            })
}
