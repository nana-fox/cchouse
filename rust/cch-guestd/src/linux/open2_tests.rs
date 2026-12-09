//! Real-process tests for port 1025 sessions. They run on Linux CI as an unprivileged user
//! (and as root in containers), so the guest user is the current user.

use std::{
    fs,
    path::{Path, PathBuf},
    sync::Arc,
    time::Instant as StdInstant,
};

use serde_json::{Value, json};
use tokio::{
    io::{DuplexStream, ReadHalf, WriteHalf, duplex, split},
    sync::Semaphore,
    task::JoinHandle,
    time::{Instant, sleep, timeout},
};

use super::*;
use crate::linux::{
    cgroup::{
        Cgroups,
        tests::{delegated_scope, gone},
    },
    pty,
    state::tests::{BOOT, Scratch, open_fence},
};
use crate::protocol::{OPEN, OPEN2, REQUIRE_CGROUP_REAP, read_frame};

const RECV_TIMEOUT: Duration = Duration::from_secs(10);
const MARKER: &str = "executed";

pub(crate) struct Env {
    home: Scratch,
    share: Scratch,
    pub(crate) state: Arc<GuestState>,
    user: Arc<GuestUser>,
}

impl Env {
    pub(crate) fn new() -> Self {
        Self::with_cgroups(None)
    }

    fn with_cgroups(cgroups: Option<Cgroups>) -> Self {
        let home = Scratch::new("home");
        let share = Scratch::new("share");
        let state = GuestState::with(BOOT.into(), cgroups, share.0.clone(), false);
        let user = GuestUser::current(home.0.clone());
        Self {
            home,
            share,
            state: Arc::new(state),
            user: Arc::new(user),
        }
    }

    fn home(&self) -> &Path {
        &self.home.0
    }

    fn marker(&self) -> PathBuf {
        self.home.0.join(MARKER)
    }

    /// A command that leaves a marker only if it was actually executed.
    fn touch_marker(&self) -> Value {
        json!([
            "/bin/sh",
            "-c",
            format!("touch '{}'", self.marker().display())
        ])
    }

    fn spawns(&self) -> u64 {
        self.state.spawns.load(Ordering::Relaxed)
    }

    pub(crate) fn connect(&self) -> Host {
        let (client, server) = duplex(64 * 1024);
        let task = tokio::spawn(pty::serve(
            Arc::clone(&self.user),
            Arc::clone(&self.state),
            server,
        ));
        let (reader, writer) = split(client);
        Host {
            reader,
            writer,
            task,
        }
    }

    async fn open(&self, request: Value) -> Host {
        let mut host = self.connect();
        host.send(OPEN2, &serde_json::to_vec(&request).unwrap())
            .await;
        host
    }
}

/// A pipe-mode request running `cmd` in the guest home, with any fields overridden.
fn request(cmd: Value, extra: Value) -> Value {
    let mut request = json!({
        "cols": 0, "rows": 0, "cmd": cmd, "tty": false,
        "cwd": {"kind": "guest_home"}, "required_caps": ["open2", "pty_pipe"],
    });
    for (key, value) in extra.as_object().unwrap() {
        request[key] = value.clone();
    }
    request
}

fn sh(script: &str) -> Value {
    json!(["/bin/sh", "-c", script])
}

fn host_path(share: &str, parts: &[&str], generation: u64) -> Value {
    json!({"cwd": {
        "kind": "host_path", "share_name": share, "rel_components": parts,
        "expected_guestd_boot_id": BOOT, "expected_share_generation": generation,
    }})
}

#[tokio::test]
async fn same_path_refuses_unregistered_and_replaced_mounts_before_fork() {
    let env = Env::new();
    let path = env.share.0.join("repo");
    fs::create_dir(&path).unwrap();
    open_fence(&env.state, 1, &["repo"]).await;
    let mut cwd = host_path("repo", &[], 1);
    cwd["cwd"]["same_path"] = json!(true);
    for replaced in [false, true] {
        if replaced {
            env.state.register_bind_fixture("repo", &path).await;
            fs::rename(&path, env.share.0.join("old")).unwrap();
            std::os::unix::fs::symlink("old", &path).unwrap();
        }
        let host = env.open(request(env.touch_marker(), cwd.clone())).await;
        assert_eq!(code_of(&host.refusal().await), "cwd_unavailable");
        assert_eq!(env.spawns(), 0);
        assert!(!env.marker().exists());
    }
}

#[tokio::test]
async fn same_path_enters_the_registered_root_and_sets_pwd() {
    // /dev/shm is nosuid,nodev on Linux, so this fixture exercises the real
    // admission, no-follow walk, fchdir and child environment without CAP_SYS_ADMIN.
    let env = Env::new();
    let root = Path::new("/dev/shm").join(env.share.0.file_name().unwrap());
    let _cleanup = Scratch(root.clone());
    let mapped = root.join("Users/example/repo");
    let subdir = mapped.join("worktree");
    fs::create_dir_all(&subdir).unwrap();
    // Keep the committed inode and the mapped root identical in the fixture.
    let state = Arc::new(GuestState::with(
        BOOT.into(),
        None,
        mapped.parent().unwrap().into(),
        false,
    ));
    let env = Env { state, ..env };
    open_fence(&env.state, 1, &["repo"]).await;
    env.state.register_bind_fixture("repo", &mapped).await;
    let mut cwd = host_path("repo", &["worktree"], 1);
    cwd["cwd"]["same_path"] = json!(true);
    let mut host = env
        .open(request(sh("pwd -P; /usr/bin/printenv PWD"), cwd))
        .await;
    host.opened().await;
    let (result, code) = host.exit().await;
    assert_eq!(code, 0);
    assert_eq!(
        result.stdout,
        format!("{0}\n{0}\n", subdir.display()).as_bytes()
    );
    assert_eq!(env.spawns(), 1);
}

pub(crate) struct Host {
    reader: ReadHalf<DuplexStream>,
    writer: WriteHalf<DuplexStream>,
    task: JoinHandle<io::Result<()>>,
}

#[derive(Default, Debug)]
struct Transcript {
    stdout: Vec<u8>,
    stderr: Vec<u8>,
    credit: u64,
}

impl Host {
    async fn send(&mut self, kind: u8, payload: &[u8]) {
        write_frame(&mut self.writer, kind, payload).await.unwrap();
    }

    async fn recv(&mut self) -> Option<(u8, Vec<u8>)> {
        timeout(RECV_TIMEOUT, read_frame(&mut self.reader))
            .await
            .expect("guestd stopped responding")
            .unwrap()
            .map(|frame| (frame.kind, frame.payload))
    }

    async fn refusal(mut self) -> Value {
        let (kind, payload) = self.recv().await.expect("a refusal frame");
        assert_eq!(kind, ERROR);
        assert!(
            self.recv().await.is_none(),
            "a refusal must close the session"
        );
        self.task.await.unwrap().unwrap();
        serde_json::from_slice(&payload).unwrap()
    }

    async fn opened(&mut self) -> Value {
        let (kind, payload) = self.recv().await.expect("OPENED");
        assert_eq!(kind, OPENED, "{}", String::from_utf8_lossy(&payload));
        let opened: Value = serde_json::from_slice(&payload).unwrap();
        let (kind, payload) = self.recv().await.expect("initial WINDOW");
        assert_eq!(kind, WINDOW);
        assert_eq!(
            serde_json::from_slice::<Value>(&payload).unwrap(),
            json!({"bytes": INITIAL_WINDOW})
        );
        opened
    }

    /// Reads frames to the end and returns the output and the final frame.
    async fn finish(mut self) -> (Transcript, u8, Value) {
        let mut transcript = Transcript::default();
        loop {
            let (kind, payload) = self.recv().await.expect("a final frame");
            match kind {
                DATA => transcript.stdout.extend(payload),
                STDERR => transcript.stderr.extend(payload),
                WINDOW => transcript.credit += window_bytes(&payload),
                EXIT | ERROR => {
                    assert!(self.recv().await.is_none(), "frames after the final frame");
                    timeout(RECV_TIMEOUT, self.task)
                        .await
                        .unwrap()
                        .unwrap()
                        .unwrap();
                    return (transcript, kind, serde_json::from_slice(&payload).unwrap());
                }
                other => panic!("unexpected frame {other:#x}"),
            }
        }
    }

    async fn exit(self) -> (Transcript, i64) {
        let (transcript, kind, last) = self.finish().await;
        assert_eq!(kind, EXIT, "{last} {transcript:?}");
        (transcript, last["code"].as_i64().unwrap())
    }

    /// Reads stdout until a full line arrives, for scripts that report a pid first.
    async fn line(&mut self) -> String {
        let mut line = Vec::new();
        while !line.ends_with(b"\n") {
            let (kind, payload) = self.recv().await.expect("output");
            if kind == DATA {
                line.extend(payload);
            }
        }
        String::from_utf8(line).unwrap().trim().to_owned()
    }
}

fn window_bytes(payload: &[u8]) -> u64 {
    let value: Value = serde_json::from_slice(payload).unwrap();
    value["bytes"].as_u64().unwrap()
}

fn code_of(error: &Value) -> &str {
    error["code"].as_str().unwrap()
}

#[tokio::test]
async fn legacy_open_keeps_its_home_fallback_and_merged_output() {
    let env = Env::new();
    let mut host = env.connect();
    let open = json!({"cols": 80, "rows": 24, "cwd": "/nonexistent/dir",
        "cmd": ["/bin/sh", "-c", "pwd; echo err >&2; exit 3"]});
    host.send(OPEN, &serde_json::to_vec(&open).unwrap()).await;
    let mut output = Vec::new();
    let code = loop {
        let (kind, payload) = host.recv().await.expect("legacy frames");
        match kind {
            DATA => output.extend(payload),
            EXIT => break serde_json::from_slice::<Value>(&payload).unwrap()["code"].clone(),
            other => panic!("legacy session sent {other:#x}"),
        }
    };
    assert_eq!(code, 3);
    let output = String::from_utf8(output).unwrap();
    assert!(
        output.contains(&env.home().display().to_string()),
        "{output}"
    );
    assert!(output.contains("err\r\n"), "{output}");
}

#[tokio::test]
async fn legacy_first_frame_errors_have_no_code() {
    let env = Env::new();
    let mut host = env.connect();
    host.send(DATA, b"x").await;
    let error = host.refusal().await;
    assert_eq!(error, json!({"message": "invalid or missing PTY OPEN"}));
    assert_eq!(env.spawns(), 0);
}

#[tokio::test]
async fn malformed_open2_header_gets_a_structured_refusal_without_fork() {
    let env = Env::new();
    let mut host = env.connect();
    host.writer.write_u8(OPEN2).await.unwrap();
    host.writer.write_u32(u32::MAX).await.unwrap();
    assert_eq!(code_of(&host.refusal().await), "protocol_error");
    assert_eq!(env.spawns(), 0);
}

#[tokio::test]
async fn pipe_session_separates_stdout_and_stderr_after_opened() {
    let env = Env::new();
    let mut host = env
        .open(request(sh("printf out; printf err >&2; exit 7"), json!({})))
        .await;
    let opened = host.opened().await;
    assert_eq!(
        opened,
        json!({"caps": env.state.caps(), "cgroup_reap": false, "guestd_boot_id": BOOT})
    );
    let (transcript, code) = host.exit().await;
    assert_eq!(code, 7);
    assert_eq!(transcript.stdout, b"out");
    assert_eq!(transcript.stderr, b"err");
}

#[tokio::test]
async fn environment_is_allowlisted_with_fixed_variables_last() {
    let env = Env::new();
    let mut host = env
        .open(request(
            json!(["/usr/bin/env"]),
            json!({"env": {"LANG": "en_US.UTF-8", "COLORTERM": "truecolor"}, "stdin": "null"}),
        ))
        .await;
    host.opened().await;
    let (transcript, code) = host.exit().await;
    assert_eq!(code, 0);
    let output = String::from_utf8(transcript.stdout).unwrap();
    let vars: std::collections::BTreeMap<_, _> = output
        .lines()
        .filter_map(|line| line.split_once('='))
        .collect();
    assert_eq!(vars["LANG"], "en_US.UTF-8");
    assert_eq!(vars["COLORTERM"], "truecolor");
    assert_eq!(vars["TERM"], "dumb");
    assert_eq!(vars["PATH"], "/usr/local/bin:/usr/bin:/bin");
    assert_eq!(vars["HOME"], env.home().to_str().unwrap());
    assert_eq!(vars["BROWSER"], "/usr/local/bin/cch-open-url");
    let expected = [
        "BROWSER",
        "COLORTERM",
        "DISPLAY",
        "HOME",
        "LANG",
        "LOGNAME",
        "PATH",
        "SHELL",
        "TERM",
        "USER",
        "XAUTHORITY",
    ];
    assert_eq!(vars.keys().copied().collect::<Vec<_>>(), expected);

    let mut host = env
        .open(request(json!(["/usr/bin/env"]), json!({"stdin": "null"})))
        .await;
    host.opened().await;
    let (transcript, _) = host.exit().await;
    assert!(
        String::from_utf8(transcript.stdout)
            .unwrap()
            .contains("LANG=C.UTF-8\n")
    );
}

#[tokio::test]
async fn refusals_happen_before_fork_with_structured_codes() {
    let env = Env::new();
    fs::create_dir(env.share.0.join("repo")).unwrap();
    let secret = "fixture-untrusted-env-value";
    let touch = env.touch_marker();
    let cases = [
        (
            request(
                touch.clone(),
                json!({"required_caps": ["open2", "time_travel"]}),
            ),
            "unsupported",
        ),
        (
            request(
                touch.clone(),
                json!({"required_caps": [REQUIRE_CGROUP_REAP]}),
            ),
            "unsupported",
        ),
        (request(json!([]), json!({})), "protocol_error"),
        (
            request(touch.clone(), json!({"env": {"ANTHROPIC_API_KEY": secret}})),
            "protocol_error",
        ),
        (
            request(touch.clone(), json!({"follow_symlinks": true})),
            "protocol_error",
        ),
        (
            request(
                touch.clone(),
                json!({"tty": true, "stdin": "pipe", "cols": 80, "rows": 24}),
            ),
            "protocol_error",
        ),
        // The fence starts closed: no host_path session before a commit.
        (
            request(touch.clone(), host_path("repo", &[], 0)),
            "cwd_unavailable",
        ),
        (
            request(touch.clone(), host_path("__cchouse_transfer__", &[], 0)),
            "cwd_unavailable",
        ),
        (
            request(touch.clone(), host_path("repo", &[".."], 0)),
            "protocol_error",
        ),
    ];
    for (request, code) in cases {
        let error = env.open(request.clone()).await.refusal().await;
        assert_eq!(code_of(&error), code, "{request}");
        assert!(!error.to_string().contains(secret));
    }
    assert_eq!(env.spawns(), 0);
    assert!(!env.marker().exists());
}

#[tokio::test]
async fn host_path_admission_follows_the_committed_generation() {
    let env = Env::new();
    fs::create_dir_all(env.share.0.join("repo/sub")).unwrap();
    open_fence(&env.state, 4, &["repo"]).await;
    fs::create_dir(env.share.0.join("other")).unwrap();
    let touch = env.touch_marker();
    let mut wrong_boot = host_path("repo", &[], 4);
    wrong_boot["cwd"]["expected_guestd_boot_id"] = json!("ffffffffffffffffffffffffffffffff");
    for request in [
        request(touch.clone(), host_path("repo", &[], 3)),
        request(touch.clone(), host_path("repo", &[], 5)),
        request(touch.clone(), host_path("other", &[], 4)),
        request(touch.clone(), wrong_boot),
    ] {
        let error = env.open(request.clone()).await.refusal().await;
        assert_eq!(code_of(&error), "cwd_unavailable", "{request}");
    }
    assert_eq!(env.spawns(), 0);

    let mut host = env
        .open(request(json!(["/bin/pwd"]), host_path("repo", &["sub"], 4)))
        .await;
    host.opened().await;
    let (transcript, code) = host.exit().await;
    assert_eq!(code, 0);
    let expected = format!("{}\n", env.share.0.join("repo/sub").display());
    assert_eq!(String::from_utf8(transcript.stdout).unwrap(), expected);

    // Beginning the next transaction closes the old generation at once.
    env.state.fence_begin(BOOT, "next".into(), 5).await.unwrap();
    let error = env
        .open(request(touch, host_path("repo", &["sub"], 4)))
        .await
        .refusal()
        .await;
    assert_eq!(code_of(&error), "cwd_unavailable");
    assert!(!env.marker().exists());
}

#[tokio::test]
async fn symlinks_inside_a_share_are_refused_before_exec() {
    let env = Env::new();
    let outside = Scratch::new("outside");
    fs::create_dir_all(env.share.0.join("repo/real/deeper")).unwrap();
    fs::create_dir_all(outside.0.join("deeper")).unwrap();
    std::os::unix::fs::symlink(&outside.0, env.share.0.join("repo/swapped")).unwrap();
    std::os::unix::fs::symlink(&outside.0, env.share.0.join("linked")).unwrap();
    open_fence(&env.state, 1, &["repo"]).await;
    let touch = env.touch_marker();
    for parts in [
        &["swapped"][..],
        &["swapped", "deeper"],
        &["missing"],
        &["real", "nope"],
    ] {
        let error = env
            .open(request(touch.clone(), host_path("repo", parts, 1)))
            .await
            .refusal()
            .await;
        assert_eq!(code_of(&error), "cwd_unavailable", "{parts:?}");
    }
    // These forked, then failed in the child before exec.
    assert_eq!(env.spawns(), 4);
    assert!(!env.marker().exists());

    // Replace a real directory with a symlink after the commit, at the same generation.
    fs::rename(
        env.share.0.join("repo/real"),
        env.share.0.join("repo/moved"),
    )
    .unwrap();
    std::os::unix::fs::symlink(&outside.0, env.share.0.join("repo/real")).unwrap();
    let error = env
        .open(request(
            touch.clone(),
            host_path("repo", &["real", "deeper"], 1),
        ))
        .await
        .refusal()
        .await;
    assert_eq!(code_of(&error), "cwd_unavailable");
    assert!(!env.marker().exists());
    assert!(!outside.0.join(MARKER).exists());
}

#[tokio::test]
async fn committed_share_root_may_reappear_within_the_retry_bound() {
    let env = Env::new();
    let root = env.share.0.join("late");
    fs::create_dir(&root).unwrap();
    open_fence(&env.state, 2, &["late"]).await;
    let staging = Scratch::new("share-reappears");
    let parked = staging.0.join("late");
    fs::rename(&root, &parked).unwrap();
    let maker = tokio::spawn(async move {
        sleep(Duration::from_millis(300)).await;
        fs::rename(parked, root).unwrap();
    });
    let mut host = env
        .open(request(json!(["/bin/true"]), host_path("late", &[], 2)))
        .await;
    host.opened().await;
    assert_eq!(host.exit().await.1, 0);
    maker.await.unwrap();

    fs::remove_dir(env.share.0.join("late")).unwrap();
    let started = Instant::now();
    let error = env
        .open(request(json!(["/bin/true"]), host_path("late", &[], 2)))
        .await
        .refusal()
        .await;
    assert_eq!(code_of(&error), "cwd_unavailable");
    assert!(started.elapsed() < SHARE_RETRY + Duration::from_secs(1));
}

#[tokio::test]
async fn committed_share_rejects_replacement_before_fork_without_a_host_inode() {
    let env = Env::new();
    let root = env.share.0.join("repo");
    fs::create_dir(&root).unwrap();
    open_fence(&env.state, 1, &["repo"]).await;
    fs::rename(&root, env.share.0.join("old")).unwrap();
    fs::create_dir(&root).unwrap();
    let error = env
        .open(request(env.touch_marker(), host_path("repo", &[], 1)))
        .await
        .refusal()
        .await;
    assert_eq!(code_of(&error), "cwd_unavailable");
    assert_eq!(env.spawns(), 0);
    assert!(!env.marker().exists());
}

#[tokio::test]
async fn guest_paths_are_strict_and_never_fall_back_home() {
    let env = Env::new();
    let dir = Scratch::new("guest-path");
    let error = env
        .open(request(
            env.touch_marker(),
            json!({"cwd": {"kind": "guest_path", "path": "/nonexistent/cch"}}),
        ))
        .await
        .refusal()
        .await;
    assert_eq!(code_of(&error), "cwd_unavailable");
    assert!(!env.marker().exists());

    let transfer = dir.0.join(crate::protocol::RESERVED_SHARE);
    fs::create_dir(&transfer).unwrap();
    let alias = dir.0.join("alias");
    std::os::unix::fs::symlink(&transfer, &alias).unwrap();
    let error = env
        .open(request(
            env.touch_marker(),
            json!({"cwd": {"kind": "guest_path", "path": alias}}),
        ))
        .await
        .refusal()
        .await;
    assert_eq!(code_of(&error), "cwd_unavailable");
    assert!(!env.marker().exists());

    let ordinary = dir.0.join("ordinary");
    let nested = ordinary.join("nested");
    fs::create_dir_all(&nested).unwrap();
    let escape = dir.0.join("escape");
    std::os::unix::fs::symlink(&ordinary, &escape).unwrap();
    for path in [escape.clone(), escape.join("nested")] {
        let error = env
            .open(request(
                env.touch_marker(),
                json!({"cwd": {"kind": "guest_path", "path": path}}),
            ))
            .await
            .refusal()
            .await;
        assert_eq!(code_of(&error), "cwd_unavailable");
        assert!(!env.marker().exists());
    }

    for (cwd, expected) in [
        (json!({"kind": "guest_path", "path": nested}), nested),
        (json!({"kind": "guest_path", "path": dir.0}), dir.0.clone()),
        (json!({"kind": "guest_home"}), env.home().to_path_buf()),
    ] {
        let mut host = env
            .open(request(json!(["/bin/pwd"]), json!({"cwd": cwd})))
            .await;
        host.opened().await;
        let (transcript, _) = host.exit().await;
        assert_eq!(
            String::from_utf8(transcript.stdout).unwrap(),
            format!("{}\n", expected.display())
        );
    }

    // A missing program is a spawn failure, not a directory failure.
    let error = env
        .open(request(json!(["/nonexistent/program"]), json!({})))
        .await
        .refusal()
        .await;
    assert_eq!(code_of(&error), "spawn_failed");
}

/// Sends `total` bytes as fast as the guest's credit allows, then STDIN_EOF.
async fn send_with_credit(
    writer: &mut WriteHalf<DuplexStream>,
    credit: &Semaphore,
    total: usize,
    chunk: usize,
) {
    let block = vec![b'x'; chunk];
    let mut sent = 0;
    while sent < total {
        let size = chunk.min(total - sent);
        credit.acquire_many(size as u32).await.unwrap().forget();
        write_frame(writer, DATA, &block[..size]).await.unwrap();
        sent += size;
    }
    write_frame(writer, STDIN_EOF, &[]).await.unwrap();
}

#[tokio::test]
async fn hundred_mebibytes_stream_through_the_credit_window() {
    const TOTAL: usize = 100 * 1024 * 1024;
    let env = Env::new();
    let mut host = env
        .open(request(json!(["/usr/bin/wc", "-c"]), json!({})))
        .await;
    host.opened().await;
    let credit = Arc::new(Semaphore::new(INITIAL_WINDOW as usize));
    let Host {
        mut reader,
        mut writer,
        task,
    } = host;
    let sender = {
        let credit = Arc::clone(&credit);
        tokio::spawn(async move {
            send_with_credit(&mut writer, &credit, TOTAL, 64 * 1024).await;
            writer
        })
    };
    let mut returned = 0u64;
    let mut stdout = Vec::new();
    let code = loop {
        let frame = timeout(RECV_TIMEOUT, read_frame(&mut reader))
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        match frame.kind {
            WINDOW => {
                let bytes = window_bytes(&frame.payload);
                returned += bytes;
                credit.add_permits(bytes as usize);
            }
            DATA => stdout.extend(frame.payload),
            EXIT => break serde_json::from_slice::<Value>(&frame.payload).unwrap()["code"].clone(),
            other => panic!("unexpected frame {other:#x}"),
        }
    };
    assert_eq!(code, 0);
    assert_eq!(String::from_utf8(stdout).unwrap().trim(), TOTAL.to_string());
    // Every consumed byte is returned at most once.
    assert!(returned <= TOTAL as u64, "{returned}");
    assert!(
        returned + u64::from(INITIAL_WINDOW) >= TOTAL as u64,
        "{returned}"
    );
    drop(sender.await.unwrap());
    task.await.unwrap().unwrap();
}

/// Fills the window while the child reads nothing, then interrupts it.
async fn interrupt_backlogged(env: &Env, request: Value) {
    let mut host = env.open(request).await;
    host.opened().await;
    let chunk = vec![b'y'; 64 * 1024];
    for _ in 0..(INITIAL_WINDOW as usize / chunk.len()) {
        host.send(DATA, &chunk).await;
    }
    let sent = StdInstant::now();
    host.send(SIGNAL, br#"{"sig":"INT"}"#).await;
    let (_, code) = host.exit().await;
    assert_eq!(code, 130);
    assert!(
        sent.elapsed() < Duration::from_secs(1),
        "{:?}",
        sent.elapsed()
    );
}

#[tokio::test]
async fn signal_overtakes_backlogged_input_in_pipe_mode() {
    let env = Env::new();
    interrupt_backlogged(&env, request(json!(["/bin/sleep", "30"]), json!({}))).await;
}

#[tokio::test]
async fn signal_reaches_the_terminal_foreground_group_in_pty_mode() {
    let env = Env::new();
    let tty = json!({"tty": true, "cols": 80, "rows": 24});
    interrupt_backlogged(&env, request(json!(["/bin/sleep", "30"]), tty)).await;
}

#[tokio::test]
async fn closed_child_stdin_discards_input_but_returns_its_credit() {
    const TOTAL: usize = 1024 * 1024;
    let env = Env::new();
    let script = "exec 0<&-; sleep 1; echo done";
    let mut host = env.open(request(sh(script), json!({}))).await;
    host.opened().await;
    let credit = Semaphore::new(INITIAL_WINDOW as usize);
    let Host {
        mut reader,
        mut writer,
        task,
    } = host;
    let mut stdout = Vec::new();
    let mut returned = 0u64;
    let send = send_with_credit(&mut writer, &credit, TOTAL, 32 * 1024);
    tokio::pin!(send);
    let mut sending = true;
    let code = loop {
        tokio::select! {
            () = &mut send, if sending => sending = false,
            frame = read_frame(&mut reader) => {
                let frame = frame.unwrap().unwrap();
                match frame.kind {
                    WINDOW => {
                        let bytes = window_bytes(&frame.payload);
                        returned += bytes;
                        credit.add_permits(bytes as usize);
                    }
                    DATA => stdout.extend(frame.payload),
                    EXIT => break serde_json::from_slice::<Value>(&frame.payload).unwrap()["code"].clone(),
                    other => panic!("unexpected frame {other:#x}"),
                }
            }
        }
    };
    assert!(!sending, "input stalled without credit");
    assert_eq!(code, 0);
    assert_eq!(stdout, b"done\n");
    assert!(returned >= (TOTAL - INITIAL_WINDOW as usize) as u64);
    assert!(returned <= TOTAL as u64);
    task.await.unwrap().unwrap();
}

#[tokio::test]
async fn background_jobs_in_the_session_group_are_reaped_on_exit() {
    let env = Env::new();
    let mut host = env
        .open(request(sh("sleep 30 >/dev/null 2>&1 & echo $!"), json!({})))
        .await;
    host.opened().await;
    let pid: i32 = host.line().await.parse().unwrap();
    assert_eq!(host.exit().await.1, 0);
    assert!(gone(pid));
}

#[tokio::test]
async fn a_descendant_holding_output_makes_it_incomplete_not_a_clean_exit() {
    let env = Env::new();
    let mut host = env.open(request(sh("sleep 30 & echo $!"), json!({}))).await;
    host.opened().await;
    let pid: i32 = host.line().await.parse().unwrap();
    let started = StdInstant::now();
    let (_, kind, last) = host.finish().await;
    assert_eq!(kind, ERROR);
    assert_eq!(code_of(&last), "output_incomplete");
    assert_eq!(last["exit_code"], 0);
    assert!(started.elapsed() < FINAL_OUTPUT_TIMEOUT + Duration::from_secs(2));
    assert!(gone(pid));
}

#[tokio::test]
async fn host_disconnect_reaps_the_session() {
    let env = Env::new();
    let mut host = env
        .open(request(sh("echo $$; exec sleep 30"), json!({})))
        .await;
    host.opened().await;
    let pid: i32 = host.line().await.parse().unwrap();
    let Host {
        reader,
        writer,
        task,
    } = host;
    drop((reader, writer));
    timeout(RECV_TIMEOUT, task).await.unwrap().unwrap().unwrap();
    assert!(gone(pid));
}

#[tokio::test]
async fn stalled_output_writer_reaps_the_session() {
    let env = Env::new();
    let mut host = env
        .open(request(sh("echo $$; sleep 0.1; exec yes"), json!({})))
        .await;
    host.opened().await;
    let pid: i32 = host.line().await.parse().unwrap();
    let Host {
        reader,
        writer,
        task,
    } = host;
    // Keep both halves connected, but leave the bounded transport unread.
    timeout(WRITE_STALL_TIMEOUT + REAP_TIMEOUT, task)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    assert!(gone(pid));
    drop((reader, writer));
}

#[tokio::test]
async fn malformed_or_out_of_state_frames_end_the_session_as_protocol_errors() {
    let env = Env::new();
    let pipe = json!({});
    let null = json!({"stdin": "null"});
    let tty = json!({"tty": true, "cols": 80, "rows": 24});
    let over = vec![0u8; INITIAL_WINDOW as usize + 1];
    let cases = [
        (&pipe, vec![(DATA, vec![])]),
        (&pipe, vec![(DATA, over.clone())]),
        (&tty, vec![(DATA, over)]),
        (&pipe, vec![(STDIN_EOF, vec![]), (DATA, b"late".to_vec())]),
        (&pipe, vec![(STDIN_EOF, vec![]), (STDIN_EOF, vec![])]),
        (&pipe, vec![(STDIN_EOF, b"x".to_vec())]),
        (&null, vec![(DATA, b"x".to_vec())]),
        (&tty, vec![(STDIN_EOF, vec![])]),
        (&pipe, vec![(RESIZE, br#"{"cols":10,"rows":10}"#.to_vec())]),
        (&tty, vec![(RESIZE, br#"{"cols":0,"rows":10}"#.to_vec())]),
        (&pipe, vec![(SIGNAL, br#"{"sig":"KILL"}"#.to_vec())]),
        (&pipe, vec![(OPEN, b"{}".to_vec())]),
        (&pipe, vec![(OPEN2, b"{}".to_vec())]),
        (&pipe, vec![(0x7f, vec![])]),
    ];
    for (mode, frames) in cases {
        let mut host = env
            .open(request(sh("echo $$; exec sleep 30"), mode.clone()))
            .await;
        host.opened().await;
        let pid: i32 = host.line().await.parse().unwrap();
        for (kind, payload) in &frames {
            if payload.len() > INITIAL_WINDOW as usize {
                host.writer.write_u8(*kind).await.unwrap();
                host.writer.write_u32(payload.len() as u32).await.unwrap();
            } else {
                host.send(*kind, payload).await;
            }
        }
        let (_, kind, last) = host.finish().await;
        assert_eq!(kind, ERROR, "{mode} {frames:?}");
        assert_eq!(code_of(&last), "protocol_error", "{mode} {frames:?}");
        assert!(gone(pid), "{mode} {frames:?}");
    }
}

#[tokio::test]
async fn pty_sessions_resize_and_report_terminal_type() {
    let env = Env::new();
    let script = "sleep 0.3; stty size; echo $TERM";
    let mut host = env
        .open(request(
            sh(script),
            json!({"tty": true, "cols": 80, "rows": 24}),
        ))
        .await;
    host.opened().await;
    host.send(RESIZE, br#"{"cols":100,"rows":40}"#).await;
    let (transcript, code) = host.exit().await;
    assert_eq!(code, 0);
    assert_eq!(
        String::from_utf8(transcript.stdout).unwrap(),
        "40 100\r\nxterm-256color\r\n"
    );
}

#[tokio::test]
async fn delegated_cgroup_reaps_descendants_that_left_the_process_group() {
    let Some(cgroups) = delegated_scope() else {
        return;
    };
    let env = Env::with_cgroups(Some(cgroups));
    let script = "setsid sleep 30 </dev/null >/dev/null 2>&1 & echo $!";
    let mut host = env
        .open(request(
            sh(script),
            json!({"required_caps": [REQUIRE_CGROUP_REAP]}),
        ))
        .await;
    let opened = host.opened().await;
    assert_eq!(opened["cgroup_reap"], true);
    assert!(
        opened["caps"]
            .as_array()
            .unwrap()
            .contains(&json!(REQUIRE_CGROUP_REAP))
    );
    let pid: i32 = host.line().await.parse().unwrap();
    assert_eq!(host.exit().await.1, 0);
    assert!(gone(pid));
}
