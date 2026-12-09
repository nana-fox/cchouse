use super::*;
use crate::linux::state::tests::{BOOT, Scratch};
use std::{
    io::{Read, Write},
    path::Path,
};
use wire::tests::{spec, sync};

async fn reconcile(plugins: &Arc<Supervisor>, request: Value) -> Value {
    let request = Sync::parse(request.to_string().as_bytes()).unwrap();
    let mut reply = None;
    plugins
        .clone()
        .reconcile(request, plugins.try_sync().unwrap(), |value| {
            reply = Some(value)
        })
        .await;
    reply.unwrap()
}

fn seeded(plugins: &Supervisor, status: Status) {
    plugins.inner.lock().unwrap().ledger.insert(
        "hello-http".into(),
        Slot {
            desired: Some(serde_json::from_value(spec()).unwrap()),
            status,
            instance: None,
            worker: None,
        },
    );
}

#[tokio::test]
async fn stop_queries_remain_absent_and_unsupported_starts_do_not_enter_the_ledger() {
    let plugins = Arc::new(Supervisor::new(BOOT.into(), None));
    for generation in 1..=2 {
        let reply = reconcile(&plugins, sync(generation, vec![], vec!["hello-http"])).await;
        assert_eq!(
            reply["results"],
            json!([{"id":"hello-http","state":"absent"}])
        );
        assert_eq!(reply["plugin_sweep_state"], "unknown");
    }
    let reply = reconcile(&plugins, sync(3, vec![spec()], vec![])).await;
    assert_eq!(reply["results"][0]["code"], "unsupported");
    assert!(plugins.inner.lock().unwrap().ledger.is_empty());
}

#[tokio::test]
async fn lost_ack_is_recoverable_and_generation_events_follow_the_response() {
    let plugins = Arc::new(Supervisor::new(BOOT.into(), None));
    plugins
        .availability
        .send_modify(|state| state.sweep = SweepState::Clean);
    seeded(&plugins, Status::Failed("spawn_failed"));
    let mut events = plugins.subscribe();
    let request = Sync::parse(sync(1, vec![], vec![]).to_string().as_bytes()).unwrap();
    plugins
        .clone()
        .reconcile(request, plugins.try_sync().unwrap(), |value| {
            assert_eq!(
                value["results"],
                json!([{"id":"hello-http","state":"stopped"}])
            );
            assert!(
                events.try_recv().is_err(),
                "event escaped before the ACK was queued"
            );
        })
        .await;
    let event = events.try_recv().unwrap();
    assert_eq!(event["event"], "plugin_state");
    assert_eq!(event["sync_generation"], 1);
    assert_eq!(event["state"], "stopped");
    let stale = reconcile(&plugins, sync(1, vec![spec()], vec![])).await;
    assert_eq!(stale["code"], "stale_generation");
    let mut other_boot = sync(2, vec![spec()], vec![]);
    other_boot["guestd_boot_id"] = json!("2".repeat(32));
    assert_eq!(
        reconcile(&plugins, other_boot).await["code"],
        "stale_instance"
    );
    let replay = reconcile(&plugins, sync(2, vec![], vec!["hello-http"])).await;
    assert_eq!(
        replay["results"],
        json!([{"id":"hello-http","state":"stopped"}])
    );
    assert_eq!(replay["plugin_sweep_state"], "clean");
    assert_eq!(replay["sync_generation"], 2);
}

#[tokio::test]
async fn full_ledger_rejects_new_starts_without_advancing_generation() {
    let plugins = Arc::new(Supervisor::new(BOOT.into(), None));
    plugins.availability.send_modify(|state| {
        state.sweep = SweepState::Clean;
        state.platform = Some(Arc::new(Platform {
            plugins: PathBuf::new(),
            mount: 0,
            masks: Vec::new(),
        }));
    });
    {
        let mut inner = plugins.inner.lock().unwrap();
        for index in 0..MAX_LEDGER {
            inner.ledger.insert(
                format!("hello-http-{index}"),
                Slot {
                    desired: None,
                    status: Status::Stopped,
                    instance: None,
                    worker: None,
                },
            );
        }
    }
    let reply = reconcile(&plugins, sync(1, vec![spec()], vec![])).await;
    assert_eq!(reply["code"], "protocol_error");
    let inner = plugins.inner.lock().unwrap();
    assert_eq!(inner.generation, 0);
    assert_eq!(inner.ledger.len(), MAX_LEDGER);
}

#[tokio::test]
async fn an_unchanged_enabled_item_keeps_its_instance_across_generations() {
    let plugins = Arc::new(Supervisor::new(BOOT.into(), None));
    seeded(&plugins, Status::Running);
    let root = Scratch::new("hello-http-generation");
    let instance = Arc::new(Instance {
        id: "1".repeat(32),
        started_generation: 1,
        group: Group::test_group(true),
        endpoint: forward::test_endpoint(&root),
        child: OnceLock::new(),
    });
    plugins
        .inner
        .lock()
        .unwrap()
        .ledger
        .get_mut("hello-http")
        .unwrap()
        .instance = Some(instance.clone());
    let reply = reconcile(&plugins, sync(2, vec![spec()], vec![])).await;
    assert_eq!(
        reply["results"],
        json!([{"id":"hello-http","state":"running","instance_id":instance.id}])
    );
    let inner = plugins.inner.lock().unwrap();
    let active = inner.ledger["hello-http"].instance.as_ref().unwrap();
    assert!(Arc::ptr_eq(active, &instance));
    assert_eq!(active.started_generation, 1);
}

#[tokio::test]
async fn pending_sweep_leaves_ping_available_and_residual_disables_plugins() {
    let plugins = Arc::new(Supervisor::new(BOOT.into(), Some("/unavailable".into())));
    let waiting = tokio::spawn({
        let plugins = plugins.clone();
        async move { reconcile(&plugins, sync(1, vec![spec()], vec![])).await }
    });
    tokio::task::yield_now().await;
    assert!(!waiting.is_finished());
    let mut ping = json!({"capabilities":[]});
    plugins.ping(&mut ping);
    assert_eq!(ping["plugin_sweep_state"], "sweeping");
    assert_eq!(ping["plugin_sync_generation"], 0);
    plugins.availability.send_modify(|state| {
        state.pending = false;
        state.sweep = SweepState::Residual;
    });
    let reply = waiting.await.unwrap();
    assert_eq!(reply["plugin_sweep_state"], "residual");
    assert_eq!(reply["results"][0]["code"], "unsupported");
}

/// Run explicitly in a disposable, privileged Linux container with a private
/// cgroup namespace and the test executable as its initial process.
#[tokio::test]
#[ignore = "requires a disposable Linux container with writable cgroup v2 and mount privileges"]
async fn real_launcher_masks_shares_and_reaps_detached_hello_http() {
    assert_eq!(std::env::var("CCH_TEST_PLUGIN_KERNEL").as_deref(), Ok("1"));
    assert_eq!(
        std::fs::read_to_string("/proc/self/cgroup").unwrap(),
        "0::/\n"
    );
    let root = Path::new("/sys/fs/cgroup");
    let daemon = super::super::cgroup::subgroup(root, "daemon").unwrap();
    std::fs::write(daemon.join("cgroup.procs"), b"0").unwrap();
    let plugins = super::super::cgroup::subgroup(root, "plugins").unwrap();
    group::enable(root, &plugins).unwrap();
    std::fs::create_dir_all("/home/claude").unwrap();
    std::fs::create_dir_all("/mnt/share/__cchouse_transfer__").unwrap();
    fs::checked(unsafe {
        libc::mount(
            c"tmpfs".as_ptr(),
            c"/mnt/share/__cchouse_transfer__".as_ptr(),
            c"tmpfs".as_ptr(),
            0,
            std::ptr::null(),
        )
    })
    .unwrap();
    let masks = isolation::prepare(Path::new("/home/claude")).unwrap();
    let parent_mounts = std::fs::read("/proc/self/mountinfo").unwrap();
    let (identity, home) = Identity::plugin("hello-http").unwrap();
    let (again, _) = Identity::plugin("hello-http").unwrap();
    assert_eq!((identity.uid, identity.gid), (again.uid, again.gid));
    let group = Group::create(&plugins, "hello-http").unwrap();
    let id = boot_id().unwrap();
    let endpoint = Endpoint::create(&id, identity.uid, identity.gid).unwrap();
    let instance = Arc::new(Instance {
        id,
        started_generation: 1,
        group,
        endpoint,
        child: OnceLock::new(),
    });
    instance.group.limits(&wire::Resources::default()).unwrap();
    let executable = File::open(std::env::current_exe().unwrap()).unwrap();
    let args = [
        "--exact".into(),
        "linux::plugins::tests::hello_http_fixture_child".into(),
    ];
    let (child, startup) = launch::start(
        &instance.group,
        Program {
            id: "hello-http",
            executable: &executable,
            args: &args,
            home: &home,
            masks: &masks,
            socket: instance.endpoint.socket_path().to_str().unwrap(),
            identity: &identity,
        },
    )
    .unwrap();
    let child = instance.child.get_or_init(|| child);
    startup.confirm().await.unwrap();
    timeout(Duration::from_secs(3), async {
        loop {
            assert!(child.alive(), "hello-http fixture exited before readiness");
            let pids = instance.group.pids().unwrap();
            if pids
                .iter()
                .any(|pid| *pid != child.pid && unsafe { libc::getsid(*pid) } == *pid)
                && instance.endpoint.socket_path().exists()
            {
                break;
            }
            sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    let status = std::fs::read_to_string(format!("/proc/{}/status", child.pid)).unwrap();
    assert!(probe_status(&status, identity.uid, identity.gid));
    assert!(forward::healthy(&instance, "/healthz").await.unwrap());
    let supervisor = Supervisor::new(BOOT.into(), None);
    seeded(&supervisor, Status::Running);
    {
        let mut inner = supervisor.inner.lock().unwrap();
        inner.generation = 1;
        inner.ledger.get_mut("hello-http").unwrap().instance = Some(instance.clone());
    }
    supervisor.forward_ready(true);
    let (client, guest) = tokio::net::UnixStream::pair().unwrap();
    let handshake = Arc::new(Semaphore::new(1)).acquire_owned().await.unwrap();
    let ticket = json!({
        "v": 1, "plugin_id": "hello-http", "guestd_boot_id": BOOT,
        "sync_generation": 1, "instance_id": instance.id,
    });
    timeout(Duration::from_secs(2), async {
        use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
        let client = async {
            let mut stream = BufReader::new(client);
            stream
                .write_all(format!("{ticket}\n").as_bytes())
                .await
                .unwrap();
            let mut reply = String::new();
            stream.read_line(&mut reply).await.unwrap();
            assert_eq!(reply, "{\"ok\":true}\n");
            stream
                .write_all(b"GET /healthz HTTP/1.1\r\n\r\n")
                .await
                .unwrap();
            stream.shutdown().await.unwrap();
            let mut response = Vec::new();
            stream.read_to_end(&mut response).await.unwrap();
            assert_eq!(response, b"HTTP/1.1 204 No Content\r\n\r\n");
        };
        tokio::join!(forward::serve(&supervisor, guest, handshake), client);
    })
    .await
    .unwrap();
    assert_eq!(
        std::fs::read("/proc/self/mountinfo").unwrap(),
        parent_mounts
    );
    instance.stop(Duration::ZERO, PROBE_CLEANUP).await.unwrap();
    assert!(!instance.group.path.exists());
    assert!(!instance.endpoint.socket_path().parent().unwrap().exists());
    assert!(!child.alive());
}

#[test]
fn hello_http_fixture_child() {
    if std::env::var("CCH_PLUGIN_ID").as_deref() != Ok("hello-http") {
        return;
    }
    for path in [
        "/home/claude",
        "/mnt/share",
        "/mnt/share/__cchouse_transfer__",
        "/Users",
        "/Volumes",
    ] {
        assert_eq!(
            std::fs::read_dir(path).unwrap_err().raw_os_error(),
            Some(libc::EACCES)
        );
    }
    let mut inherited = std::fs::read_dir("/proc/self/fd")
        .unwrap()
        .flatten()
        .filter_map(|entry| {
            let target = std::fs::read_link(entry.path()).ok()?;
            (!target.ends_with("fd")).then_some(entry.file_name())
        })
        .collect::<Vec<_>>();
    inherited.sort();
    assert_eq!(inherited, ["0", "1", "2"]);
    assert!(
        std::process::Command::new("/usr/bin/setsid")
            .args(["-f", "/bin/sleep", "30"])
            .status()
            .unwrap()
            .success()
    );
    let listener =
        std::os::unix::net::UnixListener::bind(std::env::var_os("CCH_PLUGIN_SOCKET").unwrap())
            .unwrap();
    for _ in 0..2 {
        let (mut client, _) = listener.accept().unwrap();
        let mut request = [0; 512];
        let count = client.read(&mut request).unwrap();
        assert!(request[..count].starts_with(b"GET /healthz HTTP/1.1"));
        client
            .write_all(b"HTTP/1.1 204 No Content\r\n\r\n")
            .unwrap();
    }
    std::thread::sleep(Duration::from_secs(30));
}
