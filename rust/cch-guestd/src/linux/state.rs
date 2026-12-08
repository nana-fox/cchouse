//! Per-instance state shared by the control (1024) and session (1025) ports: the instance
//! identity, the session cgroup manager, and the two-phase share generation fence.

use std::{
    collections::BTreeMap,
    ffi::CString,
    fs, io,
    os::{
        fd::{AsRawFd, OwnedFd},
        unix::ffi::OsStrExt,
    },
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};

use serde_json::{Value, json};
use tokio::{
    sync::{OwnedRwLockReadGuard, RwLock},
    time::{Instant, sleep, timeout_at},
};

use super::{cgroup::Cgroups, share::open_dir};
use crate::protocol::{BASE_CAPS, ExpectedShare, REQUIRE_CGROUP_REAP, invalid};

pub(crate) const SHARE_ROOT: &str = "/mnt/share";
/// Bound on waiting for a committed share to appear (or to match its expected identity).
pub(crate) const SHARE_RETRY: Duration = Duration::from_millis(1500);

pub(crate) struct GuestState {
    boot_id: String,
    pub(crate) cgroups: Option<Cgroups>,
    fence: Arc<RwLock<Fence>>,
    share_root: PathBuf,
    drop_caches: bool,
    /// Every session child this instance forked; tests use it to prove a refusal never forked.
    #[cfg(test)]
    pub(crate) spawns: std::sync::atomic::AtomicU64,
}

#[derive(Default)]
pub(crate) struct Fence {
    /// A begun, uncommitted transaction.
    pending: Option<(String, u64)>,
    /// `None` keeps every host_path session closed: at start, and from `begin` until `commit`.
    active: Option<u64>,
    shares: BTreeMap<String, Option<u64>>,
}

impl Fence {
    /// Whether a host_path session for this share and generation may start now.
    pub(crate) fn expected_inode(&self, share: &str, generation: u64) -> Option<Option<u64>> {
        if self.active != Some(generation) {
            return None;
        }
        self.shares.get(share).copied()
    }

    #[cfg(test)]
    fn admits(&self, share: &str, generation: u64) -> bool {
        self.expected_inode(share, generation).is_some()
    }
}

impl GuestState {
    pub(crate) fn new() -> io::Result<Self> {
        Ok(Self::with(
            boot_id()?,
            Cgroups::detect(),
            PathBuf::from(SHARE_ROOT),
            true,
        ))
    }

    pub(crate) fn with(
        boot_id: String,
        cgroups: Option<Cgroups>,
        share_root: PathBuf,
        drop_caches: bool,
    ) -> Self {
        Self {
            boot_id,
            cgroups,
            fence: Arc::new(RwLock::new(Fence::default())),
            share_root,
            drop_caches,
            #[cfg(test)]
            spawns: 0.into(),
        }
    }

    pub(crate) fn boot_id(&self) -> &str {
        &self.boot_id
    }

    pub(crate) fn cgroup_reap(&self) -> bool {
        self.cgroups.is_some()
    }

    /// Capabilities this instance supports, and so may be named in `required_caps`.
    pub(crate) fn caps(&self) -> Vec<&'static str> {
        let mut caps = BASE_CAPS.to_vec();
        if self.cgroup_reap() {
            caps.push(REQUIRE_CGROUP_REAP);
        }
        caps
    }

    #[cfg(test)]
    pub(crate) fn count_spawn(&self) {
        self.spawns
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    }

    /// Admission checks, directory opens, and spawns of host_path sessions hold this shared
    /// lock; a fence transition waits for them and excludes new ones.
    pub(crate) async fn fence(&self) -> OwnedRwLockReadGuard<Fence> {
        Arc::clone(&self.fence).read_owned().await
    }

    fn check_boot(&self, guestd_boot_id: &str) -> io::Result<()> {
        if guestd_boot_id != self.boot_id {
            return Err(invalid("guestd instance changed"));
        }
        Ok(())
    }

    /// Closes host_path admission and records the transaction that may reopen it.
    pub(crate) async fn fence_begin(
        &self,
        guestd_boot_id: &str,
        tx_id: String,
        generation: u64,
    ) -> io::Result<Value> {
        self.check_boot(guestd_boot_id)?;
        let mut fence = self.fence.write().await;
        fence.active = None;
        fence.shares.clear();
        fence.pending = Some((tx_id.clone(), generation));
        Ok(json!({
            "guestd_boot_id": self.boot_id,
            "tx_id": tx_id,
            "generation": generation,
        }))
    }

    /// Verifies the begun transaction's shares and only then opens admission for exactly
    /// this generation. Any failure leaves admission closed.
    pub(crate) async fn fence_commit(
        &self,
        guestd_boot_id: &str,
        tx_id: String,
        generation: u64,
        expected: Vec<ExpectedShare>,
    ) -> io::Result<Value> {
        self.check_boot(guestd_boot_id)?;
        let mut fence = self.fence.write().await;
        if fence.pending.as_ref() != Some(&(tx_id.clone(), generation)) {
            return Err(invalid("share fence transaction mismatch"));
        }
        let expected = Arc::<[ExpectedShare]>::from(expected);
        self.verify_shares(&expected).await?;
        fence.active = Some(generation);
        fence.shares = expected
            .iter()
            .map(|share| (share.share_name.clone(), share.host_ino))
            .collect();
        fence.pending = None;
        Ok(json!({
            "guestd_boot_id": self.boot_id,
            "tx_id": tx_id,
            "generation": generation,
        }))
    }

    async fn verify_shares(&self, expected: &Arc<[ExpectedShare]>) -> io::Result<()> {
        let deadline = Instant::now() + SHARE_RETRY;
        timeout_at(deadline, async {
            let mut backoff = Duration::from_millis(25);
            loop {
                if self.drop_caches {
                    drop_caches().await?;
                }
                let expected = Arc::clone(expected);
                let root = self.share_root.clone();
                let matches = tokio::task::spawn_blocking(move || {
                    expected
                        .iter()
                        .all(|share| open_share(&root, &share.share_name, share.host_ino).is_ok())
                })
                .await
                .map_err(io::Error::other)?;
                if matches {
                    return Ok(());
                }
                sleep(backoff).await;
                backoff = (backoff * 2).min(Duration::from_millis(200));
            }
        })
        .await
        .map_err(|_| invalid("a committed share is unavailable or unverified"))?
    }

    pub(crate) fn share_root(&self) -> &Path {
        &self.share_root
    }
}

/// Opens `<share root>/<name>` without following either link and verifies its inode when known.
pub(crate) fn open_share(
    root: &Path,
    name: &str,
    expected_inode: Option<u64>,
) -> io::Result<OwnedFd> {
    let root = CString::new(root.as_os_str().as_bytes())
        .map_err(|_| invalid("share root contains NUL"))?;
    let root = open_dir(libc::AT_FDCWD, &root)?;
    let name = CString::new(name).map_err(|_| invalid("share name contains NUL"))?;
    let dir = open_dir(root.as_raw_fd(), &name)?;
    if let Some(expected) = expected_inode {
        // SAFETY: zero is a valid initial value for this output struct.
        let mut stat: libc::stat = unsafe { std::mem::zeroed() };
        // SAFETY: dir is an open descriptor and stat is writable.
        if unsafe { libc::fstat(dir.as_raw_fd(), &mut stat) } != 0 {
            return Err(io::Error::last_os_error());
        }
        if stat.st_ino != expected {
            return Err(invalid("share inode changed"));
        }
    }
    Ok(dir)
}

pub(crate) async fn drop_caches() -> io::Result<()> {
    tokio::task::spawn_blocking(|| {
        // SAFETY: sync() takes no pointer arguments.
        unsafe { libc::sync() };
        fs::write("/proc/sys/vm/drop_caches", b"2\n")
    })
    .await
    .map_err(io::Error::other)?
}

/// A random 128-bit identity for this daemon process, as lowercase hex.
fn boot_id() -> io::Result<String> {
    let mut bytes = [0u8; 16];
    let mut filled = 0;
    while filled < bytes.len() {
        // SAFETY: the pointer and length stay within the unfilled tail of bytes.
        let count = unsafe {
            libc::getrandom(bytes[filled..].as_mut_ptr().cast(), bytes.len() - filled, 0)
        };
        if count < 0 {
            let error = io::Error::last_os_error();
            if error.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(error);
        }
        filled += count as usize;
    }
    Ok(bytes.iter().map(|byte| format!("{byte:02x}")).collect())
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::{
        os::unix::fs::{MetadataExt, symlink},
        path::Path,
        sync::atomic::{AtomicU64, Ordering},
    };

    pub(crate) const BOOT: &str = "00112233445566778899aabbccddeeff";

    /// A scratch directory removed when dropped.
    pub(crate) struct Scratch(pub(crate) PathBuf);

    impl Scratch {
        pub(crate) fn new(tag: &str) -> Self {
            static NEXT: AtomicU64 = AtomicU64::new(0);
            let path = std::env::temp_dir().join(format!(
                "cch-guestd-{tag}-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
            let _ = fs::remove_dir_all(&path);
            fs::create_dir_all(&path).unwrap();
            Self(path)
        }
    }

    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    pub(crate) fn state(share_root: &Path) -> GuestState {
        GuestState::with(BOOT.into(), None, share_root.to_path_buf(), false)
    }

    fn share(name: &str) -> ExpectedShare {
        ExpectedShare {
            share_name: name.into(),
            host_ino: None,
        }
    }

    pub(crate) async fn open_fence(state: &GuestState, generation: u64, names: &[&str]) {
        state
            .fence_begin(BOOT, format!("tx-{generation}"), generation)
            .await
            .unwrap();
        state
            .fence_commit(
                BOOT,
                format!("tx-{generation}"),
                generation,
                names.iter().map(|name| share(name)).collect(),
            )
            .await
            .unwrap();
    }

    #[test]
    fn boot_ids_are_random_128_bit_hex() {
        let (a, b) = (boot_id().unwrap(), boot_id().unwrap());
        assert_eq!(a.len(), 32);
        assert!(
            a.bytes()
                .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
        );
        assert_ne!(a, b);
    }

    #[test]
    fn caps_offer_cgroup_reap_only_when_available() {
        let scratch = Scratch::new("caps");
        let state = state(&scratch.0);
        assert_eq!(state.caps(), BASE_CAPS.to_vec());
        assert!(!state.cgroup_reap());
    }

    #[tokio::test]
    async fn fence_starts_closed_and_opens_only_for_the_committed_generation() {
        let scratch = Scratch::new("fence");
        fs::create_dir(scratch.0.join("repo")).unwrap();
        let state = state(&scratch.0);
        assert!(!state.fence().await.admits("repo", 0));

        let echo = state.fence_begin(BOOT, "t1".into(), 5).await.unwrap();
        assert_eq!(
            echo,
            json!({"guestd_boot_id": BOOT, "tx_id": "t1", "generation": 5})
        );
        assert!(!state.fence().await.admits("repo", 5));
        let echo = state
            .fence_commit(BOOT, "t1".into(), 5, vec![share("repo")])
            .await
            .unwrap();
        assert_eq!(echo["generation"], 5);
        let fence = state.fence().await;
        assert!(fence.admits("repo", 5));
        assert!(!fence.admits("repo", 4));
        assert!(!fence.admits("other", 5));
        drop(fence);

        // A new transaction closes the old generation before anything is replaced.
        state.fence_begin(BOOT, "t2".into(), 6).await.unwrap();
        assert!(!state.fence().await.admits("repo", 5));
        assert!(!state.fence().await.admits("repo", 6));
    }

    #[tokio::test]
    async fn fence_rejects_foreign_instances_and_mismatched_transactions() {
        let scratch = Scratch::new("fence-tx");
        fs::create_dir(scratch.0.join("repo")).unwrap();
        let state = state(&scratch.0);
        assert!(state.fence_begin("other", "t".into(), 1).await.is_err());
        // No begin: nothing may be committed.
        assert!(
            state
                .fence_commit(BOOT, "t".into(), 1, vec![share("repo")])
                .await
                .is_err()
        );
        state.fence_begin(BOOT, "t".into(), 1).await.unwrap();
        for (boot, tx, generation) in [("other", "t", 1), (BOOT, "u", 1), (BOOT, "t", 2)] {
            assert!(
                state
                    .fence_commit(boot, tx.into(), generation, vec![share("repo")])
                    .await
                    .is_err()
            );
            assert!(!state.fence().await.admits("repo", 1));
        }
        // A newer begin supersedes the pending transaction.
        state.fence_begin(BOOT, "v".into(), 2).await.unwrap();
        assert!(
            state
                .fence_commit(BOOT, "t".into(), 1, vec![share("repo")])
                .await
                .is_err()
        );
        state
            .fence_commit(BOOT, "v".into(), 2, vec![share("repo")])
            .await
            .unwrap();
        assert!(state.fence().await.admits("repo", 2));
    }

    #[tokio::test]
    async fn fence_commit_requires_real_directories_with_the_expected_identity() {
        let scratch = Scratch::new("fence-verify");
        let target = Scratch::new("fence-target");
        fs::create_dir(scratch.0.join("repo")).unwrap();
        symlink(&target.0, scratch.0.join("link")).unwrap();
        fs::write(scratch.0.join("file"), b"").unwrap();
        let ino = fs::metadata(scratch.0.join("repo")).unwrap().ino();
        let state = state(&scratch.0);

        for (name, host_ino) in [
            ("missing", None),
            ("link", None),
            ("file", None),
            ("repo", Some(ino + 1)),
        ] {
            state.fence_begin(BOOT, "t".into(), 1).await.unwrap();
            let started = Instant::now();
            let shares = vec![ExpectedShare {
                share_name: name.into(),
                host_ino,
            }];
            assert!(
                state
                    .fence_commit(BOOT, "t".into(), 1, shares)
                    .await
                    .is_err()
            );
            let elapsed = started.elapsed();
            assert!(
                elapsed <= SHARE_RETRY + Duration::from_millis(500),
                "{elapsed:?}"
            );
            assert!(!state.fence().await.admits(name, 1), "{name}");
        }
        let shares = vec![ExpectedShare {
            share_name: "repo".into(),
            host_ino: Some(ino),
        }];
        state
            .fence_commit(BOOT, "t".into(), 1, shares)
            .await
            .unwrap();
        assert!(state.fence().await.admits("repo", 1));
    }

    #[tokio::test]
    async fn fence_commit_waits_for_a_share_that_appears_within_the_retry_bound() {
        let scratch = Scratch::new("fence-late");
        let state = state(&scratch.0);
        state.fence_begin(BOOT, "t".into(), 3).await.unwrap();
        let late = scratch.0.join("late");
        let maker = tokio::spawn(async move {
            sleep(Duration::from_millis(300)).await;
            fs::create_dir(late).unwrap();
        });
        state
            .fence_commit(BOOT, "t".into(), 3, vec![share("late")])
            .await
            .unwrap();
        maker.await.unwrap();
        assert!(state.fence().await.admits("late", 3));
    }

    #[tokio::test]
    async fn fence_begin_waits_for_an_admitted_session_to_finish_starting() {
        let scratch = Scratch::new("fence-lock");
        fs::create_dir(scratch.0.join("repo")).unwrap();
        let state = std::sync::Arc::new(state(&scratch.0));
        open_fence(&state, 1, &["repo"]).await;
        let admission = state.fence().await;
        assert!(admission.admits("repo", 1));
        let begin = {
            let state = std::sync::Arc::clone(&state);
            tokio::spawn(async move { state.fence_begin(BOOT, "t2".into(), 2).await })
        };
        sleep(Duration::from_millis(50)).await;
        assert!(
            !begin.is_finished(),
            "begin overtook an in-flight admission"
        );
        drop(admission);
        begin.await.unwrap().unwrap();
        assert!(!state.fence().await.admits("repo", 1));
    }
}
