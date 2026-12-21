#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, Instant};

    #[test]
    fn cgroup_checks_require_exact_path_components() {
        let parent = slice(1000);
        let unit = parent.join("cch-desktop-test.service");
        assert!(under(&parent.join("cch-desktop-test.service/code"), &unit));
        assert!(!under(
            &parent.join("cch-desktop-test.service-elsewhere"),
            &unit
        ));
        assert!(!under(
            &parent.join("cch-desktop-test.service/../other.service"),
            &unit
        ));
        assert_eq!(
            unified("0::/init.scope\n").unwrap(),
            Path::new("/init.scope")
        );
        assert!(unified("0::/init.scope\n0::/\n").is_err());
    }

    #[test]
    fn proc_stat_distinguishes_exited_and_kernel_tasks() {
        assert!(
            kernel_thread("18 (kworker+ weird)) I 2 0 0 0 -1 2097152").is_ok_and(|value| value)
        );
        // A zombie leader may head live threads: only kernel threads lack exe.
        assert!(kernel_thread("18 (done) Z 2 0 0 0 -1 0").is_ok_and(|value| !value));
        assert!(kernel_thread("18 (worker) S 2 0 0 0 -1 0").is_ok_and(|value| !value));
        assert!(kernel_thread("18 (truncated) S").is_err());
    }

    #[test]
    fn scan_preserves_the_identity_of_a_deleted_executable() {
        if unsafe { libc::geteuid() } != 0 {
            return;
        }
        let scratch = crate::linux::state::tests::Scratch::new("desktop-deleted-exe");
        let path = scratch.0.join("program");
        fs::copy("/bin/sleep", &path).unwrap();
        let identities = BTreeSet::from([Identity::from(path.metadata().unwrap())]);
        let mut child = spawn(&path);
        fs::remove_file(path).unwrap();
        let result = scan(&identities, &mut Budget::new());
        let pid = i32::try_from(child.id()).unwrap();
        let _ = child.kill();
        child.wait().unwrap();
        let matches = result.unwrap();
        assert!(matches.iter().any(|process| process.pid == pid));
    }

    fn root() -> bool {
        (unsafe { libc::geteuid() }) == 0
    }

    fn state(pid: i32) -> Option<String> {
        let stat = fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
        Some(
            stat.rsplit_once(") ")?
                .1
                .split_ascii_whitespace()
                .next()?
                .to_owned(),
        )
    }

    /// Kill without reaping, so the PID stays a zombie whose handle reports exit.
    fn zombify(pid: i32) {
        unsafe { libc::kill(pid, libc::SIGKILL) };
        let until = Instant::now() + Duration::from_secs(5);
        while state(pid).as_deref() != Some("Z") {
            assert!(Instant::now() < until, "child did not exit");
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    fn with_faults<R>(
        injector: Injector,
        alive: impl IntoIterator<Item = (i32, Vec<bool>)>,
        run: impl FnOnce() -> R,
    ) -> R {
        INJECT.with(|slot| *slot.borrow_mut() = Some(injector));
        ALIVE.with(|slot| {
            *slot.borrow_mut() = alive
                .into_iter()
                .map(|(pid, values)| (pid, values.into()))
                .collect();
        });
        let result = run();
        INJECT.with(|slot| *slot.borrow_mut() = None);
        ALIVE.with(|slot| slot.borrow_mut().clear());
        result
    }

    /// The process exits right at `stage`; its handle has not reported that yet.
    fn exit_at(stage: Stage, pid: i32) -> Injector {
        let mut fired = false;
        Box::new(move |at, target| {
            if fired || at != stage || target != pid {
                return None;
            }
            fired = true;
            zombify(pid);
            Some(io::ErrorKind::NotFound.into())
        })
    }

    fn always(stage: Stage, pid: i32, kind: io::ErrorKind) -> Injector {
        Box::new(move |at, target| (at == stage && target == pid).then(|| kind.into()))
    }

    struct Program {
        _scratch: crate::linux::state::tests::Scratch,
        path: PathBuf,
        identities: BTreeSet<Identity>,
    }

    fn program(name: &str) -> Program {
        let scratch = crate::linux::state::tests::Scratch::new(name);
        let path = scratch.0.join("program");
        fs::copy("/bin/sleep", &path).unwrap();
        let identities = BTreeSet::from([Identity::from(path.metadata().unwrap())]);
        Program {
            _scratch: scratch,
            path,
            identities,
        }
    }

    /// Retry ETXTBSY: a parallel test may fork while our copy is still open.
    fn spawn(path: &Path) -> std::process::Child {
        let until = Instant::now() + Duration::from_secs(5);
        loop {
            match std::process::Command::new(path).arg("30").spawn() {
                Ok(child) => return child,
                Err(error)
                    if error.kind() == io::ErrorKind::ExecutableFileBusy
                        && Instant::now() < until =>
                {
                    std::thread::sleep(Duration::from_millis(10));
                }
                Err(error) => panic!("{error}"),
            }
        }
    }

    fn pid_of(child: &std::process::Child) -> i32 {
        i32::try_from(child.id()).unwrap()
    }

    #[test]
    fn exiting_requires_the_last_task_past_the_point_of_no_return() {
        // state ppid pgrp session tty tpgid flags ... num_threads (index 17)
        let stat = |state: &str, flags: u32, threads: u32| {
            format!("7 (x y) {state} 1 7 7 0 -1 {flags} 0 0 0 0 0 0 0 0 20 0 {threads} 0 99 0")
        };
        assert!(exiting(&stat("R", 0x4, 1)).unwrap());
        assert!(exiting(&stat("Z", 0, 1)).unwrap());
        assert!(!exiting(&stat("R", 0x4, 3)).unwrap());
        assert!(!exiting(&stat("S", 0, 1)).unwrap());
        assert!(exiting("7 (x) R 1").is_err());
        // PF_EXITING is attribution only: it never turns into "gone".
        assert_eq!(unsettled_class(Some(&stat("R", 0x4, 1))), "exiting");
        assert_eq!(unsettled_class(Some(&stat("R", 0x4, 3))), "pending");
        assert_eq!(unsettled_class(None), "pending");
    }

    #[test]
    fn walk_follows_vanished_anchors_but_not_reused_pids() {
        let tasks = BTreeMap::from([(20, 105), (21, 106), (30, 300), (31, 301), (40, 50)]);
        let children = BTreeMap::from([
            (10, vec![20]),
            (20, vec![21]),
            (11, vec![30]),
            (40, vec![31]),
        ]);
        // 10 vanished: its re-parenting child 20 and grandchild 21 stay ours.
        // 11 vanished but its child is older than the anchor: not ours.
        // 40 is now a different process (start 50 != 7): its child is not ours.
        let anchors = BTreeMap::from([(10, 100), (11, 400), (40, 7)]);
        assert_eq!(
            walk(&tasks, &children, &anchors),
            BTreeMap::from([(20, 105), (21, 106)])
        );
    }

    #[test]
    fn sandbox_read_of_an_exiting_process_is_discarded_and_live_failure_kept() {
        if !root() {
            return;
        }
        let managed = program("desktop-cmdline-exit");
        let mut child = spawn(&managed.path);
        let pid = pid_of(&child);
        let task = scan(&managed.identities, &mut Budget::new())
            .unwrap()
            .into_iter()
            .find(|process| process.pid == pid)
            .unwrap();
        let denied = with_faults(
            always(Stage::Cmdline, pid, io::ErrorKind::PermissionDenied),
            [],
            || task.sandboxed(&mut Budget::new()),
        );
        assert_eq!(attribution(&denied.unwrap_err()), ("cmdline", "permission"));
        let gone = with_faults(exit_at(Stage::Cmdline, pid), [(pid, vec![true])], || {
            task.sandboxed(&mut Budget::new())
        });
        child.wait().unwrap();
        assert_eq!(gone.unwrap(), None);
    }

    #[test]
    fn many_unrelated_short_lived_processes_never_fail_a_scan() {
        if !root() {
            return;
        }
        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let churn = {
            let stop = std::sync::Arc::clone(&stop);
            std::thread::spawn(move || {
                let mut spawned = 0u32;
                while !stop.load(std::sync::atomic::Ordering::Relaxed) {
                    if let Ok(mut child) = std::process::Command::new("/bin/true").spawn() {
                        let _ = child.wait();
                        spawned += 1;
                    }
                }
                spawned
            })
        };
        let until = Instant::now() + Duration::from_secs(3);
        let mut scans = 0;
        while Instant::now() < until {
            fn failed<T>(error: io::Error) -> T {
                panic!("{:?} {error:?}", attribution(&error))
            }
            scan(&BTreeSet::new(), &mut Budget::new()).unwrap_or_else(failed);
            lineage(&BTreeMap::new(), &mut Budget::new()).unwrap_or_else(failed);
            scans += 1;
        }
        stop.store(true, std::sync::atomic::Ordering::Relaxed);
        assert!(churn.join().unwrap() > 0 && scans > 0);
    }

    #[test]
    fn a_handle_exit_seen_on_recheck_still_observes_the_reused_pid() {
        if !root() {
            return;
        }
        let managed = program("desktop-recheck-reuse");
        let mut child = spawn(&managed.path);
        let pid = pid_of(&child);
        let mut fired = false;
        let once: Injector = Box::new(move |at, target| {
            (!fired && at == Stage::Cgroup && target == pid).then(|| {
                fired = true;
                io::ErrorKind::NotFound.into()
            })
        });
        // A read vanishes while the handle is live; on recheck the handle reports
        // exit and a live process holds the PID. It must be observed, not dropped.
        let result = with_faults(once, [(pid, vec![true, false])], || {
            scan(&managed.identities, &mut Budget::locked())
        });
        let _ = child.kill();
        child.wait().unwrap();
        assert!(result.unwrap().iter().any(|process| process.pid == pid));
    }

    #[test]
    fn a_live_process_exiting_later_settles_lock_free_and_stays_unsettled_under_lock() {
        if !root() {
            return;
        }
        let managed = program("desktop-delayed-exit");
        for locked in [false, true] {
            let mut child = spawn(&managed.path);
            let pid = pid_of(&child);
            // Reads keep vanishing while the process stays alive for 300 ms.
            let killer = std::thread::spawn(move || {
                std::thread::sleep(Duration::from_millis(300));
                zombify(pid);
            });
            let started = Instant::now();
            let result = with_faults(
                always(Stage::Cgroup, pid, io::ErrorKind::NotFound),
                [],
                || {
                    let mut budget = if locked {
                        Budget::locked()
                    } else {
                        Budget::new()
                    };
                    scan(&managed.identities, &mut budget)
                },
            );
            let elapsed = started.elapsed();
            killer.join().unwrap();
            child.wait().unwrap();
            if locked {
                let error = result.err().expect("locked observation must not settle");
                assert_eq!(attribution(&error).1, "pending");
                assert!(elapsed < Duration::from_millis(150), "{elapsed:?}");
            } else {
                let found = result.unwrap();
                assert!(found.iter().all(|process| process.pid != pid));
                assert!(elapsed >= Duration::from_millis(250), "{elapsed:?}");
                assert!(
                    elapsed < REVIEW_WINDOW + Duration::from_millis(500),
                    "{elapsed:?}"
                );
            }
        }
    }

    #[test]
    fn a_shared_deadline_bounds_every_scan_of_an_operation() {
        if !root() {
            return;
        }
        let managed = program("desktop-shared-deadline");
        let mut child = spawn(&managed.path);
        let pid = pid_of(&child);
        let started = Instant::now();
        let mut budget = Budget::until(started + Duration::from_millis(200));
        let results = with_faults(
            always(Stage::Cgroup, pid, io::ErrorKind::NotFound),
            [],
            || {
                (0..5)
                    .map(|_| scan(&managed.identities, &mut budget).is_err())
                    .collect::<Vec<_>>()
            },
        );
        let elapsed = started.elapsed();
        let _ = child.kill();
        child.wait().unwrap();
        // Five scans of a live, unreadable process: all protective, and all
        // together within the one deadline instead of five review windows.
        assert_eq!(results, vec![true; 5]);
        assert!(elapsed < Duration::from_millis(450), "{elapsed:?}");
    }

    #[test]
    fn lineage_nodes_keep_zombie_leaders_and_skip_kernel_threads() {
        let node = |state: &str, flags: u32| {
            parse_node(&format!(
                "9 (a) b) {state} 4 9 9 0 -1 {flags} 0 0 0 0 0 0 0 0 20 0 2 0 77 0"
            ))
            .unwrap()
        };
        let zombie = node("Z", 0).unwrap();
        assert!(zombie.zombie && zombie.parent == 4 && zombie.start == 77);
        assert!(!node("S", 0).unwrap().zombie);
        assert!(node("S", 0x0020_0000).is_none());
        // A zombie leader with live threads still links its children: an
        // intermediate node whose descendants moved cgroup stays traversed.
        let tasks = BTreeMap::from([(9, 77), (12, 80), (13, 81)]);
        let children = BTreeMap::from([(9, vec![12]), (12, vec![13])]);
        let anchors = BTreeMap::from([(9, 77)]);
        assert_eq!(walk(&tasks, &children, &anchors).len(), 3);
    }

    #[test]
    fn a_process_exiting_between_reads_is_discarded_not_unverified() {
        if !root() {
            return;
        }
        let managed = program("desktop-exit-window");
        for (stage, identities) in [
            (Stage::Exe, BTreeSet::new()),
            (Stage::Link, BTreeSet::new()),
            (Stage::Cgroup, managed.identities.clone()),
        ] {
            let mut child = spawn(&managed.path);
            let pid = pid_of(&child);
            let result = with_faults(exit_at(stage, pid), [(pid, vec![true])], || {
                scan(&identities, &mut Budget::new())
            });
            child.wait().unwrap();
            let found = result.unwrap_or_else(|error| panic!("{stage:?}: {error}"));
            assert!(found.iter().all(|process| process.pid != pid), "{stage:?}");
        }
    }

    #[test]
    fn a_reused_pid_is_observed_after_the_original_exit_is_confirmed() {
        if !root() {
            return;
        }
        let managed = program("desktop-pid-reuse");
        let mut child = spawn(&managed.path);
        let pid = pid_of(&child);
        // The first handle reports exit; the PID is now held by a live process.
        let result = with_faults(Box::new(|_, _| None), [(pid, vec![false])], || {
            scan(&managed.identities, &mut Budget::new())
        });
        let _ = child.kill();
        child.wait().unwrap();
        assert!(result.unwrap().iter().any(|process| process.pid == pid));
    }

    #[test]
    fn a_live_process_that_cannot_be_read_stays_unverified() {
        if !root() {
            return;
        }
        let managed = program("desktop-live-unreadable");
        for kind in [io::ErrorKind::PermissionDenied, io::ErrorKind::NotFound] {
            let mut child = spawn(&managed.path);
            let pid = pid_of(&child);
            let started = Instant::now();
            let result = with_faults(always(Stage::Cgroup, pid, kind), [], || {
                scan(&managed.identities, &mut Budget::new())
            });
            let elapsed = started.elapsed();
            let _ = child.kill();
            child.wait().unwrap();
            let error = result.err().expect("live unreadable process must not pass");
            assert_eq!(error.kind(), kind);
            let class = if kind == io::ErrorKind::NotFound {
                "pending"
            } else {
                "permission"
            };
            assert_eq!(attribution(&error), ("cgroup", class));
            // Bounded by the one shared window, never per process or per read.
            assert!(
                elapsed < REVIEW_WINDOW + Duration::from_millis(500),
                "{elapsed:?}"
            );
        }
    }

    /// Fork a copy of this process whose leader exits first while another
    /// thread keeps running: `/proc/<pid>` shows `Z` without exe or cmdline,
    /// yet its pidfd stays live.
    fn zombie_leader() -> i32 {
        let pid = unsafe { libc::fork() };
        assert!(pid >= 0);
        if pid == 0 {
            std::thread::spawn(|| unsafe {
                libc::sleep(30);
                libc::_exit(0)
            });
            unsafe { libc::syscall(libc::SYS_exit, 0) };
            unreachable!();
        }
        let until = Instant::now() + Duration::from_secs(5);
        while state(pid).as_deref() != Some("Z") {
            assert!(Instant::now() < until, "leader did not exit");
            std::thread::sleep(Duration::from_millis(5));
        }
        pid
    }

    fn reap(pid: i32) {
        unsafe {
            libc::kill(pid, libc::SIGKILL);
            libc::waitpid(pid, std::ptr::null_mut(), 0);
        }
    }

    #[test]
    fn a_zombie_leader_with_live_threads_is_observed_through_its_tasks() {
        if !root() {
            return;
        }
        let own = Identity::from(fs::metadata("/proc/self/exe").unwrap());
        let pid = zombie_leader();
        assert!(alive(&pidfd(pid).unwrap()).unwrap(), "group still live");
        let found = scan(&BTreeSet::from([own]), &mut Budget::new());
        let sandboxed = found.as_ref().ok().and_then(|found| {
            let task = found.iter().find(|process| process.pid == pid)?;
            Some(task.sandboxed(&mut Budget::locked()))
        });
        // Without any readable task (all mm gone) it stays unsettled, never skipped.
        let unreadable = with_faults(always(Stage::Exe, pid, io::ErrorKind::NotFound), [], || {
            scan(&BTreeSet::from([own]), &mut Budget::locked())
        });
        reap(pid);
        assert!(
            found.unwrap().iter().any(|process| process.pid == pid),
            "live thread group must not be skipped"
        );
        assert!(matches!(sandboxed, Some(Ok(Some(true)))), "{sandboxed:?}");
        assert!(is_unsettled(
            &unreadable.err().expect("unreadable live group")
        ));
    }

    #[test]
    fn signal_exact_reaches_only_the_recorded_process() {
        let mut child = std::process::Command::new("/bin/sleep")
            .arg("30")
            .spawn()
            .unwrap();
        let pid = pid_of(&child);
        let start = start_time(pid).unwrap();
        assert!(!signal_exact(pid, start + 1, libc::SIGTERM).unwrap());
        assert!(signal_exact(pid, start, libc::SIGTERM).unwrap());
        use std::os::unix::process::ExitStatusExt;
        assert_eq!(child.wait().unwrap().signal(), Some(libc::SIGTERM));
        assert!(!signal_exact(pid, start, libc::SIGTERM).unwrap());
    }

    #[test]
    fn lineage_never_drops_a_live_node_whose_stat_vanished() {
        if !root() {
            return;
        }
        let mut shell = std::process::Command::new("/bin/sh")
            .args(["-c", "sleep 30 & wait"])
            .spawn()
            .unwrap();
        let anchor = pid_of(&shell);
        let children = format!("/proc/{anchor}/task/{anchor}/children");
        let until = Instant::now() + Duration::from_secs(5);
        let child = loop {
            if let Some(pid) = fs::read_to_string(&children)
                .ok()
                .and_then(|text| text.split_whitespace().next()?.parse::<i32>().ok())
            {
                break pid;
            }
            assert!(Instant::now() < until, "no child");
            std::thread::sleep(Duration::from_millis(5));
        };
        let anchors = BTreeMap::from([(anchor, start_time(anchor).unwrap())]);
        let complete = lineage(&anchors, &mut Budget::locked()).unwrap();
        // The anchor and the child (a leaf) each keep a live process but lose
        // their stat: neither may be dropped silently.
        let unreadable = [anchor, child].map(|pid| {
            with_faults(
                always(Stage::Stat, pid, io::ErrorKind::NotFound),
                [],
                || lineage(&anchors, &mut Budget::locked()),
            )
        });
        unsafe { libc::kill(child, libc::SIGKILL) };
        let _ = shell.kill();
        shell.wait().unwrap();
        assert!(complete.contains_key(&anchor) && complete.contains_key(&child));
        for result in unreadable {
            assert!(is_unsettled(&result.expect_err("unreadable live node")));
        }
    }
}
use std::{
    collections::{BTreeMap, BTreeSet, VecDeque},
    fmt, fs, io,
    os::{
        fd::{AsRawFd, FromRawFd, OwnedFd},
        unix::fs::MetadataExt,
    },
    path::{Component, Path, PathBuf},
    time::{Duration, Instant},
};

use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Deserialize, Serialize)]
pub(super) struct Identity {
    dev: u64,
    ino: u64,
}

impl From<fs::Metadata> for Identity {
    fn from(value: fs::Metadata) -> Self {
        Self {
            dev: value.dev(),
            ino: value.ino(),
        }
    }
}

pub(super) struct Process {
    pub pid: i32,
    pub start: u64,
    pub group: PathBuf,
    pub identity: Identity,
    fd: OwnedFd,
}

/// The read that produced an observation fault, for disposition attribution.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Stage {
    Handle,
    Exe,
    Link,
    Stat,
    Cgroup,
    Cmdline,
    Group,
}

impl Stage {
    fn code(self) -> &'static str {
        match self {
            Self::Handle => "handle",
            Self::Exe => "exe",
            Self::Link => "link",
            Self::Stat => "stat",
            Self::Cgroup => "cgroup",
            Self::Cmdline => "cmdline",
            Self::Group => "group",
        }
    }
}

/// Where and why an observation could not be verified. Carries no PID, path
/// or command line, so it is safe to log.
#[derive(Debug)]
struct Fault {
    stage: Stage,
    class: &'static str,
}

impl fmt::Display for Fault {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "desktop process {} {}", self.stage.code(), self.class)
    }
}

impl std::error::Error for Fault {}

fn class(error: &io::Error) -> &'static str {
    if let Some(fault) = error
        .get_ref()
        .and_then(|inner| inner.downcast_ref::<Fault>())
    {
        return fault.class;
    }
    match error.kind() {
        io::ErrorKind::PermissionDenied => "permission",
        io::ErrorKind::NotFound => "vanished",
        _ if error.raw_os_error() == Some(libc::ESRCH) => "vanished",
        _ => "unverified",
    }
}

fn fault(stage: Stage, error: io::Error) -> io::Error {
    if error
        .get_ref()
        .is_some_and(|inner| inner.downcast_ref::<Fault>().is_some())
    {
        return error;
    }
    let class = class(&error);
    io::Error::new(error.kind(), Fault { stage, class })
}

/// A managed process breaks a containment rule (`outside` its verified
/// groups, `unsandboxed`); never re-read, always protected.
pub(super) fn violation(class: &'static str) -> io::Error {
    io::Error::other(Fault {
        stage: Stage::Group,
        class,
    })
}

/// `(stage, class)` of a failed observation; untagged errors are attributed
/// to the instance as a whole.
pub(super) fn attribution(error: &io::Error) -> (&'static str, &'static str) {
    error
        .get_ref()
        .and_then(|inner| inner.downcast_ref::<Fault>())
        .map_or(("instance", class(error)), |fault| {
            (fault.stage.code(), fault.class)
        })
}

fn vanished(error: &io::Error) -> bool {
    class(error) == "vanished"
}

/// A live process whose reads could not be settled within the budget: still
/// under observation, never evidence of a stop.
pub(super) fn is_unsettled(error: &io::Error) -> bool {
    matches!(class(error), "pending" | "exiting")
}

const LOCKED_ROUNDS: u32 = 8;
const REVIEW_ROUNDS: u32 = 512;
const REVIEW_WINDOW: Duration = Duration::from_millis(1500);
const WAIT_SLICE: Duration = Duration::from_millis(20);

/// Re-verification allowance shared by every read of one operation.
///
/// A lock-free budget may wait on a process handle until its shared deadline,
/// covering exits whose window outlasts immediate re-reads (other threads of
/// the process still leaving, large mm teardown). A locked budget never
/// waits: callers holding the disposition lock get an unsettled error, so no
/// observation can delay revocation, stop or shutdown.
pub(super) struct Budget {
    until: Instant,
    rounds: u32,
    wait: bool,
}

impl Budget {
    pub(super) fn new() -> Self {
        Self::until(Instant::now() + REVIEW_WINDOW)
    }

    /// Lock-free, sharing one absolute deadline across every scan of an
    /// operation, so repeated scans never stack beyond the operation's limit.
    pub(super) fn until(deadline: Instant) -> Self {
        Self {
            until: deadline,
            rounds: REVIEW_ROUNDS,
            wait: true,
        }
    }

    pub(super) fn locked() -> Self {
        Self {
            until: Instant::now() + REVIEW_WINDOW,
            rounds: LOCKED_ROUNDS,
            wait: false,
        }
    }

    /// Spend the whole budget as an observation of a live process whose
    /// reads never settle would (waiting only when lock-free).
    #[cfg(test)]
    pub(super) fn exhaust(&mut self) -> io::Error {
        if self.wait {
            std::thread::sleep(self.until.saturating_duration_since(Instant::now()));
        }
        self.rounds = 0;
        unsettled(fault(Stage::Cgroup, io::ErrorKind::NotFound.into()), 0)
    }

    /// Take one re-read; with `exit` and a lock-free budget, first wait a
    /// slice for that handle to report exit.
    fn spend(&mut self, exit: Option<&OwnedFd>) -> bool {
        let now = Instant::now();
        if self.rounds == 0 || now >= self.until {
            return false;
        }
        self.rounds -= 1;
        if self.wait
            && let Some(fd) = exit
        {
            let slice = (self.until - now).min(WAIT_SLICE);
            let mut poll = libc::pollfd {
                fd: fd.as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            };
            let millis = i32::try_from(slice.as_millis()).unwrap_or(i32::MAX).max(1);
            unsafe { libc::poll(&mut poll, 1, millis) };
        }
        true
    }
}

/// The observation could not be settled within its budget: the same process
/// is still alive and its reads keep vanishing. Always protective; the class
/// only tells whether the kernel had marked it exiting, which is not an exit.
fn unsettled(error: io::Error, pid: i32) -> io::Error {
    let stage = error
        .get_ref()
        .and_then(|inner| inner.downcast_ref::<Fault>())
        .map_or(Stage::Handle, |fault| fault.stage);
    let stat = fs::read_to_string(format!("/proc/{pid}/stat")).ok();
    io::Error::new(
        error.kind(),
        Fault {
            stage,
            class: unsettled_class(stat.as_deref()),
        },
    )
}

fn unsettled_class(stat: Option<&str>) -> &'static str {
    if stat.is_some_and(|stat| exiting(stat).unwrap_or(false)) {
        "exiting"
    } else {
        "pending"
    }
}

#[cfg(test)]
type Injector = Box<dyn FnMut(Stage, i32) -> Option<io::Error>>;

#[cfg(test)]
thread_local! {
    static INJECT: std::cell::RefCell<Option<Injector>> = const { std::cell::RefCell::new(None) };
    static ALIVE: std::cell::RefCell<BTreeMap<i32, VecDeque<bool>>> =
        const { std::cell::RefCell::new(BTreeMap::new()) };
}

fn inject(_stage: Stage, _pid: i32) -> io::Result<()> {
    #[cfg(test)]
    if let Some(error) =
        INJECT.with(|slot| slot.borrow_mut().as_mut().and_then(|f| f(_stage, _pid)))
    {
        return Err(error);
    }
    Ok(())
}

fn read(stage: Stage, pid: i32, run: impl FnOnce() -> io::Result<String>) -> io::Result<String> {
    inject(stage, pid)
        .and_then(|()| run())
        .map_err(|error| fault(stage, error))
}

fn living(fd: &OwnedFd, _pid: i32) -> io::Result<bool> {
    #[cfg(test)]
    if let Some(value) = ALIVE.with(|slot| {
        slot.borrow_mut()
            .get_mut(&_pid)
            .and_then(VecDeque::pop_front)
    }) {
        return Ok(value);
    }
    alive(fd)
}

fn unverified() -> io::Error {
    io::Error::other("unverified desktop process")
}

pub(super) fn under(child: &Path, parent: &Path) -> bool {
    child.starts_with(parent)
        && child
            .components()
            .all(|item| matches!(item, Component::Normal(_) | Component::RootDir))
}

fn unified(value: &str) -> io::Result<PathBuf> {
    let mut groups = value.lines().filter_map(|line| line.strip_prefix("0::"));
    let group = PathBuf::from(groups.next().ok_or_else(unverified)?);
    if groups.next().is_some() || !under(&group, Path::new("/")) {
        return Err(unverified());
    }
    Ok(group)
}

pub(super) fn cgroup(pid: i32) -> io::Result<PathBuf> {
    unified(&read(Stage::Cgroup, pid, || {
        fs::read_to_string(format!("/proc/{pid}/cgroup"))
    })?)
    .map_err(|error| fault(Stage::Cgroup, error))
}

pub(super) fn start_time(pid: i32) -> io::Result<u64> {
    let text = read(Stage::Stat, pid, || {
        fs::read_to_string(format!("/proc/{pid}/stat"))
    })?;
    text.rsplit_once(") ")
        .and_then(|(_, stat)| stat.split_ascii_whitespace().nth(19))
        .and_then(|value| value.parse().ok())
        .ok_or_else(|| fault(Stage::Stat, unverified()))
}

/// Descendants of `anchors` from one `/proc` sweep. An anchor whose entry has
/// vanished still owns children that name it as parent: they may have been
/// read before being re-parented, and may already have moved cgroup. An
/// unreadable entry is skipped only once no live process holds its PID, and
/// a zombie leader stays in the tree (its live threads may own children) and
/// in the result while its handle is alive.
pub(super) fn lineage(
    anchors: &BTreeMap<i32, u64>,
    budget: &mut Budget,
) -> io::Result<BTreeMap<i32, u64>> {
    let mut tasks = BTreeMap::new();
    let mut children = BTreeMap::<i32, Vec<i32>>::new();
    let mut zombies = BTreeSet::new();
    for entry in fs::read_dir("/proc")? {
        let entry = entry?;
        let Some(pid) = entry
            .file_name()
            .to_str()
            .and_then(|name| name.parse::<i32>().ok())
        else {
            continue;
        };
        let Some(node) = node(pid, &entry.path(), budget)? else {
            continue;
        };
        tasks.insert(pid, node.start);
        children.entry(node.parent).or_default().push(pid);
        if node.zombie {
            zombies.insert(pid);
        }
    }
    let mut found = walk(&tasks, &children, anchors);
    for pid in zombies {
        if found.contains_key(&pid) && !holds_live_process(pid)? {
            found.remove(&pid);
        }
    }
    Ok(found)
}

struct Node {
    parent: i32,
    start: u64,
    zombie: bool,
}

fn parse_node(stat: &str) -> io::Result<Option<Node>> {
    let (_, values) = stat.rsplit_once(") ").ok_or_else(unverified)?;
    let fields: Vec<_> = values.split_ascii_whitespace().collect();
    let field = |index: usize| fields.get(index).copied().ok_or_else(unverified);
    let flags = field(6)?.parse::<u32>().map_err(|_| unverified())?;
    const PF_KTHREAD: u32 = 0x0020_0000;
    if flags & PF_KTHREAD != 0 {
        return Ok(None);
    }
    Ok(Some(Node {
        parent: field(1)?.parse().map_err(|_| unverified())?,
        start: field(19)?.parse().map_err(|_| unverified())?,
        zombie: matches!(field(0)?, "Z" | "X" | "x"),
    }))
}

fn node(pid: i32, path: &Path, budget: &mut Budget) -> io::Result<Option<Node>> {
    loop {
        // A short read of a process reaped mid-read does not parse: it is
        // treated like a vanished entry and settled through the PID's handle.
        let error = match read(Stage::Stat, pid, || fs::read_to_string(path.join("stat"))) {
            Ok(stat) => match parse_node(&stat) {
                Ok(node) => return Ok(node),
                Err(error) => fault(Stage::Stat, error),
            },
            Err(error) if !vanished(&error) => return Err(error),
            Err(error) => error,
        };
        let fd = match pidfd(pid) {
            Ok(fd) => fd,
            Err(error) if matches!(error.raw_os_error(), Some(libc::ESRCH | libc::EINVAL)) => {
                return Ok(None);
            }
            Err(error) => return Err(fault(Stage::Handle, error)),
        };
        if !living(&fd, pid)? {
            return Ok(None);
        }
        if !budget.spend(Some(&fd)) {
            return Err(unsettled(error, pid));
        }
    }
}

fn holds_live_process(pid: i32) -> io::Result<bool> {
    match pidfd(pid) {
        Ok(fd) => living(&fd, pid),
        Err(error) if matches!(error.raw_os_error(), Some(libc::ESRCH | libc::EINVAL)) => Ok(false),
        Err(error) => Err(fault(Stage::Handle, error)),
    }
}

fn walk(
    tasks: &BTreeMap<i32, u64>,
    children: &BTreeMap<i32, Vec<i32>>,
    anchors: &BTreeMap<i32, u64>,
) -> BTreeMap<i32, u64> {
    let born_after = |parent: i32, start: u64| {
        children
            .get(&parent)
            .into_iter()
            .flatten()
            .filter_map(move |&child| {
                let &born = tasks.get(&child)?;
                (born >= start).then_some((child, born))
            })
    };
    let mut queue = VecDeque::new();
    for (&pid, &start) in anchors {
        match tasks.get(&pid) {
            Some(&observed) if observed == start => queue.push_back((pid, start)),
            // A different process now owns the PID: its children are not ours.
            Some(_) => {}
            None => queue.extend(born_after(pid, start)),
        }
    }
    let mut visited = BTreeMap::new();
    while let Some((pid, start)) = queue.pop_front() {
        if visited.insert(pid, start).is_some() {
            continue;
        }
        queue.extend(born_after(pid, start));
    }
    visited
}

/// Current cgroup of the process `(pid, start)`, or `None` once it has
/// verifiably exited or the PID belongs to another process.
pub(super) fn placement(pid: i32, start: u64, budget: &mut Budget) -> io::Result<Option<PathBuf>> {
    Ok(
        observe(pid, budget, |_| Ok(Some((start_time(pid)?, cgroup(pid)?))))?
            .and_then(|(_, (observed, group))| (observed == start).then_some(group)),
    )
}

pub(super) fn slice(uid: u32) -> PathBuf {
    PathBuf::from(format!(
        "/user.slice/user-{uid}.slice/user@{uid}.service/app.slice"
    ))
}

fn cgroup_mount(path: &Path) -> PathBuf {
    Path::new("/sys/fs/cgroup").join(path.strip_prefix("/").expect("absolute cgroup path"))
}

pub(super) fn group_identity(group: &Path) -> io::Result<Identity> {
    let metadata = fs::symlink_metadata(cgroup_mount(group))?;
    if !metadata.is_dir() {
        return Err(unverified());
    }
    Ok(metadata.into())
}

pub(super) fn kill_group(group: &Path, identity: Identity) -> io::Result<()> {
    if group_identity(group)? != identity {
        return Err(unverified());
    }
    fs::write(cgroup_mount(group).join("cgroup.kill"), b"1")
}

pub(super) fn limits(uid: u32) -> io::Result<()> {
    let dir = cgroup_mount(&slice(uid));
    for (name, value) in [
        ("memory.high", "2415919104"),
        ("memory.max", "2684354560"),
        ("memory.swap.max", "0"),
    ] {
        if fs::read_to_string(dir.join(name))?.trim() != value {
            return Err(unverified());
        }
    }
    Ok(())
}

pub(super) fn populated(group: &Path) -> io::Result<bool> {
    match fs::read_to_string(cgroup_mount(group).join("cgroup.events")) {
        Ok(values) => match values
            .lines()
            .find_map(|line| line.strip_prefix("populated "))
        {
            Some("0") => Ok(false),
            Some("1") => Ok(true),
            _ => Err(unverified()),
        },
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(error) => Err(error),
    }
}

/// Only kernel threads have no executable. A zombie leader is not one: its
/// thread group may still be running (see [`through_task`]).
fn kernel_thread(stat: &str) -> io::Result<bool> {
    let (_, values) = stat.rsplit_once(") ").ok_or_else(unverified)?;
    let flags = values
        .split_ascii_whitespace()
        .nth(6)
        .and_then(|value| value.parse::<u32>().ok())
        .ok_or_else(unverified)?;
    const PF_KTHREAD: u32 = 0x0020_0000;
    Ok(flags & PF_KTHREAD != 0)
}

/// Read `name` through the first task of `/proc/<pid>` that still has it: a
/// leader that exited first leaves a zombie entry without mm while the rest
/// of its thread group keeps running the same program.
fn through_task<T>(
    stage: Stage,
    pid: i32,
    path: &Path,
    name: &str,
    mut read: impl FnMut(&Path) -> io::Result<T>,
) -> Option<(PathBuf, T)> {
    fs::read_dir(path.join("task"))
        .ok()?
        .flatten()
        .find_map(|entry| {
            let file = entry.path().join(name);
            let value = inject(stage, pid).and_then(|()| read(&file)).ok()?;
            Some((file, value))
        })
}

/// The only task of the process is past the kernel's exit point of no return
/// and its `exe`, `cmdline` and mm may already be gone. This is attribution
/// only: until the process handle reports exit the process is not gone, and
/// a managed process in this state is never discarded or proven stopped.
fn exiting(stat: &str) -> io::Result<bool> {
    let (_, values) = stat.rsplit_once(") ").ok_or_else(unverified)?;
    let fields: Vec<_> = values.split_ascii_whitespace().collect();
    let flags = fields
        .get(6)
        .and_then(|value| value.parse::<u32>().ok())
        .ok_or_else(unverified)?;
    let threads = fields
        .get(17)
        .and_then(|value| value.parse::<u32>().ok())
        .ok_or_else(unverified)?;
    const PF_EXITING: u32 = 0x0000_0004;
    Ok(threads <= 1 && (matches!(fields[0], "Z" | "X" | "x") || flags & PF_EXITING != 0))
}

/// Observe one PID through a process handle opened before the reads.
///
/// - An observation is discarded only when its handle reports exit; the PID
///   is then reopened, since a new live process may already own it.
/// - Reads that fail while the same process is still alive are re-read only
///   for vanish-class errors and within `budget` (waiting on the handle when
///   lock-free), then reported unsettled; any other failure (permission,
///   malformed, resource) is returned as is.
fn observe<T>(
    pid: i32,
    budget: &mut Budget,
    mut read: impl FnMut(&OwnedFd) -> io::Result<Option<T>>,
) -> io::Result<Option<(OwnedFd, T)>> {
    // ESRCH: no such PID. EINVAL: no thread group at this PID any more (the
    // listed process was reaped; the number may now name another's thread).
    let open = |pid| match pidfd(pid) {
        Ok(fd) => Ok(Some(fd)),
        Err(error) if matches!(error.raw_os_error(), Some(libc::ESRCH | libc::EINVAL)) => Ok(None),
        Err(error) => Err(fault(Stage::Handle, error)),
    };
    let Some(mut fd) = open(pid)? else {
        return Ok(None);
    };
    loop {
        let result = read(&fd);
        if living(&fd, pid)? {
            match result {
                Ok(value) => return Ok(value.map(|value| (fd, value))),
                Err(error) if !vanished(&error) => return Err(error),
                Err(_) if budget.spend(Some(&fd)) => continue,
                Err(error) => return Err(unsettled(error, pid)),
            }
        }
        // That process has exited; the PID may already be someone else's.
        let Some(next) = open(pid)? else {
            return Ok(None);
        };
        if !alive(&next)? {
            return Ok(None);
        }
        if !budget.spend(None) {
            return Err(unsettled(
                fault(Stage::Handle, io::ErrorKind::NotFound.into()),
                pid,
            ));
        }
        fd = next;
    }
}

pub(super) fn pidfd(pid: i32) -> io::Result<OwnedFd> {
    let fd = unsafe { libc::syscall(libc::SYS_pidfd_open, pid, 0) as i32 };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

pub(super) fn alive(fd: &OwnedFd) -> io::Result<bool> {
    let mut poll = libc::pollfd {
        fd: fd.as_raw_fd(),
        events: libc::POLLIN,
        revents: 0,
    };
    loop {
        // A signal delivered to guestd interrupts even a zero-timeout poll:
        // that says nothing about the process, ask again.
        match unsafe { libc::poll(&mut poll, 1, 0) } {
            0 => return Ok(true),
            1 if poll.revents & (libc::POLLIN | libc::POLLHUP) != 0 => return Ok(false),
            -1 if io::Error::last_os_error().kind() == io::ErrorKind::Interrupted => {}
            _ => return Err(fault(Stage::Handle, unverified())),
        }
    }
}

fn send(fd: &OwnedFd, signal: i32) -> io::Result<()> {
    let result = unsafe {
        libc::syscall(
            libc::SYS_pidfd_send_signal,
            fd.as_raw_fd(),
            signal,
            std::ptr::null::<libc::siginfo_t>(),
            0,
        )
    };
    if result == 0 {
        return Ok(());
    }
    let error = io::Error::last_os_error();
    if error.raw_os_error() == Some(libc::ESRCH) {
        Ok(())
    } else {
        Err(error)
    }
}

/// Signal exactly the recorded process `(pid, start)`, independently of any
/// wider scan: the handle is opened before the start time is read and must
/// still be live after it. `false` once that process is gone or the PID
/// names another one.
pub(super) fn signal_exact(pid: i32, start: u64, signal: i32) -> io::Result<bool> {
    let fd = match pidfd(pid) {
        Ok(fd) => fd,
        Err(error) if matches!(error.raw_os_error(), Some(libc::ESRCH | libc::EINVAL)) => {
            return Ok(false);
        }
        Err(error) => return Err(error),
    };
    let observed = start_time(pid);
    if !alive(&fd)? {
        return Ok(false);
    }
    if observed? != start {
        return Ok(false);
    }
    send(&fd, signal)?;
    Ok(true)
}

impl Process {
    /// Whether this exact process's handle has reported exit.
    pub(super) fn departed(&self) -> io::Result<bool> {
        Ok(!living(&self.fd, self.pid)?)
    }

    /// Sandbox state of this exact process, or `None` once it has left.
    pub(super) fn sandboxed(&self, budget: &mut Budget) -> io::Result<Option<bool>> {
        loop {
            // An empty command line means no mm: an exited leader whose
            // threads may still run, or a process past exit. Read a live task.
            let path = PathBuf::from(format!("/proc/{}", self.pid));
            let command = inject(Stage::Cmdline, self.pid)
                .and_then(|()| fs::read(path.join("cmdline")))
                .and_then(|command| match command.is_empty() {
                    false => Ok(command),
                    true => through_task(Stage::Cmdline, self.pid, &path, "cmdline", |file| {
                        fs::read(file).and_then(|command| match command.is_empty() {
                            false => Ok(command),
                            true => Err(io::ErrorKind::NotFound.into()),
                        })
                    })
                    .map(|(_, command)| command)
                    .ok_or_else(|| io::ErrorKind::NotFound.into()),
                })
                .map_err(|error| fault(Stage::Cmdline, error));
            if !living(&self.fd, self.pid)? {
                return Ok(None);
            }
            match command {
                Ok(command) => {
                    return Ok(Some(!command.split(|&byte| byte == 0).any(|arg| {
                        matches!(arg, b"--no-sandbox" | b"--password-store=basic")
                    })));
                }
                Err(error) if !vanished(&error) => return Err(error),
                Err(_) if budget.spend(Some(&self.fd)) => {}
                Err(error) => return Err(unsettled(error, self.pid)),
            }
        }
    }
}

/// Enumerate the initial PID namespace as root. The PID fd is opened before
/// inspecting exe/cgroup; only observations of processes verified to have
/// left are discarded (see [`observe`]).
pub(super) fn scan(
    identities: &BTreeSet<Identity>,
    budget: &mut Budget,
) -> io::Result<Vec<Process>> {
    if unsafe { libc::geteuid() } != 0 {
        return Err(unverified());
    }
    let mut present = Vec::new();
    for entry in fs::read_dir("/proc")? {
        let entry = entry?;
        let Some(pid) = entry
            .file_name()
            .to_str()
            .and_then(|name| name.parse::<i32>().ok())
        else {
            continue;
        };
        let path = entry.path();
        let observation = observe(pid, budget, |_| {
            let exe = path.join("exe");
            let (exe, identity) = match inject(Stage::Exe, pid).and_then(|()| fs::metadata(&exe)) {
                Ok(metadata) => (exe, Identity::from(metadata)),
                Err(error) if error.kind() == io::ErrorKind::NotFound => {
                    let stat = read(Stage::Stat, pid, || fs::read_to_string(path.join("stat")))?;
                    if kernel_thread(&stat).map_err(|error| fault(Stage::Stat, error))? {
                        return Ok(None);
                    }
                    // Unreadable through every task: a vanish, settled through
                    // the handle like any other (never skipped while live).
                    let (exe, metadata) =
                        through_task(Stage::Exe, pid, &path, "exe", |file| fs::metadata(file))
                            .ok_or_else(|| fault(Stage::Exe, error))?;
                    (exe, Identity::from(metadata))
                }
                Err(error) => return Err(fault(Stage::Exe, error)),
            };
            if identities.contains(&identity) {
                return Ok(Some((cgroup(pid)?, identity, start_time(pid)?)));
            }
            // Detect known escaped/deleted executables even when the ledger was lost.
            let executable = inject(Stage::Link, pid)
                .and_then(|()| fs::read_link(&exe))
                .map_err(|error| fault(Stage::Link, error))?;
            if executable.starts_with("/usr/lib/claude-desktop")
                || executable.starts_with("/opt/Claude Desktop")
            {
                return Ok(Some((cgroup(pid)?, identity, start_time(pid)?)));
            }
            Ok(None)
        })?;
        if let Some((fd, (group, identity, start))) = observation {
            present.push(Process {
                pid,
                start,
                group,
                identity,
                fd,
            });
        }
    }
    Ok(present)
}
