//! A staged Magpie can answer local health checks without credentials or management.
//! No ledger entry, forwarding route, or reference to the installed user's home.
use super::*;
use std::future::Future;

const UNCERTAIN: &str = "trial_unconfirmed";
const CHECK: Duration = Duration::from_secs(35);

impl Supervisor {
    pub fn try_trial(&self) -> Result<OwnedSemaphorePermit, &'static str> {
        self.trial_slot
            .clone()
            .try_acquire_owned()
            .map_err(|_| "busy")
    }

    pub async fn trial(
        &self,
        request: Trial,
        permit: OwnedSemaphorePermit,
        disconnected: impl Future<Output = ()>,
    ) -> Value {
        let Some(platform) = self.availability.borrow().platform.clone() else {
            return Self::error(&request.id, "unsupported");
        };
        if request.guestd_boot_id != self.boot {
            return Self::error(&request.id, "stale_instance");
        }
        let spec = &request.item;
        let mut active = None;
        let prepare = async {
            let disk = self
                .disk_slot
                .clone()
                .acquire_owned()
                .await
                .map_err(|_| UNCERTAIN)?;
            let store = self.store.clone();
            let item = spec.clone();
            let mount = platform.mount;
            let (executable, manifest, mut identity) = tokio::task::spawn_blocking(move || {
                let _disk = disk;
                let (file, manifest) = store.lock().unwrap().prepare(mount, &item)?;
                let identity = Identity::trial().map_err(|_| UNCERTAIN)?;
                Ok::<_, &'static str>((file, manifest, identity))
            })
            .await
            .map_err(|_| UNCERTAIN)??;
            let id = boot_id().map_err(|_| UNCERTAIN)?;
            let endpoint =
                Endpoint::create(&id, identity.uid, identity.gid).map_err(|_| UNCERTAIN)?;
            let group = match Group::create(&platform.plugins, &format!("trial-{id}")) {
                Ok(group) => group,
                Err(_) => {
                    let _ = endpoint.remove((Instant::now() + STOP).into_std());
                    return Err(UNCERTAIN);
                }
            };
            let instance: &Instance = active.insert(Instance {
                id,
                started_generation: 0,
                group,
                endpoint,
                child: OnceLock::new(),
                management: None,
            });
            instance
                .group
                .limits(&manifest.resources)
                .map_err(|_| UNCERTAIN)?;
            let socket = instance.endpoint.socket_path();
            let root = socket.parent().ok_or(UNCERTAIN)?;
            let parent = fs::open_absolute(root).map_err(|_| UNCERTAIN)?;
            let home = fs::ensure_dir(&parent, c"home", identity.uid, identity.gid, 0o700, true)
                .map_err(|_| UNCERTAIN)?;
            identity.home = root.join("home");
            let mut masks = platform.masks.clone();
            masks.push(CString::new(artifact::DATA).map_err(|_| UNCERTAIN)?);
            let (child, startup) = launch::start_trial(
                &instance.group,
                Program {
                    management: None,
                    console: false,
                    id: &spec.id,
                    executable: &executable,
                    args: &manifest.args,
                    home: &home,
                    socket: socket.to_str().ok_or(UNCERTAIN)?,
                    identity: &identity,
                    masks: &masks,
                    mask_source: c"tmpfs",
                },
            )
            .map_err(|_| UNCERTAIN)?;
            let child = instance.child.get_or_init(|| child);
            timeout(STARTUP, startup.confirm())
                .await
                .map_err(|_| UNCERTAIN)??;
            Ok(async move {
                tokio::select! {
                    biased;
                    _ = child.exited() => Ok(false),
                    result = check_health(instance, &manifest) => result,
                }
            })
        };
        let result = tokio::select! {
            biased;
            _ = disconnected => Err(UNCERTAIN),
            result = check_until(Instant::now() + CHECK, prepare) => result,
        };
        self.collect.notify_one();
        // The deadline above cancels observation only. A response never certifies
        // success until the entire cgroup, private socket and HOME have gone.
        if let Some(instance) = active
            && instance.stop(Duration::ZERO, STOP).await.is_err()
        {
            // Do not reuse the trial UID after an unproven stop.
            permit.forget();
            return Self::error(&request.id, STOP_TIMEOUT);
        }
        match result {
            Ok(healthy) => json!({
                "id": request.id, "ok": true, "guestd_boot_id": self.boot,
                "sha256": spec.sha256, "tree_sha256": spec.tree_sha256,
                "healthy": healthy, "clean": true,
            }),
            Err(code) => Self::error(&request.id, code),
        }
    }
}

// Both phases share one deadline. Only a confirmed launch can fail the health check.
async fn check_until<F: Future<Output = Result<bool, &'static str>>>(
    deadline: Instant,
    prepare: impl Future<Output = Result<F, &'static str>>,
) -> Result<bool, &'static str> {
    let probe = timeout_at(deadline, prepare)
        .await
        .map_err(|_| UNCERTAIN)??;
    timeout_at(deadline, probe).await.unwrap_or(Ok(false))
}

#[derive(Default)]
struct Health {
    consecutive: u8,
    failures: u8,
    ready_once: bool,
}

impl Health {
    fn observe(&mut self, healthy: bool) -> Option<bool> {
        if healthy {
            self.ready_once = true;
            self.consecutive += 1;
        } else {
            self.consecutive = 0;
            // Before first readiness the overall deadline bounds a slow start.
            if self.ready_once {
                self.failures += 1;
            }
        }
        if self.consecutive == 2 {
            Some(true)
        } else if self.failures == 3 {
            Some(false)
        } else {
            None
        }
    }
}

async fn check_listeners(instance: &Instance) -> Result<bool, &'static str> {
    let pid = instance.child.get().ok_or(UNCERTAIN)?.pid;
    let listening = tokio::task::spawn_blocking(move || isolation::trial_tcp_listener(pid))
        .await
        .map_err(|_| UNCERTAIN)?
        .map_err(|_| UNCERTAIN)?;
    // A disappearing process must never count as a clean network table.
    Ok(!listening && instance.alive())
}

async fn check_health(instance: &Instance, manifest: &Manifest) -> Result<bool, &'static str> {
    let mut health = Health::default();
    // A long steady-state interval must still allow two probes inside CHECK.
    let interval = Duration::from_millis(manifest.health.interval_ms).min(Duration::from_secs(5));
    let mut checks = tokio::time::interval(interval);
    checks.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        checks.tick().await;
        if !check_listeners(instance).await? {
            return Ok(false);
        }
        let healthy = match forward::healthy(instance, &manifest.health.path).await {
            Ok(ok) => ok,
            Err("unhealthy") => false,
            Err(code) => return Err(code),
        };
        // A health request itself may have caused the server to bind.
        if !check_listeners(instance).await? {
            return Ok(false);
        }
        if let Some(pass) = health.observe(healthy) {
            return Ok(pass);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn deadline_distinguishes_unconfirmed_startup_from_unhealthy_process() {
        let preparing = async {
            std::future::pending::<()>().await;
            Ok(async { Ok(true) })
        };
        let result = check_until(Instant::now(), preparing).await;
        assert_eq!(result, Err(UNCERTAIN));

        let delayed = |eventually_ready: bool| async move {
            let mut health = Health::default();
            for _ in 0..8 {
                assert_eq!(health.observe(false), None);
            }
            if !eventually_ready {
                std::future::pending::<()>().await;
            }
            assert_eq!(health.observe(true), None);
            Ok(health.observe(true).unwrap())
        };
        let result = check_until(Instant::now(), async { Ok(delayed(false)) }).await;
        assert_eq!(result, Ok(false));
        let deadline = Instant::now() + CHECK;
        let result = check_until(deadline, async { Ok(delayed(true)) }).await;
        assert_eq!(result, Ok(true));
    }

    #[test]
    fn slow_start_needs_two_adjacent_successes_and_three_failures_end_the_trial() {
        for (samples, expected) in [
            (vec![false, false, false, false, false, true, true], true),
            (vec![true, false, true, true], true),
            (vec![true, false, false, false], false),
            (vec![true, false, true, false, true, false], false),
        ] {
            let mut status = Health::default();
            let count = samples.len();
            for (index, sample) in samples.into_iter().enumerate() {
                assert_eq!(
                    status.observe(sample),
                    (index + 1 == count).then_some(expected)
                );
            }
        }
    }
}
