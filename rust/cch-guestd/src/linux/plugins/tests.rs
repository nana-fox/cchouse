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
        web: None,
        management: None,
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
async fn reenable_with_the_same_spec_retries_a_stop_timeout() {
    let plugins = Arc::new(Supervisor::new(BOOT.into(), None));
    seeded(&plugins, Status::Failed(STOP_TIMEOUT));
    plugins.availability.send_modify(|state| {
        state.sweep = SweepState::Clean;
        state.platform = Some(Arc::new(Platform {
            plugins: PathBuf::new(),
            mount: 0,
            masks: Vec::new(),
        }));
    });
    let mut events = plugins.subscribe();
    // Simulate the previous cleanup having already retired the kernel
    // resources, but timing out before the supervisor could publish the stop.
    let reply = reconcile(&plugins, sync(2, vec![spec()], vec![])).await;
    assert_eq!(events.try_recv().unwrap()["state"], "stopped");
    assert_eq!(events.try_recv().unwrap()["state"], "starting");
    assert_eq!(
        reply["results"],
        json!([{"id":"hello-http","state":"starting"}])
    );
    let mut inner = plugins.inner.lock().unwrap();
    inner
        .ledger
        .get_mut("hello-http")
        .unwrap()
        .worker
        .take()
        .unwrap()
        .abort();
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
    std::fs::create_dir_all("/mnt/cchapps").unwrap();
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
    std::fs::create_dir_all("/run/user/1000/cch-desktop").unwrap();
    let _bus = std::os::unix::net::UnixListener::bind("/run/user/1000/bus").unwrap();
    let _ime =
        std::os::unix::net::UnixListener::bind("/run/user/1000/cch-desktop/ime.sock").unwrap();
    let parent_mounts = std::fs::read("/proc/self/mountinfo").unwrap();
    let (identity, home) = Identity::plugin("hello-http").unwrap();
    let (again, _) = Identity::plugin("hello-http").unwrap();
    assert_eq!((identity.uid, identity.gid), (again.uid, again.gid));
    let group = Group::create(&plugins, "hello-http").unwrap();
    let id = boot_id().unwrap();
    let mask_source = isolation::probe_source(&id);
    let endpoint = Endpoint::create(&id, identity.uid, identity.gid).unwrap();
    let (management, child_fd) = manage::Channel::open(&["--cch-manage-v1".into()]);
    assert!(child_fd.is_some());
    let instance = Arc::new(Instance {
        id,
        started_generation: 1,
        group,
        endpoint,
        child: OnceLock::new(),
        web: None,
        management,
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
            management: child_fd,
            id: "hello-http",
            executable: &executable,
            args: &args,
            home: &home,
            masks: &masks,
            mask_source: &mask_source,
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
    // Model a legitimate bind anchor update at a path the child masked.
    fs::checked(unsafe {
        libc::mount(
            c"tmpfs".as_ptr(),
            c"/Users".as_ptr(),
            c"tmpfs".as_ptr(),
            0,
            std::ptr::null(),
        )
    })
    .unwrap();
    assert_ne!(
        std::fs::read("/proc/self/mountinfo").unwrap(),
        parent_mounts
    );
    isolation::verify_probe_namespace(child.pid, &mask_source).unwrap();
    assert!(forward::healthy(&instance, "/healthz").await.unwrap());
    let supervisor = Arc::new(Supervisor::new(BOOT.into(), None));
    seeded(&supervisor, Status::Running);
    {
        let mut inner = supervisor.inner.lock().unwrap();
        inner.generation = 1;
        inner.ledger.get_mut("hello-http").unwrap().instance = Some(instance.clone());
    }
    let read = |id: &str| {
        let request = json!({"id":"1","op":"plugin_manage","plugin_id":"hello-http",
            "instance_id":id,"action":"recheck","body":{}});
        supervisor
            .clone()
            .manage(Manage::parse(request.to_string().as_bytes(), &request).unwrap())
    };
    supervisor.forward_ready(true);
    assert_eq!(read(&"f".repeat(32)).await["code"], "unavailable");
    supervisor.forward_ready(false);
    assert_eq!(read(&instance.id).await["code"], "unavailable");
    supervisor.forward_ready(true);
    // Only the correct, running instance reaches the post-exec child.
    assert_eq!(read(&instance.id).await["code"], "storage");
    let (client, guest) = tokio::net::UnixStream::pair().unwrap();
    let permits = Arc::new(Semaphore::new(1));
    let handshake = permits.clone().acquire_owned().await.unwrap();
    // Block the outgoing handshake ACK until the client drains this byte
    // stream. The permit must still be held after the upstream is connected.
    let mut blocked = 0;
    let filler = [0; 16384];
    guest.writable().await.unwrap();
    loop {
        match guest.try_write(&filler) {
            Ok(count) => blocked += count,
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => break,
            Err(error) => panic!("could not fill test socket: {error}"),
        }
    }
    assert!(blocked > 0);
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
            while !instance.endpoint.forwarding_established() {
                sleep(Duration::from_millis(10)).await;
            }
            assert_eq!(permits.available_permits(), 0);
            stream.read_exact(&mut vec![0; blocked]).await.unwrap();
            let mut reply = String::new();
            stream.read_line(&mut reply).await.unwrap();
            assert_eq!(reply, "{\"ok\":true}\n");
            assert_eq!(permits.available_permits(), 1);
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
    let pending = tokio::spawn(read(&instance.id));
    timeout(Duration::from_secs(2), async {
        while !identity.home.join("received").exists() {
            sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    instance.stop(Duration::ZERO, PROBE_CLEANUP).await.unwrap();
    assert_eq!(pending.await.unwrap()["code"], "unavailable");
    isolation::verify_no_probe_mounts(&mask_source).unwrap();
    assert!(!instance.group.path.exists());
    assert!(!instance.endpoint.socket_path().parent().unwrap().exists());
    assert!(!child.alive());

    let leaf = Group::create(&plugins, "hello-http-sigpipe").unwrap();
    leaf.limits(&wire::Resources::default()).unwrap();
    let (pipe_child, pipe_startup) = launch::start(
        &leaf,
        Program {
            management: None,
            // argv[0] selects the applet when the test image uses BusyBox.
            id: "sh",
            executable: &File::open("/bin/sh").unwrap(),
            // Only the transient directory used by the glob may appear beyond stdio.
            args: &[
                "-c".into(),
                r#"for fd in /proc/self/fd/*; do case "$fd" in */0|*/1|*/2) ;; *) [ ! -L "$fd" ] || exit 41 ;; esac; done; kill -PIPE "$$"; exit 42"#.into(),
            ],
            home: &home,
            socket: "/unused",
            identity: &identity,
            masks: &masks,
            mask_source: c"tmpfs",
        },
    )
    .unwrap();
    pipe_startup.confirm().await.unwrap();
    timeout(Duration::from_secs(2), pipe_child.exited())
        .await
        .unwrap();
    let mut info: libc::siginfo_t = unsafe { std::mem::zeroed() };
    fs::checked(unsafe {
        libc::waitid(
            libc::P_PID,
            pipe_child.pid as libc::id_t,
            &mut info,
            libc::WEXITED | libc::WNOWAIT,
        )
    })
    .unwrap();
    assert_eq!(info.si_code, libc::CLD_KILLED, "shell status {}", unsafe { info.si_status() });
    assert_eq!(unsafe { info.si_status() }, libc::SIGPIPE);
    pipe_child.reap().unwrap();
    leaf.remove().unwrap();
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
        "/mnt/cchapps",
        "/mnt/cchappmeta",
        "/var/lib/cch-desktop",
        "/run/user/1000",
        "/run/user/1000/bus",
        "/run/user/1000/cch-desktop/ime.sock",
        "/Users",
        "/Volumes",
    ] {
        assert_eq!(
            std::fs::read_dir(path).unwrap_err().raw_os_error(),
            Some(libc::EACCES)
        );
    }
    let root_parent = unsafe { libc::getppid() };
    let error = std::fs::read(format!("/proc/{root_parent}/cmdline")).unwrap_err();
    assert!(matches!(error.raw_os_error(), Some(libc::ENOENT | libc::EACCES)));
    assert!(!std::fs::read_dir("/proc").unwrap().flatten()
        .any(|entry| entry.file_name() == root_parent.to_string().as_str()));
    let mut inherited = std::fs::read_dir("/proc/self/fd")
        .unwrap()
        .flatten()
        .filter_map(|entry| {
            let target = std::fs::read_link(entry.path()).ok()?;
            (!target.ends_with("fd")).then_some(entry.file_name())
        })
        .collect::<Vec<_>>();
    inherited.sort();
    assert_eq!(inherited, ["0", "1", "2", "3"]);
    use std::os::fd::FromRawFd;
    let stream = unsafe { std::os::unix::net::UnixStream::from_raw_fd(3) };
    assert_eq!(
        unsafe { libc::fcntl(3, libc::F_SETFD, libc::FD_CLOEXEC) },
        0
    );
    let mut cred: libc::ucred = unsafe { std::mem::zeroed() };
    let mut size = std::mem::size_of_val(&cred) as libc::socklen_t;
    assert_eq!(
        unsafe {
            libc::getsockopt(
                3,
                libc::SOL_SOCKET,
                libc::SO_PEERCRED,
                std::ptr::addr_of_mut!(cred).cast(),
                &mut size,
            )
        },
        0
    );
    assert_eq!(cred.uid, 0);
    std::thread::spawn(move || {
        use std::io::{BufRead, BufReader};
        let mut peer = BufReader::new(stream);
        for seq in 1..=2 {
            let mut request = String::new();
            peer.read_line(&mut request).unwrap();
            assert_eq!(
                serde_json::from_str::<Value>(&request).unwrap(),
                json!({"seq":seq,"action":"recheck","body":{}})
            );
            if seq == 2 {
                std::fs::write("received", b"").unwrap();
                std::thread::sleep(Duration::from_secs(30));
            }
            writeln!(
                peer.get_mut(),
                "{}",
                json!({"seq":seq,"ok":false,"code":"storage"})
            )
            .unwrap();
        }
    });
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

#[test]
fn web_open_accepts_only_an_instance_reference() {
    let valid =
        json!({"op":"plugin_web_open","id":"1","plugin_id":"magpie","instance_id":"a".repeat(32)});
    let raw = valid.to_string();
    assert!(WebOpen::parse(raw.as_bytes()).is_some());
    for frame in [
        raw.replace("magpie", "hello-http"),
        raw.replace("\"1\"", "\"01\""),
        raw.replace("\"id\":", "\"id\":\"2\",\"id\":"),
        raw.replace(&"a".repeat(32), "bad"),
        raw.replace('{', "{\"url\":\"private\","),
        format!("{}{}", " ".repeat(1024), raw),
    ] {
        assert!(WebOpen::parse(frame.as_bytes()).is_none());
    }
}
